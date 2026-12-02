#!/usr/bin/env bash
# =============================================================================
# 参数化临时容器部署入口（替代旧版硬编码 IP 的 scan.sh）
# 用法（在宿主机命名空间执行）:
#   SRV="http://<电脑IP>:8091" bash scan-deploy.sh
# 前提：电脑端在项目根目录启动静态服务：
#   python -m http.server 8091 --bind 0.0.0.0 --directory <项目根目录>
# =============================================================================
set -euo pipefail

SRV="${SRV:-${1:-}}"
if [ -z "$SRV" ]; then
    echo "用法: SRV=\"http://<电脑IP>:8091\" bash $0" >&2
    exit 1
fi
SRV="${SRV%/}"

WORKDIR=$(mktemp -d /tmp/usb-autobackup-deploy.XXXXXX)
trap 'rm -rf "$WORKDIR"' EXIT

dl() {
    local url="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$dst"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$dst" "$url"
    else
        echo "!! 缺少 curl 和 wget" >&2
        return 1
    fi
}

FILES=(
    "nas/install.sh"
    "nas/bin/usb-backup.sh"
    "nas/bin/usb-scan-all.sh"
    "nas/bin/usb-camera-import.sh"
    "nas/bin/usb-diag.sh"
    "nas/bin/usb-set-ro.sh"
    "nas/lib/monitor.sh"
    "nas/lib/backup-status.py"
    "nas/lib/backup-target.py"
    "nas/config/usb-autobackup.conf.example"
    "nas/systemd/usb-autobackup@.service"
    "nas/systemd/usb-camera-import.service"
    "nas/systemd/usb-scan-all.service"
    "nas/systemd/usb-scan-all.timer"
    "nas/udev/65-usb-autobackup-ro.rules"
    "nas/udev/90-usb-autobackup.rules"
    "nas/logrotate/usb-autobackup"
)

echo "=== 从 $SRV 拉取部署文件 ==="
for f in "${FILES[@]}"; do
    echo "  下载 $f"
    dl "$SRV/$f" "$WORKDIR/$f"
done

echo
echo "=== 执行一体化安装 ==="
bash "$WORKDIR/nas/install.sh" install
