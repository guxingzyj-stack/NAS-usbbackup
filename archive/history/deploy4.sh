#!/usr/bin/env bash
# =============================================================================
#  v4：媒体文件与普通文件分流
#    图片/视频  ->  /vol1/1000/Photos/U盘导入/<卷标>/      （进相册）
#    其它全部    ->  /vol1/1000/U盘备份/<卷标>/            （只在文件管理器可见）
#  同时迁移 v3 遗留的错位目录，并清理相册里的空文件夹
# =============================================================================
set -uo pipefail

BIN=/usr/local/sbin/usb-backup.sh
LOG=/vol1/1000/Photos/_v4.txt
exec > "$LOG" 2>&1

MEDIA_ROOT="/vol1/1000/Photos/U盘导入"
OTHER_ROOT="/vol1/1000/U盘备份"

echo "############ v4 部署 ############"
date

# ------------------------------------------------------------------ 1. 新脚本
echo
echo "=== 1. 写入媒体分流版备份脚本 ==="
cat > "$BIN" <<'EOSCRIPT'
#!/usr/bin/env bash
# U盘/读卡器/SD卡 自动备份：媒体进相册，其它进备份区
set -uo pipefail
KNAME="${1:-}"
LOG=/var/log/usb-backup.log
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# ======= 可调参数 =======
MEDIA_ROOT_NAME="1000/Photos/U盘导入"
OTHER_ROOT_NAME="1000/U盘备份"
COPY_ONLY_NEW=1
UMOUNT_AFTER=1
NTFS_RW=0
MIN_FREE_MB=1024
VERIFY=0
# ========================

mkdir -p "$RUN"
exec 9>"$RUN/lock-$KNAME"
flock -w 1800 9 || { echo "[$(date '+%F %T')] 锁超时，跳过 $DEV" >>"$LOG"; exit 0; }
log(){ echo "[$(date '+%F %T')] $*" >>"$LOG"; }

[ -n "$KNAME" ] || { log "缺少设备参数"; exit 1; }
[ -b "$DEV" ]  || { log "$DEV 不是块设备"; exit 1; }

# ---------- 排除 NAS 自身系统盘 ----------
ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null | head -n1)
BOOT_SRC=$(findmnt -no SOURCE /boot 2>/dev/null | head -n1)
if [ "$DEV" = "${ROOT_SRC:-}" ] || [ "$DEV" = "${BOOT_SRC:-}" ]; then
    log "!! $DEV 是系统分区，拒绝"; exit 0
fi
ROOT_DISK=$(basename "$(readlink -f /sys/class/block/"$(basename "${ROOT_SRC:-mmcblk1p2}")"/.. 2>/dev/null)" 2>/dev/null)
if [ -n "${ROOT_DISK:-}" ]; then
    case "$KNAME" in "$ROOT_DISK"*) log "!! $DEV 在系统盘 $ROOT_DISK 上，跳过"; exit 0 ;; esac
fi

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

case "${FSTYPE,,}" in
    ptp|mtp)
        log "相机 PTP 设备，转交 usb-camera-import.sh"
        [ -x /usr/local/sbin/usb-camera-import.sh ] && exec /usr/local/sbin/usb-camera-import.sh
        exit 0 ;;
    ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
        log "非可备份文件系统($FSTYPE)，跳过"; exit 0 ;;
esac

SIZE_B=$(lsblk -bno SIZE "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${SIZE_B:-}" ] && [ "${SIZE_B:-0}" -lt 67108864 ]; then
    log "分区仅 $((SIZE_B/1048576))MB，跳过"; exit 0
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
    VOL=$(detect_dest); [ -n "${VOL:-}" ] && break; sleep 1
done
[ -n "${VOL:-}" ] || { log "等 90 秒无存储空间，放弃"; exit 1; }

MEDIA_ROOT="$VOL/$MEDIA_ROOT_NAME"
OTHER_ROOT="$VOL/$OTHER_ROOT_NAME"
mkdir -p "$MEDIA_ROOT" "$OTHER_ROOT" || { log "无法创建目标目录"; exit 1; }

