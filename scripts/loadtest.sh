#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

USERS="${USERS:-30}"
SPAWN_RATE="${SPAWN_RATE:-5}"
RUN_TIME="${RUN_TIME:-30s}"
SHAPE="${LOCUST_SHAPE:-}"
STAMP="$(date +%Y%m%d-%H%M%S)"
RESULTS_DIR="loadtest/results"

mkdir -p "$RESULTS_DIR"

docker compose --profile loadtest rm -sf locust >/dev/null 2>&1 || true

ARGS=(
  -f /mnt/locust/locustfile.py
  --host https://gateway
  --headless
  --html "/mnt/locust/results/report-${STAMP}.html"
  --csv "/mnt/locust/results/stats-${STAMP}"
)
if [[ -z "$SHAPE" ]]; then
  ARGS+=(--users "$USERS" --spawn-rate "$SPAWN_RATE" --run-time "$RUN_TIME")
fi

echo "== locust headless: users=${USERS} spawn_rate=${SPAWN_RATE} run_time=${RUN_TIME} shape=${SHAPE:-manual}"
docker compose --profile loadtest run --rm \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -e "LOCUST_SHAPE=${SHAPE}" \
  locust "${ARGS[@]}"

echo "== reports saved to ${RESULTS_DIR}/report-${STAMP}.html and ${RESULTS_DIR}/stats-${STAMP}_*.csv"
