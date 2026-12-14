#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

NETSHOOT=nicolaka/netshoot:v0.13

CASES=(
  "allow ts-waf       tailscale  10.10.0.4  8443  edge   L4"
  "allow waf-gw       waf        10.10.0.2  443   edge   L4"
  "allow ngxexp-waf   nginx-exporter 10.10.0.4 8080 edge L4"
  "allow locust-gw    locust     10.10.0.2  443   edge   L4"
  "allow gw-front     gateway    10.10.1.11 8080  front  L4"
  "allow gw-front     gateway    10.10.1.12 8080  front  L4"
  "allow front-apilb  front-1    10.10.1.2  8000  front  L4"
  "allow front-apilb  front-2    10.10.1.2  8000  front  L4"
  "allow gw-api       gateway    10.10.2.21 8000  back   L4"
  "allow gw-api       gateway    10.10.2.22 8000  back   L4"
  "allow gw-api       gateway    10.10.2.23 8000  back   L4"
  "allow api-pg       api-1      10.10.3.41 5432  data   L4"
  "allow worker-pg    worker-1   10.10.3.41 5432  data   L4"
  "allow pg-repl      pg-2       10.10.3.41 5432  data   L4"
  "allow backup-pg    backup     10.10.3.41 5432  data   L4"
  "allow migrate-pg   db-migrate 10.10.3.41 5432  data   L4"
  "allow pgexp-pg     pg-exporter 10.10.3.41 5432 data   L4"
  "allow api-redis    api-1      10.10.3.51 6379  data   L4"
  "allow worker-redis worker-1   10.10.3.51 6379  data   L4"
  "allow rdexp-redis  redis-exporter 10.10.3.51 6379 data L4"
  "allow api-mq       api-1      10.10.4.61 5672  broker L4"
  "allow worker-mq    worker-1   10.10.4.61 5672  broker L4"
  "allow mq-cluster   rabbitmq-1 10.10.4.62 4369  broker L4"
  "allow mq-cluster   rabbitmq-1 10.10.4.62 25672 broker L4"
  "allow prom-gw      prometheus 10.10.6.2  8404  mgmt   L4"
  "allow prom-api     prometheus 10.10.6.21 8000  mgmt   L4"
  "allow prom-mq      prometheus 10.10.6.61 15692 mgmt   L4"
  "allow prom-pgexp   prometheus 10.10.6.91 9187  mgmt   L4"
  "allow prom-rdexp   prometheus 10.10.6.92 9121  mgmt   L4"
  "allow prom-ngxexp  prometheus 10.10.6.93 9113  mgmt   L4"
  "allow prom-node    prometheus 10.10.6.94 9100  mgmt   L4"
  "allow shipper-ls   log-shipper 10.10.6.103 5044 mgmt  L4"
  "allow graf-prom    grafana    10.10.7.100 9090 ops    L4"
  "allow prom-am      prometheus 10.10.7.105 9093 ops    L4"
  "allow ls-es        logstash   10.10.7.102 9200 ops    L4"
  "allow kib-es       kibana     10.10.7.102 9200 ops    L4"
  "allow siem-es      siem-alerter 10.10.7.102 9200 ops  L4"
  "allow siem-kib     siem-alerter 10.10.7.104 5601 ops  L4"
  "allow siem-am      siem-alerter 10.10.7.105 9093 ops  L4"
  "allow am-siem      alertmanager 10.10.7.106 5050 ops  L4"
  "deny  -            redis      10.10.3.41 5432  data   L4"
  "deny  -            backup     10.10.3.51 6379  data   L4"
  "deny  -            worker-1   10.10.3.21 8000  data   L4"
  "deny  -            worker-1   10.10.4.61 15672 broker L4"
  "deny  -            api-1      10.10.2.22 8000  back   L4"
  "deny  -            front-1    10.10.1.2  80    front  L4"
  "deny  -            tailscale  10.10.0.2  80    edge   L4"
  "deny  -            tailscale  10.10.0.2  8000  edge   L4"
  "deny  -            waf        10.10.0.2  8000  edge   L4"
  "deny  -            grafana    10.10.7.102 9200 ops    L4"
  "deny  -            front-1    10.10.2.21 8000  -      L3"
  "deny  -            front-1    10.10.3.41 5432  -      L3"
  "deny  -            gateway    10.10.3.41 5432  -      L3"
  "deny  -            tailscale  10.10.2.21 8000  -      L3"
  "deny  -            waf        10.10.3.41 5432  -      L3"
  "deny  -            grafana    10.10.3.41 5432  -      L3"
  "deny  -            prometheus 10.10.3.41 5432  -      L3"
  "deny  -            kibana     10.10.3.41 5432  -      L3"
  "deny  -            elasticsearch 10.10.3.41 5432 -   L3"
)

