#!/usr/bin/env python3
"""Naive re-identification attack on masked faces, closed set (thesis Table 6-8).

gallery : ArcFace (buffalo_l) embedding of each unmasked image
query   : ArcFace embedding of the SAME image after its face region is masked
metrics : cosine(query, own original), closed-set rank-1, detector survival

The attacker runs the public model unmodified. When the detector finds no face
in the masked image, recognition is forced on the ORIGINAL landmarks, i.e. the
attacker gets perfect alignment for free. That only helps a naive attacker: it
is NOT an upper bound on leakage, because an attacker trained on masked faces
is stronger. Gallery and query are the same photo, so an unmasked pixel inside
the recogniser's aligned crop is identical in both; ``--scores`` records that
share per query (``crop_unmasked_fraction``).

The face region is the largest detection padded by 35 % per side (the playback
view renderer's pad; live capture pads 30 %). The cubist seed is a 32-px
position hash of the padded region's centre. It is NOT the hash production
uses (face_masker.py: unpadded box centre, ``(cx >> 5) * 7919 + (cy >> 5) * 31``),
so each face gets one arbitrary Voronoi tessellation. ``--tessellations K``
re-runs the cubist tiers with K further seeds per face to show how much a
single draw matters; the Table 6-8 output is unchanged by it.

With N identities chance rank-1 is 1/N, so a few hits out of 20 say little.
``--scores`` writes the query x gallery cosine matrices; ``reid_stats.py``
turns them into statistics that do not depend on gallery size.

Usage:
  python ml-service/eval/reid_eval.py --input-dir <dir of *.jpg> \
      --output reid.json [--scores reid_scores.json [--tessellations 7]]
Only aggregate numbers and cosine scores are written; no pixels, embeddings
or file names.
"""
from __future__ import annotations

import argparse
import glob
import hashlib
import json
import sys
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from recording_pipeline import _cubist_anonymize  # noqa: E402

DET_SIZE = (320, 320)      # production detector input
PAD_RATIO = 0.35           # == view_renderer._PAD_RATIO
PIXELATE_BLOCKS = 8
GAUSSIAN_KERNEL = (21, 21)
GAUSSIAN_SIGMA = 8
SEED_STEP = 1_000_003      # extra tessellation k uses seed + k * SEED_STEP


def pixelate(roi, blocks=PIXELATE_BLOCKS):
    h, w = roi.shape[:2]
    small = cv2.resize(roi, (blocks, blocks), interpolation=cv2.INTER_AREA)
    return cv2.resize(small, (w, h), interpolation=cv2.INTER_NEAREST)


def gaussian(roi):
    return cv2.GaussianBlur(roi, GAUSSIAN_KERNEL, GAUSSIAN_SIGMA)


ALGOS = {
    "cubist_relaxed":  lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="relaxed"),
    "cubist_standard": lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="standard"),
    "cubist_vip":      lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="vip"),
    "pixelate":        lambda r, s: pixelate(r),
    "gaussian":        lambda r, s: gaussian(r),
}
SEEDED = ("cubist_relaxed", "cubist_standard", "cubist_vip")


def largest(faces):
    return max(faces, key=lambda x: (x.bbox[2] - x.bbox[0]) * (x.bbox[3] - x.bbox[1]))


