#!/usr/bin/env bash
LOG=/vol1/1000/Photos/_v63.txt
exec > "$LOG" 2>&1
echo "############ 部署 v6.3（移除 remount） ############"
date
echo
SRV="http://192.168.0.44:8091"
dl() {
    if command -v curl >/dev/null 2>&1; then curl -fsSL "$1" -o "$2" && return 0; fi
    if command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1" && return 0; fi
    return 1
}
echo "--- curl/wget 可用性 ---"
command -v curl >/dev/null 2>&1 && echo "  curl: yes" || echo "  curl: no"
command -v wget >/dev/null 2>&1 && echo "  wget: yes" || echo "  wget: no"
echo
dl "$SRV/usb-backup-v63.sh" /tmp/usb-backup-v6.sh || { echo "!! 下载 v63 失败"; exit 1; }
dl "$SRV/deploy-v6.sh"     /tmp/deploy-v6.sh     || { echo "!! 下载 deploy 失败"; exit 1; }
ls -l /tmp/usb-backup-v6.sh /tmp/deploy-v6.sh
echo
echo "--- 下载内容首行 ---"
head -3 /tmp/usb-backup-v6.sh
echo
bash /tmp/deploy-v6.sh
echo "deploy_rc=$?"