#!/usr/bin/env bash
# 让「备份完成」在文件管理器里一眼可见
#   1) .last-backup  ->  _BACKUP_DONE.txt   （去掉隐藏属性，文件名自带含义）
#   2) 备份开始前先删旧标记 —— 标记文件存在 = 本次已完成
set -uo pipefail
LOG=/vol1/1000/Photos/_stamp.txt
exec > "$LOG" 2>&1

BIN=/usr/local/sbin/usb-backup.sh

echo "=== 改造前：脚本里的标记引用 ==="
grep -n 'last-backup' "$BIN" || echo "(无)"

echo
echo "=== 1. 标记文件改名 ==="
sed -i 's/\.last-backup/_BACKUP_DONE.txt/g' "$BIN"
grep -n '_BACKUP_DONE' "$BIN"

echo
echo "=== 2. 备份开始前删除旧标记 ==="
if ! grep -q 'rm -f "\$MEDIA_TARGET/_BACKUP_DONE.txt"' "$BIN"; then
    sed -i '/^log "【媒体】/i rm -f "$MEDIA_TARGET/_BACKUP_DONE.txt" 2>/dev/null || true' "$BIN"
    echo "  已插入删除逻辑"
else
    echo "  已存在，跳过"
fi
echo "  --- 上下文确认 ---"
grep -n -B2 -A1 '【媒体】' "$BIN" | head -6

echo
echo "=== 3. 权限与语法 ==="
chmod 0755 "$BIN"
if bash -n "$BIN"; then echo "  syntax OK"; else echo "  SYNTAX ERROR"; fi

echo
echo "=== 4. 转换已有目录的旧标记 ==="
for d in "/vol1/1000/Photos/U盘导入"/*/; do
    [ -d "$d" ] || continue
    if [ -f "${d%/}/.last-backup" ]; then
        mv "${d%/}/.last-backup" "${d%/}/_BACKUP_DONE.txt"
        touch "${d%/}/_BACKUP_DONE.txt"
        chown 1000:root "${d%/}/_BACKUP_DONE.txt" 2>/dev/null || true
        chmod 644 "${d%/}/_BACKUP_DONE.txt" 2>/dev/null || true
        echo "  已转换: $(basename "$d")"
    else
        echo "  无需转换: $(basename "$d")"
    fi
done

echo
echo "=== 5. 当前相册目录 ==="
find "/vol1/1000/Photos/U盘导入" -maxdepth 2 2>/dev/null | head -20

echo
echo "=== 6. 示例：完成标记内容 ==="
f=$(find "/vol1/1000/Photos/U盘导入" -maxdepth 2 -name '_BACKUP_DONE.txt' 2>/dev/null | head -1)
if [ -n "$f" ]; then
    echo "文件: $f"
    ls -l "$f"
    echo "--- 内容 ---"
    cat "$f"
else
    echo "(还没有，下次插卡备份后生成)"
fi

echo
echo "=== 完成 ==="
