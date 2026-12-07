#!/usr/bin/env python3
"""Bystander leakage and target visibility in reveal output (thesis RQ2).

RQ2: in an approved reveal output, is every person who was NOT named
protected at least as well as in normal playback?

Builds synthetic clips from face portraits (e.g. the StyleGAN3 set fetched by
``fetch_face_samples.py``): a reveal TARGET and one or two BYSTANDERS walk
across a background. Ground-truth face boxes are known for every frame, so we
can count, per method:

* bystander leakage — bystander face-frames whose face region is left
  (partly) unmasked; the invariant is "no worse than normal playback"
  (``playback_view``), checked per face-frame (paired) and in aggregate;
* target visibility — target face-frames that are actually revealed.

A face-frame counts as "shown" at two thresholds: >= 50 % of its VISIBLE
pixels untouched (the original criterion) and the stricter >= 20 %. Pixels of
a person hidden behind someone drawn in front do not count. Besides the whole
tile (hair, neck and background included) the face CORE — the InsightFace box
of the full-resolution portrait — is scored as well. Every rate carries a 95 %
Wilson score interval (face-frames within a clip are correlated, so treat it
as optimistic). Differences against ``playback_view`` are paired: exact
two-sided McNemar on the discordant face-frames (DESCRIPTIVE only: it treats
the correlated face-frames of a clip as independent), and a clip bootstrap
(10 000 resamples of the clips, seed 20261207) of the difference in shown
counts, which governs any significance claim. A continuous check counts the
face-frames on which a method leaves ANY larger untouched share of the
bystander than playback does. ``reveal`` is also paired against
``reveal_dec6`` (the render it replaces) and ``live_pipeline`` (the masker of
legacy baked recordings, which play a stored blurred MP4, not the view).

'Shown' measures untouched pixels, not recognisability, and has no minimum
visible area: the visible-tile fraction of every shown face-frame is reported.
The "restored region" of a method is the set of pixels it leaves untouched
that playback masks; its share of non-target ground-truth pixels is reported.
In this harness both renders see identical detections, so for ``reveal`` the
playback comparison is a construction check (the implementation equals or
exceeds playback masking outside the target's tight box); the front-crossing
scenarios are the adversarial test, because there a non-target's visible
pixels lie INSIDE the target's tight box.

Methods compared on identical clips, with the production detector
(InsightFace buffalo_l) and the production masker settings:

* ``live_pipeline`` — the recording / live-capture masker (FaceMasker.mask,
  no exemption) with the pipeline's settings (recording_pipeline constants).
  Reported as ``playback`` before 2026-12-06; renamed because stored
  recordings are NOT played back through these settings;
* ``playback_view`` — what an operator actually sees when a stored recording
  is played back: the on-demand view renderer's masker, built exactly as
  ``view_renderer.render_blurred_view`` builds it (Haar scale 1.05,
  minNeighbors 3, minSize 24, pad 0.35, every other setting — including
  merge IoU 0.4 — at the FaceMasker default);
* ``reveal_legacy`` — HISTORY: the reveal loop before the 2026-12 fixes:
  identity match every 10th frame, boxes reused in between, any cached box
  overlapping them exempt (merge IoU 0.4);
* ``reveal_dec6`` — HISTORY: the reveal render shipped on 2026-12-06 (#65),
  called ``reveal_fixed`` in the earlier reports. Exemption tracking as today
  (``FaceMasker.mask_reveal``, merge IoU 0.7) but an exempt target box was
  skipped together with its padding, so a bystander mostly hidden behind the
  target showed its visible sliver where playback masks it. Reproduced here
  by ``_Dec6RevealMasker`` (the replaced ``_render``, verbatim);
* ``reveal`` — the CURRENT production reveal, run through
  ``RevealProcessor._find_target_boxes`` and ``RevealProcessor._selective_blur``
  with the production match cadence: the playback render (a second cache at
  the view renderer's merge IoU) plus every other tracked face, then only the
  target's tight box minus every other tracked face's padded box copied back.

Every reveal method uses the production identity matcher
(``RevealProcessor._find_target_boxes``: 640-px JPEG, cosine >= 0.45).

Scenarios (``SCENARIOS``): ``cross`` and ``takeover`` (the original two),
the same at 96 and 64 px faces, ``cross`` on procedural clutter, with motion
blur + JPEG q40, with two bystanders (one behind the target, one in front),
with an augmented enrollment photo of the target, and three adversarial
crossings in which the bystander passes IN FRONT of the target (upright, and
rotated 90 / 180 degrees so the detectors rarely find it). Totals are given
over all scenarios and over distinct clip sets (``cross_aug_enroll`` re-uses
the ``cross`` clips; ``two_bystanders`` counts only its front bystander).

InsightFace ``detect_all`` is memoised per clip on the exact JPEG bytes (a
pure function of its input), so every method gets the detections its own
call would return; ``--no-memo`` makes every call. Haar runs with
``cv2.setNumThreads(1)``: OpenCV's threaded scan returns the same rectangles
in a thread-dependent order, which decides merge tie-breaks. Timings are
indicative only and are stored with the load averages around them.

Usage:
  python ml-service/eval/reveal_leakage_eval.py --faces <dir with >= 20 portraits> \\
      --output reveal_leakage.json [--markdown table.md] [--workers 4]
Only aggregate numbers are written; no pixels or embeddings.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import statistics
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from face_masker import FaceMasker, iou  # noqa: E402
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
SHOWN = 0.5  # a face-frame counts as shown when >= 50 % of its visible pixels are untouched
SHOWN_STRICT = 0.2  # stricter: >= 20 % of its visible pixels untouched
SHOWN_LEVELS = {"shown_ge_50": SHOWN, "shown_ge_20": SHOWN_STRICT}
VISIBLE_FLOOR = 0.25  # reported: shown face-frames with >= 25 % of the tile visible
WILSON_Z = 1.959963984540054  # two-sided 95 %
BOOT_RESAMPLES = 10_000
BOOT_SEED = 20261207
METHODS = ("live_pipeline", "playback_view", "reveal_legacy", "reveal_dec6", "reveal")
REFERENCE = "playback_view"
HISTORY = {"reveal_legacy": "reveal loop before the 2026-12 fixes",
           "reveal_dec6": "reveal render of 2026-12-06 (#65), reported as reveal_fixed until 2026-12-07"}
PROD_DETECT_EVERY = 5  # RevealProcessor.run: identity match on frame 0 and every (i + 1) % 5 == 0


# ── statistics ───────────────────────────────────────────────────────────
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


def mcnemar_exact(b: int, c: int) -> float:
    """Two-sided exact McNemar (binomial) p for b vs c discordant pairs."""
    n = b + c
    if n == 0:
        return 1.0
    tail = sum(math.comb(n, i) for i in range(min(b, c) + 1)) / 2 ** n
    return min(1.0, 2 * tail)


def clip_bootstrap(per_clip_a: list[int], per_clip_b: list[int], *, resamples: int = BOOT_RESAMPLES,
                   seed: int = BOOT_SEED) -> list[float] | None:
    """95 % percentile interval of sum(a) - sum(b) over clips resampled with replacement."""
    a, b = np.asarray(per_clip_a), np.asarray(per_clip_b)
    if len(a) == 0:
        return None
    idx = np.random.default_rng(seed).integers(0, len(a), (resamples, len(a)))
    d = a[idx].sum(1) - b[idx].sum(1)
    return [float(np.percentile(d, 2.5)), float(np.percentile(d, 97.5))]


# ── scenarios ────────────────────────────────────────────────────────────
@dataclass(frozen=True)
class Scenario:
    name: str
    kind: str  # cross | takeover | two_bystanders
    size: int = FACE
    background: str = "plain"  # plain | clutter
    degrade: str = "none"  # none | jpeg40_blur
    enroll: str = "identical"  # identical | augmented
    front: bool = False  # the bystander is drawn IN FRONT of the target
    rot: int = 0  # bystander sprite rotated clockwise by 0 / 90 / 180 degrees
    note: str = ""


SCENARIOS: tuple[Scenario, ...] = (
    Scenario("cross", "cross", note="the two walk towards and past each other on one line"),
    Scenario("takeover", "takeover", note="the bystander walks into the place the target just left"),
    Scenario("cross_96", "cross", 96, note="trajectory scaled with face size"),
    Scenario("takeover_96", "takeover", 96, note="trajectory scaled with face size"),
    Scenario("cross_64", "cross", 64, note="trajectory scaled with face size"),
    Scenario("takeover_64", "takeover", 64, note="trajectory scaled with face size"),
    Scenario("cross_clutter", "cross", background="clutter", note="procedural clutter, seed 3000+k"),
    Scenario("cross_jpeg40_blur", "cross", degrade="jpeg40_blur",
             note="5-sample 180-degree-shutter motion blur along the path, then JPEG q=40"),
    Scenario("two_bystanders", "two_bystanders",
             note="B behind the target (crosses ~f29.5); A in front, 25 px higher, enters at the right "
                  "edge on f10 and is level with the target on f42"),
    Scenario("cross_aug_enroll", "cross", enroll="augmented",
             note="target embedding from an augmented copy of the target tile, seed 5000+k"),
    # Adversarial (review 2): the bystander passes IN FRONT of the target, so
    # its visible pixels lie inside the target's tight detection box.
    Scenario("cross_front", "cross", front=True, note="cross with the bystander drawn in front of the target"),
    Scenario("cross_front_r90", "cross", front=True, rot=90,
             note="as cross_front, bystander rotated 90 degrees clockwise (rarely detected)"),
    Scenario("cross_front_r180", "cross", front=True, rot=180,
             note="as cross_front, bystander upside down (rarely detected)"),
)
# Scenarios that re-use another scenario's clips (same frames, other
# enrollment) and roles whose face-frames repeat another scenario's: left out
# of the "distinct" totals so no event is counted twice.
DUPLICATE_SCENARIOS = {"cross_aug_enroll": "cross"}
DISTINCT_ROLES = {"two_bystanders": ("front",)}
SCENARIO_BY_NAME = {s.name: s for s in SCENARIOS}


def _crop_square(img: np.ndarray) -> np.ndarray:
    h, w = img.shape[:2]
    s = min(h, w)
    return img[(h - s) // 2:(h + s) // 2, (w - s) // 2:(w + s) // 2]


def _face(path: Path, size: int = FACE) -> np.ndarray:
    img = cv2.imread(str(path))
    if img is None:
        raise SystemExit(f"cannot read {path.name}")
    return cv2.resize(_crop_square(img), (size, size), interpolation=cv2.INTER_AREA)


def _background() -> np.ndarray:
    y = np.linspace(70, 140, H, dtype=np.float32)[:, None]
    x = np.linspace(0, 30, W, dtype=np.float32)[None, :]
    g = (y + x).astype(np.uint8)
    return cv2.merge([g, g + 10, g + 20])


def _background_clutter(seed: int) -> np.ndarray:
    """Two-colour gradient at a random angle + Gaussian noise + 40 random
    (filled / outlined, alpha-blended) rectangles."""
    rng = np.random.default_rng(seed)
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    ang = rng.uniform(0, 2 * math.pi)
    t = xx * math.cos(ang) + yy * math.sin(ang)
    t = (t - t.min()) / max(1e-6, (t.max() - t.min()))
    c0 = rng.uniform(30, 220, 3).astype(np.float32)
    c1 = rng.uniform(30, 220, 3).astype(np.float32)
    img = c0[None, None, :] * (1 - t[..., None]) + c1[None, None, :] * t[..., None]
    img += rng.normal(0, 10, img.shape).astype(np.float32)
    img = np.clip(img, 0, 255).astype(np.uint8)
    for _ in range(40):
        rw, rh = int(rng.integers(15, 220)), int(rng.integers(15, 220))
        x0, y0 = int(rng.integers(-rw // 2, W - rw // 2)), int(rng.integers(-rh // 2, H - rh // 2))
        color = tuple(int(c) for c in rng.integers(0, 256, 3))
        alpha = float(rng.uniform(0.35, 0.9))
        overlay = img.copy()
        thick = -1 if rng.random() < 0.6 else int(rng.integers(2, 7))
        cv2.rectangle(overlay, (x0, y0), (x0 + rw, y0 + rh), color, thick)
        img = cv2.addWeighted(overlay, alpha, img, 1 - alpha, 0)
    return img


def _positions(kind: str, size: int, u: float) -> dict[str, tuple[float, float] | None]:
    """Top-left corners at (possibly fractional) frame u. For 150 px faces
    these are the original cross / takeover paths; other sizes scale the
    trajectory about the frame centre (same motion per frame relative to the
    face width)."""
    f = u / (FRAMES - 1)
    y = (H - size) // 2
    c = (W - size) / 2
    out: dict[str, tuple[float, float] | None] = {}
    if kind in ("cross", "two_bystanders"):
        a = 345 * size / 150
        out["target"] = (c - a + f * (2 * a), y)
        out["bystander"] = (c + a - f * (2 * a), y)
        if kind == "two_bystanders":
            ic, u_enter = 42, 10
            tx_c = c - a + (ic / (FRAMES - 1)) * (2 * a)
            v = (W - size - tx_c) / (ic - u_enter)
            out["front"] = (tx_c + (ic - u) * v, y - size // 6) if u >= u_enter else None
    elif kind == "takeover":
        a = 325 * size / 150
        out["target"] = (c - a + f * (2 * a), y)
        out["bystander"] = (c - a, y) if u >= FRAMES // 3 else None
    else:
        raise ValueError(kind)
    return out


def z_order(kind: str, front: bool = False) -> list[str]:
    """Drawing order, first to last (the last is in front)."""
    if kind == "two_bystanders":
        return ["bystander", "target", "front"]
    return ["target", "bystander"] if front else ["bystander", "target"]


_ROTATIONS = {90: cv2.ROTATE_90_CLOCKWISE, 180: cv2.ROTATE_180}


def rotate_box_frac(box: tuple[float, float, float, float], rot: int) -> tuple[float, float, float, float]:
    """A box in fractions of a square image, after rotating the image clockwise."""
    x1, y1, x2, y2 = box
    if rot == 0:
        return box
    if rot == 90:
        return (1 - y2, x1, 1 - y1, x2)
    if rot == 180:
        return (1 - x2, 1 - y2, 1 - x1, 1 - y1)
    raise ValueError(rot)


def pair_for(k: int, files: list[Path], kind: str) -> dict[str, Path]:
    """Clip k: target = face 2k, bystander = face 2k+1; the front bystander of
    'two_bystanders' is face (2k+3) mod n."""
    roles = {"target": files[2 * k], "bystander": files[2 * k + 1]}
    if kind == "two_bystanders":
        roles["front"] = files[(2 * k + 3) % len(files)]
    return roles


def _ipos(p):
    return None if p is None else (int(p[0]), int(p[1]))


def make_clip(scn: Scenario, k: int, files: list[Path]):
    """Frames, per-frame ground-truth boxes {role: box | None} and the sprites."""
    roles = pair_for(k, files, scn.kind)
    sprites = {r: _face(p, scn.size) for r, p in roles.items()}
    if scn.rot:
        sprites["bystander"] = cv2.rotate(sprites["bystander"], _ROTATIONS[scn.rot])
    bg = _background() if scn.background == "plain" else _background_clutter(3000 + k)
    order = [r for r in z_order(scn.kind, scn.front) if r in roles]

    def paste(fr, r, p):
        x, y = p
        s = scn.size
        assert 0 <= x and x + s <= W and 0 <= y and y + s <= H, (x, y, s)
        fr[y:y + s, x:x + s] = sprites[r]

    frames, gt = [], []
    for i in range(FRAMES):
        pos = {r: _ipos(p) for r, p in _positions(scn.kind, scn.size, i).items()}
        if scn.degrade == "jpeg40_blur":
            acc = np.zeros(bg.shape, np.float32)
            shutter = (0.0, 0.125, 0.25, 0.375, 0.5)
            for t in shutter:
                ps = {r: _ipos(p) for r, p in _positions(scn.kind, scn.size, max(0.0, i - t)).items()}
                fr = bg.copy()
                for r in order:
                    p = ps.get(r) if ps.get(r) is not None else pos.get(r)
                    if pos.get(r) is not None and p is not None:
                        paste(fr, r, p)
                acc += fr
            fr = np.clip(np.round(acc / len(shutter)), 0, 255).astype(np.uint8)
            ok, enc = cv2.imencode(".jpg", fr, [cv2.IMWRITE_JPEG_QUALITY, 40])
            assert ok
            fr = cv2.imdecode(enc, cv2.IMREAD_COLOR)
        else:
            fr = bg.copy()
            for r in order:
                if pos.get(r) is not None:
                    paste(fr, r, pos[r])
        frames.append(fr)
        gt.append({r: None if pos.get(r) is None else
                   (pos[r][0], pos[r][1], pos[r][0] + scn.size, pos[r][1] + scn.size) for r in roles})
    return frames, gt, sprites, roles


def augmented_enrollment_image(target_tile: np.ndarray, seed: int) -> tuple[np.ndarray, dict]:
    """Horizontal flip + rotation of ±(4..8)° + brightness/contrast change +
    downscale (to 40-55 %) → upscale, all seeded."""
    rng = np.random.default_rng(seed)
    img = cv2.flip(target_tile, 1)
    ang = float(rng.uniform(4.0, 8.0)) * (1 if rng.random() < 0.5 else -1)
    h, w = img.shape[:2]
    m = cv2.getRotationMatrix2D((w / 2, h / 2), ang, 1.0)
    img = cv2.warpAffine(img, m, (w, h), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REFLECT_101)
    alpha = float(rng.uniform(0.75, 1.25))
    beta = float(rng.uniform(-25, 25))
    img = cv2.convertScaleAbs(img, alpha=alpha, beta=beta)
    sc = float(rng.uniform(0.40, 0.55))
    small = cv2.resize(img, (max(8, int(w * sc)), max(8, int(h * sc))), interpolation=cv2.INTER_AREA)
    img = cv2.resize(small, (w, h), interpolation=cv2.INTER_LINEAR)
    return img, {"rot_deg": round(ang, 2), "contrast": round(alpha, 3), "brightness": round(beta, 1),
                 "down_scale": round(sc, 3)}


# ── metrics ──────────────────────────────────────────────────────────────
def visible_masks(gt_frame: dict, order: list[str], size: int, core: dict) -> dict:
    """Per role on the frame: (tile box, visible mask, visible core mask),
    tile-local. Pixels hidden behind a role drawn later do not count."""
    out = {}
    present = [r for r in order if gt_frame.get(r) is not None]
    for i, r in enumerate(present):
        x1, y1, x2, y2 = gt_frame[r]
        vis = np.ones((y2 - y1, x2 - x1), bool)
        for q in present[i + 1:]:
            ox1, oy1, ox2, oy2 = gt_frame[q]
            ix1, iy1 = max(x1, ox1) - x1, max(y1, oy1) - y1
            ix2, iy2 = min(x2, ox2) - x1, min(y2, oy2) - y1
            if ix2 > ix1 and iy2 > iy1:
                vis[iy1:iy2, ix1:ix2] = False
        cx1, cy1, cx2, cy2 = core[r]
        cm = np.zeros_like(vis)
        cm[int(round(cy1 * size)):int(round(cy2 * size)), int(round(cx1 * size)):int(round(cx2 * size))] = True
        out[r] = ((x1, y1, x2, y2), vis, cm & vis)
    return out


def _untouched_share(out: np.ndarray, src: np.ndarray, box, valid: np.ndarray) -> float:
    x1, y1, x2, y2 = box
    same = np.all(out[y1:y2, x1:x2] == src[y1:y2, x1:x2], axis=2)
    n = int(valid.sum())
    return float(same[valid].sum()) / n if n else 0.0


def _visible_fraction(out: np.ndarray, src: np.ndarray, box, occluder=None) -> float:
    """Untouched share of ``box`` (pixels behind ``occluder`` excluded)."""
    x1, y1, x2, y2 = box
    valid = np.ones((y2 - y1, x2 - x1), bool)
    if occluder is not None:
        ox1, oy1, ox2, oy2 = occluder
        ix1, iy1 = max(x1, ox1) - x1, max(y1, oy1) - y1
        ix2, iy2 = min(x2, ox2) - x1, min(y2, oy2) - y1
        if ix2 > ix1 and iy2 > iy1:
            valid[iy1:iy2, ix1:ix2] = False
    return _untouched_share(out, src, box, valid)


# ── maskers ──────────────────────────────────────────────────────────────
class _MemoEngine:
    """FaceEngine with ``detect_all`` memoised on the exact JPEG bytes."""

    def __init__(self, engine, memo: bool = True):
        self.engine, self.memo, self.calls = engine, memo, 0
        self._cache: dict = {}

    def detect_all(self, jpeg: bytes):
        if not self.memo:
            self.calls += 1
            return self.engine.detect_all(jpeg)
        key = hashlib.blake2b(jpeg, digest_size=16).digest()
        if key not in self._cache:
            self.calls += 1
            self._cache[key] = self.engine.detect_all(jpeg)
        return self._cache[key]

    def cosine(self, a, b) -> float:
        return self.engine.cosine(a, b)

    def clear(self) -> None:
        self._cache.clear()


class _Dec6RevealMasker(FaceMasker):
    """HISTORY: the reveal ``_render`` of 2026-12-06, verbatim: an exempt
    target box is skipped together with its padding."""

    def _render(self, frame, boxes, keep, keep_iou, *, exclusive=False):
        if not exclusive:
            return super()._render(frame, boxes, keep, keep_iou)
        from recording_pipeline import _cubist_anonymize

        if self.fail_closed and self._masking_unavailable:
            return np.zeros_like(frame)
        if not boxes:
            return frame
        h, w = frame.shape[:2]
        out = frame.copy()
        exempt: set[int] = set()
        if keep:
            others = [f for f in self.last_fresh if all(iou(f, kb) <= keep_iou for kb in keep)]
            owned = self._reveal_owned
            for idx, (b, _t, _r) in enumerate(boxes):
                k = max((iou(b, kb) for kb in keep), default=0.0)
                own = k > 0.7 or (k > keep_iou and any(iou(b, o) > 0.9 for o in owned))
                if own and all(iou(b, f) < k for f in others):
                    exempt.add(idx)
        self._reveal_owned = [boxes[i][0] for i in exempt]
        for idx, ((x1, y1, x2, y2), _ttl, tier) in enumerate(boxes):
            if idx in exempt:
                continue
            bw, bh = x2 - x1, y2 - y1
            pad_x, pad_y = int(bw * self.pad_ratio), int(bh * self.pad_ratio)
            x1p, y1p = max(0, x1 - pad_x), max(0, y1 - pad_y)
            x2p, y2p = min(w, x2 + pad_x), min(h, y2 + pad_y)
            if x2p - x1p < 8 or y2p - y1p < 8:
                continue
            roi = out[y1p:y2p, x1p:x2p]
            if roi.size == 0:
                continue
            cx, cy = (x1 + x2) // 2, (y1 + y2) // 2
            seed = (cx >> 5) * 7919 + (cy >> 5) * 31
            try:
                out[y1p:y2p, x1p:x2p] = _cubist_anonymize(roi, seed=seed, privacy_tier=tier)
            except Exception:  # noqa: BLE001
                if not self.fail_closed:
                    raise
                return np.zeros_like(frame)
        return out


def _historic_reveal_masker(engine, *, dec6: bool) -> FaceMasker:
    # RevealProcessor._selective_blur settings before 2026-12-07.
    cls = _Dec6RevealMasker if dec6 else FaceMasker
    return cls(engine, haar_scale=1.05, haar_neighbors=3, haar_min_size=(20, 20),
               pad_ratio=0.35, fail_closed=True, merge_iou=0.7 if dec6 else 0.4)


def _reveal_masker(engine, *, fixed: bool) -> FaceMasker:
    """Backward-compatible name: fixed=True → reveal_dec6, False → reveal_legacy."""
    return _historic_reveal_masker(engine, dec6=fixed)


def _live_pipeline_masker(engine) -> FaceMasker:
    return FaceMasker(engine, haar_scale=HAAR_SCALE_FACTOR, haar_neighbors=HAAR_MIN_NEIGHBORS,
                      haar_min_size=HAAR_MIN_SIZE, insight_every_n=INSIGHTFACE_BLUR_EVERY_N,
                      insight_min_confidence=INSIGHTFACE_MIN_CONFIDENCE,
                      persist_frames=BLUR_PERSIST_FRAMES, pad_ratio=BLUR_PAD_RATIO, fail_closed=True)


def _playback_view_masker(engine) -> FaceMasker:
    # Exactly as view_renderer.render_blurred_view builds it.
    return FaceMasker(engine, haar_scale=VIEW_HAAR_SCALE, haar_neighbors=VIEW_HAAR_MIN_NEIGHBORS,
                      haar_min_size=VIEW_HAAR_MIN_SIZE, pad_ratio=VIEW_PAD_RATIO, fail_closed=True)


def _processor(engine):
    """A RevealProcessor with only what _find_target_boxes / _selective_blur use."""
    from reveal_job import RevealProcessor

    rp = RevealProcessor.__new__(RevealProcessor)
    rp.engine = engine
    return rp


def run_method(method: str, engine, target_emb, frames):
    """Run one method over a clip like the production loops. Returns the output
    frames and the seconds per frame."""
    if method not in METHODS:
        raise ValueError(f"unknown method {method!r}")
    outs, t0 = [], time.perf_counter()
    rp = _processor(engine)

    def match(f):
        return rp._find_target_boxes(f, [target_emb], THRESHOLD)

    if method == "live_pipeline":
        m = _live_pipeline_masker(engine)
        outs = [m.mask(f) for f in frames]
    elif method == "playback_view":
        m = _playback_view_masker(engine)
        outs = [m.mask(f) for f in frames]
    elif method == "reveal_legacy":
        m, keep = _historic_reveal_masker(engine, dec6=False), []
        for i, f in enumerate(frames):
            if i % 10 == 0:
                keep = match(f)
            outs.append(m.mask(f, keep))
    elif method == "reveal_dec6":
        m = _historic_reveal_masker(engine, dec6=True)
        for i, f in enumerate(frames):
            matched = match(f) if (i == 0 or (i + 1) % PROD_DETECT_EVERY == 0) else None
            outs.append(m.mask_reveal(f, matched))
    else:  # reveal: the production code path
        for i, f in enumerate(frames):
            matched = match(f) if (i == 0 or (i + 1) % PROD_DETECT_EVERY == 0) else None
            outs.append(rp._selective_blur(f, matched, identify=True))
    return outs, (time.perf_counter() - t0) / max(1, len(frames))


# ── one clip ─────────────────────────────────────────────────────────────
_ENGINE = None


def _engine(memo: bool) -> _MemoEngine:
    global _ENGINE
    if _ENGINE is None:
        cv2.setNumThreads(1)
        import logging
        import warnings

        logging.disable(logging.WARNING)
        warnings.filterwarnings("ignore", category=FutureWarning)
        from face_engine import FaceEngine

        _ENGINE = _MemoEngine(FaceEngine(), memo=memo)
    return _ENGINE


def _structural_anonymiser() -> None:
    """``--structural``: every painted pixel becomes 255 and source frames are
    clipped to 254, so 'untouched' means exactly 'not painted'. A cubist
    mosaic can reproduce a source pixel by chance (often on the smooth
    background), which adds noise to the any-excess counts of a real run."""
    import recording_pipeline

    recording_pipeline._cubist_anonymize = lambda roi, seed=0, privacy_tier="standard": np.full_like(roi, 255)


def _core_box(engine, path: Path) -> tuple[float, float, float, float]:
    """The face core: the largest InsightFace box on the full-resolution square
    crop, as fractions of the crop (fallback: the central 50 %)."""
    crop = _crop_square(cv2.imread(str(path)))
    s = crop.shape[0]
    ok, enc = cv2.imencode(".jpg", crop)
    faces = engine.detect_all(enc.tobytes()) if ok else []
    if not faces:
        return (0.25, 0.25, 0.75, 0.75)
    f = max(faces, key=lambda d: (d.bbox[2] - d.bbox[0]) * (d.bbox[3] - d.bbox[1]))
    x1, y1, x2, y2 = (float(v) / s for v in f.bbox)
    return (max(0.0, x1), max(0.0, y1), min(1.0, x2), min(1.0, y2))


def _enroll(engine, img):
    ok, enc = cv2.imencode(".jpg", img)
    faces = engine.detect_all(enc.tobytes()) if ok else []
    return faces[0].embedding if faces else None


def run_clip(args) -> dict:
    """Every method on clip k of a scenario; per-face-frame untouched shares."""
    scn_name, k, faces_dir, methods, memo, *rest = args
    structural = bool(rest and rest[0])
    scn = SCENARIO_BY_NAME[scn_name]
    eng = _engine(memo)
    eng.clear()
    if structural:
        _structural_anonymiser()
    files = sorted(p for p in Path(faces_dir).iterdir() if p.suffix.lower() in {".jpg", ".jpeg", ".png"})
    frames, gt, sprites, roles = make_clip(scn, k, files)
    if structural:
        frames = [np.minimum(f, 254) for f in frames]
    core = {r: _core_box(eng, p) for r, p in roles.items()}
    if scn.rot:
        core["bystander"] = rotate_box_frac(core["bystander"], scn.rot)
    order = [r for r in z_order(scn.kind, scn.front) if r in roles]
    vms = [visible_masks(g, order, scn.size, core) for g in gt]
    rec = {"scenario": scn_name, "k": k, "roles": {r: p.name for r, p in roles.items()}, "methods": {}}
    emb = _enroll(eng, sprites["target"])
    if scn.enroll == "augmented" and emb is not None:
        img, meta = augmented_enrollment_image(sprites["target"], 5000 + k)
        aug = _enroll(eng, img)
        if aug is not None:
            meta["cos_to_identical_enrollment"] = round(eng.cosine(aug, emb), 4)
        rec["enroll"] = meta
        emb = aug
    if emb is None:
        rec["skipped"] = True
        return rec
    # Frame-coordinate visible masks: the target, and every other person.
    tgt_px, other_px = [], []
    for vm in vms:
        t_m, o_m = np.zeros((H, W), bool), np.zeros((H, W), bool)
        for r, (box, vis, _c) in vm.items():
            x1, y1, x2, y2 = box
            (t_m if r == "target" else o_m)[y1:y2, x1:x2] |= vis
        tgt_px.append(t_m)
        other_px.append(o_m)
    pb_untouched = None
    for method in sorted(methods, key=lambda m: m != REFERENCE):  # playback first
        load0 = os.getloadavg()
        outs, spf = run_method(method, eng, emb, frames)
        untouched = [np.all(out == src, axis=2) for out, src in zip(outs, frames)]
        restored = None
        if method == REFERENCE:
            pb_untouched = untouched
        elif pb_untouched is not None:
            # "Restored" = left untouched by this method but masked by playback.
            restored = {"px": 0, "nontarget_px": 0, "target_px": 0, "frames_with_nontarget": 0}
            for un, pu, tm, om in zip(untouched, pb_untouched, tgt_px, other_px):
                rs = un & ~pu
                n_o = int((rs & om).sum())
                restored["px"] += int(rs.sum())
                restored["nontarget_px"] += n_o
                restored["target_px"] += int((rs & tm).sum())
                restored["frames_with_nontarget"] += int(n_o > 0)
        del untouched
        rows = []
        for out, src, vm in zip(outs, frames, vms):
            t_box, t_vis, t_core = vm["target"]
            row = {"t": [_untouched_share(out, src, t_box, t_vis), _untouched_share(out, src, t_box, t_core)],
                   "b": []}
            for r in order:
                if r == "target" or r not in vm:
                    continue
                b_box, b_vis, b_core = vm[r]
                row["b"].append([r, _untouched_share(out, src, b_box, b_vis),
                                 _untouched_share(out, src, b_box, b_core), int(b_vis.sum()), int(b_core.sum())])
            rows.append(row)
        rec["methods"][method] = {"rows": rows, "sec_per_frame": spf, "load_before": load0,
                                  "load_after": os.getloadavg(), "restored_vs_playback": restored}
    rec["detector_calls"] = eng.calls
    return rec


# ── aggregation ──────────────────────────────────────────────────────────
def _bystander_arrays(clips, method, roles=None):
    """Per clip: arrays (tile share, core share, visible core px, visible tile px)
    over bystander face-frames (only ``roles`` when given)."""
    out = []
    for rec in clips:
        t, c, nc, nv = [], [], [], []
        for row in rec["methods"][method]["rows"]:
            for r, tile, core, nvis, ncore in row["b"]:
                if roles is not None and r not in roles:
                    continue
                t.append(tile)
                c.append(core)
                nc.append(ncore)
                nv.append(nvis)
        out.append((np.array(t), np.array(c), np.array(nc), np.array(nv)))
    return out


def _paired(bt, ref) -> dict:
    """Paired bystander comparison of a method (bt) against a reference (ref).

    The exact McNemar test treats face-frames as independent; face-frames of
    one clip are correlated, so it is DESCRIPTIVE. Significance: the clip
    bootstrap interval of the difference in shown counts."""
    paired = {}
    for lvl, thr in SHOWN_LEVELS.items():
        b = int(sum(int(((x[0] >= thr) & (r[0] < thr)).sum()) for x, r in zip(bt, ref)))
        c = int(sum(int(((x[0] < thr) & (r[0] >= thr)).sum()) for x, r in zip(bt, ref)))
        m_c = [int((x[0] >= thr).sum()) for x in bt]
        p_c = [int((r[0] >= thr).sum()) for r in ref]
        paired[lvl] = {"reveal_only": b, "playback_only": c, "method_only": b, "reference_only": c,
                       "mcnemar_exact_p_descriptive": round(mcnemar_exact(b, c), 6),
                       "mcnemar_exact_p": round(mcnemar_exact(b, c), 6),
                       "diff_count": sum(m_c) - sum(p_c), "bootstrap95_diff_count": clip_bootstrap(m_c, p_c)}
    excess_t = [x[0] - r[0] for x, r in zip(bt, ref)]
    excess_c = [np.where(x[2] > 0, x[1] - r[1], 0.0) for x, r in zip(bt, ref)]
    paired["any_excess"] = {
        "tile_face_frames": int(sum(int((e > 0).sum()) for e in excess_t)),
        "tile_max": round(float(max((e.max() for e in excess_t if len(e)), default=0.0)), 4),
        "core_face_frames": int(sum(int((e > 0).sum()) for e in excess_c)),
        "core_max": round(float(max((e.max() for e in excess_c if len(e)), default=0.0)), 4)}
    return paired


def _shown_area(bt, size: int) -> dict:
    """How much of the bystander was visible on its shown face-frames: a
    'shown' face-frame may be an 11-px sliver."""
    out = {}
    tile = float(size * size)
    for lvl, thr in SHOWN_LEVELS.items():
        frac, core = [], 0
        for x in bt:
            sel = x[0] >= thr
            frac.extend((x[3][sel] / tile).tolist())
            core += int(((x[2] > 0) & sel).sum())
        q = (np.percentile(frac, [0, 25, 50, 75, 100]).round(3).tolist() if frac else None)
        out[lvl] = {"count": len(frac), "visible_tile_frac_q0_25_50_75_100": q,
                    "with_visible_core": core,
                    "with_visible_tile_ge_25pct": int(sum(f >= VISIBLE_FLOOR for f in frac))}
    return out



def _paired_references(method: str, methods) -> list[str]:
    refs = [REFERENCE] if method != REFERENCE else []
    if method == "reveal":
        refs += [m for m in ("reveal_dec6", "live_pipeline") if m in methods]
    return refs


def summarize(clips: list[dict], method: str, methods=METHODS) -> dict:
    scn = SCENARIO_BY_NAME[clips[0]["scenario"]] if clips else None
    bt = _bystander_arrays(clips, method)
    nb = int(sum(len(x[0]) for x in bt))
    res: dict = {"bystander": {"frames": nb}}
    for lvl, thr in SHOWN_LEVELS.items():
        per_clip = [int((x[0] >= thr).sum()) for x in bt]
        res["bystander"][lvl] = {**_rate(sum(per_clip), nb), "per_clip": per_clip}
    roles = sorted({r for rec in clips for row in rec["methods"][method]["rows"] for r, *_ in row["b"]})
    res["bystander"]["by_role"] = {}
    for role in roles:
        br = _bystander_arrays(clips, method, (role,))
        d = {"frames": int(sum(len(x[0]) for x in br))}
        for lvl, thr in SHOWN_LEVELS.items():
            d[lvl] = int(sum(int((x[0] >= thr).sum()) for x in br))
        if method != REFERENCE:
            p = _paired(br, _bystander_arrays(clips, REFERENCE, (role,)))
            d["reveal_only"] = {lvl: p[lvl]["reveal_only"] for lvl in SHOWN_LEVELS}
        res["bystander"]["by_role"][role] = d
    if scn is not None:
        res["bystander"]["shown_visible_area"] = _shown_area(bt, scn.size)
    for ref in _paired_references(method, methods):
        res[f"paired_vs_{ref}"] = _paired(bt, _bystander_arrays(clips, ref))
    restored = [rec["methods"][method].get("restored_vs_playback") for rec in clips]
    if restored and all(r is not None for r in restored):
        tot = {k: int(sum(r[k] for r in restored)) for k in restored[0]}
        tot["nontarget_share"] = round(tot["nontarget_px"] / tot["px"], 4) if tot["px"] else None
        res["restored_vs_playback"] = tot
    ncv = int(sum(int((x[2] > 0).sum()) for x in bt))
    res["bystander_core"] = {"frames_with_visible_core": ncv}
    for lvl, thr in SHOWN_LEVELS.items():
        res["bystander_core"][lvl] = _rate(int(sum(int(((x[1] >= thr) & (x[2] > 0)).sum()) for x in bt)), ncv)
    tt = [np.array([row["t"] for row in rec["methods"][method]["rows"]]) for rec in clips]
    nt = int(sum(len(x) for x in tt))
    res["target"] = {"frames": nt}
    for name, col, thr in (("tile_ge50", 0, .5), ("core_ge50", 1, .5), ("core_ge90", 1, .9)):
        per_clip = [int((x[:, col] >= thr).sum()) for x in tt]
        res["target"][name] = {**_rate(sum(per_clip), nt), "per_clip": per_clip}
    if method != "reveal_dec6" and method.startswith("reveal") and "reveal_dec6" in methods:
        tr = [np.array([row["t"] for row in rec["methods"]["reveal_dec6"]["rows"]]) for rec in clips]
        pv = {}
        for name, col, thr in (("tile_ge50", 0, .5), ("core_ge50", 1, .5), ("core_ge90", 1, .9)):
            lost = int(sum(int(((y[:, col] >= thr) & (x[:, col] < thr)).sum()) for x, y in zip(tt, tr)))
            gained = int(sum(int(((x[:, col] >= thr) & (y[:, col] < thr)).sum()) for x, y in zip(tt, tr)))
            m_c = [int((x[:, col] >= thr).sum()) for x in tt]
            d_c = [int((y[:, col] >= thr).sum()) for y in tr]
            pv[name] = {"method": sum(m_c), "reveal_dec6": sum(d_c), "lost": lost, "gained": gained,
                        "mcnemar_exact_p": round(mcnemar_exact(lost, gained), 6),
                        "bootstrap95_diff_count": clip_bootstrap(m_c, d_c)}
        res["target"]["paired_vs_reveal_dec6"] = pv
    spf = [rec["methods"][method]["sec_per_frame"] for rec in clips]
    loads = [v for rec in clips for v in (rec["methods"][method]["load_before"][0],
                                         rec["methods"][method]["load_after"][0])]
    res["ms_per_frame_median"] = round(1000 * statistics.median(spf), 1)
    res["load_1min_range"] = [round(min(loads), 1), round(max(loads), 1)]
    return res


def _totals(results: dict, m: str, methods, *, distinct: bool) -> dict:
    t = {"bystander_frames": 0, "target_frames": 0, "reveal_only": {lvl: 0 for lvl in SHOWN_LEVELS},
         "shown": {lvl: 0 for lvl in SHOWN_LEVELS}, "playback_shown": {lvl: 0 for lvl in SHOWN_LEVELS},
         "any_excess_tile": 0, "any_excess_core": 0, "target_tile_ge50": 0, "target_core_ge50": 0,
         "target_core_ge90": 0, "invariant_per_face_frame": True, "invariant_aggregate": True,
         "scenarios": []}
    for ref in _paired_references(m, methods):
        if ref != REFERENCE:
            t[f"vs_{ref}"] = {"method_only": {lvl: 0 for lvl in SHOWN_LEVELS},
                              "reference_only": {lvl: 0 for lvl in SHOWN_LEVELS}, "any_excess_tile": 0}
    restored = {"px": 0, "nontarget_px": 0, "target_px": 0, "frames_with_nontarget": 0}
    have_restored = False
    for scn, by_m in results.items():
        if distinct and scn in DUPLICATE_SCENARIOS:
            continue
        t["scenarios"].append(scn)
        r, p = by_m[m], by_m[REFERENCE]
        t["target_frames"] += r["target"]["frames"]
        for name in ("tile_ge50", "core_ge50", "core_ge90"):
            t[f"target_{name}"] += r["target"][name]["count"]
        roles = DISTINCT_ROLES.get(scn) if distinct else None
        if roles is None:
            rb, pb = r["bystander"], p["bystander"]
            t["bystander_frames"] += rb["frames"]
            shown = {lvl: rb[lvl]["count"] for lvl in SHOWN_LEVELS}
            pshown = {lvl: pb[lvl]["count"] for lvl in SHOWN_LEVELS}
            ro = ({lvl: r["paired_vs_playback_view"][lvl]["reveal_only"] for lvl in SHOWN_LEVELS}
                  if m != REFERENCE else None)
        else:
            rr = [r["bystander"]["by_role"][x] for x in roles if x in r["bystander"]["by_role"]]
            pr = [p["bystander"]["by_role"][x] for x in roles if x in p["bystander"]["by_role"]]
            t["bystander_frames"] += sum(x["frames"] for x in rr)
            shown = {lvl: sum(x[lvl] for x in rr) for lvl in SHOWN_LEVELS}
            pshown = {lvl: sum(x[lvl] for x in pr) for lvl in SHOWN_LEVELS}
            ro = ({lvl: sum(x["reveal_only"][lvl] for x in rr) for lvl in SHOWN_LEVELS}
                  if m != REFERENCE else None)
        for lvl in SHOWN_LEVELS:
            t["shown"][lvl] += shown[lvl]
            t["playback_shown"][lvl] += pshown[lvl]
            if shown[lvl] > pshown[lvl]:
                t["invariant_aggregate"] = False
            if ro is not None:
                t["reveal_only"][lvl] += ro[lvl]
                if ro[lvl]:
                    t["invariant_per_face_frame"] = False
        if m != REFERENCE and roles is None:
            t["any_excess_tile"] += r["paired_vs_playback_view"]["any_excess"]["tile_face_frames"]
            t["any_excess_core"] += r["paired_vs_playback_view"]["any_excess"]["core_face_frames"]
            for ref in _paired_references(m, methods):
                if ref != REFERENCE and f"paired_vs_{ref}" in r:
                    for lvl in SHOWN_LEVELS:
                        t[f"vs_{ref}"]["method_only"][lvl] += r[f"paired_vs_{ref}"][lvl]["method_only"]
                        t[f"vs_{ref}"]["reference_only"][lvl] += r[f"paired_vs_{ref}"][lvl]["reference_only"]
                    t[f"vs_{ref}"]["any_excess_tile"] += r[f"paired_vs_{ref}"]["any_excess"]["tile_face_frames"]
        if r.get("restored_vs_playback"):
            have_restored = True
            for k in restored:
                restored[k] += r["restored_vs_playback"][k]
    if have_restored:
        restored["nontarget_share"] = round(restored["nontarget_px"] / restored["px"], 4) if restored["px"] else None
        t["restored_vs_playback"] = restored
    if distinct:
        t["note"] = ("scenarios sharing clips counted once: " + ", ".join(f"{k} (= {v})" for k, v in
                     DUPLICATE_SCENARIOS.items()) + " left out; " + ", ".join(
                     f"{k}: bystander roles {list(v)} only" for k, v in DISTINCT_ROLES.items())
                     + "; any-excess and paired-vs-other-method counts skip role-filtered scenarios")
    return t


def aggregate(records: list[dict], methods: list[str]) -> dict:
    by_scn: dict[str, list[dict]] = {}
    for rec in records:
        by_scn.setdefault(rec["scenario"], []).append(rec)
    results, meta = {}, {}
    for scn in [s.name for s in SCENARIOS if s.name in by_scn]:
        clips = sorted((r for r in by_scn[scn] if not r.get("skipped")), key=lambda r: r["k"])
        meta[scn] = {"clips": len(clips), "skipped": sorted(r["k"] for r in by_scn[scn] if r.get("skipped")),
                     "note": SCENARIO_BY_NAME[scn].note,
                     "enroll": {r["k"]: r["enroll"] for r in by_scn[scn] if r.get("enroll")}}
        results[scn] = {m: summarize(clips, m, methods) for m in methods}
    totals = {m: _totals(results, m, methods, distinct=False) for m in methods}
    distinct = {m: _totals(results, m, methods, distinct=True) for m in methods}
    return {"results": results, "scenarios": meta, "totals": totals, "totals_distinct": distinct}


def _fmt_ci(r) -> str:
    ci = r["wilson95"]
    return f"{r['count']} [{100 * ci[0]:.1f}–{100 * ci[1]:.1f} %]" if ci else str(r["count"])


def _totals_table(title: str, totals: dict, note: str = "") -> list[str]:
    lines = ["", f"## {title}", ""]
    if note:
        lines += [note, ""]
    lines += ["| method | invariant per face-frame | invariant aggregate | shown ≥50 / ≥20 (playback) "
              "| reveal-only ≥50 / ≥20 | excess tile / core | target tile ≥50 | core ≥50 | core ≥90 |",
              "|---|---|---|---|---|---|---|---|---|"]
    for m, t in totals.items():
        ref = m == REFERENCE
        lines.append(
            f"| {m} | {'—' if ref else ('yes' if t['invariant_per_face_frame'] else 'NO')} "
            f"| {'—' if ref else ('yes' if t['invariant_aggregate'] else 'NO')} "
            f"| {t['shown']['shown_ge_50']} / {t['shown']['shown_ge_20']} ({t['playback_shown']['shown_ge_50']} / "
            f"{t['playback_shown']['shown_ge_20']}) of {t['bystander_frames']} "
            f"| {'—' if ref else str(t['reveal_only']['shown_ge_50']) + ' / ' + str(t['reveal_only']['shown_ge_20'])} "
            f"| {'—' if ref else str(t['any_excess_tile']) + ' / ' + str(t['any_excess_core'])} "
            f"| {t['target_tile_ge50']}/{t['target_frames']} | {t['target_core_ge50']} | {t['target_core_ge90']} |")
    return lines


def markdown(report: dict) -> str:
    lines = [
        "# RQ2 — bystander leakage in reveal output vs normal playback"
        + (" (STRUCTURAL run)" if report.get("structural") else ""),
        "",
        *(["STRUCTURAL run (`--structural`): painted pixels are 255 and sources are clipped to 254, so "
           "'untouched' means exactly 'not painted' — no cubist-mosaic coincidences. Target and bystander "
           "counts are those of the masks' geometry, not of the real mosaic.", ""]
          if report.get("structural") else []),
        f"Clips per scenario: {report['clips']}; {report['frames_per_clip']} frames of {report['frame_size'][0]}×"
        f"{report['frame_size'][1]}. 'shown' = ≥50 % / ≥20 % of the bystander's VISIBLE tile pixels untouched "
        "(untouched pixels, not recognisability; no minimum visible area — see the visible-area table). "
        "Reveal-only / playback-only = discordant face-frames against playback_view; McNemar p is exact but "
        "treats correlated face-frames as independent, so it is DESCRIPTIVE — boot95 (clip-bootstrap 95 % interval "
        "of the difference in shown counts) governs any significance claim. excess = face-frames with ANY "
        "larger untouched share than playback (tile / face core). Target: tile ≥50 %, face core ≥50 % / ≥90 % "
        "untouched. Historic methods: " + "; ".join(f"`{k}` = {v}" for k, v in HISTORY.items()) + ".",
        "",
        "| scenario | method | bystander shown ≥50 % | ≥20 % | reveal-only / playback-only ≥50; ≥20 | McNemar p "
        "(descriptive) ≥50 / ≥20 | boot95 Δcount ≥50; ≥20 | excess tile / core | target tile ≥50 | core ≥50 "
        "| core ≥90 | ms/frame (load) |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for scn, by_m in report["results"].items():
        for m, r in by_m.items():
            b = r["bystander"]
            p = r.get("paired_vs_playback_view")
            if p:
                ro = (f"{p['shown_ge_50']['reveal_only']}/{p['shown_ge_50']['playback_only']}; "
                      f"{p['shown_ge_20']['reveal_only']}/{p['shown_ge_20']['playback_only']}")
                mp = f"{p['shown_ge_50']['mcnemar_exact_p']:.3g} / {p['shown_ge_20']['mcnemar_exact_p']:.3g}"
                bs = f"{p['shown_ge_50']['bootstrap95_diff_count']}; {p['shown_ge_20']['bootstrap95_diff_count']}"
                ex = f"{p['any_excess']['tile_face_frames']} / {p['any_excess']['core_face_frames']}"
            else:
                ro = mp = bs = ex = "—"
            t = r["target"]
            lines.append(
                f"| {scn} | {m} | {_fmt_ci(b['shown_ge_50'])}/{b['frames']} | {_fmt_ci(b['shown_ge_20'])} | {ro} | {mp} "
                f"| {bs} | {ex} | {t['tile_ge50']['count']}/{t['frames']} | {t['core_ge50']['count']} "
                f"| {t['core_ge90']['count']} | {r['ms_per_frame_median']} ({r['load_1min_range'][0]}–"
                f"{r['load_1min_range'][1]}) |")
    lines += ["", "## `reveal` against the previous reveal and against baked playback", "",
              "Paired bystander face-frames. `reveal_dec6` = the reveal it replaces (its own detection settings, "
              "Haar minSize 20). `live_pipeline` = the masker of legacy BAKED recordings (blur_strategy='baked'), "
              "which play the stored blurred MP4 instead of the on-demand view. method-only / reference-only at "
              "≥50 %; ≥20 %; excess = face-frames with any larger untouched tile share than the reference.", "",
              "| scenario | vs reveal_dec6: reveal-only / dec6-only ≥50; ≥20 | excess | boot95 ≥50; ≥20 "
              "| vs live_pipeline: reveal-only / live-only ≥50; ≥20 | excess | boot95 ≥50; ≥20 |",
              "|---|---|---|---|---|---|---|"]
    for scn, by_m in report["results"].items():
        r = by_m.get("reveal")
        if not r:
            continue
        cells = []
        for ref in ("reveal_dec6", "live_pipeline"):
            p = r.get(f"paired_vs_{ref}")
            if not p:
                cells += ["—", "—", "—"]
                continue
            cells += [f"{p['shown_ge_50']['method_only']}/{p['shown_ge_50']['reference_only']}; "
                      f"{p['shown_ge_20']['method_only']}/{p['shown_ge_20']['reference_only']}",
                      f"{p['any_excess']['tile_face_frames']} (max {p['any_excess']['tile_max']})",
                      f"{p['shown_ge_50']['bootstrap95_diff_count']}; {p['shown_ge_20']['bootstrap95_diff_count']}"]
        lines.append(f"| {scn} | " + " | ".join(cells) + " |")
    lines += ["", "## Restored region (pixels a reveal leaves untouched that playback masks)", "",
              "Construction check for `reveal`: outside the target's tight box it never leaves a pixel untouched "
              "that playback masks (given identical detections), so its restored region lies in the target's box. "
              "nontarget px = restored pixels that belong to a VISIBLE non-target person (ground truth); share = "
              "nontarget / all restored px; frames = frames with any non-target restored pixel (of clips × 60).", "",
              "| scenario | method | restored px | target px | nontarget px | nontarget share | frames with nontarget |",
              "|---|---|---|---|---|---|---|"]
    for scn, by_m in report["results"].items():
        for m, r in by_m.items():
            rv = r.get("restored_vs_playback")
            if rv and m.startswith("reveal"):
                lines.append(f"| {scn} | {m} | {rv['px']} | {rv['target_px']} | {rv['nontarget_px']} "
                             f"| {rv['nontarget_share']} | {rv['frames_with_nontarget']} |")
    lines += ["", "## Visible area of the 'shown' bystander face-frames", "",
              f"Visible tile fraction (quartiles q0/25/50/75/100) of the bystander on its shown face-frames, how many "
              f"had any visible face-core pixel, and how many had ≥{int(VISIBLE_FLOOR * 100)} % of the tile visible.",
              "", "| scenario | method | level | shown | visible-tile quartiles | with visible core "
              f"| visible ≥{int(VISIBLE_FLOOR * 100)} % |", "|---|---|---|---|---|---|---|"]
    for scn, by_m in report["results"].items():
        for m, r in by_m.items():
            for lvl, v in r["bystander"].get("shown_visible_area", {}).items():
                if v["count"]:
                    lines.append(f"| {scn} | {m} | {lvl} | {v['count']} | {v['visible_tile_frac_q0_25_50_75_100']} "
                                 f"| {v['with_visible_core']} | {v['with_visible_tile_ge_25pct']} |")
    any_d = next(iter(report["totals_distinct"].values()), {})
    lines += _totals_table("Totals over distinct clip sets", report["totals_distinct"], any_d.get("note", ""))
    lines += _totals_table("Totals over all scenarios (counts clips shared by scenarios more than once)",
                           report["totals"])
    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--faces", required=True, type=Path)
    ap.add_argument("--output", required=True, type=Path)
    ap.add_argument("--markdown", type=Path)
    ap.add_argument("--scenarios", default=",".join(s.name for s in SCENARIOS))
    ap.add_argument("--clips", type=int, default=None, help="clips per scenario (default: all pairs)")
    ap.add_argument("--methods", default=",".join(METHODS))
    ap.add_argument("--workers", type=int, default=1, help="processes (each loads its own InsightFace)")
    ap.add_argument("--no-memo", action="store_true", help="call the detector for every request")
    ap.add_argument("--structural", action="store_true",
                    help="paint 255 and clip sources to 254: untouched = not painted (no mosaic coincidences)")
    a = ap.parse_args()
    files = sorted(p for p in a.faces.iterdir() if p.suffix.lower() in {".jpg", ".jpeg", ".png"})
    if len(files) < 4:
        raise SystemExit("need at least four portraits")
    n_clips = len(files) // 2 if a.clips is None else min(a.clips, len(files) // 2)
    methods = [m for m in a.methods.split(",") if m]
    for m in methods:
        if m not in METHODS:
            raise SystemExit(f"unknown method {m!r}")
    for m in (REFERENCE, "reveal_dec6"):
        if any(x.startswith("reveal") for x in methods) and m not in methods:
            methods.append(m)
    methods = [m for m in METHODS if m in methods]
    scns = [s for s in a.scenarios.split(",") if s]
    tasks = [(s, k, str(a.faces), methods, not a.no_memo, a.structural) for s in scns for k in range(n_clips)]
    load0, t0 = os.getloadavg(), time.time()
    if a.workers <= 1:
        records = [run_clip(t) for t in tasks]
    else:
        import multiprocessing as mp

        with mp.get_context("spawn").Pool(min(a.workers, os.cpu_count() or 1)) as pool:
            records = pool.map(run_clip, tasks, chunksize=1)
    agg = aggregate(records, methods)
    report = {"clips": n_clips, "frames_per_clip": FRAMES, "frame_size": [W, H],
              "shown_thresholds": SHOWN_LEVELS, "interval": "wilson_95", "paired": "exact McNemar + clip bootstrap",
              "bootstrap": {"resamples": BOOT_RESAMPLES, "seed": BOOT_SEED}, "match_threshold": THRESHOLD,
              "matcher": "RevealProcessor._find_target_boxes", "detector_memo": not a.no_memo,
              "cv2_threads": 1, "methods": methods, "history": HISTORY, "structural": a.structural,
              "run": {"wall_s": round(time.time() - t0, 1), "load_start": load0, "load_end": os.getloadavg(),
                      "workers": a.workers},
              **agg}
    a.output.write_text(json.dumps(report, indent=2))
    if a.markdown:
        a.markdown.write_text(markdown(report))
    print(json.dumps(report["totals"], indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
