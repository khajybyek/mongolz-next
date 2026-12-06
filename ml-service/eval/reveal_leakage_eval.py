#!/usr/bin/env python3
"""Bystander leakage and target visibility in reveal output (thesis review 1.1/1.2).

Builds synthetic clips from face portraits (e.g. the StyleGAN3 set fetched by
``fetch_face_samples.py``): a reveal TARGET and one BYSTANDER walk across a
plain background. Ground-truth face boxes are known for every frame, so we can
count, per method:

* bystander leakage — bystander face-frames whose face region is left
  (partly) unmasked; the invariant is "no worse than normal playback";
* target visibility — target face-frames that are actually revealed.

A face-frame counts as "shown" at two thresholds: >= 50 % of its visible
pixels untouched (the original criterion) and the stricter >= 20 %. Every
rate is reported with a 95 % Wilson score interval (face-frames within a clip
are correlated, so treat the interval as optimistic).

Methods compared on identical clips, with the production detector
(InsightFace buffalo_l, det_size 320) and the production masker settings:

* ``live_pipeline`` — the recording / live-capture masker (FaceMasker.mask,
  no exemption) with the pipeline's settings (recording_pipeline constants).
  Reported as ``playback`` before 2026-12-06; renamed because stored
  recordings are NOT played back through these settings;
* ``playback_view`` — what an operator actually sees when a stored recording
  is played back: the on-demand view renderer's masker, built exactly as
  ``view_renderer.render_blurred_view`` builds it (Haar scale 1.05,
  minNeighbors 3, minSize 24, pad 0.35, every other setting — including
  merge IoU 0.4 — at the FaceMasker default);
* ``reveal_legacy`` — the reveal loop before the fix: identity match every
  10th frame, boxes reused in between, any cached box overlapping them exempt.
  Kept exactly as it was run, including its merge IoU of 0.4 (the fixed loop
  uses 0.7);
* ``reveal_fixed``  — the current loop: identity match on the masker's
  InsightFace frames (every 5th), exemption carried only through this frame's
  detections (FaceMasker.mask_reveal), dropped on any ambiguity; merge IoU 0.7.

Scenarios: ``cross`` (the two walk towards and past each other on one line)
and ``takeover`` (the bystander walks into the place the target just left).

Usage:
  python ml-service/eval/reveal_leakage_eval.py --faces <dir with >= 2 portraits> \
      --output reveal_leakage.json
Only aggregate numbers are written; no pixels or embeddings.
"""
from __future__ import annotations

import argparse
import json
import math
import statistics
import sys
import time
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from face_masker import FaceMasker  # noqa: E402
from recording_pipeline import (  # noqa: E402
    BLUR_PAD_RATIO,
    BLUR_PERSIST_FRAMES,
    HAAR_MIN_NEIGHBORS,
    HAAR_MIN_SIZE,
    HAAR_SCALE_FACTOR,
    INSIGHTFACE_BLUR_EVERY_N,
    INSIGHTFACE_MIN_CONFIDENCE,
)
from view_renderer import (  # noqa: E402
    _HAAR_MIN_NEIGHBORS as VIEW_HAAR_MIN_NEIGHBORS,
    _HAAR_MIN_SIZE as VIEW_HAAR_MIN_SIZE,
    _HAAR_SCALE as VIEW_HAAR_SCALE,
    _PAD_RATIO as VIEW_PAD_RATIO,
)

W, H, FACE, FRAMES = 960, 540, 150, 60
THRESHOLD = 0.45
SHOWN = 0.5  # a face-frame counts as shown when >= 50 % of its pixels are untouched
SHOWN_STRICT = 0.2  # stricter: >= 20 % of its visible pixels untouched
SHOWN_LEVELS = {"shown_ge_50": SHOWN, "shown_ge_20": SHOWN_STRICT}
WILSON_Z = 1.959963984540054  # two-sided 95 %
METHODS = ("live_pipeline", "playback_view", "reveal_legacy", "reveal_fixed")


def wilson_interval(k: int, n: int, z: float = WILSON_Z) -> list[float] | None:
    """95 % Wilson score interval for k successes in n trials (None when n = 0)."""
    if n <= 0:
        return None
    p = k / n
    denom = 1 + z * z / n
    centre = (p + z * z / (2 * n)) / denom
    half = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / denom
    return [round(max(0.0, centre - half), 4), round(min(1.0, centre + half), 4)]


def _rate(k: int, n: int) -> dict:
    return {"count": k, "rate": round(k / n, 4) if n else None, "wilson95": wilson_interval(k, n)}


