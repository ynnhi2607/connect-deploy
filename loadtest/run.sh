#!/usr/bin/env bash
# Builds the stack from ../be and ../fe with production-sized limits, runs the k6 chat test, and
# samples container memory and CPU while it runs. Usage: loadtest/run.sh [USERS] [ROOM_SIZE] [SEND_INTERVAL] [DURATION]
set -Eeuo pipefail
cd "$(dirname "$0")/.."

export POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-loadtest}"
export REDIS_PASSWORD="${REDIS_PASSWORD:-loadtest}"
compose=(docker compose -p connect-loadtest -f compose.yaml -f loadtest/compose.loadtest.yaml)

users="${1:-200}" room="${2:-10}" interval="${3:-2}" duration="${4:-180}"
results="loadtest/results"
mkdir -p "$results"
tag="$(date -u +%Y%m%dT%H%M%SZ)-u$users-r$room-i$interval"

"${compose[@]}" up -d --build --wait --wait-timeout 300

# Resource samples every 10 s while k6 runs.
( while true; do
    docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' \
      | grep connect-loadtest | sed "s/^/$(date -u +%H:%M:%S),/"
    sleep 10
  done ) > "$results/$tag-stats.csv" &
sampler=$!
trap 'kill $sampler 2>/dev/null || true' EXIT

docker run --rm --network host --user "$(id -u):$(id -g)" -v "$PWD/loadtest:/loadtest" grafana/k6:latest run \
  -e USERS="$users" -e ROOM_SIZE="$room" -e SEND_INTERVAL="$interval" -e DURATION="$duration" \
  -e RUN_ID="$tag" --summary-export "/loadtest/results/$tag-summary.json" /loadtest/chat.js \
  | tee "$results/$tag-k6.txt"
echo "Results in $results/$tag-*"
