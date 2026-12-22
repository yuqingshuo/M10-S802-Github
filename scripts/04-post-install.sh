#!/usr/bin/env bash
# =============================================================================
# 04-post-install.sh
# First-boot hardening and base setup for Debian/Ubuntu armhf on the
# Tmall MagicBox M10 (Amlogic S802). Run as root on the box after the first
# SSH login.
#
# What it does (idempotent where practical):
#   * sets hostname, timezone, /etc/hosts
#   * backs up and rewrites apt sources to a reachable mirror
#   * optional full upgrade, installs a minimal server package set
#   * enables zram swap (fallback: 256 MB swapfile), sysctl + journald limits
#   * hardens SSH (key-only login when --ssh-key is supplied), configures ufw
#   * disables unneeded services, creates a 'web' service user and /srv/site
#   * optionally installs nginx with a localhost-only site on 127.0.0.1:8080
#
# Usage:
#   sudo bash 04-post-install.sh --hostname m10 --timezone Asia/Shanghai \
#        --ssh-key "ssh-ed25519 AAAA... you@pc" --with-nginx
#
# Options:
#   --hostname NAME      default: m10
#   --timezone TZ        default: Asia/Shanghai
#   --mirror NAME        ustc | tuna | aliyun | official | none   (default ustc)
#   --ssh-key "KEY"      authorized key for root; switches SSH to key-only
#   --with-nginx         install and configure nginx on 127.0.0.1:8080
#   --no-upgrade         skip apt-get upgrade
#   --swap-mb N          swapfile size if zram is unavailable (default 256)
#   --non-interactive    never call passwd (for automation)
#
# Tested target: Debian 9-12 / Ubuntu 16.04-22.04 armhf (old images included).
# =============================================================================

set -uo pipefail

HOSTNAME_NEW="m10"
TIMEZONE="Asia/Shanghai"
MIRROR="ustc"
SSH_KEY=""
WITH_NGINX=0
DO_UPGRADE=1
SWAP_MB=256
NON_INTERACTIVE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --hostname)       HOSTNAME_NEW="${2:-}"; shift 2 ;;
        --timezone)       TIMEZONE="${2:-}"; shift 2 ;;
        --mirror)         MIRROR="${2:-}"; shift 2 ;;
        --ssh-key)        SSH_KEY="${2:-}"; shift 2 ;;
        --with-nginx)     WITH_NGINX=1; shift ;;
        --no-upgrade)     DO_UPGRADE=0; shift ;;
        --swap-mb)        SWAP_MB="${2:-256}"; shift 2 ;;
        --non-interactive) NON_INTERACTIVE=1; shift ;;
        -h|--help)        sed -n '2,40p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1 (try --help)"; exit 1 ;;
    esac
done

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: run this script as root (sudo bash $0 ...)."
    exit 1
fi

LOG="/var/log/m10-post-install.log"
mkdir -p /var/log
exec > >(tee -a "$LOG") 2>&1
echo "=== M10 post-install $(date -Is) ==="

# --- helpers -----------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }
warn() { echo "[WARN] $*"; }
info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }

# --- OS detection ------------------------------------------------------------
if [ ! -f /etc/os-release ]; then
    echo "ERROR: /etc/os-release not found. This script targets Debian/Ubuntu."
    exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_LIKE="${ID_LIKE:-}"
CODENAME="${VERSION_CODENAME:-}"
if [ -z "$CODENAME" ] && have lsb_release; then CODENAME="$(lsb_release -cs 2>/dev/null || true)"; fi
if [ -z "$CODENAME" ] && [ -n "${UBUNTU_CODENAME:-}" ]; then CODENAME="$UBUNTU_CODENAME"; fi
ARCH="$(uname -m)"
MEM_MB="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"

echo "OS: $PRETTY_NAME | codename: $CODENAME | arch: $ARCH | RAM: ${MEM_MB} MB"

