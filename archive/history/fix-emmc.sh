#!/usr/bin/env bash
# 紧急修复：解锁 eMMC + 修正 usb-set-ro.sh + 支持整盘设备的 udev 规则
LOG=/vol1/1000/Photos/_fix-emmc.txt
exec > "$LOG" 2>&1

echo "############ 紧急修复 ############"
date
echo

echo "===== 1. 修复前状态 ====="
for d in mmcblk1 mmcblk1p1 mmcblk1p2; do
  echo "  $d ro=$(cat /sys/block/mmcblk1/ro 2>/dev/null)"
done
cat /sys/block/mmcblk1/ro 2>/dev/null | xargs echo "  mmcblk1 ro ="
echo "  根分区挂载: $(findmnt -no SOURCE,OPTIONS / 2>/dev/null)"

echo
echo "===== 2. 解锁 eMMC ====="
for dev in /dev/mmcblk1 /dev/mmcblk1p1 /dev/mmcblk1p2; do
    if blockdev --setrw "$dev" 2>/dev/null; then
        echo "  ✅ $dev -> rw (现 ro=$(blockdev --getro "$dev" 2>/dev/null))"
    else
        echo "  ⚠️ $dev setrw 失败（可能已被占用或不支持）"
    fi
done

echo
echo "===== 3. 验证根分区可写 ====="
if touch /etc/.wtest 2>/dev/null; then
    echo "  ✅ /etc 可写"
    rm -f /etc/.wtest
else
    echo "  ❌ /etc 仍不可写"
fi
if touch /var/log/.wtest 2>/dev/null; then
    echo "  ✅ /var/log 可写"
    rm -f /var/log/.wtest
else
    echo "  ❌ /var/log 仍不可写"
fi

echo
echo "===== 4. 修正 usb-set-ro.sh：硬保护 eMMC ====="
F=/usr/local/sbin/usb-set-ro.sh
cp -a "$F" "${F}.bak-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

# 在 KNAME 校验后立刻插入 eMMC 硬保护（不依赖 /proc/mounts，防止早期启动时误锁）
if grep -q 'v7.2.3 eMMC 硬保护' "$F" 2>/dev/null; then
    echo "  已存在硬保护，跳过"
else
    python3 - "$F" <<'PYEOF'
import io, re, sys
p = sys.argv[1]
s = io.open(p, encoding='utf-8').read()

anchor = '''case "$KNAME" in
    *boot*) exit 0 ;;
esac'''
addition = '''case "$KNAME" in
    *boot*) exit 0 ;;
esac

# v7.2.3 eMMC 硬保护：无论 /proc/mounts 处于什么状态，系统盘一律不锁。
# 原因：开机早期 /proc/mounts 里还没有 "/" 记录，靠挂载点判断会漏掉 mmcblk1，
# 导致 blockdev --setro 把 NAS 系统盘锁成只读，根分区无法写入。
case "$KNAME" in
    mmcblk0|mmcblk0p*|mmcblk1|mmcblk1p*|mmcblk2|mmcblk2p*)
        exit 0 ;;
esac
# 同理，任何带 boot/rootfs 标识的也不要碰
case "$KNAME" in
    *boot*|*rootfs*) exit 0 ;;
esac'''

if anchor in s:
    s = s.replace(anchor, addition, 1)
    io.open(p, 'w', encoding='utf-8', newline='\\n').write(s)
    print("  ✅ 已插入 eMMC 硬保护")
else:
    print("  ⚠️ 未找到插入锚点，需人工检查")
PYEOF
fi

# 顺手把之前过度删除的 /vol 排除补回来（改为精确匹配 1-9，不误伤 /vol00）
if grep -q '/vol\[1-9\]' "$F" 2>/dev/null; then
    echo "  /vol[1-9] 排除已存在"
else
    sed -i 's|        /|/boot\|/boot/\*\|/trim\*)|        /|/boot\|/boot/*\|/vol[1-9]\|/vol[1-9]/*\|/volume[1-9]\|/volume[1-9]/*\|/trim*)|' "$F" 2>/dev/null || true
    if grep -q '/vol\[1-9\]' "$F"; then
        echo "  ✅ 已补回 /vol[1-9] 排除（存储池盘不锁，/vol00 外接卡仍锁）"
    else
        echo "  ⚠️ sed 未生效，稍后人工确认"
    fi
fi

echo
echo "===== 5. 修正 udev 规则：支持整盘设备 ====="
R=/etc/udev/rules.d/90-usb-autobackup.rules
cp -a "$R" "${R}.bak-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true

if grep -q 'KERNEL=="sd\[a-z\]"' "$R" 2>/dev/null; then
    echo "  整盘规则已存在"
else
    # 在第一条规则后追加整盘规则（无分区表的 U 盘/卡只有整盘节点）
    python3 - "$R" <<'PYEOF'
import io, sys
p = sys.argv[1]
s = io.open(p, encoding='utf-8').read()

marker = '# 1. USB U盘 / 移动硬盘 / USB 读卡器'
addition = '''# 0. 整盘无分区表的 U盘/卡（exFAT 直接格式化在整盘上，没有 sdb1 这样的节点）
#    v7.2.3 新增：之前只匹配分区，导致这类设备插入后完全不会触发备份
ACTION=="add", SUBSYSTEM=="block", SUBSYSTEMS=="usb", KERNEL=="sd[a-z]", \\
  ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}!="swap", \\
  ENV{SYSTEMD_WANTS}+="usb-autobackup@%k.service"

''' + marker

if marker in s and 'KERNEL=="sd[a-z]",' not in s:
    s = s.replace(marker, addition, 1)
    io.open(p, 'w', encoding='utf-8', newline='\\n').write(s)
    print("  ✅ 已添加整盘匹配规则")
else:
    print("  ⚠️ 未找到插入点或已存在")
PYEOF
fi

echo
echo "===== 6. 重载规则 ====="
udevadm control --reload-rules 2>&1 && echo "  ✅ udev 规则已重载"
systemctl daemon-reload 2>&1 && echo "  ✅ systemd 已重载"

echo
echo "===== 7. 修复后验证 ====="
echo "  mmcblk1 ro = $(cat /sys/block/mmcblk1/ro 2>/dev/null)"
echo "  根分区: $(findmnt -no SOURCE,OPTIONS / 2>/dev/null)"
echo "  --- usb-set-ro.sh 硬保护 ---"
grep -A3 'v7.2.3 eMMC 硬保护' "$F" 2>/dev/null | head -8
echo "  --- udev 整盘规则 ---"
grep -A2 '整盘无分区表' "$R" 2>/dev/null | head -5

echo
echo "===== 8. 当前块设备 ro 总览 ====="
for d in /sys/block/*; do
    n=$(basename "$d")
    case "$n" in loop*|zram*) continue ;; esac
    echo "  $n ro=$(cat "$d/ro" 2>/dev/null)"
done

echo
echo "############ 完成 ############"
