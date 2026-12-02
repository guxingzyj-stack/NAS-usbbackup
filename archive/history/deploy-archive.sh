#!/usr/bin/env bash
# 把项目归档安装到 NAS 的 USB自动备份方案 目录（原子替换，失败不破坏旧版）
set -uo pipefail
LOG=/vol1/1000/Photos/_archive.txt
exec > "$LOG" 2>&1

PKG=/tmp/usb-auto-backup-v62.tar.gz
DEST=/vol1/1000/USB自动备份方案

echo "############ 归档安装 ############"
date
echo

echo "=== 1. 检查安装包 ==="
if [ ! -f "$PKG" ]; then echo "!! $PKG 不存在"; exit 1; fi
ls -l "$PKG"
echo "包内文件数: $(tar -tzf "$PKG" | grep -vc '/$')"

echo
echo "=== 2. 解压到临时目录 ==="
NEW="$DEST/usb-auto-backup.new"
rm -rf "$NEW"
mkdir -p "$NEW" || { echo "!! 无法创建 $NEW"; exit 1; }
if tar -xzf "$PKG" -C "$NEW" --strip-components=1; then
    echo "解压成功，文件数: $(find "$NEW" -type f | wc -l)"
else
    echo "!! 解压失败，删除临时目录"; rm -rf "$NEW"; exit 1
fi

echo
echo "=== 3. 旧目录改名（不删除）==="
OLD="$DEST/usb-auto-backup"
STAMP=$(date +%Y%m%d-%H%M%S)
if [ -d "$OLD" ]; then
    mv "$OLD" "$DEST/usb-auto-backup.old-$STAMP" && echo "旧目录 -> usb-auto-backup.old-$STAMP"
    ls -d "$DEST"/usb-auto-backup.old-* 2>/dev/null
else
    echo "无旧目录"
fi

echo
echo "=== 4. 启用新版本 ==="
if mv "$NEW" "$OLD"; then
    echo "已安装: $OLD"
else
    echo "!! 启用失败，正在回滚"
    [ -d "$DEST/usb-auto-backup.old-$STAMP" ] && mv "$DEST/usb-auto-backup.old-$STAMP" "$OLD"
    exit 1
fi

echo
echo "=== 5. 验证 ==="
ls -la "$OLD"
echo
echo "--- nas 子目录 ---"
ls -la "$OLD/nas" | head -30
echo
echo "--- 大小 ---"
du -sh "$OLD"
echo
echo "--- 主文档前 5 行 ---"
head -5 "$OLD/MAINTAIN.md"
echo
echo "--- 生产脚本版本 ---"
grep -m1 'v6\.' "$OLD/nas/usb-backup-v62.sh"
echo "--- 语法检查 ---"
for f in "$OLD"/nas/usb-backup-v62.sh "$OLD"/nas/deploy-v6.sh "$OLD"/nas/scan.sh "$OLD"/nas/diag2.sh; do
    if bash -n "$f" 2>/dev/null; then echo "  OK  $(basename "$f")"; else echo "  ERR $(basename "$f")"; fi
done

echo
echo "=== 6. 清理旧备份（保留最近 1 个）==="
COUNT=$(ls -d "$DEST"/usb-auto-backup.old-* 2>/dev/null | wc -l)
echo "现有旧备份: $COUNT 个"
if [ "$COUNT" -gt 1 ]; then
    ls -dt "$DEST"/usb-auto-backup.old-* 2>/dev/null | tail -n +2 | while read -r d; do
        rm -rf "$d" && echo "  已删除: $(basename "$d")"
    done
fi
ls -d "$DEST"/usb-auto-backup.old-* 2>/dev/null || echo "  无"

echo
echo "=== 7. 目录总览 ==="
ls -la "$DEST"

echo
echo "############ 完成 ############"