IS_DEBIAN=0
IS_UBUNTU=0
case "$OS_ID $OS_LIKE" in
    *debian*) IS_DEBIAN=1 ;;
esac
case "$OS_ID $OS_LIKE" in
    *ubuntu*) IS_UBUNTU=1 ;;
esac
if [ "$IS_DEBIAN" = "0" ] && [ "$IS_UBUNTU" = "0" ]; then
    echo "ERROR: unsupported distribution ($OS_ID). Expected Debian or Ubuntu."
    exit 1
fi

# --- 1. hostname / hosts / timezone -----------------------------------------
info "Setting hostname to $HOSTNAME_NEW"
if have hostnamectl; then
    hostnamectl set-hostname "$HOSTNAME_NEW" 2>/dev/null || echo "$HOSTNAME_NEW" > /etc/hostname
else
    echo "$HOSTNAME_NEW" > /etc/hostname
fi
if ! grep -qE "^127\.0\.1\.1[[:space:]]+$HOSTNAME_NEW" /etc/hosts 2>/dev/null; then
    printf '127.0.1.1\t%s\n' "$HOSTNAME_NEW" >> /etc/hosts
fi

info "Setting timezone to $TIMEZONE"
if [ -f "/usr/share/zoneinfo/$TIMEZONE" ]; then
    if have timedatectl; then
        timedatectl set-timezone "$TIMEZONE" 2>/dev/null || { ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime; echo "$TIMEZONE" > /etc/timezone; }
    else
        ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
        echo "$TIMEZONE" > /etc/timezone
    fi
    ok "Timezone set"
else
    warn "Timezone $TIMEZONE not found, keeping current setting"
fi

# --- 2. apt sources ----------------------------------------------------------
STAMP="$(date +%Y%m%d-%H%M%S)"
MIRROR_BASE=""
case "$MIRROR" in
    ustc)     MIRROR_BASE="https://mirrors.ustc.edu.cn" ;;
    tuna)     MIRROR_BASE="https://mirrors.tuna.tsinghua.edu.cn" ;;
    aliyun)   MIRROR_BASE="https://mirrors.aliyun.com" ;;
    official) MIRROR_BASE="" ;;
    none)     MIRROR_BASE="skip" ;;
    *) echo "Unknown mirror: $MIRROR"; exit 1 ;;
esac

configure_apt() {
    local mirror="$1"
    if [ "$mirror" = "skip" ]; then
        info "Keeping existing apt sources (--mirror none)"
        return 0
    fi

    if [ -f /etc/apt/sources.list ] && [ ! -f "/etc/apt/sources.list.m10.bak.$STAMP" ]; then
        cp -a /etc/apt/sources.list "/etc/apt/sources.list.m10.bak.$STAMP"
    fi

    if [ "$IS_UBUNTU" = "1" ]; then
        local base="http://ports.ubuntu.com/ubuntu-ports"
        if [ "$mirror" != "official" ] && [ -n "$mirror" ]; then
            # Old Ubuntu releases (xenial/bionic) are not kept on most mirrors.
            case "$CODENAME" in
                xenial|bionic|trusty) base="http://ports.ubuntu.com/ubuntu-ports" ;;
                *) base="$mirror/ubuntu-ports" ;;
            esac
        fi
        cat > /etc/apt/sources.list <<EOF
# Managed by m10 04-post-install.sh ($(date -Is))
deb $base $CODENAME main restricted universe multiverse
deb $base $CODENAME-updates main restricted universe multiverse
deb $base $CODENAME-backports main restricted universe multiverse
deb $base $CODENAME-security main restricted universe multiverse
EOF
    else
        local base="http://deb.debian.org/debian"
        local sec="http://deb.debian.org/debian-security"
        local old=0
        if [ "$mirror" != "official" ] && [ -n "$mirror" ]; then
            case "$CODENAME" in
                jessie|stretch|buster)
                    # Long EOL: only the archive still carries these suites.
                    # The archive uses "<codename>/updates" for security, not "<codename>-security".
                    base="http://archive.debian.org/debian"
                    sec="http://archive.debian.org/debian-security"
                    old=1
                    ;;
                *)
                    base="$mirror/debian"
                    sec="$mirror/debian-security"
                    ;;
            esac
        fi
        if [ "$old" = "1" ]; then
            cat > /etc/apt/sources.list <<EOF
