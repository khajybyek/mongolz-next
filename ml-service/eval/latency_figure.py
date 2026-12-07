#!/usr/bin/env python3
"""Figure for the latency evaluation (thesis Table 6-5 / R9).

Left:  production reveal jobs — processing seconds per second of output video,
       one dot per completed job, grouped by the code period that served it
       (box = IQR, bar = median; log scale), with the real-time line. Optional
       hollow markers: the same code versions rendering one synthetic clip on
       the benchmark machine (a local reference, not production).
Right: live masking path on the benchmark machine — grey: FaceMasker.mask alone
       (``isolate``); colour: per-frame masking time
       (FaceMasker.mask inside RecordingSession._emit_frame) of every masked
       frame of the selected run of each repetition, per resolution x face
       count (box = IQR, whiskers p5–p95, tick = p99), with the 66.7 ms budget
       of 15 fps and, under each box, the share of output frames the lag guard
       re-emitted and the effective (freshly masked) frame rate.

Usage:
  python ml-service/eval/latency_figure.py --prod <prod_reveal_stats.json> \
      --bench <bench out dir> --out fig_latency.png [--machine "Apple M2"]
"""
from __future__ import annotations

import argparse
import json
import statistics
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
from matplotlib.ticker import FixedLocator, FuncFormatter, NullFormatter, NullLocator  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
from latency_bench import select_attempts  # noqa: E402

# Reference palette, slots 1-2 (validated: CVD dE 26.6, normal 35.2; orange < 3:1 -> labelled).
BLUE, ORANGE = "#257de0", "#f47230"
INK, INK2 = "#191919", "#666666"
GRID, AXIS = "#e7e7e7", "#c2c2c2"
BUDGET_MS = 1000.0 / 15

ERA_TICKS = {
    "E0": "8–15 May\npre-git build",
    "E1": "16–18 May\n00c43fc … cc63f6b",
    "E2": "30 Sep – 10 Nov\n88803cb / 892846c",
}


def _style(ax):
    for side in ("top", "right"):
        ax.spines[side].set_visible(False)
    for side in ("left", "bottom"):
        ax.spines[side].set_color(AXIS)
        ax.spines[side].set_linewidth(0.8)
    ax.tick_params(colors=INK2, labelsize=8.5, length=3, width=0.6)
    ax.yaxis.grid(True, which="major", color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)


def _num(v: float) -> str:
    return f"{v:,.0f}" if v >= 10 else (f"{v:.1f}" if v >= 1 else f"{v:.2f}")


def _log_axis(ax, ticks):
    ax.set_yscale("log")
    ax.yaxis.set_major_locator(FixedLocator(ticks))
    ax.yaxis.set_major_formatter(FuncFormatter(lambda v, _p: _num(v)))
    ax.yaxis.set_minor_locator(NullLocator())
    ax.yaxis.set_minor_formatter(NullFormatter())


def _box(ax, x, vals, width, color=INK, whiskers=None):
    q1, med, q3 = np.percentile(vals, [25, 50, 75])
    ax.add_patch(plt.Rectangle((x - width / 2, q1), width, q3 - q1, facecolor="none", edgecolor=color,
                               linewidth=1.0, zorder=4))
    ax.plot([x - width / 2, x + width / 2], [med, med], color=color, linewidth=1.8, zorder=5,
            solid_capstyle="butt")
    if whiskers:
        lo, hi = np.percentile(vals, whiskers)
        ax.plot([x, x], [lo, q1], color=color, linewidth=0.8, zorder=4)
        ax.plot([x, x], [q3, hi], color=color, linewidth=0.8, zorder=4)
    return med


