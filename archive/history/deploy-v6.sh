#!/usr/bin/env bash
# 部署 v6：用完整新版覆盖 usb-backup.sh（只读加固）
set -uo pipefail
LOG=/vol1/1000/Photos/_v6.txt
exec > "$LOG" 2>&1

BIN=/usr/local/sbin/usb-backup.sh
NEW=/tmp/usb-backup-v6.sh

echo "############ 部署 usb-backup.sh v6 ############"
date

echo
echo "=== 0. 新脚本是否就位 ==="
if [ ! -f "$NEW" ]; then echo "!! $NEW 不存在，中止"; exit 1; fi
ls -l "$NEW"

echo
echo "=== 1. 备份旧脚本 ==="
BAK="${BIN}.bak-$(date +%Y%m%d-%H%M%S)"
cp -a "$BIN" "$BAK" && echo "  旧版 -> $BAK"
ls -l "${BIN}".bak-* 2>/dev/null | tail -3

echo
echo "=== 2. 覆盖安装 ==="
cp "$NEW" "$BIN"
chmod 0755 "$BIN"
ls -l "$BIN"

echo
echo "=== 3. 语法检查 ==="
if bash -n "$BIN"; then echo "  syntax OK"; else echo "  !! SYNTAX ERROR，正在回滚"; cp -a "$BAK" "$BIN"; exit 1; fi

echo
echo "=== 4. 关键安全点确认 ==="
echo "--- 4.1 只读失败时是否放弃 ---"
grep -n -A2 '只读挂载失败，放弃' "$BIN" | head -6

echo "--- 4.2 读写挂载点的处理 ---"
grep -n -A3 '系统挂载点是读写模式' "$BIN" | head -6

echo "--- 4.3 最终只读校验 ---"
grep -n -A3 '最终挂载不是只读' "$BIN" | head -6

echo "--- 4.4 卸载前双重 sync ---"
grep -n -B1 -A1 '^sync$' "$BIN" | head -12

echo "--- 4.5 是否还有裸 mount（不带 ro）---"
if grep -n 'mount "\$DEV" "\$MP"' "$BIN"; then echo "  !! 仍有裸挂载"; else echo "  OK: 无裸挂载"; fi

echo
echo "=== 5. 当前参数 ==="
grep -n -E '^MEDIA_ROOT_NAME|^OTHER_ROOT_NAME|^UMOUNT_AFTER|^COPY_ONLY_NEW' "$BIN"

echo
echo "=== 6. 版本标记 ==="
grep -n 'v6' "$BIN" | head -3

echo
echo "=== 7. 定时器仍在 ==="
systemctl list-timers usb-scan-all.timer --no-pager 2>&1 | head -3

echo
echo "=== 8. udev 规则仍在 ==="
ls -l /etc/udev/rules.d/90-usb-autobackup.rules 2>&1

echo
echo "############ 完成 ############"