# Managed by m10 04-post-install.sh ($(date -Is))
deb $base $CODENAME main contrib non-free
deb $sec $CODENAME/updates main contrib non-free
EOF
        else
            cat > /etc/apt/sources.list <<EOF
# Managed by m10 04-post-install.sh ($(date -Is))
deb $base $CODENAME main contrib non-free
deb $base $CODENAME-updates main contrib non-free
deb $sec $CODENAME-security main contrib non-free
EOF
        fi
    fi

    # Armbian's own repo is usually dead for S802 images - disable it.
    for f in /etc/apt/sources.list.d/armbian.list /etc/apt/sources.list.d/armbian.conf; do
        if [ -f "$f" ]; then
            sed -i 's/^[[:space:]]*deb /#deb /' "$f" 2>/dev/null || true
        fi
    done
}

apt_update() {
    apt-get update -o Acquire::Check-Valid-Until=false -o Acquire::Retries=3 -o Acquire::http::Timeout=20
}

if [ "$MIRROR" != "none" ]; then
    info "Configuring apt mirror: $MIRROR"
    configure_apt "$MIRROR_BASE"
    if ! apt_update; then
        warn "apt-get update failed with mirror '$MIRROR'. Trying official sources."
        configure_apt ""
        if ! apt_update; then
            warn "Official sources also failed. Restoring the original sources.list."
            if [ -f "/etc/apt/sources.list.m10.bak.$STAMP" ]; then
                cp -a "/etc/apt/sources.list.m10.bak.$STAMP" /etc/apt/sources.list
            fi
            apt_update || warn "apt update still failing - check network/DNS before installing packages."
        fi
    fi
else
    apt_update || warn "apt update failed"
fi

# --- 3. upgrade + packages ---------------------------------------------------
export DEBIAN_FRONTEND=noninteractive

if [ "$DO_UPGRADE" = "1" ]; then
    info "Upgrading installed packages (this can take a while on a slow USB drive)..."
    apt-get -y -o Dpkg::Options::="--force-confold" upgrade || warn "apt upgrade reported errors, continuing"
fi

info "Installing base packages"
PKGS="curl ca-certificates gnupg lsb-release htop tmux nano jq ufw git unzip zram-tools nginx-light"
for pkg in $PKGS; do
    if dpkg -s "$pkg" >/dev/null 2>&1; then
        continue
    fi
    if ! apt-get install -y --no-install-recommends "$pkg" >/dev/null 2>&1; then
        warn "Could not install package: $pkg"
    fi
done
ok "Base packages processed"

# --- 4. swap: zram first, swapfile fallback ----------------------------------
info "Configuring swap"
if dpkg -s zram-tools >/dev/null 2>&1 && modprobe zram 2>/dev/null; then
    cat > /etc/default/zramswap <<'EOF'
# M10: keep compression light on a 1 GB RAM / 4-core Cortex-A9 box
ALGO=lz4
PERCENT=50
PRIORITY=100
EOF
    systemctl enable zramswap >/dev/null 2>&1 || true
    systemctl restart zramswap >/dev/null 2>&1 || true
    if [ -e /dev/zram0 ]; then
        ok "zram swap enabled"
    else
        warn "zram-tools installed but /dev/zram0 not present (kernel module missing?)"
    fi
else
    warn "zram unavailable on this kernel"
fi

