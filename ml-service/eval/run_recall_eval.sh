#!/usr/bin/env bash
# Re-run the masking recall evaluation with one command (WIDER FACE val and
# the synthetic size sweep), logging `uptime` load averages next to every
# timing so a run on a busy machine can be repeated in a quiet window.
#
#   PY=ml-service/venv/bin/python \
#   WIDER_ROOT=/private/eval/widerface        # holds WIDER_val/images
#   WIDER_GT=/private/eval/widerface/wider_face_val_bbx_gt.txt
#   FACES_DIR=/private/eval/synthetic-faces   # generated faces of nobody
#   OUT_DIR=/private/eval/recall-out \
#   ml-service/eval/run_recall_eval.sh [wider] [haar] [sweep] [timing] [summary]
#
# Steps (default: all): wider = 3 presets, InsightFace + Haar, detector-only
# (private) mode; haar = the same with Haar alone (what Haar contributes);
# sweep = synthetic frames, both privacy modes; timing = a fixed 300-image
# WIDER subset per preset, one run at a time; summary = tables, Wilson
# intervals and figures. PRESETS="view reveal" / MODES="private" narrow a step
# (e.g. to run presets as parallel processes); JOBS sets the sweep generator's
# worker count. Media stays outside the repo.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${PY:-python3}"
: "${OUT_DIR:?set OUT_DIR}"
mkdir -p "$OUT_DIR/reports"
LOG="$OUT_DIR/timing.log"
STEPS=("$@")
[ ${#STEPS[@]} -eq 0 ] && STEPS=(wider haar sweep timing summary)
read -r -a PRESETS <<<"${PRESETS:-live view reveal}"
read -r -a MODES <<<"${MODES:-standard private}"

want() { local s; for s in "${STEPS[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# Which code produced the reports: commit and number of uncommitted files.
join() { local IFS=,; echo "$*"; }
GIT=(git -c core.fsmonitor=false -C "$HERE")
echo "$(date '+%F %T') begin steps=$(join "${STEPS[@]}") presets=$(join "${PRESETS[@]}")" \
  "commit=$("${GIT[@]}" rev-parse --short HEAD 2>/dev/null || echo unknown)" \
  "uncommitted=$("${GIT[@]}" status --porcelain 2>/dev/null | wc -l | tr -d ' ') | $(uptime)" >>"$LOG"

# evaluate_masking exits 2 when it found suspected exposures: that is a result.
run_eval() {  # label manifest report detector preset mode
  local start end rc=0
  echo "$(date '+%F %T') start $1 | $(uptime)" >>"$LOG"
  start=$(date +%s)
  "$PY" -I "$HERE/evaluate_masking.py" --manifest "$2" --report "$3" \
    --detector "$4" --preset "$5" --privacy-mode "$6" >/dev/null || rc=$?
  end=$(date +%s)
  echo "$(date '+%F %T') end   $1 rc=$rc wall_s=$((end - start)) | $(uptime)" >>"$LOG"
  [ "$rc" -le 2 ] || { echo "evaluation $1 failed (rc=$rc)" >&2; exit 1; }
}

if want wider || want haar || want timing; then
  : "${WIDER_ROOT:?set WIDER_ROOT}" "${WIDER_GT:?set WIDER_GT}"
  [ -f "$WIDER_ROOT/manifest_wider_val.json" ] || "$PY" -I "$HERE/widerface_manifest.py" \
    --gt "$WIDER_GT" --root "$WIDER_ROOT" --sidecar "$WIDER_ROOT/sidecar_wider_val.json"
fi
if want wider; then
  for p in "${PRESETS[@]}"; do
    run_eval "wider-$p-insight" "$WIDER_ROOT/manifest_wider_val.json" \
      "$OUT_DIR/reports/wider_${p}_insight_private.json" insight "$p" private
  done
fi
if want haar; then
  for p in "${PRESETS[@]}"; do
    run_eval "wider-$p-haar" "$WIDER_ROOT/manifest_wider_val.json" \
      "$OUT_DIR/reports/wider_${p}_haar.json" haar "$p" private
  done
fi
if want sweep; then
  : "${FACES_DIR:?set FACES_DIR}"
  SWEEP="$OUT_DIR/sweep_media"
  [ -f "$SWEEP/manifest_sweep.json" ] || "$PY" -I "$HERE/synthetic_recall_sweep.py" \
    --faces-dir "$FACES_DIR" --out-dir "$SWEEP" --jobs "${JOBS:-1}" || exit 1
  for p in "${PRESETS[@]}"; do
    for m in "${MODES[@]}"; do
      run_eval "sweep-$p-$m" "$SWEEP/manifest_sweep.json" \
        "$OUT_DIR/reports/sweep_${p}_${m}.json" insight "$p" "$m"
    done
  done
fi
if want timing; then
  [ -f "$WIDER_ROOT/manifest_wider_timing300.json" ] || "$PY" -I "$HERE/widerface_manifest.py" \
    --gt "$WIDER_GT" --root "$WIDER_ROOT" --subset 300 --seed 7 \
    --manifest-name manifest_wider_timing300.json --sidecar "$WIDER_ROOT/sidecar_wider_timing300.json"
  for p in "${PRESETS[@]}"; do
    run_eval "timing-$p" "$WIDER_ROOT/manifest_wider_timing300.json" \
      "$OUT_DIR/reports/timing300_${p}_insight_private.json" insight "$p" private
  done
fi
if want summary; then
  "$PY" -I "$HERE/recall_breakdown.py" --out-dir "$OUT_DIR" \
    --wider-sidecar "${WIDER_ROOT:-}/sidecar_wider_val.json" \
    --sweep-sidecar "$OUT_DIR/sweep_media/sidecar_sweep.json" --timing-log "$LOG"
fi
