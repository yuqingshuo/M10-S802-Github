#!/usr/bin/env bash
# =============================================================================
# 06-healthcheck.sh
# Lightweight health report for the M10 (S802) Linux server.
#
# Usage:
#   sudo bash 06-healthcheck.sh          # human readable
#   sudo bash 06-healthcheck.sh --json   # machine readable (one JSON object)
#
# Exit codes: 0 healthy, 1 warnings, 2 critical (service down, rootfs full, ...)
# =============================================================================

set -uo pipefail

JSON=0
if [ "${1:-}" = "--json" ]; then JSON=1; fi

WARN=0
CRIT=0
declare -a NOTES=()

add_warn() { WARN=$((WARN + 1)); NOTES+=("WARN: $1"); }
add_crit() { CRIT=$((CRIT + 1)); NOTES+=("CRIT: $1"); }
have() { command -v "$1" >/dev/null 2>&1; }

# --- basic facts -------------------------------------------------------------
HOST="$(hostname 2>/dev/null || echo unknown)"
NOW="$(date -Is 2>/dev/null || date)"
KERNEL="$(uname -r 2>/dev/null || echo unknown)"
ARCH="$(uname -m 2>/dev/null || echo unknown)"
UPTIME_STR="$(uptime 2>/dev/null | sed 's/^ *//' || echo unknown)"
LOAD1="$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0)"

OS_NAME="unknown"
[ -f /etc/os-release ] && OS_NAME="$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"

# --- memory ------------------------------------------------------------------
MEM_TOTAL=0; MEM_AVAIL=0; MEM_USED=0; SWAP_TOTAL=0; SWAP_FREE=0
if [ -r /proc/meminfo ]; then
    MEM_TOTAL="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
    MEM_AVAIL="$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)"
    if [ -z "$MEM_AVAIL" ] || [ "$MEM_AVAIL" = "0" ]; then
        MEM_AVAIL="$(awk '/^MemFree:/ {f=$2} /^Buffers:/ {b=$2} /^Cached:/ {c=$2} END {print int((f+b+c)/1024)}' /proc/meminfo)"
    fi
    MEM_USED=$((MEM_TOTAL - MEM_AVAIL))
    SWAP_TOTAL="$(awk '/^SwapTotal:/ {print int($2/1024)}' /proc/meminfo)"
    SWAP_FREE="$(awk '/^SwapFree:/ {print int($2/1024)}' /proc/meminfo)"
fi
MEM_PCT=0
if [ "$MEM_TOTAL" -gt 0 ]; then MEM_PCT=$((MEM_USED * 100 / MEM_TOTAL)); fi
if [ "$MEM_PCT" -ge 95 ]; then add_crit "memory usage ${MEM_PCT}%"; elif [ "$MEM_PCT" -ge 85 ]; then add_warn "memory usage ${MEM_PCT}%"; fi

# --- disk --------------------------------------------------------------------
ROOT_USE="unknown"; ROOT_AVAIL="unknown"; ROOT_PCT=0
if have df; then
    ROOT_USE="$(df -h / 2>/dev/null | awk 'NR==2 {print $5}')"
    ROOT_AVAIL="$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')"
    ROOT_PCT="$(df -P / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')"
    [ -z "$ROOT_PCT" ] && ROOT_PCT=0
    if [ "$ROOT_PCT" -ge 95 ]; then add_crit "root filesystem ${ROOT_PCT}% full"
    elif [ "$ROOT_PCT" -ge 85 ]; then add_warn "root filesystem ${ROOT_PCT}% full"; fi
fi

# --- root device / clock -----------------------------------------------------
ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null | head -n 1 || true)"
[ -z "$ROOT_SRC" ] && ROOT_SRC="$(awk '$2 == "/" {print $1; exit}' /proc/mounts 2>/dev/null || true)"
ROOT_SRC="${ROOT_SRC%%\[*}"
case "$ROOT_SRC" in
    /dev/mmcblk*) add_warn "root filesystem is on eMMC ($ROOT_SRC) - Linux is supposed to run from the USB drive" ;;
esac
YEAR="$(date +%Y 2>/dev/null || echo 0)"
case "$YEAR" in
    ''|*[!0-9]*) : ;;
    *) if [ "$YEAR" -ge 2000 ] && [ "$YEAR" -lt 2024 ]; then add_warn "system clock looks wrong (year $YEAR) - NTP/timesync not working, TLS may fail"; fi ;;
