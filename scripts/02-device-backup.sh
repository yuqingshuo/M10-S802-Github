#!/system/bin/sh
# =============================================================================
# 02-device-backup.sh
# Backup Android partitions on a Tmall MagicBox M10 (Amlogic S802) BEFORE
# attempting to boot Linux. Runs on the box itself (Android 4.4 / YunOS,
# mksh + toolbox compatible) and MUST be run as root.
#
# Usage (from a PC with adb):
#   adb push scripts/02-device-backup.sh /data/local/tmp/
#   adb shell su -c "sh /data/local/tmp/02-device-backup.sh"
#   adb shell su -c "sh /data/local/tmp/02-device-backup.sh /mnt/usbhost0/m10-backup"
#   adb shell su -c "sh /data/local/tmp/02-device-backup.sh /sdcard/m10-backup --all"
#
# Options:
#   <outdir>   Output directory. Default: first writable USB path, else
#              /sdcard/m10-backup.
#   --all      Also back up system + cache (large, ~1 GB).
#   --data     Also back up userdata (very large; FAT32 USB sticks cannot
#              hold a file over 4 GB).
#
# Exit codes: 0 ok, 1 not root / bad usage, 2 no partition table found,
#             3 backup finished with errors.
# =============================================================================

set -u

OUT_ARG=""
BACKUP_ALL=0
BACKUP_DATA=0

for arg in "$@"; do
    case "$arg" in
        --all)  BACKUP_ALL=1 ;;
        --data) BACKUP_DATA=1 ;;
        -h|--help)
            echo "Usage: sh $0 [outdir] [--all] [--data]"
            exit 0
            ;;
        *)
            if [ -z "$OUT_ARG" ]; then OUT_ARG="$arg"; fi
            ;;
    esac
done

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: this script must run as root (adb shell su -c ...)."
    exit 1
fi

# --- choose output directory ------------------------------------------------
OUT="$OUT_ARG"
if [ -z "$OUT" ]; then
    for c in /storage/usbhost0 /storage/usbhost1 /storage/usb0 /mnt/usbhost0 /mnt/usbhost1 /mnt/sda1 /mnt/usb; do
        if [ -d "$c" ] && [ -w "$c" ]; then
            OUT="$c/m10-backup"
            break
        fi
    done
fi
if [ -z "$OUT" ]; then
    OUT="/sdcard/m10-backup"
fi

mkdir -p "$OUT" || { echo "ERROR: cannot create $OUT"; exit 1; }
OUT_ABS="$OUT"

echo "=== M10 partition backup ==="
echo "Output: $OUT_ABS"
echo "Date  : $(date)"
echo ""

# --- find by-name directory -------------------------------------------------
BYNAME=""
for d in /dev/block/platform/*/by-name /dev/block/platform/*/*/by-name /dev/block/by-name; do
    if [ -d "$d" ]; then
        BYNAME="$d"
        break
    fi
done

echo "by-name dir: ${BYNAME:-<not found>}"

# --- record device facts ----------------------------------------------------
INFO="$OUT_ABS/partition-table.txt"
{
    echo "=== date ==="
    date
    echo
    echo "=== getprop (selected) ==="
    getprop 2>/dev/null | grep -E "ro.product|ro.build|ro.board|ro.hardware|ro.boot" 2>/dev/null
    echo
    echo "=== /proc/cmdline ==="
    cat /proc/cmdline 2>/dev/null
    echo
    echo "=== /proc/partitions ==="
    cat /proc/partitions 2>/dev/null
    echo
    echo "=== by-name ==="
    if [ -n "$BYNAME" ]; then
        ls -l "$BYNAME" 2>/dev/null
    else
        echo "by-name directory not found"
    fi
    echo
    echo "=== /dev/block listing ==="
    ls -l /dev/block 2>/dev/null
} > "$INFO" 2>&1

