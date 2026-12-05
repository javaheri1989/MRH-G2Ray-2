#!/usr/bin/env bash
# Create a Hetzner Cloud VPS, install Pasarguard Node (pg-node + node-serviced),
# and register it on your Pasarguard panel — fully non-interactive.
#
# Usage:
#   cp config.env.example config.env   # fill secrets
#   ./create-node.sh --name de-new
#   ./create-node.sh --name fi-arm --location hel1 --type cax11
#   ./create-node.sh --help
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.env}"
WORKDIR=""
CREATED_SERVER_ID=""
DELETE_ON_FAIL=false
DRY_RUN=false
WAIT_CONNECTED=true
SSH_TIMEOUT=300

# CLI-captured values (empty means "use config/default")
CLI_NODE_NAME=""
CLI_LOCATION=""
CLI_SERVER_TYPE=""
CLI_ROOT_PASSWORD=""
CLI_IMAGE_NAME=""
CLI_CORE_CONFIG_ID=""
CLI_SERVICE_PORT=""
CLI_API_PORT=""
CLI_CONNECTION_TYPE=""
CLI_KEEP_ALIVE=""
USAGE_COEFFICIENT="1.0"

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing dependency: $1"; }

usage() {
  cat <<'EOF'
Create Hetzner VPS + install Pasarguard node + register on panel.

Required config (config.env or environment):
  HETZNER_TOKEN, PG_URL, PG_USER, PG_PASS

Options:
  --name NAME            Panel/node name (required)
  --location LOC         Hetzner location (default: fsn1)
  --type TYPE            Server type (default: cx23)
  --password PASS        Root password (optional; random if empty)
  --image NAME           Image name (default: ubuntu-24.04)
  --core-id ID           Panel core_config_id (default from config)
  --service-port PORT    Node gRPC port (default: 62050)
  --api-port PORT        Node service API port (default: 62051)
  --connection TYPE      grpc|rest (default: grpc)
  --keep-alive SEC       keep_alive for panel (default: 60)
  --usage-coef N         usage_coefficient (default: 1.0)
  --config FILE          Path to config.env
  --delete-on-fail       Delete Hetzner server if install/register fails
  --no-wait-connected    Do not wait until panel status=connected
  --dry-run              Print plan only
  -h, --help             Show help

Examples:
  ./create-node.sh --name de-x86
  ./create-node.sh --name fi-arm --location hel1 --type cax11
  ./create-node.sh --name us-ash --location ash --type cx23 --delete-on-fail
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) CLI_NODE_NAME="${2:-}"; shift 2 ;;
      --location) CLI_LOCATION="${2:-}"; shift 2 ;;
      --type) CLI_SERVER_TYPE="${2:-}"; shift 2 ;;
      --password) CLI_ROOT_PASSWORD="${2:-}"; shift 2 ;;
      --image) CLI_IMAGE_NAME="${2:-}"; shift 2 ;;
      --core-id) CLI_CORE_CONFIG_ID="${2:-}"; shift 2 ;;
      --service-port) CLI_SERVICE_PORT="${2:-}"; shift 2 ;;
      --api-port) CLI_API_PORT="${2:-}"; shift 2 ;;
      --connection) CLI_CONNECTION_TYPE="${2:-}"; shift 2 ;;
      --keep-alive) CLI_KEEP_ALIVE="${2:-}"; shift 2 ;;
      --usage-coef) USAGE_COEFFICIENT="${2:-}"; shift 2 ;;
      --config) CONFIG_FILE="${2:-}"; shift 2 ;;
      --delete-on-fail) DELETE_ON_FAIL=true; shift ;;
      --no-wait-connected) WAIT_CONNECTED=false; shift ;;
      --dry-run) DRY_RUN=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)" ;;
    esac
  done
}

load_config() {
  if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    set -a
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    set +a
    log "Loaded config: $CONFIG_FILE"
  else
    warn "Config file not found ($CONFIG_FILE); using environment only"
  fi

  : "${HETZNER_TOKEN:?Set HETZNER_TOKEN in config.env or environment}"
  : "${PG_URL:?Set PG_URL in config.env or environment}"
  : "${PG_USER:?Set PG_USER in config.env or environment}"
  : "${PG_PASS:?Set PG_PASS in config.env or environment}"
  PG_URL="${PG_URL%/}"
}