FREE_MB=$(df -Pm "$MEDIA_ROOT" | awk 'NR==2{print $4}')
[ "${FREE_MB:-0}" -ge "$MIN_FREE_MB" ] || { log "剩余 ${FREE_MB}MB 不足"; exit 1; }
log "媒体目录 $MEDIA_ROOT / 普通目录 $OTHER_ROOT (剩余 ${FREE_MB}MB)"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | LC_ALL=C tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

WE_MOUNTED=0
EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"; log "复用系统挂载点 $MP"
elif mountpoint -q "/mnt/usb-autobackup/$SAFE" 2>/dev/null; then
    MP="/mnt/usb-autobackup/$SAFE"; log "复用已有挂载 $MP"
else
    MP="/mnt/usb-autobackup/$SAFE"; mkdir -p "$MP"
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
    [ "$ok" = "0" ] && { log "只读挂载失败，改默认参数"; mount "$DEV" "$MP" 2>>"$LOG" || { log "挂载失败"; exit 1; }; }
    WE_MOUNTED=1; log "挂载 $DEV -> $MP"
fi

# ---------- 目标目录（同卷标不同设备自动分开）----------
pick_target(){
    local root="$1" name="$2"
    local t="$root/$name"
    mkdir -p "$t"
    if [ -f "$t/.usb-autobackup-id" ]; then
        local prev; prev=$(cat "$t/.usb-autobackup-id" 2>/dev/null || true)
        if [ -n "${prev:-}" ] && [ "$prev" != "${UUID:-$KNAME}" ]; then
            t="$root/${name}_${UUID:0:8}"; mkdir -p "$t"
        fi
    fi
    printf '%s\n' "${UUID:-$KNAME}" > "$t/.usb-autobackup-id"
    echo "$t"
}
MEDIA_TARGET=$(pick_target "$MEDIA_ROOT" "$SAFE")
OTHER_TARGET=$(pick_target "$OTHER_ROOT" "$SAFE")

# ---------- 媒体扩展名清单 ----------
MEDIA_EXT="jpg jpeg png gif bmp webp heic heif avif tif tiff svg dng cr2 cr3 nef arw raf orf rw2 pef srw raw mov mp4 m4v avi mkv mts m2ts mpg mpeg 3gp wmv flv webm insv lrv"

BASE=(-rltD --no-perms --no-owner --no-group --human-readable --stats
      --exclude=System\ Volume\ Information/
      --exclude=\$RECYCLE.BIN/
      --exclude=.Trashes/ --exclude=.Spotlight-V100/ --exclude=.fseventsd/
      --exclude=lost+found/ --exclude=.DS_Store
      --exclude=*.THM --exclude=*.thm --exclude=*.LRV --exclude=*.lrv)
[ "${VERIFY:-0}" = "1" ] && BASE+=(--checksum)

INC=(--include='*/')
EXC=()
for e in $MEDIA_EXT; do
    INC+=(--include="*.${e}" --include="*.${e^^}")
    EXC+=(--exclude="*.${e}" --exclude="*.${e^^}")
done
INC+=(--exclude='*')

# ---------- 第一遍：媒体 -> 相册目录 ----------
log "【媒体】 $MP/ -> $MEDIA_TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${BASE[@]}" -m "${INC[@]}" "$MP/" "$MEDIA_TARGET/" 2>>"$LOG"; RC1=$?
else
    log "缺 rsync"; RC1=1
fi

# ---------- 第二遍：非媒体 -> 备份区 ----------
log "【其它】 $MP/ -> $OTHER_TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${BASE[@]}" -m "${EXC[@]}" "$MP/" "$OTHER_TARGET/" 2>>"$LOG"; RC2=$?
else
    RC2=1
fi

# ---------- 权限 ----------
chown -R 1000:root "$MEDIA_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$MEDIA_TARGET" 2>/dev/null || true
chown -R 1000:root "$OTHER_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$OTHER_TARGET" 2>/dev/null || true

{
  echo "finished_at=$(date '+%F %T')"
  echo "source=$DEV"
  echo "label=$SAFE"
  echo "uuid=${UUID:-}"
  echo "media_rc=$RC1"
  echo "other_rc=$RC2"
} >"$MEDIA_TARGET/.last-backup"

