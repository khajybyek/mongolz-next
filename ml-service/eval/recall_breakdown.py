#!/usr/bin/env python3
"""Exposure breakdowns of evaluate_masking reports by face size and condition.

``evaluate_masking.py`` names every suspected exposure by asset id and face
index. This script joins those reports with the side-cars written by
``widerface_manifest.py`` (face height, WIDER blur / expression /
illumination / invalid / occlusion / pose flags) and
``synthetic_recall_sweep.py`` (variant, nominal face height), and reports per
group: faces, suspected exposures, exposure and protection rate with a 95 %
Wilson interval and, for WIDER, an image-level cluster bootstrap interval
(faces of one image share a scene and are not independent).

Reads ``<out-dir>/reports/*.json`` and writes ``recall_summary.json``,
``recall_tables.md`` and ``fig_recall.png`` into ``--out-dir``. Aggregates
only: no pixels, coordinates or source paths.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from itertools import pairwise
from pathlib import Path

import numpy as np

PRESETS = ("live", "view", "reveal")
HEIGHT_BINS = ((0, 16, "<16"), (16, 32, "16-32"), (32, 64, "32-64"),
               (64, 128, "64-128"), (128, None, ">=128"))
# Finer bins (px) for the WIDER curve in the figure; Wilson intervals only.
FINE_EDGES = (8, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 256)
FLAG_VALUES = {
    "blur": {0: "clear", 1: "normal blur", 2: "heavy blur"},
    "occlusion": {0: "none", 1: "partial", 2: "heavy"},
    "pose": {0: "typical", 1: "atypical"},
    "invalid": {0: "valid", 1: "invalid"},
    "illumination": {0: "normal", 1: "extreme"},
    "expression": {0: "typical", 1: "exaggerated"},
}
Z95 = 1.959963984540054
# FaceMasker hands InsightFace the frame scaled to at most 640 px on its long
# side, and FaceEngine.detect_all / detect_boxes drop boxes under 20 px in
# that image: smaller faces can only be masked by Haar (or a neighbour's mask).
INSIGHT_MAX_SIDE, INSIGHT_MIN_BOX = 640, 20
# How much of an exposed face the mask footprint still covered.
COVERAGE_PROFILE = ("unmasked (coverage 0)", "coverage <0.5", "coverage 0.5-<min",
                    "covered, too few pixels changed")


def coverage_class(coverage: float, min_coverage: float) -> str:
    if coverage <= 0.0:
        return COVERAGE_PROFILE[0]
    if coverage < min(0.5, min_coverage):
        return COVERAGE_PROFILE[1]
    if coverage < min_coverage:
        return COVERAGE_PROFILE[2]
    return COVERAGE_PROFILE[3]


def wilson(k: int, n: int, z: float = Z95) -> tuple[float, float] | None:
    """95 % Wilson score interval of a binomial proportion k/n."""
    if n <= 0:
        return None
    p = k / n
    denom = 1 + z * z / n
    centre = (p + z * z / (2 * n)) / denom
    half = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / denom
    return max(0.0, centre - half), min(1.0, centre + half)


def rate(k: int, n: int) -> dict:
    ci = wilson(k, n)
    return {
        "faces": n, "exposed": k,
        "exposure": round(k / n, 4) if n else None,
        "exposure_wilson95": [round(ci[0], 4), round(ci[1], 4)] if ci else None,
        "protection": round(1 - k / n, 4) if n else None,
    }


def cluster_bootstrap(k_img: np.ndarray, n_img: np.ndarray, reps: int, rng) -> list[float] | None:
    """Percentile interval of sum(k)/sum(n) when whole images are resampled."""
    if n_img.sum() == 0:
        return None
    idx = rng.integers(0, len(n_img), size=(reps, len(n_img)))
    n = n_img[idx].sum(axis=1)
    k = k_img[idx].sum(axis=1)
    ratios = k[n > 0] / n[n > 0]
    lo, hi = np.percentile(ratios, [2.5, 97.5])
    return [round(float(lo), 4), round(float(hi), 4)]


def height_bin(h: int) -> str:
    for lo, hi, label in HEIGHT_BINS:
        if h >= lo and (hi is None or h < hi):
            return label
    raise ValueError("negative face height")


def exposures(report: dict) -> dict[tuple[str, int], dict]:
    return {(m["asset_id"], m["face_index"]): m for m in report["suspected_exposures"]}


def latency(report: dict) -> dict:
    lat = report["summary"]["latency"]
    return {**lat, "images_per_s_masking_only": round(1000.0 / lat["mean_ms"], 2)}


def wider_breakdown(report: dict, sidecar: dict, reps: int, seed: int) -> dict:
    fields = sidecar["face_fields"]
    col = {name: i for i, name in enumerate(fields)}
    exposed = exposures(report)
    blackout = {a["id"] for a in report["assets"] if a["blackout_frames"]}
    thresholds = report["thresholds"]
    col["below_floor"] = len(fields)  # derived: under the InsightFace box floor
    rows = []  # (image index, face attributes + below_floor, exposure entry or None)
    for img_index, (asset_id, entry) in enumerate(sidecar["images"].items()):
        scale = min(1.0, INSIGHT_MAX_SIDE / max(entry["width"], entry["height"]))
        for face_index, face in enumerate(entry["faces"]):
            below = min(face[col["height"]], face[col["width"]]) * scale < INSIGHT_MIN_BOX
            rows.append((img_index, (*face, int(below)), exposed.get((asset_id, face_index))))
    if len(rows) != report["summary"]["annotated_faces"]:
        raise ValueError("report and side-car describe different faces")
    if len(exposed) != report["summary"]["suspected_exposures"]:
        raise ValueError("duplicate exposure entries")
    n_images = len(sidecar["images"])
    rng = np.random.default_rng(seed)

    def group(predicate) -> dict:
        k_img = np.zeros(n_images, np.int64)
        n_img = np.zeros(n_images, np.int64)
        placement = application = 0
        profile = dict.fromkeys(COVERAGE_PROFILE, 0)
        for img_index, face, miss in rows:
            if not predicate(face):
                continue
            n_img[img_index] += 1
            if miss is not None:
                k_img[img_index] += 1
                profile[coverage_class(miss["coverage"], thresholds["min_coverage"])] += 1
                if miss["coverage"] < thresholds["min_coverage"]:
                    placement += 1
                else:
                    application += 1
        out = rate(int(k_img.sum()), int(n_img.sum()))
        out["exposure_cluster_bootstrap95"] = cluster_bootstrap(k_img, n_img, reps, rng)
        out["placement_failures"] = placement
        out["application_only_failures"] = application
        out["exposed_by_coverage"] = profile
        # Image level: of the photos holding at least one face of this group,
        # how many show at least one of them exposed.
        out["images"] = rate(int(((k_img > 0) & (n_img > 0)).sum()), int((n_img > 0).sum()))
        return out

    # WIDER's flags are correlated with size (small faces are mostly marked
    # blurred), so also report size within the CCTV-like "easy" conditions.
    def plain(f) -> bool:
        return all(f[col[k]] == 0 for k in ("blur", "occlusion", "pose", "illumination", "invalid"))

    result = {
        "overall": group(lambda f: True),
        "valid_faces": group(lambda f: f[col["invalid"]] == 0),
        "plain_faces": group(plain),
        "plain_by_height": {label: group(lambda f, lo=lo, hi=hi: plain(f) and f[col["height"]] >= lo
                                         and (hi is None or f[col["height"]] < hi))
                            for lo, hi, label in HEIGHT_BINS},
        "by_height": {label: group(lambda f, lo=lo, hi=hi: f[col["height"]] >= lo
                                   and (hi is None or f[col["height"]] < hi))
                      for lo, hi, label in HEIGHT_BINS},
        "by_min_height": {f">={lo}": group(lambda f, lo=lo: f[col["height"]] >= lo) for lo in (32, 64)},
        "insightface_box_floor": {
            "rule": f"min(height, width) * min(1, {INSIGHT_MAX_SIDE} / long image side) < {INSIGHT_MIN_BOX} px",
            **{f"{side} floor, height {label}": group(
                lambda f, lo=lo, hi=hi, below=int(side == "below"): f[col["below_floor"]] == below
                and f[col["height"]] >= lo and (hi is None or f[col["height"]] < hi))
               for side in ("below", "above") for lo, hi, label in HEIGHT_BINS},
            "below floor, all": group(lambda f: f[col["below_floor"]] == 1),
            "above floor, all": group(lambda f: f[col["below_floor"]] == 0),
        },
        "by_height_fine": {f"{lo}-{hi}": rate(*_count_height(rows, col, lo, hi))
                           for lo, hi in pairwise(FINE_EDGES)},
        "by_flag": {flag: {names[v]: group(lambda f, flag=flag, v=v: f[col[flag]] == v)
                           for v in names}
                    for flag, names in FLAG_VALUES.items()},
        "by_flag_and_height": {
            flag: {names[v]: {label: rate(*_count(rows, col, flag, v, lo, hi))
                              for lo, hi, label in HEIGHT_BINS}
                   for v in names}
            for flag, names in FLAG_VALUES.items() if flag in ("blur", "occlusion", "pose")
        },
        "blackout_images": len(blackout),
        "detector_unavailable_frames": report["summary"]["detector_unavailable_frames"],
        "images": n_images,
        "latency": latency(report),
    }
    return result


def _count(rows, col, flag, value, lo, hi) -> tuple[int, int]:
    k = n = 0
    for _img, face, miss in rows:
        h = face[col["height"]]
        if face[col[flag]] == value and h >= lo and (hi is None or h < hi):
            n += 1
            k += miss is not None
    return k, n


def _count_height(rows, col, lo, hi) -> tuple[int, int]:
    k = n = 0
    for _img, face, miss in rows:
        if lo <= face[col["height"]] < hi:
            n += 1
            k += miss is not None
    return k, n


def sweep_breakdown(report: dict, sidecar: dict) -> dict:
    exposed = exposures(report)
    min_coverage = report["thresholds"]["min_coverage"]
    cells: dict[tuple[str, int], list[int]] = {}
    application_only: dict[str, int] = {}  # mask placed, too few pixels changed
    for asset_id, entry in sidecar["images"].items():
        cell = cells.setdefault((entry["variant"], entry["height"]), [0, 0])
        cell[1] += 1
        miss = exposed.get((asset_id, 0))
        cell[0] += miss is not None
        if miss is not None and miss["coverage"] >= min_coverage:
            application_only[entry["variant"]] = application_only.get(entry["variant"], 0) + 1
    if sum(n for _k, n in cells.values()) != report["summary"]["annotated_faces"]:
        raise ValueError("report and side-car describe different faces")
    by_variant = {}
    for variant in sidecar["variants"]:
        heights = {str(h): rate(*cells[(variant, h)]) for h in sidecar["heights"]}
        k = sum(cells[(variant, h)][0] for h in sidecar["heights"])
        n = sum(cells[(variant, h)][1] for h in sidecar["heights"])
        safe = None  # smallest height from which every larger one exposes <= 5 %
        for h in sorted(sidecar["heights"], reverse=True):
            kh, nh = cells[(variant, h)]
            if kh / nh > 0.05:
                break
            safe = h
        by_variant[variant] = {"overall": rate(k, n), "by_height": heights,
                               "min_height_all_above_exposure_le_5pct": safe,
                               "application_only_failures": application_only.get(variant, 0)}
    return {"by_variant": by_variant, "latency": latency(report),
            "blackout_frames": report["summary"]["blackout_frames"]}


def mode_agreement(standard: dict, private: dict) -> dict:
    """Do detector-only (private) and full (standard) runs flag the same faces?"""
    a, b = set(exposures(standard)), set(exposures(private))
    return {"exposed_standard": len(a), "exposed_private": len(b),
            "only_standard": len(a - b), "only_private": len(b - a)}


def parse_timing_log(path: Path) -> dict[str, dict]:
    runs: dict[str, dict] = {}
    pattern = re.compile(r"^(\S+ \S+) (start|end)\s+(\S+)(?: rc=(\d+) wall_s=(\d+))? \|.*load averages?: ([\d.]+),? ([\d.]+),? ([\d.]+)")
    if not path.is_file():
        return runs
    for line in path.read_text(encoding="utf-8").splitlines():
        m = pattern.match(line)
        if not m:
            continue
        when, kind, label, rc, wall, *load = m.groups()
        run = runs.setdefault(label, {})
        run[f"{kind}_at"] = when
        run[f"load_{kind}"] = [float(v) for v in load]
        if kind == "end":
            run["wall_s"] = int(wall)
            run["rc"] = int(rc)
    return runs


def plot(summary: dict, path: Path) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    colors = {"live": "#257de0", "view": "#f47230", "reveal": "#00b894"}
    markers = {"live": "o", "view": "s", "reveal": "^"}
    names = {"live": "Live capture (Haar 1.1/8/60 px, pad 0.30)",
             "view": "Playback view (Haar 1.05/3/24 px, pad 0.35)",
             "reveal": "Reveal bystanders (Haar 1.05/3/20 px, pad 0.35)"}
    titles = {"clean": "Clean", "gauss_blur": "Gaussian blur (sigma 2 px)",
              "motion_blur": "Motion blur (9 px)", "jpeg30": "JPEG quality 30",
              "low_light": "Low light (gamma 2.2 + noise)",
              "rot30": "In-plane rotation +/-30 deg", "yaw45": "Yaw +/-45 deg (perspective)"}
    text, muted, grid = "#191919", "#666666", "#e6e6e6"
    plt.rcParams.update({"font.size": 9, "axes.edgecolor": grid, "axes.labelcolor": text,
                         "xtick.color": muted, "ytick.color": muted, "text.color": text})
    sweep = summary.get("sweep", {}).get("standard", {})
    variants = list(next(iter(sweep.values()))["by_variant"]) if sweep else []
    fig, axes = plt.subplots(2, 4, figsize=(13.5, 6.6), sharex=True, sharey=True)
    ticks = [16, 32, 64, 128]
    for ax, variant in zip(axes.flat, variants + ["wider"]):
        for preset in PRESETS:
            if variant == "wider":
                wider = summary.get("wider", {}).get(preset)
                if not wider:
                    continue
                fine = wider["by_height_fine"]
                xs = [math.sqrt(lo * hi) for lo, hi in pairwise(FINE_EDGES)]
                cells = [fine[f"{lo}-{hi}"] for lo, hi in pairwise(FINE_EDGES)]
            else:
                data = sweep.get(preset, {}).get("by_variant", {}).get(variant)
                if not data:
                    continue
                xs = [int(h) for h in data["by_height"]]
                cells = list(data["by_height"].values())
            keep = [i for i, c in enumerate(cells) if c["faces"]]
            xs, cells = [xs[i] for i in keep], [cells[i] for i in keep]
            ys = [100 * c["exposure"] for c in cells]
            lo = [100 * c["exposure_wilson95"][0] for c in cells]
            hi = [100 * c["exposure_wilson95"][1] for c in cells]
            ax.fill_between(xs, lo, hi, color=colors[preset], alpha=0.10, linewidth=0)
            ax.plot(xs, ys, color=colors[preset], linewidth=1.6, marker=markers[preset],
                    markersize=4.5, markeredgecolor="white", markeredgewidth=0.8,
                    solid_capstyle="round", label=names[preset])
        ax.set_title("WIDER FACE val, real photos (binned)" if variant == "wider"
                     else titles.get(variant, variant), fontsize=9, color=text, loc="left")
        ax.set_xscale("log", base=2)
        ax.set_xticks(ticks + ([8, 256] if variant == "wider" else []))
        ax.set_xticklabels([str(t) for t in ticks] + (["8", "256"] if variant == "wider" else []))
        ax.set_xlim(8, 256)
        ax.set_ylim(-3, 103)
        ax.set_yticks([0, 25, 50, 75, 100])
        ax.grid(True, color=grid, linewidth=0.6)
        ax.set_axisbelow(True)
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
    for ax in axes[1]:
        ax.set_xlabel("Face height (px)")
    for ax in axes[:, 0]:
        ax.set_ylabel("Faces exposed (%)")
    handles, labels = axes.flat[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="lower center", ncol=3, frameon=False, fontsize=9)
    fig.suptitle("Share of annotated faces the production masker leaves exposed, by face height "
                 "(synthetic sweep: 20 faces per point, 1280x720; band = 95% Wilson interval)",
                 fontsize=10, color=text, x=0.01, ha="left")
    fig.tight_layout(rect=(0, 0.06, 1, 0.96))
    fig.savefig(path, dpi=200, facecolor="white")
    plt.close(fig)


def markdown(summary: dict) -> str:
    out = ["# Masking recall: exposure by face size and condition", ""]
    def pct(c: dict) -> str:
        if not c["faces"]:
            return "-"
        lo, hi = c["exposure_wilson95"]
        return f"{100 * c['exposure']:.1f}% [{100 * lo:.1f}, {100 * hi:.1f}]"

    wider = summary.get("wider", {})
    for detector, block in (("InsightFace + Haar (production)", wider), ("Haar only", summary.get("wider_haar", {}))):
        if not block:
            continue
        out += [f"## WIDER FACE val - {detector}", "",
                "| group | faces | " + " | ".join(f"{p} exposure (Wilson 95%)" for p in PRESETS if p in block) + " |",
                "|---|---:|" + "---:|" * sum(p in block for p in PRESETS)]
        first = block[next(p for p in PRESETS if p in block)]
        groups = [("all faces", lambda b: b["overall"]), ("valid faces", lambda b: b["valid_faces"])]
        groups += [(f"height {label}", lambda b, label=label: b["by_height"][label]) for _l, _h, label in HEIGHT_BINS]
        groups += [(f"height {label}", lambda b, label=label: b["by_min_height"][label]) for label in (">=32", ">=64")]
        groups += [(f"{flag}: {name}", lambda b, flag=flag, name=name: b["by_flag"][flag][name])
                   for flag, names in FLAG_VALUES.items() for name in names.values()]
        groups += [("plain (clear, unoccluded, typical pose, normal light, valid)", lambda b: b["plain_faces"])]
        groups += [(f"plain, height {label}", lambda b, label=label: b["plain_by_height"][label])
                   for _l, _h, label in HEIGHT_BINS]
        for label, get in groups:
            out.append(f"| {label} | {get(first)['faces']} | "
                       + " | ".join(pct(get(block[p])) for p in PRESETS if p in block) + " |")
        out.append("")
    sweep = summary.get("sweep", {}).get("standard", {})
    if sweep:
        out += ["## Synthetic sweep (standard mode) - exposure % by face height", ""]
        for preset in PRESETS:
            if preset not in sweep:
                continue
            data = sweep[preset]["by_variant"]
            heights = list(next(iter(data.values()))["by_height"])
            out += [f"### {preset}", "", "| variant | " + " | ".join(heights) + " | safe from |",
                    "|---|" + "---:|" * (len(heights) + 1)]
            for variant, block in data.items():
                out.append(f"| {variant} | " + " | ".join(
                    f"{100 * block['by_height'][h]['exposure']:.0f}" if block["by_height"][h]["faces"] else "-"
                    for h in heights)
                    + f" | {block['min_height_all_above_exposure_le_5pct'] or '-'} |")
            out.append("")
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--wider-sidecar", type=Path)
    parser.add_argument("--sweep-sidecar", type=Path)
    parser.add_argument("--timing-log", type=Path)
    parser.add_argument("--bootstrap", type=int, default=2000)
    parser.add_argument("--seed", type=int, default=7)
    args = parser.parse_args(argv)
    reports = args.out_dir / "reports"

    def load(name: str) -> dict | None:
        path = reports / name
        return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None

    summary: dict = {"height_bins_px": [label for _l, _h, label in HEIGHT_BINS]}
    if args.wider_sidecar and args.wider_sidecar.is_file():
        sidecar = json.loads(args.wider_sidecar.read_text(encoding="utf-8"))
        summary["wider_counts"] = sidecar["counts"]
        for key, suffix in (("wider", "insight_private"), ("wider_haar", "haar")):
            for preset in PRESETS:
                report = load(f"wider_{preset}_{suffix}.json")
                if report:
                    block = wider_breakdown(report, sidecar, args.bootstrap, args.seed)
                    block["configuration"] = report["configuration"]
                    block["thresholds"] = report["thresholds"]
                    summary.setdefault(key, {})[preset] = block
    if args.sweep_sidecar and args.sweep_sidecar.is_file():
        sidecar = json.loads(args.sweep_sidecar.read_text(encoding="utf-8"))
        for mode in ("standard", "private"):
            for preset in PRESETS:
                report = load(f"sweep_{preset}_{mode}.json")
                if report:
                    summary.setdefault("sweep", {}).setdefault(mode, {})[preset] = sweep_breakdown(report, sidecar)
        for preset in PRESETS:
            std, prv = load(f"sweep_{preset}_standard.json"), load(f"sweep_{preset}_private.json")
            if std and prv:
                summary.setdefault("sweep_mode_agreement", {})[preset] = mode_agreement(std, prv)
    runs = parse_timing_log(args.timing_log) if args.timing_log else {}
    if runs:
        summary["runs"] = runs

    def wall_clock(label: str, images: int) -> dict | None:
        """Whole-run wall clock: decoding, masking and scoring, plus whatever
        else the machine was doing (see the load averages)."""
        run = runs.get(label)
        if not run or "wall_s" not in run or not run.get("start_at", "") < run.get("end_at", ""):
            return None
        return {"wall_s": run["wall_s"], "images_per_s_wall": round(images / max(1, run["wall_s"]), 2),
                "load_start": run["load_start"], "load_end": run["load_end"]}

    for key, label in (("wider", "insight"), ("wider_haar", "haar")):
        for preset, block in summary.get(key, {}).items():
            if clock := wall_clock(f"wider-{preset}-{label}", block["images"]):
                block["wall_clock"] = clock
    timing = {}
    for preset in PRESETS:
        report = load(f"timing300_{preset}_insight_private.json")
        if report:
            images = report["summary"]["processed_frames"]
            timing[preset] = {"images": images, **latency(report)}
            if clock := wall_clock(f"timing-{preset}", images):
                timing[preset]["wall_clock"] = clock
    if timing:
        summary["timing300"] = timing
    (args.out_dir / "recall_summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    (args.out_dir / "recall_tables.md").write_text(markdown(summary), encoding="utf-8")
    if "sweep" in summary or "wider" in summary:
        plot(summary, args.out_dir / "fig_recall.png")
    print(json.dumps({"written": ["recall_summary.json", "recall_tables.md", "fig_recall.png"]}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
