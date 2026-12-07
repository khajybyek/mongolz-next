#!/usr/bin/env python3
"""Controlled face-size sweep for the masking evaluation, with generated faces.

Each frame is 1280x720 and holds one source face (generated faces of nobody,
for example StyleGAN3 samples) scaled so that its face box is ``--heights`` px
tall, under one camera-level degradation:

  clean        none
  gauss_blur   Gaussian blur, sigma 2 px (defocus)
  motion_blur  horizontal 9 px line kernel (subject or camera motion)
  jpeg30       JPEG quality 30 round trip
  low_light    gamma 2.2 darkening, then Gaussian noise of sigma 6 levels
  rot30        in-plane rotation, +30 and -30 degrees on alternating faces
  yaw45        planar perspective warp of +/-45 degrees about the vertical
               axis on alternating faces (a crude out-of-plane proxy)

The source face box comes from the local SCRFD detector of the buffalo_l pack
at 640 px, the box convention of WIDER FACE annotations; after a geometric warp
the ground truth is the bounding box of the warped face ellipse. Background:
procedural (gradient, blurred blocks, lines), seeded. Writes ``frames/*.png``,
``manifest_sweep.json`` (basis: synthetic) and ``sidecar_sweep.json`` into
``--out-dir``, for ``evaluate_masking.py`` and ``recall_breakdown.py``. Local
files only; it refuses to download a model.

Usage:
  python ml-service/eval/synthetic_recall_sweep.py --faces-dir <dir> --out-dir <dir>
"""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import cv2
import numpy as np

FRAME_W, FRAME_H = 1280, 720
HEIGHTS = (16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160)
VARIANTS = ("clean", "gauss_blur", "motion_blur", "jpeg30", "low_light", "rot30", "yaw45")
MARGIN = 8


def detect_source_box(detector, image: np.ndarray) -> tuple[float, float, float, float]:
    """Highest-scoring SCRFD box on the source portrait.

    A tightly cropped portrait face (~80 % of the frame) is larger than the
    detector's largest anchors at 640 px, so detect on a gray-padded copy.
    """
    pad = max(image.shape[:2]) // 2
    padded = cv2.copyMakeBorder(image, pad, pad, pad, pad, cv2.BORDER_CONSTANT, value=(128, 128, 128))
    boxes, _kps = detector.detect(padded, max_num=0, metric="default")
    if boxes is None or len(boxes) == 0:
        raise ValueError("no face found on a source image")
    best = max(boxes, key=lambda row: float(row[4]))
    x1, y1, x2, y2 = (float(v) - pad for v in best[:4])
    return max(0.0, x1), max(0.0, y1), min(float(image.shape[1]), x2), min(float(image.shape[0]), y2)


def background(seed: int) -> np.ndarray:
    rng = np.random.default_rng(seed)
    top, bottom = rng.integers(40, 200, 3), rng.integers(40, 200, 3)
    t = np.linspace(0.0, 1.0, FRAME_H)[:, None, None]
    frame = (top * (1 - t) + bottom * t).repeat(FRAME_W, axis=1).astype(np.float32)
    for _ in range(24):
        x, y = int(rng.integers(0, FRAME_W)), int(rng.integers(0, FRAME_H))
        w, h = int(rng.integers(30, 400)), int(rng.integers(30, 300))
        cv2.rectangle(frame, (x, y), (x + w, y + h), [float(v) for v in rng.integers(20, 235, 3)], -1)
    for _ in range(12):
        p1 = (int(rng.integers(0, FRAME_W)), int(rng.integers(0, FRAME_H)))
        p2 = (int(rng.integers(0, FRAME_W)), int(rng.integers(0, FRAME_H)))
        cv2.line(frame, p1, p2, [float(v) for v in rng.integers(0, 255, 3)], int(rng.integers(1, 4)))
    frame = cv2.GaussianBlur(frame, (0, 0), 2.0) + rng.normal(0.0, 1.5, frame.shape)
    return np.clip(frame, 0, 255).astype(np.uint8)


def _ellipse(box: tuple[float, float, float, float], n: int = 72) -> np.ndarray:
    x1, y1, x2, y2 = box
    t = np.linspace(0.0, 2 * math.pi, n, endpoint=False)
    cx, cy, a, b = (x1 + x2) / 2, (y1 + y2) / 2, (x2 - x1) / 2, (y2 - y1) / 2
    return np.stack([cx + a * np.cos(t), cy + b * np.sin(t)], axis=1)


def _geometry(variant: str, sign: int, size: tuple[int, int], box) -> np.ndarray | None:
    """3x3 homography for the geometric variants (None = identity)."""
    w, h = size
    cx, cy = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2
    if variant == "rot30":
        m = cv2.getRotationMatrix2D((cx, cy), 30.0 * sign, 1.0)
        return np.vstack([m, [0.0, 0.0, 1.0]])
    if variant == "yaw45":
        phi = math.radians(45.0 * sign)
        dist = 3.0 * (box[3] - box[1])  # camera distance: 3 face heights
        src = np.float32([[0, 0], [w, 0], [w, h], [0, h]])
        dst = []
        for x, y in src:
            z = (x - cx) * math.sin(phi)
            f = dist / (dist + z)
            dst.append([cx + (x - cx) * math.cos(phi) * f, cy + (y - cy) * f])
        return cv2.getPerspectiveTransform(src, np.float32(dst)).astype(np.float64)
    return None


