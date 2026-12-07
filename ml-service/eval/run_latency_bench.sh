#!/usr/bin/env bash
# Re-run the whole latency benchmark (thesis Table 6-5 / R9) with one command:
#
#   ml-service/eval/run_latency_bench.sh <faces_dir> <out_dir> [legacy_ml_dir ...]
#
#   faces_dir      >= 3 portrait images (e.g. the StyleGAN3 set from
#                  fetch_face_samples.py; synthetic, not real people)
#   out_dir        results directory (created; live runs already in it are kept)
#   legacy_ml_dir  optional ml-service/ directories of other checkouts (e.g.
#                  worktrees at 892846c and cc63f6b, the code that served the
#                  November and May production reveal jobs); each one's reveal
#                  render is timed on the same clip as reveal_results_<sha>.json
#
# Steps: live (18 runs of 60 s: 960x540 and 1280x720 x 1/2/3 faces x 3 reps),
# isolate (the same components one call at a time), reveal (+ legacy),
# simulate (from the live runs and from the isolated costs), summarize, and the
# figure when PROD_STATS points at prod_reveal_stats.json.
#
# Shared machines: every timed run first waits (up to QUIET_MAX_WAIT s) until
# other processes use <= QUIET_OTHERS %CPU (100 = one core) and the 1-min load
# average is <= QUIET_LOAD; a live run during which other processes averaged
# more is flagged "contended" and repeated up to RETRY_CONTENDED more times
# (all attempts are kept; summarize uses the least contended one). Every run
# records its load averages. A background logger (cpu_logger.sh) also records
# the CPU of the benchmark versus everything else every 15 s.
#
# Environment: PYTHON (default: the ml-service venv next to this script, else
# python3), QUIET_MAX_WAIT (default 900; 0 disables the gate), QUIET_OTHERS
# (default 300), QUIET_LOAD (default 10), RETRY_CONTENDED (default 2),
# PROD_STATS (optional). ~40 min on an idle Apple M2, longer while it waits.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
faces="${1:?usage: $0 <faces_dir> <out_dir> [legacy_ml_dir ...]}"
out="${2:?usage: $0 <faces_dir> <out_dir> [legacy_ml_dir ...]}"
shift 2
py="${PYTHON:-}"
if [[ -z "$py" ]]; then
  for cand in "$here/venv.nosync/bin/python" "$here/venv/bin/python"; do
    [[ -x "$cand" ]] && py="$cand" && break
  done
fi
py="${py:-python3}"
if ! "$py" -c 'import cryptography, cv2, insightface, onnxruntime' 2>/dev/null; then
  echo "error: $py lacks the ml-service dependencies; set PYTHON=<ml-service venv>/bin/python" >&2
  exit 2
fi
gate=(--quiet-max-wait "${QUIET_MAX_WAIT:-900}" --quiet-others "${QUIET_OTHERS:-300}"
      --quiet-load "${QUIET_LOAD:-10}")
mkdir -p "$out"
"$here/eval/cpu_logger.sh" "$out/cpu_log.txt" &
logger=$!
trap 'kill "$logger" 2>/dev/null || true' EXIT

bench() { "$py" "$here/eval/latency_bench.py" "$@"; }
echo "== start: $(uptime)"
bench live --faces "$faces" --out "$out" --resume "${gate[@]}" --retry-contended "${RETRY_CONTENDED:-2}"
bench isolate --faces "$faces" --out "$out" --isolate-seconds 10 "${gate[@]}"
# Reveal: code versions interleaved repetition by repetition (load drift hits all alike).
for rep in 1 2 3; do
  bench reveal --faces "$faces" --out "$out" --reps "$rep" --resume "${gate[@]}"
  for legacy in "$@"; do
    sha="$(git -c core.fsmonitor=false -C "$legacy" rev-parse --short HEAD 2>/dev/null || basename "$(dirname "$legacy")")"
    bench reveal --faces "$faces" --out "$out" --ml-dir "$legacy" --reveal-tag "_$sha" --reps "$rep" --resume \
      --no-view "${gate[@]}"
  done
done
bench simulate --out "$out"
bench simulate --out "$out" --sim-source isolate
bench summarize --out "$out"
if [[ -n "${PROD_STATS:-}" ]]; then
  "$py" "$here/eval/latency_figure.py" --prod "$PROD_STATS" --bench "$out" --out "$out/fig_latency.png"
fi
echo "== end:   $(uptime)"
