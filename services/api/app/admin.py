import asyncio
import base64
import hashlib
import hmac
import json
import logging
import secrets
import time
from typing import Literal

import psycopg
from fastapi import APIRouter, Depends, Header, HTTPException, Query, Request, Response
from pydantic import BaseModel, Field

from app.config import INSTANCE
from app.metrics import AUTH_LOGINS

log = logging.getLogger("api.rbac")
router = APIRouter()

TOKEN_TTL = 86400

RoleName = Literal["customer", "manager", "auditor", "admin"]

ROLE_PERMISSIONS: dict[str, tuple[str, ...]] = {
    "customer": ("catalog:read", "order:create"),
    "auditor": ("catalog:read", "orders:read", "stats:read", "users:read", "audit:read"),
    "manager": ("catalog:read", "catalog:write", "orders:read", "stats:read"),
    "admin": (
        "catalog:read",
        "catalog:write",
        "orders:read",
        "stats:read",
        "users:read",
        "users:write",
        "audit:read",
    ),
}


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1, dklen=32)
    return f"scrypt${salt.hex()}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    parts = stored.split("$")
    if len(parts) != 3 or parts[0] != "scrypt":
        return False
    salt = bytes.fromhex(parts[1])
    expected = bytes.fromhex(parts[2])
    actual = hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1, dklen=32)
    return hmac.compare_digest(actual, expected)


def issue_token(secret_key: str, username: str, role: str) -> str:
    payload = {"sub": username, "role": role, "exp": int(time.time()) + TOKEN_TTL}
    raw = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode()
    sig = hmac.new(secret_key.encode(), raw.encode(), hashlib.sha256).hexdigest()
    return f"{raw}.{sig}"


