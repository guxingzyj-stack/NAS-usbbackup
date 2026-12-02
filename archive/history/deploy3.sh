#!/usr/bin/env bash
# =============================================================================
#  fnOS U盘/读卡器/相机  自动备份 v3
#  支持：
#    1) USB 读卡器 + SD/TF 卡        （/dev/sdX，文件系统）
#    2) 板载读卡器                    （/dev/mmcblkN，文件系统，自动排除系统盘）
#    3) 相机 USB 直连                 （PTP/MTP，走 gphoto2 抓取）
#  备份位置： 存储空间/1000/Photos/U盘导入/<卷标>/
#  用法： sudo bash deploy3.sh
# =============================================================================
set -uo pipefail

BIN=/usr/local/sbin/usb-backup.sh
CAM_BIN=/usr/local/sbin/usb-camera-import.sh
SVC=/etc/systemd/system/usb-autobackup@.service
CAM_SVC=/etc/systemd/system/usb-camera-import.service
RULE=/etc/udev/rules.d/90-usb-autobackup.rules
LOG=/var/log/usb-backup.log

[ "$(id -u)" = "0" ] || { echo "需要 root: sudo bash $0"; exit 1; }

# ------------------------------- 块设备备份脚本 -------------------------------
write_bin() {
cat > "$BIN" <<'EOSCRIPT'
#!/usr/bin/env bash
# 块设备类（U盘 / 读卡器 / SD卡）自动备份
set -uo pipefail
KNAME="${1:-}"
LOG=/var/log/usb-backup.log
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# ======= 可调参数 =======
DEST_NAME="1000/Photos/U盘导入"
COPY_ONLY_NEW=1     # 1=只新增/更新，不删目标
UMOUNT_AFTER=1      # 1=拷完自动卸载
NTFS_RW=0
MIN_FREE_MB=1024
VERIFY=0
MEDIA_ONLY=0        # 1=只备份图片和视频，0=全盘文件
# ========================

mkdir -p "$RUN"
exec 9>"$RUN/lock-$KNAME"
flock -w 1800 9 || { echo "[$(date '+%F %T')] 锁等待超时，跳过 $DEV" >>"$LOG"; exit 0; }

log(){ echo "[$(date '+%F %T')] $*" >>"$LOG"; }

[ -n "$KNAME" ] || { log "缺少设备参数"; exit 1; }
[ -b "$DEV" ]  || { log "$DEV 不是块设备"; exit 1; }

# ---------- 排除 NAS 自己的系统盘（关键！）----------
ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null | head -n1)
BOOT_SRC=$(findmnt -no SOURCE /boot 2>/dev/null | head -n1)
if [ "$DEV" = "${ROOT_SRC:-}" ] || [ "$DEV" = "${BOOT_SRC:-}" ]; then
    log "!! $DEV 是 NAS 系统分区，拒绝备份"; exit 0
fi
# 同属系统盘根设备的所有分区一律排除
ROOT_DISK=$(basename "$(readlink -f /sys/class/block/"$(basename "${ROOT_SRC:-mmcblk1p2}")"/.. 2>/dev/null)" 2>/dev/null)
if [ -n "${ROOT_DISK:-}" ] && [ "${KNAME%.*}" = "${ROOT_DISK%.p*}" ]; then
    log "!! $DEV 属于系统盘 $ROOT_DISK，拒绝备份"; exit 0
fi
case "$ROOT_DISK" in
    "" ) ;;
    * ) case "$KNAME" in "$ROOT_DISK"*) log "!! $DEV 在系统盘 $ROOT_DISK 上，跳过"; exit 0 ;; esac ;;
esac

log "===== 检测到 $DEV ====="

for _ in $(seq 1 40); do
    [ -b "$DEV" ] && blkid -s TYPE -o value "$DEV" >/dev/null 2>&1 && break
    sleep 0.5
done
sleep 1

UUID=$(blkid -s UUID  -o value "$DEV" 2>/dev/null || true)
LABEL=$(blkid -s LABEL -o value "$DEV" 2>/dev/null || true)
FSTYPE=$(blkid -s TYPE -o value "$DEV" 2>/dev/null || true)
log "UUID=${UUID:-none} LABEL=${LABEL:-none} FSTYPE=${FSTYPE:-none}"

