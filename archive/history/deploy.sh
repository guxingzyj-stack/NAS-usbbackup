#!/usr/bin/env bash
# =============================================================================
#  fnOS  U盘/移动硬盘  插上 NAS 就自动备份进存储空间
#  单文件自包含部署脚本
#
#  用法（在 NAS 的 SSH 里，用 root 执行）：
#      sudo bash deploy.sh              # 安装
#      sudo bash deploy.sh uninstall    # 卸载
#      sudo bash deploy.sh test sda1    # 立刻对某个分区跑一次，验证用
#
#  装完之后：插上 U 盘/移动硬盘 -> 自动挂载(只读) -> rsync 增量备份 -> 自动卸载
#  备份到：/vol1/1000/Photos/U盘导入/<卷标>/
#  日志：     /var/log/usb-backup.log     ( tail -f 看进度 )
# =============================================================================
set -uo pipefail

BIN=/usr/local/sbin/usb-backup.sh
SVC=/etc/systemd/system/usb-autobackup@.service
RULE=/etc/udev/rules.d/90-usb-autobackup.rules
LOG=/var/log/usb-backup.log

[ "$(id -u)" = "0" ] || { echo "需要 root: sudo bash $0"; exit 1; }

# ------------------------------- 卸载 ----------------------------------------
if [ "${1:-}" = "uninstall" ]; then
    systemctl stop 'usb-autobackup@*.service' 2>/dev/null
    rm -f "$SVC" "$RULE" "$BIN"
    systemctl daemon-reload
    udevadm control --reload-rules
    echo "已卸载。数据仍在 存储空间/USB-Backup/ 未删除。"
    exit 0
fi

# ------------------------------- 主脚本 --------------------------------------
write_bin() {
cat > "$BIN" <<'EOSCRIPT'
#!/usr/bin/env bash
# fnOS  USB 插入 -> 自动备份到存储空间
set -uo pipefail
KNAME="${1:-}"
LOG=/var/log/usb-backup.log
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# ======= 可调参数 =======
DEST_NAME="1000/Photos/U盘导入"
COPY_ONLY_NEW=1
UMOUNT_AFTER=1
NTFS_RW=0
MIN_FREE_MB=1024
VERIFY=0
# ========================

mkdir -p "$RUN"
exec 9>"$RUN/lock"
# 全局串行锁：同一块盘多个分区、或多块盘同时插入时排队处理。
# -n(非阻塞) 会让后到的分区直接放弃，所以这里改成阻塞等待，最多等 1 小时。
if ! flock -w 3600 9; then
    echo "[$(date '+%F %T')] 等待其他备份任务超过 1 小时，跳过 $DEV" >>"$LOG"
    exit 0
fi

log(){ echo "[$(date '+%F %T')] $*" >>"$LOG"; }

[ -n "$KNAME" ] || { log "no device arg"; exit 1; }
[ -b "$DEV" ]  || { log "$DEV not a block device"; exit 1; }
log "===== detect $DEV ====="

for _ in $(seq 1 40); do
    [ -b "$DEV" ] && blkid -s TYPE -o value "$DEV" >/dev/null 2>&1 && break
    sleep 0.5
done
sleep 1

UUID=$(blkid -s UUID  -o value "$DEV" 2>/dev/null || true)
LABEL=$(blkid -s LABEL -o value "$DEV" 2>/dev/null || true)
FSTYPE=$(blkid -s TYPE -o value "$DEV" 2>/dev/null || true)
log "UUID=${UUID:-none} LABEL=${LABEL:-none} FSTYPE=${FSTYPE:-none}"

case "${FSTYPE,,}" in
    ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
        log "not a backupable filesystem ($FSTYPE), skip"; exit 0 ;;
esac

# 分区太小（<64MB）通常是没有意义的 EFI / 厂商引导分区，跳过
SIZE_B=$(lsblk -bno SIZE "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${SIZE_B:-}" ] && [ "${SIZE_B:-0}" -lt 67108864 ]; then
    log "分区仅 $((SIZE_B/1048576))MB，判定为引导/系统分区，跳过"
    exit 0
fi
log "分区容量 $((SIZE_B/1048576))MB"

detect_dest(){
    local c
    for c in /vol1 /vol2 /vol3 /vol4 /volume1 /volume2; do
        [ -d "$c" ] && { echo "$c"; return 0; }
    done
    c=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null \
        | awk 'NR>1 && $6!="/" && $2>10485760 {print $6}' | head -1)
    [ -n "$c" ] && echo "$c"
}
# 开机自启场景：udev 在启动早期就会发 add 事件，此时存储空间可能还没挂好。
# 最多等 90 秒，等 /vol1 真正可用再继续。
VOL=""
for _w in $(seq 1 90); do
    VOL=$(detect_dest)
    [ -n "${VOL:-}" ] && break
    sleep 1