def mask_region(bbox, shape) -> tuple[tuple[int, int, int, int], int]:
    """Padded face region (x1, y1, x2, y2) and its 32-px position seed."""
    bx1, by1, bx2, by2 = bbox
    pw, ph = (bx2 - bx1) * PAD_RATIO, (by2 - by1) * PAD_RATIO
    x1, y1 = max(0, int(bx1 - pw)), max(0, int(by1 - ph))
    x2, y2 = min(shape[1], int(bx2 + pw)), min(shape[0], int(by2 + ph))
    seed = ((x1 + x2) // 2 // 32) * 7919 + ((y1 + y2) // 2 // 32) * 104729
    return (x1, y1, x2, y2), seed


def crop_unmasked_fraction(kps, region, shape, image_size=112) -> float:
    """Share of the recogniser's aligned crop that samples UNMASKED pixels.

    The crop is the one ``face_align.norm_crop`` cuts on these landmarks: crop
    pixel (x, y) is sampled bilinearly at inverse(M) @ (x, y, 1) of the image.
    It counts as unmasked if one of the image pixels it samples lies inside the
    image but outside the masked region ``(x1, y1, x2, y2)``, right/bottom
    exclusive. The gallery is the same photo, so such pixels are identical in
    query and gallery: a free identity cue for this attack.
    """
    from insightface.utils import face_align

    m = face_align.estimate_norm(np.asarray(kps, dtype=np.float32), image_size)
    inv = cv2.invertAffineTransform(m)
    ys, xs = np.mgrid[0:image_size, 0:image_size]
    px, py = inv @ np.stack([xs.ravel(), ys.ravel(), np.ones(xs.size)])
    x0, y0 = np.floor(px).astype(int), np.floor(py).astype(int)
    fx, fy = px - x0, py - y0
    x1, y1, x2, y2 = region
    unmasked = np.zeros(px.shape, dtype=bool)
    for dx, wx in ((0, 1 - fx), (1, fx)):
        for dy, wy in ((0, 1 - fy), (1, fy)):
            cx, cy = x0 + dx, y0 + dy
            in_image = (cx >= 0) & (cx < shape[1]) & (cy >= 0) & (cy < shape[0])
            in_mask = (cx >= x1) & (cx < x2) & (cy >= y1) & (cy < y2)
            unmasked |= (wx * wy > 0) & in_image & ~in_mask
    return float(unmasked.mean())


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--input-dir", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--scores", help="also write the cosine matrices for reid_stats.py")
    ap.add_argument("--tessellations", type=int, default=0,
                    help="extra cubist seeds per face, written to --scores only")
    a = ap.parse_args()
    if a.tessellations and not a.scores:
        ap.error("--tessellations needs --scores")

    from insightface.app import FaceAnalysis
    from insightface.utils import face_align

    app = FaceAnalysis(name="buffalo_l", providers=["CPUExecutionProvider"])
    app.prepare(ctx_id=0, det_size=DET_SIZE)
    rec = app.models["recognition"]

    def forced_embed(img, kps):
        """Recognition model on the original alignment — attacker-favourable."""
        aimg = face_align.norm_crop(img, landmark=kps, image_size=rec.input_size[0])
        e = rec.get_feat(aimg).flatten().astype(np.float32)
        return e / (np.linalg.norm(e) + 1e-9)

    files = sorted(glob.glob(f"{a.input_dir}/*.jpg"))
    gallery, kps_of, boxes, crops = [], [], [], []
    digest = hashlib.sha256()
    for f in files:
        img = cv2.imread(f)
        faces = app.get(img)
        if not faces:
            continue
        fc = largest(faces)
        gallery.append(fc.normed_embedding.astype(np.float32))
        kps_of.append(fc.kps)
        boxes.append(fc.bbox)
        crops.append(img)
        digest.update(hashlib.sha256(Path(f).read_bytes()).digest())
    G = np.stack(gallery)            # (N,512) unit norm
    N = len(G)
    print(f"gallery: {N} faces")

    def attack(fn, seed_offset=0):
        """Mask every image, embed it, score it against the gallery."""
        rows, det_flags = [], []
        for img, kps, box in zip(crops, kps_of, boxes):
            m = img.copy()
            (x1, y1, x2, y2), seed = mask_region(box, img.shape)
            m[y1:y2, x1:x2] = fn(m[y1:y2, x1:x2], seed + seed_offset)
            mf = app.get(m)
            if mf:
                e = largest(mf).normed_embedding.astype(np.float32)
            else:
                e = forced_embed(m, kps)          # attacker-favourable fallback
            rows.append(G @ e)
            det_flags.append(bool(mf))
        return rows, det_flags

    out, scores = {}, {}
    for name, fn in ALGOS.items():
        rows, det_flags = attack(fn)
        cos_self = [float(sims[i]) for i, sims in enumerate(rows)]
        rank1 = sum(int(np.argmax(sims)) == i for i, sims in enumerate(rows))
        detected = sum(det_flags)
        out[name] = {
            "cos_self_mean": float(np.mean(cos_self)),
            "cos_self_std": float(np.std(cos_self, ddof=1)),
            "cos_self_max": float(np.max(cos_self)),
            "rank1_rate": rank1 / N,
            "detector_survival": detected / N,
            "n": N,
        }
        scores[name] = {"sim": [[float(v) for v in r] for r in rows], "query_detected": det_flags}
        print(f"{name:17s} cos {out[name]['cos_self_mean']:.3f}±{out[name]['cos_self_std']:.3f} "
              f"max {out[name]['cos_self_max']:.3f}  rank-1 {rank1}/{N}  det {detected}/{N}")

    with open(a.output, "w") as fh:
        json.dump(out, fh, indent=1)
    print("saved", a.output)
    if not a.scores:
        return 0

    tess = {}
    for name in SEEDED if a.tessellations > 0 else ():
        tess[name] = []
        for k in range(1, a.tessellations + 1):
            rows, det_flags = attack(ALGOS[name], k * SEED_STEP)
            tess[name].append({"seed_offset": k * SEED_STEP,
                               "sim": [[float(v) for v in r] for r in rows],
                               "query_detected": det_flags})
            r1 = sum(int(np.argmax(s)) == i for i, s in enumerate(rows))
            print(f"{name:17s} tessellation {k}: rank-1 {r1}/{N}  det {sum(det_flags)}/{N}")

    import insightface
    import onnxruntime

    crop_unmasked = [round(crop_unmasked_fraction(kps, mask_region(box, img.shape)[0], img.shape,
                                                  rec.input_size[0]), 4)
                     for img, kps, box in zip(crops, kps_of, boxes)]
    meta = {
        "schema": 1,
        "layout": "sim[i][j] = cosine(masked image i, original image j); diagonal = genuine",
        "n": N,
        # sha256 over the per-file sha256 digests of the images used (a face was
        # detected), in sorted file-name order
        "inputs_sha256": digest.hexdigest(),
        "model": "insightface buffalo_l (SCRFD det_10g + ArcFace w600k_r50), CPU",
        "det_size": list(DET_SIZE),
        "pad_ratio": PAD_RATIO,
        "fallback": "no detection in the masked image -> recognition on the original landmarks",
        "crop_unmasked_fraction": "per query: share of the aligned crop on the original "
                                  "landmarks that samples unmasked pixels (same photo as the gallery)",
        "tessellations": "methods: one seed per face (Table 6-8); tessellations: seed + k * "
                         f"{SEED_STEP}, k = 1..{a.tessellations}",
        "versions": {
            "python": sys.version.split()[0],
            "numpy": np.__version__,
            "opencv": cv2.__version__,
            "onnxruntime": onnxruntime.__version__,
            "insightface": insightface.__version__,
        },
    }
    with open(a.scores, "w") as fh:
        json.dump({"meta": meta, "methods": scores, "tessellations": tess,
                   "queries": {"crop_unmasked_fraction": crop_unmasked}}, fh)
    print("saved", a.scores)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
