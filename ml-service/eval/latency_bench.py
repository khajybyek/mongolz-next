#!/usr/bin/env python3
"""Latency and real-time capability of the masking paths (thesis Table 6-5, R9).

Everything here runs the production code paths unchanged; only network I/O
(Supabase rows, Storage uploads) is replaced by in-memory stubs.

Subcommands
-----------
``live``
    The live-capture loop exactly as a camera session runs it:
    ``RecordingSession._run`` → ``SourceSampler`` → ``_emit_frame`` →
    ``FaceMasker.mask`` with the ``recording_pipeline`` constants (Haar 1.1 /
    8 / 60 px every frame, InsightFace every 5th frame, 15-frame persistence,
    fail-closed), the ``LIVE_MASK_LAG_SEC`` lag guard (``_should_hold``), the
    real HLS and original-MP4 ffmpeg encoders and the 1 Hz ArcFace task
    (``detect_all`` on the full frame; persisting a face is stubbed). The
    camera is a paced stand-in: frame *i* of a pre-encoded synthetic H.264
    clip becomes readable at ``origin + i / 15`` s, is decoded inside
    ``read()`` like an RTSP ``VideoCapture``, and frames the loop has not read
    yet stay buffered (TCP-like, nothing dropped) — the backlog the lag guard
    was designed for.
``reveal``
    One synthetic 60-frame clip (target + bystanders): AES-256-GCM decrypt of
    the original (``crypto_utils.decrypt_bytes``), the reveal render
    (``RevealProcessor._process_video``: identity match, ``FaceMasker`` reveal
    masking, watermark, x264 encode, reap + verify) and the on-demand playback
    view render (``view_renderer.render_blurred_view``) of the same clip.
    ``--ml-dir`` points at another checkout's ``ml-service`` to time an older
    version of the same path (e.g. the one that served a production job).
``isolate``
    The same components one call at a time, outside the capture loop: the live
    ``FaceMasker.mask`` on every frame of the same clips and, on every 15th
    frame, the 1 Hz ArcFace call (``engine.detect_all`` on the full-frame JPEG),
    sequentially. This is how per-call figures are usually quoted; comparing it
    with ``live`` separates the cost of the work from the cost of running it
    concurrently (masker, ArcFace tasks and encoders share one CPU and one
    asyncio default executor).
``simulate``
    A model, not a measurement: replays the measured per-frame live costs,
    multiplied by a slowdown factor k, through the real
    ``RecordingSession._should_hold`` on a virtual clock (frames arrive at
    i/15 s; held frames cost what they cost here, times k) and reports the
    held fraction and fresh-frame rate a k-times slower CPU would get.
    ``--sim-source isolate`` replays the best-of-reps per-frame costs from
    ``isolate`` instead (plus ``--sim-overhead-ms`` per frame): the closest
    this harness gets to an idle machine when the live runs were contended.
    ArcFace tasks and encoders are not modelled as separate CPU demand.
``summarize``
    Pools the per-frame traces per condition (resolution x faces) into
    ``summary.json`` and a printed table, with the share of CPU other processes
    used during each run when ``cpu_log.txt`` (see the runner) is present.
``all``
    live + isolate + reveal + simulate + summarize.

Every timing depends on the machine and on what else runs on it: each run
records the 1/5/15-minute load averages before and after it. Re-run the whole
matrix in a quiet window with one command::

    ml-service/eval/run_latency_bench.sh <faces_dir> <out_dir> [legacy_ml_dir]

Outputs (``<out_dir>``): ``live_results.json`` (per-run summaries),
``live_traces.json`` (per-frame timings), ``isolate_results.json``, ``reveal_results.json``,
``simulate_results.json``, ``env.json``, ``streams/`` (cached synthetic clips)
and ``logs/``. Only timings and counts are written — no pixels, no
embeddings.
"""
from __future__ import annotations

import argparse
import asyncio
import base64
import json
import logging
import os
import platform
import resource
import secrets
import shutil
import statistics
import subprocess
import sys
import time
import uuid
from pathlib import Path

import cv2
import numpy as np

FPS = 15
BUDGET_MS = 1000.0 / FPS  # 66.7 ms per frame at 15 fps
FACE_FRACTION = 0.30      # portrait crop edge as a fraction of the frame height
STREAM_VERSION = "v1"     # bump when the synthetic scene changes


# ── helpers ──────────────────────────────────────────────────────────────
def _loadavg() -> list[float]:
    return [round(v, 2) for v in os.getloadavg()]


def _uptime() -> str:
    try:
        return subprocess.run(["/usr/bin/uptime"], capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception:  # noqa: BLE001 — informational only
        return ""


def _pct(values, q: float) -> float | None:
    if not values:
        return None
    return float(np.percentile(np.asarray(values, dtype=np.float64), q))


def _stats_ms(seconds: list[float]) -> dict:
    ms = [1000.0 * s for s in seconds]
    if not ms:
        return {"n": 0}
    return {
        "n": len(ms),
        "mean": round(statistics.fmean(ms), 2),
        "p50": round(_pct(ms, 50), 2),
        "p95": round(_pct(ms, 95), 2),
        "p99": round(_pct(ms, 99), 2),
        "max": round(max(ms), 2),
        "over_budget_frac": round(sum(v > BUDGET_MS for v in ms) / len(ms), 4),
    }


def _concurrency(intervals: list[tuple[float, float]]) -> dict:
    """Max and time-averaged number of overlapping [start, start + duration) intervals."""
    if not intervals:
        return {"max": 0, "mean": 0.0}
    ev = sorted([(t, 1) for t, d in intervals] + [(t + d, -1) for t, d in intervals])
    cur = peak = 0
    area, last = 0.0, ev[0][0]
    for x, dv in ev:
        area += cur * (x - last)
        last, cur = x, cur + dv
        peak = max(peak, cur)
    span = ev[-1][0] - ev[0][0]
    return {"max": peak, "mean": round(area / span, 3) if span > 0 else float(peak)}


def _default_executor_workers() -> int:
    """asyncio.to_thread's default ThreadPoolExecutor size on this interpreter."""
    cpus = (os.process_cpu_count() if hasattr(os, "process_cpu_count") else None) or os.cpu_count() or 1
    return min(32, cpus + 4)


def _rusage() -> tuple[float, float]:
    me = resource.getrusage(resource.RUSAGE_SELF)
    ch = resource.getrusage(resource.RUSAGE_CHILDREN)
    return me.ru_utime + me.ru_stime, ch.ru_utime + ch.ru_stime


def _git_sha(path: Path) -> str | None:
    try:
        return subprocess.run(
            ["git", "-c", "core.fsmonitor=false", "-C", str(path), "rev-parse", "HEAD"],
            capture_output=True, text=True, timeout=10,
        ).stdout.strip() or None
    except Exception:  # noqa: BLE001
        return None


def _others_cpu_pct() -> float | None:
    """%CPU of every process outside this one's process tree (ps: a decayed
    ~1-min average; 100 = one core). The load average cannot tell the bench's
    own threads (onnxruntime, OpenCV, x264) from other jobs; this can."""
    try:
        out = subprocess.run(["/bin/ps", "-Ao", "pid=,ppid=,pcpu="], capture_output=True, text=True,
                             timeout=10).stdout
    except Exception:  # noqa: BLE001 — informational only
        return None
    parent, cpu = {}, {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        try:
            pid, ppid, pc = int(parts[0]), int(parts[1]), float(parts[2])
        except ValueError:
            continue
        parent[pid], cpu[pid] = ppid, pc
    me, total = os.getpid(), 0.0
    for pid, pc in cpu.items():
        q, mine = pid, False
        for _ in range(8):
            if q == me:
                mine = True
                break
            q = parent.get(q)
            if q is None or q <= 1:
                break
        if not mine:
            total += pc
    return round(total, 1)


def _wait_quiet(args, what: str) -> dict:
    """Block until the machine is quiet enough (other processes' CPU and the
    1-min load average under the thresholds) or ``--quiet-max-wait`` passed.
    Every run records what it waited for and what it got."""
    if args.quiet_max_wait <= 0:
        return {"gate": "off", "waited_s": 0.0, "load1": _loadavg()[0], "others_cpu_pct": _others_cpu_pct()}
    t0 = time.monotonic()
    announced = False
    while True:
        load1, others = os.getloadavg()[0], _others_cpu_pct()
        quiet = load1 <= args.quiet_load and (others is None or others <= args.quiet_others)
        waited = time.monotonic() - t0
        if quiet or waited >= args.quiet_max_wait:
            if announced or not quiet:
                print(f"[gate] {what}: {'quiet' if quiet else 'TIMEOUT'} after {waited:.0f} s "
                      f"(load1 {load1:.1f}, others {others}%)", flush=True)
            return {"gate": "quiet" if quiet else "timeout", "waited_s": round(waited, 1),
                    "load1": round(load1, 2), "others_cpu_pct": others}
        if not announced:
            print(f"[gate] {what}: waiting for a quiet machine (load1 {load1:.1f} > {args.quiet_load} or "
                  f"others {others}% > {args.quiet_others}%)", flush=True)
            announced = True
        time.sleep(args.quiet_poll)


class _LoadSampler:
    """Background sampler of (load1, others %CPU) every ``period`` s during a run."""

    def __init__(self, period: float = 5.0):
        import threading
        self.period, self.samples = period, []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, daemon=True)

    def _loop(self):
        while not self._stop.is_set():
            self.samples.append((os.getloadavg()[0], _others_cpu_pct()))
            self._stop.wait(self.period)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_exc):
        self._stop.set()
        self._thread.join(timeout=15)

    def summary(self, others_threshold: float) -> dict:
        loads = [s[0] for s in self.samples]
        others = [s[1] for s in self.samples if s[1] is not None]
        mean_others = statistics.fmean(others) if others else None
        return {
            "samples": len(self.samples),
            "load1_mean": round(statistics.fmean(loads), 2) if loads else None,
            "load1_max": round(max(loads), 2) if loads else None,
            "others_cpu_pct_mean": round(mean_others, 1) if mean_others is not None else None,
            "others_cpu_pct_max": round(max(others), 1) if others else None,
            # Contended = other processes used more CPU than the quiet gate allows.
            "contended": bool(mean_others is not None and mean_others > others_threshold),
        }


