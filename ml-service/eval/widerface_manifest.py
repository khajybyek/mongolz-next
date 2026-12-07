#!/usr/bin/env python3
"""Turn the WIDER FACE validation ground truth into an evaluate_masking manifest.

WIDER FACE (Yang et al., CVPR 2016) is a published face-detection benchmark
(CC BY-NC-ND 4.0, non-commercial research use). Fetch ``WIDER_val.zip`` and
``wider_face_split.zip`` yourself, keep them outside the repository, and point
this script at the extracted files. It writes two local files, never meant for
the repository:

* the manifest, in the directory that holds ``WIDER_val/images`` (the
  evaluator only reads media below its manifest), declaring the benchmark as
  its data basis instead of claiming consent;
* a side-car with every kept face's height and WIDER attribute flags (blur,
  expression, illumination, invalid, occlusion, pose), keyed by the manifest's
  asset id and face index, for ``recall_breakdown.py``.

WIDER boxes are ``x y w h``; they become ``[x, y, x+w, y+h]`` clipped to the
decoded image. A box without area after clipping is left out and counted.
``--subset N`` keeps a stratified random sample (per event folder, fixed seed).

Usage:
  python ml-service/eval/widerface_manifest.py \
      --gt <dir>/wider_face_val_bbx_gt.txt --root <dir containing WIDER_val/>
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import sys
from pathlib import Path

import cv2

FLAGS = ("blur", "expression", "illumination", "invalid", "occlusion", "pose")
FACE_FIELDS = ("height", "width", *FLAGS, "clipped")
BASIS = {
    "kind": "public_research_dataset",
    "name": "WIDER FACE validation set (Yang et al., CVPR 2016)",
    "license": "CC BY-NC-ND 4.0, non-commercial research",
}


def parse_ground_truth(text: str) -> list[tuple[str, list[tuple[int, ...]]]]:
    """Parse ``wider_face_*_bbx_gt.txt``: name, count, then ten integers a face.

    An image with no face is written as count 0 followed by one all-zero row.
    """
    lines = [line.strip() for line in text.splitlines()]
    images: list[tuple[str, list[tuple[int, ...]]]] = []
    i = 0
    while i < len(lines):
        name = lines[i]
        i += 1
        if not name:
            continue
        if not name.endswith(".jpg") or name.startswith("/") or ".." in name.split("/"):
            raise ValueError(f"line {i}: unexpected image name")
        try:
            count = int(lines[i])
        except (IndexError, ValueError) as exc:
            raise ValueError(f"line {i + 1}: face count missing") from exc
        i += 1
        rows: list[tuple[int, ...]] = []
        for _ in range(max(count, 1)):
            try:
                row = tuple(int(v) for v in lines[i].split())
            except (IndexError, ValueError) as exc:
                raise ValueError(f"line {i + 1}: malformed face row") from exc
            if len(row) != 10:
                raise ValueError(f"line {i + 1}: a face row has ten integers")
            i += 1
            if count:
                rows.append(row)
        images.append((name, rows))
    return images


def stratified_subset(names: list[str], size: int, seed: int) -> set[str]:
    """Proportional sample per event folder (largest remainder), fixed seed."""
    if size <= 0 or size >= len(names):
        return set(names)
    groups: dict[str, list[str]] = {}
    for name in names:
        groups.setdefault(name.split("/", 1)[0], []).append(name)
    quota = {g: size * len(v) / len(names) for g, v in groups.items()}
    take = {g: int(q) for g, q in quota.items()}
    for g in sorted(groups, key=lambda g: (-(quota[g] - take[g]), g))[: size - sum(take.values())]:
        take[g] += 1
    rng = random.Random(seed)  # noqa: S311 - reproducible sampling, not security
    chosen: set[str] = set()
    for g in sorted(groups):
        chosen.update(rng.sample(sorted(groups[g]), take[g]))
    return chosen


def convert(images, decoded_size) -> tuple[list[dict], dict, dict]:
    """Return manifest assets, side-car entries and conversion counts."""
    assets: list[dict] = []
    sidecar: dict[str, dict] = {}
    counts = {"images": 0, "faces": 0, "dropped_without_area": 0, "clipped": 0}
    for index, (name, rows) in enumerate(images, start=1):
        width, height = decoded_size(name)
        boxes: list[list[int]] = []
        faces: list[list[int]] = []
        dropped = 0
        for x, y, w, h, *flags in rows:
            x1, y1 = max(0, x), max(0, y)
            x2, y2 = min(width, x + w), min(height, y + h)
            if w <= 0 or h <= 0 or x2 <= x1 or y2 <= y1:
                dropped += 1
                continue
            clipped = int((x1, y1, x2, y2) != (x, y, x + w, y + h))
            boxes.append([x1, y1, x2, y2])
            faces.append([h, w, *flags, clipped])
            counts["clipped"] += clipped
        asset_id = f"wv{index:04d}"
        assets.append({"id": asset_id, "type": "image",
                       "path": f"WIDER_val/images/{name}", "faces": boxes})
        sidecar[asset_id] = {"file": name, "event": name.split("/", 1)[0],
                             "width": width, "height": height,
                             "dropped_without_area": dropped, "faces": faces}
        counts["images"] += 1
        counts["faces"] += len(boxes)
        counts["dropped_without_area"] += dropped
    return assets, sidecar, counts


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--gt", type=Path, required=True, help="wider_face_val_bbx_gt.txt")
    parser.add_argument("--root", type=Path, required=True, help="directory containing WIDER_val/images")
    parser.add_argument("--manifest-name", default="manifest_wider_val.json")
    parser.add_argument("--sidecar", type=Path, help="default: <root>/sidecar_wider_val.json")
    parser.add_argument("--subset", type=int, default=0, help="stratified sample size; 0 = all images")
    parser.add_argument("--seed", type=int, default=2016)
    args = parser.parse_args(argv)

    raw = args.gt.read_bytes()
    images = parse_ground_truth(raw.decode("utf-8"))
    keep = stratified_subset([name for name, _ in images], args.subset, args.seed)
    images = [(name, rows) for name, rows in images if name in keep]
    root = args.root.resolve()
    image_dir = root / "WIDER_val" / "images"

    def decoded_size(name: str) -> tuple[int, int]:
        path = (image_dir / name).resolve()
        if not path.is_relative_to(image_dir):
            raise ValueError("image path escapes the image directory")
        frame = cv2.imread(str(path), cv2.IMREAD_COLOR)  # what the evaluator decodes
        if frame is None:
            raise ValueError(f"cannot decode {name}")
        return frame.shape[1], frame.shape[0]

    assets, sidecar, counts = convert(images, decoded_size)
    manifest_path = root / args.manifest_name
    manifest_path.write_text(json.dumps({"schema_version": 1, "basis": BASIS, "assets": assets}) + "\n",
                             encoding="utf-8")
    sidecar_path = args.sidecar or root / "sidecar_wider_val.json"
    sidecar_path.write_text(json.dumps({
        "schema_version": 1,
        "dataset": BASIS["name"],
        "ground_truth_sha256": hashlib.sha256(raw).hexdigest(),
        "subset": {"size": args.subset, "seed": args.seed} if args.subset else None,
        "face_fields": list(FACE_FIELDS),
        "counts": counts,
        "images": sidecar,
    }) + "\n", encoding="utf-8")
    print(json.dumps({"manifest": manifest_path.name, "counts": counts}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
