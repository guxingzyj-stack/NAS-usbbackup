#!/usr/bin/env bash
# =============================================================================
#  修复：杜绝「只读挂载失败回退读写」导致 exFAT 引导区损坏
#   1) 只读挂载失败 -> 直接放弃，绝不回退到读写挂载
#   2) 复用 fnOS 挂载点时，检查是否只读；不是就卸载重挂为只读
#   3) 卸载前强制 sync + syncfs，确保引导区落盘
#   4) 日志记录实际挂载模式，便于事后排查
# =============================================================================
set -uo pipefail
LOG=/vol1/1000/Photos/_v6.txt
exec > "$LOG" 2>&1

BIN=/usr/local/sbin/usb-backup.sh
echo "############ v6：只读加固 ############"
date
echo
echo "=== 改造前关键片段 ==="
grep -n -A6 'readonly mount failed\|只读挂载失败' "$BIN" || echo "(未找到 fallback 段)"
echo "---"
grep -n -A6 'already mounted by system\|复用系统挂载点' "$BIN" || echo "(未找到复用段)"

# ------------------------------------------------------------------ 1. 备份
cp -a "$BIN" "${BIN}.bak-$(date +%Y%m%d-%H%M%S)"
echo
echo "=== 已备份原脚本 ==="

# ------------------------------------------------------------------ 2. 打补丁
python3 - <<'PYEOF'
import io, re, sys

p = '/usr/local/sbin/usb-backup.sh'
s = io.open(p, encoding='utf-8').read()
changed = []

# ---------- 补丁 1：禁止回退读写 ----------
pat1 = re.compile(
    r'''    if \[ "\$ok" = "0" \]; then\n'''
    r'''        log "只读挂载失败，改默认"\n'''
    r'''        mount "\$DEV" "\$MP" 2>>"\$LOG" \|\| \{ log "挂载失败"; exit 1; \}\n'''
    r'''    fi\n''')
new1 = '''    if [ "$ok" = "0" ]; then
        # 【安全】绝不回退到读写挂载 —— 读写挂载未干净卸载会损坏 exFAT 引导区
        log "!! 只读挂载失败，放弃本次备份（不冒险用读写模式）"
        rmdir "$MP" 2>/dev/null
        exit 1
    fi
'''
if pat1.search(s):
    s = pat1.sub(new1, s)
    changed.append('禁止回退读写')

# ---------- 补丁 2：复用系统挂载点前检查是否只读 ----------
pat2 = re.compile(
    r'''EXIST_MP=\$\(findmnt -rno TARGET --source "\$DEV" 2>/dev/null \| head -n1 \|\| true\)\n'''
    r'''if \[ -n "\$\{EXIST_MP:-\}" \]; then\n'''
    r'''    MP="\$EXIST_MP"; log "复用系统挂载点 \$MP"\n''')
new2 = '''EXIST_MP=$(findmnt -rno TARGET --source "$DEV" 2>/dev/null | head -n1 || true)
if [ -n "${EXIST_MP:-}" ]; then
    # 【安全】只有系统挂载点是只读时才复用；读写挂载一律卸掉自己重挂
    EXIST_OPTS=$(findmnt -rno OPTIONS --source "$DEV" 2>/dev/null | head -n1 || true)
    if echo ",${EXIST_OPTS}," | grep -q ',ro,\\|,ro$'; then
        MP="$EXIST_MP"; log "复用系统只读挂载点 $MP"
    else
        log "系统挂载点是读写模式($EXIST_OPTS)，先卸载再以只读重挂"
        sync
        if umount "$EXIST_MP" 2>>"$LOG"; then
            log "已卸载 $EXIST_MP"
        else
            log "!! 卸载失败（有进程占用），放弃本次备份以免损坏卡"
            exit 1
        fi
        MP="/mnt/usb-autobackup/$SAFE"
        mkdir -p "$MP"
        ok=0
        case "${FSTYPE,,}" in
            vfat|fat|fat32|msdos) mount -t vfat  -o "ro,nosuid,nodev,noexec,utf8=1,umask=0022" "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
            exfat)                mount -t exfat -o "ro,nosuid,nodev,noexec,umask=0022"        "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
            ntfs)                 mount -t ntfs-3g -o "ro,nosuid,nodev,noexec,umask=0022"      "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
            ntfs3)                mount -t ntfs3  -o "ro,nosuid,nodev,noexec"                  "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
            ext4|ext3|ext2|xfs|btrfs|f2fs)
                                  mount -t "$FSTYPE" -o "ro,nosuid,nodev,noexec"              "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
            *)                    mount -o "ro,nosuid,nodev,noexec"                            "$DEV" "$MP" 2>>"$LOG" && ok=1 ;;
        esac
        if [ "$ok" = "0" ]; then
            log "!! 重新只读挂载失败，放弃"
            exit 1
        fi
        WE_MOUNTED=1
        log "已重新以只读挂载 $DEV -> $MP"
    fi
'''
if pat2.search(s):
    s = pat2.sub(new2, s)
    changed.append('复用挂载点强制只读')

# ---------- 补丁 3：卸载前 sync + 记录挂载模式 ----------
pat3 = re.compile(r'''^sync\n''' + r'''if \[ "\$\{UMOUNT_AFTER\}" = "1" \]''', re.M)
new3 = '''# 【安全】卸载前把缓存彻底刷盘，避免 exFAT 引导区只写了一半
sync
sync
findmnt -rno TARGET,OPTIONS --source "$DEV" 2>/dev/null | while read -r _t _o; do
    log "挂载记录: $_t opts=$_o"
done
if [ "${UMOUNT_AFTER}" = "1" ]'''
if pat3.search(s):
    s = pat3.sub(new3, s, count=1)
    changed.append('卸载前双重 sync')

io.open(p, 'w', encoding='utf-8', newline='\n').write(s)
print("已应用补丁:", ", ".join(changed) if changed else "无")
PYEOF

# ------------------------------------------------------------------ 3. 校验
echo
echo "=== 改造后关键片段 ==="
echo "--- 只读失败处理 ---"
grep -n -A4 '只读挂载失败' "$BIN" | head -12
echo "--- 复用挂载点检查 ---"
grep -n -A3 '系统挂载点是读写模式' "$BIN" | head -8
echo "--- 卸载前 sync ---"
grep -n -B1 -A3 '避免 exFAT 引导区只写了一半' "$BIN" | head -10
echo
echo "--- 确认不再有裸 mount（无 ro）---"
grep -n 'mount "\$DEV" "\$MP"' "$BIN" && echo "!! 仍有裸挂载" || echo "OK：无裸挂载"

echo
echo "=== 语法检查 ==="
if bash -n "$BIN"; then echo "  syntax OK"; else echo "  !! SYNTAX ERROR"; fi

echo
echo "=== 当前参数 ==="
grep -n -E '^UMOUNT_AFTER|^NTFS_RW|^VERIFY' "$BIN"

echo
echo "############ 完成 ############"
