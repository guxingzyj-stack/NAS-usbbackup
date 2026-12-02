#!/usr/bin/env bash
# 紧急修复：udev 误匹配系统盘 / 全局锁阻塞 / tr locale 报错
LOG="/vol1/1000/Photos/_fix.txt"
exec > "$LOG" 2>&1

echo "### 1. 停止所有正在运行的备份任务"
systemctl stop 'usb-autobackup@*' 2>/dev/null
sleep 2
systemctl list-units 'usb-autobackup*' --all --no-pager | head -12

echo
echo "### 2. 重写 udev 规则：只匹配外接 sd*，不再碰 eMMC 系统盘"
cat > /etc/udev/rules.d/90-usb-autobackup.rules <<'EORULE'
# 只处理 USB / 外接盘（sd*）。绝不再匹配 mmcblk —— 那是 NAS 自己的 eMMC 系统盘。
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[b-z][0-9]*", TAG+="systemd", \
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"
EORULE
cat /etc/udev/rules.d/90-usb-autobackup.rules
udevadm control --reload-rules

echo
echo "### 3. 修 tr 的 locale 报错（用 LC_ALL=C 消除 range-endpoints 警告）"
sed -i 's#| tr -c #| LC_ALL=C tr -c #' /usr/local/sbin/usb-backup.sh
grep -n 'SAFE=' /usr/local/sbin/usb-backup.sh

echo
echo "### 4. 锁改为按分区独立，避免一个慢任务卡死其它盘"
sed -i 's|exec 9>"\$RUN/lock"|exec 9>"$RUN/lock-$KNAME"|' /usr/local/sbin/usb-backup.sh
sed -i 's|flock -w 3600 9|flock -w 1800 9|' /usr/local/sbin/usb-backup.sh
grep -n -E 'exec 9>|flock -w' /usr/local/sbin/usb-backup.sh

echo
echo "### 5. 清理误备份出来的系统分区副本"
du -sh /vol1/USB-Backup 2>/dev/null
ls -la /vol1/USB-Backup 2>/dev/null
rm -rf /vol1/USB-Backup/mmcblk1p1 /vol1/USB-Backup/mmcblk1p2 2>/dev/null
echo "清理后残留:"
find /vol1/USB-Backup -maxdepth 1 -mindepth 1 2>/dev/null || echo "(空或已不存在)"
rmdir /vol1/USB-Backup 2>/dev/null && echo "空目录 /vol1/USB-Backup 已删除"

echo
echo "### 6. 手动备份 U 盘两个分区"
echo "--- sdb1 (小兵U盘, ntfs, 12.7G) ---"
/usr/local/sbin/usb-backup.sh sdb1
echo "rc=$?"
echo "--- sdb4 (XB_PE, vfat, 1.9G) ---"
/usr/local/sbin/usb-backup.sh sdb4
echo "rc=$?"

echo
echo "### 7. 结果检查"
ls -la /vol1/1000/Photos/
echo "--- U盘导入 内容 ---"
find "/vol1/1000/Photos/U盘导入" -maxdepth 2 2>/dev/null | head -40
du -sh "/vol1/1000/Photos/U盘导入"/* 2>/dev/null

echo
echo "### 8. 日志尾部"
tail -n 40 /var/log/usb-backup.log

echo
echo "### DONE"
