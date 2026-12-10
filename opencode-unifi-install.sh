#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# opencode-unifi-install.sh
#
# Fresh Debian 13 (trixie) -> OpenCode v2 CLI + UniFi Network MCP server.
# One job only: let OpenCode read and change a UniFi console (UDM / UDM Pro /
# UDM SE / Cloud Gateway on UniFi OS): list networks, create VLAN networks,
# create/update firewall policies and rules.
#
# Installs exactly three things:
#   1. OpenCode v2 CLI    -> /usr/local/bin/opencode (symlink into ~/.opencode/bin)
#   2. uv + Python 3.13   -> /usr/local/bin/uv
#   3. unifi-network-mcp  -> venv /opt/unifi-mcp, shim /usr/local/bin/unifi-network-mcp
# and writes:
#   /etc/opencode-unifi/network.env   0600 root:root console credentials
#   ~/.config/opencode/opencode.jsonc the unifi-network MCP entry
#   ~/.config/opencode/AGENTS.md      scope: UniFi administration only
#
# The console account must be a *local* UniFi OS admin with 2FA disabled:
# creating networks/firewall policies needs the local login API and the MCP
# authenticates with username + password only (it has no TOTP support).
#
# Run as root. Re-running is safe: it upgrades the binaries, keeps timestamped
# backups of any file it replaces, and re-validates the console.
#
# Modes:
#   (default)        install or update everything
#   --verify-only    change nothing; validate the console login and the MCP
#
# Examples:
#   sudo bash opencode-unifi-install.sh
#   sudo bash opencode-unifi-install.sh --host 192.168.10.1 --user unifi-admin
#   sudo bash opencode-unifi-install.sh --verify-only
# ---------------------------------------------------------------------------
set -Eeuo pipefail

OPENCODE_INSTALL_URL="https://opencode.ai/v2/install"
UV_INSTALL_URL="https://astral.sh/uv/install.sh"
MCP_PACKAGE="unifi-network-mcp"
MCP_VERSION_DEFAULT="0.45.2"
MCP_PYTHON="3.13"
MCP_TOOL_DIR="/opt/unifi-mcp"
MCP_BIN="/usr/local/bin/unifi-network-mcp"
ENV_DIR="/etc/opencode-unifi"
ENV_FILE="$ENV_DIR/network.env"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
CONF_FILE="$CONF_DIR/opencode.jsonc"
AGENTS_FILE="$CONF_DIR/AGENTS.md"

UDM_HOST="${UNIFI_HOST:-}"
UDM_SITE="${UNIFI_SITE:-}"
UDM_USER="${UNIFI_USERNAME:-}"
UDM_PASS="${UNIFI_PASSWORD:-}"
MCP_VERSION="${MCP_VERSION:-$MCP_VERSION_DEFAULT}"
ASSUME_YES=0
SKIP_VALIDATE=0
VERIFY_ONLY=0
WEB=0
WEB_BIND="127.0.0.1"
WEB_PORT="4096"
WEB_ENV="/etc/opencode-unifi/web.env"
WEB_UNIT="/etc/systemd/system/opencode-web.service"

NETWORK_VERSION=""
NET_HOST=""
FIREWALL_API="unknown"
VERIFY_OK=0

# ---------------------------------------------------------------------------
# output helpers
# ---------------------------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
else
  C_RESET=""; C_BOLD=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

