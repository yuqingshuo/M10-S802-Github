#!/usr/bin/env bash
# =============================================================================
# 08-resize-rootfs.sh
# Grow the root partition + filesystem to fill the whole USB drive.
#
# The balbes150 Aml-s812 images are written from a small raw image, so after
# the first boot the rootfs often uses only part of the USB stick. This script
# grows the LAST partition of the USB disk (the rootfs) to 100% and then runs
# resize2fs online - no reboot needed in the normal case.
#
# Safety:
#   * only touches the block device that is mounted as / right now;
#   * refuses eMMC (mmcblk*) and anything that is not /dev/sd* unless --force;
#   * --dry-run only prints what would be done;
#   * does nothing if the partition already fills the disk (just grows fs).
#
# Usage:
#   sudo bash 08-resize-rootfs.sh --dry-run
#   sudo bash 08-resize-rootfs.sh
#
# Options:
#   --dry-run      Show the plan, change nothing.
#   --force        Allow non-/dev/sd* root devices (e.g. mmcblk) - not advised.
#   --device DEV   Override the root block device (default: from findmnt /).
# =============================================================================

set -uo pipefail

DRY_RUN=0
FORCE=0
PART=""

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --force)   FORCE=1; shift ;;
        --device)  PART="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1 (try --help)"; exit 1 ;;
    esac
done

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[FAIL] $*"; exit 2; }

if [ "$(id -u)" != "0" ]; then
    die "run as root: sudo bash $0"
fi

# --- identify the root device ------------------------------------------------
if [ -z "$PART" ]; then
    SRC="$(findmnt -n -o SOURCE / 2>/dev/null | head -n 1 || true)"
    SRC="${SRC%%\[*}"
    [ -z "$SRC" ] && SRC="$(awk '$2 == "/" {print $1; exit}' /proc/mounts 2>/dev/null || true)"
    PART="$SRC"
fi
[ -z "$PART" ] && die "cannot determine the root device. Pass --device /dev/sda2."