if [ -z "$BYNAME" ]; then
    echo ""
    echo "ERROR: no by-name partition directory found."
    echo "       This Android build may use raw /dev/block/mmcblk0pN devices."
    echo "       Do NOT guess partition names. Check $INFO and back up manually"
    echo "       with dd only after identifying each partition from /proc/partitions."
    exit 2
fi

# --- free space report ------------------------------------------------------
echo ""
echo "Free space at output (1K blocks):"
df -k "$OUT_ABS" 2>/dev/null | tail -n 2

# --- backup list ------------------------------------------------------------
# Core partitions that make it possible to restore boot behaviour.
CORE_LIST="bootloader uboot boot recovery dtb dtbo misc env ubootenv logo bootargs param persist factory tee secure frp"
# Optional, large.
EXTRA_LIST=""

if [ "$BACKUP_ALL" = "1" ]; then
    EXTRA_LIST="$EXTRA_LIST system cache"
fi
if [ "$BACKUP_DATA" = "1" ]; then
    EXTRA_LIST="$EXTRA_LIST data"
fi

MANIFEST="$OUT_ABS/MANIFEST.txt"
if [ ! -f "$MANIFEST" ]; then
    printf "# sha256-or-md5   size-bytes   partition\n" > "$MANIFEST"
fi

ERRORS=0
BACKED=0
SKIPPED=0

hash_file() {
    f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        h=$(sha256sum "$f" 2>/dev/null)
        h=${h%% *}
        echo "$h"
        return
    fi
    if command -v md5sum >/dev/null 2>&1; then
        h=$(md5sum "$f" 2>/dev/null)
        h=${h%% *}
        echo "md5:$h"
        return
    fi
    if command -v cksum >/dev/null 2>&1; then
        h=$(cksum "$f" 2>/dev/null)
        h=${h%% *}
        echo "crc:$h"
        return
    fi
    echo "unavailable"
}

backup_part() {
    name="$1"
    dev="$BYNAME/$name"
    if [ ! -e "$dev" ]; then
        return 1
    fi
    out="$OUT_ABS/$name.img"
    echo "  -> $name ..."
    # toolbox dd accepts numeric block sizes; fall back to 4096 if needed.
    if ! dd if="$dev" of="$out" bs=1048576 2>/dev/null; then
        if ! dd if="$dev" of="$out" bs=4096 2>/dev/null; then
            echo "     FAILED: dd error for $name"
            rm -f "$out" 2>/dev/null
            return 2
        fi
    fi
    sync
    sz=$(wc -c < "$out" 2>/dev/null | tr -d ' ')
    h=$(hash_file "$out")
    printf "%s  %s  %s\n" "$h" "$sz" "$name" >> "$MANIFEST"
    echo "     ${sz} bytes, hash ${h}"
    return 0
}

echo ""
echo "Backing up core partitions ..."
for p in $CORE_LIST; do
    backup_part "$p"
    rc=$?
    if [ "$rc" = "0" ]; then
        BACKED=$((BACKED + 1))
    elif [ "$rc" = "1" ]; then
        SKIPPED=$((SKIPPED + 1))
    else
        ERRORS=$((ERRORS + 1))
    fi
done

if [ -n "$EXTRA_LIST" ]; then
    echo ""
    echo "Backing up optional partitions ..."
    for p in $EXTRA_LIST; do
        backup_part "$p"
        rc=$?
        if [ "$rc" = "0" ]; then
            BACKED=$((BACKED + 1))
        elif [ "$rc" = "1" ]; then
            SKIPPED=$((SKIPPED + 1))
        else
            ERRORS=$((ERRORS + 1))
        fi
    done
fi

echo ""
echo "=== done ==="
echo "Backed up : $BACKED"
echo "Not present: $SKIPPED"
echo "Errors    : $ERRORS"
echo "Output    : $OUT_ABS"
echo ""
echo "Copy the backup to your PC now:"
echo "  adb pull $OUT_ABS <local-folder>"
echo ""
echo "Keep at least two copies (PC + external disk). Without this backup,"
echo "restoring the original boot chain is much harder."

if [ "$ERRORS" -gt 0 ]; then
    exit 3
fi
exit 0
