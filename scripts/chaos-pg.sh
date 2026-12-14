#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
api="https://127.0.0.1:${tls_port:-8443}/api"
CA=(--cacert secrets/tls/ca.crt)

echo "== 1. Initial PostgreSQL roles and streaming replication"
./scripts/pg-status.sh

pg1_rec="$(docker compose exec -T pg-1 psql -U shop -d shop -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null || echo err)"
pg2_rec="$(docker compose exec -T pg-2 psql -U shop -d shop -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null || echo err)"
if [[ "$pg1_rec" != "f" || "$pg2_rec" != "t" ]]; then
  echo "expected pg-1=primary (f) and pg-2=standby (t), got pg-1=$pg1_rec pg-2=$pg2_rec" >&2
  echo "run 'make pg-rejoin' first to restore normal primary/standby topology" >&2
  exit 1
fi

echo "== 2. Write check before failure (replicating to standby)"
before_count="$(docker compose exec -T pg-2 psql -U shop -d shop -tAc 'SELECT count(*) FROM products')"
echo "pg-2 products count: $before_count"

echo "== 3. Abruptly killing master pg-1 (SIGKILL)"
t0="$(date +%s)"
docker compose kill pg-1

echo "== 4. Promoting standby pg-2 to new primary"
docker compose exec -T pg-2 psql -U shop -d shop -tAc 'SELECT pg_promote(true, 30);' >/dev/null

echo "== 5. Verifying API automatically switches to pg-2 (no container restart)"
reconnected=0
for _ in $(seq 1 20); do
  health="$(curl -sS "${CA[@]}" "$api/health" || true)"
  if grep -q '"postgres":"ok"' <<< "$health"; then
    t1="$(date +%s)"
    echo "API reconnected to new primary pg-2 in $((t1 - t0))s: $health"
    reconnected=1
    break
  fi
  sleep 1
done
(( reconnected )) || { echo "API did not reconnect to pg-2" >&2; exit 1; }

token="$(printf '{"username":"admin","password":"%s"}' "$(cat secrets/admin_password)" \
  | curl -fsS "${CA[@]}" -H 'Content-Type: application/json' --data-binary @- "$api/auth/login" \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"

echo "== 6. Writing a new release through API while pg-1 is dead"
drop_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
created="$(curl -fsS "${CA[@]}" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
  -d "{\"title\":\"Failover Test $(date +%H%M%S)\",\"artist\":\"PG Standby\",\"format\":\"vinyl\",\"price\":\"1990.00\",\"stock\":5,\"drop_at\":\"$drop_at\",\"per_customer_limit\":2}" \
  "$api/products")"
new_id="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <<< "$created")"
echo "created product id=$new_id on promoted pg-2"
docker compose exec -T pg-2 psql -U shop -d shop -c "SELECT id, title, price FROM products WHERE id = $new_id;"
curl -fsS "${CA[@]}" -X DELETE -H "Authorization: Bearer $token" "$api/products/$new_id" >/dev/null

echo "== chaos-pg passed! Current primary is pg-2 (pg-1 is stopped). Run 'make pg-rejoin' to restore pg-1+pg-2 replication."