case "$PART" in
    /dev/*) ;;
    *) die "root source '$PART' is not a /dev/* block device. Pass --device /dev/sda2." ;;
esac

if [ ! -b "$PART" ]; then
    REAL="$(readlink -f "$PART" 2>/dev/null || true)"
    if [ -n "$REAL" ] && [ -b "$REAL" ]; then PART="$REAL"; fi
fi
[ -b "$PART" ] || die "$PART is not a block device."

# --- safety: never touch eMMC by accident ------------------------------------
case "$PART" in
    /dev/sd[a-z][0-9]*|/dev/vd[a-z][0-9]*|/dev/hd[a-z][0-9]*)
        DISK="${PART%%[0-9]*}"
        NUM="${PART#$DISK}"
        ;;
    /dev/mmcblk[0-9]*p[0-9]*)
        DISK="${PART%p*}"
        NUM="${PART##*p}"
        if [ "$FORCE" != "1" ]; then
            die "$PART is eMMC (mmcblk). Linux must stay on the USB drive - refusing. Use --force only if you are absolutely sure."
        fi
        ;;
    /dev/nvme*|/dev/loop*|/dev/ram*|/dev/zram*)
        die "$PART is not a USB/SD disk. Refusing."
        ;;
    *)
        if [ "$FORCE" != "1" ]; then
            die "unexpected root device '$PART' (not /dev/sdX*). Refusing without --force."
        fi
        DISK="$(lsblk -no PKNAME "$PART" 2>/dev/null | head -n 1 || true)"
        [ -z "$DISK" ] && die "cannot find parent disk of $PART"
        DISK="/dev/$DISK"
        NUM="$(cat "/sys/class/block/$(basename "$PART")/partition" 2>/dev/null || true)"
        [ -z "$NUM" ] && die "cannot determine partition number of $PART"
        ;;
esac

[ -b "$DISK" ] || die "parent disk $DISK not found."
[ -r "/sys/class/block/$(basename "$PART")/size" ] || die "sysfs size not available for $PART."

FSTYPE="$(findmnt -n -o FSTYPE / 2>/dev/null | head -n 1 || true)"
[ -z "$FSTYPE" ] && FSTYPE="$(awk '$2 == "/" {print $3; exit}' /proc/mounts 2>/dev/null || true)"

PART_START="$(cat "/sys/class/block/$(basename "$PART")/start" 2>/dev/null || echo 0)"
PART_SECTORS="$(cat "/sys/class/block/$(basename "$PART")/size" 2>/dev/null || echo 0)"
DISK_SECTORS="$(cat "/sys/class/block/$(basename "$DISK")/size" 2>/dev/null || echo 0)"
PART_END=$((PART_START + PART_SECTORS))
FREE_SECTORS=$((DISK_SECTORS - PART_END))

human() { # 512-byte sectors -> human size
    local mb=$(( $1 / 2048 ))
    if [ "$mb" -ge 1024 ]; then echo "$((mb / 1024)).$(( (mb % 1024) * 10 / 1024 )) GB"; else echo "${mb} MB"; fi
}

echo "===================== M10 rootfs resize plan ====================="
echo "Root device : $PART (disk $DISK, partition $NUM)"
echo "Filesystem  : ${FSTYPE:-unknown}"
echo "Partition   : $(human "$PART_SECTORS")  (sectors $PART_START .. $PART_END)"
echo "Disk        : $(human "$DISK_SECTORS")"
echo "Free space after partition: $(human "$FREE_SECTORS")"

if [ "$FREE_SECTORS" -le 2048 ]; then
    info "Partition already fills the disk - only the filesystem may need growing."
else
    # growpart needs free space directly after the partition; if the root
    # partition is not the last one, it will refuse - that is the safe outcome.
    info "Will grow partition $NUM on $DISK to the end of the disk."
fi
case "$FSTYPE" in
    ext2|ext3|ext4) info "Will run: resize2fs $PART" ;;
    btrfs)          info "Will run: btrfs filesystem resize max /" ;;
    xfs)            info "Will run: xfs_growfs /" ;;
    *)              warn "Filesystem '$FSTYPE' is not supported for online grow; only the partition will be grown." ;;
esac
echo "=================================================================="

if [ "$DRY_RUN" = "1" ]; then
    echo "[INFO] Dry run - nothing changed."
    exit 0
fi

# --- grow the partition ------------------------------------------------------
if [ "$FREE_SECTORS" -gt 2048 ]; then
    if command -v growpart >/dev/null 2>&1; then
        info "Running growpart $DISK $NUM ..."
        growpart "$DISK" "$NUM"
        RC=$?
        if [ "$RC" -ne 0 ] && [ "$RC" -ne 1 ]; then
            warn "growpart failed (exit $RC). Is $PART the last partition on $DISK?"
        fi
    elif command -v parted >/dev/null 2>&1; then
        info "growpart not found - using parted ..."
        parted -s "$DISK" resizepart "$NUM" 100% || warn "parted resizepart failed. Is $PART the last partition?"
    elif command -v sfdisk >/dev/null 2>&1; then
        info "growpart/parted not found - trying sfdisk ..."
        echo ", +" | sfdisk --force -N "$NUM" "$DISK" || warn "sfdisk resize failed."
    else
        warn "None of growpart / parted / sfdisk is installed. Install cloud-utils-growpart (or parted) and re-run, or grow the partition on a PC with GParted."
    fi

    # ask the kernel to re-read the partition table
    partx -u "$PART" >/dev/null 2>&1 || partx -u "$DISK" >/dev/null 2>&1 || blockdev --rereadpt "$DISK" >/dev/null 2>&1 || hdparm -z "$DISK" >/dev/null 2>&1 || true
    sleep 1

    NEW_SECTORS="$(cat "/sys/class/block/$(basename "$PART")/size" 2>/dev/null || echo 0)"
    if [ "$NEW_SECTORS" -le "$PART_SECTORS" ]; then
        warn "Kernel still reports the old partition size ($(human "$NEW_SECTORS")). Reboot the box and run this script again (second run will only grow the filesystem)."
        exit 1
    fi
    ok "Partition is now $(human "$NEW_SECTORS")."
fi

# --- grow the filesystem -----------------------------------------------------
case "$FSTYPE" in
    ext2|ext3|ext4)
        if command -v resize2fs >/dev/null 2>&1; then
            info "Running resize2fs $PART ..."
            resize2fs "$PART" || { warn "resize2fs failed. Run 'e2fsck -f $PART' after a reboot and retry."; exit 1; }
        else
            warn "resize2fs not found (e2fsprogs missing?)."
        fi
        ;;
    btrfs)
        btrfs filesystem resize max / || warn "btrfs resize failed."
        ;;
    xfs)
        xfs_growfs / || warn "xfs_growfs failed."
        ;;
    *)
        warn "Skipping filesystem grow for '$FSTYPE'."
        ;;
esac

echo ""
echo "--- df -h / ---"
df -h / 2>/dev/null || true
ok "Done."