if [ "$(swapon --show --noheadings 2>/dev/null | wc -l)" -eq 0 ]; then
    info "No swap active - creating ${SWAP_MB} MB swapfile"
    if [ ! -f /swapfile ]; then
        if ! fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null; then
            dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none || warn "swapfile creation failed"
        fi
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || warn "mkswap failed"
    fi
    if ! swapon /swapfile 2>/dev/null; then
        # fallocate on some old kernels/filesystems leaves holes that swapon rejects
        warn "swapon failed on the existing /swapfile - recreating it with dd"
        swapoff /swapfile 2>/dev/null || true
        dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none || warn "swapfile creation failed"
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || warn "mkswap failed"
        swapon /swapfile 2>/dev/null || warn "swapon failed"
    fi
    grep -q '^/swapfile ' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- 5. sysctl / journald / tmpfs -------------------------------------------
info "Applying sysctl and journald limits"
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-m10.conf <<'EOF'
vm.swappiness=20
vm.vfs_cache_pressure=100
vm.dirty_background_ratio=10
vm.dirty_ratio=30
kernel.panic=10
kernel.panic_on_oops=1
EOF
sysctl --system >/dev/null 2>&1 || warn "sysctl --system failed"

if [ -d /etc/systemd ]; then
    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/99-m10-limit.conf <<'EOF'
[Journal]
SystemMaxUse=50M
RuntimeMaxUse=16M
Storage=persistent
EOF
fi

# --- 6. SSH hardening --------------------------------------------------------
info "Hardening SSH"
SSHD_CFG="/etc/ssh/sshd_config"
if [ -f "$SSHD_CFG" ]; then
    [ -f "${SSHD_CFG}.m10.bak" ] || cp -a "$SSHD_CFG" "${SSHD_CFG}.m10.bak"

    if [ -n "$SSH_KEY" ]; then
        mkdir -p /root/.ssh
        chmod 700 /root/.ssh
        touch /root/.ssh/authorized_keys
        chmod 600 /root/.ssh/authorized_keys
        if ! grep -qF "$SSH_KEY" /root/.ssh/authorized_keys; then
            printf '%s\n' "$SSH_KEY" >> /root/.ssh/authorized_keys
        fi
        ok "Root SSH key installed"

        # Key-only login
        set_sshd() {
            local key="$1" val="$2"
            if grep -qE "^[#[:space:]]*${key}[[:space:]]" "$SSHD_CFG"; then
                sed -i -E "s|^[#[:space:]]*${key}[[:space:]].*|${key} ${val}|" "$SSHD_CFG"
            else
                printf '%s %s\n' "$key" "$val" >> "$SSHD_CFG"
            fi
        }
        set_sshd "PermitRootLogin" "prohibit-password"
        set_sshd "PubkeyAuthentication" "yes"
        set_sshd "PasswordAuthentication" "no"
        set_sshd "ChallengeResponseAuthentication" "no"
        set_sshd "UsePAM" "yes"
    else
        warn "No --ssh-key supplied: password login stays enabled. Change the default password and add a key soon."
    fi

    if ! grep -qE '^ClientAliveInterval' "$SSHD_CFG"; then
        printf 'ClientAliveInterval 60\nClientAliveCountMax 3\n' >> "$SSHD_CFG"
    fi

    if have sshd; then
        if sshd -t 2>/dev/null; then
            systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || warn "Could not restart SSH service"
        else
            warn "sshd config test failed - restoring the backup to avoid locking you out"
            if [ -f "${SSHD_CFG}.m10.bak" ]; then
                cp -a "${SSHD_CFG}.m10.bak" "$SSHD_CFG"
            fi
        fi
    fi
else
    warn "/etc/ssh/sshd_config not found - is openssh-server installed?"
fi

# --- 7. firewall -------------------------------------------------------------
info "Configuring ufw (inbound denied except SSH from private LANs)"
if have ufw; then
    ufw default deny incoming >/dev/null 2>&1 || true
    ufw default allow outgoing >/dev/null 2>&1 || true
    for net in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12; do
        ufw allow from "$net" to any port 22 proto tcp >/dev/null 2>&1 || true
    done
    ufw --force enable >/dev/null 2>&1 || warn "ufw enable failed"
    ok "ufw enabled"