pick() {
  # pick CLI value, else config/env value, else default
  local cli="$1" cfg="$2" def="$3"
  if [[ -n "$cli" ]]; then
    printf '%s' "$cli"
  elif [[ -n "$cfg" ]]; then
    printf '%s' "$cfg"
  else
    printf '%s' "$def"
  fi
}

finalize_settings() {
  NODE_NAME="$(pick "$CLI_NODE_NAME" "" "")"
  [[ -n "$NODE_NAME" ]] || die "--name is required"

  LOCATION="$(pick "$CLI_LOCATION" "${LOCATION:-}" "fsn1")"
  SERVER_TYPE="$(pick "$CLI_SERVER_TYPE" "${SERVER_TYPE:-}" "cx23")"
  IMAGE_NAME="$(pick "$CLI_IMAGE_NAME" "${IMAGE_NAME:-}" "ubuntu-24.04")"
  ROOT_PASSWORD="$(pick "$CLI_ROOT_PASSWORD" "${ROOT_PASSWORD:-}" "")"
  CORE_CONFIG_ID="$(pick "$CLI_CORE_CONFIG_ID" "${PG_CORE_CONFIG_ID:-}" "12")"
  SERVICE_PORT="$(pick "$CLI_SERVICE_PORT" "${PG_SERVICE_PORT:-}" "62050")"
  API_PORT="$(pick "$CLI_API_PORT" "${PG_API_PORT:-}" "62051")"
  CONNECTION_TYPE="$(pick "$CLI_CONNECTION_TYPE" "${PG_CONNECTION_TYPE:-}" "grpc")"
  KEEP_ALIVE="$(pick "$CLI_KEEP_ALIVE" "${PG_KEEP_ALIVE:-}" "60")"
  NAME_PREFIX="${SERVER_NAME_PREFIX:-pg-node}"

  if [[ -z "$ROOT_PASSWORD" ]]; then
    ROOT_PASSWORD="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)"
  fi

  case "$CONNECTION_TYPE" in
    grpc|rest) ;;
    *) die "connection must be grpc or rest" ;;
  esac
}

cleanup() {
  local code=$?
  if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
  if [[ $code -ne 0 && "$DELETE_ON_FAIL" == true && -n "$CREATED_SERVER_ID" ]]; then
    warn "Failure detected; deleting Hetzner server id=$CREATED_SERVER_ID"
    curl -sS -X DELETE -H "Authorization: Bearer $HETZNER_TOKEN" \
      "https://api.hetzner.cloud/v1/servers/$CREATED_SERVER_ID" >/dev/null || true
  fi
}
trap cleanup EXIT

htz() {
  local method="$1" path="$2"
  shift 2
  curl -sS -X "$method" \
    -H "Authorization: Bearer $HETZNER_TOKEN" \
    -H "Content-Type: application/json" \
    "https://api.hetzner.cloud/v1$path" "$@"
}

pg_token() {
  curl -sS -X POST "$PG_URL/api/admin/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "username=${PG_USER}" \
    --data-urlencode "password=${PG_PASS}" | jq -r '.access_token // empty'
}

make_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
  fi
}

arch_for_type() {
  local info
  info="$(htz GET "/server_types" | jq -r --arg n "$SERVER_TYPE" \
    '.server_types[] | select(.name==$n) | .architecture' | head -1)"
  [[ -n "$info" && "$info" != "null" ]] || die "Unknown Hetzner server type: $SERVER_TYPE"
  printf '%s\n' "$info"
}

resolve_image_id() {
  local arch="$1" id
  id="$(htz GET "/images?type=system&status=available" | jq -r \
    --arg name "$IMAGE_NAME" --arg arch "$arch" \
    '.images[] | select(.name==$name and .architecture==$arch) | .id' | head -1)"
  [[ -n "$id" && "$id" != "null" ]] || die "Image $IMAGE_NAME ($arch) not found"
  printf '%s\n' "$id"
}

slugify() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g'
}

wait_ssh() {
  local ip="$1" key="$2" start now
  start="$(date +%s)"
  log "Waiting for SSH on $ip ..."
  while true; do
    if ssh -i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 -o BatchMode=yes root@"$ip" 'echo ok' >/dev/null 2>&1; then
      log "SSH is ready"
      return 0
    fi
    now="$(date +%s)"
    if (( now - start > SSH_TIMEOUT )); then
      die "SSH did not become ready within ${SSH_TIMEOUT}s"
    fi
    sleep 5
  done
}

