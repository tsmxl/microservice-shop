#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="/backups"
MIRROR_DIR="/backups-mirror"
INTERVAL="${BACKUP_INTERVAL:-3600}"
KEEP="${BACKUP_KEEP:-24}"
PG_NODES=(10.10.3.41 10.10.3.42)

PGPASSWORD="$(cat /run/secrets/postgres_password)"
export PGPASSWORD PGUSER=shop PGDATABASE=shop PGCONNECT_TIMEOUT=3

find_primary() {
  local h rec
  for h in "${PG_NODES[@]}"; do
    rec="$(psql -h "$h" -tAc "SELECT pg_is_in_recovery()" 2>/dev/null || true)"
    if [[ "$rec" == "f" ]]; then
      echo "$h"
      return 0
    fi
  done
  echo "backup: no writable PostgreSQL primary found" >&2
  return 1
}

do_backup() {
  local primary stamp name file
  primary="$(find_primary)"
  stamp="$(date -u +%Y%m%d-%H%M%S)"
  name="shop-${stamp}.dump"
  file="${BACKUP_DIR}/${name}"
  echo "== pg_dump from primary ${primary} -> ${name}"
  pg_dump -h "$primary" -Fc -Z 6 -f "$file"
  (cd "$BACKUP_DIR" && sha256sum "$name" > "${name}.sha256")
  cp -f "$file" "${file}.sha256" "$MIRROR_DIR/"
  echo "== backup created ($(du -h "$file" | cut -f1)) and mirrored to ${MIRROR_DIR}"
  local count=0 old
  for old in $(ls -1t "${BACKUP_DIR}"/shop-*.dump 2>/dev/null || true); do
    count=$((count + 1))
    if (( count > KEEP )); then
      rm -f "$old" "${old}.sha256" "${MIRROR_DIR}/$(basename "$old")" "${MIRROR_DIR}/$(basename "$old").sha256"
    fi
  done
}

do_list() {
  local f base
  shopt -s nullglob
  local files=("${BACKUP_DIR}"/shop-*.dump)
  if (( ${#files[@]} == 0 )); then
    echo "== no backups found in ${BACKUP_DIR}"
    return 0
  fi
  for f in $(ls -1t "${BACKUP_DIR}"/shop-*.dump); do
    base="$(basename "$f")"
    printf '%-28s %8s  ' "$base" "$(du -h "$f" | cut -f1)"
    if (cd "$BACKUP_DIR" && sha256sum -c "${base}.sha256" >/dev/null 2>&1); then
      echo "sha256=ok  mirror=$(test -f "${MIRROR_DIR}/${base}" && echo yes || echo no)"
    else
      echo "sha256=FAIL"
    fi
  done
}

latest_file() {
  ls -1t "${BACKUP_DIR}"/shop-*.dump 2>/dev/null | head -n 1 || true
}

do_check() {
  local file="${1:-$(latest_file)}" base
  [[ -n "$file" && -f "$file" ]] || { echo "backup: no backup file found" >&2; return 1; }
  base="$(basename "$file")"
  (cd "$(dirname "$file")" && sha256sum -c "${base}.sha256")
  echo "== archive TOC entries: $(pg_restore -l "$file" | wc -l)"
}

do_restore() {
  local file="${1:-$(latest_file)}" base primary
  [[ -n "$file" && -f "$file" ]] || { echo "backup: no backup file found" >&2; return 1; }
  base="$(basename "$file")"
  (cd "$(dirname "$file")" && sha256sum -c "${base}.sha256")
  primary="$(find_primary)"
  echo "== restoring ${base} into primary ${primary}"
  psql -h "$primary" -d postgres -c \
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='shop' AND pid <> pg_backend_pid();" >/dev/null || true
  pg_restore -h "$primary" -d shop --clean --if-exists --single-transaction --no-owner --no-privileges "$file"
  echo "== restore completed"
}

do_loop() {
  trap 'exit 0' TERM INT
  touch /tmp/heartbeat
  sleep 10 &
  wait $! || true
  do_backup || true
  while true; do
    touch /tmp/heartbeat
    sleep "$INTERVAL" &
    wait $! || true
    do_backup || true
  done
}

cmd="${1:-}"
shift || true
case "$cmd" in
  run) do_backup ;;
  list) do_list ;;
  check) do_check "$@" ;;
  restore) do_restore "$@" ;;
  loop) do_loop ;;
  *) echo "usage: backup run | list | check [file] | restore [file] | loop" >&2; exit 1 ;;
esac