esac

# --- temperature -------------------------------------------------------------
TEMP_C=""
for z in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "$z" ] || continue
    raw="$(cat "$z" 2>/dev/null || true)"
    case "$raw" in
        ''|*[!0-9]*) continue ;;
    esac
    if [ "$raw" -gt 1000 ]; then t=$((raw / 1000)); else t="$raw"; fi
    if [ -z "$TEMP_C" ] || [ "$t" -gt "$TEMP_C" ]; then TEMP_C="$t"; fi
done
if [ -n "$TEMP_C" ]; then
    if [ "$TEMP_C" -ge 80 ]; then add_crit "CPU temperature ${TEMP_C} C"
    elif [ "$TEMP_C" -ge 70 ]; then add_warn "CPU temperature ${TEMP_C} C"; fi
fi

# --- network -----------------------------------------------------------------
IP4="$( (ip -4 addr show scope global 2>/dev/null || ifconfig 2>/dev/null) | grep -oE 'inet (addr:)?[0-9.]+' | head -n 1 | awk '{print $NF}' | sed 's/addr://')"
GW="$(ip route 2>/dev/null | awk '/default/ {print $3; exit}')"
[ -z "$GW" ] && GW="$(route -n 2>/dev/null | awk '$1=="0.0.0.0" {print $2; exit}')"
PING_OK=0
if ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then PING_OK=1; fi
if [ "$PING_OK" = "0" ]; then add_warn "no outbound ICMP to 1.1.1.1"; fi
DNS_OK=0
if getent hosts one.one.one.one >/dev/null 2>&1; then DNS_OK=1; fi
if [ "$DNS_OK" = "0" ]; then add_warn "DNS resolution failed for one.one.one.one"; fi

# --- services ----------------------------------------------------------------
SVC_CLOUDFLARED="$(systemctl is-active cloudflared 2>/dev/null || true)"
SVC_NGINX="$(systemctl is-active nginx 2>/dev/null || true)"
SVC_SSH="$(systemctl is-active ssh 2>/dev/null || systemctl is-active sshd 2>/dev/null || true)"
[ -z "$SVC_CLOUDFLARED" ] && SVC_CLOUDFLARED="not-found"
[ -z "$SVC_NGINX" ] && SVC_NGINX="not-found"
[ -z "$SVC_SSH" ] && SVC_SSH="not-found"

if [ "$SVC_CLOUDFLARED" = "active" ]; then :; else add_crit "cloudflared is not active ($SVC_CLOUDFLARED)"; fi
if [ "$SVC_NGINX" = "active" ] || [ "$SVC_NGINX" = "not-found" ]; then :; else add_warn "nginx is not active ($SVC_NGINX)"; fi
if [ "$SVC_SSH" = "active" ] || [ "$SVC_SSH" = "not-found" ]; then :; else add_crit "SSH service is not active"; fi

FAILED_UNITS="$(systemctl --failed --no-legend --no-pager 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
if [ -n "${FAILED_UNITS// /}" ]; then add_warn "failed systemd units: $FAILED_UNITS"; fi

CF_VER="$(cloudflared --version 2>/dev/null | head -n 1 || echo not-installed)"

# --- listening ports ---------------------------------------------------------
if have ss; then
    PORTS="$(ss -lntu 2>/dev/null | awk 'NR>1 {print $1 "/" $5}' | sort -u | tr '\n' ' ')"
elif have netstat; then
    PORTS="$(netstat -lntu 2>/dev/null | awk 'NR>2 {print $1 "/" $4}' | sort -u | tr '\n' ' ')"
else
    PORTS="unknown"
fi

# --- storage errors ----------------------------------------------------------
MMC_ERR="$(dmesg 2>/dev/null | grep -iE 'mmc[0-9]?.*(error|timeout|I/O|crc)|usb-storage.*(error|reset|timeout)|sd [0-9].*(error|timeout|I/O)' | tail -n 3 | tr '\n' ';' || true)"
if [ -n "$MMC_ERR" ]; then add_warn "recent MMC/USB storage errors in dmesg"; fi

# --- recent boot errors ------------------------------------------------------
BOOT_ERR="$(journalctl -p err -b -n 5 --no-pager 2>/dev/null | tail -n 5 || true)"