step() { printf '\n%s==> %s%s\n' "$C_BOLD$C_CYAN" "$*" "$C_RESET"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %sOK%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '    %sWARN%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '\n%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
trap 'die "unexpected failure at line $LINENO (command: $BASH_COMMAND)"' ERR

have() { command -v "$1" >/dev/null 2>&1; }
have_tty() { [ -t 0 ] && [ -t 1 ]; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Installs OpenCode v2 + the UniFi Network MCP server on a fresh Debian 13 host.

Options:
  --host <ip|fqdn>       UniFi console address (default: prompt, 192.168.10.1)
  --site <name>          UniFi site name (default: prompt, "default")
  --user <name>          Local UniFi OS admin username (default: prompt)
  --mcp-version <ver>    Pin $MCP_PACKAGE version (default: $MCP_VERSION_DEFAULT)
  --env-file <path>      Credentials file to write/read
                         (default: $ENV_FILE)
  --mcp-bin <path>       MCP executable to configure and probe
                         (default: $MCP_BIN)
  --skip-validate        Do not contact the console after installing
  --verify-only          Install nothing; only test the console login and the
                         installed MCP server, then report
  --web                  Also install a systemd service that serves the OpenCode
                         web UI (opencode-web.service)
  --web-bind <addr>      Web UI bind address (default: 127.0.0.1, reach it
                         through an SSH tunnel)
  --web-port <port>      Web UI port (default: 4096)
  -y, --yes              Non-interactive; the password must come from
                         \$UNIFI_PASSWORD or an existing credentials file
  -h, --help             This help

Examples:
  ./$(basename "$0") --host 192.168.10.1
  UNIFI_PASSWORD='...' ./$(basename "$0") --host 192.168.10.1 --user opencode --yes
  ./$(basename "$0") --verify-only
EOF
}

# ---------------------------------------------------------------------------
# arguments
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --host)          UDM_HOST="${2:-}"; shift 2 ;;
    --site)          UDM_SITE="${2:-}"; shift 2 ;;
    --user)          UDM_USER="${2:-}"; shift 2 ;;
    --mcp-version)   MCP_VERSION="${2:-}"; shift 2 ;;
    --env-file)      ENV_FILE="${2:-}"; shift 2 ;;
    --mcp-bin)       MCP_BIN="${2:-}"; shift 2 ;;
    --skip-validate) SKIP_VALIDATE=1; shift ;;
    --verify-only)   VERIFY_ONLY=1; shift ;;
    --web)           WEB=1; shift ;;
    --web-bind)      WEB_BIND="${2:-}"; shift 2 ;;
    --web-port)      WEB_PORT="${2:-}"; shift 2 ;;
    -y|--yes)        ASSUME_YES=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               usage >&2; die "unknown option: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
# dotenv helpers - the MCP reads this file with python-dotenv, never a shell
# ---------------------------------------------------------------------------
dotenv_quote() {
  local v=$1
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  printf '"%s"' "$v"
}

dotenv_unquote() {
  local v=$1
  case "$v" in
    \"*\")
      v="${v#\"}"; v="${v%\"}"
      v="${v//\\\"/\"}"; v="${v//\\\\/\\}"
      ;;
  esac
  printf '%s' "$v"
}

env_get() { # env_get <KEY> <FILE>
  local v
  v=$(sed -n "s/^$1=\(.*\)\$/\1/p" "$2" | head -1)
  dotenv_unquote "$v"
}

load_env_file() {
  [ -r "$ENV_FILE" ] || return 0
  [ -n "$UDM_HOST" ] || UDM_HOST="$(env_get UNIFI_HOST "$ENV_FILE")"
  [ -n "$UDM_SITE" ] || UDM_SITE="$(env_get UNIFI_SITE "$ENV_FILE")"
  [ -n "$UDM_USER" ] || UDM_USER="$(env_get UNIFI_USERNAME "$ENV_FILE")"
  [ -n "$UDM_PASS" ] || UDM_PASS="$(env_get UNIFI_PASSWORD "$ENV_FILE")"
}

