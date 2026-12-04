#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

for node in pg-1 pg-2; do
  cid="$(docker compose ps -q "$node" 2>/dev/null || true)"
  if [[ -z "$cid" ]]; then
    printf '%-6s state=stopped\n' "$node"
    continue
  fi
  rec="$(docker compose exec -T "$node" psql -U shop -d shop -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null || echo down)"
  case "$rec" in
    f) role="PRIMARY (read-write)" ;;
    t) role="STANDBY (read-only)" ;;
    *) role="UNAVAILABLE" ;;
  esac
  printf '%-6s role=%s\n' "$node" "$role"
  if [[ "$rec" == "f" ]]; then
    docker compose exec -T "$node" psql -U shop -d shop -c \
      "SELECT client_addr, state, sync_state, sent_lsn, replay_lsn FROM pg_stat_replication;"
  fi
done