def _prepare_env(out: Path) -> None:
    """Process-local settings, set before any ML module is imported."""
    (out / "work").mkdir(parents=True, exist_ok=True)
    os.environ["RECORDING_SPOOL_DIR"] = str(out / "work" / "spool")
    os.environ.setdefault("BLUR_STRATEGY", "on_demand")
    # A throwaway key for the synthetic clip only; never printed, never stored.
    os.environ["ML_ENCRYPTION_KEY"] = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode()
    os.environ.pop("ML_ENCRYPTION_KEY_PREV", None)
    os.environ.pop("RAILWAY_ENVIRONMENT_ID", None)


def _import_ml(ml_dir: Path):
    sys.path.insert(0, str(ml_dir))
    import recording_pipeline as rp  # noqa: E402
    from face_engine import FaceEngine  # noqa: E402
    return rp, FaceEngine


def _engine(FaceEngine, faces_dir: Path | None):
    engine = FaceEngine()  # production construction: buffalo_l, CPU, det_size 320
    # Warm every ONNX session (detector, landmarks, attributes, ArcFace) so no
    # run pays the first-call initialisation.
    probe = np.full((360, 640, 3), 128, dtype=np.uint8)
    if faces_dir is not None:
        face = _portraits(faces_dir, 1, 160)[0]
        probe[100:260, 240:400] = face
    ok, enc = cv2.imencode(".jpg", probe)
    for _ in range(5):
        engine.detect_all(enc.tobytes())
    return engine


class _StubStorage:
    """No network: the rows/uploads the loop would write are dropped."""
    client = None

    async def insert_recording_returning_id(self, **_kw):
        return None

    async def match_suspects(self, *_a, **_k):
        return []

    async def update_recording(self, *_a, **_k):
        return None

    def heartbeat_camera_session(self, *_a, **_k):
        return None

    def upload_bytes(self, *_a, **_k):
        return ""


