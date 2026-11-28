from fastapi.responses import Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

HTTP_REQUESTS = Counter(
    "shop_http_requests_total",
    "Total HTTP requests handled by shop-api",
    ["method", "path", "status", "instance"],
)

HTTP_DURATION = Histogram(
    "shop_http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path", "instance"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)

CACHE_OPS = Counter(
    "shop_cache_operations_total",
    "Redis cache lookup results",
    ["result", "instance"],
)

ORDERS_CREATED = Counter(
    "shop_orders_created_total",
    "Order creation outcomes in API",
    ["result", "instance"],
)

ACL_DENIED = Counter(
    "shop_acl_denied_total",
    "Requests blocked by application IP ACL",
    ["rule", "instance"],
)

AUTH_LOGINS = Counter(
    "shop_auth_logins_total",
    "RBAC login attempts",
    ["result", "role", "instance"],
)


def metrics_response() -> Response:
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)
