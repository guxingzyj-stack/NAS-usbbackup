#!/usr/bin/env bash
# =============================================================================
# fnOS USB 自动备份 — 一体化安装 / 升级 / 卸载 / 自检脚本 (v7.2.3)
# 用法:
#   sudo bash install.sh            # 安装或升级（保留现有 /etc/usb-autobackup.conf）
#   sudo bash install.sh install    # 同上
#   sudo bash install.sh check      # 仅检查当前部署状态与语法
#   sudo bash install.sh uninstall  # 卸载服务、规则与脚本（保留备份数据与配置）
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ACTION="${1:-install}"

BIN_DIR="/usr/local/sbin"
SYSTEMD_DIR="/etc/systemd/system"
UDEV_DIR="/etc/udev/rules.d"
LOGROTATE_DIR="/etc/logrotate.d"
CONF_DST="/etc/usb-autobackup.conf"
LOG_FILE="/var/log/usb-backup.log"
LIB_DIR="/usr/local/lib/usb-autobackup"

SCRIPTS=(
    "usb-backup.sh"
    "usb-scan-all.sh"
    "usb-camera-import.sh"
    "usb-diag.sh"
    "usb-set-ro.sh"
)
UNITS=(
    "usb-autobackup@.service"
    "usb-camera-import.service"
    "usb-scan-all.service"
    "usb-scan-all.timer"
)
UDEV_RULES=(
    "65-usb-autobackup-ro.rules"
    "90-usb-autobackup.rules"
)
LOGROTATE_CONF="usb-autobackup"

require_root() {
    [ "$(id -u)" = "0" ] || { echo "请用 root 执行：sudo bash $0 $*"; exit 1; }
}

do_check() {
    echo "=== 1. 脚本语法检查 ==="
    local err=0 f
    for f in "${SCRIPTS[@]}"; do
        if [ -f "$BIN_DIR/$f" ]; then
            if bash -n "$BIN_DIR/$f"; then
                echo "  [OK] $BIN_DIR/$f"
            else
                echo "  [ERR] $BIN_DIR/$f 语法错误"
                err=1
            fi
        else
            echo "  [MISSING] $BIN_DIR/$f"
            err=1
        fi
    done

    echo
    echo "=== 2. 配置文件与规则检查 ==="
    for p in "$CONF_DST" "$UDEV_DIR/65-usb-autobackup-ro.rules" "$UDEV_DIR/90-usb-autobackup.rules" \
             "$LOGROTATE_DIR/$LOGROTATE_CONF" "$SYSTEMD_DIR/usb-autobackup@.service" "$SYSTEMD_DIR/usb-scan-all.timer"; do
        if [ -f "$p" ]; then
            echo "  [OK] $p"
        else
            echo "  [MISSING] $p"
            err=1
        fi
    done

    echo
    echo "=== 3. 运行依赖检查 ==="
    local c
    for c in rsync blkid findmnt mountpoint flock lsblk; do
        if command -v "$c" >/dev/null 2>&1; then
            echo "  [OK] $c ($(command -v "$c"))"
        else
            echo "  [MISSING] $c"
            err=1
        fi
    done
    if command -v gphoto2 >/dev/null 2>&1; then
        echo "  [OK] gphoto2 ($(command -v gphoto2)) [可选]"
    else
        echo "  [INFO] gphoto2 未安装（仅影响相机 PTP 直连导入）"
    fi

    echo
    echo "=== 4. 定时器状态 ==="
    systemctl list-timers usb-scan-all.timer --no-pager 2>&1 || true

    return "$err"
}

do_uninstall() {
    require_root
    echo "== 卸载 fnOS USB 自动备份 =="
    systemctl disable --now usb-scan-all.timer 2>/dev/null || true
    systemctl stop usb-scan-all.service usb-camera-import.service 'usb-autobackup@*.service' 2>/dev/null || true

    local f
    for f in "${SCRIPTS[@]}"; do
        rm -f "$BIN_DIR/$f"
    done
    rm -f "$LIB_DIR/monitor.sh" "$LIB_DIR/backup-status.py" "$LIB_DIR/backup-target.py"
    for f in "${UNITS[@]}"; do
        rm -f "$SYSTEMD_DIR/$f"
    done
    for f in "${UDEV_RULES[@]}"; do
        rm -f "$UDEV_DIR/$f"
    done
    rm -f "$LOGROTATE_DIR/$LOGROTATE_CONF"

    systemctl daemon-reload
    udevadm control --reload-rules

    echo "已卸载完成。"
    echo "说明：保留了 $CONF_DST、$LOG_FILE 以及您的所有备份数据。"
}