# ---------------------------------------------------------------------------
# console validation (read-only)
# ---------------------------------------------------------------------------
validate_console() {
  local jar body_in body status
  jar=$(mktemp); body_in=$(mktemp); body=$(mktemp)
  chmod 600 "$jar" "$body_in" "$body"
  # shellcheck disable=SC2064
  trap "rm -f '$jar' '$body_in' '$body'" RETURN

  [ -n "$UDM_HOST" ] && [ -n "$UDM_USER" ] && [ -n "$UDM_PASS" ] \
    || die "credentials incomplete: host, username and password are required"

  jq -n --arg u "$UDM_USER" --arg p "$UDM_PASS" '{username:$u,password:$p}' > "$body_in"

  info "POST https://$UDM_HOST/api/auth/login as $UDM_USER"
  status=$(curl -sk --connect-timeout 10 --max-time 20 -o "$body" -c "$jar" -w '%{http_code}' \
    -X POST "https://$UDM_HOST/api/auth/login" \
    -H 'Content-Type: application/json' --data-binary @"$body_in" || true)

  case "$status" in
    200) ok "login accepted (HTTP 200)" ;;
    401) die "login rejected (401): wrong username/password, or the account is a Ubiquiti SSO account instead of a local UniFi OS admin" ;;
    403) die "login refused (403): 2FA is probably still enabled on the account, the account is locked, or the password is wrong" ;;
    000|"") die "cannot reach https://$UDM_HOST/api/auth/login (timeout/TLS/DNS) - check routing to the console" ;;
    *) die "unexpected login response HTTP $status: $(head -c 200 "$body" 2>/dev/null)" ;;
  esac

  status=$(curl -sk --max-time 20 -b "$jar" -o "$body" -w '%{http_code}' \
    "https://$UDM_HOST/proxy/network/api/s/$UDM_SITE/stat/sysinfo" || true)
  [ "$status" = "200" ] || die "site '$UDM_SITE' is not readable (HTTP $status) - check --site (the slug is usually 'default')"
  NETWORK_VERSION=$(jq -r '.data[0].version // "unknown"' "$body" 2>/dev/null || echo unknown)
  NET_HOST=$(jq -r '.data[0].hostname // "unknown"' "$body" 2>/dev/null || echo unknown)
  ok "console $NET_HOST, Network application $NETWORK_VERSION, site '$UDM_SITE'"

  status=$(curl -sk --max-time 20 -b "$jar" -o "$body" -w '%{http_code}' \
    "https://$UDM_HOST/proxy/network/api/s/$UDM_SITE/rest/networkconf" || true)
  if [ "$status" = "200" ]; then
    ok "$(jq '.data | length' "$body" 2>/dev/null || echo '?') network(s) visible"
  else
    warn "network list returned HTTP $status"
  fi

  status=$(curl -sk --max-time 20 -b "$jar" -o /dev/null -w '%{http_code}' \
    "https://$UDM_HOST/proxy/network/v2/api/site/$UDM_SITE/firewall-policies" || true)
  if [ "$status" = "200" ]; then
    FIREWALL_API="zone-based"
    ok "zone-based firewall API present (firewall policies can be created)"
  else
    FIREWALL_API="legacy"
    warn "zone-based firewall API returned HTTP $status: console only has legacy rules"
    warn "network/VLAN creation still works; firewall policy creation will fail"
  fi
}

# ---------------------------------------------------------------------------
# MCP probe: start the server on stdio and read networks (read-only)
# ---------------------------------------------------------------------------
verify_mcp() {
  local out err fifo pid rc=0 json state count i
  out=$(mktemp); err=$(mktemp); fifo=$(mktemp -u)
  # shellcheck disable=SC2064
  trap "rm -f '$out' '$err' '$fifo'" RETURN

  [ -x "$MCP_BIN" ] || die "$MCP_BIN is missing or not executable"

  info "starting $MCP_BIN on stdio and listing networks ..."
  # The server exits on stdin EOF, so keep stdin open until the response to the
  # tool call has arrived (a pre-written request file would cut it off).
  mkfifo "$fifo"
  UNIFI_SETTINGS_FILE="$ENV_FILE" UNIFI_DEFER_CONTROLLER_INIT=true UNIFI_VERIFY_SSL=false \
    timeout 90 "$MCP_BIN" < "$fifo" > "$out" 2> "$err" &
  pid=$!
  exec 3> "$fifo"

  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"installer-probe","version":"1"}}}' >&3
  sleep 2
  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}' >&3
  sleep 1
  printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"unifi_execute","arguments":{"tool":"unifi_list_networks","arguments":{}}}}' >&3

  for i in $(seq 1 40); do
    grep -q '"id":2' "$out" 2>/dev/null && break
    sleep 1
  done
  exec 3>&-
  wait "$pid" || rc=$?

  json=$(jq -s 'map(select(.id==2)) | .[0] // {}' "$out" 2>/dev/null || echo '{}')
  state=$(printf '%s' "$json" | jq -r 'if has("error") then "error" elif .result.content[0].text then "ok" else "none" end' 2>/dev/null || echo none)
  count=$(printf '%s' "$json" | jq -r '.result.content[0].text | fromjson | .total_count // empty' 2>/dev/null || true)

  if [ "$state" = "ok" ]; then
    ok "MCP answered and read ${count:-some} network(s) from the console"
    return 0
  fi

  warn "MCP call failed (state: $state, exit $rc)"
  grep -m3 -iE 'error|unauthori[sz]ed|forbidden|not configured|cannot connect' "$err" | sed 's/^/      /' >&2 || true
  return 1
}

