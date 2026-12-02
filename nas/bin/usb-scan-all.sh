#!/usr/bin/env bash
# =============================================================================
# fnOS 定时扫描脚本：补充 udev 仅在插入时触发一次的盲区
# 由 usb-scan-all.timer 每 2 分钟调用，传 UMOUNT_AFTER=0 与 LOCK_WAIT=0
# 精准过滤 USB 总线外接盘与非系统 mmcblk 卡，绝不触碰内部 SATA 阵列硬盘
# =============================================================================
set -uo pipefail

MONITOR_LIB=/usr/local/lib/usb-autobackup/monitor.sh
[ -r "$MONITOR_LIB" ] || MONITOR_LIB="${BASH_SOURCE[0]%/*}/../lib/monitor.sh"
source "$MONITOR_LIB" || exit 1
automatic_backup_enabled || exit 0

CONF_FILE="${USB_AUTOBACKUP_CONF:-/etc/usb-autobackup.conf}"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

RUN=/run/usb-autobackup
BACKUP_BIN="/usr/local/sbin/usb-backup.sh"

mkdir -p "$RUN"
exec 8>"$RUN/scan-all.lock"
flock -n 8 || exit 0

[ -x "$BACKUP_BIN" ] || exit 0

ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null | head -n1 || true)
ROOT_DISK=$(basename "$(readlink -f /sys/class/block/"$(basename "${ROOT_SRC:-mmcblk1p2}")"/.. 2>/dev/null)" 2>/dev/null || true)

is_usb_block() {
    local k="$1" sys_path
    sys_path=$(readlink -f "/sys/class/block/$k" 2>/dev/null || true)
    case "$sys_path" in
        */usb[0-9]*/*) return 0 ;;
        *) return 1 ;;
    esac
}

while read -r dev_path dev_type fstype; do
    automatic_backup_enabled || break
    [ -n "${dev_path:-}" ] || continue
    case "$dev_type" in
        part|disk) ;;
        *) continue ;;
    esac

    kname="${dev_path#/dev/}"
    case "$kname" in
        sd[a-z]|sd[a-z][0-9]*)
            is_usb_block "$kname" || continue
            ;;
        mmcblk[0-9]p[0-9]*)
            ;;
        *)
            continue
            ;;
    esac

    if [ -n "${ROOT_DISK:-}" ] && [ "$ROOT_DISK" != "/" ] && [ "$ROOT_DISK" != "block" ]; then
        case "$kname" in "$ROOT_DISK"*) continue ;; esac
    fi

    case "${fstype,,}" in
        ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
            continue ;;
    esac

    if [ -b "/dev/$kname" ]; then
        USB_AUTOBACKUP_TRIGGER=automatic UMOUNT_AFTER=0 LOCK_WAIT=0 "$BACKUP_BIN" "$kname" || true
    fi
done < <(lsblk -rnpo KNAME,TYPE,FSTYPE 2>/dev/null || true)

exit 0
