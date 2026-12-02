#!/usr/bin/env bash
# 精确诊断：找出卡上有、NAS 上没有的视频文件
LOG=/vol1/1000/Photos/_diag2.txt
exec > "$LOG" 2>&1

VID_PATTERN=(
  -iname '*.mp4' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.avi'
  -o -iname '*.mkv' -o -iname '*.mts' -o -iname '*.m2ts' -o -iname '*.mpg'
  -o -iname '*.mpeg' -o -iname '*.3gp' -o -iname '*.wmv' -o -iname '*.flv'
  -o -iname '*.webm' -o -iname '*.insv'
)
IMG_PATTERN=(
  -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.gif'
  -o -iname '*.bmp' -o -iname '*.webp' -o -iname '*.heic' -o -iname '*.heif'
)

echo "############ 视频备份差异诊断 ############"
date
echo

echo "=== 1. 块设备现状 ==="
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT 2>/dev/null | grep -vE 'sda|md0|trim_' | head -12

echo
echo "=== 2. 外接设备分区 ==="
CARD_PART=""
CARD_MP=""
for d in /sys/block/sd[b-z]/sd[b-z][0-9]*; do
    [ -e "$d" ] || continue
    n=$(basename "$d")
    t=$(blkid -s TYPE -o value "/dev/$n" 2>/dev/null || true)
    lab=$(blkid -s LABEL -o value "/dev/$n" 2>/dev/null || true)
    mp=$(findmnt -rno TARGET --source "/dev/$n" 2>/dev/null | head -n1 || true)
    echo "  /dev/$n  type=${t:-none}  label=${lab:-none}  mounted=${mp:-no}"
    # 优先选已挂载的非系统盘
    if [ -n "$mp" ] && [ -z "$CARD_MP" ]; then
        CARD_PART="/dev/$n"; CARD_MP="$mp"
    fi
done

if [ -z "$CARD_MP" ]; then
    echo
    echo "!! 当前没有已挂载的外接分区"
    echo "   —— 如果卡没插，请插上后再跑一次"
    echo
    echo "=== 仍然输出 NAS 侧统计 ==="
    find "/vol1/1000/Photos/U盘导入" -type f \( "${VID_PATTERN[@]}" \) 2>/dev/null | wc -l | xargs echo "NAS 视频总数:"
    exit 0
fi

echo
echo "=== 3. 卡信息 ==="
echo "  分区: $CARD_PART"
echo "  挂载点: $CARD_MP"
echo "  挂载选项: $(findmnt -rno OPTIONS --source "$CARD_PART" 2>/dev/null)"

echo
echo "=== 4. 卡上视频列表（大小 + 相对路径）==="
find "$CARD_MP" -type f \( "${VID_PATTERN[@]}" \) -printf '%12s  %P\n' 2>/dev/null | sort -k2
echo "  ---- 卡上视频总数: $(find "$CARD_MP" -type f \( "${VID_PATTERN[@]}" \) 2>/dev/null | wc -l)"

echo
echo "=== 5. NAS 上视频列表 ==="
find "/vol1/1000/Photos/U盘导入" -type f \( "${VID_PATTERN[@]}" \) -printf '%12s  %p\n' 2>/dev/null | sed 's|/vol1/1000/Photos/U盘导入/||' | sort -k2
echo "  ---- NAS 视频总数: $(find "/vol1/1000/Photos/U盘导入" -type f \( "${VID_PATTERN[@]}" \) 2>/dev/null | wc -l)"

echo
echo "=== 6. 差异：卡上有、NAS 上没有的视频 ==="
find "$CARD_MP" -type f \( "${VID_PATTERN[@]}" \) -printf '%P\n' 2>/dev/null | sort > /tmp/_card_vids.txt
find "/vol1/1000/Photos/U盘导入" -type f \( "${VID_PATTERN[@]}" \) -printf '%P\n' 2>/dev/null | sort > /tmp/_nas_vids.txt
MISSING=$(comm -23 /tmp/_card_vids.txt /tmp/_nas_vids.txt)
if [ -z "$MISSING" ]; then
    echo "  无差异（卡上所有视频都已在 NAS）"
else
    echo "$MISSING" | while IFS= read -r f; do
        [ -z "$f" ] && continue
        sz=$(find "$CARD_MP" -type f -path "*/$f" -printf '%s' 2>/dev/null | head -1)
        echo "  缺失: $f   ($(( ${sz:-0} / 1024 / 1024 )) MB)"
        # 显示原始文件名的字节，便于发现编码问题
        echo "        文件名 hex: $(printf '%s' "$f" | xxd -p | tr -d '\n' | head -c 200)"
    done
fi

echo
echo "=== 7. 日志里的错误行（最近 40 条）==="
grep -iE 'error|failed|cannot|permission|invalid|too long|No space|Read-only' /var/log/usb-backup.log 2>/dev/null | tail -40
echo "  ---- (以上为空则说明 rsync 没报错)"

echo
echo "=== 8. 最近一次备份的完整日志 ==="
awk '/===== 检测到/{buf=""} {buf=buf"\n"$0} END{print buf}' /var/log/usb-backup.log 2>/dev/null | grep -vE '^[0-9.]+[KMGT]? +[0-9]+%' | tail -60

echo
echo "=== 9. 完成标记内容 ==="
for f in "/vol1/1000/Photos/U盘导入"/*/_BACKUP_DONE.txt; do
    [ -f "$f" ] || continue
    echo "--- $f ---"
    cat "$f"
    echo
done

echo
echo "############ 诊断结束 ############"
