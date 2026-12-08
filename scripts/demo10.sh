#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

es_port="$( { grep -E '^ELASTIC_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
kib_port="$( { grep -E '^KIBANA_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
am_port="$( { grep -E '^ALERTMANAGER_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
siem_port="$( { grep -E '^SIEM_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"

es="http://127.0.0.1:${es_port:-9200}"
kib="http://127.0.0.1:${kib_port:-5601}"
am="http://127.0.0.1:${am_port:-9093}"
siem="http://127.0.0.1:${siem_port:-5050}"
shop="https://127.0.0.1:${tls_port:-8443}"
CA=(--cacert secrets/tls/ca.crt)

echo "== 1. Check ELK, Alertmanager and SIEM alerter health"
curl -fsS "$es/_cluster/health" | python3 -c 'import json, sys; d=json.load(sys.stdin); print("  elasticsearch:", d["status"], "nodes:", d["number_of_nodes"])'
curl -fsS "$kib/api/status" | python3 -c 'import json, sys; print("  kibana:", json.load(sys.stdin)["status"]["overall"]["level"])'
curl -fsS "$am/-/healthy" >/dev/null && echo "  alertmanager: healthy"
curl -fsS "$siem/health" >/dev/null && echo "  siem-alerter: healthy"

echo "== 2. Generate WARNING condition (security anomaly: WAF attacks)"
curl -sS "${CA[@]}" -o /dev/null "$shop/api/products?id=1%27%20OR%20%271%27=%271" || true
curl -sS "${CA[@]}" -o /dev/null -A "sqlmap/1.7" "$shop/api/products" || true
curl -sS "${CA[@]}" -o /dev/null "$shop/.env" || true

echo "== 3. Generate ALERT condition (critical service failure via syslog -> Logstash)"
docker compose exec -T log-shipper python -c '
import socket
s = socket.create_connection(("10.10.6.103", 5514), timeout=5)
s.sendall(b"<131>demo10: CRITICAL simulated database unavailable failure for stage 10 alert test\n")
s.close()
'

echo "== 4. Wait 25s for Logstash -> Elasticsearch -> SIEM correlation -> Alertmanager"
sleep 25

echo "== 5. Services exporting logs into Elasticsearch (shop-logs-*)"
curl -fsS -H 'Content-Type: application/json' -d '{
  "size": 0,
  "aggs": {
    "by_service": { "terms": { "field": "service.keyword", "size": 30 } },
    "by_category": { "terms": { "field": "event_category.keyword", "size": 20 } }
  }
}' "$es/shop-logs-*/_search" | python3 -c 'import json, sys
d = json.load(sys.stdin)
total = d["hits"]["total"]["value"]
print(f"  total indexed log entries: {total}")
print("  services:")
for b in d["aggregations"]["by_service"]["buckets"]:
    k, cnt = b["key"], b["doc_count"]
    print(f"    - {k:<16} {cnt}")
print("  event categories:")
for b in d["aggregations"]["by_category"]["buckets"]:
    k, cnt = b["key"], b["doc_count"]
    print(f"    - {k:<16} {cnt}")
if total == 0:
    sys.exit(1)
'

echo "== 6. Active alerts & warnings in Alertmanager ($am)"
curl -fsS "$am/api/v2/alerts" | python3 -c 'import json, sys
alerts = json.load(sys.stdin)
for a in alerts:
    lbl = a["labels"]
    ann = a.get("annotations", {})
    sev = lbl.get("severity", "?").upper()
    name = lbl.get("alertname", "?")
    summary = ann.get("summary", "")
    print(f"  [{sev:<8}] {name} -> {summary}")
if not alerts:
    print("  no active alerts yet")
    sys.exit(1)
'

echo "== 7. SIEM alerter rule state and delivered webhooks ($siem/alerts)"
curl -fsS "$siem/alerts" | python3 -c 'import json, sys
d = json.load(sys.stdin)
for name, info in sorted(d["rules"].items()):
    sev = info["severity"]
    st = info["status"]
    hits = info["hits"]
    print(f"  rule {name:<28} severity={sev:<8} status={st:<6} hits={hits}")
print("  webhooks received from Alertmanager:", len(d["webhooks"]))
'

echo "== 8. Alerts indexed in Elasticsearch (shop-alerts)"
curl -fsS "$es/shop-alerts/_count" | python3 -c 'import json, sys; print("  shop-alerts docs:", json.load(sys.stdin).get("count", 0))'

echo "== URLs:"
echo "  Kibana:       $kib  (Discover -> shop-logs-* and shop-alerts)"
echo "  Alertmanager: $am"
echo "  Elasticsearch:$es"
echo "  SIEM Alerter: $siem/alerts"
