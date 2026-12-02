#!/usr/bin/env bash
# v7.2.1 实机诊断（root 权限，经容器 nsenter 执行）
LOG=/vol1/1000/Photos/_diag7.txt
exec > "$LOG" 2>&1
echo "############ v7.2.1 实机诊断 ############"
date
echo

echo "===== 1. blockdev 可用性 ====="
for p in /sbin/blockdev /usr/sbin/blockdev /bin/blockdev /usr/bin/blockdev; do
    [ -e "$p" ] && echo "  存在: $p"
done
command -v blockdev && echo "  PATH 中: $(command -v blockdev)" || echo "  PATH 中未找到"
echo "  root PATH=$PATH"
echo

echo "===== 2. 卡的实际只读状态 ====="
echo "-- /dev/sdb (整盘) --"
blockdev --getro /dev/sdb 2>&1 || echo "  blockdev 执行失败"
echo "-- /dev/sdb1 (分区) --"
blockdev --getro /dev/sdb1 2>&1 || echo "  blockdev 执行失败"
echo

echo "===== 3. 挂载选项 ====="
findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS --source /dev/sdb1 2>&1
echo

echo "===== 4. usb-set-ro.sh 干跑（看它到底怎么判断） ====="
if [ -x /usr/local/sbin/usb-set-ro.sh ]; then
    echo "-- 用 bash -x 追踪 sdb1 --"
    bash -x /usr/local/sbin/usb-set-ro.sh sdb1 2>&1 | tail -40
else
    echo "  usb-set-ro.sh 不存在"
fi
echo

echo "===== 5. usb-set-ro.sh 里的排除分支 ====="
grep -n -A6 'case "\$m_dst" in' /usr/local/sbin/usb-set-ro.sh 2>/dev/null
echo

echo "===== 6. 定时器状态 ====="
systemctl status usb-scan-all.timer --no-pager -l 2>&1 | head -20
echo
echo "-- service --"
systemctl status usb-scan-all.service --no-pager -l 2>&1 | head -25
echo

echo "===== 7. 定时器配置 ====="
systemctl cat usb-scan-all.timer --no-pager 2>&1
echo

echo "===== 8. udev 规则内容确认 ====="
echo "-- 65 (只读锁) --"
cat /etc/udev/rules.d/65-usb-autobackup-ro.rules 2>/dev/null
echo
echo "-- 90 (备份触发) --"
cat /etc/udev/rules.d/90-usb-autobackup.rules 2>/dev/null
echo

echo "===== 9. sdb1 的 udev 属性 ====="
udevadm info --query=property --name=/dev/sdb1 2>/dev/null | grep -E 'ID_FS|ID_PATH|DEVNAME|SUBSYSTEM' | head -20
echo

echo "===== 10. 最近备份日志（40 行） ====="
tail -n 40 /var/log/usb-backup.log 2>&1
echo

echo "===== 11. 配置文件实际内容 ====="
cat /etc/usb-autobackup.conf 2>/dev/null | grep -vE '^\s*#' | grep -v '^\s*$'
echo

echo "===== 12. 备份目标目录 ====="
ls -la /vol1/1000/Photos/U盘导入/ 2>&1 | head -10
echo "-- 完成标记 --"
find /vol1/1000/Photos/U盘导入 -maxdepth 2 -name '_BACKUP_*.txt' -printf '%TY-%Tm-%Td %TH:%TM  %p\n' 2>/dev/null
echo

echo "############ 结束 ############"
