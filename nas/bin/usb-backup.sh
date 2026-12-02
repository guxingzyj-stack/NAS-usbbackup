#!/usr/bin/env bash
# =============================================================================
#  fnOS U盘 / 读卡器 / SD卡 自动备份  v7.2.3 (商用加固内核)
#    · 媒体文件  -> /vol1/1000/Photos/U盘导入/<卡>/     （进相册）
#    · 其它文件  -> /vol1/1000/U盘备份/<卡>/           （不进相册）
#    · 核心保障：
#        1. 块设备层只读保护（udev 65 前置 blockdev --setro）
#        2. 三级防并发锁（设备名锁 + UUID 排他锁 + 全局 USB 传输串行槽位）
#        3. 增量空间预检（rsync --dry-run 精确计算待传字节 + 安全水位保护）
#        4. 半成品隔离（--partial-dir=.rsync-partial，绝不向相册暴露残缺视频）
#        5. 安全与性能（--safe-links 防软链接逃逸，内联 --chown/--chmod 免全盘递归）
#        6. 实时状态（_BACKUP_RUNNING.txt）+ 诚实回执 + 可选 Webhook 推送
#  用法: usb-backup.sh sdb1
# =============================================================================
set -uo pipefail

KNAME="${1:-}"
DEV="/dev/${KNAME}"
RUN=/run/usb-autobackup

# 保存调用方传入的环境变量覆盖项（优先级高于配置文件）
_ENV_MEDIA_ROOT_NAME="${MEDIA_ROOT_NAME:-}"
_ENV_OTHER_ROOT_NAME="${OTHER_ROOT_NAME:-}"
_ENV_TARGET_UID="${TARGET_UID:-}"
_ENV_TARGET_GID="${TARGET_GID:-}"
_ENV_MIN_FREE_MB="${MIN_FREE_MB:-}"
_ENV_VERIFY="${VERIFY:-}"
_ENV_FORCE_BLOCK_RO="${FORCE_BLOCK_RO:-}"
_ENV_RSYNC_BWLIMIT="${RSYNC_BWLIMIT:-}"
_ENV_RSYNC_TIMEOUT="${RSYNC_TIMEOUT:-}"
_ENV_UMOUNT_AFTER="${UMOUNT_AFTER:-}"
_ENV_LOCK_WAIT="${LOCK_WAIT:-}"
_ENV_NOTIFY_WEBHOOK_URL="${NOTIFY_WEBHOOK_URL:-}"
_ENV_LOG_FILE="${LOG_FILE:-}"

CONF_FILE="${USB_AUTOBACKUP_CONF:-/etc/usb-autobackup.conf}"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

# ======= 可调参数 =======
MEDIA_ROOT_NAME="${_ENV_MEDIA_ROOT_NAME:-${MEDIA_ROOT_NAME:-1000/Photos/U盘导入}}"
OTHER_ROOT_NAME="${_ENV_OTHER_ROOT_NAME:-${OTHER_ROOT_NAME:-1000/U盘备份}}"
TARGET_UID="${_ENV_TARGET_UID:-${TARGET_UID:-1000}}"
TARGET_GID="${_ENV_TARGET_GID:-${TARGET_GID:-root}}"
MIN_FREE_MB="${_ENV_MIN_FREE_MB:-${MIN_FREE_MB:-2048}}"
VERIFY="${_ENV_VERIFY:-${VERIFY:-0}}"
FORCE_BLOCK_RO="${_ENV_FORCE_BLOCK_RO:-${FORCE_BLOCK_RO:-1}}"
RSYNC_BWLIMIT="${_ENV_RSYNC_BWLIMIT:-${RSYNC_BWLIMIT-45M}}"
RSYNC_TIMEOUT="${_ENV_RSYNC_TIMEOUT:-${RSYNC_TIMEOUT:-120}}"
UMOUNT_AFTER="${_ENV_UMOUNT_AFTER:-${UMOUNT_AFTER:-1}}"
LOCK_WAIT="${_ENV_LOCK_WAIT:-${LOCK_WAIT:-1800}}"
NOTIFY_WEBHOOK_URL="${_ENV_NOTIFY_WEBHOOK_URL:-${NOTIFY_WEBHOOK_URL:-}}"
LOG="${_ENV_LOG_FILE:-${LOG_FILE:-/var/log/usb-backup.log}}"
# ========================

MONITOR_LIB=/usr/local/lib/usb-autobackup/monitor.sh
[ -r "$MONITOR_LIB" ] || MONITOR_LIB="$(dirname -- "${BASH_SOURCE[0]}")/../lib/monitor.sh"
source "$MONITOR_LIB" || exit 1
allow_backup_trigger || exit 0