do_install() {
    require_root
    echo "== 1/6 校验源文件语法 =="
    local f
    for f in "${SCRIPTS[@]}"; do
        [ -f "$HERE/bin/$f" ] || { echo "!! 缺少源文件: $HERE/bin/$f"; exit 1; }
        bash -n "$HERE/bin/$f" || { echo "!! 源文件语法错误: $HERE/bin/$f"; exit 1; }
    done
    echo "  全部脚本语法通过"

    echo "== 2/6 检查并安装依赖 =="
    local pkgs=() p
    for p in rsync ntfs-3g exfatprogs python3 passwd; do
        dpkg -s "$p" >/dev/null 2>&1 || pkgs+=("$p")
    done
    if [ ${#pkgs[@]} -gt 0 ]; then
        echo "  安装基础依赖: ${pkgs[*]}"
        apt-get update -qq 2>/dev/null || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" 2>&1 | tail -5 \
            || echo "  ! 部分基础依赖安装失败，NTFS/exFAT 盘可能无法挂载"
    else
        echo "  基础依赖齐全"
    fi
    if ! dpkg -s gphoto2 >/dev/null 2>&1; then
        echo "  尝试安装可选相机依赖 gphoto2..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y gphoto2 2>/dev/null | tail -2 \
            || echo "  ! gphoto2 安装跳过（仅影响相机 PTP 直连，不影响 U盘/SD卡备份）"
    fi
    command -v rsync >/dev/null 2>&1 || { echo "!! 缺少 rsync，中止安装"; exit 1; }
    command -v python3 >/dev/null 2>&1 || { echo "!! 缺少 Python 3，中止安装"; exit 1; }

    echo "== 3/6 备份旧版并安装核心脚本 =="
    getent group usbbackupstatus >/dev/null || groupadd --system usbbackupstatus || exit 1
    install -d -o root -g usbbackupstatus -m 2750 /var/lib/usb-autobackup/status || exit 1
    getent group usbbackuptarget >/dev/null || groupadd --system usbbackuptarget || exit 1
    install -d -o root -g usbbackuptarget -m 2770 /var/lib/usb-autobackup/target || exit 1
    install -d "$LIB_DIR" || exit 1
    install -m 0644 "$HERE/lib/monitor.sh" "$HERE/lib/backup-status.py" "$HERE/lib/backup-target.py" "$LIB_DIR/" || exit 1
    local stamp bak_file=""
    stamp=$(date +%Y%m%d-%H%M%S)
    if [ -f "$BIN_DIR/usb-backup.sh" ]; then
        bak_file="$BIN_DIR/usb-backup.sh.bak-$stamp"
        cp -a "$BIN_DIR/usb-backup.sh" "$bak_file"
        echo "  已备份旧版 -> $bak_file"
    fi

    for f in "${SCRIPTS[@]}"; do
        install -m 0755 "$HERE/bin/$f" "$BIN_DIR/$f"
        if ! bash -n "$BIN_DIR/$f"; then
            echo "!! 安装后语法校验失败: $BIN_DIR/$f"
            if [ -n "$bak_file" ] && [ -f "$bak_file" ]; then
                cp -a "$bak_file" "$BIN_DIR/usb-backup.sh"
                echo "  已自动回滚 usb-backup.sh"
            fi
            exit 1
        fi
        echo "  -> $BIN_DIR/$f"
    done

    echo "== 4/6 部署配置文件与日志轮转 =="
    if [ -f "$CONF_DST" ]; then
        echo "  保留已有配置: $CONF_DST（示例见 $HERE/config/usb-autobackup.conf.example）"
    else
        install -m 0644 "$HERE/config/usb-autobackup.conf.example" "$CONF_DST"
        echo "  -> $CONF_DST (新创建)"
    fi
    if [ -d "$LOGROTATE_DIR" ]; then
        install -m 0644 "$HERE/logrotate/$LOGROTATE_CONF" "$LOGROTATE_DIR/$LOGROTATE_CONF"
        echo "  -> $LOGROTATE_DIR/$LOGROTATE_CONF"
    fi
    touch "$LOG_FILE"
    chmod 0644 "$LOG_FILE"
    mkdir -p /mnt/usb-autobackup

    echo "== 5/6 部署 systemd 单元与 udev 规则 =="
    for f in "${UNITS[@]}"; do
        install -m 0644 "$HERE/systemd/$f" "$SYSTEMD_DIR/$f"
        echo "  -> $SYSTEMD_DIR/$f"
    done
    for f in "${UDEV_RULES[@]}"; do
        install -m 0644 "$HERE/udev/$f" "$UDEV_DIR/$f"
        echo "  -> $UDEV_DIR/$f"
    done

    systemctl daemon-reload
    systemctl enable usb-scan-all.timer
    systemctl restart usb-scan-all.timer
    udevadm control --reload-rules
    echo "  已启用并重启 usb-scan-all.timer，重载 udev 规则（不盲目触发已有设备）"

    echo "== 6/6 部署后自检 =="
    do_check
}

case "$ACTION" in
    install)   do_install ;;
    uninstall) do_uninstall ;;
    check)     do_check ;;
    *)
        echo "用法: sudo bash $0 [install|uninstall|check]"
        exit 1 ;;
esac