# ---------- 相机 PTP 设备交给专用脚本处理 ----------
case "${FSTYPE,,}" in
    ptp|mtp)
        log "这是相机 PTP/MTP 设备，转交 usb-camera-import.sh 处理"
        if [ -x /usr/local/sbin/usb-camera-import.sh ]; then
            exec /usr/local/sbin/usb-camera-import.sh
        fi
        log "相机导入脚本不存在，跳过"; exit 0 ;;
    ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
        log "非可备份文件系统($FSTYPE)，跳过"; exit 0 ;;
esac

SIZE_B=$(lsblk -bno SIZE "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${SIZE_B:-}" ] && [ "${SIZE_B:-0}" -lt 67108864 ]; then
    log "分区仅 $((SIZE_B/1048576))MB，判定为引导分区，跳过"; exit 0
fi
log "容量 $((SIZE_B/1048576))MB"

detect_dest(){
    local c
    for c in /vol1 /vol2 /vol3 /vol4 /volume1 /volume2; do
        [ -d "$c" ] && { echo "$c"; return 0; }
    done
    c=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null \
        | awk 'NR>1 && $6!="/" && $2>10485760 {print $6}' | head -1)
    [ -n "$c" ] && echo "$c"
}
VOL=""
for _w in $(seq 1 90); do
    VOL=$(detect_dest)
    [ -n "${VOL:-}" ] && break
    sleep 1
done
[ -n "${VOL:-}" ] || { log "等 90 秒仍无存储空间，放弃"; exit 1; }
DEST_ROOT="$VOL/$DEST_NAME"
mkdir -p "$DEST_ROOT" || { log "无法创建 $DEST_ROOT"; exit 1; }

FREE_MB=$(df -Pm "$DEST_ROOT" | awk 'NR==2{print $4}')
[ "${FREE_MB:-0}" -ge "$MIN_FREE_MB" ] || { log "剩余 ${FREE_MB}MB 不足，放弃"; exit 1; }
log "目标 $DEST_ROOT (剩余 ${FREE_MB}MB)"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | LC_ALL=C tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

WE_MOUNTED=0
EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"; log "复用系统挂载点 $MP"
elif mountpoint -q "/mnt/usb-autobackup/$SAFE" 2>/dev/null; then
    MP="/mnt/usb-autobackup/$SAFE"; log "复用已有挂载 $MP"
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
        log "只读挂载失败，改用默认参数"
        mount "$DEV" "$MP" 2>>"$LOG" || { log "挂载失败，放弃"; exit 1; }
    fi
    WE_MOUNTED=1
    log "已挂载 $DEV -> $MP"
fi

TARGET="$DEST_ROOT/$SAFE"
mkdir -p "$TARGET"
if [ -f "$TARGET/.usb-autobackup-id" ]; then
    PREV_UUID=$(cat "$TARGET/.usb-autobackup-id" 2>/dev/null || true)
    if [ -n "${PREV_UUID:-}" ] && [ "$PREV_UUID" != "${UUID:-$KNAME}" ]; then
        NEWDIR="${SAFE}_${UUID:0:8}"
        log "目录 $SAFE 已属于其他设备，本设备改存 $NEWDIR"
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
            --exclude=lost+found/ --exclude=.DS_Store
            --exclude=.thumbnails/ --exclude=.THM/ --exclude=*.LRV --exclude=*.THM)
[ "${COPY_ONLY_NEW}" = "1" ] || RSYNC_OPTS+=(--delete)
[ "${VERIFY:-0}" = "1" ] && RSYNC_OPTS+=(--checksum)

if [ "${MEDIA_ONLY:-0}" = "1" ]; then
    log "媒体模式：只备份图片/视频"
    RSYNC_OPTS+=(--include='*/')
    for ext in jpg jpeg png gif bmp webp heic heif avif tif tiff dng cr2 cr3 nef arw raf orf rw2 pef srw raw mov mp4 m4v avi mkv mts m2ts mpg mpeg 3gp wmv flv webm; do
        RSYNC_OPTS+=(--include="*.${ext}" --include="*.${ext^^}")
    done
    RSYNC_OPTS+=(--exclude='*')
