import ipaddress
import logging
import os

log = logging.getLogger("api.acl")

Network = ipaddress.IPv4Network | ipaddress.IPv6Network


class IpAcl:
    def __init__(self, path: str) -> None:
        self.path = path
        self._stamp: tuple[int, int] | None = None
        self.deny: list[Network] = []
        self.allow: list[Network] = []
        self._reload()

    def _reload(self) -> None:
        try:
            st = os.stat(self.path)
        except OSError:
            if self._stamp is not None:
                self.deny, self.allow, self._stamp = [], [], None
            return
        stamp = (st.st_mtime_ns, st.st_size)
        if stamp == self._stamp:
            return
        deny: list[Network] = []
        allow: list[Network] = []
        with open(self.path, encoding="utf-8") as f:
            for raw in f:
                line = raw.strip()
                if not line:
                    continue
                parts = line.split()
                if len(parts) != 2 or parts[0] not in ("allow", "deny"):
                    log.warning("ignoring invalid acl line: %s", line)
                    continue
                net = ipaddress.ip_network(parts[1], strict=False)
                if parts[0] == "deny":
                    deny.append(net)
                else:
                    allow.append(net)
        self.deny = deny
        self.allow = allow
        self._stamp = stamp
        log.info("loaded acl from %s: %s deny, %s allow", self.path, len(deny), len(allow))

    def check(self, ip_text: str) -> tuple[bool, str]:
        self._reload()
        if not self.deny and not self.allow:
            return True, "empty"
        try:
            addr = ipaddress.ip_address(ip_text)
        except ValueError:
            return False, "invalid-ip"
        for net in self.deny:
            if addr in net:
                return False, f"deny {net}"
        if self.allow:
            for net in self.allow:
                if addr in net:
                    return True, f"allow {net}"
            return False, "default-deny"
        return True, "default-allow"

    def snapshot(self) -> dict:
        self._reload()
        return {"deny": [str(n) for n in self.deny], "allow": [str(n) for n in self.allow]}