# ---------------------------------------------------------------------------
# optional web UI: systemd service running `opencode serve`
# ---------------------------------------------------------------------------
setup_web() {
  step "OpenCode web UI"
  install -d -m 0700 -o root -g root "$ENV_DIR"

  if [ -s "$WEB_ENV" ]; then
    ok "reusing the password in $WEB_ENV"
  else
    local pw
    pw=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
    ( umask 077; printf 'OPENCODE_PASSWORD=%s\n' "$pw" > "$WEB_ENV" )
    ok "generated a server password in $WEB_ENV"
    unset pw
  fi
  chown root:root "$WEB_ENV"; chmod 600 "$WEB_ENV"

  cat > "$WEB_UNIT" <<UNIT
[Unit]
Description=OpenCode web server (UniFi administration)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=HOME=/root
EnvironmentFile=$WEB_ENV
ExecStart=/usr/local/bin/opencode serve --hostname $WEB_BIND --port $WEB_PORT
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$WEB_UNIT"
  ok "$WEB_UNIT (listening on $WEB_BIND:$WEB_PORT)"

  if [ -d /run/systemd/system ]; then
    systemctl daemon-reload
    if systemctl enable --now opencode-web.service >/dev/null 2>&1; then
      sleep 2
      if systemctl is-active --quiet opencode-web.service; then
        ok "opencode-web.service is active"
      else
        warn "service enabled but not active - check: journalctl -u opencode-web.service -n 50 --no-pager"
      fi
    else
      warn "could not enable the service - run: systemctl enable --now opencode-web.service"
    fi
  else
    warn "systemd not detected; start it manually:"
    warn "  OPENCODE_PASSWORD=\$(sed -n 's/^OPENCODE_PASSWORD=//p' $WEB_ENV) opencode serve --hostname $WEB_BIND --port $WEB_PORT"
  fi
}

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------
step "Preflight"
[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash $0)"

if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "${ID:-}" = "debian" ] && [ "${VERSION_ID:-}" = "13" ]; then
    ok "Debian ${VERSION_ID} (${VERSION_CODENAME:-trixie})"
  else
    warn "expected Debian 13, found ${PRETTY_NAME:-unknown} - continuing anyway"
  fi
fi

case "$(uname -m)" in
  x86_64|aarch64) ok "architecture $(uname -m)" ;;
  *) die "unsupported architecture $(uname -m): need x86_64 or aarch64" ;;
esac

# ---------------------------------------------------------------------------
# --verify-only: no changes
# ---------------------------------------------------------------------------
if [ "$VERIFY_ONLY" -eq 1 ]; then
  [ -r "$ENV_FILE" ] || die "no credentials file at $ENV_FILE (install first)"
  load_env_file
  UDM_SITE="${UDM_SITE:-default}"
  step "Verify only (no changes)"
  validate_console
  VERIFY_OK=0; verify_mcp && VERIFY_OK=1
  step "Result"
  printf '    %-20s %s\n' "console"      "https://$UDM_HOST"
  printf '    %-20s %s\n' "site"         "$UDM_SITE"
  printf '    %-20s %s\n' "account"      "$UDM_USER"
  printf '    %-20s %s\n' "network app"  "$NETWORK_VERSION"
  printf '    %-20s %s\n' "firewall API" "$FIREWALL_API"
  printf '    %-20s %s\n' "MCP live read" "$([ "$VERIFY_OK" -eq 1 ] && echo passed || echo FAILED)"
  [ "$VERIFY_OK" -eq 1 ] || exit 2
  exit 0
