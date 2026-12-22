#!/usr/bin/env bash
# =============================================================================
# 05-cloudflared-setup.sh
# Install and configure Cloudflare Tunnel (cloudflared) on the M10 running
# Debian/Ubuntu armhf (32-bit ARM).
#
# Modes:
#   --token TOKEN        Dashboard-managed (remote) tunnel token, starts with eyJ
#   --token-file FILE    Read the token from a file (recommended; avoids shell history)
#   --config FILE        Locally-managed tunnel config.yml (tunnel UUID + credentials)
#   --quick PORT         Temporary trycloudflare.com URL for a local port (foreground)
#   --status             Show service state and recent logs
#   --uninstall          Remove the cloudflared service and its configuration
#
# Options:
#   --protocol auto|http2|quic   Transport protocol (default: http2)
#   --reinstall                  Reinstall even if cloudflared already exists
#
# Environment:
#   CLOUDFLARED_VERSION   Pin a GitHub release version (fallback installer)
#   CLOUDFLARED_URL       Override the binary download URL
#
# Install strategy:
#   1) Cloudflare apt repository (supports armhf, auto-updates)
#   2) Fallback: official GitHub release binary -> /usr/local/bin/cloudflared
#
# Notes:
#   * QUIC (UDP 7844) is often throttled by Chinese ISPs; http2 (TCP 443) is the
#     safer default. Change with --protocol.
#   * The token is a secret. Do not paste it into chats or commit it to git.
# =============================================================================

set -uo pipefail

TOKEN=""
TOKEN_FILE=""
CONFIG_FILE=""
QUICK_PORT=""
PROTOCOL="http2"
MODE=""
REINSTALL=0

while [ $# -gt 0 ]; do
    case "$1" in
        --token)       TOKEN="${2:-}"; MODE="token"; shift 2 ;;
        --token-file)  TOKEN_FILE="${2:-}"; MODE="token"; shift 2 ;;
        --config)      CONFIG_FILE="${2:-}"; MODE="config"; shift 2 ;;
        --quick)       QUICK_PORT="${2:-8080}"; MODE="quick"; shift 2 ;;
        --protocol)    PROTOCOL="${2:-http2}"; shift 2 ;;
        --status)      MODE="status"; shift ;;
        --uninstall)   MODE="uninstall"; shift ;;
        --reinstall)   REINSTALL=1; shift ;;
        -h|--help)     sed -n '2,38p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1 (try --help)"; exit 1 ;;
    esac
done

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: run as root (sudo bash $0 ...)."
    exit 1
fi

have() { command -v "$1" >/dev/null 2>&1; }
warn() { echo "[WARN] $*"; }
info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }

if ! have systemctl; then
    echo "ERROR: systemd not found. This script expects a systemd-based image."
    exit 1
fi

# --- architecture ------------------------------------------------------------
DEB_ARCH="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
MACHINE="$(uname -m)"
case "$DEB_ARCH" in
    armhf|armel|arm) ASSET="cloudflared-linux-armhf" ;;
    arm64)           ASSET="cloudflared-linux-arm64" ;;
    amd64)           ASSET="cloudflared-linux-amd64" ;;
    i386)            ASSET="cloudflared-linux-386" ;;
    *)
        case "$MACHINE" in
            armv7l|armv6l|armv8l) ASSET="cloudflared-linux-armhf" ;;
            aarch64)              ASSET="cloudflared-linux-arm64" ;;
            x86_64)               ASSET="cloudflared-linux-amd64" ;;
            *) echo "ERROR: unsupported architecture ($DEB_ARCH / $MACHINE)"; exit 1 ;;
        esac
        ;;
esac

CF_BIN="$(command -v cloudflared 2>/dev/null || true)"

# --- uninstall ---------------------------------------------------------------
if [ "$MODE" = "uninstall" ]; then
    info "Removing cloudflared service"
    if [ -n "$CF_BIN" ]; then
        "$CF_BIN" service uninstall >/dev/null 2>&1 || true
    fi
    systemctl disable --now cloudflared >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/cloudflared.service
    rm -rf /etc/systemd/system/cloudflared.service.d
    rm -rf /etc/cloudflared
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [ "$CF_BIN" = "/usr/local/bin/cloudflared" ]; then
        rm -f /usr/local/bin/cloudflared
    fi
    ok "Removed. The apt package (if installed) was left in place: apt-get remove cloudflared"
    exit 0
fi

