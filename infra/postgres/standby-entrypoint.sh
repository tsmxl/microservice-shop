#!/usr/bin/env bash
set -euo pipefail

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
PRIMARY_HOST="${PRIMARY_HOST:-10.10.3.41}"
REPL_PASS="$(cat /run/secrets/pg_replication_password)"

if [[ ! -s "$PGDATA/PG_VERSION" ]]; then
  echo "== waiting for primary ${PRIMARY_HOST}:5432"
  until PGPASSWORD="$REPL_PASS" pg_isready -h "$PRIMARY_HOST" -p 5432 -U replicator >/dev/null 2>&1; do
    sleep 1
  done
  find "$PGDATA" -mindepth 1 -delete
  echo "== running pg_basebackup from ${PRIMARY_HOST}"
  pg_basebackup \
    -d "host=${PRIMARY_HOST} port=5432 user=replicator password=${REPL_PASS}" \
    -D "$PGDATA" -Fp -Xs -P -R
  chmod 700 "$PGDATA"
fi

exec docker-entrypoint.sh postgres \
  -c wal_level=replica \
  -c max_wal_senders=5 \
  -c max_replication_slots=5 \
  -c hot_standby=on \
  -c wal_log_hints=on \
  -c listen_addresses='*'