remote() {
  local ip="$1" key="$2"
  shift 2
  ssh -i "$key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=15 root@"$ip" "$@"
}

install_pg_node() {
  local ip="$1" key="$2" api_key="$3"
  local use_flag="--use-grpc"
  [[ "$CONNECTION_TYPE" == "rest" ]] && use_flag="--use-rest"

  log "Installing Pasarguard node on $ip (several minutes) ..."
  remote "$ip" "$key" \
    env \
      PG_IP="$ip" \
      PG_API_KEY="$api_key" \
      PG_SERVICE_PORT="$SERVICE_PORT" \
      PG_API_PORT="$API_PORT" \
      PG_USE_FLAG="$use_flag" \
      bash -s <<'EOF'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates jq openssl >/dev/null

bash -c "$(curl -fsSL https://github.com/PasarGuard/scripts/raw/main/pg-node.sh)" @ -y install \
  --self-signed \
  --install-service \
  --api-port "${PG_API_PORT}" \
  --service-port "${PG_SERVICE_PORT}" \
  ${PG_USE_FLAG} \
  --api-key "${PG_API_KEY}" \
  --san-entries "IP:${PG_IP}"

# Fallback if install skipped service for any reason
if ! systemctl is-active --quiet pg-node-service 2>/dev/null; then
  pg-node -y service-install --api-port "${PG_API_PORT}" || true
fi

for _ in $(seq 1 60); do
  if ss -lntp 2>/dev/null | grep -q ":${PG_SERVICE_PORT} "; then
    echo "NODE_PORT_READY"
    exit 0
  fi
  sleep 3
done
echo "Port ${PG_SERVICE_PORT} did not open in time" >&2
exit 1
EOF
}

fetch_node_cert() {
  local ip="$1" key="$2"
  remote "$ip" "$key" "cat /var/lib/pg-node/certs/ssl_cert.pem"
}

register_panel_node() {
  local token="$1" ip="$2" api_key="$3" cert_pem="$4"
  local tmp resp
  tmp="$(mktemp)"
  jq -n \
    --arg name "$NODE_NAME" \
    --arg address "$ip" \
    --argjson port "$SERVICE_PORT" \
    --argjson api_port "$API_PORT" \
    --arg connection_type "$CONNECTION_TYPE" \
    --arg server_ca "$cert_pem" \
    --argjson keep_alive "$KEEP_ALIVE" \
    --argjson core_config_id "$CORE_CONFIG_ID" \
    --arg api_key "$api_key" \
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
    }' >"$tmp"

  resp="$(curl -sS -X POST "$PG_URL/api/node" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    --data @"$tmp")"
  rm -f "$tmp"

  if ! echo "$resp" | jq -e '.id' >/dev/null 2>&1; then
    printf '%s\n' "$resp" >&2
    die "Panel node registration failed"
  fi
  printf '%s\n' "$resp"
}

wait_panel_connected() {
  local token="$1" node_id="$2" start now status
  start="$(date +%s)"
  log "Waiting for panel node #$node_id status=connected ..."
  while true; do
    status="$(curl -sS -H "Authorization: Bearer $token" "$PG_URL/api/node/$node_id" | jq -r '.status // empty')"
    if [[ "$status" == "connected" ]]; then
      log "Node is connected"
      return 0
    fi
    now="$(date +%s)"
    if (( now - start > 180 )); then
      warn "Timed out waiting for connected (last status: ${status:-unknown})"
      return 1
    fi
    sleep 5
  done
}

