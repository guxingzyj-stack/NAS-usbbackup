#!/usr/bin/env bash
# =============================================================================
#  v5：修复「同一张卡因设备名变化被备份成多个目录」
#    根因：目录名优先用设备名(sdb1/sdc1)，换口或重插设备名一变就新建目录
#    修法：先按 UUID 在目标根目录全局搜索 .usb-autobackup-id，命中即复用
#    同时合并已产生的重复目录
# =============================================================================
set -uo pipefail

BIN=/usr/local/sbin/usb-backup.sh
LOG=/vol1/1000/Photos/_v5.txt
exec > "$LOG" 2>&1

MEDIA_ROOT="/vol1/1000/Photos/U盘导入"
OTHER_ROOT="/vol1/1000/U盘备份"

echo "############ v5 修复 ############"
date

# ---------------------------------------------------------------- 1. 诊断
echo
echo "=== 1. 现有目录与 UUID 指纹 ==="
for root in "$MEDIA_ROOT" "$OTHER_ROOT"; do
    echo "## $root"
    [ -d "$root" ] || { echo "  (不存在)"; continue; }
    for d in "$root"/*/; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        id=$(cat "${d%/}/.usb-autobackup-id" 2>/dev/null || echo "(无标记)")
        n=$(find "$d" -type f 2>/dev/null | wc -l)
        sz=$(du -sh "$d" 2>/dev/null | cut -f1)
        echo "  - $name | UUID标记=$id | 文件 $n 个 | $sz"
    done
done

# ---------------------------------------------------------- 2. 合并重复目录
echo
echo "=== 2. 合并同 UUID 的重复目录（保留文件最多的那个）==="
merge_dupes() {
    local root="$1"
    [ -d "$root" ] || return 0
    local -A seen
    for d in "$root"/*/; do
        [ -d "$d" ] || continue
        local dir="${d%/}"
        local name; name=$(basename "$dir")
        local id; id=$(cat "$dir/.usb-autobackup-id" 2>/dev/null || true)
        [ -z "$id" ] && { echo "  跳过 $name（无 UUID 标记）"; continue; }

        if [ -n "${seen[$id]:-}" ]; then
            local keeper="${seen[$id]}"
            local a b
            a=$(find "$keeper" -type f 2>/dev/null | wc -l)
            b=$(find "$dir" -type f 2>/dev/null | wc -l)
            echo "  UUID $id 重复：$name($b 文件) 与 $(basename "$keeper")($a 文件)"
            if [ "$b" -gt "$a" ]; then
                echo "    -> 以 $name 为主，合并另一个进来"
                rsync -a --ignore-existing "$keeper/" "$dir/" 2>/dev/null
                rm -rf "$keeper"
                seen[$id]="$dir"
            else
                echo "    -> 以 $(basename "$keeper") 为主，合并 $name 进来"
                rsync -a --ignore-existing "$dir/" "$keeper/" 2>/dev/null
                rm -rf "$dir"
            fi
        else
            seen[$id]="$dir"
        fi
    done
}

echo "--- 相册目录 ---"
merge_dupes "$MEDIA_ROOT"
echo "--- 备份目录 ---"
merge_dupes "$OTHER_ROOT"

# ------------------------------------------------------------ 3. 写入新脚本
echo
echo "=== 3. 写入按 UUID 复用目录的 v5 脚本 ==="
cat > "$BIN" <<'EOSCRIPT'
#!/usr/bin/env bash
# U盘/读卡器/SD卡 自动备份 v5
#   媒体 -> Photos/U盘导入/<目录>/   其它 -> U盘备份/<目录>/
#   目录按 UUID 复用，设备名变化不会重复建目录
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

# ---------- 排除 NAS 系统盘 ----------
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
log "媒体 $MEDIA_ROOT / 其它 $OTHER_ROOT (剩余 ${FREE_MB}MB)"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | LC_ALL=C tr -c 'A-Za-z0-9._-\n' '_' | cut -c1-40)
[ -z "$SAFE" ] && SAFE="${KNAME}"

