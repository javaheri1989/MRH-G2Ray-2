#!/usr/bin/env bash
# Run THIS on a fresh node VPS (as root).
# Installs Pasarguard pg-node with -y + node-serviced, then registers the node
# on your Pasarguard panel automatically.
#
# Example:
#   curl -fsSL http://PANEL_IP:9876/install-and-join.sh | bash -s -- --name de-new
#
set -euo pipefail

NODE_NAME=""
PG_URL="${PG_URL:-https://sun.sonamii.com}"
PG_USER="${PG_USER:-sonami}"
PG_PASS="${PG_PASS:-}"
CORE_CONFIG_ID="${PG_CORE_CONFIG_ID:-12}"
SERVICE_PORT="${PG_SERVICE_PORT:-62050}"
API_PORT="${PG_API_PORT:-62051}"
CONNECTION_TYPE="${PG_CONNECTION_TYPE:-grpc}"
KEEP_ALIVE="${PG_KEEP_ALIVE:-60}"
USAGE_COEFFICIENT="${PG_USAGE_COEFFICIENT:-1.0}"

log()  { printf '==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Install pg-node (-y) on this server and join Pasarguard panel.

Usage:
  install-and-join.sh --name NODE_NAME [options]

Options:
  --name NAME            Node name in panel (required)
  --panel URL            Panel URL (default: https://sun.sonamii.com)
  --user USER            Panel username (default: sonami)
  --pass PASS            Panel password (or set PG_PASS)
  --core-id ID           core_config_id (default: 12)
  --service-port PORT    gRPC port (default: 62050)
  --api-port PORT        node-serviced port (default: 62051)
  --connection TYPE      grpc|rest (default: grpc)
  -h, --help             Show help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NODE_NAME="${2:-}"; shift 2 ;;
    --panel) PG_URL="${2:-}"; shift 2 ;;
    --user) PG_USER="${2:-}"; shift 2 ;;
    --pass) PG_PASS="${2:-}"; shift 2 ;;
    --core-id) CORE_CONFIG_ID="${2:-}"; shift 2 ;;
    --service-port) SERVICE_PORT="${2:-}"; shift 2 ;;
    --api-port) API_PORT="${2:-}"; shift 2 ;;
    --connection) CONNECTION_TYPE="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ "$(id -u)" -eq 0 ]] || die "Run as root"
[[ -n "$NODE_NAME" ]] || die "--name is required"
[[ -n "$PG_PASS" ]] || die "Panel password required (--pass or PG_PASS)"
PG_URL="${PG_URL%/}"
case "$CONNECTION_TYPE" in
  grpc|rest) ;;
  *) die "--connection must be grpc or rest" ;;
esac

export DEBIAN_FRONTEND=noninteractive
need_pkg() {
  command -v "$1" >/dev/null 2>&1 || apt-get install -y -qq "$2" >/dev/null
}

log "Preparing packages ..."
apt-get update -qq >/dev/null
need_pkg curl curl
need_pkg jq jq
need_pkg openssl openssl
need_pkg ss iproute2

PUBLIC_IP="$(curl -4 -fsSL --connect-timeout 8 https://ifconfig.io/ip || true)"
PUBLIC_IP="$(echo "$PUBLIC_IP" | tr -d '[:space:]')"
if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP="$(curl -4 -fsSL --connect-timeout 8 https://api.ipify.org || true)"
  PUBLIC_IP="$(echo "$PUBLIC_IP" | tr -d '[:space:]')"
fi
[[ -n "$PUBLIC_IP" ]] || die "Could not detect public IPv4"

if command -v uuidgen >/dev/null 2>&1; then
  API_KEY="$(uuidgen | tr '[:upper:]' '[:lower:]')"
else
  API_KEY="$(openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/')"
fi

USE_FLAG="--use-grpc"
[[ "$CONNECTION_TYPE" == "rest" ]] && USE_FLAG="--use-rest"

log "Public IP: $PUBLIC_IP"
log "Installing pg-node (-y) + node-serviced ..."
bash -c "$(curl -fsSL https://github.com/PasarGuard/scripts/raw/main/pg-node.sh)" @ -y install \
  --self-signed \
  --install-service \
  --api-port "$API_PORT" \
  --service-port "$SERVICE_PORT" \
  $USE_FLAG \
  --api-key "$API_KEY" \
  --san-entries "IP:${PUBLIC_IP}"

if ! systemctl is-active --quiet pg-node-service 2>/dev/null; then
  log "Starting pg-node-service ..."
  pg-node -y service-install --api-port "$API_PORT" || true
fi

CERT_FILE="/var/lib/pg-node/certs/ssl_cert.pem"
[[ -f "$CERT_FILE" ]] || die "Certificate not found at $CERT_FILE"
CERT_PEM="$(cat "$CERT_FILE")"

log "Waiting for port $SERVICE_PORT ..."
for _ in $(seq 1 60); do
  if ss -lntp 2>/dev/null | grep -q ":${SERVICE_PORT} "; then
    break
  fi
  sleep 3
done
ss -lntp 2>/dev/null | grep -q ":${SERVICE_PORT} " || die "Port $SERVICE_PORT did not open"

log "Login to panel $PG_URL ..."
TOKEN="$(curl -fsS -X POST "$PG_URL/api/admin/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  --data-urlencode "username=${PG_USER}" \
  --data-urlencode "password=${PG_PASS}" | jq -r '.access_token // empty')"
[[ -n "$TOKEN" ]] || die "Panel login failed"

log "Registering node '$NODE_NAME' on panel ..."
TMP="$(mktemp)"
jq -n \
  --arg name "$NODE_NAME" \
  --arg address "$PUBLIC_IP" \
  --argjson port "$SERVICE_PORT" \
  --argjson api_port "$API_PORT" \
  --arg connection_type "$CONNECTION_TYPE" \
  --arg server_ca "$CERT_PEM" \
  --argjson keep_alive "$KEEP_ALIVE" \
  --argjson core_config_id "$CORE_CONFIG_ID" \
  --arg api_key "$API_KEY" \
  --argjson usage_coefficient "$USAGE_COEFFICIENT" \
  '{
    name: $name,
    address: $address,
    port: $port,
    api_port: $api_port,
    connection_type: $connection_type,
    server_ca: $server_ca,
    keep_alive: $keep_alive,
    core_config_id: $core_config_id,
    api_key: $api_key,
    usage_coefficient: $usage_coefficient,
    default_timeout: 30,
    internal_timeout: 45
  }' >"$TMP"

RESP="$(curl -fsS -X POST "$PG_URL/api/node" \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  --data @"$TMP" || true)"
rm -f "$TMP"

NODE_ID="$(echo "$RESP" | jq -r '.id // empty')"
if [[ -z "$NODE_ID" ]]; then
  printf '%s\n' "$RESP" >&2
  die "Panel registration failed"
fi

log "Waiting for connected ..."
STATUS=""
for _ in $(seq 1 36); do
  STATUS="$(curl -fsS -H "Authorization: Bearer $TOKEN" "$PG_URL/api/node/$NODE_ID" | jq -r '.status // empty')"
  [[ "$STATUS" == "connected" ]] && break
  sleep 5
done

cat <<EOF

========================================
 Node joined Pasarguard
========================================
 Name     : $NODE_NAME
 Node id  : $NODE_ID
 Address  : $PUBLIC_IP
 Ports    : $SERVICE_PORT / $API_PORT
 Protocol : $CONNECTION_TYPE
 Status   : ${STATUS:-unknown}
 Panel    : $PG_URL
 API key  : $API_KEY
========================================
EOF
