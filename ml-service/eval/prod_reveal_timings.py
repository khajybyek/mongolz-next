#!/usr/bin/env python3
"""Production reveal-job latency from the job timestamps alone (thesis Table 6-5).

Inputs: the JSON written by ``prod_reveal_timings.sql`` (required) and, when
given, by ``prod_reveal_concurrency.sql`` and ``prod_reveal_uptime.sql``. All
three are SELECT-only and return timestamps, numbers, booleans and the
method/status enums: no ids, e-mails, reasons, file names or embeddings.
``supabase db query -o json`` wraps the rows as ``{"rows": [...]}``.

Definitions (completed jobs unless stated):
  approval_wait    approved_at - created_at, for 4-eyes jobs only
                   (approval_required true AND approved_at set). A super-admin
                   self-approved job (approval_required false) carries
                   approved_at = its re-auth time, written by the web just
                   before the row, so its offset is <= 0 by construction and
                   is reported separately (self_approval_offset_s).
  queue_wait       started_at - coalesce(approved_at, created_at)
  processing       completed_at - started_at. Since the durable-jobs
                   migration (2026-09-11) claim_reveal_job() resets started_at
                   on EVERY claim, so for a retried job (worker_attempts > 1)
                   this is the last attempt only and the lost attempt sits in
                   queue_wait. Before that the worker stamped started_at itself
                   just before loading the job. Either way processing covers
                   download + decrypt + render + upload.
  proc_per_output_s  processing / output_duration_sec (output_duration_sec =
                   floor(frames / fps), so short clips are coarse)
  end_to_end       completed_at - created_at
Percentiles: linear interpolation between order statistics (numpy default,
the same as PostgreSQL percentile_cont).

Code version per job: Railway is deployed with ``railway up`` from a working
tree, so the code that served a job is not recorded anywhere. The proxy used
here is the latest origin/main commit touching ml-service/reveal_job.py,
face_masker.py or recording_pipeline.py (which holds _cubist_anonymize) whose
author date precedes the job (``--repo``). Jobs before the first commit
(00c43fc, 2026-05-15) ran code that is not in git at all.

Usage:
  python ml-service/eval/prod_reveal_timings.py prod_reveal_timings.json --out <dir> \
      [--concurrency prod_reveal_concurrency.json] [--uptime prod_reveal_uptime.json] \
      [--repo <checkout>] [--as-of ISO]
"""
from __future__ import annotations

import argparse
import csv
import json
import subprocess
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

# Reveal render algorithm per era (read from the code at the named commits).
ERAS = [
    ("E0", "2026-05-01T00:00:00+00:00",
     "pre-git (before 00c43fc, 2026-05-15 01:31 UTC): code not in git. 00c43fc's comments record "
     "three earlier speed-ups: identity match only every 10th frame 'on Railway CPU', detection on "
     "a <=640 px copy ('4x faster'), and InsightFace dropped from the blur pass ('5x' slower on the "
     "Railway free tier)"),
    ("E1", "2026-05-15T01:31:39+00:00",
     "00c43fc..cc63f6b: Haar (1.05 / 3 / 20 px) + cubist mosaic on every frame; identity match "
     "(InsightFace detect_all on a <=640 px copy) every 10th frame, boxes reused in between"),
    ("E2", "2026-09-06T13:27:10+00:00",
     "f4ba111..892846c: shared FaceMasker.mask (Haar 1.05 / 3 / 20 px every frame + InsightFace "
     "detect_all every 5th frame + 15-frame persistence + cubist) + identity match every 10th frame"),
    ("E3", "2026-12-06T08:20:49+00:00",
     "8a38190 (main): identity match every 5th frame + FaceMasker.mask_reveal (bystander fix); "
     "no production job yet"),
]
HOSTING = [
    # From the project notes (CLAUDE.md / memory), not verifiable from the database.
    ("2026-05-01T00:00:00+00:00", "Railway us-west2, trial plan"),
    ("2026-09-07T00:00:00+00:00", "Railway us-west2, paid plan"),
    ("2026-09-20T00:00:00+00:00", "Railway asia-southeast1, paid plan (date only)"),
]
WORKFLOW = [
    ("2026-05-01T00:00:00+00:00", "instant reveal (approval_required defaulted to true but was not "
                                  "enforced; approved_at never set)"),
    ("2026-06-08T01:16:57+00:00", "4-eyes enforced (149ab5d)"),
    ("2026-09-30T14:38:15+00:00", "4-eyes, super admin may self-approve (407b2d2 / a549d02)"),
    ("2026-12-06T14:00:04+00:00", "4-eyes; self-reveal off by default (20261206120000, a860853)"),
]
CODE_FILES = ("ml-service/reveal_job.py", "ml-service/face_masker.py", "ml-service/recording_pipeline.py")
METRICS = ("approval_wait_s", "queue_wait_s", "processing_s", "proc_per_output_s", "end_to_end_s")


