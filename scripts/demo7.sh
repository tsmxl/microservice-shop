#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

http_port="$( { grep -E '^PUBLIC_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
http_base="http://127.0.0.1:${http_port:-8080}"
base="https://127.0.0.1:${tls_port:-8443}"
api="$base/api"
CA=(--cacert secrets/tls/ca.crt)
ACL_FILE="infra/acl/acl.conf"
ACL_BACKUP="$(cat "$ACL_FILE")"
STAMP="$(date +%H%M%S)"
AUDITOR_USER="auditor_${STAMP}"
MANAGER_USER="manager_${STAMP}"
ADMIN_TOKEN=""
AUDITOR_ID=""
MANAGER_ID=""

cleanup() {
  printf '%s\n' "$ACL_BACKUP" > "$ACL_FILE"
  if [[ -n "$ADMIN_TOKEN" ]]; then
    [[ -n "$AUDITOR_ID" ]] && curl -sS "${CA[@]}" -X DELETE -H "Authorization: Bearer $ADMIN_TOKEN" "$api/users/$AUDITOR_ID" >/dev/null || true
    [[ -n "$MANAGER_ID" ]] && curl -sS "${CA[@]}" -X DELETE -H "Authorization: Bearer $ADMIN_TOKEN" "$api/users/$MANAGER_ID" >/dev/null || true
  fi
}
trap cleanup EXIT

field() {
  python3 -c 'import json, sys
v = json.load(sys.stdin)
for k in sys.argv[1:]:
    v = v[k]
print(v)' "$@"
}

status_of() {
  curl -sS "${CA[@]}" -o /dev/null -w '%{http_code}' "$@"
}

echo "== 1. TLS: HTTP -> HTTPS redirect and verified certificate"
curl -sS -o /dev/null -w 'HTTP :8080 -> %{http_code} (Location: %{redirect_url})\n' "$http_base/api/hello"
./scripts/tls.sh info
curl -fsS "${CA[@]}" -D - -o /dev/null "$api/hello" | tr -d '\r' | grep -iE '^(HTTP/|strict-transport-security|x-instance)'

echo "== 2. RBAC: login as admin and inspect role matrix"
ADMIN_TOKEN="$(printf '{"username":"admin","password":"%s"}' "$(cat secrets/admin_password)" \
  | curl -fsS "${CA[@]}" -H 'Content-Type: application/json' --data-binary @- "$api/auth/login" | field token)"
ADMIN_AUTH="Authorization: Bearer $ADMIN_TOKEN"
curl -fsS "${CA[@]}" -H "$ADMIN_AUTH" "$api/roles" | python3 -m json.tool --no-ensure-ascii

echo "== 2a. RBAC: create auditor and manager users"
AUDITOR_ID="$(curl -fsS "${CA[@]}" -H "$ADMIN_AUTH" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$AUDITOR_USER\",\"password\":\"auditpass123\",\"role\":\"auditor\"}" \
  "$api/users" | field id)"
MANAGER_ID="$(curl -fsS "${CA[@]}" -H "$ADMIN_AUTH" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$MANAGER_USER\",\"password\":\"mgrpass123\",\"role\":\"manager\"}" \
  "$api/users" | field id)"
echo "created $AUDITOR_USER (id=$AUDITOR_ID, role=auditor) and $MANAGER_USER (id=$MANAGER_ID, role=manager)"

AUDITOR_TOKEN="$(curl -fsS "${CA[@]}" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$AUDITOR_USER\",\"password\":\"auditpass123\"}" "$api/auth/login" | field token)"
MANAGER_TOKEN="$(curl -fsS "${CA[@]}" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$MANAGER_USER\",\"password\":\"mgrpass123\"}" "$api/auth/login" | field token)"

echo "== 2b. RBAC: check auditor permissions (read-only)"
echo "auditor GET  /orders   -> HTTP $(status_of -H "Authorization: Bearer $AUDITOR_TOKEN" "$api/orders")"
echo "auditor GET  /audit    -> HTTP $(status_of -H "Authorization: Bearer $AUDITOR_TOKEN" "$api/audit")"
echo "auditor GET  /users    -> HTTP $(status_of -H "Authorization: Bearer $AUDITOR_TOKEN" "$api/users")"
echo "auditor POST /users    -> HTTP $(status_of -X POST -H "Authorization: Bearer $AUDITOR_TOKEN" -H 'Content-Type: application/json' -d '{"username":"x1","password":"secret123","role":"customer"}' "$api/users")"
echo "auditor POST /products -> HTTP $(status_of -X POST -H "Authorization: Bearer $AUDITOR_TOKEN" -H 'Content-Type: application/json' -d '{"title":"t","artist":"a","format":"vinyl","price":"100.00","stock":1,"drop_at":"2026-01-01T00:00:00Z","per_customer_limit":1}' "$api/products")"

echo "== 2c. RBAC: check manager permissions (catalog yes, users no)"
PROD_JSON="$(curl -fsS "${CA[@]}" -X POST -H "Authorization: Bearer $MANAGER_TOKEN" -H 'Content-Type: application/json' \
  -d '{"title":"RBAC demo","artist":"Test","format":"vinyl","price":"1000.00","stock":1,"drop_at":"2026-01-01T00:00:00Z","per_customer_limit":1}' \
  "$api/products")"
PROD_ID="$(field id <<< "$PROD_JSON")"
echo "manager POST /products   -> created id=$PROD_ID"
echo "manager DELETE /products -> HTTP $(status_of -X DELETE -H "Authorization: Bearer $MANAGER_TOKEN" "$api/products/$PROD_ID")"
echo "manager POST /users      -> HTTP $(status_of -X POST -H "Authorization: Bearer $MANAGER_TOKEN" -H 'Content-Type: application/json' -d '{"username":"x2","password":"secret123","role":"customer"}' "$api/users")"

echo "== 2d. RBAC: admin changes role of $AUDITOR_USER to manager"
curl -fsS "${CA[@]}" -X PATCH -H "$ADMIN_AUTH" -H 'Content-Type: application/json' \
  -d '{"role":"manager"}' "$api/users/$AUDITOR_ID" | python3 -m json.tool --no-ensure-ascii

echo "== 3. IP ACL: inspect current rules and client IP"
ACL_STATE="$(curl -fsS "${CA[@]}" -H "$ADMIN_AUTH" "$api/acl")"
python3 -m json.tool --no-ensure-ascii <<< "$ACL_STATE"
CLIENT_IP="$(field client_ip <<< "$ACL_STATE")"

echo "== 3a. IP ACL: add deny ${CLIENT_IP}/32 without restarting containers"
printf 'deny %s/32\n%s\n' "$CLIENT_IP" "$ACL_BACKUP" > "$ACL_FILE"
RESP="$(curl -sS "${CA[@]}" -w '\nHTTP %{http_code}' "$api/products")"
echo "$RESP"

echo "== 3b. IP ACL: restore allow list and verify access"
printf '%s\n' "$ACL_BACKUP" > "$ACL_FILE"
echo "GET /api/products after restore -> HTTP $(status_of "$api/products")"

echo "== demo7 passed"
