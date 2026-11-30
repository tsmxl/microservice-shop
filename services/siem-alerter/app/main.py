import json
import logging
import os
import threading
import time
import urllib.error
import urllib.request
from collections import deque
from datetime import UTC, datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("siem-alerter")

ES_URL = os.environ.get("ES_URL", "http://10.10.7.102:9200").rstrip("/")
KIBANA_URL = os.environ.get("KIBANA_URL", "http://10.10.7.104:5601").rstrip("/")
ALERTMANAGER_URL = os.environ.get("ALERTMANAGER_URL", "http://10.10.7.105:9093").rstrip("/")
POLL_SECONDS = 15

RULES = (
    {
        "name": "SiemServiceErrorAlert",
        "severity": "critical",
        "window": "now-2m",
        "threshold": 1,
        "categories": ["service_error"],
        "summary": "Сбой компонента: зафиксированы ошибки ERROR/FATAL/5xx в централизованных логах",
    },
    {
        "name": "SiemSecurityAnomalyWarning",
        "severity": "warning",
        "window": "now-5m",
        "threshold": 2,
        "categories": ["waf_block", "acl_deny", "auth_failure", "firewall_drop"],
        "summary": "Нештатная ситуация ИБ: обнаружены блокировки WAF/ACL/FW или ошибки аутентификации",
    },
)

LOCK = threading.Lock()
RULE_STATE: dict[str, dict] = {
    r["name"]: {"severity": r["severity"], "status": "ok", "hits": 0, "samples": [], "checked_at": None}
    for r in RULES
}
WEBHOOKS: deque[dict] = deque(maxlen=50)


def http_json(url: str, payload: object | None = None, headers: dict | None = None, timeout: int = 5):
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8") if payload is not None else None
    hdrs = {"Content-Type": "application/json", **(headers or {})}
    req = urllib.request.Request(url, data=data, headers=hdrs, method="POST" if data is not None else "GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw else {}


def index_alert_doc(doc: dict) -> None:
    try:
        http_json(f"{ES_URL}/shop-alerts/_doc", doc)
    except Exception as exc:
        log.warning("failed to index alert into elasticsearch: %s", exc)


def push_alertmanager(rule: dict, hits: int, samples: list[str]) -> None:
    now = datetime.now(UTC)
    body = [
        {
            "labels": {
                "alertname": rule["name"],
                "severity": rule["severity"],
                "source": "elk-siem",
            },
            "annotations": {
                "summary": rule["summary"],
                "description": f"Совпадений: {hits}. Пример: {samples[0] if samples else '-'}",
            },
            "startsAt": now.isoformat(),
            "endsAt": (now + timedelta(minutes=2)).isoformat(),
        }
    ]
    try:
        http_json(f"{ALERTMANAGER_URL}/api/v2/alerts", body)
    except Exception as exc:
        log.warning("failed to push %s to alertmanager: %s", rule["name"], exc)


def evaluate_rule(rule: dict) -> None:
    query = {
        "size": 3,
        "sort": [{"@timestamp": {"order": "desc"}}],
        "query": {
            "bool": {
                "filter": [
                    {"range": {"@timestamp": {"gte": rule["window"]}}},
                    {"terms": {"event_category.keyword": rule["categories"]}},
                ]
            }
        },
    }
    try:
        res = http_json(f"{ES_URL}/shop-logs-*/_search", query)
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return
        log.warning("elasticsearch query failed for %s: %s", rule["name"], exc)
        return
    except Exception as exc:
        log.warning("elasticsearch query failed for %s: %s", rule["name"], exc)
        return

    hits_obj = res.get("hits", {})
    total = hits_obj.get("total", {}).get("value", 0)
    samples = [
        f"[{h['_source'].get('service', '?')}] {str(h['_source'].get('message', ''))[:160]}"
        for h in hits_obj.get("hits", [])
    ]
    firing = total >= rule["threshold"]
    now_iso = datetime.now(UTC).isoformat()
    with LOCK:
        RULE_STATE[rule["name"]] = {
            "severity": rule["severity"],
            "status": "firing" if firing else "ok",
            "hits": total,
            "samples": samples,
            "checked_at": now_iso,
        }
    if firing:
        log.warning("SIEM %s [%s] firing: hits=%s summary=%s", rule["name"], rule["severity"], total, rule["summary"])
        push_alertmanager(rule, total, samples)
        index_alert_doc(
            {
                "@timestamp": now_iso,
                "alertname": rule["name"],
                "severity": rule["severity"],
                "status": "firing",
                "hits": total,
                "summary": rule["summary"],
                "samples": samples,
            }
        )


def correlate_loop() -> None:
    while True:
        for rule in RULES:
            evaluate_rule(rule)
        time.sleep(POLL_SECONDS)


def bootstrap_kibana() -> None:
    views = (
        ("shop-logs", "shop-logs-*", "@timestamp"),
        ("shop-alerts", "shop-alerts", "@timestamp"),
    )
    while True:
        try:
            status = http_json(f"{KIBANA_URL}/api/status")
            if status.get("status", {}).get("overall", {}).get("level") == "available":
                for vid, title, tf in views:
                    try:
                        http_json(
                            f"{KIBANA_URL}/api/data_views/data_view",
                            {"data_view": {"id": vid, "title": title, "timeFieldName": tf}},
                            headers={"kbn-xsrf": "true"},
                        )
                        log.info("created kibana data view %s", title)
                    except urllib.error.HTTPError as exc:
                        if exc.code not in (400, 409):
                            log.warning("kibana data view %s error: %s", title, exc.code)
                return
        except Exception:
            pass
        time.sleep(10)


class Handler(BaseHTTPRequestHandler):
    def _send(self, code: int, body: dict) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send(200, {"status": "ok"})
            return
        if self.path == "/alerts":
            with LOCK:
                self._send(200, {"rules": dict(RULE_STATE), "webhooks": list(WEBHOOKS)})
            return
        self._send(404, {"detail": "not found"})

    def do_POST(self) -> None:
        if self.path != "/webhook":
            self._send(404, {"detail": "not found"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        try:
            payload = json.loads(raw)
        except ValueError:
            self._send(400, {"detail": "invalid json"})
            return
        now_iso = datetime.now(UTC).isoformat()
        for alert in payload.get("alerts", []):
            lbl = alert.get("labels", {})
            ann = alert.get("annotations", {})
            entry = {
                "received_at": now_iso,
                "status": alert.get("status", "firing"),
                "severity": lbl.get("severity", "unknown"),
                "alertname": lbl.get("alertname", "unknown"),
                "summary": ann.get("summary", ""),
            }
            with LOCK:
                WEBHOOKS.appendleft(entry)
            log.warning("ALERTMANAGER WEBHOOK [%s/%s] %s: %s", entry["status"], entry["severity"], entry["alertname"], entry["summary"])
        self._send(200, {"status": "ok"})

    def log_message(self, format: str, *args) -> None:
        return


def main() -> None:
    threading.Thread(target=correlate_loop, daemon=True).start()
    threading.Thread(target=bootstrap_kibana, daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", 5050), Handler)
    log.info("siem-alerter listening on :5050")
    server.serve_forever()


if __name__ == "__main__":
    main()
