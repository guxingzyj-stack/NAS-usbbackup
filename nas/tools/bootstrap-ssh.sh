#!/usr/bin/env bash
# =============================================================================
# 一次性 SSH 公钥引导脚本：用于告别“特权 Docker + nsenter + HTTP”后门通道
# 用法（在特权容器内通过 nsenter 执行）:
#   TARGET_USER=zyj bash bootstrap-ssh.sh "ssh-ed25519 AAAA... user@pc"
# 或从文件读取公钥:
#   TARGET_USER=zyj PUBKEY_FILE=/tmp/id_ed25519.pub bash bootstrap-ssh.sh
# 可选环境变量:
#   SETUP_SUDOERS=1  (默认 1，配置最小权限免密 sudo，便于 deploy-deb.ps1 一键升级)
# =============================================================================
set -euo pipefail

[ "$(id -u)" = "0" ] || { echo "请用 root 执行（如通过 nsenter -t 1）" >&2; exit 1; }

TARGET_USER="${TARGET_USER:-zyj}"
SETUP_SUDOERS="${SETUP_SUDOERS:-1}"
PUBKEY="${1:-${SSH_PUBKEY:-}}"
PUBKEY_FILE="${PUBKEY_FILE:-}"

if [ -z "$PUBKEY" ] && [ -n "$PUBKEY_FILE" ] && [ -f "$PUBKEY_FILE" ]; then
    PUBKEY=$(cat "$PUBKEY_FILE")
fi

if [ -z "$PUBKEY" ]; then
    echo "用法: TARGET_USER=zyj bash $0 \"<SSH公钥内容>\"" >&2
    exit 1
fi

# 校验公钥格式是否合理
case "$PUBKEY" in
    ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-nistp*\ *|sk-ssh-*\ *) ;;
    *)
        echo "!! 公钥格式无效，请传入完整的 ssh-ed25519 / ssh-rsa / ecdsa 公钥行" >&2
        exit 1 ;;
esac

# 解析真实用户名与家目录：精确匹配 -> 忽略大小写匹配 -> UID 1000 兜底
PW_LINE=$(getent passwd "$TARGET_USER" 2>/dev/null || true)
if [ -z "$PW_LINE" ]; then
    PW_LINE=$(awk -F: -v u="${TARGET_USER,,}" 'tolower($1)==u {print; exit}' /etc/passwd 2>/dev/null || true)
fi
if [ -z "$PW_LINE" ]; then
    PW_LINE=$(getent passwd 1000 2>/dev/null || true)
fi

if [ -z "$PW_LINE" ]; then
    echo "!! 未找到目标用户 ($TARGET_USER / UID 1000)，当前 UID>=1000 用户：" >&2
    awk -F: '$3>=1000 && $3<65000 {print "  " $1 ":" $3 ":" $6 ":" $7}' /etc/passwd >&2 || true
    exit 1
fi

REAL_USER=$(printf '%s' "$PW_LINE" | cut -d: -f1)
REAL_UID=$(printf '%s' "$PW_LINE" | cut -d: -f3)
REAL_GID=$(printf '%s' "$PW_LINE" | cut -d: -f4)
USER_HOME=$(printf '%s' "$PW_LINE" | cut -d: -f6)
USER_SHELL=$(printf '%s' "$PW_LINE" | cut -d: -f7)

echo "识别到目标账户: user=${REAL_USER} uid=${REAL_UID} gid=${REAL_GID} home=${USER_HOME} shell=${USER_SHELL}"

if [ -z "$USER_HOME" ] || [ "$USER_HOME" = "/" ]; then
    echo "!! 用户 $REAL_USER 的家目录无效: '$USER_HOME'" >&2
    exit 1
fi

if [ ! -d "$USER_HOME" ]; then
    echo "家目录 $USER_HOME 不存在，自动创建..."
    mkdir -p "$USER_HOME"
    chown "${REAL_UID}:${REAL_GID}" "$USER_HOME"
    chmod 755 "$USER_HOME"
fi

SSH_DIR="$USER_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"
mkdir -p "$SSH_DIR"
touch "$AUTH_KEYS"

if grep -qxF "$PUBKEY" "$AUTH_KEYS"; then
    echo "公钥已存在于 $AUTH_KEYS，无需重复添加"
else
    printf '%s\n' "$PUBKEY" >> "$AUTH_KEYS"
    echo "已写入公钥 -> $AUTH_KEYS"
fi

chown -R "${REAL_UID}:${REAL_GID}" "$SSH_DIR"
chmod 700 "$SSH_DIR"
chmod 600 "$AUTH_KEYS"

if [ "$SETUP_SUDOERS" = "1" ]; then
    SUDO_FILE="/etc/sudoers.d/usb-autobackup"
    mkdir -p /etc/sudoers.d
    cat > "$SUDO_FILE" <<EOSUDO
# Least-privilege sudo rules for fnos-usb-autobackup deployment and diagnostics
# Use #<UID> to avoid sudoers treating uppercase usernames (e.g. ZYJ) as User_Alias
Defaults:#${REAL_UID} !requiretty
#${REAL_UID} ALL=(root) NOPASSWD: /usr/bin/dpkg -i --force-confdef --force-confold /tmp/fnos-usb-autobackup_*.deb
#${REAL_UID} ALL=(root) NOPASSWD: /usr/bin/dpkg -i /tmp/fnos-usb-autobackup_*.deb
#${REAL_UID} ALL=(root) NOPASSWD: /usr/bin/apt-get install -f -y
#${REAL_UID} ALL=(root) NOPASSWD: /usr/local/sbin/usb-backup.sh *
#${REAL_UID} ALL=(root) NOPASSWD: /usr/local/sbin/usb-diag.sh
#${REAL_UID} ALL=(root) NOPASSWD: /usr/local/sbin/usb-diag.sh *
#${REAL_UID} ALL=(root) NOPASSWD: /usr/bin/systemctl * usb-*
#${REAL_UID} ALL=(root) NOPASSWD: /bin/systemctl * usb-*
#${REAL_UID} ALL=(root) NOPASSWD: /usr/bin/tail * /var/log/usb-backup.log
EOSUDO
    chmod 0440 "$SUDO_FILE"
    if command -v visudo >/dev/null 2>&1; then
        if visudo -cf "$SUDO_FILE"; then
            echo "已配置最小权限 sudoers -> $SUDO_FILE (visudo 校验通过)"
        else
            echo "!! visudo 校验失败，已自动移除 $SUDO_FILE" >&2
            rm -f "$SUDO_FILE"
            exit 1
        fi
    else
        echo "已配置最小权限 sudoers -> $SUDO_FILE"
    fi
fi

echo
echo "=== 检查 SSH 服务与策略 ==="
if systemctl is-active --quiet ssh || systemctl is-active --quiet sshd; then
    echo "  SSH 服务运行中"
else
    echo "  SSH 服务未运行，尝试启用..."
    systemctl enable --now ssh 2>/dev/null || systemctl enable --now sshd 2>/dev/null || true
fi
ss -tlnp 2>/dev/null | grep -E ':22\b' || true
grep -niE '^(PubkeyAuthentication|AuthorizedKeysFile|AllowUsers|DenyUsers|PermitRootLogin|PasswordAuthentication)' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true

echo
echo "下一步（在您的电脑终端验证）："
echo "  1. 测试登录: ssh ${REAL_USER}@<NAS_IP>"
echo "  2. 验证后即可停用并删除 usb-scan 特权容器，改用 scripts/deploy-deb.ps1 -User ${REAL_USER} 一键部署！"