def render(source: np.ndarray, box, height: int, variant: str, sign: int, seed: int,
           backdrop: np.ndarray) -> tuple[np.ndarray, list[int]]:
    """One 1280x720 frame and its ground-truth face box (xyxy, exclusive)."""
    rng = np.random.default_rng(seed)
    x1, y1, x2, y2 = box
    fw, fh = x2 - x1, y2 - y1
    # Head crop with some hair and background, so a neighbour at the portrait
    # edge is not pasted too.
    cx1, cy1 = max(0, int(x1 - 0.3 * fw)), max(0, int(y1 - 0.3 * fh))
    cx2 = min(source.shape[1], int(math.ceil(x2 + 0.3 * fw)))
    cy2 = min(source.shape[0], int(math.ceil(y2 + 0.25 * fh)))
    crop = source[cy1:cy2, cx1:cx2]
    scale = height / fh
    pw, ph = max(1, round(crop.shape[1] * scale)), max(1, round(crop.shape[0] * scale))
    interp = cv2.INTER_AREA if scale < 1 else cv2.INTER_LINEAR
    patch = cv2.resize(crop, (pw, ph), interpolation=interp).astype(np.float32)
    sx, sy = pw / crop.shape[1], ph / crop.shape[0]
    face = ((x1 - cx1) * sx, (y1 - cy1) * sy, (x2 - cx1) * sx, (y2 - cy1) * sy)
    alpha = np.ones((ph, pw), np.float32)
    outline = _ellipse(face)
    hom = _geometry(variant, sign, (pw, ph), face)
    if hom is not None:
        corners = cv2.perspectiveTransform(
            np.float64([[[0, 0], [pw, 0], [pw, ph], [0, ph]]]), hom)[0]
        shift = np.array([[1, 0, -corners[:, 0].min()], [0, 1, -corners[:, 1].min()], [0, 0, 1]])
        hom = shift @ hom
        cw = int(math.ceil(corners[:, 0].max() - corners[:, 0].min()))
        ch = int(math.ceil(corners[:, 1].max() - corners[:, 1].min()))
        patch = cv2.warpPerspective(patch, hom, (cw, ch), flags=cv2.INTER_LINEAR)
        alpha = cv2.warpPerspective(alpha, hom, (cw, ch), flags=cv2.INTER_LINEAR)
        outline = cv2.perspectiveTransform(outline[None], hom)[0]
    ch, cw = alpha.shape
    if cw > FRAME_W - 2 * MARGIN or ch > FRAME_H - 2 * MARGIN:
        raise ValueError("face patch does not fit the frame")
    px = int(rng.integers(MARGIN, FRAME_W - MARGIN - cw + 1))
    py = int(rng.integers(MARGIN, FRAME_H - MARGIN - ch + 1))
    frame = backdrop.astype(np.float32)
    region = frame[py:py + ch, px:px + cw]
    a = alpha[..., None]
    frame[py:py + ch, px:px + cw] = a * patch + (1 - a) * region
    frame = np.clip(frame + 0.5, 0, 255).astype(np.uint8)

    if variant == "gauss_blur":
        frame = cv2.GaussianBlur(frame, (0, 0), 2.0)
    elif variant == "motion_blur":
        kernel = np.zeros((9, 9), np.float32)
        kernel[4, :] = 1.0 / 9.0
        frame = cv2.filter2D(frame, -1, kernel)
    elif variant == "jpeg30":
        ok, buf = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 30])
        if not ok:
            raise ValueError("JPEG encoding failed")
        frame = cv2.imdecode(buf, cv2.IMREAD_COLOR)
    elif variant == "low_light":
        dark = 255.0 * (frame.astype(np.float32) / 255.0) ** 2.2
        frame = np.clip(dark + rng.normal(0.0, 6.0, frame.shape) + 0.5, 0, 255).astype(np.uint8)

    gx1, gy1 = outline.min(axis=0) + (px, py)
    gx2, gy2 = outline.max(axis=0) + (px, py)
    gt = [max(0, round(gx1)), max(0, round(gy1)), min(FRAME_W, round(gx2)), min(FRAME_H, round(gy2))]
    return frame, gt


def _detector(model_root: Path):
    model = model_root.expanduser().resolve() / "models" / "buffalo_l" / "det_10g.onnx"
    if not model.is_file():
        raise ValueError("local buffalo_l det_10g.onnx is missing; refusing model download")
    from insightface.model_zoo import get_model
    with open(os.devnull, "w", encoding="utf-8") as sink, contextlib.redirect_stdout(sink):
        detector = get_model(str(model), providers=["CPUExecutionProvider"])
        detector.prepare(ctx_id=0, input_size=(640, 640))
    return detector