done
if [ -z "${VOL:-}" ]; then
    log "等待 90 秒仍找不到存储空间，放弃（若是刚开机，请拔插一次）"
    exit 1
fi
[ "$_w" -gt 1 ] && log "等待 ${_w}s 后存储空间就绪: $VOL"
DEST_ROOT="$VOL/$DEST_NAME"
mkdir -p "$DEST_ROOT" || { log "cannot mkdir $DEST_ROOT"; exit 1; }

FREE_MB=$(df -Pm "$DEST_ROOT" | awk 'NR==2{print $4}')
[ "${FREE_MB:-0}" -ge "$MIN_FREE_MB" ] || { log "free ${FREE_MB}MB < ${MIN_FREE_MB}MB, abort"; exit 1; }
log "dest root $DEST_ROOT (free ${FREE_MB}MB)"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

# reuse a mount point fnOS already created, otherwise mount ourselves
WE_MOUNTED=0
EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"; log "already mounted by system at $MP"
elif mountpoint -q "/mnt/usb-autobackup/$SAFE" 2>/dev/null; then
    MP="/mnt/usb-autobackup/$SAFE"; log "reuse existing mount $MP"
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
        ntfs3)                mount -t ntfs3  -o "$OPTS"                    "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        ext4|ext3|ext2|xfs|btrfs|f2fs)
                              mount -t "$FSTYPE" -o "$OPTS"                "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        *)                    mount -o "$OPTS" "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
    esac
    if [ "$ok" = "0" ]; then
        log "readonly mount failed, retry default"
        mount "$DEV" "$MP" 2>>"$LOG" || { log "mount failed, abort"; exit 1; }
    fi
    WE_MOUNTED=1
    log "mounted $DEV -> $MP"
fi

TARGET="$DEST_ROOT/$SAFE"
mkdir -p "$TARGET"

# 卷标相同但其实是另一块盘（或同一块盘的另一个分区）时自动分开，
# 否则两份数据会混进同一个目录，rsync 还会把它们当成同一份做增量。
if [ -f "$TARGET/.usb-autobackup-id" ]; then
    PREV_UUID=$(cat "$TARGET/.usb-autobackup-id" 2>/dev/null || true)
    if [ -n "${PREV_UUID:-}" ] && [ "$PREV_UUID" != "${UUID:-$KNAME}" ]; then
        NEWDIR="${SAFE}_${UUID:0:8}"
        log "目录 $SAFE 已属于另一设备(UUID=$PREV_UUID)，本设备改存 $NEWDIR"
        TARGET="$DEST_ROOT/$NEWDIR"
        mkdir -p "$TARGET"
    fi
fi
printf '%s\n' "${UUID:-$KNAME}" > "$TARGET/.usb-autobackup-id"

RSYNC_OPTS=(-rltD --no-perms --no-owner --no-group --human-readable
            --info=progress2 --stats
            --exclude=System\ Volume\ Information/
            --exclude=\$RECYCLE.BIN/
            --exclude=.Trashes/ --exclude=.Spotlight-V100/ --exclude=.fseventsd/
            --exclude=lost+found/ --exclude=.DS_Store)
[ "${COPY_ONLY_NEW}" = "1" ] || RSYNC_OPTS+=(--delete)
# 1 = 按文件内容校验（字节级精确，但慢很多）；0 = 按大小+修改时间判断（默认，快）
[ "${VERIFY:-0}" = "1" ] && RSYNC_OPTS+=(--checksum)

