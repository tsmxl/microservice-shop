#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
base="https://127.0.0.1:${port:-8443}"

probe_instances() {
  local count="$1" i hdr code inst
  for i in $(seq 1 "$count"); do
    hdr="$(curl -sS --cacert secrets/tls/ca.crt --max-time 5 -D - -o /dev/null "$base/api/hello")"
    code="$(awk 'NR==1 {print $2}' <<< "$hdr")"
    inst="$(awk 'tolower($1)=="x-instance:" {gsub("\r",""); print $2}' <<< "$hdr")"
    printf '  #%02d HTTP %s  X-Instance: %s\n' "$i" "${code:-err}" "${inst:-none}"
    [[ "$code" == 200 ]]
  done
}

restore() {
  docker compose up -d api-2 >/dev/null 2>&1 || true
}
trap restore EXIT

echo "== 1. round-robin across 3 api replicas"
probe_instances 9

echo "== 2. killing api-2 (SIGKILL)"
docker compose kill api-2

echo "== 3. requests right after kill (HAProxy retries + healthcheck ejection)"
probe_instances 10

echo "== 4. starting api-2 back and waiting for healthy"
docker compose up -d api-2
for _ in $(seq 1 30); do
  state="$(docker inspect --format '{{.State.Health.Status}}' "$(docker compose ps -q api-2)")"
  if [[ "$state" == healthy ]]; then
    break
  fi
  sleep 1
done
sleep 5

echo "== 5. api-2 is back in rotation"
probe_instances 9