def left_panel(ax, prod: dict, refs: list[dict]):
    jobs = [j for j in prod["jobs"] if j["status"] == "completed" and j.get("proc_per_output_s")]
    periods = [p for p in ERA_TICKS if any(j.get("era") == p for j in jobs)]
    rng = np.random.default_rng(11)
    pos = {}
    for i, p in enumerate(periods):
        sel = [j for j in jobs if j.get("era") == p]
        ys = np.array([j["proc_per_output_s"] for j in sel])
        xs = i + rng.uniform(-0.17, 0.17, len(ys))
        ax.scatter(xs, ys, s=26, color=BLUE, edgecolors="white", linewidths=0.9, zorder=6)
        for j, x, y in zip(sel, xs, ys):
            pos[j["job_seq"]] = (float(x), float(y))
        med = _box(ax, i, ys, 0.56)
        ax.text(i + 0.31, med, f"median {_num(med)}", va="center", ha="left", fontsize=7.5, color=INK)
        ax.text(i, 0.36, f"n = {len(ys)}", ha="center", va="bottom", fontsize=7.5, color=INK2)

    arrow = dict(arrowstyle="-", color=INK2, linewidth=0.6, shrinkA=1, shrinkB=3)
    # Same recording rendered under two code periods: connect the two dots.
    for seqs in prod.get("same_recording_repeats", {}).values():
        per = {x["era"] for x in seqs}
        if len(per) > 1 and {"E1", "E2"} <= per:
            b = next(x for x in seqs if x["era"] == "E1")
            c = next(x for x in seqs if x["era"] == "E2")
            (x0, y0), (x1, y1) = pos[b["job_seq"]], pos[c["job_seq"]]
            ax.plot([x0, x1], [y0, y1], color=INK2, linewidth=0.7, zorder=3)
            ax.annotate(f"same {b['output_duration_sec']:.0f}-s clip: {_num(b['proc_per_output_s'])} in May,\n"
                        f"{_num(c['proc_per_output_s'])} in Nov ({c['proc_per_output_s'] / b['proc_per_output_s']:.0f}×)",
                        xy=((x0 + x1) / 2, np.sqrt(y0 * y1)), xytext=(1.42, 3.3), fontsize=7.2, color=INK,
                        ha="left", va="center", arrowprops=arrow)
    # Same recording, both in period C: alone vs while a live camera recorded.
    for seqs in prod.get("same_recording_repeats", {}).values():
        cs = [x for x in seqs if x.get("era") == "E2"]
        busy = [x for x in cs if (x.get("live_capture_overlap_s") or 0) > 0.9 * x["processing_s"]]
        calm = [x for x in cs if (x.get("live_capture_overlap_s") or 0) < 0.1 * x["processing_s"]]
        if busy and calm:
            x, y = pos[busy[0]["job_seq"]]
            ax.annotate(f"same {busy[0]['output_duration_sec']:.0f}-s clip twice on 10 Nov:\n"
                        f"{_num(calm[0]['proc_per_output_s'])} alone, {_num(busy[0]['proc_per_output_s'])} while a live\n"
                        "camera was recorded on the same service", xy=(x, y), xytext=(1.25, 150), fontsize=7.2,
                        color=INK, ha="left", va="center", arrowprops=arrow)
            break
    for j in jobs:
        if j.get("worker_attempts", 0) >= 2:
            x, y = pos[j["job_seq"]]
            ax.annotate(f"{j['output_duration_sec']:.0f}-s live-camera clip, {j['n_targets']:.0f} targets: "
                        f"{j['processing_s']:,.0f} s\n(2nd claim; first claim lost, "
                        f"{j['queue_wait_s']:,.0f} s queue)", xy=(x, y), xytext=(2.27, 6.0), fontsize=7.2,
                        color=INK, ha="left", va="center", arrowprops=arrow)
    slow = [j for j in jobs if j.get("era") == "E0" and j["proc_per_output_s"] > 20]
    if slow:
        x, y = pos[max(slow, key=lambda j: j["proc_per_output_s"])["job_seq"]]
        lo, hi = min(j["proc_per_output_s"] for j in slow), max(j["proc_per_output_s"] for j in slow)
        ax.annotate(f"{len(slow)} jobs on 8 and 10 May: {lo:.0f}–{hi:.0f}\n(pre-git build: not in git; 00c43fc's comments\nrecord earlier, slower reveal versions)",
                    xy=(x, y), xytext=(-0.45, 210), fontsize=7.2, color=INK, ha="left", va="center",
                    arrowprops=arrow)

    xm = None
    if refs:
        xm = len(periods) + 0.1
        ax.axvspan(len(periods) - 0.45, len(periods) + 0.75, color="#f4f4f4", zorder=0, linewidth=0)
        for r in refs:
            ax.scatter([xm], [r["value"]], marker=r["marker"], s=34, facecolor="white", edgecolor=INK,
                       linewidths=1.1, zorder=6)
            ax.text(xm + 0.13, r["value"], r["label"], va="center", ha="left", fontsize=6.8, color=INK,
                    linespacing=1.05)
    ax.axhline(1.0, color=INK, linewidth=0.9, zorder=2)
    ax.text(-0.45, 0.94, "real time (1 s of processing per 1 s of video)", ha="left", va="top", fontsize=7.5,
            color=INK)
    ticks = list(range(len(periods))) + ([xm] if xm is not None else [])
    labels = [ERA_TICKS[p] for p in periods] + (["Apple M2, local\n(synthetic clip)"] if xm is not None else [])
    ax.set_xticks(ticks, labels, fontsize=8, color=INK)
    ax.set_xlim(-0.55, len(periods) + (0.8 if xm is not None else -0.45))
    _log_axis(ax, [0.5, 1, 2, 5, 10, 20, 50, 100, 200])
    ax.set_ylim(0.33, 330)
    ax.set_ylabel("processing time per second of output video (s)", fontsize=8.5, color=INK2)
    ax.set_title("Production reveal jobs (Railway CPU), by code era", loc="left", fontsize=10,
                 color=INK, fontweight="semibold", pad=8)
    n = len(jobs)
    note = (f"One dot per completed job (n = {n}, 8 May – 10 Nov 2026); box = IQR, bar = median. Processing = "
            "completed_at − started_at\n(download + decrypt + render + upload; the last claim) ÷ output clip "
            "length. May code: Haar-only masking + identity match every 10th frame;\nSep–Nov: shared FaceMasker "
            "(+ InsightFace every 5th frame) + match every 10th.\nHosts (project notes): Railway us-west2 until "
            "20 Sep, asia-southeast1 after.")
    if refs:
        note += ("\nLocal markers: the same code versions rendering one synthetic 60-frame 960×540 clip (3 faces), "
                 "per output second at 15 fps.")
    ax.text(0.0, -0.17, note, transform=ax.transAxes, fontsize=6.9, color=INK2, va="top", linespacing=1.2)
    _style(ax)
    ax.xaxis.grid(False)


