#!/usr/bin/env bash
# ============================================================
# 一键部署：fnOS 插入 U盘/移动硬盘 自动备份到存储空间
# 用法： sudo bash install.sh
# 卸载： sudo bash install.sh uninstall
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SVC_DST=/etc/systemd/system/usb-autobackup@.service
RULE_DST=/etc/udev/rules.d/90-usb-autobackup.rules
BIN_DST=/usr/local/sbin/usb-backup.sh
LOG=/var/log/usb-backup.log

[ "$(id -u)" = "0" ] || { echo "请用 root 执行： sudo bash $0"; exit 1; }

uninstall() {
    echo "== 卸载 =="
    systemctl stop 'usb-autobackup@*.service' 2>/dev/null
    rm -f "$SVC_DST" "$RULE_DST" "$BIN_DST"
    systemctl daemon-reload
    udevadm control --reload-rules
    echo "已卸载。日志保留在 $LOG，备份数据保留在 存储空间/USB-Backup/"
    exit 0
}
[ "${1:-}" = "uninstall" ] && uninstall

echo "== 1/5 安装依赖 =="
PKGS=()
for p in rsync ntfs-3g exfatprogs; do
    dpkg -s "$p" >/dev/null 2>&1 || PKGS+=("$p")
done
if [ ${#PKGS[@]} -gt 0 ]; then
    echo "  需要安装: ${PKGS[*]}"
    apt-get update -qq 2>/dev/null
    apt-get install -y "${PKGS[@]}" || echo "  ! 依赖安装有失败，NTFS/exFAT 盘可能挂不上"
else
    echo "  依赖齐全"
fi
command -v rsync >/dev/null || { echo "缺少 rsync，中止"; exit 1; }

echo "== 2/5 部署脚本 =="
install -m 0755 "$HERE/usb-backup.sh" "$BIN_DST"
touch "$LOG"
chmod 0644 "$LOG"
echo "  -> $BIN_DST"

echo "== 3/5 部署 systemd 服务 =="
install -m 0644 "$HERE/usb-autobackup@.service" "$SVC_DST"
systemctl daemon-reload
echo "  -> $SVC_DST"

echo "== 4/5 部署 udev 规则 =="
install -m 0644 "$HERE/90-usb-autobackup.rules" "$RULE_DST"
udevadm control --reload-rules
udevadm trigger --subsystem-match=block --action=add
echo "  -> $RULE_DST"

echo "== 5/5 自检 =="
for c in blkid mountpoint rsync flock; do
    printf '  %-12s %s\n' "$c" "$(command -v $c || echo '缺失!')"
done
echo
echo "部署完成。现在插上 U 盘或移动硬盘即可。"
echo "查看进度： tail -f $LOG"
echo "备份位置： 存储空间根目录 /USB-Backup/<U盘卷标>/"
echo
echo "手动测试： sudo /usr/local/sbin/usb-backup.sh sda1   （换成实际分区名 lsblk 查）"
