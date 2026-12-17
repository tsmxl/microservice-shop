import os
import random
from collections import Counter
from uuid import uuid4

from locust import HttpUser, LoadTestShape, between, events, task

MAX_FAIL_RATIO = float(os.environ.get("SLO_MAX_FAIL_RATIO", "0.05"))
MAX_P95_MS = float(os.environ.get("SLO_MAX_P95_MS", "500"))
INSTANCE_HITS: Counter[str] = Counter()


class ShopUser(HttpUser):
    wait_time = between(0.2, 0.8)

    def on_start(self) -> None:
        ca_bundle = os.environ.get("REQUESTS_CA_BUNDLE")
        if ca_bundle:
            self.client.verify = ca_bundle
        self.product_ids: list[int] = []
        response = self.client.get("/api/products", name="/api/products")
        self._track(response)
        if response.status_code == 200:
            self.product_ids = [item["id"] for item in response.json()]

    def _track(self, response) -> None:
        instance = response.headers.get("X-Instance")
        if instance:
            INSTANCE_HITS[instance] += 1

    @task(6)
    def list_products(self) -> None:
        response = self.client.get("/api/products", name="/api/products")
        self._track(response)

    @task(4)
    def get_product(self) -> None:
        if not self.product_ids:
            return
        product_id = random.choice(self.product_ids)
        response = self.client.get(f"/api/products/{product_id}", name="/api/products/[id]")
        self._track(response)

    @task(2)
    def get_feed(self) -> None:
        response = self.client.get("/api/feed", name="/api/feed")
        self._track(response)

    @task(1)
    def get_storefront(self) -> None:
        self.client.get("/", name="/")

    @task(1)
    def create_order(self) -> None:
        if not self.product_ids:
            return
        product_id = random.choice(self.product_ids)
        payload = {
            "customer": f"load-{uuid4().hex[:8]}",
            "items": [{"product_id": product_id, "qty": 1}],
        }
        with self.client.post("/api/orders", json=payload, name="/api/orders", catch_response=True) as response:
            self._track(response)
            if response.status_code == 202:
                response.success()
            else:
                response.failure(f"HTTP {response.status_code}")


if os.environ.get("LOCUST_SHAPE") == "drop":

    class DropShape(LoadTestShape):
        stages = [
            {"duration": 15, "users": 10, "spawn_rate": 5},
            {"duration": 45, "users": 50, "spawn_rate": 10},
            {"duration": 60, "users": 10, "spawn_rate": 10},
        ]

        def tick(self) -> tuple[int, float] | None:
            run_time = self.get_run_time()
            for stage in self.stages:
                if run_time < stage["duration"]:
                    return stage["users"], stage["spawn_rate"]
            return None


@events.quitting.add_listener
def check_slo(environment, **kwargs) -> None:
    if INSTANCE_HITS:
        summary = " ".join(f"{name}={count}" for name, count in sorted(INSTANCE_HITS.items()))
        print(f"== X-Instance distribution: {summary}")
    total = environment.stats.total
    if total.num_requests == 0:
        return
    p95 = total.get_response_time_percentile(0.95) or 0
    print(
        f"== SLO check: fail_ratio={total.fail_ratio:.4f} (max {MAX_FAIL_RATIO}), "
        f"p95={p95:.0f}ms (max {MAX_P95_MS:.0f}ms)"
    )
    if total.fail_ratio > MAX_FAIL_RATIO or p95 > MAX_P95_MS:
        environment.process_exit_code = 1