IMG_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.orf' \) 2>/dev/null | wc -l)
VID_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.avi' -o -iname '*.mkv' -o -iname '*.insv' \) 2>/dev/null | wc -l)
OTH_N=$(find "$OTHER_TARGET" -type f 2>/dev/null | wc -l)
log "完成 media_rc=$RC1 other_rc=$RC2 | 相册: 图片${IMG_N} 视频${VID_N} | 备份区: 其它文件${OTH_N}"
log "  相册目录: $MEDIA_TARGET"
log "  备份目录: $OTHER_TARGET"

sync
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        log "已卸载 $MP，可拔卡"; rmdir "$MP" 2>/dev/null
    else
        log "卸载失败（占用中）: $MP"
    fi
fi
log "===== 结束 ====="
exit 0
EOSCRIPT
chmod 0755 "$BIN"
echo "  已写入 $BIN"
grep -n 'MEDIA_ROOT_NAME\|OTHER_ROOT_NAME' "$BIN"

# ------------------------------------------------------- 2. 迁移 v3 遗留目录
echo
echo "=== 2. 迁移 Photos 里的非媒体目录到 U盘备份 ==="
mkdir -p "$OTHER_ROOT"
if [ -d "$MEDIA_ROOT" ]; then
    echo "--- 迁移前 ---"
    ls -la "$MEDIA_ROOT"
    for d in "$MEDIA_ROOT"/*/; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        # 统计该目录下的媒体数量
        n=$(find "$d" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' \
              -o -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.avi' -o -iname '*.mkv' \
              -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' \) 2>/dev/null | wc -l)
        echo "  候选 $name : 媒体文件 $n 个"
        if [ "$n" -eq 0 ]; then
            echo "    -> 无媒体，整个移到 U盘备份/"
            mkdir -p "$OTHER_ROOT/$name"
            mv "$d"/* "$OTHER_ROOT/$name"/ 2>/dev/null
            rm -rf "$d" 2>/dev/null
        fi
    done

    # 有媒体的目录里，把纯非媒体的子目录也挪走
    for d in "$MEDIA_ROOT"/*/; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        for sub in "$d"*/; do
            [ -d "$sub" ] || continue
            sname=$(basename "$sub")
            case "${sname^^}" in
                XBJDATA*|XBJDATAS*|INS_PRINTER*|MISC*|PS5*|SYSTEM\ VOLUME*) ;;
                *) continue ;;
            esac
            sn=$(find "$sub" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.mp4' -o -iname '*.mov' \) 2>/dev/null | wc -l)
            if [ "$sn" -eq 0 ]; then
                echo "    子目录 $name/$sname 无媒体，移走"
                mkdir -p "$OTHER_ROOT/$name"
                mv "$sub" "$OTHER_ROOT/$name"/ 2>/dev/null
            fi
        done
    done

    echo "--- 迁移后 Photos/U盘导入 ---"
    ls -la "$MEDIA_ROOT"
fi

# ------------------------------------------------------- 3. 清理空目录
echo
echo "=== 3. 清理相册目录里的空文件夹 ==="
find "$MEDIA_ROOT" -mindepth 1 -type d -empty -delete 2>/dev/null
echo "剩余结构:"
find "$MEDIA_ROOT" -maxdepth 3 -type d 2>/dev/null | sed "s|$MEDIA_ROOT|Photos/U盘导入|"

echo
echo "=== 4. 备份区结构 ==="
find "$OTHER_ROOT" -maxdepth 2 -type d 2>/dev/null | sed "s|$OTHER_ROOT|U盘备份|"

echo
echo "=== 5. 服务与规则自检 ==="
systemctl list-units 'usb-autobackup*' --all --no-pager 2>/dev/null | head -6
echo "--- udev 规则 ---"
cat /etc/udev/rules.d/90-usb-autobackup.rules

echo
echo "=== 6. 磁盘 ==="
df -h /vol1 | tail -1

echo
echo "############ v4 完成 ############"
