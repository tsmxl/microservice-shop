import json
import logging
import os
import signal
import socket
import time
from pathlib import Path

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("log-shipper")

CONTAINERS_DIR = Path(os.environ.get("CONTAINERS_DIR", "/var/lib/docker/containers"))
LOGSTASH_HOST = os.environ.get("LOGSTASH_HOST", "10.10.6.103")
LOGSTASH_PORT = int(os.environ.get("LOGSTASH_PORT", "5044"))
COMPOSE_PROJECT = os.environ.get("COMPOSE_PROJECT", "shop")
HEARTBEAT_FILE = Path("/tmp/heartbeat")
SKIP_SERVICES = {"elasticsearch", "kibana", "logstash", "log-shipper", "siem-alerter"}
INITIAL_TAIL_BYTES = 65536

STOP = False


def handle_signal(_signum, _frame) -> None:
    global STOP
    STOP = True


class LogstashSender:
    def __init__(self) -> None:
        self.sock: socket.socket | None = None

    def send_line(self, payload: dict) -> bool:
        raw = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        for _ in range(2):
            if self.sock is None:
                try:
                    self.sock = socket.create_connection((LOGSTASH_HOST, LOGSTASH_PORT), timeout=3)
                except OSError as exc:
                    log.warning("logstash connect failed: %s", exc)
                    return False
            try:
                self.sock.sendall(raw)
                return True
            except OSError as exc:
                log.warning("logstash send failed: %s", exc)
                self.close()
        return False

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None


def discover_targets() -> dict[Path, tuple[str, str]]:
    targets: dict[Path, tuple[str, str]] = {}
    if not CONTAINERS_DIR.is_dir():
        return targets
    for entry in CONTAINERS_DIR.iterdir():
        if not entry.is_dir():
            continue
        cfg_path = entry / "config.v2.json"
        log_path = entry / f"{entry.name}-json.log"
        if not cfg_path.is_file() or not log_path.is_file():
            continue
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        labels = cfg.get("Config", {}).get("Labels") or {}
        if labels.get("com.docker.compose.project") != COMPOSE_PROJECT:
            continue
        service = labels.get("com.docker.compose.service", "unknown")
        if service in SKIP_SERVICES:
            continue
        name = cfg.get("Name", entry.name).lstrip("/")
        targets[log_path] = (service, name)
    return targets


def main() -> None:
    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    sender = LogstashSender()
    state: dict[Path, tuple[int, int]] = {}
    log.info("log-shipper started, target %s:%s", LOGSTASH_HOST, LOGSTASH_PORT)
    while not STOP:
        HEARTBEAT_FILE.touch()
        targets = discover_targets()
        for stale in list(state):
            if stale not in targets:
                del state[stale]
        for log_path, (service, container) in targets.items():
            try:
                st = log_path.stat()
            except OSError:
                continue
            prev_ino, offset = state.get(log_path, (st.st_ino, max(0, st.st_size - INITIAL_TAIL_BYTES)))
            if st.st_ino != prev_ino or st.st_size < offset:
                offset = 0
            if st.st_size == offset:
                state[log_path] = (st.st_ino, offset)
                continue
            try:
                with log_path.open("rb") as f:
                    f.seek(offset)
                    if log_path not in state and offset > 0:
                        f.readline()
                    while not STOP:
                        pos = f.tell()
                        raw_line = f.readline()
                        if not raw_line or not raw_line.endswith(b"\n"):
                            f.seek(pos)
                            break
                        try:
                            rec = json.loads(raw_line)
                        except ValueError:
                            continue
                        msg = str(rec.get("log", "")).rstrip("\r\n")
                        if not msg:
                            continue
                        doc = {
                            "service": service,
                            "container": container,
                            "stream": rec.get("stream", "stdout"),
                            "timestamp": rec.get("time"),
                            "message": msg,
                        }
                        if not sender.send_line(doc):
                            f.seek(pos)
                            break
                    offset = f.tell()
            except OSError:
                continue
            state[log_path] = (st.st_ino, offset)
        time.sleep(2)
    sender.close()
    log.info("log-shipper stopped")


if __name__ == "__main__":
    main()