else
    warn "ufw not installed - firewall not configured"
fi

# --- 8. disable unneeded services -------------------------------------------
info "Disabling unneeded services"
for svc in bluetooth hciuart ModemManager avahi-daemon snapd cups whoopsie apport; do
    if systemctl list-unit-files 2>/dev/null | grep -q "^${svc}\.service"; then
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
    fi
done

# --- 9. web service user -----------------------------------------------------
info "Creating service user 'web' and /srv/site"
if ! id -u web >/dev/null 2>&1; then
    useradd -m -s /bin/bash web 2>/dev/null || warn "useradd web failed"
    passwd -l web >/dev/null 2>&1 || true
fi
mkdir -p /srv/site
if id -u web >/dev/null 2>&1; then
    chown -R web:web /srv/site
fi

# --- 10. nginx (optional) ----------------------------------------------------
if [ "$WITH_NGINX" = "1" ]; then
    if have nginx; then
        info "Configuring nginx site on 127.0.0.1:8080"
        mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
        cat > /etc/nginx/sites-available/m10-site <<'EOF'
# M10 site: localhost only. Cloudflare Tunnel connects to 127.0.0.1:8080.
server {
    listen 127.0.0.1:8080 default_server;
    listen [::1]:8080 default_server;
    server_name _;

    root /srv/site;
    index index.html;

    server_tokens off;
    client_max_body_size 32m;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location / {
        try_files $uri $uri/ =404;
    }

    access_log /var/log/nginx/m10-site.access.log;
    error_log  /var/log/nginx/m10-site.error.log;
}
EOF
        ln -sf /etc/nginx/sites-available/m10-site /etc/nginx/sites-enabled/m10-site
        rm -f /etc/nginx/sites-enabled/default
        if [ ! -f /srv/site/index.html ]; then
            cat > /srv/site/index.html <<'EOF'
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>M10 is alive</title></head>
<body><h1>M10 / S802 Linux server</h1><p>Served by nginx on 127.0.0.1:8080 via Cloudflare Tunnel.</p></body>
</html>
EOF
            chown web:web /srv/site/index.html 2>/dev/null || true
        fi
        if nginx -t >/dev/null 2>&1; then
            systemctl enable nginx >/dev/null 2>&1 || true
            systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || warn "nginx restart failed"
            ok "nginx configured"
        else
            warn "nginx config test failed - run 'nginx -t' to inspect"
        fi
    else
        warn "nginx not installed - skipping site setup"
    fi
fi

# --- 11. summary -------------------------------------------------------------
IP_ADDR="$(hostname -I 2>/dev/null | awk '{print $1}')"
echo ""
echo "===================== SUMMARY ====================="
echo "Hostname : $HOSTNAME_NEW"
echo "OS       : $PRETTY_NAME ($CODENAME) / $ARCH"
echo "LAN IP   : ${IP_ADDR:-unknown}"
echo "Memory   : ${MEM_MB} MB"
echo "Swap     :"
swapon --show 2>/dev/null || echo "  (none)"
echo "SSH      : $( [ -n "$SSH_KEY" ] && echo 'key-only (root)' || echo 'password enabled - change it now' )"
echo "UFW      : $(ufw status 2>/dev/null | head -n 1 || echo 'n/a')"
echo "nginx    : $(systemctl is-active nginx 2>/dev/null || echo 'not running')"
echo "=================================================="
echo ""
echo "Next steps:"
echo "  1. From your PC:  ssh root@${IP_ADDR:-<box-ip>}"
echo "  2. Set a strong root password if you have not:  passwd"
echo "  3. Install Cloudflare Tunnel:  sudo bash 05-cloudflared-setup.sh --token-file /root/cf-token"
echo "  4. Run health check:           sudo bash 06-healthcheck.sh"
echo "Log: $LOG"
