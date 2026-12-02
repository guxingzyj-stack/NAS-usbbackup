#!/usr/bin/env bash
# ============================================================
# fnOS U盘 / 移动硬盘  插入即自动备份到 NAS 存储空间
# 用法: usb-backup.sh sda1      (由 udev 传入内核分区名)
# 日志: /var/log/usb-backup.log
# ============================================================
set -uo pipefail

KNAME="${1:-}"
LOG=/var/log/usb-backup.log
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# ---------- 可调参数（改这里） ----------
DEST_NAME="USB-Backup"        # 备份根目录名（落在存储空间根下）
COPY_ONLY_NEW=1               # 1=只拷新增/变更，不删源端已删文件
UMOUNT_AFTER=1                # 1=拷完自动安全卸载，可以立刻拔盘
NTFS_RW=0                     # 1=以读写挂载(不推荐)，0=只读挂载更安全
MIN_FREE_MB=1024              # 目标盘剩余空间低于此值则放弃
# ----------------------------------------

mkdir -p "$RUN"
exec 9>"$RUN/lock"
if ! flock -n 9; then
    echo "[$(date '+%F %T')] 已有任务在跑，跳过 $DEV" >>"$LOG"
    exit 0
fi

log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }

[ -n "$KNAME" ] || { log "缺少设备名参数"; exit 1; }
[ -b "$DEV" ] || { log "$DEV 不存在或不是块设备，跳过"; exit 1; }

log "===== 检测到 $DEV 插入 ====="

# 1) 等设备节点与分区表稳定
for _ in $(seq 1 40); do
    [ -b "$DEV" ] && blkid -s TYPE -o value "$DEV" >/dev/null 2>&1 && break
    sleep 0.5
done
sleep 1

UUID=$(blkid -s UUID  -o value "$DEV" 2>/dev/null || true)
LABEL=$(blkid -s LABEL -o value "$DEV" 2>/dev/null || true)
FSTYPE=$(blkid -s TYPE -o value "$DEV" 2>/dev/null || true)

log "UUID=${UUID:-无} LABEL=${LABEL:-无} FSTYPE=${FSTYPE:-无}"

# 2) 只要真实文件系统，排除 swap / LVM / RAID 成员 / 系统盘
case "${FSTYPE,,}" in
    ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
        log "非可备份文件系统($FSTYPE)，跳过"; exit 0 ;;
esac

# 3) 目标：NAS 存储空间
detect_dest() {
    local c
    for c in /vol1 /vol2 /vol3 /vol4 /volume1 /volume2; do
        [ -d "$c" ] && { echo "$c"; return 0; }
    done
    # 兜底：找最大的非根块设备挂载点
    c=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null \
        | awk 'NR>1 && $6!="/" && $2>10485760 {print $6}' | head -1)
    [ -n "$c" ] && echo "$c"
}
VOL=$(detect_dest)
if [ -z "${VOL:-}" ]; then
    log "找不到存储空间挂载点，放弃"; exit 1
fi
DEST_ROOT="$VOL/$DEST_NAME"
mkdir -p "$DEST_ROOT" || { log "无法创建 $DEST_ROOT"; exit 1; }

# 4) 空间检查
FREE_MB=$(df -Pm "$DEST_ROOT" | awk 'NR==2{print $4}')
if [ "${FREE_MB:-0}" -lt "$MIN_FREE_MB" ]; then
    log "剩余空间 ${FREE_MB}MB < ${MIN_FREE_MB}MB，放弃备份"; exit 1
fi
log "目标根目录 $DEST_ROOT (剩余 ${FREE_MB}MB)"

# 5) 挂载源盘（只读优先，保护原始数据）
SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

# 5a) fnOS 可能已经自动把外接盘挂到别处，优先复用它的挂载点，避免重复挂载冲突
WE_MOUNTED=0
EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"
    log "系统已挂载，复用挂载点 $MP"
elif mountpoint -q "/mnt/usb-autobackup/$SAFE" 2>/dev/null; then
    MP="/mnt/usb-autobackup/$SAFE"
    log "$MP 已挂载，复用"
else
    MP="/mnt/usb-autobackup/$SAFE"
    mkdir -p "$MP"
    OPTS="ro,nosuid,nodev,noexec"
    [ "${NTFS_RW:-0}" = "1" ] && OPTS="rw,nosuid,nodev,noexec"
    ok=0
    case "${FSTYPE,,}" in
        vfat|fat|fat32|msdos) mount -t vfat  -o "$OPTS,utf8=1,umask=0022" "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        exfat)                mount -t exfat -o "$OPTS,umask=0022"          "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        ntfs)                 mount -t ntfs-3g -o "$OPTS,umask=0022"        "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        ntfs3)                mount -t ntfs3 -o "$OPTS"                     "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        ext4|ext3|ext2|xfs|btrfs|f2fs)
                              mount -t "$FSTYPE" -o "$OPTS"                 "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        *)                    mount -o "$OPTS" "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
    esac
    # 只读失败时退一步用默认参数挂载
    if [ "$ok" = "0" ]; then
        log "只读挂载失败，改用默认参数重试"
        mount "$DEV" "$MP" 2>>"$LOG" || { log "$DEV 挂载失败，放弃"; exit 1; }
    fi
    WE_MOUNTED=1
    log "已挂载 $DEV -> $MP"
fi

# 6) 拷贝（rsync 增量；同 UUID 复用同一目录，第二次插入只传增量）
TARGET="$DEST_ROOT/$SAFE"
mkdir -p "$TARGET"

RSYNC_OPTS=(-rltD --no-perms --no-owner --no-group --human-readable
            --info=progress2 --stats
            --exclude=System\ Volume\ Information/
            --exclude=\$RECYCLE.BIN/
            --exclude=.Trashes/
            --exclude=.Spotlight-V100/
            --exclude=.fseventsd/
            --exclude=lost+found/
            --exclude=.DS_Store)
[ "${COPY_ONLY_NEW}" = "1" ] || RSYNC_OPTS+=(--delete)

log "开始同步: $MP/ -> $TARGET/"

if command -v rsync >/dev/null 2>&1; then
    rsync "${RSYNC_OPTS[@]}" "$MP/" "$TARGET/" 2>>"$LOG"
    RC=$?
else
    log "系统没有 rsync，改用 cp -a"
    cp -a --no-preserve=ownership "$MP/." "$TARGET/" 2>>"$LOG"
    RC=$?
fi

# 7) 记录结果
{
    echo "finished_at=$(date '+%F %T')"
    echo "source=$DEV"
    echo "label=$SAFE"
    echo "uuid=${UUID:-}"
    echo "exit_code=$RC"
} >"$TARGET/.last-backup"
touch "$TARGET/.last-backup"

if [ "$RC" -eq 0 ]; then
    log "备份完成 ✅  $DEV -> $TARGET"
else
    log "备份结束但 rsync 返回码 $RC（23=部分文件跳过，24=传输中源文件消失，通常可忽略）"
fi

# 8) 收尾
sync
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        log "已安全卸载 $MP，可以拔盘"
        rmdir "$MP" 2>/dev/null
    else
        log "卸载失败，可能有程序占用 $MP"
    fi
fi

log "===== 任务结束 ====="
exit 0
