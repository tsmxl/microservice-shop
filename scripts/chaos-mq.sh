#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

tls_port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
api="https://127.0.0.1:${tls_port:-8443}/api"
CA=(--cacert secrets/tls/ca.crt)
KILLED=""

restore() {
  if [[ -n "$KILLED" ]]; then
    echo "== starting killed node $KILLED back"
    docker compose up -d "$KILLED" >/dev/null 2>&1 || true
  fi
}
trap restore EXIT

field() {
  python3 -c 'import json, sys
v = json.load(sys.stdin)
for k in sys.argv[1:]:
    v = v[k]
print(v)' "$@"
}

echo "== 1. Current 3-node RabbitMQ cluster & quorum queue leader"
docker compose exec -T rabbitmq-1 rabbitmqctl list_queues name type leader members messages consumers

leader_node="$(docker compose exec -T rabbitmq-1 rabbitmqctl -q list_queues name leader \
  | awk '$1 == "worker.orders" {sub(/^rabbit@/, "", $2); print $2}')"
[[ -n "$leader_node" ]] || { echo "could not detect leader of worker.orders" >&2; exit 1; }

survivor="rabbitmq-1"
[[ "$leader_node" == "rabbitmq-1" ]] && survivor="rabbitmq-2"

echo "== 2. Killing current queue leader $leader_node (SIGKILL)"
KILLED="$leader_node"
docker compose kill "$leader_node"
sleep 3

echo "== 3. Raft elected a new leader on surviving nodes ($survivor)"
docker compose exec -T "$survivor" rabbitmqctl list_queues name type leader members messages consumers

echo "== 4. Creating an order through API while $leader_node is dead"
pid="$(curl -fsS "${CA[@]}" "$api/products" | python3 -c 'import json, sys
from datetime import datetime, timezone
now = datetime.now(timezone.utc)
for p in json.load(sys.stdin):
    if p["stock"] > 0 and datetime.fromisoformat(p["drop_at"]) <= now:
        print(p["id"]); break')"
[[ -n "$pid" ]] || { echo "no active product with stock > 0" >&2; exit 1; }

customer="chaos-mq-$(date +%H%M%S)"
order_id=""
for _ in $(seq 1 5); do
  resp="$(curl -sS "${CA[@]}" -H 'Content-Type: application/json' -w '\n%{http_code}' \
    -d "{\"customer\":\"$customer\",\"items\":[{\"product_id\":$pid,\"qty\":1}]}" "$api/orders")"
  code="$(tail -n 1 <<< "$resp")"
  if [[ "$code" == 202 ]]; then
    order_id="$(head -n 1 <<< "$resp" | field id)"
    echo "POST /api/orders -> HTTP 202 (order_id=$order_id)"
    break
  fi
  sleep 2
done
[[ -n "$order_id" ]] || { echo "order creation failed while $leader_node was down" >&2; exit 1; }

echo "== 5. Waiting for worker to consume & finalize order $order_id"
for _ in $(seq 1 20); do
  body="$(curl -fsS "${CA[@]}" "$api/orders/$order_id")"
  status="$(field status <<< "$body")"
  if [[ "$status" != pending ]]; then
    echo "order $order_id -> status=$status processed_by=$(field processed_by <<< "$body")"
    break
  fi
  sleep 1
done
[[ "$status" != pending ]] || { echo "order $order_id stayed pending" >&2; exit 1; }

echo "== 6. Restoring $leader_node and checking cluster rejoin"
docker compose up -d "$leader_node"
KILLED=""
sleep 8
docker compose exec -T "$survivor" rabbitmqctl list_queues name type leader members messages consumers
echo "== chaos-mq passed"
