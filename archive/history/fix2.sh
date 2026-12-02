#!/usr/bin/env bash
# 收尾：修权限 + 清理系统盘误备份 + 给脚本加自动权限修复
LOG="/vol1/1000/Photos/_fix2.txt"
exec > "$LOG" 2>&1
set -x

echo "### 1. 修备份目录权限（原为 root:root 000，相册扫不到）"
chown -R 1000:root "/vol1/1000/Photos/U盘导入" 2>/dev/null
chmod -R u+rwX,go+rX "/vol1/1000/Photos/U盘导入" 2>/dev/null
ls -la "/vol1/1000/Photos/U盘导入" 2>/dev/null
ls -la "/vol1/1000/Photos/U盘导入/sdb1" 2>/dev/null | head -6

echo
echo "### 2. 清理 NAS 系统盘的误备份"
du -sh /vol1/USB-Backup 2>/dev/null
rm -rf /vol1/USB-Backup 2>/dev/null
if [ -d /vol1/USB-Backup ]; then echo "!! 删除失败，仍存在"; ls -la /vol1/USB-Backup; else echo "已彻底删除 /vol1/USB-Backup"; fi

echo
echo "### 3. 给备份脚本注入自动权限修复（rsync 之后执行）"
if ! grep -q 'u+rwX,go+rX' /usr/local/sbin/usb-backup.sh; then
    sed -i '/^sync$/i chown -R 1000:root "$TARGET" 2>/dev/null || true\nchmod -R u+rwX,go+rX "$TARGET" 2>/dev/null || true' /usr/local/sbin/usb-backup.sh
    echo "已注入"
else
    echo "已存在，跳过"
fi
grep -n -E 'chown -R 1000|chmod -R u\+rwX' /usr/local/sbin/usb-backup.sh

echo
echo "### 4. 当前 udev 规则（应只有 sd* 一条）"
cat /etc/udev/rules.d/90-usb-autobackup.rules

echo
echo "### 5. 脚本关键参数"
grep -n -E 'DEST_NAME=|LC_ALL=C tr|exec 9>|flock -w' /usr/local/sbin/usb-backup.sh

echo
echo "### 6. 服务与磁盘"
systemctl list-units 'usb-autobackup*' --all --no-pager | head -8
df -h /vol1

echo
echo "### DONE"