# --- output ------------------------------------------------------------------
if [ "$JSON" = "1" ]; then
    esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' ' '; }
    printf '{'
    printf '"time":"%s",' "$(esc "$NOW")"
    printf '"hostname":"%s",' "$(esc "$HOST")"
    printf '"os":"%s",' "$(esc "$OS_NAME")"
    printf '"kernel":"%s",' "$(esc "$KERNEL")"
    printf '"arch":"%s",' "$(esc "$ARCH")"
    printf '"load1":%s,' "${LOAD1:-0}"
    printf '"mem_total_mb":%s,"mem_used_mb":%s,"mem_pct":%s,' "$MEM_TOTAL" "$MEM_USED" "$MEM_PCT"
    printf '"swap_total_mb":%s,' "$SWAP_TOTAL"
    printf '"root_use":"%s","root_pct":%s,"root_source":"%s",' "$(esc "$ROOT_USE")" "${ROOT_PCT:-0}" "$(esc "$ROOT_SRC")"
    printf '"temp_c":"%s",' "$(esc "${TEMP_C:-}")"
    printf '"ip4":"%s","gateway":"%s","ping_ok":%s,"dns_ok":%s,' "$(esc "$IP4")" "$(esc "$GW")" "$PING_OK" "$DNS_OK"
    printf '"services":{"cloudflared":"%s","nginx":"%s","ssh":"%s"},' "$SVC_CLOUDFLARED" "$SVC_NGINX" "$SVC_SSH"
    printf '"cloudflared_version":"%s",' "$(esc "$CF_VER")"
    printf '"ports":"%s",' "$(esc "$PORTS")"
    printf '"warnings":%s,"criticals":%s,' "$WARN" "$CRIT"
    printf '"notes":['
    first=1
    if [ "${#NOTES[@]}" -gt 0 ]; then
        for n in "${NOTES[@]}"; do
            [ -z "$n" ] && continue
            if [ "$first" = "1" ]; then first=0; else printf ','; fi
            printf '"%s"' "$(esc "$n")"
        done
    fi
    printf ']}\n'
else
    echo "================ M10 health check ================"
    echo "Time      : $NOW"
    echo "Host      : $HOST | $OS_NAME"
    echo "Kernel    : $KERNEL ($ARCH)"
    echo "Uptime    : $UPTIME_STR"
    echo "Load      : $LOAD1"
    echo ""
    echo "Memory    : ${MEM_USED} / ${MEM_TOTAL} MB used (${MEM_PCT}%)"
    echo "Swap      : ${SWAP_FREE} MB free of ${SWAP_TOTAL} MB"
    echo "Root fs   : ${ROOT_USE} used, ${ROOT_AVAIL} free (${ROOT_PCT}%) on ${ROOT_SRC:-unknown}"
    echo "Temp      : ${TEMP_C:-n/a} C"
    echo ""
    echo "IPv4      : ${IP4:-none} | gateway: ${GW:-none}"
    echo "Outbound  : ping=$PING_OK dns=$DNS_OK"
    echo ""
    echo "Services  : cloudflared=$SVC_CLOUDFLARED nginx=$SVC_NGINX ssh=$SVC_SSH"
    echo "cloudflared: $CF_VER"
    echo "Failed units: ${FAILED_UNITS:-none}"
    echo "Ports     : ${PORTS:-none}"
    echo ""
    if [ -n "$MMC_ERR" ]; then echo "MMC errors: $MMC_ERR"; fi
    if [ -n "$BOOT_ERR" ]; then echo "--- recent boot errors ---"; echo "$BOOT_ERR"; fi
    echo ""
    if [ "${#NOTES[@]}" -eq 0 ]; then
        echo "RESULT: HEALTHY"
    else
        echo "--- notes ---"
        for n in "${NOTES[@]}"; do echo "  $n"; done
        echo ""
        if [ "$CRIT" -gt 0 ]; then echo "RESULT: CRITICAL ($CRIT critical, $WARN warnings)"; else echo "RESULT: WARNING ($WARN warnings)"; fi
    fi
    echo "================================================="
fi

if [ "$CRIT" -gt 0 ]; then exit 2; fi
if [ "$WARN" -gt 0 ]; then exit 1; fi
exit 0
