#!/usr/bin/env bash
# Runs a RadarCast stage in ml/.venv and keeps a log in ml/logs/.
#
#   ./run.sh selftest
#   ./run.sh --config config.pilot.yaml all --name pilot
#   ./run.sh ingest | train | evaluate | export | wms-check | status
set -euo pipefail
cd "$(dirname "$0")"
[ -x .venv/bin/python ] || { echo "Run ./setup.sh first."; exit 1; }
mkdir -p logs
stage=unknown
for a in "$@"; do
  case "$a" in
    ingest|train|evaluate|export|wms-check|all|status|selftest) stage=$a; break ;;
  esac
done
log="logs/$(date +%Y%m%d-%H%M%S)-$stage.log"
[ "$stage" = status ] && exec .venv/bin/python -m radarcast "$@"
echo "Logging to ml/$log"
# Keep Triton's current behaviour and skip its notice about a future default.
export TRITON_DEFAULT_FP_FUSION="${TRITON_DEFAULT_FP_FUSION:-1}"
PYTHONUNBUFFERED=1 .venv/bin/python -m radarcast "$@" 2>&1 | tee "$log"
exit "${PIPESTATUS[0]}"