# --- status ------------------------------------------------------------------
if [ "$MODE" = "status" ]; then
    echo "=== cloudflared status ==="
    if [ -n "$CF_BIN" ]; then
        echo "binary : $CF_BIN"
        "$CF_BIN" --version 2>/dev/null || true
    else
        echo "binary : NOT INSTALLED"
    fi
    echo ""
    echo "service: $(systemctl is-active cloudflared 2>/dev/null || true) / enabled: $(systemctl is-enabled cloudflared 2>/dev/null || true)"
    echo ""
    echo "--- systemctl status ---"
    systemctl status cloudflared --no-pager -l 2>/dev/null | head -n 25 || true
    echo ""
    echo "--- last 30 log lines ---"
    journalctl -u cloudflared -n 30 --no-pager 2>/dev/null || true
    echo ""
    echo "--- config files ---"
    ls -l /etc/cloudflared 2>/dev/null || echo "(no /etc/cloudflared)"
    ls -l /etc/systemd/system/cloudflared.service.d 2>/dev/null || true
    exit 0
fi

# --- quick temporary tunnel --------------------------------------------------
if [ "$MODE" = "quick" ]; then
    if [ -z "$CF_BIN" ]; then
        echo "ERROR: cloudflared is not installed. Run without --quick first to install it."
        exit 1
    fi
    echo "Starting a temporary tunnel to http://127.0.0.1:${QUICK_PORT}"
    echo "Look for the https://<random>.trycloudflare.com URL below. Ctrl+C to stop."
    exec "$CF_BIN" tunnel --no-autoupdate --protocol "$PROTOCOL" --url "http://127.0.0.1:${QUICK_PORT}"
fi

# --- install -----------------------------------------------------------------
install_via_apt() {
    info "Trying Cloudflare apt repository (supports armhf)..."
    if ! have curl; then
        warn "curl is not installed"
        return 1
    fi
    mkdir -p /usr/share/keyrings
    if ! curl -fsSL --retry 3 --connect-timeout 15 https://pkg.cloudflare.com/cloudflare-main.gpg \
            -o /usr/share/keyrings/cloudflare-main.gpg; then
        warn "Could not download the Cloudflare signing key"
        return 1
    fi
    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' \
        > /etc/apt/sources.list.d/cloudflared.list
    if ! apt-get update -o Acquire::Check-Valid-Until=false -o Acquire::Retries=3 -o Acquire::http::Timeout=20 >/dev/null 2>&1; then
        warn "apt-get update failed after adding the Cloudflare repo"
        # Do not leave a broken repo behind: it would break every future apt update.
        rm -f /etc/apt/sources.list.d/cloudflared.list
        return 1
    fi
    if ! apt-get install -y --no-install-recommends cloudflared >/dev/null 2>&1; then
        warn "apt-get install cloudflared failed"
        return 1
    fi
    return 0
}

install_via_binary() {
    local ver="${CLOUDFLARED_VERSION:-2026.12.2}"
    local url="${CLOUDFLARED_URL:-https://github.com/cloudflare/cloudflared/releases/download/${ver}/${ASSET}}"
    info "Falling back to GitHub release binary: $url"
    if ! have curl; then
        echo "ERROR: curl is required to download cloudflared."
        return 1
    fi
    mkdir -p /usr/local/bin
    if ! curl -fL --retry 3 --connect-timeout 15 -o /usr/local/bin/cloudflared "$url"; then
        echo "ERROR: download failed. If GitHub is unreachable, download the file on another machine"
        echo "       (${ASSET}, version ${ver}) and copy it to /usr/local/bin/cloudflared, then chmod 755."
        return 1
    fi
    chmod 755 /usr/local/bin/cloudflared
    if ! /usr/local/bin/cloudflared --version >/dev/null 2>&1; then
        echo "ERROR: downloaded binary does not run on this system (wrong arch or too old kernel/glibc)."
        return 1
    fi
    return 0
}

if [ -z "$CF_BIN" ] || [ "$REINSTALL" = "1" ]; then
    if [ "$REINSTALL" = "1" ] && [ -n "$CF_BIN" ]; then
        info "Reinstall requested (existing: $CF_BIN)"
    fi
    if ! install_via_apt; then
        if ! install_via_binary; then
            echo "ERROR: cloudflared installation failed."
            exit 1
        fi
    fi
    CF_BIN="$(command -v cloudflared 2>/dev/null || true)"
    if [ -z "$CF_BIN" ]; then
        echo "ERROR: cloudflared still not found in PATH after install."
        exit 1
    fi
fi
ok "cloudflared: $CF_BIN ($("$CF_BIN" --version 2>/dev/null | head -n 1))"

# --- protocol drop-in --------------------------------------------------------
apply_protocol() {
    case "$PROTOCOL" in
        auto|http2|quic) ;;
        *) echo "ERROR: --protocol must be auto, http2 or quic"; exit 1 ;;
    esac
    mkdir -p /etc/systemd/system/cloudflared.service.d
    cat > /etc/systemd/system/cloudflared.service.d/10-m10-transport.conf <<EOF
