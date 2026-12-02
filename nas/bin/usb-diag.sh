#!/usr/bin/env bash
# =============================================================================
# fnOS USB 自动备份诊断工具
# 默认输出到标准输出，可选参数 -o <文件路径> 写入指定文件
# =============================================================================
set -uo pipefail

OUTFILE=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o|--output)
            OUTFILE="${2:-}"
            [ -n "$OUTFILE" ] || { echo "用法: $0 [-o 输出文件]" >&2; exit 1; }
            shift 2 ;;
        -h|--help)
            echo "用法: $0 [-o 输出文件]"
            exit 0 ;;
        *)
            echo "未知参数: $1" >&2
            exit 1 ;;
    esac
done

if [ -n "$OUTFILE" ]; then
    mkdir -p "$(dirname "$OUTFILE")"
    exec >"$OUTFILE" 2>&1
fi

CONF_FILE="${USB_AUTOBACKUP_CONF:-/etc/usb-autobackup.conf}"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

MEDIA_ROOT_NAME="${MEDIA_ROOT_NAME:-1000/Photos/U盘导入}"
LOG="${LOG_FILE:-/var/log/usb-backup.log}"

VOL="/vol1"
for c in /vol1 /vol2 /vol3 /vol4 /volume1 /volume2; do
    [ -d "$c" ] && { VOL="$c"; break; }
done
MEDIA_ROOT="$VOL/$MEDIA_ROOT_NAME"

VID_PATTERN=(
  -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.avi'
  -o -iname '*.mkv' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.mpg'
  -o -iname '*.mpeg' -o -iname '*.3gp' -o -iname '*.wmv' -o -iname '*.flv'
  -o -iname '*.webm' -o -iname '*.insv'
)

echo "############ fnOS USB 自动备份诊断 ############"
date

echo
echo "=== 1. 服务与定时器状态 ==="
dpkg -s fnos-usb-autobackup 2>/dev/null | grep -E '^(Package|Status|Version):' || true
systemctl is-enabled usb-scan-all.timer 2>&1 || true
systemctl list-timers usb-scan-all.timer --no-pager 2>&1 || true
ls -l /etc/udev/rules.d/65-usb-autobackup-ro.rules /etc/udev/rules.d/90-usb-autobackup.rules /etc/usb-autobackup.conf 2>&1 || true

echo
echo "=== 2. 块设备现状 ==="
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT 2>/dev/null || true

echo
echo "=== 3. 外接存储分区 ==="
CARD_PART=""
CARD_MP=""
for d in /sys/block/sd[b-z]/sd[b-z][0-9]* /sys/block/mmcblk[0-9]/mmcblk[0-9]p[0-9]*; do
    [ -e "$d" ] || continue
    n=$(basename "$d")
    t=$(blkid -s TYPE -o value "/dev/$n" 2>/dev/null || true)
    lab=$(blkid -s LABEL -o value "/dev/$n" 2>/dev/null || true)
    mp=$(findmnt -rno TARGET --source "/dev/$n" 2>/dev/null | head -n1 || true)
    echo "  /dev/$n  type=${t:-none}  label=${lab:-none}  mounted=${mp:-no}"
    if [ -n "$mp" ] && [ -z "$CARD_MP" ]; then
        CARD_PART="/dev/$n"
        CARD_MP="$mp"
    fi
done

if [ -n "$CARD_MP" ]; then
    echo
    echo "=== 4. 当前检测卡详情 ==="
    echo "  分区: $CARD_PART"
    echo "  挂载点: $CARD_MP"
    echo "  挂载选项: $(findmnt -rno OPTIONS --source "$CARD_PART" 2>/dev/null || true)"

    echo
    echo "=== 5. 卡上与 NAS 视频差异检查 ==="
    TMPCARD=$(mktemp /tmp/diag-card.XXXXXX)
    TMPNAS=$(mktemp /tmp/diag-nas.XXXXXX)
    trap 'rm -f "$TMPCARD" "$TMPNAS"' EXIT
    find "$CARD_MP" -type f \( "${VID_PATTERN[@]}" \) -printf '%P\n' 2>/dev/null | sort > "$TMPCARD"
    find "$MEDIA_ROOT" -type f \( "${VID_PATTERN[@]}" \) -printf '%P\n' 2>/dev/null | sed 's|^[^/]*/||' | sort > "$TMPNAS"
    MISSING=$(comm -23 "$TMPCARD" "$TMPNAS")
    if [ -z "$MISSING" ]; then
        echo "  无差异（卡上所有视频路径均已存在）"
    else
        echo "$MISSING" | head -30
    fi
else
    echo
    echo "=== 4. 当前无已挂载外接卡，跳过差异比对 ==="
    echo "  NAS 已存视频数: $(find "$MEDIA_ROOT" -type f \( "${VID_PATTERN[@]}" \) 2>/dev/null | wc -l)"
fi

echo
echo "=== 6. 日志错误筛选（最近 30 条）==="
grep -iE '!!|error|failed|cannot|permission|No space' "$LOG" 2>/dev/null | tail -30 || echo "  (无日志或无错误)"

echo
echo "=== 7. 最近一次任务日志 ==="
awk '/===== (检测到|开始备份)/{buf=""} {buf=buf"\n"$0} END{print buf}' "$LOG" 2>/dev/null | tail -50 || true

echo
echo "=== 8. 备份回执与运行状态 ==="
for f in "$MEDIA_ROOT"/*/_BACKUP_RUNNING.txt "$MEDIA_ROOT"/*/_BACKUP_DONE.txt "$MEDIA_ROOT"/*/_BACKUP_FAILED.txt; do
    [ -f "$f" ] || continue
    echo "--- $f ---"
    cat "$f"
    echo
done

echo "############ 诊断结束 ############"
