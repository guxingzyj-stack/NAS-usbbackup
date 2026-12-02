#!/usr/bin/env bash
# 相机 USB 链路压力测试（纯读，不写 NAS）
echo "############ 相机链路压力测试 ############"
date
echo

echo "=== 设备信息 ==="
echo "  product  : $(cat /sys/bus/usb/devices/3-1/product 2>/dev/null)"
echo "  speed    : $(cat /sys/bus/usb/devices/3-1/speed 2>/dev/null) Mbps"
echo "  起始设备号: $(cat /sys/bus/usb/devices/3-1/devnum 2>/dev/null)"
echo

echo "=== 卡上数据规模 ==="
du -sh /vol00/SD_Card/DCIM 2>/dev/null
echo "  mp4 文件数: $(find /vol00/SD_Card/DCIM -name '*.mp4' 2>/dev/null | wc -l)"
echo "  jpg 文件数: $(find /vol00/SD_Card/DCIM -iname '*.jpg' 2>/dev/null | wc -l)"
echo

echo "=== 顺序读取测试（累计目标 ~8GB）==="
TOTAL=0
FAIL=0
COUNT=0
START=$(date +%s)

for f in $(find /vol00/SD_Card/DCIM -name '*.mp4' -size +50M 2>/dev/null | sort | head -12); do
    SZ=$(stat -c%s "$f" 2>/dev/null)
    NAME=$(basename "$f")
    T0=$(date +%s)
    if dd if="$f" of=/dev/null bs=4M status=none 2>/dev/null; then
        T1=$(date +%s)
        D=$((T1 - T0)); [ "$D" -lt 1 ] && D=1
        SPD=$((SZ / 1048576 / D))
        echo "  OK   $NAME  $((SZ/1048576))MB  ${D}s  ${SPD}MB/s"
        TOTAL=$((TOTAL + SZ))
        COUNT=$((COUNT + 1))
    else
        echo "  FAIL $NAME  ($((SZ/1048576))MB)  <<< 读取失败"
        FAIL=$((FAIL + 1))
    fi
    if [ "$TOTAL" -gt 8589934592 ]; then
        echo "  (已达 8GB 目标，停止)"
        break
    fi
done

END=$(date +%s)
ELAPSED=$((END - START))
[ "$ELAPSED" -lt 1 ] && ELAPSED=1

echo
echo "=== 结果汇总 ==="
echo "  读取文件数 : $COUNT"
echo "  成功读取量 : $((TOTAL/1048576)) MB"
echo "  失败文件数 : $FAIL"
echo "  总耗时     : ${ELAPSED}s"
echo "  平均速度   : $((TOTAL/1048576/ELAPSED)) MB/s"
echo

echo "=== 读取后设备状态 ==="
echo "  结束设备号: $(cat /sys/bus/usb/devices/3-1/devnum 2>/dev/null)"
echo "  speed     : $(cat /sys/bus/usb/devices/3-1/speed 2>/dev/null) Mbps"
echo "  块设备 sdc: $(cat /sys/block/sdc/ro 2>/dev/null) (ro 标记)"
echo

echo "=== 小文件（JPG）抽样读取 ==="
JFAIL=0; JOK=0
for f in $(find /vol00/SD_Card/DCIM -iname '*.jpg' 2>/dev/null | head -30); do
    if dd if="$f" of=/dev/null bs=1M status=none 2>/dev/null; then
        JOK=$((JOK + 1))
    else
        JFAIL=$((JFAIL + 1))
        echo "  FAIL $(basename "$f")"
    fi
done
echo "  JPG 成功 $JOK 个 / 失败 $JFAIL 个"
echo

echo "############ 测试完成 ############"
