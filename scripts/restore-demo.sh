#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

psql_primary() {
  local h rec
  for h in pg-1 pg-2; do
    rec="$(docker compose exec -T "$h" psql -U shop -d shop -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null || true)"
    if [[ "$rec" == "f" ]]; then
      docker compose exec -T "$h" psql -U shop -d shop "$@"
      return 0
    fi
  done
  echo "no primary found" >&2
  return 1
}

MARKER="Backup Demo $(date +%H%M%S)"

echo "== 1. Insert marker release into DB: $MARKER"
psql_primary -c "INSERT INTO products (title, artist, format, description, price, stock, drop_at, per_customer_limit) VALUES ('$MARKER', 'Backup Test', 'cassette', 'marker row', 777.00, 7, now(), 2);"

echo "== 2. Create backup and verify checksum + mirror"
docker compose exec -T backup backup run
docker compose exec -T backup backup list

echo "== 3. Simulate accidental data loss (DELETE marker row)"
psql_primary -c "DELETE FROM products WHERE title = '$MARKER';"
echo "rows with marker after DELETE: $(psql_primary -tAc "SELECT count(*) FROM products WHERE title = '$MARKER';")"

echo "== 4. Restore database from latest backup"
docker compose exec -T backup backup restore

echo "== 5. Verify marker row is back"
restored="$(psql_primary -tAc "SELECT count(*) FROM products WHERE title = '$MARKER';")"
echo "rows with marker after RESTORE: $restored"
[[ "$restored" == "1" ]]

psql_primary -c "DELETE FROM products WHERE title = '$MARKER';" >/dev/null
docker compose exec -T redis sh -c 'REDISCLI_AUTH="$(cat /run/secrets/redis_password)" redis-cli DEL products:all >/dev/null' || true
echo "== restore-demo passed"
