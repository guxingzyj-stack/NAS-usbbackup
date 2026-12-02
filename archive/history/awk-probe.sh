#!/usr/bin/env bash
# 在 NAS 上验证 awk 数字输出行为
echo "=== awk 实现 ==="
readlink -f /usr/bin/awk
echo "OFMT/CONVFMT:"
awk 'BEGIN { print "  OFMT=" OFMT; print "  CONVFMT=" CONVFMT }'
echo

SAMPLE='Total transferred file size: 37,331,312,640 bytes'

echo "=== 当前写法：print \$2 ==="
printf '%s\n' "$SAMPLE" | awk -F: '{ gsub(/[^0-9]/, "", $2); print ($2 == "" ? "0" : $2); exit }'

echo "=== 修复写法：printf %s ==="
printf '%s\n' "$SAMPLE" | awk -F: '{ gsub(/[^0-9]/, "", $2); if ($2 == "") printf "0\n"; else printf "%s\n", $2; exit }'

echo
echo "=== 小数字对比（3,733,131,264）==="
S2='Total transferred file size: 3,733,131,264 bytes'
echo -n "  print  : "; printf '%s\n' "$S2" | awk -F: '{ gsub(/[^0-9]/, "", $2); print $2 }'
echo -n "  printf : "; printf '%s\n' "$S2" | awk -F: '{ gsub(/[^0-9]/, "", $2); printf "%s\n", $2 }'

echo
echo "=== 超大数字（1.5 TB）==="
S3='Total transferred file size: 1,649,267,441,664 bytes'
echo -n "  print  : "; printf '%s\n' "$S3" | awk -F: '{ gsub(/[^0-9]/, "", $2); print $2 }'
echo -n "  printf : "; printf '%s\n' "$S3" | awk -F: '{ gsub(/[^0-9]/, "", $2); printf "%s\n", $2 }'

echo
echo "=== 强制字符串转换的另一种写法 ==="
echo -n "  \$2\"\"   : "; printf '%s\n' "$SAMPLE" | awk -F: '{ gsub(/[^0-9]/, "", $2); print $2 "" }'