fi

log "同步 $MP/ -> $TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${RSYNC_OPTS[@]}" "$MP/" "$TARGET/" 2>>"$LOG"; RC=$?
else
    cp -a --no-preserve=ownership "$MP/." "$TARGET/" 2>>"$LOG"; RC=$?
fi

# ---------- 权限修正（相册需要）----------
chown -R 1000:root "$TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$TARGET" 2>/dev/null || true

{
  echo "finished_at=$(date '+%F %T')"
  echo "source=$DEV"
  echo "label=$SAFE"
  echo "uuid=${UUID:-}"
  echo "exit_code=$RC"
} >"$TARGET/.last-backup"

# 统计媒体文件数，方便判断相册是否有内容
IMG_N=$(find "$TARGET" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' \) 2>/dev/null | wc -l)
VID_N=$(find "$TARGET" -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.avi' -o -iname '*.mkv' \) 2>/dev/null | wc -l)
log "备份完成 rc=$RC  图片 ${IMG_N} 张 / 视频 ${VID_N} 个 -> $TARGET"

sync
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        log "已卸载 $MP，可安全拔卡"
        rmdir "$MP" 2>/dev/null
    else
        log "卸载失败（占用中）: $MP"
    fi
fi
log "===== 结束 ====="
exit 0
EOSCRIPT
chmod 0755 "$BIN"
}

# ------------------------------- 相机抓取脚本 --------------------------------
write_cam_bin() {
cat > "$CAM_BIN" <<'EOCAM'
#!/usr/bin/env bash
# 相机 PTP/MTP 直连：用 gphoto2 抓取照片与视频
set -uo pipefail
LOG=/var/log/usb-backup.log
RUN=/run/usb-autobackup
mkdir -p "$RUN"
exec 9>"$RUN/camera.lock"
flock -w 3600 9 || { echo "[$(date '+%F %T')] 相机任务已在运行" >>"$LOG"; exit 0; }
log(){ echo "[$(date '+%F %T')] [CAM] $*" >>"$LOG"; }

command -v gphoto2 >/dev/null 2>&1 || { log "未安装 gphoto2，跳过"; exit 0; }

DEST_BASE="/vol1/1000/Photos/U盘导入"
for _w in $(seq 1 60); do
    [ -d /vol1 ] && break
    sleep 1
done
mkdir -p "$DEST_BASE" 2>/dev/null || { log "无法创建 $DEST_BASE"; exit 1; }

log "===== 检测到相机 (PTP) ====="
gphoto2 --auto-detect 2>&1 | tee -a "$LOG"

# 等相机就绪，最多 30 秒
for _i in $(seq 1 15); do
    if gphoto2 --summary >/dev/null 2>&1; then break; fi
    sleep 2
done
if ! gphoto2 --summary >/dev/null 2>&1; then
    log "相机未就绪或未被 gphoto2 识别，放弃"; exit 1
fi
gphoto2 --summary 2>&1 | head -20 >>"$LOG"

CAM_NAME=$(gphoto2 --auto-detect 2>/dev/null | tail -n +3 | head -n1 | awk '{for(i=1;i<=NF-2;i++) printf "%s_",$i}' | LC_ALL=C tr -c 'A-Za-z0-9._-' '_' | cut -c1-30)
[ -z "${CAM_NAME:-}" ] && CAM_NAME="camera"
DEST="$DEST_BASE/相机_${CAM_NAME}_$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DEST"

log "开始抓取 -> $DEST"
# 递归抓取全部文件，保留扩展名，跳过已存在
gphoto2 --get-all-files --skip-existing --filename "$DEST/%f.%C" 2>&1 | tail -50 >>"$LOG"
RC=$?

chown -R 1000:root "$DEST" 2>/dev/null || true
chmod -R u+rwX,go+rX "$DEST" 2>/dev/null || true
IMG_N=$(find "$DEST" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' \) 2>/dev/null | wc -l)
VID_N=$(find "$DEST" -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.avi' \) 2>/dev/null | wc -l)
log "相机抓取完成 rc=$RC  图片 ${IMG_N} 张 / 视频 ${VID_N} 个 -> $DEST"
du -sh "$DEST" 2>/dev/null >>"$LOG"
log "===== 相机任务结束 ====="
exit 0
EOCAM
chmod 0755 "$CAM_BIN"
}

# ------------------------------ systemd / udev -------------------------------
write_units() {
cat > "$SVC" <<'EOSVC'
[Unit]
Description=USB/SD auto backup (%I)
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

cat > "$CAM_SVC" <<'EOCAMSVC'
[Unit]
Description=Camera PTP auto import
After=local-fs.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/usb-camera-import.sh
Nice=15
IOSchedulingClass=idle
TimeoutStartSec=0
StandardOutput=append:/var/log/usb-backup.log
StandardError=append:/var/log/usb-backup.log
EOCAMSVC

cat > "$RULE" <<'EORULE'
# ---- 1. U盘 / USB读卡器（sd*）----
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[b-z][0-9]*", TAG+="systemd", \
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"

# ---- 2. 板载读卡器 / 内置 SD 卡槽（mmcblk*，脚本内部会排除系统盘）----
ACTION=="add", SUBSYSTEM=="block", KERNEL=="mmcblk[0-9]p[0-9]*", TAG+="systemd", \
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"

# ---- 3. 相机 USB 直连（PTP/MTP，由 gphoto2 识别并打上 ID_GPHOTO2）----
ACTION=="add", SUBSYSTEM=="usb", ENV{ID_GPHOTO2}=="1", TAG+="systemd", \
  ENV{SYSTEMD_WANTS}+="usb-camera-import.service"
EORULE
}

echo "== 1/6 安装依赖 =="
PKGS=()
for p in rsync ntfs-3g exfatprogs gphoto2; do
    dpkg -s "$p" >/dev/null 2>&1 || PKGS+=("$p")
done
if [ ${#PKGS[@]} -gt 0 ]; then
    echo "  安装: ${PKGS[*]}"
    apt-get update -qq 2>/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${PKGS[@]}" 2>&1 | tail -5 \
      || echo "  ! 部分依赖安装失败"
else
    echo "  依赖齐全"
fi
command -v rsync >/dev/null || { echo "rsync 缺失，中止"; exit 1; }
command -v gphoto2 >/dev/null && echo "  gphoto2: $(gphoto2 --version 2>/dev/null | head -1)" || echo "  ! gphoto2 未装成功，相机直连不可用"

echo "== 2/6 写入块设备备份脚本 =="
write_bin
echo "  $BIN"

echo "== 3/6 写入相机抓取脚本 =="
write_cam_bin
echo "  $CAM_BIN"

echo "== 4/6 写入 systemd 单元 =="
write_units
systemctl daemon-reload
echo "  $SVC"
echo "  $CAM_SVC"

echo "== 5/6 写入 udev 规则 =="
cat "$RULE" >/dev/null 2>&1 || write_units
cat "$RULE"
udevadm control --reload-rules
echo "  $RULE"

echo "== 6/6 自检 =="
mkdir -p /mnt/usb-autobackup
touch "$LOG"; chmod 0644 "$LOG"
for c in blkid mountpoint rsync flock lsblk gphoto2; do
    printf '  %-12s %s\n' "$c" "$(command -v $c || echo '缺失')"
done
echo "  系统分区: $(findmnt -no SOURCE /)  /boot: $(findmnt -no SOURCE /boot 2>/dev/null)"
echo "  存储空间: $(for c in /vol1 /vol2 /vol3 /volume1; do [ -d "$c" ] && echo -n "$c "; done)"
echo
echo "=============================================="
echo " v3 部署完成。支持："
echo "   · USB 读卡器 + SD/TF 卡    → sdb1 等"
echo "   · 板载读卡器                → mmcblk*（自动排除系统盘）"
echo "   · 相机 USB 直连             → gphoto2 抓取 PTP"
echo " 备份到: /vol1/1000/Photos/U盘导入/<卷标>/"
echo " 看进度: tail -f /var/log/usb-backup.log"
echo "=============================================="