PROBE='for target in "$@"; do
  if out="$(nc -vz -w 2 "${target%:*}" "${target#*:}" 2>&1)"; then
    state=open
  else
    case "$out" in
      *refused*) state=refused ;;
      *nreachable*|*"No route"*) state=no-route ;;
      *) state=timeout ;;
    esac
  fi
  echo "$target $state"
done'

role() {
  local host="${1##*.}"
  case "$host" in
    2) echo gateway ;;
    3) echo tailscale ;;
    4) echo waf ;;
    1[12]) echo front ;;
    2[123]) echo api ;;
    3[12]) echo worker ;;
    4[12]) echo postgres ;;
    51) echo redis ;;
    6[123]) echo rabbitmq ;;
    81) echo backup ;;
    82) echo db-migrate ;;
    91) echo pg-exporter ;;
    92) echo redis-exporter ;;
    93) echo nginx-exporter ;;
    94) echo node-exporter ;;
    95) echo log-shipper ;;
    100) echo prometheus ;;
    101) echo grafana ;;
    102) echo elasticsearch ;;
    103) echo logstash ;;
    104) echo kibana ;;
    105) echo alertmanager ;;
    106) echo siem-alerter ;;
    110) echo locust ;;
    *) echo "?" ;;
  esac
}

network_args() {
  local cid
  if [[ "$1" == db-migrate ]]; then
    NET_ARGS=(--network shop_data --ip 10.10.3.82)
    return 0
  fi
  cid="$(docker compose ps -q "$1" | head -n 1)"
  [[ -n "$cid" ]] || return 1
  NET_ARGS=(--network "container:$cid")
}

declare -A RESULT
SOURCES=()
NET_ARGS=()

for line in "${CASES[@]}"; do
  read -r _ _ from _ _ _ _ <<< "$line"
  if [[ " ${SOURCES[*]} " != *" $from "* ]]; then
    SOURCES+=("$from")
  fi
done

docker image inspect "$NETSHOOT" >/dev/null 2>&1 || docker pull -q "$NETSHOOT" >/dev/null

echo "== probes with nc from the network namespace of each source, timeout 2 s"
for from in "${SOURCES[@]}"; do
  targets=()
  for line in "${CASES[@]}"; do
    read -r _ _ source ip port _ _ <<< "$line"
    if [[ "$source" == "$from" ]]; then
      targets+=("$ip:$port")
    fi
  done
  if ! network_args "$from"; then
    for target in "${targets[@]}"; do
      RESULT["$from $target"]=skip
    done
    continue
  fi
  while read -r target state; do
    RESULT["$from $target"]="$state"
  done < <(docker run --rm "${NET_ARGS[@]}" "$NETSHOOT" sh -c "$PROBE" probe "${targets[@]}")
done

pass=0
fail=0
skip=0
printf '%-6s %-13s %-38s %-7s %-6s %-9s %s\n' EXPECT RULE "FROM -> TO:PORT" NET LAYER ACTUAL RESULT
for line in "${CASES[@]}"; do
  read -r expect rule from ip port net layer <<< "$line"
  key="$from $ip:$port"
  actual="${RESULT[$key]:-skip}"
  if [[ "$actual" == skip ]]; then
    verdict="skip, $from is not running"
    skip=$((skip + 1))
  elif [[ "$expect" == allow && "$actual" == open ]] \
    || [[ "$expect" == deny && ( "$actual" == timeout || "$actual" == no-route ) ]]; then
    verdict=ok
    pass=$((pass + 1))
  else
    verdict=FAIL
    fail=$((fail + 1))
  fi
  printf '%-6s %-13s %-38s %-7s %-6s %-9s %s\n' "$expect" "$rule" "$from -> $(role "$ip") $ip:$port" "$net" "$layer" "$actual" "$verdict"
done

echo "== ok $pass, fail $fail, skip $skip"
(( fail == 0 ))