MLIST=""
OLIST=""
MEDIA_TARGET=""
STARTED_TRANSFER=0
JOB_FINISHED=0

log() {
    mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
    echo "[$(date '+%F %T')] $*" >>"$LOG"
}

send_webhook() {
    local status_tag="$1" msg="$2"
    [ -n "${NOTIFY_WEBHOOK_URL:-}" ] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    local escaped
    escaped=$(printf '%s' "[$status_tag] fnOS USB自动备份: $msg" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' ' ')
    local payload="{\"msg_type\":\"text\",\"msgtype\":\"text\",\"text\":{\"content\":\"${escaped}\"},\"content\":\"${escaped}\"}"
    curl -fsS -m 5 -H 'Content-Type: application/json' -d "$payload" "$NOTIFY_WEBHOOK_URL" >/dev/null 2>&1 || true
}

cleanup() {
    local rc=$?
    rm -f "${MLIST:-}" "${OLIST:-}" 2>/dev/null || true
    if [ -n "${MEDIA_TARGET:-}" ]; then
        rm -f "$MEDIA_TARGET/_BACKUP_RUNNING.txt" 2>/dev/null || true
    fi
    if [ "$STARTED_TRANSFER" = "1" ] && [ "$JOB_FINISHED" = "0" ] && [ -n "${MEDIA_TARGET:-}" ] && [ -d "$MEDIA_TARGET" ]; then
        rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true
        {
          echo "=================================================="
          echo "  !! 备份被中断（设备提前断开或服务停止）!!"
          echo "  严禁删除或格式化源存储卡！"
          echo "=================================================="
          echo "中断时间 : $(date '+%Y-%m-%d %H:%M:%S')"
          echo "来源设备 : $DEV"
          echo "UUID     : ${UUID:-无}"
          echo ""
          echo "说明     : 未传完的文件已安全隔离在隐藏目录 .rsync-partial 中，"
          echo "           不会污染相册。请重新插好存储卡继续增量续传。"
          echo "排查日志 : $LOG"
          echo "=================================================="
        } >"$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
        chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
        chmod 644 "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
        log "!! 备份中途被中断 ($DEV)，已生成 _BACKUP_FAILED.txt"
        send_webhook "中断告警" "设备 $DEV (UUID=${UUID:-none}) 传输中途断开，请重新插卡续传"
    fi
    if [ -n "$monitor_id" ]; then
        if [ "$rc" -ge 128 ]; then
            monitor_finish interrupted "message=任务中断，请核对设备连接后重新备份"
        else
            monitor_finish failed "message=任务提前结束，请检查 NAS 备份日志"
        fi
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

[ -n "$KNAME" ] || { log "缺少设备参数"; exit 1; }
[ -b "$DEV" ]  || exit 0

mkdir -p "$RUN"
# 第一级锁：按内核分区名防重入
exec 9>"$RUN/lock-dev-$KNAME"
if [ "$LOCK_WAIT" = "0" ]; then
    flock -n 9 || exit 0
else
    flock -w "$LOCK_WAIT" 9 || { log "设备锁超时，跳过 $DEV"; exit 0; }
fi

# ---------------------------------------------------------------- 排除系统盘与内部存储池盘
ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null | head -n1 || true)
BOOT_SRC=$(findmnt -no SOURCE /boot 2>/dev/null | head -n1 || true)
if [ "$DEV" = "${ROOT_SRC:-}" ] || [ "$DEV" = "${BOOT_SRC:-}" ]; then
    log "!! $DEV 是 NAS 系统分区，拒绝"; exit 0
fi
ROOT_DISK=$(basename "$(readlink -f /sys/class/block/"$(basename "${ROOT_SRC:-mmcblk1p2}")"/.. 2>/dev/null)" 2>/dev/null || true)
if [ -n "${ROOT_DISK:-}" ] && [ "$ROOT_DISK" != "/" ] && [ "$ROOT_DISK" != "block" ]; then
    case "$KNAME" in "$ROOT_DISK"*) exit 0 ;; esac
fi

