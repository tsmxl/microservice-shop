S ?= api-1
R ?= api-pg

init:
	./scripts/init.sh

lock:
	./scripts/lock.sh

build:
	docker compose build

up:
	docker compose up -d --build

down:
	docker compose --profile public --profile loadtest down

ps:
	docker compose ps -a

logs:
	docker compose logs -f --tail 100 $(S)

diag:
	./scripts/diag.sh

public:
	docker compose --profile public up -d tailscale

prune:
	docker builder prune -f

psql:
	docker compose exec pg-1 psql -U shop -d shop

demo2:
	./scripts/demo2.sh

demo3:
	./scripts/demo3.sh

fw-show:
	docker compose exec firewall fw show

fw-test:
	./scripts/fw-test.sh

fw-break:
	docker compose exec firewall fw break $(R)

fw-restore:
	docker compose exec firewall fw restore

fw-log:
	docker compose exec firewall fw log

smoke:
	./scripts/smoke.sh

chaos-api:
	./scripts/chaos-api.sh

load-ui:
	docker compose --profile loadtest up -d locust

load:
	./scripts/loadtest.sh

demo7:
	./scripts/demo7.sh

tls-info:
	./scripts/tls.sh info

tls-rotate:
	./scripts/tls.sh rotate

tls-revoke:
	./scripts/tls.sh revoke

demo8:
	./scripts/demo8.sh

waf-log:
	docker compose logs --no-color --tail 80 waf | grep -E '(ModSecurity|limiting requests)' || true

waf-relax:
	WAF_RATE_LIMIT=500r/s docker compose up -d waf

waf-strict:
	docker compose up -d waf

demo9:
	./scripts/demo9.sh

demo10:
	./scripts/demo10.sh

siem-alerts:
	curl -fsS http://127.0.0.1:5050/alerts | python3 -m json.tool --no-ensure-ascii

pg-status:
	./scripts/pg-status.sh

pg-rejoin:
	./scripts/pg-rejoin.sh

chaos-pg:
	./scripts/chaos-pg.sh

mq-status:
	docker compose exec rabbitmq-1 rabbitmqctl cluster_status --formatter pretty_table || docker compose exec rabbitmq-2 rabbitmqctl cluster_status --formatter pretty_table
	docker compose exec rabbitmq-1 rabbitmqctl list_queues name type leader members messages consumers || docker compose exec rabbitmq-2 rabbitmqctl list_queues name type leader members messages consumers

chaos-mq:
	./scripts/chaos-mq.sh

backup:
	docker compose exec backup backup run

backup-list:
	docker compose exec backup backup list

restore-check:
	docker compose exec backup backup check

restore-demo:
	./scripts/restore-demo.sh
