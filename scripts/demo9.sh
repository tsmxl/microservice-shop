#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

prom_port="$( { grep -E '^PROMETHEUS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
graf_port="$( { grep -E '^GRAFANA_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
prom="http://127.0.0.1:${prom_port:-9090}"
graf="http://127.0.0.1:${graf_port:-3000}"
shop="https://127.0.0.1:${tls_port:-8443}"

echo "== 1. Generate a few API requests so custom metrics are populated"
for _ in 1 2 3; do
  curl -sS --cacert secrets/tls/ca.crt "$shop/api/products" >/dev/null || true
done
sleep 12

echo "== 2. Prometheus targets status (all should be up)"
curl -fsS "$prom/api/v1/targets" | python3 -c 'import json, sys
targets = json.load(sys.stdin)["data"]["activeTargets"]
down = []
for t in sorted(targets, key=lambda x: (x["labels"]["job"], x["scrapeUrl"])):
    job = t["labels"]["job"]
    health = t["health"]
    url = t["scrapeUrl"]
    print(f"  {job:<12} {url:<34} {health}")
    if health != "up":
        err = t.get("lastError", "")
        down.append(f"{job}:{err}")
if down:
    print("DOWN targets:", down, file=sys.stderr)
    sys.exit(1)
'

echo "== 3. Sample PromQL metrics from every subsystem"
query() {
  local label="$1" expr="$2"
  val="$(curl -fsS --get --data-urlencode "query=$expr" "$prom/api/v1/query" | python3 -c 'import json, sys
res = json.load(sys.stdin)["data"]["result"]
print(res[0]["value"][1] if res else "NO_DATA")')"
  printf '  %-28s -> %s\n' "$label" "$val"
  [[ "$val" != "NO_DATA" ]]
}

query "linux node_load1" "node_load1"
query "linux mem_available_MB" "round(node_memory_MemAvailable_bytes / 1024 / 1024)"
query "postgres up" "pg_up"
query "redis up" "redis_up"
query "rabbitmq connections" "sum(rabbitmq_connections)"
query "haproxy backend_status" "count(haproxy_backend_status)"
query "waf nginx_up" "nginx_up"
query "custom shop_http_requests" "sum(shop_http_requests_total)"
query "custom shop_cache_ops" "sum(shop_cache_operations_total)"

echo "== 4. Raw custom metrics from api-1"
docker compose exec -T api-1 python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8000/metrics').read().decode())" \
  | grep -E '^shop_(http_requests_total|cache_operations_total|orders_created_total)' | head -n 12 || true

echo "== 5. Grafana health and provisioned dashboard"
curl -fsS "$graf/api/health" | python3 -m json.tool
gpass="$(cat secrets/grafana_password)"
curl -fsS -u "admin:$gpass" "$graf/api/dashboards/uid/shop-overview" \
  | python3 -c 'import json, sys; d = json.load(sys.stdin)["dashboard"]; title = d["title"]; n = len(d["panels"]); print(f"  dashboard: {title} ({n} panels)")'

echo "== URLs:"
echo "  Prometheus: $prom"
echo "  Grafana:    $graf  (user: admin, pass: secrets/grafana_password)"