# 排除挂载在 /vol* 或 /volume* 的 NAS 存储池盘
EXIST_CHECK_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
case "${EXIST_CHECK_MP:-}" in
    /|/boot|/boot/*|/vol[1-9]*|/volume[1-9]*|/trim*)
        exit 0 ;;
esac

for _ in $(seq 1 40); do
    [ -b "$DEV" ] || exit 0
    blkid -s TYPE -o value "$DEV" >/dev/null 2>&1 && break
    sleep 0.5
done

[ -b "$DEV" ] || exit 0

UUID=$(blkid -s UUID  -o value "$DEV" 2>/dev/null || true)
LABEL=$(blkid -s LABEL -o value "$DEV" 2>/dev/null || true)
FSTYPE=$(blkid -s TYPE -o value "$DEV" 2>/dev/null || true)

case "${FSTYPE,,}" in
    ptp|mtp)
        [ "$UMOUNT_AFTER" = "0" ] && exit 0
        log "相机 PTP 设备，转交 usb-camera-import.sh"
        [ -x /usr/local/sbin/usb-camera-import.sh ] && exec /usr/local/sbin/usb-camera-import.sh
        exit 0 ;;
    ""|swap|linux_raid_member|LVM2_member|crypto_LUKS|BitLocker|zfs_member)
        exit 0 ;;
esac

SIZE_B=$(lsblk -bno SIZE "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${SIZE_B:-}" ] && [ "${SIZE_B:-0}" -lt 67108864 ]; then
    exit 0
fi

# 第二级锁：按分区 UUID 排他锁（彻底封堵 sdb1 闪断变 sdc1 时的双进程踩踏）
LOCK_ID=$(printf '%s' "${UUID:-$KNAME}" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')
exec 8>"$RUN/lock-uuid-$LOCK_ID"
if [ "$LOCK_WAIT" = "0" ]; then
    flock -n 8 || exit 0
else
    flock -w "$LOCK_WAIT" 8 || { log "UUID 锁($LOCK_ID)等待超时，跳过 $DEV"; exit 0; }
fi

# 第三级锁：全局 USB 传输串行槽位（防止多盘位读卡器并发拉死同一个 USB 控制器）
exec 7>"$RUN/global-transfer.lock"
if [ "$LOCK_WAIT" = "0" ]; then
    flock -n 7 || exit 0
else
    flock -w "$LOCK_WAIT" 7 || { log "全局传输队列等待超时，跳过 $DEV"; exit 0; }
fi
allow_backup_trigger || exit 0

# 拿到全部锁后再次确认块设备仍然在线（若排队期间已拔出则直接退出）
[ -b "$DEV" ] || exit 0
sleep 0.5
[ -b "$DEV" ] || exit 0

# ---------------------------------------------------------------- 目标根目录探测
preparation_failed() {
    local phase="$1" reason="$2"
    log "!! $reason"
    monitor_start usb "$DEV" "${LABEL:-$KNAME}" "$phase"
    monitor_finish failed "phase=$phase" "message=$reason"
    if [ -n "$MEDIA_TARGET" ]; then
        rm -f -- "$MEDIA_TARGET/_BACKUP_DONE.txt" "$MEDIA_TARGET/_BACKUP_RUNNING.txt"
        printf '%s\n' '备份未完成，请勿删除或格式化源卡。' "$reason" "日志: $LOG" \
            >"$MEDIA_TARGET/_BACKUP_FAILED.txt"
        chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
        chmod 644 "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
    fi
    JOB_FINISHED=1
    send_webhook "备份失败" "$DEV: $reason"
    if [ "$UMOUNT_AFTER" = 1 ] && [ "${WE_MOUNTED:-0}" = 1 ]; then
        umount "$MP" 2>>"$LOG" && rmdir "$MP" 2>>"$LOG" || true
    fi
    exit 1
}

if [ "$UMOUNT_AFTER" != 0 ]; then
    monitor_start usb "$DEV" "${LABEL:-$KNAME}" mounting
fi

VOL=$(backup_volume 90 2>&1) || preparation_failed mounting "$VOL"
monitor_update "volume=$VOL"
MEDIA_ROOT=$(backup_directory "$VOL" "$MEDIA_ROOT_NAME") || preparation_failed mounting "无法在 $VOL 创建相册目标目录"
OTHER_ROOT=$(backup_directory "$VOL" "$OTHER_ROOT_NAME") || preparation_failed mounting "无法在 $VOL 创建其它文件目标目录"

SAFE=$(echo "${LABEL:-${UUID:-${KNAME}}}" | LC_ALL=C tr -c 'A-Za-z0-9._\n-' '_' | cut -c1-40)
case "$SAFE" in ""|.|..) SAFE="$KNAME" ;; esac

# ---------------------------------------------------------------- 块设备只读状态与挂载
BLOCKDEV_BIN=$(command -v blockdev 2>/dev/null || true)
[ -z "$BLOCKDEV_BIN" ] && [ -x /sbin/blockdev ] && BLOCKDEV_BIN=/sbin/blockdev
[ -z "$BLOCKDEV_BIN" ] && [ -x /usr/sbin/blockdev ] && BLOCKDEV_BIN=/usr/sbin/blockdev

BLOCK_RO=0
if [ -n "$BLOCKDEV_BIN" ]; then
    BLOCK_RO=$("$BLOCKDEV_BIN" --getro "$DEV" 2>/dev/null || echo 0)
    if [ "$FORCE_BLOCK_RO" = "1" ] && [ "$BLOCK_RO" != "1" ]; then
        "$BLOCKDEV_BIN" --setro "$DEV" 2>/dev/null || true
        BLOCK_RO=$("$BLOCKDEV_BIN" --getro "$DEV" 2>/dev/null || echo 0)
    fi
fi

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
PRIVATE_MP="/mnt/usb-autobackup/$KNAME-$LOCK_ID"
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"
    WE_MOUNTED=0
elif mountpoint -q -- "$PRIVATE_MP"; then
    preparation_failed mounting "预定的私有挂载点已被占用"
else
    MP="$PRIVATE_MP"
    if do_ro_mount "$MP"; then
        WE_MOUNTED=1
    else
        rmdir "$MP" 2>/dev/null || true
        preparation_failed mounting "无法只读挂载 $DEV"
    fi
fi

FINAL_OPTS=$(findmnt -rno OPTIONS --source "$DEV" 2>/dev/null | head -n1 || true)

# ---------------------------------------------------------------- 目标目录（UUID 复用与安全防冲突）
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
    local root="$1" name="$2" dev_id="${UUID:-$KNAME}"
    local base="$name" t="$root/$name" i=1
    if [ -n "${UUID:-}" ]; then
        base="${name}_${UUID:0:8}"
    fi

    while :; do
        if [ ! -e "$t" ]; then
            break
        fi
        if [ -d "$t" ] && [ -f "$t/.usb-autobackup-id" ]; then
            if [ "$(cat "$t/.usb-autobackup-id" 2>/dev/null || true)" = "$dev_id" ]; then
                break
            fi
        elif [ -d "$t" ] && [ -z "$(ls -A "$t" 2>/dev/null)" ]; then
            break
        fi
        i=$((i+1))
        if [ -n "${UUID:-}" ]; then
            if [ "$i" -eq 2 ]; then
                t="$root/$base"
            else
                t="$root/${base}_$((i-1))"
            fi
        else
            t="$root/${name}_$i"
        fi
        if [ "$i" -gt 999 ]; then
            log "!! 无法为 $name 分配唯一目标目录"
            return 1
        fi
    done

    mkdir -p "$t"
    printf '%s\n' "$dev_id" > "$t/.usb-autobackup-id"
    echo "$t"
}

NEW_MEDIA_DIR=0
if MEDIA_TARGET=$(find_existing "$MEDIA_ROOT" "$UUID"); then
    :
else
    MEDIA_TARGET=$(pick_new "$MEDIA_ROOT" "$SAFE") || exit 1
    NEW_MEDIA_DIR=1
fi
if OTHER_TARGET=$(find_existing "$OTHER_ROOT" "$UUID"); then
    :
else
    OTHER_TARGET=$(pick_new "$OTHER_ROOT" "$SAFE") || exit 1
fi

# 仅对顶层目录执行 O(1) 属主/权限修正（文件级权限由 rsync --chown/--chmod 内联完成）
chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET" "$OTHER_TARGET" "$MEDIA_TARGET/.usb-autobackup-id" "$OTHER_TARGET/.usb-autobackup-id" 2>/dev/null || true
chmod 0755 "$MEDIA_TARGET" "$OTHER_TARGET" 2>/dev/null || true

# ---------------------------------------------------------------- 媒体扩展名与垃圾过滤（单一数据源）
export LANG=C.UTF-8
export LC_ALL=C.UTF-8

IMAGE_EXTS=(
    jpg jpeg png gif bmp webp heic heif avif tif tiff svg
    dng cr2 cr3 nef arw raf orf rw2 pef srw raw
)
VIDEO_EXTS=(
    mov mp4 m4v avi mkv mts m2ts mpg mpeg 3gp wmv flv webm insv
)

build_iname_expr() {
    local -n _out=$1
    shift
    _out=()
    local ext
    for ext in "$@"; do
        [ ${#_out[@]} -gt 0 ] && _out+=(-o)
        _out+=(-iname "*.${ext}")
    done
}

build_iname_expr FIND_IMG "${IMAGE_EXTS[@]}"
build_iname_expr FIND_VID "${VIDEO_EXTS[@]}"
FIND_MEDIA=("${FIND_IMG[@]}" -o "${FIND_VID[@]}")

PRUNE_DIRS=(
    'System Volume Information'
    '$RECYCLE.BIN'
    '.Trashes'
    '.Spotlight-V100'
    '.fseventsd'
    'lost+found'
    '.thumbnails'
    '.rsync-partial'
    'FOUND.[0-9][0-9][0-9]'
)
PRUNE_EXPR=()
for d in "${PRUNE_DIRS[@]}"; do
    [ ${#PRUNE_EXPR[@]} -gt 0 ] && PRUNE_EXPR+=(-o)
    PRUNE_EXPR+=(-name "$d")
done

monitor_update phase=scanning
MLIST=$(mktemp /tmp/usbmedia.XXXXXX) || preparation_failed scanning "无法创建媒体清单"
OLIST=$(mktemp /tmp/usbother.XXXXXX) || preparation_failed scanning "无法创建文件清单"
mountpoint -q -- "$MP" || preparation_failed scanning "源设备挂载已失效"

find "$MP" \( -type d \( "${PRUNE_EXPR[@]}" \) -prune \) -o \
    \( -type f \( "${FIND_MEDIA[@]}" \) ! -name '.DS_Store' ! -name '._*' ! -iname '*.thm' ! -iname '*.lrv' -printf '%P\0' \) \
    >"$MLIST" 2>>"$LOG" || preparation_failed scanning "读取源卡媒体目录时出错"

find "$MP" \( -type d \( "${PRUNE_EXPR[@]}" \) -prune \) -o \
    \( -type f ! \( "${FIND_MEDIA[@]}" \) ! -name '.DS_Store' ! -name '._*' ! -iname '*.thm' ! -iname '*.lrv' -printf '%P\0' \) \
    >"$OLIST" 2>>"$LOG" || preparation_failed scanning "读取源卡文件目录时出错"
mountpoint -q -- "$MP" || preparation_failed scanning "扫描期间源设备挂载失效"

MEDIA_CNT=$(tr -cd '\0' < "$MLIST" | wc -c)
OTHER_CNT=$(tr -cd '\0' < "$OLIST" | wc -c)

# ---------------------------------------------------------------- rsync 公共参数与增量空间预检 (Dry-Run)
monitor_update phase=checking_space
command -v rsync >/dev/null 2>&1 || preparation_failed checking_space "缺少 rsync 命令"

BASE=(
    -rltD
    --safe-links
    --partial-dir=.rsync-partial
    --timeout="$RSYNC_TIMEOUT"
    --chown="${TARGET_UID}:${TARGET_GID}"
    --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r
    --stats
)
[ "${VERIFY:-0}" = "1" ] && BASE+=(--checksum)

parse_rsync_stat() {
    local text="$1" label="$2" val
    # v7.2.2: printf 强制字符串输出，避免 mawk/gawk 的 OFMT(%.6g) 把大数字转成
    #         3.73313e+10 这类科学计数法，导致 $(( )) 算术报错、空间预检失效
    val=$(printf '%s\n' "$text" | awk -F: -v pat="$label" '
        $1 == pat {
            sub(/^[[:space:]]+/, "", $2)
            split($2, fields, /[[:space:]]+/)
            if (fields[1] !~ /^[0-9]+(,[0-9][0-9][0-9])*$/) exit
            gsub(/,/, "", fields[1])
            printf "%s", fields[1]
            exit
        }')
    [[ $val =~ ^(0|[1-9][0-9]*)$ ]] || return 1
    printf '%s\n' "$val"
}

DRY_M_FILES=0; DRY_M_BYTES=0
if [ "$MEDIA_CNT" -gt 0 ]; then
    DRY_OUT1=$(rsync "${BASE[@]}" --dry-run --no-human-readable --from0 --files-from="$MLIST" "$MP/" "$MEDIA_TARGET/" 2>>"$LOG") \
        || preparation_failed checking_space "媒体空间预检失败"
    DRY_M_FILES=$(parse_rsync_stat "$DRY_OUT1" "Number of regular files transferred") \
        || preparation_failed checking_space "无法解析媒体文件数量"
    DRY_M_BYTES=$(parse_rsync_stat "$DRY_OUT1" "Total transferred file size") \
        || preparation_failed checking_space "无法解析媒体文件大小"
fi

DRY_O_FILES=0; DRY_O_BYTES=0
if [ "$OTHER_CNT" -gt 0 ]; then
    DRY_OUT2=$(rsync "${BASE[@]}" --dry-run --no-human-readable --from0 --files-from="$OLIST" "$MP/" "$OTHER_TARGET/" 2>>"$LOG") \
        || preparation_failed checking_space "其它文件空间预检失败"
    DRY_O_FILES=$(parse_rsync_stat "$DRY_OUT2" "Number of regular files transferred") \
        || preparation_failed checking_space "无法解析其它文件数量"
    DRY_O_BYTES=$(parse_rsync_stat "$DRY_OUT2" "Total transferred file size") \
        || preparation_failed checking_space "无法解析其它文件大小"
fi

DELTA_FILES=$(( ${DRY_M_FILES:-0} + ${DRY_O_FILES:-0} ))
DELTA_BYTES=$(( ${DRY_M_BYTES:-0} + ${DRY_O_BYTES:-0} ))
DELTA_MB=$(( (DELTA_BYTES + 1048575) / 1048576 ))

# 定时扫描静默短路：若上次已完成(_BACKUP_DONE.txt存在)且本次无任何增量变更，直接静默退出，不删回执、不刷日志
if [ "$UMOUNT_AFTER" = "0" ] && [ -f "$MEDIA_TARGET/_BACKUP_DONE.txt" ] && \
   [ "$DELTA_FILES" -eq 0 ]; then
    JOB_FINISHED=1
    exit 0
fi

# ---------------------------------------------------------------- 正式进入备份会话
monitor_start usb "$DEV" "${LABEL:-$KNAME}" checking_space
monitor_update "volume=$VOL" "total_bytes=$DELTA_BYTES" copied_bytes=0
log "===== 开始备份 $DEV (UUID=${UUID:-none}, LABEL=${LABEL:-none}, FSTYPE=${FSTYPE:-none}, $(( ${SIZE_B:-0} / 1048576 ))MB) ====="
log "挂载确认: $MP  opts=$FINAL_OPTS  block_ro=$BLOCK_RO  we_mounted=$WE_MOUNTED"
[ "$NEW_MEDIA_DIR" = "1" ] && log "相册目录新建: $MEDIA_TARGET" || log "相册目录按 UUID 复用: $MEDIA_TARGET"
log "扫描总计: 媒体 $MEDIA_CNT 个 / 其它 $OTHER_CNT 个 | 本次待传增量: ${DELTA_FILES} 个文件 (${DELTA_MB}MB)"

FREE_MB=$(df -Pm "$MEDIA_ROOT" | awk 'NR==2{print $4}')
NEED_MB=$(( DELTA_MB + MIN_FREE_MB ))
if [ "${FREE_MB:-0}" -lt "$NEED_MB" ]; then
    MSG="目标存储空间不足：剩余 ${FREE_MB:-0}MB，本次至少需要 ${NEED_MB}MB（增量 ${DELTA_MB}MB + 安全水位 ${MIN_FREE_MB}MB）"
    log "!! $MSG"
    monitor_finish failed "phase=checking_space" "message=$MSG"
    rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true
    {
      echo "=================================================="
      echo "  !! 备份中止（NAS 剩余存储空间不足）!!"
      echo "  严禁删除或格式化源存储卡！"
      echo "=================================================="
      echo "中止时间 : $(date '+%Y-%m-%d %H:%M:%S')"
      echo "来源设备 : $DEV (UUID=${UUID:-无})"
      echo "所需空间 : ${NEED_MB} MB（待传增量 ${DELTA_MB} MB + 预留 ${MIN_FREE_MB} MB）"
      echo "当前剩余 : ${FREE_MB:-0} MB"
      echo "排查日志 : $LOG"
      echo "=================================================="
    } >"$MEDIA_TARGET/_BACKUP_FAILED.txt"
    chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
    chmod 644 "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
    send_webhook "空间不足中止" "$MSG"
    if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
        umount "$MP" 2>/dev/null && rmdir "$MP" 2>/dev/null || true
    fi
    JOB_FINISHED=1
    exit 1
fi
log "空间预检通过: 需 ${NEED_MB}MB <= 剩余 ${FREE_MB}MB"

# 清除旧回执并写入实时运行状态文件
rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
STARTED_TRANSFER=1

write_running_status() {
    local phase="$1"
    {
      echo "=================================================="
      echo "  正在备份中，请勿拔出存储卡..."
      echo "=================================================="
      echo "开始时间 : $START_TS"
      echo "当前阶段 : $phase"
      echo "来源设备 : $DEV (UUID=${UUID:-无})"
      echo "本次增量 : ${DELTA_FILES} 个新/变更文件（约 ${DELTA_MB} MB）"
      echo "限速设置 : ${RSYNC_BWLIMIT:-不限速}"
      echo "实时日志 : $LOG"
      echo "=================================================="
    } >"$MEDIA_TARGET/_BACKUP_RUNNING.txt" 2>/dev/null || true
    chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_RUNNING.txt" 2>/dev/null || true
    chmod 644 "$MEDIA_TARGET/_BACKUP_RUNNING.txt" 2>/dev/null || true
}

START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
RUN_ARGS=("${BASE[@]}")
[ -n "${RSYNC_BWLIMIT:-}" ] && RUN_ARGS+=(--bwlimit="$RSYNC_BWLIMIT")

RC1=0
if [ "$DRY_M_FILES" -gt 0 ]; then
    monitor_update phase=copying_media
    write_running_status "[1/2] 正在同步照片与视频（待传 ${DRY_M_FILES} 个）"
    log "【媒体】 $MP/ -> $MEDIA_TARGET/ (待传 ${DRY_M_FILES} 个, bwlimit=${RSYNC_BWLIMIT:-无})"
    monitor_rsync copying_media 0 "$DRY_M_BYTES" "${RUN_ARGS[@]}" --from0 --files-from="$MLIST" "$MP/" "$MEDIA_TARGET/" 2>>"$LOG"
    RC1=$?
else
    log "【媒体】 无新增变更，跳过传输"
fi

RC2=0
if [ "$DRY_O_FILES" -gt 0 ]; then
    monitor_update phase=copying_other
    write_running_status "[2/2] 正在同步其它文件（待传 ${DRY_O_FILES} 个）"
    log "【其它】 $MP/ -> $OTHER_TARGET/ (待传 ${DRY_O_FILES} 个)"
    monitor_rsync copying_other "$((RC1 == 0 ? DRY_M_BYTES : 0))" "$DRY_O_BYTES" "${RUN_ARGS[@]}" --from0 --files-from="$OLIST" "$MP/" "$OTHER_TARGET/" 2>>"$LOG"
    RC2=$?
else
    log "【其它】 无新增变更，跳过传输"
fi

rm -f "$MEDIA_TARGET/_BACKUP_RUNNING.txt" 2>/dev/null || true

# 清理已完成传输残留的空 .rsync-partial 隐藏目录
if [ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ]; then
    find "$MEDIA_TARGET" "$OTHER_TARGET" -type d -name '.rsync-partial' -empty -delete 2>/dev/null || true
fi

# 精准统计（排除 .rsync-partial 隐藏暂存目录）
IMG_N=$(find "$MEDIA_TARGET" \( -type d -name '.rsync-partial' -prune \) -o \( -type f \( "${FIND_IMG[@]}" \) -print \) 2>/dev/null | wc -l)
VID_N=$(find "$MEDIA_TARGET" \( -type d -name '.rsync-partial' -prune \) -o \( -type f \( "${FIND_VID[@]}" \) -print \) 2>/dev/null | wc -l)
OTH_N=$(find "$OTHER_TARGET" \( -type d -name '.rsync-partial' -prune \) -o \( -type f ! -name '.usb-autobackup-id' -print \) 2>/dev/null | wc -l)

# ---------------------------------------------------------------- 刷盘与安全卸载
monitor_update phase=finalizing speed_bps=0
sync || preparation_failed finalizing "NAS 刷盘失败"
UNMOUNTED=0
if [ "${UMOUNT_AFTER}" = "1" ] && [ "${WE_MOUNTED}" = "1" ]; then
    sleep 1
    if umount "$MP" 2>>"$LOG"; then
        UNMOUNTED=1
        log "已卸载 $MP，可安全拔卡"
        rmdir "$MP" 2>/dev/null || true
    else
        log "卸载失败（占用中）: $MP"
    fi
fi

if [ "$UNMOUNTED" = "1" ]; then
    UNPLUG_TIP="已自动只读挂载并安全卸载，可直接拔卡。"
elif [[ ",$FINAL_OPTS," == *,rw,* ]]; then
    UNPLUG_TIP="源设备仍以读写模式挂载，请在 fnOS 中安全弹出。"
elif [ "$BLOCK_RO" = "1" ]; then
    UNPLUG_TIP="块设备为只读，仍建议在 fnOS 中安全弹出后拔卡。"
elif [ "${UMOUNT_AFTER}" = "0" ]; then
    UNPLUG_TIP="定时扫描模式保持挂载，拔卡前请先在 fnOS 文件管理器点击「安全弹出」。"
else
    UNPLUG_TIP="卡仍处于挂载状态（opts=${FINAL_OPTS:-unknown}），建议在 fnOS 弹出后再拔卡。"
fi

# ---------------------------------------------------------------- 诚实回执与通知
JOB_FINISHED=1
if [ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ]; then
    {
      echo "=================================================="
      echo "  备份完成"
      echo "=================================================="
      echo "完成时间 : $(date '+%Y-%m-%d %H:%M:%S')"
      echo "来源设备 : $DEV"
      echo "卡标识   : $SAFE"
      echo "UUID     : ${UUID:-无}"
      echo "文件系统 : ${FSTYPE:-?}"
      echo "挂载模式 : ${FINAL_OPTS:-?} (block_ro=$BLOCK_RO)"
      echo ""
      echo "本次新增 : ${DELTA_FILES} 个文件（约 ${DELTA_MB} MB）"
      echo "累计归档 : 图片 ${IMG_N} 张 / 视频 ${VID_N} 个 / 其它 ${OTH_N} 个"
      echo "拔卡提示 : $UNPLUG_TIP"
      echo "返回码   : media=$RC1  other=$RC2   （均为 0 表示全部成功）"
      echo ""
      echo "本文件存在 = 该卡当前所有文件已完整备份。"
      echo "=================================================="
    } >"$MEDIA_TARGET/_BACKUP_DONE.txt" || preparation_failed finalizing "无法写入完成回执"
    chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true
    chmod 644 "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true

    log "完成 media_rc=$RC1 other_rc=$RC2 | 本次新增${DELTA_FILES}个(${DELTA_MB}MB) | 累计: 图片${IMG_N} 视频${VID_N} 其它${OTH_N}"
    log "  相册: $MEDIA_TARGET"
    log "  备份: $OTHER_TARGET"
    log "===== 结束 ====="
    if [ "$DELTA_FILES" -gt 0 ]; then
        monitor_finish succeeded "copied_bytes=$DELTA_BYTES" "unplug_tip=$UNPLUG_TIP"
    else
        monitor_finish no_changes "unplug_tip=$UNPLUG_TIP"
    fi
    send_webhook "备份成功" "卡 ${SAFE} (UUID=${UUID:-none}) 新增 ${DELTA_FILES} 个文件(${DELTA_MB}MB)，累计图片${IMG_N}/视频${VID_N}/其它${OTH_N}"
    exit 0
else
    rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true
    {
      echo "=================================================="
      echo "  !! 备份未完成（有文件传输失败）!!"
      echo "  严禁删除或格式化源存储卡！"
      echo "=================================================="
      echo "失败时间 : $(date '+%Y-%m-%d %H:%M:%S')"
      echo "来源设备 : $DEV"
      echo "卡标识   : $SAFE"
      echo "UUID     : ${UUID:-无}"
      echo "文件系统 : ${FSTYPE:-?}"
      echo "挂载模式 : ${FINAL_OPTS:-?} (block_ro=$BLOCK_RO)"
      echo ""
      echo "返回码   : media=$RC1  other=$RC2   （非 0 表示有错误）"
      echo "已落盘数 : 图片 ${IMG_N} 张 / 视频 ${VID_N} 个 / 其它 ${OTH_N} 个"
      echo "说明     : 未传完的残缺文件已隔离在隐藏目录 .rsync-partial，重新插卡可断点续传。"
      echo "拔卡提示 : $UNPLUG_TIP"
      echo "排查日志 : $LOG"
      echo "=================================================="
    } >"$MEDIA_TARGET/_BACKUP_FAILED.txt"
    chown "${TARGET_UID}:${TARGET_GID}" "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true
    chmod 644 "$MEDIA_TARGET/_BACKUP_FAILED.txt" 2>/dev/null || true

    log "!! 备份失败 media_rc=$RC1 other_rc=$RC2 | 已生成 _BACKUP_FAILED.txt"
    log "  相册: $MEDIA_TARGET"
    log "  备份: $OTHER_TARGET"
    log "===== 异常结束 ====="
    failed_phase=copying_other
    if [ "$RC1" -ne 0 ]; then failed_phase=copying_media; fi
    monitor_finish failed "phase=$failed_phase" "message=文件传输失败（媒体 $RC1，其他 $RC2）"
    send_webhook "备份失败" "卡 ${SAFE} (UUID=${UUID:-none}) 存在错误(media=$RC1, other=$RC2)，请勿删卡并检查日志"
    exit 1
fi