fi

# ---------------------------------------------------------------------------
# base packages
# ---------------------------------------------------------------------------
# A Debian installed from a DVD/ISO image keeps a `deb cdrom:[...]` source that
# cannot work after the disc is gone: every `apt-get update` then exits 100 with
# "does not have a Release file", even though the online mirrors are fine.
# Comment those entries out (with a backup) before touching apt.
disable_cdrom_sources() {
  local f backup ts changed=0
  ts=$(date +%Y%m%d%H%M%S)

  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [ -f "$f" ] || continue
    grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?cdrom:' "$f" || continue
    backup="$f.bak-$ts"
    cp -p "$f" "$backup"
    sed -i -E 's|^([[:space:]]*)(deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?cdrom:.*)$|\1# disabled (CD-ROM source) by opencode-unifi-install: \2|' "$f"
    ok "commented CD-ROM source in $f (backup: $backup)"
    changed=1
  done

  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    grep -Eq '^URIs:.*cdrom:' "$f" || continue
    backup="$f.bak-$ts"
    cp -p "$f" "$backup"
    awk '
      BEGIN { RS = ""; ORS = "\n\n" }
      {
        if ($0 ~ /(^|\n)URIs:[^\n]*cdrom:/ && $0 !~ /(^|\n)Enabled:/) {
          n = split($0, line, "\n"); out = ""; done = 0
          for (i = 1; i <= n; i++) {
            out = out (i > 1 ? "\n" : "") line[i]
            if (!done && line[i] ~ /^Types:/) { out = out "\nEnabled: no"; done = 1 }
          }
          print out
        } else print
      }' "$f" > "$f.new" && mv "$f.new" "$f"
    ok "disabled CD-ROM entry in $f (backup: $backup)"
    changed=1
  done

  [ "$changed" -eq 1 ] || ok "no CD-ROM apt sources present"
}

step "Base packages"
export DEBIAN_FRONTEND=noninteractive
disable_cdrom_sources

if ! apt-get update -qq; then
  warn "apt-get update failed; re-running with full output:"
  apt-get update || die "apt-get update failed - fix /etc/apt/sources.list, then re-run this script"
fi

# curl/ca-certificates: downloads; jq: JSON + login payload; tar/xz-utils/unzip:
# installer payloads; procps: process tooling.
if ! apt-get install -y -qq --no-install-recommends \
      curl ca-certificates jq tar xz-utils unzip procps >/dev/null; then
  warn "package install failed; re-running with full output:"
  apt-get install -y --no-install-recommends curl ca-certificates jq tar xz-utils unzip procps \
    || die "could not install the base packages"
fi
ok "curl ca-certificates jq tar xz-utils unzip procps"

for url in "$OPENCODE_INSTALL_URL" "$UV_INSTALL_URL"; do
  curl -fsS --connect-timeout 10 --max-time 30 -o /dev/null "$url" \
    || die "cannot reach $url - check DNS/egress (proxy?) on this host"
done
ok "installer endpoints reachable"

# ---------------------------------------------------------------------------
# OpenCode v2 CLI
# ---------------------------------------------------------------------------
step "OpenCode v2 CLI"
curl -fsSL "$OPENCODE_INSTALL_URL" | bash -s -- --no-modify-path
[ -x "$HOME/.opencode/bin/opencode" ] \
  || die "installer did not produce $HOME/.opencode/bin/opencode"
ln -sfn "$HOME/.opencode/bin/opencode" /usr/local/bin/opencode
if [ -x "$HOME/.opencode/bin/opencode2" ]; then
  ln -sfn "$HOME/.opencode/bin/opencode2" /usr/local/bin/opencode2
