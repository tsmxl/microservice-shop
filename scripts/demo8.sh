#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
base="https://127.0.0.1:${tls_port:-8443}"
CA=(--cacert secrets/tls/ca.crt)

code_of() {
  curl -sS "${CA[@]}" -o /dev/null -w '%{http_code}' "$@"
}

wait_waf() {
  local i state
  for i in $(seq 1 30); do
    state="$(docker inspect --format '{{.State.Health.Status}}' "$(docker compose ps -q waf)")"
    if [[ "$state" == healthy ]]; then
      return 0
    fi
    sleep 1
  done
  echo "waf did not become healthy" >&2
  return 1
}

echo "== 1. Legitimate request passes through WAF"
c="$(code_of "$base/api/products")"
echo "GET /api/products -> HTTP $c"
[[ "$c" == 200 ]]

echo "== 2. OWASP CRS + custom SQLi / XSS / Path Traversal rules"
c_sqli="$(code_of "$base/api/products?id=1%27%20OR%20%271%27=%271")"
echo "SQLi (?id=1' OR '1'='1)           -> HTTP $c_sqli"
[[ "$c_sqli" == 403 ]]

c_xss="$(code_of "$base/api/products?q=%3Cscript%3Ealert(1)%3C/script%3E")"
echo "XSS (<script>alert(1)</script>)   -> HTTP $c_xss"
[[ "$c_xss" == 403 ]]

c_pt="$(code_of "$base/api/products?f=../../etc/passwd")"
echo "Path Traversal (../../etc/passwd) -> HTTP $c_pt"
[[ "$c_pt" == 403 ]]

echo "== 3. Custom rules: scanner User-Agent, forbidden HTTP method, sensitive path"
c_ua="$(code_of -A "sqlmap/1.7" "$base/api/products")"
echo "Scanner UA (sqlmap/1.7)           -> HTTP $c_ua"
[[ "$c_ua" == 403 ]]

c_meth="$(code_of -X TRACE "$base/api/hello")"
echo "Method TRACE /api/hello           -> HTTP $c_meth"
[[ "$c_meth" == 405 ]]

c_env="$(code_of "$base/.env")"
echo "Sensitive path /.env              -> HTTP $c_env"
[[ "$c_env" == 403 ]]

echo "== 4. Rate limit rule: max 10 requests/minute per IP (resetting WAF bucket first)"
docker compose restart waf >/dev/null
wait_waf

ok_count=0
rl_count=0
for i in $(seq 1 15); do
  code="$(code_of "$base/api/hello")"
  printf '  #%02d GET /api/hello -> HTTP %s\n' "$i" "$code"
  if [[ "$code" == 200 ]]; then
    ok_count=$((ok_count + 1))
  elif [[ "$code" == 429 ]]; then
    rl_count=$((rl_count + 1))
  fi
done
echo "summary: allowed=$ok_count, rate_limited_429=$rl_count"
[[ "$ok_count" -eq 10 && "$rl_count" -eq 5 ]]

echo "== 5. WAF logs (ModSecurity blocks and NGINX rate limits)"
docker compose logs --no-color --tail 100 waf | grep -E '(ModSecurity|limiting requests)' | tail -n 15 || true

echo "== demo8 passed (note: 127.0.0.1 is now rate-limited for 60s; run 'docker compose restart waf' to clear)"
