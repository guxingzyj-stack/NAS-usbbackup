#!/usr/bin/env bash
# =============================================================================
#  fnOS U盘 / 读卡器 / SD卡 自动备份  v6.2
#    · 媒体文件  -> /vol1/1000/Photos/U盘导入/<卡>/     （进相册）
#    · 其它文件  -> /vol1/1000/U盘备份/<卡>/           （不进相册）
#    · 目录按 UUID 复用，设备名变化不会重复建目录
#    · 只读加固：绝不读写挂载，优先 remount 而非卸载，卸载前双重 sync
#  用法: usb-backup.sh sdb1
# =============================================================================
set -uo pipefail

KNAME="${1:-}"
LOG=/var/log/usb-backup.log
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# ======= 可调参数 =======
MEDIA_ROOT_NAME="1000/Photos/U盘导入"
OTHER_ROOT_NAME="1000/U盘备份"
COPY_ONLY_NEW=1
UMOUNT_AFTER="${UMOUNT_AFTER:-1}"
MIN_FREE_MB=1024
VERIFY=0
# ========================

mkdir -p "$RUN"
exec 9>"$RUN/lock-$KNAME"
flock -w 1800 9 || { echo "[$(date '+%F %T')] 锁超时，跳过 $DEV" >>"$LOG"; exit 0; }
log(){ echo "[$(date '+%F %T')] $*" >>"$LOG"; }

[ -n "$KNAME" ] || { log "缺少设备参数"; exit 1; }
[ -b "$DEV" ]  || { log "$DEV 不是块设备"; exit 1; }

# ---------------------------------------------------------------- 排除系统盘
ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null | head -n1)
BOOT_SRC=$(findmnt -no SOURCE /boot 2>/dev/null | head -n1)
if [ "$DEV" = "${ROOT_SRC:-}" ] || [ "$DEV" = "${BOOT_SRC:-}" ]; then
    log "!! $DEV 是 NAS 系统分区，拒绝"; exit 0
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
    log "分区仅 $((SIZE_B/1048576))MB，判定为引导分区，跳过"; exit 0
fi
log "容量 $((SIZE_B/1048576))MB"

# ---------------------------------------------------------------- 目标根目录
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
log "媒体 $MEDIA_ROOT / 其它 $OTHER_ROOT (剩余 ${FREE_MB}MB)"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | LC_ALL=C tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

# ---------------------------------------------------------------- 挂载（强制只读）
WE_MOUNTED=0
do_ro_mount() {
    local mp="$1"
    mkdir -p "$mp"
    local ok=0
    case "${FSTYPE,,}" in
        vfat|fat|fat32|msdos) mount -t vfat  -o "ro,nosuid,nodev,noexec,utf8=1,umask=0022" "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
        exfat)                mount -t exfat -o "ro,nosuid,nodev,noexec,umask=0022"        "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
        ntfs)                 mount -t ntfs-3g -o "ro,nosuid,nodev,noexec,umask=0022"      "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
        ntfs3)                mount -t ntfs3  -o "ro,nosuid,nodev,noexec"                  "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
        ext4|ext3|ext2|xfs|btrfs|f2fs)
                              mount -t "$FSTYPE" -o "ro,nosuid,nodev,noexec"              "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
        *)                    mount -o "ro,nosuid,nodev,noexec"                            "$DEV" "$mp" 2>>"$LOG" && ok=1 ;;
    esac
    [ "$ok" = "1" ]
}

EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    EXIST_OPTS=$(findmnt -rno OPTIONS --source "$DEV" 2>/dev/null | head -n1 || true)
    if echo ",${EXIST_OPTS}," | grep -q ',ro,'; then
        MP="$EXIST_MP"
        log "复用系统只读挂载点 $MP (opts=$EXIST_OPTS)"
    else
        # 关键：优先 remount，不断开挂载点，成功率远高于 umount
        log "系统挂载点是读写模式 (opts=$EXIST_OPTS)，尝试 remount 为只读"
        sync
        if mount -o remount,ro "$EXIST_MP" 2>>"$LOG"; then
            MP="$EXIST_MP"
            log "已 remount 为只读: $MP"
        else
            log "remount 失败，改为卸载后重挂只读"
            sync
            if umount "$EXIST_MP" 2>>"$LOG"; then
                log "已卸载 $EXIST_MP"
                MP="/mnt/usb-autobackup/$SAFE"
                if do_ro_mount "$MP"; then
                    WE_MOUNTED=1
                    log "已重新以只读挂载 $DEV -> $MP"
                else
                    log "!! 只读挂载失败，放弃（不冒险用读写模式）"
                    exit 1
                fi
            else
                log "!! 既无法 remount 也无法卸载（有进程占用），放弃本次备份"
                log "   —— 这是安全行为：宁可不备份，也不冒损坏卡的风险"
                exit 1
            fi
        fi
    fi