def decode_token(secret_key: str, token: str) -> dict | None:
    if hmac.compare_digest(token.encode(), secret_key.encode()):
        return {"sub": "admin", "role": "admin"}
    if "." not in token:
        return None
    raw, sig = token.rsplit(".", 1)
    expected = hmac.new(secret_key.encode(), raw.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(sig.encode(), expected.encode()):
        return None
    try:
        payload = json.loads(base64.urlsafe_b64decode(raw.encode()))
    except Exception:
        return None
    if payload.get("exp", 0) < int(time.time()) or payload.get("role") not in ROLE_PERMISSIONS:
        return None
    return payload


async def current_user(request: Request, authorization: str = Header(default="")) -> dict:
    if not authorization.startswith("Bearer "):
        raise HTTPException(401, "Требуется авторизация", headers={"WWW-Authenticate": "Bearer"})
    token = authorization[7:]
    payload = decode_token(request.app.state.admin_token, token)
    if payload is None:
        raise HTTPException(401, "Неверный или просроченный токен", headers={"WWW-Authenticate": "Bearer"})
    username = payload["sub"]
    if username == "admin":
        return {"username": "admin", "role": "admin", "permissions": list(ROLE_PERMISSIONS["admin"])}
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute("SELECT username, role, active FROM users WHERE username = %s", (username,))
        row = await cur.fetchone()
    if row is None or not row["active"]:
        raise HTTPException(401, "Учётная запись отключена или удалена", headers={"WWW-Authenticate": "Bearer"})
    return {"username": row["username"], "role": row["role"], "permissions": list(ROLE_PERMISSIONS[row["role"]])}


def require_permission(permission: str):
    async def dependency(user: dict = Depends(current_user)) -> dict:
        if permission not in user["permissions"]:
            raise HTTPException(403, f"Недостаточно прав: требуется {permission} (роль {user['role']})")
        return user

    return dependency


require_admin = require_permission("users:write")


async def publish_rbac(request: Request, event: str, data: dict) -> None:
    try:
        await request.app.state.events.publish(event, data)
    except Exception as exc:
        log.warning("event %s not published: %s", event, exc)


class LoginIn(BaseModel):
    password: str


class AuthLoginIn(BaseModel):
    username: str = Field(min_length=2, max_length=64)
    password: str = Field(min_length=1, max_length=128)


class UserCreateIn(BaseModel):
    username: str = Field(min_length=2, max_length=64, pattern=r"^[a-zA-Z0-9_.-]+$")
    password: str = Field(min_length=6, max_length=128)
    role: RoleName


class UserUpdateIn(BaseModel):
    role: RoleName | None = None
    active: bool | None = None
    password: str | None = Field(default=None, min_length=6, max_length=128)


def user_json(row: dict) -> dict:
    return {
        "id": row["id"],
        "username": row["username"],
        "role": row["role"],
        "active": row["active"],
        "permissions": list(ROLE_PERMISSIONS[row["role"]]),
        "created_at": row["created_at"].isoformat(),
    }


@router.post("/admin/login")
async def login(payload: LoginIn, request: Request) -> dict:
    if not hmac.compare_digest(payload.password.encode(), request.app.state.admin_password.encode()):
        AUTH_LOGINS.labels(result="failed", role="admin", instance=INSTANCE).inc()
        log.warning("auth_failed username=admin")
        await asyncio.sleep(1)
        raise HTTPException(401, "Неверный пароль")
    token = issue_token(request.app.state.admin_token, "admin", "admin")
    AUTH_LOGINS.labels(result="ok", role="admin", instance=INSTANCE).inc()
    log.info("auth_ok username=admin role=admin")
    return {"token": token, "username": "admin", "role": "admin", "permissions": list(ROLE_PERMISSIONS["admin"])}


@router.post("/auth/login")
async def auth_login(payload: AuthLoginIn, request: Request) -> dict:
    username = payload.username.strip()
    if username == "admin":
        if hmac.compare_digest(payload.password.encode(), request.app.state.admin_password.encode()):
            token = issue_token(request.app.state.admin_token, "admin", "admin")
            AUTH_LOGINS.labels(result="ok", role="admin", instance=INSTANCE).inc()
            log.info("auth_ok username=admin role=admin")
            return {"token": token, "username": "admin", "role": "admin", "permissions": list(ROLE_PERMISSIONS["admin"])}
        AUTH_LOGINS.labels(result="failed", role="admin", instance=INSTANCE).inc()
        log.warning("auth_failed username=admin")
        await asyncio.sleep(1)
        raise HTTPException(401, "Неверный логин или пароль")
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute(
            "SELECT username, password_hash, role, active FROM users WHERE username = %s",
            (username,),
        )
        row = await cur.fetchone()
    if row is None or not row["active"] or not verify_password(payload.password, row["password_hash"]):
        AUTH_LOGINS.labels(result="failed", role="unknown", instance=INSTANCE).inc()
        log.warning("auth_failed username=%s", username)
        await asyncio.sleep(1)
        raise HTTPException(401, "Неверный логин или пароль")
    token = issue_token(request.app.state.admin_token, row["username"], row["role"])
    AUTH_LOGINS.labels(result="ok", role=row["role"], instance=INSTANCE).inc()
    log.info("auth_ok username=%s role=%s", row["username"], row["role"])
    return {
        "token": token,
        "username": row["username"],
        "role": row["role"],
        "permissions": list(ROLE_PERMISSIONS[row["role"]]),
    }


@router.get("/auth/me")
async def auth_me(user: dict = Depends(current_user)) -> dict:
    return user


@router.get("/roles")
async def list_roles() -> dict[str, list[str]]:
    return {role: list(perms) for role, perms in ROLE_PERMISSIONS.items()}


@router.get("/users", dependencies=[Depends(require_permission("users:read"))])
async def list_users(request: Request) -> list[dict]:
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute("SELECT id, username, role, active, created_at FROM users ORDER BY id")
        rows = await cur.fetchall()
    return [user_json(row) for row in rows]


@router.post("/users", status_code=201)
async def create_user(
    payload: UserCreateIn,
    request: Request,
    actor: dict = Depends(require_permission("users:write")),
) -> dict:
    if payload.username == "admin":
        raise HTTPException(409, "Имя admin зарезервировано")
    try:
        async with request.app.state.pg.connection() as conn:
            cur = await conn.execute(
                "INSERT INTO users (username, password_hash, role) VALUES (%s, %s, %s) "
                "RETURNING id, username, role, active, created_at",
                (payload.username, hash_password(payload.password), payload.role),
            )
            row = await cur.fetchone()
    except psycopg.errors.UniqueViolation:
        raise HTTPException(409, "Пользователь с таким именем уже существует") from None
    user = user_json(row)
    await publish_rbac(request, "user.created", {"username": user["username"], "role": user["role"], "by": actor["username"]})
    log.info("user %s (%s) created by %s", user["username"], user["role"], actor["username"])
    return user


@router.patch("/users/{user_id}")
async def update_user(
    user_id: int,
    payload: UserUpdateIn,
    request: Request,
    actor: dict = Depends(require_permission("users:write")),
) -> dict:
    updates: list[str] = []
    params: list[object] = []
    if payload.role is not None:
        updates.append("role = %s")
        params.append(payload.role)
    if payload.active is not None:
        updates.append("active = %s")
        params.append(payload.active)
    if payload.password is not None:
        updates.append("password_hash = %s")
        params.append(hash_password(payload.password))
    if not updates:
        raise HTTPException(422, "Нет полей для обновления")
    params.append(user_id)
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute(
            f"UPDATE users SET {', '.join(updates)} WHERE id = %s RETURNING id, username, role, active, created_at",
            params,
        )
        row = await cur.fetchone()
    if row is None:
        raise HTTPException(404, "Пользователь не найден")
    user = user_json(row)
    await publish_rbac(request, "user.updated", {"id": user_id, "role": user["role"], "active": user["active"], "by": actor["username"]})
    log.info("user %s (role=%s active=%s) updated by %s", user["username"], user["role"], user["active"], actor["username"])
    return user


@router.delete("/users/{user_id}", status_code=204)
async def delete_user(
    user_id: int,
    request: Request,
    actor: dict = Depends(require_permission("users:write")),
) -> Response:
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute("DELETE FROM users WHERE id = %s RETURNING username", (user_id,))
        row = await cur.fetchone()
    if row is None:
        raise HTTPException(404, "Пользователь не найден")
    await publish_rbac(request, "user.deleted", {"id": user_id, "username": row["username"], "by": actor["username"]})
    log.info("user %s deleted by %s", row["username"], actor["username"])
    return Response(status_code=204)


@router.get("/audit", dependencies=[Depends(require_permission("audit:read"))])
async def list_audit(request: Request, limit: int = Query(default=30, ge=1, le=200)) -> list[dict]:
    async with request.app.state.pg.connection() as conn:
        cur = await conn.execute(
            "SELECT id, event_type, payload, consumer, consumed_at FROM event_log ORDER BY id DESC LIMIT %s",
            (limit,),
        )
        rows = await cur.fetchall()
    return [
        {
            "id": row["id"],
            "event_type": row["event_type"],
            "payload": row["payload"],
            "consumer": row["consumer"],
            "consumed_at": row["consumed_at"].isoformat(),
        }
        for row in rows
    ]


@router.get("/acl", dependencies=[Depends(require_permission("audit:read"))])
async def acl_status(request: Request) -> dict:
    client_ip = request.client.host if request.client else ""
    return {"client_ip": client_ip, **request.app.state.acl.snapshot()}
