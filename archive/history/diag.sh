#!/usr/bin/env bash
# 一次性诊断：把 U 盘自动备份的当前状态全部导出到 Photos 目录
LOG="/vol1/1000/Photos/_diag.txt"
exec > "$LOG" 2>&1

echo "================ fnOS USB auto-backup DIAG ================"
date
echo
echo "=== 1. 块设备 ==="
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT 2>&1
echo
echo "=== 2. 脚本是否落地 ==="
ls -l /usr/local/sbin/usb-backup.sh 2>&1
echo
echo "=== 3. 脚本里的 DEST_NAME / 关键参数 ==="
grep -n -E 'DEST_NAME|COPY_ONLY_NEW|UMOUNT_AFTER|MIN_FREE_MB' /usr/local/sbin/usb-backup.sh 2>&1
echo
echo "=== 4. udev 规则 ==="
cat /etc/udev/rules.d/90-usb-autobackup.rules 2>&1 || echo "NO RULE FILE"
echo
echo "=== 5. systemd 单元 ==="
ls -l /etc/systemd/system/usb-autobackup@.service 2>&1 || echo "NO UNIT FILE"
echo
echo "=== 6. 相关服务实例 ==="
systemctl list-units 'usb-autobackup*' --all --no-pager 2>&1 | head -20
echo
echo "=== 7. 备份日志（最后 120 行）==="
tail -n 120 /var/log/usb-backup.log 2>&1 || echo "NO LOG FILE"
echo
echo "=== 8. 当前挂载的 sd 设备 ==="
mount | grep -E '/dev/sd' 2>&1
echo
echo "=== 9. Photos 目录现状 ==="
ls -la /vol1/1000/Photos/ 2>&1
echo
echo "=== 10. 手动执行备份（逐分区）==="
for d in /sys/block/sd[b-z]/sd[b-z][0-9]*; do
    [ -e "$d" ] || continue
    n=$(basename "$d")
    echo "---------- $n ----------"
    /usr/local/sbin/usb-backup.sh "$n" 2>&1
    echo "exit=$?"
done
echo
echo "=== 11. 执行后 Photos 目录 ==="
ls -la /vol1/1000/Photos/ 2>&1
echo "--- 子目录 ---"
for x in /vol1/1000/Photos/*/; do
    [ -d "$x" ] || continue
    echo "## $x"
    ls -la "$x" 2>&1 | head -15
done
echo
echo "=== 12. 执行后日志尾部 ==="
tail -n 60 /var/log/usb-backup.log 2>&1
echo
echo "================ DIAG END ================"