_WORKER: dict = {}


def _init_worker(faces, heights, seed, frames_dir) -> None:
    cv2.setNumThreads(1)
    _WORKER.update(faces=faces, heights=heights, seed=seed, frames_dir=Path(frames_dir),
                   backdrops=[background(seed + k) for k in range(8)])


def _render_one(task: tuple[int, int, int]) -> list[int]:
    """Render and write one frame; return its ground-truth box."""
    vi, hi, fi = task
    w = _WORKER
    _name, image, box = w["faces"][fi]
    variant, height = VARIANTS[vi], w["heights"][hi]
    sign = 1 if fi % 2 == 0 else -1
    # Seeded by variant, height and face, not by list position: a run over a
    # subset of heights or variants reproduces those frames of the full run.
    seed = w["seed"] * 1_000_003 + vi * 1_000_000 + height * 1_000 + fi
    backdrop = int(np.random.default_rng([seed, 1]).integers(len(w["backdrops"])))
    frame, gt = render(image, box, height, variant, sign, seed, w["backdrops"][backdrop])
    asset_id = f"{variant}_h{height:03d}_f{fi:02d}"
    if not cv2.imwrite(str(w["frames_dir"] / f"{asset_id}.png"), frame, [cv2.IMWRITE_PNG_COMPRESSION, 3]):
        raise ValueError(f"cannot write {asset_id}.png")
    return gt


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--faces-dir", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--model-root", type=Path, default=Path("~/.insightface"))
    parser.add_argument("--heights", default=",".join(map(str, HEIGHTS)))
    parser.add_argument("--variants", default=",".join(VARIANTS))
    parser.add_argument("--seed", type=int, default=20261207)
    parser.add_argument("--jobs", type=int, default=1, help="worker processes (output is identical)")
    args = parser.parse_args(argv)
    heights = [int(v) for v in args.heights.split(",")]
    variants = args.variants.split(",")
    if not set(variants) <= set(VARIANTS) or min(heights) < 4 or max(heights) >= 1000:
        raise SystemExit("unknown variant or face height outside 4-999 px")
    sources = sorted(p for p in args.faces_dir.iterdir()
                     if p.suffix.lower() in (".jpg", ".jpeg", ".png"))
    if not sources:
        raise SystemExit("no source faces")
    frames_dir = args.out_dir / "frames"
    frames_dir.mkdir(parents=True, exist_ok=True)

    detector = _detector(args.model_root)
    faces = []
    for path in sources:
        image = cv2.imread(str(path), cv2.IMREAD_COLOR)
        if image is None:
            raise SystemExit(f"cannot decode {path.name}")
        faces.append((path.name, image, detect_source_box(detector, image)))
    # Every frame depends only on its own seed, so the worker count cannot
    # change a single pixel; the variant index is the one of VARIANTS.
    tasks = [(VARIANTS.index(variant), hi, fi)
             for variant in variants for hi in range(len(heights)) for fi in range(len(faces))]
    init = ([(name, image, box) for name, image, box in faces], heights, args.seed, str(frames_dir))
    if args.jobs > 1:
        with ProcessPoolExecutor(max_workers=args.jobs, initializer=_init_worker, initargs=init) as pool:
            done = list(pool.map(_render_one, tasks, chunksize=8))
    else:
        _init_worker(*init)
        done = [_render_one(task) for task in tasks]

    assets, sidecar = [], {}
    for (vi, hi, fi), gt in zip(tasks, done, strict=True):
        variant, height, name = VARIANTS[vi], heights[hi], faces[fi][0]
        sign = 1 if fi % 2 == 0 else -1
        asset_id = f"{variant}_h{height:03d}_f{fi:02d}"
        assets.append({"id": asset_id, "type": "image",
                       "path": f"frames/{asset_id}.png", "faces": [gt]})
        sidecar[asset_id] = {"variant": variant, "height": height, "face": fi,
                             "source": name, "sign": sign if variant in ("rot30", "yaw45") else 0,
                             "gt_height": gt[3] - gt[1], "gt_width": gt[2] - gt[0]}
    (args.out_dir / "manifest_sweep.json").write_text(json.dumps({
        "schema_version": 1,
        "basis": {"kind": "synthetic", "name": "generated faces (StyleGAN3), not real people"},
        "assets": assets,
    }) + "\n", encoding="utf-8")
    (args.out_dir / "sidecar_sweep.json").write_text(json.dumps({
        "schema_version": 1,
        "frame": [FRAME_W, FRAME_H],
        "heights": heights,
        "variants": variants,
        "seed": args.seed,
        "source_boxes": {name: [round(v, 1) for v in box] for name, _img, box in faces},
        "images": sidecar,
    }) + "\n", encoding="utf-8")
    print(json.dumps({"frames": len(assets), "faces": len(faces), "heights": heights, "variants": variants}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