def _rows(path: Path) -> list[dict]:
    data = json.loads(path.read_text())
    return data["rows"] if isinstance(data, dict) else data


def _ts(v) -> datetime | None:
    if v in (None, "", "NULL"):
        return None
    v = str(v).strip().replace(" ", "T", 1)
    if v.endswith("+00"):
        v = v[:-3] + "+00:00"
    return datetime.fromisoformat(v)


def _num(v) -> float | None:
    if v in (None, "", "NULL"):
        return None
    return float(v)


def _stats(values) -> dict:
    vals = [v for v in values if v is not None]
    if not vals:
        return {"n": 0}
    a = np.asarray(vals, dtype=np.float64)
    return {"n": int(a.size), "min": round(float(a.min()), 3), "p50": round(float(np.percentile(a, 50)), 3),
            "p90": round(float(np.percentile(a, 90)), 3), "max": round(float(a.max()), 3)}


def _label_at(table, when: datetime) -> str:
    out = table[0][1]
    for start, label in table:
        if datetime.fromisoformat(start) <= when:
            out = label
    return out


def _era(when: datetime) -> str:
    out = ERAS[0][0]
    for label, start, _desc in ERAS:
        if datetime.fromisoformat(start) <= when:
            out = label
    return out


def _code_commits(repo: Path | None) -> list[tuple[datetime, str, str]]:
    if repo is None:
        return []
    out = subprocess.run(
        ["git", "-c", "core.fsmonitor=false", "-C", str(repo), "log", "--format=%h|%aI|%s", "origin/main", "--",
         *CODE_FILES], capture_output=True, text=True, check=True).stdout
    commits = []
    for line in out.splitlines():
        sha, when, subject = line.split("|", 2)
        commits.append((datetime.fromisoformat(when), sha, subject))
    return sorted(commits)


def _proxy(commits, when: datetime) -> str | None:
    before = [c for c in commits if c[0] <= when]
    return before[-1][1] if before else ("pre-git" if commits else None)