# Managed by M10 05-cloudflared-setup.sh
[Service]
Environment="TUNNEL_TRANSPORT_PROTOCOL=${PROTOCOL}"
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    ok "Transport protocol set to: $PROTOCOL"
}

wait_and_report() {
    local i state
    for i in 1 2 3 4 5 6 7 8 9 10; do
        state="$(systemctl is-active cloudflared 2>/dev/null || true)"
        if [ "$state" = "active" ]; then break; fi
        sleep 2
    done
    state="$(systemctl is-active cloudflared 2>/dev/null || true)"
    echo ""
    echo "Service state: ${state:-unknown}"
    if [ "$state" = "active" ]; then
        ok "cloudflared is running"
    else
        warn "cloudflared is not active - inspect the log below"
    fi
    echo ""
    echo "--- last 20 log lines ---"
    journalctl -u cloudflared -n 20 --no-pager 2>/dev/null || true
    echo ""
    echo "Next: check the tunnel status in Cloudflare Zero Trust > Networks > Tunnels,"
    echo "      then open your public hostname in a browser."
}

# --- token mode (dashboard-managed tunnel) ----------------------------------
if [ "$MODE" = "token" ]; then
    if [ -n "$TOKEN_FILE" ]; then
        if [ ! -f "$TOKEN_FILE" ]; then
            echo "ERROR: token file not found: $TOKEN_FILE"
            exit 1
        fi
        TOKEN="$(tr -d ' \r\n' < "$TOKEN_FILE")"
    fi
    if [ -z "$TOKEN" ]; then
        echo "ERROR: empty token. Pass --token <TOKEN> or --token-file <FILE>."
        exit 1
    fi
    case "$TOKEN" in
        eyJ*) ;;
        *) echo "ERROR: token does not start with 'eyJ'. Copy the full token from the Cloudflare dashboard (not the tunnel UUID)."; exit 1 ;;
    esac
    if [ "${#TOKEN}" -lt 100 ]; then
        echo "ERROR: token looks too short (${#TOKEN} chars). Copy the full token again."
        exit 1
    fi

    info "Installing token-based service (token ${TOKEN:0:6}...)"
    # Official installer: writes /etc/systemd/system/cloudflared.service and enables it.
    if ! "$CF_BIN" service install "$TOKEN"; then
        echo "ERROR: 'cloudflared service install' failed."
        echo "       Check that systemd is PID 1 and that /etc/systemd/system is writable."
        exit 1
    fi
    systemctl enable cloudflared >/dev/null 2>&1 || true
    apply_protocol
    systemctl restart cloudflared >/dev/null 2>&1 || warn "restart failed"
    wait_and_report
    exit 0
fi

# --- config mode (locally-managed tunnel) -----------------------------------
if [ "$MODE" = "config" ]; then
    if [ -z "$CONFIG_FILE" ] || [ ! -f "$CONFIG_FILE" ]; then
        echo "ERROR: config file not found: ${CONFIG_FILE:-<empty>}"
        exit 1
    fi
    if ! grep -qE '^[[:space:]]*tunnel:[[:space:]]*[0-9a-fA-F-]{36}' "$CONFIG_FILE"; then
        warn "config does not contain a tunnel UUID - make sure 'tunnel:' is set"
    fi
    info "Installing locally-managed tunnel from $CONFIG_FILE"
    mkdir -p /etc/cloudflared
    install -m 0644 "$CONFIG_FILE" /etc/cloudflared/config.yml
    # credentials JSON referenced by the config must be copied manually to /etc/cloudflared/
    id -u cloudflared >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin cloudflared

    # Stop any service created by a previous token install.
    systemctl stop cloudflared >/dev/null 2>&1 || true

    cat > /etc/systemd/system/cloudflared.service <<EOF
[Unit]
Description=Cloudflare Tunnel (M10)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=cloudflared
ExecStart=${CF_BIN} --no-autoupdate --config /etc/cloudflared/config.yml tunnel run
Restart=always
RestartSec=5
TimeoutStartSec=0
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 /etc/cloudflared/config.yml
    apply_protocol
    systemctl enable cloudflared >/dev/null 2>&1 || true
    systemctl restart cloudflared >/dev/null 2>&1 || warn "restart failed"
    wait_and_report
    exit 0
fi

# --- no mode: install only ---------------------------------------------------
echo ""
echo "cloudflared is installed at: $CF_BIN"
echo ""
echo "Next, create a tunnel in Cloudflare Zero Trust > Networks > Tunnels,"
echo "then run one of:"
echo "  sudo bash $0 --token-file /root/cf-token"
echo "  sudo bash $0 --config /etc/cloudflared/config.yml"
echo "  sudo bash $0 --quick 8080      # temporary test URL"
echo ""
echo "Check later with:  sudo bash $0 --status"
