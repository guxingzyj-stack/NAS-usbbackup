#!/usr/bin/env bash
# 精确复刻生产环境的 parse_rsync_stat 行为
echo "=== awk: $(readlink -f /usr/bin/awk) ==="
echo "OFMT=$(awk 'BEGIN{print OFMT}')  CONVFMT=$(awk 'BEGIN{print CONVFMT}')"
echo

# ===== 完全照抄生产代码 =====
parse_rsync_stat() {
    local text="$1" label="$2" val
    val=$(printf '%s\n' "$text" | awk -F: -v pat="$label" '$1 ~ pat { gsub(/[^0-9]/, "", $2); print ($2 == "" ? "0" : $2); exit }')
    printf '%s\n' "${val:-0}"
}

SAMPLE="Number of files: 771 (reg: 768, dir: 3)
Number of created files: 49 (reg: 49)
Number of regular files transferred: 61
Total file size: 50,820,123,456 bytes
Total transferred file size: 37,331,312,640 bytes"

echo "=== A. 生产函数原样调用 ==="
F=$(parse_rsync_stat "$SAMPLE" "Number of regular files transferred")
B=$(parse_rsync_stat "$SAMPLE" "Total transferred file size")
echo "  DRY_M_FILES=$F"
echo "  DRY_M_BYTES=$B"
echo -n "  算术测试: "
if [ "$B" -eq "$B" ] 2>/dev/null; then echo "OK ($B 是整数)"; else echo "FAIL ($B 不是整数)"; fi
echo

echo "=== B. 拆解：awk 内部逐步输出 ==="
printf '%s\n' "$SAMPLE" | awk -F: -v pat="Total transferred file size" '
$1 ~ pat {
    printf "  原始 $2 = [%s]\n", $2
    gsub(/[^0-9]/, "", $2)
    printf "  gsub后 $2 = [%s]\n", $2
    printf "  直接 printf %%s = [%s]\n", $2
    printf "  print 输出 = ["
    print ($2 == "" ? "0" : $2)
    printf "  ]\n"
    exit
}'
echo

echo "=== C. 三元表达式类型探测 ==="
printf '%s\n' "$SAMPLE" | awk -F: -v pat="Total transferred file size" '
$1 ~ pat {
    gsub(/[^0-9]/, "", $2)
    x = ($2 == "" ? "0" : $2)
    printf "  三元结果 x = [%s]\n", x
    printf "  x+0 = [%s]\n", x+0
    printf "  length(x) = %d\n", length(x)
    # 关键：x 被赋值后，print 会不会走 OFMT
    printf "  print x = ["
    print x
    printf "  ]\n"
    exit
}'
echo

echo "=== D. 真实 rsync dry-run 统计格式（用 /tmp 造数据）==="
T=$(mktemp -d)
mkdir -p "$T/src" "$T/dst"
dd if=/dev/urandom of="$T/src/big.bin" bs=1M count=8 2>/dev/null
REAL=$(rsync -rltD --stats --dry-run --no-human-readable "$T/src/" "$T/dst/" 2>&1)
echo "  --- 真实输出 ---"
printf '%s\n' "$REAL" | sed 's/^/    /'
echo "  --- 解析结果 ---"
echo "    bytes = [$(parse_rsync_stat "$REAL" "Total transferred file size")]"
echo "    files = [$(parse_rsync_stat "$REAL" "Number of regular files transferred")]"
rm -rf "$T"
echo

echo "=== E. 超大数字边界（模拟 37GB）==="
for v in "37,331,312,640 bytes" "1,649,267,441,664 bytes" "999 bytes"; do
    R=$(printf 'Total transferred file size: %s\n' "$v" | awk -F: '{ gsub(/[^0-9]/, "", $2); print ($2 == "" ? "0" : $2); exit }')
    echo "  输入 [$v] -> 输出 [$R]"
done