main() {
  parse_args "$@"
  need curl
  need jq
  need ssh
  need ssh-keygen
  need openssl

  load_config
  finalize_settings

  local arch image_id server_hostname api_key
  arch="$(arch_for_type)"
  image_id="$(resolve_image_id "$arch")"
  server_hostname="$(slugify "${NAME_PREFIX}-${NODE_NAME}")"
  api_key="$(make_uuid)"

  log "Plan:"
  log "  name          = $NODE_NAME"
  log "  hostname      = $server_hostname"
  log "  location      = $LOCATION"
  log "  type/arch     = $SERVER_TYPE / $arch"
  log "  image         = $IMAGE_NAME (id=$image_id)"
  log "  ports         = $SERVICE_PORT / $API_PORT ($CONNECTION_TYPE)"
  log "  core_config   = $CORE_CONFIG_ID"
  log "  panel         = $PG_URL"

  if [[ "$DRY_RUN" == true ]]; then
    log "Dry-run only; exiting"
    # Avoid cleanup deleting anything
    CREATED_SERVER_ID=""
    exit 0
  fi

  WORKDIR="$(mktemp -d)"
  local key="$WORKDIR/id_ed25519" pub="$WORKDIR/id_ed25519.pub" pubkey
  ssh-keygen -t ed25519 -N "" -f "$key" -q
  pubkey="$(cat "$pub")"

  local userdata
  userdata="$(cat <<EOF
#cloud-config
package_update: true
packages:
  - curl
  - jq
  - openssl
  - ca-certificates
users:
  - name: root
    ssh_authorized_keys:
      - ${pubkey}
chpasswd:
  list: |
    root:${ROOT_PASSWORD}
  expire: false
ssh_pwauth: true
runcmd:
  - [ bash, -lc, "echo cloud-init-ready > /root/.pg-bootstrap-ready" ]
EOF
)"

  log "Creating Hetzner server ..."
  local create_payload create_resp ip status ssh_key_name
  ssh_key_name="${HETZNER_SSH_KEY_NAME:-}"
  create_payload="$(jq -n \
    --arg name "$server_hostname" \
    --arg server_type "$SERVER_TYPE" \
    --arg location "$LOCATION" \
    --argjson image "$image_id" \
    --arg userdata "$userdata" \
    --arg ssh_key_name "$ssh_key_name" \
    '
      {
        name: $name,
        server_type: $server_type,
        location: $location,
        image: $image,
        start_after_create: true,
        user_data: $userdata,
        labels: { role: "pasarguard-node", managed_by: "create-node.sh" }
      }
      + (if ($ssh_key_name | length) > 0 then {ssh_keys: [$ssh_key_name]} else {} end)
    ')"

  create_resp="$(htz POST "/servers" -d "$create_payload")"
  CREATED_SERVER_ID="$(echo "$create_resp" | jq -r '.server.id // empty')"
  ip="$(echo "$create_resp" | jq -r '.server.public_net.ipv4.ip // empty')"
  [[ -n "$CREATED_SERVER_ID" && -n "$ip" ]] || {
    printf '%s\n' "$create_resp" >&2
    die "Hetzner server create failed"
  }
  log "Server created: id=$CREATED_SERVER_ID ip=$ip"

  status=""
  for _ in $(seq 1 60); do
    status="$(htz GET "/servers/$CREATED_SERVER_ID" | jq -r '.server.status')"
    [[ "$status" == "running" ]] && break
    sleep 3
  done
  [[ "$status" == "running" ]] || die "Server did not reach running state"

  wait_ssh "$ip" "$key"
  install_pg_node "$ip" "$key" "$api_key"

  local cert token node_json node_id
  cert="$(fetch_node_cert "$ip" "$key")"
  [[ "$cert" == *"BEGIN CERTIFICATE"* ]] || die "Could not read node certificate"

  log "Logging into Pasarguard panel ..."
  token="$(pg_token)"
  [[ -n "$token" ]] || die "Panel login failed (check PG_URL / PG_USER / PG_PASS)"

  log "Registering node on panel ..."
  node_json="$(register_panel_node "$token" "$ip" "$api_key" "$cert")"
  node_id="$(echo "$node_json" | jq -r '.id')"

  if [[ "$WAIT_CONNECTED" == true ]]; then
    wait_panel_connected "$token" "$node_id" || true
  fi

  # Success: do not auto-delete server
  DELETE_ON_FAIL=false

  cat <<EOF

========================================
 Pasarguard node is ready
========================================
 Panel name : $NODE_NAME
 Node id    : $node_id
 Public IP  : $ip
 gRPC port  : $SERVICE_PORT
 API port   : $API_PORT
 Protocol   : $CONNECTION_TYPE
 Core id    : $CORE_CONFIG_ID
 Hetzner id : $CREATED_SERVER_ID
 Root pass  : $ROOT_PASSWORD
 API key    : $api_key
 Panel URL  : $PG_URL
========================================
Save the root password somewhere safe.
EOF
}

main "$@"