def _isolate_ms(r: dict) -> np.ndarray:
    reps = r.get("mask_ms_per_rep")
    return np.array([v for ms in reps for v in ms] if reps else r["mask_ms_best_per_frame"], dtype=float)


def right_panel(ax, results: list[dict], traces: dict, machine: str, isolate: list[dict]):
    conds = sorted({(r["width"], r["height"], r["faces"]) for r in results}, key=lambda c: (c[0] * c[1], c[2]))
    iso = {(r["width"], r["height"], r["faces"]): r for r in isolate}
    rng = np.random.default_rng(5)
    colors = {}
    dx_iso, dx_live = (-0.2, 0.14) if iso else (0.0, 0.0)
    for i, (w, h, n) in enumerate(conds):
        color = colors.setdefault((w, h), [BLUE, ORANGE][len(colors) % 2])
        runs = [r for r in results if (r["width"], r["height"], r["faces"]) == (w, h, n)]
        ms = np.concatenate([np.array([row[1] for row in traces[r["label"]]["mask"]], dtype=float) for r in runs])
        show = ms if len(ms) <= 1500 else rng.choice(ms, 1500, replace=False)
        xl = i + dx_live
        xs = xl + rng.uniform(-0.16, 0.16, len(show))
        ax.scatter(xs, show, s=3, color=color, alpha=0.25, linewidths=0, zorder=2, rasterized=True)
        _box(ax, xl, ms, 0.4, whiskers=(5, 95))
        p50, p95, p99 = np.percentile(ms, [50, 95, 99])
        ax.scatter([xl], [p99], marker="_", s=80, color=INK, linewidths=1.3, zorder=5)
        held = sum(r["frames_held"] for r in runs) / max(1, sum(r["frames_emitted"] for r in runs))
        eff = statistics.median(r["fresh_fps"] for r in runs)
        lines = []
        if (w, h, n) in iso:
            ims = _isolate_ms(iso[(w, h, n)])
            xi = i + dx_iso
            ax.scatter(xi + rng.uniform(-0.07, 0.07, len(ims)), ims, s=3, color=INK2, alpha=0.3, linewidths=0,
                       zorder=2, rasterized=True)
            _box(ax, xi, ims, 0.2, color=INK2, whiskers=(5, 95))
            i50, i95, i99 = np.percentile(ims, [50, 95, 99])
            ax.scatter([xi], [i99], marker="_", s=50, color=INK2, linewidths=1.3, zorder=5)
            lines.append(f"isolated {i50:,.0f} / {i95:,.0f} / {i99:,.0f}")
        lines += [f"live {p50:,.0f} / {p95:,.0f} / {p99:,.0f}", f"held {100 * held:.0f}% · {eff:.1f} fresh fps"]
        ax.text(i, 0.012, "\n".join(lines), transform=ax.get_xaxis_transform(), ha="center", va="bottom",
                fontsize=6.5, color=INK2, linespacing=1.1)
    ax.axhline(BUDGET_MS, color=INK, linewidth=0.9, zorder=3)
    ax.text(1.008, BUDGET_MS, "66.7 ms\n= 15 fps\nbudget", transform=ax.get_yaxis_transform(), ha="left",
            va="center", fontsize=7.5, color=INK, clip_on=False, linespacing=1.1)
    ax.set_xticks(range(len(conds)), [f"{n} face{'s' if n > 1 else ''}" for (_w, _h, n) in conds], fontsize=8.5,
                  color=INK)
    ax.set_xlim(-0.6, len(conds) - 0.4)
    allms = np.concatenate([np.array([row[1] for row in traces[r["label"]]["mask"]], dtype=float) for r in results])
    top = float(np.percentile(allms, 99.8)) * 1.5
    ticks = [t for t in (2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000) if t <= top * 1.2]
    _log_axis(ax, ticks)
    low = min(float(np.percentile(allms, 0.2)), *(float(np.percentile(_isolate_ms(r), 0.2)) for r in isolate)) \
        if isolate else float(np.percentile(allms, 0.2))
    ax.set_ylim(max(1.0, low / 4.5), top)
    for (w, h), color in colors.items():
        idx = [i for i, c in enumerate(conds) if (c[0], c[1]) == (w, h)]
        ax.plot([min(idx) - 0.3, max(idx) + 0.3], [-0.085, -0.085], transform=ax.get_xaxis_transform(),
                color=color, linewidth=2.2, clip_on=False, solid_capstyle="round")
        ax.text(statistics.mean(idx), -0.11, f"{w}×{h}", transform=ax.get_xaxis_transform(), ha="center",
                va="top", fontsize=8.5, color=INK)
    ax.set_ylabel("masking time per frame (ms)", fontsize=8.5, color=INK2)
    ax.set_title(f"Live masking path on {machine}: time per frame", loc="left", fontsize=10, color=INK,
                 fontweight="semibold", pad=8)
    reps = sorted({r["rep"] for r in results})
    secs = sorted({round(r["source_seconds"]) for r in results})
    sizes = sorted({r["portrait_px"] for r in results})
    loads = [r["loadavg_before"][0] for r in results] + [r["loadavg_after"][0] for r in results]
    others = [(r.get("during") or {}).get("others_cpu_pct_mean") for r in results]
    others = [o for o in others if o is not None]
    contended = sum(bool((r.get("during") or {}).get("contended")) for r in results)
    note = ""
    if iso:
        io = [(r.get("during") or {}).get("others_cpu_pct_mean") for r in isolate]
        io = [o for o in io if o is not None]
        note += ("Grey (left of each pair): FaceMasker.mask alone, one frame after another (3 × 150 frames"
                 + (f"; other processes {min(io) / 100:.1f}–{max(io) / 100:.1f} cores" if io else "") + ").\n")
    note += (f"Colour: every masked frame of {len(reps)} × {'/'.join(map(str, secs))}-s runs of the production "
             f"RecordingSession loop (15 fps paced synthetic source, StyleGAN3 faces\n{'/'.join(map(str, sizes))} px; "
             "Haar 1.1/8/60 px every frame + InsightFace every 5th, HLS + original encoders, 1 Hz ArcFace task "
             "in the same process).\nBox = IQR, whiskers p5–p95, tick = p99; numbers = p50 / p95 / p99 ms. held = "
             "output frames the lag guard (> 0.5 s behind)\nre-emitted; fresh fps = newly masked frames/s.\n"
             f"Shared machine, 1-min load {min(loads):.0f}–{max(loads):.0f}")
    if others:
        note += f"; other processes {min(others) / 100:.1f}–{max(others) / 100:.1f} of 8 cores during live runs"
    note += f" ({contended} of {len(results)} contended): indicative timings."
    ax.text(0.0, -0.2, note, transform=ax.transAxes, fontsize=6.7, color=INK2, va="top", linespacing=1.2)
    _style(ax)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prod", type=Path, required=True)
    ap.add_argument("--bench", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--machine", default="Apple M2")
    a = ap.parse_args()
    prod = json.loads(a.prod.read_text())
    results = select_attempts(json.loads((a.bench / "live_results.json").read_text()))
    traces = json.loads((a.bench / "live_traces.json").read_text())
    refs = []
    era = {"cc63f6b": ("May code cc63f6b", "o"), "892846c": ("Nov code 892846c", "D")}
    for p in sorted(a.bench.glob("reveal_results*.json")):
        rr = json.loads(p.read_text())
        if not rr:
            continue
        sha = (rr[0].get("code_sha") or "?")[:7]
        name, marker = era.get(sha, (f"main {sha}", "s"))
        med_ms = statistics.median(r["reveal_ms_per_frame"] for r in rr)
        refs.append({"value": med_ms * 15 / 1000, "marker": marker,
                     "label": f"{name}: {_num(med_ms * 15 / 1000)}"})
    plt.rcParams["font.family"] = ["Helvetica Neue", "Helvetica", "Arial", "DejaVu Sans"]
    fig, (left, right) = plt.subplots(1, 2, figsize=(14.2, 6.4), gridspec_kw={"width_ratios": [1.12, 1.25]})
    left_panel(left, prod, refs)
    iso_path = a.bench / "isolate_results.json"
    isolate = json.loads(iso_path.read_text()) if iso_path.exists() else []
    right_panel(right, results, traces, a.machine, isolate)
    fig.subplots_adjust(left=0.055, right=0.955, top=0.93, bottom=0.25, wspace=0.17)
    fig.savefig(a.out, dpi=200, facecolor="white")
    print(f"wrote {a.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
