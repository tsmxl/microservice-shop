#!/usr/bin/env bash
set -euo pipefail

REPL_PASS="$(cat /run/secrets/pg_replication_password)"

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -c "CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '${REPL_PASS}';"

cat >> "$PGDATA/pg_hba.conf" <<'EOF'
host replication replicator 10.10.3.0/24 scram-sha-256
EOF