fi
ok "$(opencode --version 2>&1 | head -1) at /usr/local/bin/opencode"

# ---------------------------------------------------------------------------
# uv + Python 3.13
# ---------------------------------------------------------------------------
step "uv and Python $MCP_PYTHON"
if have uv; then
  ok "uv already present ($(uv --version 2>/dev/null | head -1))"
else
  curl -LsSf "$UV_INSTALL_URL" | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
  ok "uv $(uv --version 2>/dev/null | head -1) at /usr/local/bin/uv"
fi
have uv || die "uv not found after install"
uv python install "$MCP_PYTHON" >/dev/null
ok "Python $MCP_PYTHON ready for uv"

# ---------------------------------------------------------------------------
# UniFi Network MCP
# ---------------------------------------------------------------------------
step "$MCP_PACKAGE $MCP_VERSION"
install -d -m 0755 -o root -g root "$MCP_TOOL_DIR"
UV_TOOL_DIR="$MCP_TOOL_DIR" UV_TOOL_BIN_DIR=/usr/local/bin \
  uv tool install --force --python "$MCP_PYTHON" "${MCP_PACKAGE}==${MCP_VERSION}" >/dev/null
[ -x "$MCP_BIN" ] || die "uv tool install finished but $MCP_BIN is missing"
ok "$MCP_BIN (venv: $MCP_TOOL_DIR)"

# ---------------------------------------------------------------------------
# credentials
# ---------------------------------------------------------------------------
step "UniFi credentials"
info "Use a local UniFi OS admin (not Ubiquiti SSO) with 2FA switched off."

prompt() { # prompt <var-name> <label> <default>
  local var=$1 label=$2 def=${3:-} answer current
  current="${!var}"
  [ -n "$current" ] && return 0
  if [ "$ASSUME_YES" -eq 1 ] || ! have_tty; then
    [ -n "$def" ] || die "$label is required in non-interactive mode (see --help)"
    printf -v "$var" '%s' "$def"
    return 0
  fi
  if [ -n "$def" ]; then
    read -r -p "    $label [$def]: " answer
    printf -v "$var" '%s' "${answer:-$def}"
  else
    read -r -p "    $label: " answer
    [ -n "$answer" ] || die "$label cannot be empty"
    printf -v "$var" '%s' "$answer"
  fi
}

# reuse an existing file unless flags or environment override it
load_env_file

prompt UDM_HOST "UniFi console IP or hostname" "192.168.10.1"
prompt UDM_SITE "UniFi site name" "default"
prompt UDM_USER "Local admin username" "opencode"