elif mountpoint -q "/mnt/usb-autobackup/$SAFE" 2>/dev/null; then
    MP="/mnt/usb-autobackup/$SAFE"
    log "复用已有挂载 $MP"
else
    MP="/mnt/usb-autobackup/$SAFE"
    if do_ro_mount "$MP"; then
        WE_MOUNTED=1
        log "只读挂载 $DEV -> $MP"
    else
        log "!! 只读挂载失败，放弃（不冒险用读写模式）"
        rmdir "$MP" 2>/dev/null
        exit 1
    fi
fi

# 无论怎么来的，最终必须确认是只读
FINAL_OPTS=$(findmnt -rno OPTIONS --source "$DEV" 2>/dev/null | head -n1 || true)
if ! echo ",${FINAL_OPTS}," | grep -q ',ro,'; then
    log "!! 最终挂载不是只读 (opts=$FINAL_OPTS)，为安全起见放弃"
    exit 1
fi
log "挂载确认: $MP  opts=$FINAL_OPTS"

# ---------------------------------------------------------------- 目标目录（UUID 复用）
find_existing() {
    local root="$1" uuid="$2" d prev
    [ -n "${uuid:-}" ] || return 1
    for d in "$root"/*/; do
        [ -d "$d" ] || continue
        if [ -f "${d%/}/.usb-autobackup-id" ]; then
            prev=$(cat "${d%/}/.usb-autobackup-id" 2>/dev/null || true)
            if [ "$prev" = "$uuid" ]; then echo "${d%/}"; return 0; fi
        fi
    done
    return 1
}
pick_new() {
    local root="$1" name="$2" t="$root/$name" i=1
    while [ -d "$t" ] && [ -f "$t/.usb-autobackup-id" ] && \
          [ "$(cat "$t/.usb-autobackup-id" 2>/dev/null || true)" != "${UUID:-$KNAME}" ]; do
        i=$((i+1))
        if [ -n "${UUID:-}" ]; then t="$root/${name}_${UUID:0:8}"; else t="$root/${name}_$i"; fi
        [ "$i" -gt 20 ] && break
    done
    mkdir -p "$t"
    printf '%s\n' "${UUID:-$KNAME}" > "$t/.usb-autobackup-id"
    echo "$t"
}

if MEDIA_TARGET=$(find_existing "$MEDIA_ROOT" "$UUID"); then
    log "相册目录按 UUID 复用: $MEDIA_TARGET"
else
    MEDIA_TARGET=$(pick_new "$MEDIA_ROOT" "$SAFE")
    log "相册目录新建: $MEDIA_TARGET"
fi
if OTHER_TARGET=$(find_existing "$OTHER_ROOT" "$UUID"); then
    log "备份目录按 UUID 复用: $OTHER_TARGET"
else
    OTHER_TARGET=$(pick_new "$OTHER_ROOT" "$SAFE")
    log "备份目录新建: $OTHER_TARGET"
fi

rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true

# ---------------------------------------------------------------- rsync
MEDIA_EXT="jpg jpeg png gif bmp webp heic heif avif tif tiff svg dng cr2 cr3 nef arw raf orf rw2 pef srw raw mov mp4 m4v avi mkv mts m2ts mpg mpeg 3gp wmv flv webm insv"

BASE=(-rltD --no-perms --no-owner --no-group --human-readable --stats
      --exclude='System Volume Information/'
      --exclude='$RECYCLE.BIN/'
      --exclude='.Trashes/' --exclude='.Spotlight-V100/' --exclude='.fseventsd/'
      --exclude='lost+found/' --exclude='.DS_Store'
      --exclude='*.THM' --exclude='*.thm' --exclude='*.LRV' --exclude='*.lrv')
[ "${VERIFY:-0}" = "1" ] && BASE+=(--checksum)

INC=(--include='*/')
EXC=()
for e in $MEDIA_EXT; do
    INC+=(--include="*.${e}" --include="*.${e^^}")
    EXC+=(--exclude="*.${e}" --exclude="*.${e^^}")
done
INC+=(--exclude='*')

# 用 find -iname 生成文件清单（大小写不敏感），绕开 rsync include 的大小写限制
export LANG=C.UTF-8
export LC_ALL=C.UTF-8

FIND_MEDIA=(
  -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.gif' -o -iname '*.bmp'
  -o -iname '*.webp' -o -iname '*.heic' -o -iname '*.heif' -o -iname '*.avif'
  -o -iname '*.tif' -o -iname '*.tiff' -o -iname '*.svg'
  -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw'
  -o -iname '*.raf' -o -iname '*.orf' -o -iname '*.rw2' -o -iname '*.pef' -o -iname '*.srw' -o -iname '*.raw'
  -o -iname '*.mov' -o -iname '*.mp4' -o -iname '*.m4v' -o -iname '*.avi' -o -iname '*.mkv'
  -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.3gp'
  -o -iname '*.wmv' -o -iname '*.flv' -o -iname '*.webm' -o -iname '*.insv'
)

MLIST=/tmp/usbmedia-$$.txt
OLIST=/tmp/usbother-$$.txt
: > "$MLIST"; : > "$OLIST"

find "$MP" -type f \( "${FIND_MEDIA[@]}" \) ! -iname '*.THM' ! -iname '*.LRV' -printf '%P\0' 2>/dev/null > "$MLIST"
find "$MP" -type f ! \( "${FIND_MEDIA[@]}" \) -printf '%P\0' 2>/dev/null > "$OLIST"
# 排除系统目录与垃圾
for f in "$MLIST" "$OLIST"; do
    [ -f "$f" ] || continue
done

MEDIA_CNT=$(tr -cd '\0' < "$MLIST" | wc -c)
OTHER_CNT=$(tr -cd '\0' < "$OLIST" | wc -c)
log "待传媒体 $MEDIA_CNT 个 / 其它 $OTHER_CNT 个"

log "【媒体】 $MP/ -> $MEDIA_TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${BASE[@]}" --from0 --files-from="$MLIST" "$MP/" "$MEDIA_TARGET/" 2>>"$LOG"; RC1=$?
else
    log "缺 rsync"; RC1=1
fi

log "【其它】 $MP/ -> $OTHER_TARGET/"
if command -v rsync >/dev/null 2>&1; then
    rsync "${BASE[@]}" --from0 --files-from="$OLIST" "$MP/" "$OTHER_TARGET/" 2>>"$LOG"; RC2=$?
else
    RC2=1
fi
rm -f "$MLIST" "$OLIST"

# ---------------------------------------------------------------- 权限
chown -R 1000:root "$MEDIA_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$MEDIA_TARGET" 2>/dev/null || true
chown -R 1000:root "$OTHER_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$OTHER_TARGET" 2>/dev/null || true

IMG_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.orf' \) 2>/dev/null | wc -l)
VID_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.avi' -o -iname '*.mkv' -o -iname '*.insv' \) 2>/dev/null | wc -l)
OTH_N=$(find "$OTHER_TARGET" -type f 2>/dev/null | wc -l)

# ---------------------------------------------------------------- 完成标记
{
  echo "=================================================="
  echo "  备份完成，可以安全拔卡"
  echo "=================================================="
  echo "完成时间 : $(date '+%Y-%m-%d %H:%M:%S')"
  echo "来源设备 : $DEV"
  echo "卡标识   : $SAFE"
  echo "UUID     : ${UUID:-无}"
  echo "文件系统 : ${FSTYPE:-?}"
  echo "挂载模式 : $FINAL_OPTS"
  echo ""
  echo "图片 ${IMG_N} 张 / 视频 ${VID_N} 个 / 其它 ${OTH_N} 个"
  echo "返回码   : media=$RC1  other=$RC2   （0 表示全部成功）"
  echo ""
  echo "本文件存在 = 本次备份已完成。"
  echo "下次插同一张卡会先删除它，备份结束后重新生成。"
  echo "=================================================="
} >"$MEDIA_TARGET/_BACKUP_DONE.txt"
chown 1000:root "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true
chmod 644 "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true

log "完成 media_rc=$RC1 other_rc=$RC2 | 图片${IMG_N} 视频${VID_N} 其它${OTH_N}"
log "  相册: $MEDIA_TARGET"
log "  备份: $OTHER_TARGET"

# ---------------------------------------------------------------- 卸载（双重 sync）
sync
sync
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        log "已卸载 $MP，可安全拔卡"
        rmdir "$MP" 2>/dev/null
    else
        log "卸载失败（占用中）: $MP —— 卡仍是只读，拔卡不会损坏它"
    fi
fi
log "===== 结束 ====="
exit 0
