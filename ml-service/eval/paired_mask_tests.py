#!/usr/bin/env python3
"""Paired significance tests on masking strength (SSIM) — thesis ch6 §5.

benchmark_mask_algorithms.py reports mean ± sd per method; overlapping
intervals are not a test. Every method masks the SAME faces, so the right
comparison is paired: per-face SSIM differences, a paired t-test, a Wilcoxon
signed-rank test and a 95 % confidence interval of the mean difference.

It also adds a Gaussian baseline whose sigma scales with the face width
(sigma = frac * w), because the fixed 21×21 / sigma 8 kernel shrinks to about
2 px once a 1024 px face is resized to ArcFace's 112 px input — a strawman.

Usage:
  python ml-service/eval/paired_mask_tests.py --faces <dir of face crops> \
      [--output paired.json]
Only aggregate numbers are written; no pixels.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import cv2
import numpy as np
from scipy import stats

sys.path.insert(0, str(Path(__file__).resolve().parent))
import benchmark_mask_algorithms as B  # noqa: E402

PAIRS = [
    ("cubist_standard", "pixelate"),
    ("cubist_vip", "cubist_standard"),
    ("cubist_relaxed", "cubist_standard"),
    ("cubist_vip", "pixelate"),
]
SCALED_FRACS = (0.03, 0.06)


def gaussian_scaled(img: np.ndarray, frac: float) -> np.ndarray:
    sigma = frac * img.shape[1]
    k = int(6 * sigma) | 1
    return cv2.GaussianBlur(img, (k, k), sigma)


def paired(a: np.ndarray, b: np.ndarray) -> dict:
    d = a - b
    ci = stats.t.interval(0.95, len(d) - 1, loc=d.mean(), scale=stats.sem(d))
    return {
        "mean_diff": round(float(d.mean()), 4),
        "ci95": [round(float(ci[0]), 4), round(float(ci[1]), 4)],
        "t_p": float(stats.ttest_rel(a, b).pvalue),
        "wilcoxon_p": float(stats.wilcoxon(a, b).pvalue),
        "a_lower_count": int((d < 0).sum()),
        "n": int(len(d)),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--faces", required=True, type=Path)
    ap.add_argument("--output", type=Path)
    a = ap.parse_args()
    imgs = B.load_images_from_dir(a.faces)
    if len(imgs) < 6:
        raise SystemExit("need at least 6 faces for a paired test")

    scores = {name: np.array([B.ssim(im, fn(im, seed=i)) for i, im in enumerate(imgs)])
              for name, fn in B.ALGORITHMS.items()}
    for frac in SCALED_FRACS:
        scores[f"gaussian_sigma_{frac}w"] = np.array([B.ssim(im, gaussian_scaled(im, frac)) for im in imgs])

    report = {
        "n_faces": len(imgs),
        "ssim": {k: {"mean": round(float(v.mean()), 4), "sd": round(float(v.std(ddof=1)), 4)}
                 for k, v in scores.items()},
        "paired": {f"{x} - {y}": paired(scores[x], scores[y])
                   for x, y in PAIRS if x in scores and y in scores},
    }
    text = json.dumps(report, indent=2)
    if a.output:
        a.output.write_text(text)
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