UDM_HOST="${UDM_HOST#http://}"; UDM_HOST="${UDM_HOST#https://}"; UDM_HOST="${UDM_HOST%/}"
case "$UDM_HOST" in
  *" "*|*/*) die "host must be a bare IP or hostname, got: $UDM_HOST" ;;
esac

if [ -z "$UDM_PASS" ]; then
  if [ "$ASSUME_YES" -eq 1 ] || ! have_tty; then
    die "UNIFI_PASSWORD must be set with --yes, or an existing $ENV_FILE must be present"
  fi
  read -r -s -p "    Password for $UDM_USER: " UDM_PASS; echo
  [ -n "$UDM_PASS" ] || die "password cannot be empty"
  read -r -s -p "    Repeat password: " pass2; echo
  [ "$UDM_PASS" = "$pass2" ] || die "passwords do not match"
  unset pass2
fi

case "$UDM_PASS" in
  *$'\n'*|*$'\r'*) die "password contains a newline and cannot be stored in the credentials file" ;;
esac
ok "console https://$UDM_HOST, site '$UDM_SITE', account '$UDM_USER'"

step "Writing $ENV_FILE"
mkdir -p "$ENV_DIR"; chmod 700 "$ENV_DIR"
if [ -f "$ENV_FILE" ]; then
  backup="$ENV_FILE.bak-$(date +%Y%m%d%H%M%S)"
  cp -p "$ENV_FILE" "$backup"; chmod 600 "$backup"
  ok "previous credentials kept as $backup"
fi
(
  umask 077
  {
    printf '# UniFi Network credentials for the unifi-network MCP server.\n'
    printf '# Read by the MCP via UNIFI_SETTINGS_FILE; never sourced by a shell.\n'
    printf '# Keep 0600 root:root - it holds the local admin password in clear text.\n'
    printf 'UNIFI_HOST=%s\n'     "$(dotenv_quote "$UDM_HOST")"
    printf 'UNIFI_PORT="443"\n'
    printf 'UNIFI_USERNAME=%s\n' "$(dotenv_quote "$UDM_USER")"
    printf 'UNIFI_PASSWORD=%s\n' "$(dotenv_quote "$UDM_PASS")"
    printf 'UNIFI_SITE=%s\n'     "$(dotenv_quote "$UDM_SITE")"
  } > "$ENV_FILE"
)
chown root:root "$ENV_FILE"; chmod 600 "$ENV_FILE"
ok "$ENV_FILE ($(stat -c '%a %U:%G' "$ENV_FILE"))"

# ---------------------------------------------------------------------------
# OpenCode configuration
# ---------------------------------------------------------------------------
step "OpenCode configuration"
mkdir -p "$CONF_DIR"

if [ ! -e "$CONF_FILE" ]; then
  (
    umask 077
    cat > "$CONF_FILE" <<JSONC
{
  "\$schema": "https://opencode.ai/config.json",
  // UniFi console at https://$UDM_HOST (site '$UDM_SITE').
  // Lazy registration: about six meta tools up front, the rest load on demand.
  // UNIFI_READ_ONLY=false is what enables create/update/delete tools.
  // Credentials live in $ENV_FILE (0600), never in this file.
  "mcp": {
    "servers": {
      "unifi-network": {
        "type": "local",
        "command": ["/usr/local/bin/unifi-network-mcp"],
        "environment": {
          "UNIFI_SETTINGS_FILE": "$ENV_FILE",
          "UNIFI_READ_ONLY": "false",
          "UNIFI_DEFER_CONTROLLER_INIT": "true"
        }
      }
    }
  }
}
JSONC
  )
  ok "wrote $CONF_FILE"
elif grep -q '"unifi-network"' "$CONF_FILE"; then
  ok "unifi-network already configured in $CONF_FILE"
else
  cp -p "$CONF_FILE" "$CONF_FILE.bak-$(date +%Y%m%d%H%M%S)"
  opencode mcp add unifi-network --global \
    --env "UNIFI_SETTINGS_FILE=$ENV_FILE" \
    --env "UNIFI_READ_ONLY=false" \
    --env "UNIFI_DEFER_CONTROLLER_INIT=true" \
    -- "$MCP_BIN"
  ok "merged unifi-network into $CONF_FILE (backup kept)"
fi

if grep -q "SCOPE: UniFi network administration only" "$AGENTS_FILE" 2>/dev/null; then
  ok "$AGENTS_FILE already scoped"
else
  if [ -f "$AGENTS_FILE" ]; then
    cp -p "$AGENTS_FILE" "$AGENTS_FILE.bak-$(date +%Y%m%d%H%M%S)"
    ok "existing AGENTS.md kept as a backup"
  fi
  cat >> "$AGENTS_FILE" <<MD
# SCOPE: UniFi network administration only

This host exists for one job: administer the UniFi network behind
https://$UDM_HOST (site: $UDM_SITE) through the \`unifi-network\` MCP server.
Do not install other services here and do not use this box to manage anything
else. There are no other MCP servers and no other duties.

## How to work

- Read before you write. Inspect the current state (networks, zones, firewall
  policies, WLANs, clients) before creating or changing anything, and say what
  you found.
- One change at a time: state the intended change, make it, then read the object
  back and confirm the resulting state. Never claim a change succeeded without
  re-reading it.
- Follow the existing naming scheme; do not rename or reorganise unrelated
  networks or rules.
- Report API errors verbatim. Do not stack workarounds on a live network.

## Hard limits

- Never delete a network, zone, firewall policy, WLAN or client group without
  explicit confirmation in the current conversation.
- Never touch WAN/Internet settings, admin accounts, SSO, backups, firmware or
  console settings unless asked in that same conversation.
- Never print, echo or copy the contents of $ENV_FILE into a prompt, commit or
  chat message.
- Credentials are local-admin only: do not create API keys or new admins.
MD
  chmod 644 "$AGENTS_FILE"
  ok "$AGENTS_FILE"
fi

# ---------------------------------------------------------------------------
# validate and verify
# ---------------------------------------------------------------------------
if [ "$SKIP_VALIDATE" -eq 0 ]; then
  step "Console validation"
  validate_console
else
  warn "console validation skipped (--skip-validate)"
fi

step "MCP end-to-end check"
VERIFY_OK=0
verify_mcp && VERIFY_OK=1

if [ "$WEB" -eq 1 ]; then
  setup_web
fi

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------
step "Done"
printf '    %-20s %s\n' "opencode"        "$(opencode --version 2>&1 | head -1)  (/usr/local/bin/opencode)"
printf '    %-20s %s\n' "MCP server"      "$MCP_BIN ($MCP_PACKAGE $MCP_VERSION)"
printf '    %-20s %s\n' "MCP venv"        "$MCP_TOOL_DIR"
printf '    %-20s %s\n' "credentials"     "$ENV_FILE ($(stat -c '%a %U:%G' "$ENV_FILE" 2>/dev/null || echo missing))"
printf '    %-20s %s\n' "opencode config" "$CONF_FILE"
printf '    %-20s %s\n' "agent scope"     "$AGENTS_FILE"
printf '    %-20s %s\n' "console"         "https://$UDM_HOST ($NET_HOST, Network $NETWORK_VERSION, site $UDM_SITE)"
printf '    %-20s %s\n' "firewall API"    "$FIREWALL_API"
printf '    %-20s %s\n' "MCP live read"   "$([ "$VERIFY_OK" -eq 1 ] && echo passed || echo FAILED)"

if [ "$WEB" -eq 1 ]; then
  printf '    %-20s %s\n' "web UI"         "http://$WEB_BIND:$WEB_PORT (opencode-web.service)"
  if [ "$WEB_BIND" = "127.0.0.1" ]; then
    printf '    %-20s %s\n' "web via SSH"    "ssh -L $WEB_PORT:127.0.0.1:$WEB_PORT root@$(hostname 2>/dev/null || echo server)"
  fi
  printf '    %-20s %s\n' "web password"   "$WEB_ENV (0600)"
fi

cat <<EOF

${C_BOLD}Next steps${C_RESET}
  1. Authenticate a model (interactive, once):
       opencode auth login            # or /connect inside the TUI
  2. Start working over SSH:
       cd ~ && opencode
     Suggested first prompt:
       "List my UniFi networks, then show the firewall zones and policies."
  3. Re-check this host at any time, changing nothing:
       bash $(basename "$0") --verify-only

${C_BOLD}Notes${C_RESET}
  - Keep the console account a local admin with 2FA off: the MCP logs in with
    username + password only, so enabling 2FA breaks every call.
  - Only root can read $ENV_FILE.
  - Re-running the installer upgrades OpenCode/uv/MCP and keeps backups of the
    config and credentials files it replaces.
  - The MCP runs on stdio on this host and reaches the console over HTTPS
    without certificate verification.
EOF

if [ "$WEB" -eq 1 ]; then
  cat <<EOF

${C_BOLD}Web UI${C_RESET}
  - Browser:  http://$WEB_BIND:$WEB_PORT
    $( [ "$WEB_BIND" = "127.0.0.1" ] && echo "From your workstation: ssh -L $WEB_PORT:127.0.0.1:$WEB_PORT root@$(hostname 2>/dev/null || echo server)" )
  - Password: sed -n 's/^OPENCODE_PASSWORD=//p' $WEB_ENV
  - Logs:     journalctl -u opencode-web.service -f
  - A login link that skips typing the password: opencode pair
EOF
fi

[ "$VERIFY_OK" -eq 1 ] || exit 2
