#!/usr/bin/env bash
# =============================================================================
# udev 极速前置钩子（65-usb-autobackup-ro.rules）：
# 纯内核态文件（/proc/mounts + /sys）毫秒级判定，在用户态挂载守护进程介入前，
# 通过 blockdev --setro 将外接 USB 块设备锁定只读，物理级阻断任何字节写入。
# =============================================================================
set -uo pipefail

KNAME="${1:-}"
[ -n "$KNAME" ] || exit 0

# v7.2.3 eMMC 与系统分区硬保护：不依赖 /proc/mounts，防止开机早期误锁 NAS 系统盘
case "$KNAME" in
    mmcblk0|mmcblk0p*|mmcblk1|mmcblk1p*|mmcblk2|mmcblk2p*|*boot*|*rootfs*)
        exit 0 ;;
esac

DEV="/dev/${KNAME}"
[ -b "$DEV" ] || exit 0

MONITOR_LIB=/usr/local/lib/usb-autobackup/monitor.sh
[ -r "$MONITOR_LIB" ] || MONITOR_LIB="${BASH_SOURCE[0]%/*}/../lib/monitor.sh"
source "$MONITOR_LIB" || exit 1
automatic_backup_enabled || exit 0

CONF_FILE="${USB_AUTOBACKUP_CONF:-/etc/usb-autobackup.conf}"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

FORCE_BLOCK_RO="${FORCE_BLOCK_RO:-1}"
[ "$FORCE_BLOCK_RO" = "1" ] || exit 0

# 1. 纯内置读取 /proc/mounts 排除系统盘与 NAS 存储池盘（精确匹配 /vol[1-9]，不误伤 /vol00 外接卡）
while read -r m_src m_dst _rest; do
    case "$m_dst" in
        /|/boot|/boot/*|/vol[1-9]|/vol[1-9]/*|/volume[1-9]|/volume[1-9]/*|/trim*)
            m_base="${m_src#/dev/}"
            if [ "$m_base" = "$KNAME" ]; then
                exit 0
            fi
            case "$m_base" in "${KNAME}"*) exit 0 ;; esac
            if [ -e "/sys/class/block/$m_base" ]; then
                p_disk=$(basename "$(readlink -f "/sys/class/block/$m_base/.." 2>/dev/null)" 2>/dev/null || true)
                if [ -n "$p_disk" ] && [ "$p_disk" != "block" ]; then
                    case "$KNAME" in "$p_disk"*) exit 0 ;; esac
                fi
            fi
            ;;
    esac
done < /proc/mounts

# 2. 排除 /etc/fstab 中显式配置的固定盘
if [ -n "${ID_FS_UUID:-}" ] && [ -f /etc/fstab ]; then
    grep -qsF "$ID_FS_UUID" /etc/fstab && exit 0
fi

BLOCKDEV_BIN="/sbin/blockdev"
[ -x "$BLOCKDEV_BIN" ] || BLOCKDEV_BIN="/usr/sbin/blockdev"
[ -x "$BLOCKDEV_BIN" ] || BLOCKDEV_BIN="$(command -v blockdev 2>/dev/null || true)"

if [ -n "$BLOCKDEV_BIN" ]; then
    automatic_backup_enabled || exit 0
    "$BLOCKDEV_BIN" --setro "$DEV" 2>/dev/null || true
    LOG="${LOG_FILE:-/var/log/usb-backup.log}"
    if [ -w "$(dirname "$LOG")" ] || [ -w "$LOG" ]; then
        echo "[$(date '+%F %T')] [udev] 已锁定只读块设备 $DEV (ro=$("$BLOCKDEV_BIN" --getro "$DEV" 2>/dev/null || echo '?'))" >>"$LOG" 2>/dev/null || true
    fi
fi

exit 0