log "sync $MP/ -> $TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${RSYNC_OPTS[@]}" "$MP/" "$TARGET/" 2>>"$LOG"; RC=$?
else
    cp -a --no-preserve=ownership "$MP/." "$TARGET/" 2>>"$LOG"; RC=$?
fi

{
  echo "finished_at=$(date '+%F %T')"
  echo "source=$DEV"
  echo "label=$SAFE"
  echo "uuid=${UUID:-}"
  echo "exit_code=$RC"
} >"$TARGET/.last-backup"

[ "$RC" -eq 0 ] && log "backup OK  $DEV -> $TARGET" \
                || log "backup finished with rsync rc=$RC (23/24 usually harmless)"

sync
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        log "umounted $MP, safe to unplug"
        rmdir "$MP" 2>/dev/null
    else
        log "umount failed (busy): $MP"
    fi
fi
log "===== done ====="
exit 0
EOSCRIPT
chmod 0755 "$BIN"
}

# ------------------------------ systemd --------------------------------------
write_svc() {
cat > "$SVC" <<'EOSVC'
[Unit]
Description=USB auto backup (%I)
After=local-fs.target remote-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/usb-backup.sh %I
Nice=15
IOSchedulingClass=idle
TimeoutStartSec=0
StandardOutput=append:/var/log/usb-backup.log
StandardError=append:/var/log/usb-backup.log
EOSVC
}

# -------------------------------- udev ---------------------------------------
write_rule() {
cat > "$RULE" <<'EORULE'
# fnOS: plug USB disk -> auto backup
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[b-z][0-9]*", TAG+="systemd", \
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"

ACTION=="add", SUBSYSTEM=="block", KERNEL=="mmcblk[0-9]p[0-9]*", TAG+="systemd", \
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"
EORULE
}

# ------------------------------ 手动测试 -------------------------------------
if [ "${1:-}" = "test" ]; then
    [ -n "${2:-}" ] || { echo "用法: sudo bash $0 test sda1   (用 lsblk 查分区名)"; exit 1; }
    [ -x "$BIN" ] || write_bin
    echo "手动执行 $2 ..."
    bash "$BIN" "$2"
    echo "---- 最近日志 ----"
    tail -n 30 "$LOG" 2>/dev/null
    exit 0
fi

# ------------------------------- 安装 ----------------------------------------
echo "== 1/5 检查依赖 =="
PKGS=()
for p in rsync ntfs-3g exfatprogs; do
    dpkg -s "$p" >/dev/null 2>&1 || PKGS+=("$p")
done
if [ ${#PKGS[@]} -gt 0 ]; then
    echo "  安装: ${PKGS[*]}"
    apt-get update -qq 2>/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${PKGS[@]}" 2>&1 | tail -3 \
      || echo "  ! 部分依赖安装失败，NTFS/exFAT 盘可能挂不上"
else
    echo "  依赖齐全"
fi
command -v rsync >/dev/null || { echo "rsync 缺失，中止"; exit 1; }

echo "== 2/5 写入备份脚本 =="
write_bin
echo "  $BIN"

echo "== 3/5 写入 systemd 服务 =="
write_svc
systemctl daemon-reload
echo "  $SVC"

echo "== 4/5 写入 udev 规则 =="
write_rule
udevadm control --reload-rules
udevadm trigger --subsystem-match=block --action=add
echo "  $RULE"

echo "== 5/5 自检 =="
mkdir -p /mnt/usb-autobackup
touch "$LOG"; chmod 0644 "$LOG"
for c in blkid mountpoint rsync flock lsblk; do
    printf '  %-12s %s\n' "$c" "$(command -v $c || echo 'MISSING')"
done
echo
echo "  存储空间探测:"
for c in /vol1 /vol2 /vol3 /volume1; do [ -d "$c" ] && echo "    found $c"; done
echo
echo "=============================================="
echo " 部署完成。现在插上 U 盘 / 移动硬盘即可。"
echo " 看进度:  tail -f $LOG"
echo " 备份到:  /vol1/1000/Photos/U盘导入/<卷标>/"
echo " 立即拔盘是安全的（脚本会先卸载）"
echo "=============================================="
