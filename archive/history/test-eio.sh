#!/usr/bin/env bash
# EIO 根因定位：对比有无 bwlimit/timeout 的行为
LOG=/vol1/1000/Photos/_eio.txt
exec > "$LOG" 2>&1
echo "############ EIO 根因定位 ############"
date
echo

echo "===== 1. kern.log 里的 USB/IO 事件 ====="
grep -iE 'usb.*reset|reset.*usb|I/O error|blk_update|dev sdb|exfat|sd 1:0|sd 2:0' /var/log/kern.log 2>/dev/null | tail -30
echo "  ---- (无输出=内核没记录 IO 错误) ----"
echo

echo "===== 2. 目标文件 ====="
F=/vol00/Storage_Device/DCIM/Camera01/VID_20260401_183335_854.mp4
ls -l "$F" 2>&1
echo

echo "===== 3. 测试A：dd 顺序读完整文件（310MB）====="
time dd if="$F" of=/dev/null bs=1M 2>&1 | tail -4
echo

echo "===== 4. 测试B：rsync 不限速 ====="
rm -f /vol1/tmp_eio_a.mp4
T0=$(date +%s)
rsync -a --no-perms "$F" /vol1/tmp_eio_a.mp4 2>&1 | tail -6
RC=$?
T1=$(date +%s)
echo "  rc=$RC  耗时=$((T1-T0))s"
ls -l /vol1/tmp_eio_a.mp4 2>/dev/null
echo

echo "===== 5. 测试C：rsync --bwlimit=20M ====="
rm -f /vol1/tmp_eio_b.mp4
T0=$(date +%s)
rsync -a --no-perms --bwlimit=20M "$F" /vol1/tmp_eio_b.mp4 2>&1 | tail -6
RC=$?
T1=$(date +%s)
echo "  rc=$RC  耗时=$((T1-T0))s"
ls -l /vol1/tmp_eio_b.mp4 2>/dev/null
echo

echo "===== 6. 测试D：rsync --timeout=30 ====="
rm -f /vol1/tmp_eio_c.mp4
T0=$(date +%s)
rsync -a --no-perms --timeout=30 "$F" /vol1/tmp_eio_c.mp4 2>&1 | tail -6
RC=$?
T1=$(date +%s)
echo "  rc=$RC  耗时=$((T1-T0))s"
echo

echo "===== 7. 测试E：完全复刻生产参数（慢）====="
rm -f /vol1/tmp_eio_d.mp4
T0=$(date +%s)
rsync -rltD --safe-links --partial-dir=.rsync-partial --timeout=30 \
      --chown=1000:root --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r --stats \
      --human-readable --bwlimit=20M "$F" /vol1/tmp_eio_d.mp4 2>&1 | tail -12
RC=$?
T1=$(date +%s)
echo "  rc=$RC  耗时=$((T1-T0))s"
echo

echo "===== 8. 清理 ====="
rm -f /vol1/tmp_eio_*.mp4
echo "  已清理"
echo

echo "===== 9. USB 控制器最终状态 ====="
dmesg 2>/dev/null | tail -15
echo

echo "############ 结束 ############"