def derive(rows: list[dict], conc: dict, as_of: datetime, commits) -> list[dict]:
    jobs = []
    for i, r in enumerate(rows):
        created, approved, started, completed = (_ts(r.get(k)) for k in
                                                 ("created_at", "approved_at", "started_at", "completed_at"))
        out_s = _num(r.get("output_duration_sec"))
        j = {
            "job_seq": i + 1,
            "created_at": created.isoformat(),
            "month": created.strftime("%Y-%m"),
            "era": _era(created),
            "code_proxy": _proxy(commits, created),
            "hosting_note": _label_at(HOSTING, created),
            "workflow": _label_at(WORKFLOW, created),
            "status": r["status"],
            "method": r["method"],
            "approval_required": bool(r.get("approval_required")),
            "self_approved": (r.get("approval_required") is False) and approved is not None,
            "worker_attempts": int(_num(r.get("worker_attempts")) or 0),
            "n_targets": _num(r.get("n_target_faces")) or _num(r.get("n_query_embeddings")),
            "time_bounded": r.get("target_start_sec") is not None,
            "output_duration_sec": out_s,
            "rec_seq": r.get("rec_seq"),
            "rec_duration_sec": _num(r.get("rec_duration_sec")),
            "rec_size_bytes": _num(r.get("rec_size_bytes")),
            "rec_from_camera": bool(r.get("rec_from_camera")),
        }
        if approved:
            key = "approval_wait_s" if j["approval_required"] else "self_approval_offset_s"
            j[key] = round((approved - created).total_seconds(), 3)
        elif r["status"] == "pending_approval":
            j["open_approval_wait_s"] = round((as_of - created).total_seconds(), 1)
        if started:
            j["queue_wait_s"] = round((started - (approved or created)).total_seconds(), 3)
        if started and completed:
            p = (completed - started).total_seconds()
            j["processing_s"] = round(p, 3)
            if out_s:
                j["proc_per_output_s"] = round(p / out_s, 3)
                # Originals are written at <= 15 fps (live capture and uploads alike).
                j["proc_s_per_frame_at_15fps"] = round(p / (out_s * 15), 3)
            rec_s = j["rec_duration_sec"]
            if rec_s and out_s and abs(rec_s - out_s) >= 1.5:
                # 2026-05-08 rows: file-mode uploads then stored their processing
                # window (ended_at - started_at) as duration_sec.
                j["rec_duration_inconsistent"] = True
        if completed:
            j["end_to_end_s"] = round((completed - created).total_seconds(), 3)
        c = conc.get(r["created_at"])
        if c:
            j["live_capture_overlap_s"] = _num(c.get("live_capture_overlap_sec"))
            j["uploads_overlapping"] = _num(c.get("uploads_overlapping"))
            j["queue_live_capture_overlap_s"] = _num(c.get("queue_live_capture_overlap_sec"))
            if j.get("processing_s"):
                j["live_capture_overlap_frac"] = round((j["live_capture_overlap_s"] or 0.0) / j["processing_s"], 3)
        jobs.append(j)
    return jobs


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("timings", type=Path)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--concurrency", type=Path)
    ap.add_argument("--uptime", type=Path)
    ap.add_argument("--repo", type=Path, help="git checkout with origin/main (code version per job)")
    ap.add_argument("--as-of", help="ISO time the query ran (open approval waits); default: now")
    a = ap.parse_args()
    as_of = _ts(a.as_of) if a.as_of else datetime.now(timezone.utc)
    rows = _rows(a.timings)
    conc = {c["created_at"]: c for c in _rows(a.concurrency)} if a.concurrency else {}
    commits = _code_commits(a.repo)
    jobs = derive(rows, conc, as_of, commits)
    done = [j for j in jobs if j["status"] == "completed"]

    def group(sel):
        return {m: _stats([j.get(m) for j in sel]) for m in METRICS}

    report = {
        "source": a.timings.name,
        "as_of": as_of.isoformat(),
        "jobs_total": len(jobs),
        "status_counts": {s: sum(j["status"] == s for j in jobs) for s in sorted({j["status"] for j in jobs})},
        "completed": len(done),
        "completed_4eyes_with_approval": sum(1 for j in done if "approval_wait_s" in j),
        "completed_self_approved": sum(j["self_approved"] for j in done),
        "completed_without_approval_record": sum(1 for j in done if "approval_wait_s" not in j
                                                 and not j["self_approved"]),
        "self_approval_offset_s": _stats([j.get("self_approval_offset_s") for j in done]),
        "pending_approval": [{k: j.get(k) for k in ("job_seq", "created_at", "open_approval_wait_s", "rec_seq")}
                             for j in jobs if j["status"] == "pending_approval"],
        "first_completed": done[0]["created_at"] if done else None,
        "last_completed": done[-1]["created_at"] if done else None,
        "all": group(done),
        "by_month": {m: group([j for j in done if j["month"] == m]) for m in sorted({j["month"] for j in done})},
        "by_era": {e[0]: {"code": e[2], **group([j for j in done if j["era"] == e[0]])} for e in ERAS},
        "proc_s_per_frame_at_15fps_by_era": {e[0]: _stats([j.get("proc_s_per_frame_at_15fps") for j in done
                                                           if j["era"] == e[0]]) for e in ERAS},
        "eras": [{"label": e[0], "from_utc": e[1], "code": e[2]} for e in ERAS],
        "hosting_notes": [{"from_utc": h[0], "note": h[1]} for h in HOSTING],
        "workflow_notes": [{"from_utc": w[0], "note": w[1]} for w in WORKFLOW],
        "code_commits_considered": [{"sha": c[1], "author_date": c[0].isoformat(), "subject": c[2]}
                                    for c in commits],
        "jobs": jobs,
    }
    # Recordings revealed more than once (rec_seq is an ordinal, not an id):
    # repeated renders of one input across code versions, hosts and load.
    same: dict = {}
    for j in done:
        if j.get("rec_seq") is not None and j.get("processing_s") is not None:
            same.setdefault(j["rec_seq"], []).append(
                {k: j.get(k) for k in ("job_seq", "created_at", "era", "code_proxy", "output_duration_sec",
                                       "processing_s", "proc_per_output_s", "live_capture_overlap_s")})
    report["same_recording_repeats"] = {str(k): v for k, v in same.items() if len(v) > 1}
    if a.uptime:
        report["uptime_around_retried_jobs"] = {}
        for row in _rows(a.uptime):
            d = report["uptime_around_retried_jobs"].setdefault(str(row["job_seq"]), {
                "worker_attempts": row["worker_attempts"], "probes": 0, "ml_ok_false": 0, "db_ok_false": 0,
                "web_ok_false": 0, "first_probe": row["checked_at"], "last_probe": row["checked_at"]})
            d["probes"] += 1
            for k in ("ml_ok", "db_ok", "web_ok"):
                if row.get(k) is False:
                    d[f"{k}_false"] += 1
            d["last_probe"] = row["checked_at"]
    a.out.mkdir(parents=True, exist_ok=True)
    (a.out / "prod_reveal_stats.json").write_text(json.dumps(report, indent=1))
    cols = ["job_seq", "created_at", "month", "era", "code_proxy", "status", "method", "approval_required",
            "self_approved", "worker_attempts", "n_targets", "rec_seq", "rec_from_camera", "output_duration_sec",
            "rec_duration_sec", "approval_wait_s", "self_approval_offset_s", "open_approval_wait_s",
            "queue_wait_s", "processing_s", "proc_per_output_s", "proc_s_per_frame_at_15fps", "end_to_end_s",
            "live_capture_overlap_s", "live_capture_overlap_frac", "queue_live_capture_overlap_s",
            "uploads_overlapping", "rec_duration_inconsistent"]
    with (a.out / "prod_reveal_jobs_derived.csv").open("w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for j in jobs:
            w.writerow(j)

    print(f"{'#':>2} {'created (UTC)':19} {'era':3} {'code':8} {'att':>3} {'tg':>2} {'cam':>3} {'out_s':>5} "
          f"{'queue':>8} {'proc':>8} {'s/out_s':>8} {'e2e':>8} {'live_ovl':>8}")
    for j in done:
        print(f"{j['job_seq']:>2} {j['created_at'][:19]:19} {j['era']:3} {str(j['code_proxy'])[:8]:8} "
              f"{j['worker_attempts']:>3} {(j['n_targets'] or 0):>2.0f} {'y' if j['rec_from_camera'] else 'n':>3} "
              f"{j.get('output_duration_sec') or 0:>5.0f} {j.get('queue_wait_s', float('nan')):>8.2f} "
              f"{j.get('processing_s', float('nan')):>8.1f} {j.get('proc_per_output_s', float('nan')):>8.2f} "
              f"{j.get('end_to_end_s', float('nan')):>8.1f} {j.get('live_capture_overlap_s') or 0:>8.1f}")
    print("\nSame recording rendered more than once (rec_seq: job era/code -> processing s, s per output s):")
    for k, v in report["same_recording_repeats"].items():
        print(f"  rec {k:>3}: " + "; ".join(
            f"#{x['job_seq']} {x['created_at'][:10]} {x['era']}/{x['code_proxy']}: {x['processing_s']:.1f} s "
            f"({x['proc_per_output_s']:.2f})" for x in v))
    for name, g in ([("ALL", report["all"])] + list(report["by_month"].items())
                    + [(k, v) for k, v in report["by_era"].items()]):
        print(f"\n[{name}]")
        for m in METRICS:
            if m in g and g[m].get("n"):
                print(f"  {m:20} {g[m]}")
    print("\nper frame at 15 fps by era:", json.dumps(report["proc_s_per_frame_at_15fps_by_era"]))
    print("approval:", {k: report[k] for k in ("completed_4eyes_with_approval", "completed_self_approved",
                                               "completed_without_approval_record", "self_approval_offset_s",
                                               "pending_approval")})
    if "uptime_around_retried_jobs" in report:
        print("uptime around retried jobs:", report["uptime_around_retried_jobs"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