# ── synthetic scene ──────────────────────────────────────────────────────
def _portraits(faces_dir: Path, n: int, size: int, offset: int = 0) -> list[np.ndarray]:
    files = sorted(p for p in faces_dir.iterdir() if p.suffix.lower() in {".jpg", ".jpeg", ".png"})
    if len(files) < offset + n:
        raise SystemExit(f"need at least {offset + n} portraits in {faces_dir}")
    out = []
    for p in files[offset:offset + n]:
        img = cv2.imread(str(p))
        if img is None:
            raise SystemExit(f"cannot read {p.name}")
        h, w = img.shape[:2]
        s = min(h, w)
        crop = img[(h - s) // 2:(h + s) // 2, (w - s) // 2:(w + s) // 2]
        out.append(cv2.resize(crop, (size, size), interpolation=cv2.INTER_AREA))
    return out


def _background(w: int, h: int, seed: int = 7) -> np.ndarray:
    """A static 'room': gradient, a few flat objects, faint sensor texture."""
    rng = np.random.RandomState(seed)
    y = np.linspace(60, 150, h, dtype=np.float32)[:, None]
    x = np.linspace(0, 40, w, dtype=np.float32)[None, :]
    g = np.broadcast_to(y + x, (h, w))
    img = np.stack([g, g + 8, g + 18], axis=2).astype(np.float32)
    for _ in range(6):
        x0, y0 = int(rng.randint(0, w - 60)), int(rng.randint(0, h - 60))
        x1 = min(w - 1, x0 + int(rng.randint(40, w // 3)))
        y1 = min(h - 1, y0 + int(rng.randint(40, h // 3)))
        cv2.rectangle(img, (x0, y0), (x1, y1), [float(c) for c in rng.randint(40, 200, 3)], -1)
    img += rng.normal(0.0, 3.0, img.shape).astype(np.float32)
    return np.clip(img, 0, 255).astype(np.uint8)


def _positions(i: int, k: int, n: int, w: int, h: int, size: int) -> tuple[int, int]:
    """Face k of n at frame i: own horizontal lane, walks and turns at the edges."""
    t = i / FPS
    span = w - size
    speed = (0.12 + 0.05 * k) * w                     # px/s, ~2.5-5 s to cross
    phase = ((0.37 * k) % 1.0) * span
    d = (phase + speed * t) % (2 * span)
    x = int(d if d <= span else 2 * span - d)
    centre = (k + 0.5) * h / n
    y = int(centre - size / 2 + 0.03 * h * np.sin(2 * np.pi * (t / 2.0 + 0.3 * k)))
    return x, max(0, min(h - size, y))


def _scene_frames(faces: list[np.ndarray], w: int, h: int, n_frames: int):
    bg = _background(w, h)
    size = faces[0].shape[0]
    for i in range(n_frames):
        fr = bg.copy()
        for k, face in enumerate(faces):
            x, y = _positions(i, k, len(faces), w, h, size)
            fr[y:y + size, x:x + size] = face
        yield fr


def _encode(frames, path: Path, w: int, h: int, ffmpeg_path: str) -> None:
    """H.264 like a camera / the capture writer: x264 veryfast, CRF 23, 2 s GOP."""
    tmp = path.with_suffix(".part.mp4")
    proc = subprocess.Popen(  # noqa: S603 — fixed argv
        [ffmpeg_path, "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "bgr24",
         "-s", f"{w}x{h}", "-r", str(FPS), "-i", "-", "-c:v", "libx264", "-preset", "veryfast",
         "-crf", "23", "-g", str(2 * FPS), "-pix_fmt", "yuv420p", str(tmp)],
        stdin=subprocess.PIPE,
    )
    assert proc.stdin is not None
    for fr in frames:
        proc.stdin.write(fr.tobytes())
    proc.stdin.close()
    if proc.wait(timeout=600) != 0:
        raise RuntimeError(f"ffmpeg failed for {path.name}")
    tmp.replace(path)


def make_stream(faces_dir: Path, streams: Path, w: int, h: int, n_faces: int, seconds: float,
                ffmpeg_path: str, offset: int = 0) -> tuple[Path, int, int]:
    """Cached synthetic clip: n moving portraits (synthetic, StyleGAN3) on a static scene."""
    size = int(round(FACE_FRACTION * h)) // 2 * 2
    n_frames = int(round(seconds * FPS))
    streams.mkdir(parents=True, exist_ok=True)
    path = streams / f"stream_{w}x{h}_{n_faces}f_o{offset}_{n_frames}fr_{STREAM_VERSION}.mp4"
    if not path.exists():
        faces = _portraits(faces_dir, n_faces, size, offset)
        _encode(_scene_frames(faces, w, h, n_frames), path, w, h, ffmpeg_path)
    return path, n_frames, size


# ── live ─────────────────────────────────────────────────────────────────
class _NullSink:
    """Diagnostic stand-in for an ffmpeg encoder (mask_only profile)."""

    class _Stdin:
        closed = False

        def write(self, data):
            return len(data)

        def close(self):
            self.closed = True

    def __init__(self, *_a, **_k):
        self.stdin = self._Stdin()

    def poll(self):
        return None

    def wait(self, timeout=None):
        return 0


class PacedCapture:
    """Live-camera stand-in (see module docstring)."""

    def __init__(self, path: Path, fps: int, n_frames: int, on_end):
        self.cap = cv2.VideoCapture(str(path))
        self.fps, self.n_frames, self.on_end = fps, n_frames, on_end
        self.i = 0
        self.origin: float | None = None
        self.pos_ms = 0.0
        self.decode_s: list[float] = []

    def isOpened(self):  # noqa: N802 — cv2.VideoCapture API
        return self.cap.isOpened()

    def get(self, prop):
        if prop == cv2.CAP_PROP_FPS:
            return float(self.fps)
        if prop == cv2.CAP_PROP_POS_MSEC:
            return self.pos_ms
        if prop == cv2.CAP_PROP_FRAME_COUNT:
            return -1.0  # a live stream has no length
        return self.cap.get(prop)

    def read(self):
        if self.origin is None:
            self.origin = time.monotonic()
        if self.i >= self.n_frames:
            self.on_end()
            return False, None
        delay = self.origin + self.i / self.fps - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        t = time.perf_counter()
        ok, frame = self.cap.read()
        self.decode_s.append(time.perf_counter() - t)
        self.pos_ms = self.i * 1000.0 / self.fps
        self.i += 1
        return ok, frame

    def release(self):
        self.cap.release()


async def _live_session(rp, engine, stream: Path, n_frames: int, work: Path, label: str,
                        profile: str = "full") -> tuple[dict, dict]:
    s = rp.RecordingSession(
        camera_id=f"latency-bench-{label}", camera_name="latency-bench",
        source_url="rtsp://latency-bench.invalid/stream", engine=engine, storage=_StubStorage(),
        hls_dir=str(work / "hls"), recordings_dir=str(work / "rec"), fps=FPS,
    )
    if n_frames / FPS >= s.segment_duration_sec - 1:
        raise SystemExit("--duration must stay below RECORDING_SEGMENT_SECONDS (no rotation)")
    loop = asyncio.get_running_loop()
    # read() runs in a worker thread: hand the stop to the event loop.
    cap = PacedCapture(stream, FPS, n_frames, on_end=lambda: loop.call_soon_threadsafe(s.stop_flag.set))
    rp.open_video_capture = lambda _src: cap  # the loop's only source of frames

    trace = {"mask": [], "emit": [], "hold": [], "arcface": []}
    masker = s.masker
    orig_mask = masker.mask

    def timed_mask(frame, *a, **k):
        idx = masker.frame_idx + 1
        t = time.perf_counter()
        out = orig_mask(frame, *a, **k)
        trace["mask"].append([t, time.perf_counter() - t, int(idx == 1 or idx % masker.insight_every_n == 0),
                              len(masker.cache)])
        return out

    masker.mask = timed_mask

    orig_hold = s._should_hold

    def timed_hold(source_sec, shape):
        held = orig_hold(source_sec, shape)
        trace["hold"].append([time.perf_counter(), source_sec, int(held), float(s.live_lag_sec)])
        return held

    s._should_hold = timed_hold

    orig_emit = s._emit_frame

    async def timed_emit(source_sec, frame):
        t = time.perf_counter()
        await orig_emit(source_sec, frame)
        trace["emit"].append([t, time.perf_counter() - t])

    s._emit_frame = timed_emit

    orig_arc = s._process_arcface

    async def timed_arc(frame, **kw):
        t = time.perf_counter()
        try:
            return await orig_arc(frame, **kw)
        finally:
            trace["arcface"].append([t, time.perf_counter() - t])

    s._process_arcface = timed_arc

    async def persist_stub(frame, f, now, **_kw):
        # The CPU part of persisting a face (crop + JPEG); sealing and the
        # Storage/DB round trips are network I/O and are not timed here.
        x1, y1, x2, y2 = map(int, f.bbox)
        cv2.imencode(".jpg", frame[max(0, y1):y2, max(0, x1):x2])
        return None, None

    s._persist_face = persist_stub

    if profile == "mask_only":
        # Diagnostic profile: no 1 Hz ArcFace task. (The encoders are swapped
        # for null sinks by the caller.) Not the production path.
        async def no_arc(*_a, **_k):
            return None

        s._process_arcface = no_arc

    load_before, up_before = _loadavg(), _uptime()
    started_at = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    cpu0 = _rusage()
    wall0 = time.perf_counter()
    await s._run()
    if s.arcface_tasks:
        await asyncio.gather(*s.arcface_tasks, return_exceptions=True)
    # _run's finally closed the encoders' stdin; reap them as _close_writers does.
    codes = {}
    for name in ("hls", "original_writer"):
        proc = getattr(s, name, None)
        if proc is not None:
            codes[name] = await asyncio.to_thread(proc.wait, 120)
    wall = time.perf_counter() - wall0
    cpu1 = _rusage()

    emit, mask, hold = trace["emit"], trace["mask"], trace["hold"]
    loop_wall = (emit[-1][0] + emit[-1][1]) - emit[0][0] if emit else float("nan")
    held = int(s.held_frames)
    emitted = int(s.recorded_frames)
    lags = [row[3] for row in hold]
    mask_s = [row[1] for row in mask]
    boxes = [row[3] for row in mask]
    summary = {
        "label": label,
        "profile": profile,
        "exit_reason": s.exit_reason,
        "encoder_error": s._encoder_error,
        "encoder_exit_codes": codes,
        "source_frames": n_frames,
        "source_seconds": n_frames / FPS,
        "frames_emitted": emitted,
        "frames_masked": len(mask),
        "frames_held": held,
        "held_fraction": round(held / emitted, 4) if emitted else None,
        "loop_wall_s": round(loop_wall, 3),
        "session_wall_s": round(wall, 3),
        "realtime_factor": round(loop_wall / (n_frames / FPS), 4),
        "output_fps": round(emitted / loop_wall, 3),
        "fresh_fps": round(len(mask) / loop_wall, 3),
        "mask_ms": _stats_ms(mask_s),
        "mask_ms_insight_frames": _stats_ms([r[1] for r in mask if r[2]]),
        "mask_ms_haar_only_frames": _stats_ms([r[1] for r in mask if not r[2]]),
        "emit_ms": _stats_ms([r[1] for r in emit]),
        "emit_ms_held": _stats_ms([e[1] for e, hrow in zip(emit, hold) if hrow[2]]),
        "decode_ms": _stats_ms(cap.decode_s),
        "arcface_ms": _stats_ms([r[1] for r in trace["arcface"]]),
        # 1 Hz ArcFace tasks are not bounded; when one takes > 1 s they overlap and
        # occupy the default executor that masking and frame reads also use.
        "arcface_concurrency": _concurrency([(r[0], r[1]) for r in trace["arcface"]]),
        "default_executor_workers": _default_executor_workers(),
        "lag_s": {"p50": round(_pct(lags, 50), 3), "p95": round(_pct(lags, 95), 3),
                  "max": round(max(lags), 3), "final": round(lags[-1], 3)} if lags else None,
        "boxes_per_masked_frame": {"mean": round(statistics.fmean(boxes), 3),
                                   "hist": {str(b): boxes.count(b) for b in sorted(set(boxes))}} if boxes else None,
        "cpu_s": {"self": round(cpu1[0] - cpu0[0], 2), "children_ffmpeg": round(cpu1[1] - cpu0[1], 2)},
        "loadavg_before": load_before,
        "loadavg_after": _loadavg(),
        "uptime_before": up_before,
        "uptime_after": _uptime(),
        "started_at": started_at,
        "ended_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    t0 = emit[0][0] if emit else 0.0
    traces = {
        "mask": [[round(r[0] - t0, 4), round(1000 * r[1], 3), r[2], r[3]] for r in mask],
        "emit": [[round(r[0] - t0, 4), round(1000 * r[1], 3)] for r in emit],
        "hold": [[round(r[0] - t0, 4), round(r[1], 4), r[2], round(r[3], 4)] for r in hold],
        "decode_ms": [round(1000 * v, 3) for v in cap.decode_s],
        "arcface": [[round(r[0] - t0, 4), round(1000 * r[1], 3)] for r in trace["arcface"]],
    }
    return summary, traces


def cmd_live(args, rp, engine, ffmpeg_path: str) -> list[dict]:
    out: Path = args.out
    suffix = "" if args.profile == "full" else f"_{args.profile}"
    results_path, traces_path = out / f"live_results{suffix}.json", out / f"live_traces{suffix}.json"
    results = json.loads(results_path.read_text()) if args.resume and results_path.exists() else []
    traces = json.loads(traces_path.read_text()) if args.resume and traces_path.exists() else {}
    resolutions = [tuple(int(v) for v in r.split("x")) for r in args.resolutions.split(",")]
    counts = [int(c) for c in args.faces_count.split(",")]
    streams = {}
    for (w, h) in resolutions:
        for n in counts:
            streams[(w, h, n)] = make_stream(args.faces, out / "streams", w, h, n, args.duration, ffmpeg_path)
    orig_open = rp.open_video_capture
    orig_writers = rp._ffmpeg_hls_writer, rp._ffmpeg_mp4_writer
    if args.profile == "mask_only":
        rp._ffmpeg_hls_writer = rp._ffmpeg_mp4_writer = _NullSink
    tag = "" if args.profile == "full" else f"_{args.profile}"

    def attempts_of(base: str) -> list[dict]:
        return [r for r in results if r.get("base_label", r["label"]) == base]

    def run_one(w: int, h: int, n: int, rep: int, attempt: int) -> dict:
        base = f"{w}x{h}_{n}f_rep{rep}{tag}"
        label = base if attempt == 1 else f"{base}_a{attempt}"
        stream, n_frames, size = streams[(w, h, n)]
        gate = _wait_quiet(args, label)
        work = out / "work" / label
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(parents=True)
        log_path = out / "logs" / f"live_{label}.log"
        handler = logging.FileHandler(log_path, mode="w")
        handler.setFormatter(logging.Formatter("%(asctime)s %(name)s %(levelname)s %(message)s"))
        logging.getLogger().addHandler(handler)
        try:
            with _LoadSampler() as sampler:
                summary, trace = asyncio.run(_live_session(rp, engine, stream, n_frames, work, label, args.profile))
        finally:
            logging.getLogger().removeHandler(handler)
            handler.close()
            shutil.rmtree(work, ignore_errors=True)
        summary.update({"base_label": base, "attempt": attempt, "width": w, "height": h, "faces": n, "rep": rep,
                        "portrait_px": size, "stream": stream.name, "gate": gate,
                        "during": sampler.summary(args.quiet_others)})
        results.append(summary)
        traces[label] = trace
        results_path.write_text(json.dumps(results, indent=1))
        traces_path.write_text(json.dumps(traces))
        m, d = summary["mask_ms"], summary["during"]
        print(f"[live] {label}: mask p50/p95/p99 {m['p50']}/{m['p95']}/{m['p99']} ms, "
              f"held {summary['frames_held']}/{summary['frames_emitted']}, "
              f"out {summary['output_fps']} fps, fresh {summary['fresh_fps']} fps, "
              f"load {summary['loadavg_before']}->{summary['loadavg_after']}, others {d['others_cpu_pct_mean']}%"
              f"{' CONTENDED' if d['contended'] else ''}", flush=True)
        return summary

    try:
        # Repetition-major order: background load drifts across all conditions alike.
        for rep in range(1, args.reps + 1):
            for (w, h) in resolutions:
                for n in counts:
                    if not attempts_of(f"{w}x{h}_{n}f_rep{rep}{tag}"):
                        run_one(w, h, n, rep, 1)
        # Retry pass: a run during which other processes took more CPU than the
        # quiet gate allows is repeated (all attempts are kept; summarize uses
        # the least contended attempt of each condition x repetition).
        for _round in range(args.retry_contended):
            for rep in range(1, args.reps + 1):
                for (w, h) in resolutions:
                    for n in counts:
                        tries = attempts_of(f"{w}x{h}_{n}f_rep{rep}{tag}")
                        if tries and all(t.get("during", {}).get("contended") for t in tries):
                            run_one(w, h, n, rep, len(tries) + 1)
    finally:
        rp.open_video_capture = orig_open
        rp._ffmpeg_hls_writer, rp._ffmpeg_mp4_writer = orig_writers
    return results


# ── isolate ──────────────────────────────────────────────────────────────
def cmd_isolate(args, rp, engine, ffmpeg_path: str) -> list[dict]:
    out: Path = args.out
    resolutions = [tuple(int(v) for v in r.split("x")) for r in args.resolutions.split(",")]
    counts = [int(c) for c in args.faces_count.split(",")]
    n_frames = int(round(args.isolate_seconds * FPS))
    results = []
    for (w, h) in resolutions:
        for n in counts:
            stream, _total, size = make_stream(args.faces, out / "streams", w, h, n, args.duration, ffmpeg_path)
            cap = cv2.VideoCapture(str(stream))
            frames = []
            while len(frames) < n_frames:
                ok, fr = cap.read()
                if not ok:
                    break
                frames.append(fr)
            cap.release()
            gate = _wait_quiet(args, f"isolate {w}x{h}_{n}f")
            load_before, up_before = _loadavg(), _uptime()
            started_at = time.strftime("%Y-%m-%dT%H:%M:%S%z")
            per_rep_mask, flags, boxes, arc, cpu_ms = [], [], [], [], []
            sampler = _LoadSampler().__enter__()
            for rep in range(1, args.reps + 1):
                work = out / "work" / f"isolate_{w}x{h}_{n}f"
                shutil.rmtree(work, ignore_errors=True)
                work.mkdir(parents=True)
                # A fresh session per repetition: the masker's frame counter and
                # persistence cache start empty, as on a new camera session.
                s = rp.RecordingSession(
                    camera_id=f"latency-isolate-{w}x{h}-{n}f-{rep}", camera_name="latency-bench",
                    source_url="rtsp://latency-bench.invalid/stream", engine=engine, storage=_StubStorage(),
                    hls_dir=str(work / "hls"), recordings_dir=str(work / "rec"), fps=FPS,
                )
                masker = s.masker
                ms = []
                for i, fr in enumerate(frames):
                    idx = masker.frame_idx + 1
                    c = time.process_time()
                    t = time.perf_counter()
                    masker.mask(fr.copy())
                    ms.append(1000 * (time.perf_counter() - t))
                    cpu_ms.append(1000 * (time.process_time() - c))
                    if rep == 1:
                        flags.append(int(idx == 1 or idx % masker.insight_every_n == 0))
                        boxes.append(len(masker.cache))
                    if i % FPS == 0:  # the 1 Hz ArcFace call, run after (not alongside) the mask
                        t = time.perf_counter()
                        ok, enc = cv2.imencode(".jpg", fr)
                        engine.detect_all(enc.tobytes())
                        arc.append(time.perf_counter() - t)
                per_rep_mask.append(ms)
                shutil.rmtree(work, ignore_errors=True)
            sampler.__exit__(None, None, None)
            allms = [v for ms in per_rep_mask for v in ms]
            best = [min(col) for col in zip(*per_rep_mask)]  # best-of-reps per frame
            ins = [v for ms in per_rep_mask for v, f in zip(ms, flags) if f]
            haar = [v for ms in per_rep_mask for v, f in zip(ms, flags) if not f]
            mean_mask = statistics.fmean(allms)
            mean_arc = statistics.fmean(arc) * 1000 if arc else 0.0
            r = {
                "width": w, "height": h, "faces": n, "portrait_px": size, "frames": len(frames),
                "reps": args.reps,
                "mask_ms": _stats_ms([v / 1000 for v in allms]),
                "mask_ms_insight_frames": _stats_ms([v / 1000 for v in ins]),
                "mask_ms_haar_only_frames": _stats_ms([v / 1000 for v in haar]),
                "mask_ms_best_of_reps": _stats_ms([v / 1000 for v in best]),
                # CPU time of the whole process during each mask call (all threads, user +
                # system): the work itself, less sensitive to waiting for a core than wall time.
                "mask_cpu_ms": _stats_ms([v / 1000 for v in cpu_ms]),
                "arcface_ms": _stats_ms(arc),
                # One thread doing all of it: masking every frame + one ArcFace call per second.
                "serial_ms_per_frame": round(mean_mask + mean_arc / FPS, 2),
                "serial_capacity_fps": round(1000 / (mean_mask + mean_arc / FPS), 2),
                "masker_capacity_fps": round(1000 / mean_mask, 2),
                "boxes_per_frame": round(statistics.fmean(boxes), 3) if boxes else None,
                "mask_ms_best_per_frame": [round(v, 3) for v in best],
                "mask_ms_per_rep": [[round(v, 3) for v in ms] for ms in per_rep_mask],
                "insight_flags": flags,
                "loadavg_before": load_before, "loadavg_after": _loadavg(),
                "uptime_before": up_before, "uptime_after": _uptime(),
                "started_at": started_at, "ended_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                "gate": gate, "during": sampler.summary(args.quiet_others),
            }
            results.append(r)
            (out / "isolate_results.json").write_text(json.dumps(results, indent=1))
            m = r["mask_ms"]
            print(f"[isolate] {w}x{h}_{n}f: mask p50/p95/p99 {m['p50']}/{m['p95']}/{m['p99']} ms "
                  f"(InsightFace frames p50 {r['mask_ms_insight_frames'].get('p50')}, Haar-only "
                  f"{r['mask_ms_haar_only_frames'].get('p50')}), ArcFace p50 {r['arcface_ms'].get('p50')} ms, "
                  f"serial {r['serial_ms_per_frame']} ms/frame, load {load_before}->{r['loadavg_after']}, "
                  f"others {r['during']['others_cpu_pct_mean']}%", flush=True)
    return results


# ── reveal ───────────────────────────────────────────────────────────────
def cmd_reveal(args, rp, engine, ffmpeg_path: str) -> list[dict]:
    import inspect

    import crypto_utils
    import reveal_job
    try:  # absent before the on-demand view (ADR 0010) / the shared masker (f4ba111)
        import view_renderer
        from face_masker import FaceMasker
    except ImportError:
        view_renderer = FaceMasker = None

    out: Path = args.out
    w, h = (int(v) for v in args.reveal_resolution.split("x"))
    n_frames = args.reveal_frames
    clip, _n, size = make_stream(args.faces, out / "streams", w, h, args.reveal_faces, n_frames / FPS, ffmpeg_path)
    # Target = the first portrait of the clip (lane 0); the others are bystanders.
    target = _portraits(args.faces, 1, size)[0]
    ok, enc = cv2.imencode(".jpg", target)
    found = engine.detect_all(enc.tobytes()) if ok else []
    if not found:
        raise SystemExit("target portrait: no face found")
    target_emb = found[0].embedding
    rid = str(uuid.uuid4())
    sealed = crypto_utils.encrypt_bytes(clip.read_bytes(), recording_id=rid)

    version = _git_sha(args.ml_dir) or "unknown"
    results_path = out / f"reveal_results{args.reveal_tag}.json"
    # --resume: add repetitions until the file holds --reps of them (lets a caller
    # interleave code versions rep by rep, so background-load drift hits all alike).
    results = json.loads(results_path.read_text()) if args.resume and results_path.exists() else []
    work = out / "work" / f"reveal{args.reveal_tag}"
    for rep in range(len(results) + 1, args.reps + 1):
        shutil.rmtree(work, ignore_errors=True)
        work.mkdir(parents=True)
        input_mp4, output_mp4, view_mp4 = work / "input.mp4", work / "output.mp4", work / "view.mp4"
        gate = _wait_quiet(args, f"reveal{args.reveal_tag} rep{rep}")
        load_before, up_before = _loadavg(), _uptime()
        started_at = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        sampler = _LoadSampler(period=2.0).__enter__()

        t = time.perf_counter()
        plain = crypto_utils.decrypt_bytes(sealed, recording_id=rid)
        input_mp4.write_bytes(plain)
        decrypt_s = time.perf_counter() - t

        proc = reveal_job.RevealProcessor(engine, _StubStorage())
        stage = {"match": [], "mask": [], "watermark": []}
        detect_calls = [0]
        orig_detect = engine.detect_all

        def counted_detect(*a, **k):
            detect_calls[0] += 1
            return orig_detect(*a, **k)

        for name, key in (("_find_target_boxes", "match"), ("_selective_blur", "mask"), ("_draw_watermark", "watermark")):
            fn = getattr(proc, name, None)
            if fn is None:
                continue

            def timed(*a, _fn=fn, _key=key, **k):
                t0 = time.perf_counter()
                try:
                    return _fn(*a, **k)
                finally:
                    stage[_key].append(time.perf_counter() - t0)

            setattr(proc, name, timed)
        engine.detect_all = counted_detect
        try:
            cpu0 = _rusage()
            t = time.perf_counter()
            kwargs = dict(
                input_mp4=str(input_mp4), output_mp4=str(output_mp4), target_embeddings=[target_emb],
                threshold=0.45, job_id="latency-bench", watermark_email="reveal-bench@example.invalid",
                watermark_at="2026-12-07 00:00 UTC", target_start_sec=None, target_end_sec=None,
                privacy_zones=[], protection=None,
            )
            accepted = inspect.signature(proc._process_video).parameters  # older versions take fewer
            proc._process_video(**{k: v for k, v in kwargs.items() if k in accepted})
            render_s = time.perf_counter() - t
            cpu1 = _rusage()
        finally:
            del engine.detect_all
        reveal_detects = detect_calls[0]

        # Playback (on-demand view) masking of the same clip, per-frame masker time.
        view_mask: list[float] = []
        view_frames, view_s = 0, None
        if view_renderer is not None and not args.no_view:
            orig_cls_mask = FaceMasker.mask

            def timed_cls_mask(self, frame, *a, **k):
                t0 = time.perf_counter()
                try:
                    return orig_cls_mask(self, frame, *a, **k)
                finally:
                    view_mask.append(time.perf_counter() - t0)

            FaceMasker.mask = timed_cls_mask
            try:
                t = time.perf_counter()
                view_frames = view_renderer.render_blurred_view(str(input_mp4), str(view_mp4), engine)
                view_s = time.perf_counter() - t
            finally:
                FaceMasker.mask = orig_cls_mask

        sampler.__exit__(None, None, None)
        r = {
            "rep": rep,
            "gate": gate,
            "during": sampler.summary(args.quiet_others),
            "code_sha": version,
            "frames": n_frames,
            "resolution": [w, h],
            "faces_in_clip": args.reveal_faces,
            "portrait_px": size,
            "clip_bytes": len(plain),
            "decrypt_ms": round(1000 * decrypt_s, 2),
            "reveal_render_s": round(render_s, 3),
            "reveal_ms_per_frame": round(1000 * render_s / n_frames, 2),
            "reveal_detect_all_calls": reveal_detects,
            "reveal_match_ms": _stats_ms(stage["match"]),
            "reveal_mask_ms": _stats_ms(stage["mask"]),
            "reveal_watermark_ms": _stats_ms(stage["watermark"]),
            "reveal_other_ms_per_frame": round(1000 * (render_s - sum(stage["match"]) - sum(stage["mask"])
                                                     - sum(stage["watermark"])) / n_frames, 2),
            "reveal_cpu_s": {"self": round(cpu1[0] - cpu0[0], 2), "children_ffmpeg": round(cpu1[1] - cpu0[1], 2)},
            "decrypt_plus_render_ms_per_frame": round(1000 * (decrypt_s + render_s) / n_frames, 2),
            "view_render_s": round(view_s, 3) if view_s is not None else None,
            "view_frames": view_frames,
            "view_ms_per_frame": round(1000 * view_s / max(1, view_frames), 2) if view_s is not None else None,
            "view_mask_ms": _stats_ms(view_mask),
            "loadavg_before": load_before,
            "loadavg_after": _loadavg(),
            "uptime_before": up_before,
            "uptime_after": _uptime(),
            "started_at": started_at,
            "ended_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        }
        results.append(r)
        results_path.write_text(json.dumps(results, indent=1))
        print(f"[reveal{args.reveal_tag}] rep{rep}: reveal {r['reveal_ms_per_frame']} ms/frame "
              f"({r['reveal_render_s']} s / {n_frames}), decrypt {r['decrypt_ms']} ms, "
              f"view {r['view_ms_per_frame']} ms/frame, load {load_before}->{r['loadavg_after']}, "
              f"others {r['during']['others_cpu_pct_mean']}%", flush=True)
    shutil.rmtree(work, ignore_errors=True)
    return results


# ── simulate ─────────────────────────────────────────────────────────────
def _isolate_as_runs(out: Path, overhead_ms: float) -> tuple[list[dict], dict]:
    """Isolate results shaped like live runs: every frame masked at its best-of-reps
    cost plus a fixed per-frame emit overhead (timestamp, encoder writes)."""
    results, traces = [], {}
    for r in json.loads((out / "isolate_results.json").read_text()):
        best = r.get("mask_ms_best_per_frame")
        if not best:
            continue
        label = f"{r['width']}x{r['height']}_{r['faces']}f_isolate"
        results.append({"label": label, "width": r["width"], "height": r["height"], "faces": r["faces"],
                        "rep": 1})
        traces[label] = {
            "emit": [[0.0, v + overhead_ms] for v in best] + [[0.0, overhead_ms]],
            "hold": [[0.0, 0.0, 0, 0.0] for _ in best] + [[0.0, 0.0, 1, 0.0]],
            "decode_ms": [1.5],
        }
    return results, traces


def cmd_simulate(args, rp) -> dict:
    """Trace-driven model of the lag guard on a k-times slower CPU."""
    out: Path = args.out
    if args.sim_source == "isolate":
        results, traces = _isolate_as_runs(out, args.sim_overhead_ms)
    else:
        traces = json.loads((out / "live_traces.json").read_text())
        results = select_attempts(json.loads((out / "live_results.json").read_text()))
    factors = [float(k) for k in args.factors.split(",")]
    report = {"model": (
        "Frames arrive at i/15 s and wait in the source buffer. The loop reads one frame (decode cost), "
        "the sampler hands the previous one to _emit_frame, the REAL RecordingSession._should_hold "
        "decides on a virtual clock, and the frame costs its measured emit time x k (a masked frame: "
        "the next measured masked-frame emit time, cycling; a held frame: the measured held-frame emit "
        "time). Concurrent work (encoders, 1 Hz ArcFace) is folded into the measured costs; scaling "
        "everything by one k is a simplification."), "factors": factors, "runs": {}}

    clock = [0.0]
    real_monotonic = rp.time.monotonic

    class _Proc:
        stdin = None

    try:
        rp.time.monotonic = lambda: clock[0]
        for summary in results:
            label = summary["label"]
            tr = traces[label]
            emit_masked = [e[1] / 1000.0 for e, hrow in zip(tr["emit"], tr["hold"]) if not hrow[2]]
            emit_held = [e[1] / 1000.0 for e, hrow in zip(tr["emit"], tr["hold"]) if hrow[2]]
            decode = [d / 1000.0 for d in tr["decode_ms"]]
            held_cost = statistics.median(emit_held) if emit_held else 0.004
            per_k = {}
            for k in factors:
                s = rp.RecordingSession.__new__(rp.RecordingSession)  # only the guard's state is used
                s.fps, s.blur_strategy, s.camera_id = FPS, "on_demand", "sim"
                s._lag_guard, s._lag_measured, s._live_origin = True, True, 0.0
                s._lag_baseline, s._last_masked, s.live_lag_sec = None, None, 0.0
                s.held_frames, s._lag_logged_at, s._hold_streak, s._hold_streak_lag = 0, 0.0, 0, 0.0
                n = int(args.sim_seconds * FPS)
                t, j, masked, lags, shape = 0.0, 0, 0, [], (8, 8, 3)
                for i in range(1, n + 1):
                    t = max(t, i / FPS) + k * decode[i % len(decode)]
                    clock[0] = t
                    if s._should_hold((i - 1) / FPS, shape):
                        t += k * held_cost
                    else:
                        t += k * emit_masked[j % len(emit_masked)]
                        j += 1
                        masked += 1
                        s._last_masked = np.zeros(shape, dtype=np.uint8)
                    lags.append(s.live_lag_sec)
                wall = t
                per_k[str(k)] = {
                    "held_fraction": round(s.held_frames / n, 4),
                    "fresh_fps": round(masked / wall, 3),
                    "output_fps": round(n / wall, 3),
                    "realtime_factor": round(wall / (n / FPS), 4),
                    "lag_p95_s": round(_pct(lags, 95), 3),
                    "lag_max_s": round(max(lags), 3),
                }
            report["runs"][label] = {"width": summary["width"], "height": summary["height"],
                                     "faces": summary["faces"], "rep": summary["rep"], "k": per_k}
    finally:
        rp.time.monotonic = real_monotonic
    # Aggregate per condition (median over repetitions).
    agg: dict = {}
    for label, run in report["runs"].items():
        key = f"{run['width']}x{run['height']}_{run['faces']}f"
        for k, v in run["k"].items():
            agg.setdefault(key, {}).setdefault(k, []).append(v)
    report["median_over_reps"] = {
        key: {k: {m: round(statistics.median(x[m] for x in vals), 4) for m in vals[0]} for k, vals in by_k.items()}
        for key, by_k in agg.items()
    }
    report["source"] = args.sim_source
    if args.sim_source == "isolate":
        report["overhead_ms"] = args.sim_overhead_ms
    suffix = "" if args.sim_source == "live" else f"_{args.sim_source}"
    (out / f"simulate_results{suffix}.json").write_text(json.dumps(report, indent=1))
    for key, by_k in report["median_over_reps"].items():
        print(f"[simulate] {key}: " + ", ".join(
            f"k={k}: held {v['held_fraction']:.2f} fresh {v['fresh_fps']:.1f} fps" for k, v in by_k.items()), flush=True)
    return report


# ── summarize ────────────────────────────────────────────────────────────
def _parse_cpu_log(path: Path) -> list[tuple[float, float, float, float]]:
    """cpu_log lines -> (epoch, load1, mine %CPU, others %CPU); see the runner's logger."""
    rows = []
    if not path.exists():
        return rows
    for line in path.read_text().splitlines():
        try:
            ts, rest = line.split(" load=", 1)
            load1 = float(rest.split()[0])
            mine = float(rest.split("mine=")[1].split("%")[0])
            others = float(rest.split("others=")[1].split("%")[0])
            epoch = time.mktime(time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S"))
            rows.append((epoch, load1, mine, others))
        except (ValueError, IndexError):
            continue
    return rows


def _window(r: dict, out: Path, kind: str) -> tuple[float, float] | None:
    """(start, end) epoch of a run: its own timestamps, else the per-run log's birth time."""
    if r.get("started_at") and r.get("ended_at"):
        return (time.mktime(time.strptime(r["started_at"][:19], "%Y-%m-%dT%H:%M:%S")),
                time.mktime(time.strptime(r["ended_at"][:19], "%Y-%m-%dT%H:%M:%S")))
    log = out / "logs" / f"{kind}_{r.get('label', '')}.log"
    if log.exists() and r.get("session_wall_s"):
        st = log.stat()
        start = getattr(st, "st_birthtime", st.st_ctime)
        return start, start + float(r["session_wall_s"])
    return None


def select_attempts(results: list[dict]) -> list[dict]:
    """One run per condition x repetition: the attempt during which other
    processes used the least CPU (all attempts stay in live_results.json)."""
    by_base: dict = {}
    for r in results:
        by_base.setdefault(r.get("base_label", r["label"]), []).append(r)

    def others(r: dict) -> float:
        v = (r.get("during") or {}).get("others_cpu_pct_mean")
        return float("inf") if v is None else float(v)

    return [min(tries, key=others) for _base, tries in sorted(by_base.items())]


def _fmt_others(c: dict) -> str:
    vals = [v for v in c.get("others_cpu_pct_during_per_run") or [] if v is not None]
    if vals:
        return format(statistics.fmean(vals), ".0f")
    return "n/a" if c.get("others_cpu_pct_mean") is None else format(c["others_cpu_pct_mean"], ".0f")


def cmd_summarize(args) -> dict:
    out: Path = args.out
    all_results = json.loads((out / "live_results.json").read_text())
    results = select_attempts(all_results)
    traces = json.loads((out / "live_traces.json").read_text())
    cpu = _parse_cpu_log(out / "cpu_log.txt")
    conds: dict = {}
    for r in results:
        conds.setdefault((r["width"], r["height"], r["faces"]), []).append(r)
    live = {}
    for (w, h, n), runs in sorted(conds.items(), key=lambda kv: (kv[0][0] * kv[0][1], kv[0][2])):
        ms = [row[1] for r in runs for row in traces[r["label"]]["mask"]]
        ins = [row[1] for r in runs for row in traces[r["label"]]["mask"] if row[2]]
        haar = [row[1] for r in runs for row in traces[r["label"]]["mask"] if not row[2]]
        arc = [row[1] for r in runs for row in traces[r["label"]]["arcface"]]
        emitted = sum(r["frames_emitted"] for r in runs)
        others, mine = [], []
        for r in runs:
            win = _window(r, out, "live")
            if win:
                sel = [c for c in cpu if win[0] <= c[0] <= win[1]]
                others += [c[3] for c in sel]
                mine += [c[2] for c in sel]
        during = [r.get("during") or {} for r in runs]
        conc = [r.get("arcface_concurrency") or _concurrency(
            [(row[0], row[1] / 1000) for row in traces[r["label"]]["arcface"]]) for r in runs]
        # True backlog behind the source clock (wall time elapsed minus source time
        # elapsed, from the first decision) vs the lag the guard itself reports, which
        # restarts from zero each time it re-anchors after ~2 s of non-draining holds.
        backlog_final, backlog_max, guard_max = [], [], []
        for r in runs:
            hold = traces[r["label"]]["hold"]
            if len(hold) > 1:
                b = [(row[0] - hold[0][0]) - (row[1] - hold[0][1]) for row in hold]
                backlog_final.append(round(b[-1], 2))
                backlog_max.append(round(max(b), 2))
                guard_max.append(round(max(row[3] for row in hold), 2))
        live[f"{w}x{h}_{n}f"] = {
            "width": w, "height": h, "faces": n, "portrait_px": runs[0]["portrait_px"], "runs": len(runs),
            "mask_ms_pooled": _stats_ms([v / 1000 for v in ms]),
            "mask_ms_insight_frames_pooled": _stats_ms([v / 1000 for v in ins]),
            "mask_ms_haar_only_frames_pooled": _stats_ms([v / 1000 for v in haar]),
            "held_fraction_pooled": round(sum(r["frames_held"] for r in runs) / emitted, 4) if emitted else None,
            "held_fraction_per_run": [r["held_fraction"] for r in runs],
            "output_fps_per_run": [r["output_fps"] for r in runs],
            "fresh_fps_per_run": [r["fresh_fps"] for r in runs],
            "realtime_factor_per_run": [r["realtime_factor"] for r in runs],
            "backlog_final_s_per_run": backlog_final,
            "backlog_max_s_per_run": backlog_max,
            "guard_reported_lag_max_s_per_run": guard_max,
            "arcface_ms_pooled": _stats_ms([v / 1000 for v in arc]),
            "arcface_concurrency_max_per_run": [c["max"] for c in conc],
            "arcface_concurrency_mean_per_run": [c["mean"] for c in conc],
            "loadavg1_range": [min(min(r["loadavg_before"][0], r["loadavg_after"][0]) for r in runs),
                               max(max(r["loadavg_before"][0], r["loadavg_after"][0]) for r in runs)],
            "others_cpu_pct_mean": round(statistics.fmean(others), 1) if others else None,
            "bench_cpu_pct_mean": round(statistics.fmean(mine), 1) if mine else None,
            # In-process sampler (every 5 s during each selected run).
            "others_cpu_pct_during_per_run": [d.get("others_cpu_pct_mean") for d in during],
            "load1_during_mean_per_run": [d.get("load1_mean") for d in during],
            "contended_runs": sum(bool(d.get("contended")) for d in during),
            "selected_labels": [r["label"] for r in runs],
            "attempts_total": sum(1 for x in all_results
                                  if (x["width"], x["height"], x["faces"]) == (w, h, n)),
            # Fresh (newly masked) frames per second = the effective frame rate a viewer sees;
            # output_fps also counts the frames the lag guard repeated.
            "effective_fps_median": round(statistics.median(r["fresh_fps"] for r in runs), 3),
            "output_fps_median": round(statistics.median(r["output_fps"] for r in runs), 3),
            "held_fraction_median": round(statistics.median(r["held_fraction"] for r in runs), 4),
            "mask_ms_per_run": [{k: r["mask_ms"].get(k) for k in ("p50", "p95", "p99")} for r in runs],
        }
    report = {"live": live, "selection": "per condition x repetition, the attempt with the lowest mean CPU "
                                          "use of other processes during the run (in-process sampler)"}
    for name in ["isolate_results.json"] + sorted(f.name for f in out.glob("reveal_results*.json")):
        f = out / name
        if f.exists():
            rows = json.loads(f.read_text())
            if name.startswith("reveal"):
                report[name[:-5]] = {
                    "code_sha": rows[0].get("code_sha"), "reps": len(rows),
                    "reveal_ms_per_frame": [r["reveal_ms_per_frame"] for r in rows],
                    "reveal_ms_per_frame_median": statistics.median(r["reveal_ms_per_frame"] for r in rows),
                    "decrypt_ms_median": statistics.median(r["decrypt_ms"] for r in rows),
                    "detect_all_calls": rows[0]["reveal_detect_all_calls"],
                    "view_ms_per_frame": [r["view_ms_per_frame"] for r in rows],
                    "view_ms_per_frame_median": statistics.median(
                        [r["view_ms_per_frame"] for r in rows if r["view_ms_per_frame"] is not None] or [0]),
                    "loadavg1_range": [min(r["loadavg_before"][0] for r in rows),
                                       max(r["loadavg_after"][0] for r in rows)],
                }
            else:
                report["isolate"] = rows
    if (out / "simulate_results.json").exists():
        report["simulate_median_over_reps"] = json.loads((out / "simulate_results.json").read_text())[
            "median_over_reps"]
    (out / "summary.json").write_text(json.dumps(report, indent=1))
    print(f"{'condition':14} {'n':>2} {'mask p50':>9} {'p95':>8} {'p99':>8} {'held':>6} {'out fps':>8} "
          f"{'fresh':>6} {'backlog':>8} {'guard':>6} {'arc p50':>8} {'arc max':>7} {'others%':>7} {'load1':>11}")
    for key, c in live.items():
        m = c["mask_ms_pooled"]
        print(f"{key:14} {c['runs']:>2} {m['p50']:>9.1f} {m['p95']:>8.0f} {m['p99']:>8.0f} "
              f"{c['held_fraction_pooled']:>6.1%} {statistics.median(c['output_fps_per_run']):>8.2f} "
              f"{statistics.median(c['fresh_fps_per_run']):>6.2f} "
              f"{statistics.median(c['backlog_final_s_per_run'] or [0]):>8.1f} "
              f"{statistics.median(c['guard_reported_lag_max_s_per_run'] or [0]):>6.1f} "
              f"{c['arcface_ms_pooled'].get('p50', 0):>8.0f} "
              f"{max(c['arcface_concurrency_max_per_run']):>7} "
              f"{_fmt_others(c):>7} "
              f"{c['loadavg1_range'][0]:>5.0f}-{c['loadavg1_range'][1]:<5.0f}")
    return report


# ── main ─────────────────────────────────────────────────────────────────
def main() -> int:
    here = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=("live", "isolate", "reveal", "simulate", "summarize", "all"))
    ap.add_argument("--faces", type=Path, required=False, help="directory of portrait images (>= 3)")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--ml-dir", type=Path, default=here, help="ml-service directory whose code is timed")
    ap.add_argument("--resolutions", default="960x540,1280x720")
    ap.add_argument("--faces-count", default="1,2,3")
    ap.add_argument("--duration", type=float, default=60.0, help="seconds of source video per live run")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--resume", action="store_true",
                    help="live: skip runs already in live_results.json; reveal: append up to --reps repetitions")
    ap.add_argument("--profile", choices=("full", "mask_only"), default="full",
                    help="full = the production live path; mask_only = diagnostic (null encoders, no ArcFace task)")
    ap.add_argument("--isolate-seconds", type=float, default=20.0,
                    help="seconds of each clip timed one call at a time (isolate)")
    ap.add_argument("--reveal-resolution", default="960x540")
    ap.add_argument("--reveal-frames", type=int, default=60)
    ap.add_argument("--reveal-faces", type=int, default=3)
    ap.add_argument("--reveal-tag", default="", help="suffix for reveal_results<tag>.json")
    ap.add_argument("--no-view", action="store_true", help="reveal: skip the on-demand playback view render")
    ap.add_argument("--quiet-load", type=float, default=10.0,
                    help="quiet gate: max 1-min load average before a timed run")
    ap.add_argument("--quiet-others", type=float, default=300.0,
                    help="quiet gate: max %%CPU of all other processes (100 = one core) before a run; a run "
                         "during which others averaged more is flagged 'contended'")
    ap.add_argument("--quiet-max-wait", type=float, default=0.0,
                    help="quiet gate: seconds to wait for a quiet machine before each timed run (0 = no gate)")
    ap.add_argument("--quiet-poll", type=float, default=10.0, help="quiet gate: polling period (s)")
    ap.add_argument("--retry-contended", type=int, default=0,
                    help="live: rounds of re-running repetitions whose every attempt was contended")
    ap.add_argument("--factors", default="1,1.5,2,3,4,6,8,11.4,16")
    ap.add_argument("--sim-seconds", type=float, default=600.0)
    ap.add_argument("--sim-source", choices=("live", "isolate"), default="live",
                    help="per-frame costs from the live runs, or best-of-reps costs from isolate")
    ap.add_argument("--sim-overhead-ms", type=float, default=6.0,
                    help="isolate source: per-frame emit overhead added to every frame (ms)")
    args = ap.parse_args()
    args.out = args.out.resolve()
    args.ml_dir = args.ml_dir.resolve()
    (args.out / "logs").mkdir(parents=True, exist_ok=True)
    _prepare_env(args.out)
    logging.basicConfig(level=logging.WARNING)
    logging.getLogger().setLevel(logging.INFO)
    for h in list(logging.getLogger().handlers):
        if isinstance(h, logging.StreamHandler) and not isinstance(h, logging.FileHandler):
            h.setLevel(logging.ERROR)  # keep stdout for the summaries

    rp, FaceEngine = _import_ml(args.ml_dir)
    try:
        from ffmpeg_bin import ffmpeg
    except ImportError:  # versions before ffmpeg_bin.py resolve ffmpeg from PATH
        def ffmpeg() -> str:
            found = shutil.which("ffmpeg")
            if not found:
                raise SystemExit("ffmpeg not found on PATH")
            return found

    env = {
        "started": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "machine": platform.machine(), "platform": platform.platform(),
        "cpu": subprocess.run(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True,
                              text=True).stdout.strip() if sys.platform == "darwin" else platform.processor(),
        "logical_cpus": os.cpu_count(),
        "asyncio_default_executor_workers": _default_executor_workers(),
        "python": sys.version.split()[0],
        "opencv": cv2.__version__,
        "numpy": np.__version__,
        "ml_dir": str(args.ml_dir),
        "ml_code_sha": _git_sha(args.ml_dir),
        "bench_sha": _git_sha(Path(__file__).resolve().parent),
        "live_constants": {name: getattr(rp, name, None) for name in (
            "HAAR_SCALE_FACTOR", "HAAR_MIN_NEIGHBORS", "HAAR_MIN_SIZE", "INSIGHTFACE_BLUR_EVERY_N",
            "INSIGHTFACE_MIN_CONFIDENCE", "BLUR_PERSIST_FRAMES", "BLUR_PAD_RATIO", "LIVE_MASK_LAG_SEC")},
        "loadavg_start": _loadavg(),
        "uptime_start": _uptime(),
    }
    try:
        import onnxruntime
        import insightface
        env["onnxruntime"], env["insightface"] = onnxruntime.__version__, insightface.__version__
    except Exception:  # noqa: BLE001
        pass
    env_path = args.out / f"env{args.reveal_tag if args.command == 'reveal' else ''}_{args.command}.json"
    env_path.write_text(json.dumps(env, indent=1, default=str))

    if args.command in ("live", "isolate", "reveal", "all") and args.faces is None:
        raise SystemExit("--faces is required")
    engine = _engine(FaceEngine, args.faces) if args.command in ("live", "isolate", "reveal", "all") else None
    if args.command in ("live", "all"):
        cmd_live(args, rp, engine, ffmpeg())
    if args.command in ("isolate", "all"):
        cmd_isolate(args, rp, engine, ffmpeg())
    if args.command in ("reveal", "all"):
        cmd_reveal(args, rp, engine, ffmpeg())
    if args.command in ("simulate", "all"):
        cmd_simulate(args, rp)
    if args.command in ("summarize", "all"):
        cmd_summarize(args)
    env["finished"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    env["loadavg_end"], env["uptime_end"] = _loadavg(), _uptime()
    env_path.write_text(json.dumps(env, indent=1, default=str))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
