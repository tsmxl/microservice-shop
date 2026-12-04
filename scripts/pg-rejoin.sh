#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

data_dir="$( { grep -E '^DATA_DIR=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
data_dir="${data_dir:-./.data}"

echo "== taking fresh backup from current active primary before re-sync"
docker compose exec -T backup backup run

echo "== stopping pg-1 and pg-2 to restore clean primary (pg-1) + standby (pg-2)"
docker compose stop pg-1 pg-2 >/dev/null 2>&1 || true
docker compose rm -f pg-1 pg-2 >/dev/null 2>&1 || true

docker compose run --rm --no-deps --entrypoint sh init-dirs -c \
  'rm -rf /data/pg-1 /data/pg-2 && mkdir -p /data/pg-1 /data/pg-2 && chown 999:999 /data/pg-1 /data/pg-2 && chmod 700 /data/pg-1 /data/pg-2'

echo "== starting pg-1 (primary)"
docker compose up -d pg-1
for _ in $(seq 1 30); do
  state="$(docker inspect --format '{{.State.Health.Status}}' "$(docker compose ps -q pg-1)")"
  [[ "$state" == healthy ]] && break
  sleep 1
done

echo "== restoring latest backup into pg-1"
docker compose exec -T backup backup restore

echo "== starting pg-2 (hot standby syncing via pg_basebackup)"
docker compose up -d pg-2
for _ in $(seq 1 30); do
  state="$(docker inspect --format '{{.State.Health.Status}}' "$(docker compose ps -q pg-2)")"
  [[ "$state" == healthy ]] && break
  sleep 1
done

echo "== topology restored:"
./scripts/pg-status.sh
echo "== data_dir=${data_dir}"