# ---------- 核心：按 UUID 全局查找已有目录（关键修复）----------
find_existing() {
    local root="$1" uuid="$2" d prev
    [ -n "${uuid:-}" ] || return 1
    for d in "$root"/*/; do
        [ -d "$d" ] || continue
        if [ -f "${d%/}/.usb-autobackup-id" ]; then
            prev=$(cat "${d%/}/.usb-autobackup-id" 2>/dev/null || true)
            if [ "$prev" = "$uuid" ]; then
                echo "${d%/}"
                return 0
            fi
        fi
    done
    return 1
}

pick_new() {
    local root="$1" name="$2"
    local t="$root/$name" i=1
    # 名字被别的设备占用就加后缀，绝不覆盖
    while [ -d "$t" ] && [ -f "$t/.usb-autobackup-id" ] && \
          [ "$(cat "$t/.usb-autobackup-id" 2>/dev/null || true)" != "${UUID:-$KNAME}" ]; do
        i=$((i+1))
        if [ -n "${UUID:-}" ]; then
            t="$root/${name}_${UUID:0:8}"
        else
            t="$root/${name}_$i"
        fi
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

# ---------- 挂载 ----------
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
    [ "$ok" = "0" ] && { log "只读挂载失败，改默认"; mount "$DEV" "$MP" 2>>"$LOG" || { log "挂载失败"; exit 1; }; }
    WE_MOUNTED=1; log "挂载 $DEV -> $MP"
fi

# ---------- 媒体清单 ----------
MEDIA_EXT="jpg jpeg png gif bmp webp heic heif avif tif tiff svg dng cr2 cr3 nef arw raf orf rw2 pef srw raw mov mp4 m4v avi mkv mts m2ts mpg mpeg 3gp wmv flv webm insv"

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

log "【媒体】 $MP/ -> $MEDIA_TARGET/"
rsync "${BASE[@]}" -m "${INC[@]}" "$MP/" "$MEDIA_TARGET/" 2>>"$LOG"; RC1=$?

log "【其它】 $MP/ -> $OTHER_TARGET/"
rsync "${BASE[@]}" -m "${EXC[@]}" "$MP/" "$OTHER_TARGET/" 2>>"$LOG"; RC2=$?

chown -R 1000:root "$MEDIA_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$MEDIA_TARGET" 2>/dev/null || true
chown -R 1000:root "$OTHER_TARGET" 2>/dev/null || true
chmod -R u+rwX,go+rX "$OTHER_TARGET" 2>/dev/null || true

{
  echo "finished_at=$(date '+%F %T')"
  echo "source=$DEV"
  echo "dir=$MEDIA_TARGET"
  echo "uuid=${UUID:-}"
  echo "media_rc=$RC1"
  echo "other_rc=$RC2"
} >"$MEDIA_TARGET/.last-backup"

IMG_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' -o -iname '*.dng' -o -iname '*.cr2' -o -iname '*.cr3' -o -iname '*.nef' -o -iname '*.arw' -o -iname '*.raf' -o -iname '*.orf' \) 2>/dev/null | wc -l)
VID_N=$(find "$MEDIA_TARGET" -type f \( -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.avi' -o -iname '*.mkv' -o -iname '*.insv' \) 2>/dev/null | wc -l)
OTH_N=$(find "$OTHER_TARGET" -type f 2>/dev/null | wc -l)
log "完成 media_rc=$RC1 other_rc=$RC2 | 图片${IMG_N} 视频${VID_N} | 其它${OTH_N}"
log "  相册: $MEDIA_TARGET"
log "  备份: $OTHER_TARGET"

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
grep -n 'find_existing\|pick_new' "$BIN" | head -8

# --------------------------------------------------------- 4. 合并后状态
echo
echo "=== 4. 处理后的目录 ==="
for root in "$MEDIA_ROOT" "$OTHER_ROOT"; do
    echo "## $root"
    [ -d "$root" ] || { echo "  (不存在)"; continue; }
    for d in "$root"/*/; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        id=$(cat "${d%/}/.usb-autobackup-id" 2>/dev/null || echo "(无)")
        n=$(find "$d" -type f 2>/dev/null | wc -l)
        sz=$(du -sh "$d" 2>/dev/null | cut -f1)
        echo "  - $name | UUID=$id | 文件 $n | $sz"
    done
done

echo
echo "=== 5. 清理空目录 ==="
find "$MEDIA_ROOT" -mindepth 1 -type d -empty -delete 2>/dev/null
echo "done"

echo
echo "=== 6. 磁盘 ==="
df -h /vol1 | tail -1

echo
echo "############ v5 完成 ############"