def _face(path: Path) -> np.ndarray:
    img = cv2.imread(str(path))
    if img is None:
        raise SystemExit(f"cannot read {path.name}")
    h, w = img.shape[:2]
    s = min(h, w)
    crop = img[(h - s) // 2:(h + s) // 2, (w - s) // 2:(w + s) // 2]
    return cv2.resize(crop, (FACE, FACE), interpolation=cv2.INTER_AREA)


def _background() -> np.ndarray:
    y = np.linspace(70, 140, H, dtype=np.float32)[:, None]
    x = np.linspace(0, 30, W, dtype=np.float32)[None, :]
    g = (y + x).astype(np.uint8)
    return cv2.merge([g, g + 10, g + 20])


def _paths(scenario: str) -> tuple[list[tuple[int, int]], list[tuple[int, int]]]:
    """Top-left corners per frame for target and bystander."""
    y = (H - FACE) // 2
    t, b = [], []
    for i in range(FRAMES):
        f = i / (FRAMES - 1)
        if scenario == "cross":
            t.append((int(60 + f * (W - FACE - 120)), y))
            b.append((int(W - FACE - 60 - f * (W - FACE - 120)), y))
        else:  # takeover: target walks right; bystander walks into its start position
            t.append((int(80 + f * (W - FACE - 160)), y))
            b.append((80 if i >= FRAMES // 3 else -10_000, y))
    return t, b


def _clip(target: np.ndarray, bystander: np.ndarray, scenario: str):
    bg = _background()
    tp, bp = _paths(scenario)
    frames, gt_t, gt_b = [], [], []
    for (tx, ty), (bx, by) in zip(tp, bp):
        fr = bg.copy()
        boxes_b = None
        if bx >= 0:
            fr[by:by + FACE, bx:bx + FACE] = bystander
            boxes_b = (bx, by, bx + FACE, by + FACE)
        # Target drawn last: in front where they overlap.
        fr[ty:ty + FACE, tx:tx + FACE] = target
        frames.append(fr)
        gt_t.append((tx, ty, tx + FACE, ty + FACE))
        gt_b.append(boxes_b)
    return frames, gt_t, gt_b


def _visible_fraction(out: np.ndarray, src: np.ndarray, box, occluder=None) -> float:
    x1, y1, x2, y2 = box
    same = np.all(out[y1:y2, x1:x2] == src[y1:y2, x1:x2], axis=2)
    valid = np.ones_like(same, dtype=bool)
    if occluder is not None:  # bystander pixels hidden behind the target do not count
        ox1, oy1, ox2, oy2 = occluder
        ix1, iy1 = max(x1, ox1) - x1, max(y1, oy1) - y1
        ix2, iy2 = min(x2, ox2) - x1, min(y2, oy2) - y1
        if ix2 > ix1 and iy2 > iy1:
            valid[iy1:iy2, ix1:ix2] = False
    n = int(valid.sum())
    return float(same[valid].sum()) / n if n else 0.0


class _Matcher:
    def __init__(self, engine, target_emb: np.ndarray):
        self.engine, self.t = engine, target_emb

    def __call__(self, frame: np.ndarray):
        ok, enc = cv2.imencode(".jpg", frame)
        out = []
        for f in self.engine.detect_all(enc.tobytes()) if ok else []:
            if self.engine.cosine(f.embedding, self.t) >= THRESHOLD:
                out.append(tuple(int(v) for v in f.bbox))
        return out


def _reveal_masker(engine, *, fixed: bool) -> FaceMasker:
    # Same settings as RevealProcessor._selective_blur (before / after the fix).
    return FaceMasker(engine, haar_scale=1.05, haar_neighbors=3, haar_min_size=(20, 20),
                      pad_ratio=0.35, fail_closed=True, merge_iou=0.7 if fixed else 0.4)


def _live_pipeline_masker(engine) -> FaceMasker:
    # Same settings as the recording pipeline's live masker.
    return FaceMasker(engine, haar_scale=HAAR_SCALE_FACTOR, haar_neighbors=HAAR_MIN_NEIGHBORS,
                      haar_min_size=HAAR_MIN_SIZE, insight_every_n=INSIGHTFACE_BLUR_EVERY_N,
                      insight_min_confidence=INSIGHTFACE_MIN_CONFIDENCE,
                      persist_frames=BLUR_PERSIST_FRAMES, pad_ratio=BLUR_PAD_RATIO, fail_closed=True)


def _playback_view_masker(engine) -> FaceMasker:
    # Exactly as view_renderer.render_blurred_view builds it: only these five
    # arguments; insight cadence, confidence, persistence, max side and merge
    # IoU stay at the FaceMasker defaults.
    return FaceMasker(engine, haar_scale=VIEW_HAAR_SCALE, haar_neighbors=VIEW_HAAR_MIN_NEIGHBORS,
                      haar_min_size=VIEW_HAAR_MIN_SIZE, pad_ratio=VIEW_PAD_RATIO, fail_closed=True)


def run_method(method: str, engine, match: _Matcher, frames):
    outs, t0 = [], time.perf_counter()
    if method == "live_pipeline":
        m = _live_pipeline_masker(engine)
        outs = [m.mask(f) for f in frames]
    elif method == "playback_view":
        m = _playback_view_masker(engine)
        outs = [m.mask(f) for f in frames]
    elif method == "reveal_legacy":
        m, keep = _reveal_masker(engine, fixed=False), []
        for i, f in enumerate(frames):
            if i % 10 == 0:
                keep = match(f)
            outs.append(m.mask(f, keep))
    elif method == "reveal_fixed":
        m = _reveal_masker(engine, fixed=True)
        for i, f in enumerate(frames):
            matched = match(f) if (i == 0 or (i + 1) % 5 == 0) else None
            outs.append(m.mask_reveal(f, matched))
    else:
        raise ValueError(f"unknown method {method!r}")
    return outs, (time.perf_counter() - t0) / len(frames)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--faces", required=True, type=Path)
    ap.add_argument("--output", required=True, type=Path)
    a = ap.parse_args()
    files = sorted(p for p in a.faces.iterdir() if p.suffix.lower() in {".jpg", ".jpeg", ".png"})
    if len(files) < 2:
        raise SystemExit("need at least two portraits")
    pairs = [(files[i], files[i + 1]) for i in range(0, len(files) - 1, 2)]

    from face_engine import FaceEngine
    engine = FaceEngine()

    methods = METHODS
    agg = {s: {m: {"bystander_frames": 0, "target_frames": 0, "sec_per_frame": [],
                   "bystander": {lvl: 0 for lvl in SHOWN_LEVELS},
                   "target": {lvl: 0 for lvl in SHOWN_LEVELS}} for m in methods}
           for s in ("cross", "takeover")}
    skipped = 0
    for tp, bp in pairs:
        target, bystander = _face(tp), _face(bp)
        ok, enc = cv2.imencode(".jpg", target)
        faces = engine.detect_all(enc.tobytes()) if ok else []
        if not faces:
            skipped += 1
            continue
        match = _Matcher(engine, faces[0].embedding)
        for scenario in agg:
            frames, gt_t, gt_b = _clip(target, bystander, scenario)
            for method in methods:
                outs, spf = run_method(method, engine, match, frames)
                r = agg[scenario][method]
                r["sec_per_frame"].append(spf)
                for out, src, bt, bb in zip(outs, frames, gt_t, gt_b):
                    r["target_frames"] += 1
                    vis_t = _visible_fraction(out, src, bt)
                    for lvl, thr in SHOWN_LEVELS.items():
                        r["target"][lvl] += vis_t >= thr
                    if bb is not None:
                        r["bystander_frames"] += 1
                        vis_b = _visible_fraction(out, src, bb, occluder=bt)
                        for lvl, thr in SHOWN_LEVELS.items():
                            r["bystander"][lvl] += vis_b >= thr

    report = {"clips_per_scenario": len(pairs) - skipped, "frames_per_clip": FRAMES,
              "frame_size": [W, H], "face_px": FACE, "shown_threshold": SHOWN,
              "shown_thresholds": SHOWN_LEVELS, "interval": "wilson_95",
              "match_threshold": THRESHOLD, "skipped_pairs": skipped, "results": {}}
    for scenario, by_m in agg.items():
        report["results"][scenario] = {}
        for method, r in by_m.items():
            nb, nt = r["bystander_frames"], r["target_frames"]
            report["results"][scenario][method] = {
                # Original fields (>= 50 % untouched), kept for comparison with earlier runs.
                "bystander_leak_rate": round(r["bystander"]["shown_ge_50"] / max(1, nb), 4),
                "bystander_shown": r["bystander"]["shown_ge_50"], "bystander_frames": nb,
                "target_reveal_rate": round(r["target"]["shown_ge_50"] / max(1, nt), 4),
                # Both thresholds with 95 % Wilson intervals.
                "bystander": {"frames": nb, **{lvl: _rate(k, nb) for lvl, k in r["bystander"].items()}},
                "target": {"frames": nt, **{lvl: _rate(k, nt) for lvl, k in r["target"].items()}},
                "ms_per_frame_median": round(1000 * statistics.median(r["sec_per_frame"]), 1)
                if r["sec_per_frame"] else None,
            }
    a.output.write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
