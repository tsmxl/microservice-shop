#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

TLS_DIR="$PWD/secrets/tls"
CONF="$TLS_DIR/openssl.cnf"

write_conf() {
  cat > "$CONF" <<EOF
[ ca ]
default_ca = shop_ca

[ shop_ca ]
dir = $TLS_DIR
database = \$dir/index.txt
new_certs_dir = \$dir/newcerts
certificate = \$dir/ca.crt
serial = \$dir/serial
crlnumber = \$dir/crlnumber
private_key = \$dir/ca.key
default_md = sha256
default_days = 365
default_crl_days = 30
policy = policy_loose
x509_extensions = server_ext
unique_subject = no

[ policy_loose ]
commonName = supplied

[ req ]
distinguished_name = dn
prompt = no

[ dn ]
CN = shop.local

[ server_ext ]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,DNS:shop.local,DNS:gateway,DNS:waf,IP:127.0.0.1,IP:10.10.0.2,IP:10.10.0.4
EOF
}

issue_server() {
  openssl req -new -newkey rsa:2048 -nodes \
    -keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.csr" -config "$CONF" >/dev/null 2>&1
  openssl ca -batch -config "$CONF" -in "$TLS_DIR/server.csr" -out "$TLS_DIR/server.crt" >/dev/null 2>&1
  cat "$TLS_DIR/server.crt" "$TLS_DIR/server.key" > "$TLS_DIR/shop.pem.new"
  chmod 644 "$TLS_DIR/shop.pem.new" "$TLS_DIR/server.crt" "$TLS_DIR/server.key" "$TLS_DIR/ca.crt"
  chmod 600 "$TLS_DIR/ca.key"
  mv "$TLS_DIR/shop.pem.new" "$TLS_DIR/shop.pem"
}

init_tls() {
  mkdir -p "$TLS_DIR/newcerts"
  chmod 755 "$TLS_DIR"
  write_conf
  if [[ ! -s "$TLS_DIR/ca.crt" ]]; then
    echo "== generating local CA in secrets/tls"
    : > "$TLS_DIR/index.txt"
    echo "1000" > "$TLS_DIR/serial"
    echo "1000" > "$TLS_DIR/crlnumber"
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" \
      -days 3650 -subj "/CN=Shop Local CA" >/dev/null 2>&1
  fi
  if [[ ! -s "$TLS_DIR/shop.pem" ]]; then
    echo "== issuing server certificate with SAN"
    issue_server
    openssl ca -config "$CONF" -gencrl -out "$TLS_DIR/ca.crl" >/dev/null 2>&1
    chmod 644 "$TLS_DIR/ca.crl"
  fi
  [[ -f "$TLS_DIR/server.key" ]] && chmod 644 "$TLS_DIR/server.key"
}

rotate_tls() {
  init_tls
  local old_serial new_serial
  old_serial="$(openssl x509 -in "$TLS_DIR/server.crt" -noout -serial)"
  cp "$TLS_DIR/server.crt" "$TLS_DIR/server-prev-$(date +%Y%m%d-%H%M%S).crt"
  issue_server
  new_serial="$(openssl x509 -in "$TLS_DIR/server.crt" -noout -serial)"
  echo "== rotated server cert: $old_serial -> $new_serial"
  docker compose restart gateway waf
}

revoke_tls() {
  init_tls
  local serial
  serial="$(openssl x509 -in "$TLS_DIR/server.crt" -noout -serial)"
  echo "== revoking current server cert ($serial)"
  openssl ca -config "$CONF" -revoke "$TLS_DIR/server.crt" >/dev/null 2>&1
  openssl ca -config "$CONF" -gencrl -out "$TLS_DIR/ca.crl" >/dev/null 2>&1
  chmod 644 "$TLS_DIR/ca.crl"
  openssl crl -in "$TLS_DIR/ca.crl" -noout -text | grep -A 3 "Revoked Certificates:" || true
  rotate_tls
}

info_tls() {
  local port
  port="$( { grep -E '^PUBLIC_TLS_PORT=' .env || true; } | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
  openssl s_client -connect "127.0.0.1:${port:-8443}" -servername shop.local -CAfile "$TLS_DIR/ca.crt" </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -issuer -serial -dates -ext subjectAltName
}

case "${1:-}" in
  init) init_tls ;;
  rotate) rotate_tls ;;
  revoke) revoke_tls ;;
  info) info_tls ;;
  *) echo "usage: $0 init | info | rotate | revoke" >&2; exit 1 ;;
esac
