#!/usr/bin/env bash
# =============================================================================
# 自动化回归测试套件 (v7.2)
# 覆盖：
#   1. 全部生产脚本与 deb 钩子语法校验 (bash -n)
#   2. 垃圾目录剪枝（含 .rsync-partial / FOUND.001 / $RECYCLE.BIN）与媒体分流统计
#   3. pick_new 同名卡 UUID 防冲突（保证绝不覆写既有 .usb-autobackup-id）
#   4. parse_rsync_stat 增量空间预检字节解析准确性
#   5. 相机历史归档去重、同名文件保留、失败批次隔离
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

echo "=== [Test 1/6] Bash 语法门禁检查 ==="
COUNT=0
for f in $(find nas packaging/deb tests -type f \( -name '*.sh' -o -path 'packaging/deb/*' \) | sort); do
    bash -n "$f"
    echo "  [OK] $f"
    COUNT=$((COUNT + 1))
done
echo "  通过脚本数: $COUNT"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo
echo "=== [Test 2/6] 垃圾目录剪枝、半成品隔离与计数一致性测试 ==="
MP="$TMP/card"
mkdir -p \
    "$MP/DCIM/100CANON" \
    "$MP/\$RECYCLE.BIN" \
    "$MP/System Volume Information" \
    "$MP/.Trashes" \
    "$MP/.thumbnails" \
    "$MP/.rsync-partial" \
    "$MP/FOUND.001"

: > "$MP/DCIM/100CANON/IMG_001.JPG"
: > "$MP/DCIM/100CANON/video.Mp4"
: > "$MP/DCIM/100CANON/10月22日.mp4"
: > "$MP/DCIM/100CANON/photo.avif"
: > "$MP/DCIM/100CANON/clip.THM"
: > "$MP/DCIM/100CANON/clip.LRV"
: > "$MP/DCIM/100CANON/._IMG_001.JPG"
: > "$MP/\$RECYCLE.BIN/deleted.jpg"
: > "$MP/System Volume Information/WPSettings.dat"
: > "$MP/.Trashes/x.mp4"
: > "$MP/.thumbnails/thumb.jpg"
: > "$MP/.rsync-partial/half_video.mp4"
: > "$MP/FOUND.001/FILE0001.CHK"
: > "$MP/.DS_Store"
: > "$MP/notes.pdf"

eval "$(sed -n '/^IMAGE_EXTS=(/,/^monitor_update phase=scanning/p' nas/bin/usb-backup.sh | sed '$d')"

MLIST="$TMP/mlist"
OLIST="$TMP/olist"
find "$MP" \( -type d \( "${PRUNE_EXPR[@]}" \) -prune \) -o \
    \( -type f \( "${FIND_MEDIA[@]}" \) ! -name '.DS_Store' ! -name '._*' ! -iname '*.thm' ! -iname '*.lrv' -printf '%P\0' \) \
    > "$MLIST"
find "$MP" \( -type d \( "${PRUNE_EXPR[@]}" \) -prune \) -o \
    \( -type f ! \( "${FIND_MEDIA[@]}" \) ! -name '.DS_Store' ! -name '._*' ! -iname '*.thm' ! -iname '*.lrv' -printf '%P\0' \) \
    > "$OLIST"

MC=$(tr -cd '\0' < "$MLIST" | wc -c | tr -d ' ')
OC=$(tr -cd '\0' < "$OLIST" | wc -c | tr -d ' ')
[ "$MC" -eq 4 ] || { echo "FAIL: expected 4 media files, got $MC"; exit 1; }
[ "$OC" -eq 1 ] || { echo "FAIL: expected 1 other file, got $OC"; exit 1; }

# 模拟目标目录中同时存在正式文件与 .rsync-partial 半截文件，确保统计不把半成品算入
TARGET="$TMP/target"
mkdir -p "$TARGET/DCIM/100CANON" "$TARGET/.rsync-partial"
: > "$TARGET/DCIM/100CANON/IMG_001.JPG"
: > "$TARGET/DCIM/100CANON/photo.avif"
: > "$TARGET/DCIM/100CANON/video.Mp4"
: > "$TARGET/DCIM/100CANON/10月22日.mp4"
: > "$TARGET/.rsync-partial/incomplete.mp4"

IMG_N=$(find "$TARGET" \( -type d -name '.rsync-partial' -prune \) -o \( -type f \( "${FIND_IMG[@]}" \) -print \) | wc -l | tr -d ' ')
VID_N=$(find "$TARGET" \( -type d -name '.rsync-partial' -prune \) -o \( -type f \( "${FIND_VID[@]}" \) -print \) | wc -l | tr -d ' ')
[ "$IMG_N" -eq 2 ] && [ "$VID_N" -eq 2 ] || { echo "FAIL: expected IMG=2 VID=2, got IMG=$IMG_N VID=$VID_N"; exit 1; }
echo "  [OK] 过滤与排除 .rsync-partial 计数精确匹配 (MC=4, IMG=2, VID=2, OC=1)"

echo
echo "=== [Test 3/6] pick_new 同名卡冲突隔离测试 ==="
eval "$(sed -n '/^pick_new()/,/^}/p' nas/bin/usb-backup.sh)"
DEST_ROOT="$TMP/dest"
mkdir -p "$DEST_ROOT"
UUID="AAAA1111-2222"; KNAME="sdb1"
D1=$(pick_new "$DEST_ROOT" "EOS_DIGITAL")
UUID="AAAA1111-9999"; KNAME="sdc1"   # 故意前 8 位相同！
D2=$(pick_new "$DEST_ROOT" "EOS_DIGITAL")
UUID="AAAA1111-8888"; KNAME="sdd1"   # 第三张前 8 位也相同！
D3=$(pick_new "$DEST_ROOT" "EOS_DIGITAL")

[ "$D1" != "$D2" ] && [ "$D2" != "$D3" ] && [ "$D1" != "$D3" ] || { echo "FAIL: collision in pick_new: $D1 | $D2 | $D3"; exit 1; }
[ "$(cat "$D1/.usb-autobackup-id")" = "AAAA1111-2222" ] || { echo "FAIL: D1 id overwritten"; exit 1; }
[ "$(cat "$D2/.usb-autobackup-id")" = "AAAA1111-9999" ] || { echo "FAIL: D2 id overwritten"; exit 1; }
[ "$(cat "$D3/.usb-autobackup-id")" = "AAAA1111-8888" ] || { echo "FAIL: D3 id overwritten"; exit 1; }
echo "  [OK] 三张同名且前 8 位 UUID 碰撞的卡均安全隔离: $(basename "$D1"), $(basename "$D2"), $(basename "$D3")"

echo
echo "=== [Test 4/6] rsync --dry-run 统计解析测试 ==="
eval "$(sed -n '/^parse_rsync_stat()/,/^}/p' nas/bin/usb-backup.sh)"
SAMPLE_STATS="Number of files: 771 (reg: 768, dir: 3)
Number of created files: 49 (reg: 49)
Number of regular files transferred: 61
Total file size: 50,820,123,456 bytes
Total transferred file size: 37,331,312,640 bytes"

F_CNT=$(parse_rsync_stat "$SAMPLE_STATS" "Number of regular files transferred")
B_CNT=$(parse_rsync_stat "$SAMPLE_STATS" "Total transferred file size")
[ "$F_CNT" -eq 61 ] || { echo "FAIL: expected 61 files, got $F_CNT"; exit 1; }
[ "$B_CNT" -eq 37331312640 ] || { echo "FAIL: expected 37331312640 bytes, got $B_CNT"; exit 1; }
DELTA_MB=$(( (B_CNT + 1048575) / 1048576 ))
[ "$DELTA_MB" -eq 35602 ] || { echo "FAIL: expected 35602 MB, got $DELTA_MB"; exit 1; }
if parse_rsync_stat "" "Total transferred file size" ||
   parse_rsync_stat "Total transferred file size: 3.73313e+10 bytes" "Total transferred file size"; then
    echo "FAIL: missing or invalid rsync statistics were accepted"
    exit 1
fi
echo "  [OK] dry-run 超 10GB 大体积增量字节解析准确 (files=$F_CNT, bytes=$B_CNT, mb=$DELTA_MB)"

echo
echo "=== [Test 5/6] 相机跨批次去重与失败隔离 ==="
eval "$(sed -n '/^import_batch() (/,/^)/p' nas/bin/usb-camera-import.sh)"
DEST_BASE="$TMP/camera-library"
LOG="$TMP/camera.log"
CAM_NAME=Test
TARGET_UID=$(id -u)
TARGET_GID=$(id -g)
OLD_BATCH="$DEST_BASE/相机_Test_20261130-120000"
mkdir -p "$OLD_BATCH"
printf 'alpha' >"$OLD_BATCH/DSC_0001.JPG"

log() { printf '%s\n' "$*" >>"$LOG"; }
monitor_update() { return 0; }
monitor_finish() { return 0; }
chown() { return 0; }  # 权限设置由 NAS 上的 root 服务执行。
gphoto2() {
    [ "$#" -eq 3 ] && [ "$1" = '--get-all-files' ] && [ "$2" = '--filename' ] && [ "$3" = './%F/%f.%C' ] || return 2
    mkdir -p DCIM/{100PHOTO,101PHOTO,102PHOTO}
    if [ "$SIMULATE_DISCONNECT" = 1 ]; then
        printf 'truncated' >DCIM/100PHOTO/partial.MOV
        return 1
    fi
    printf 'alpha' >'DCIM/100PHOTO/旧照片 副本.JPG'
    printf 'bravo' >DCIM/101PHOTO/DSC_0001.JPG
    printf 'delta' >DCIM/102PHOTO/DSC_0001.JPG
}

SIMULATE_DISCONNECT=0
import_batch
shopt -s nullglob
NEW_BATCHES=("$DEST_BASE"/相机_Test_*)
[ "${#NEW_BATCHES[@]}" -eq 2 ] || { echo "FAIL: expected one new camera batch"; exit 1; }
for batch in "${NEW_BATCHES[@]}"; do
    [ "$batch" = "$OLD_BATCH" ] || NEW_BATCH="$batch"
done
[ "$(cat "$NEW_BATCH/DCIM/101PHOTO/DSC_0001.JPG")" = bravo ]
[ "$(cat "$NEW_BATCH/DCIM/102PHOTO/DSC_0001.JPG")" = delta ]
[ "$(cat "$OLD_BATCH/DSC_0001.JPG")" = alpha ]
[ ! -e "$NEW_BATCH/DCIM/100PHOTO" ]
grep -q '新增 2 个，跳过 1 个' "$LOG"

import_batch
grep -q '无新文件，跳过 3 个' "$LOG"
SIMULATE_DISCONNECT=1
if import_batch; then
    echo "FAIL: interrupted camera download succeeded"
    exit 1
fi
NEW_BATCHES=("$DEST_BASE"/相机_Test_*)
STAGING_DIRS=("$DEST_BASE"/.usb-camera-import.*)
[ "${#NEW_BATCHES[@]}" -eq 2 ]
[ "${#STAGING_DIRS[@]}" -eq 0 ]
echo "  [OK] 旧批次重复文件被跳过，同名不同内容均保留，重插和中断不产生新批次"

echo
echo "=== [Test 6/6] 目录读取或预检失败时中断传输 ==="
eval "$(sed -n '/^preparation_failed()/,/^}/p' nas/bin/usb-backup.sh)"
PREFLIGHT=$(sed -n '/^monitor_update phase=scanning/,/^DELTA_FILES=/p' nas/bin/usb-backup.sh | sed '$d')
MEDIA_TARGET="$TMP/preflight/media"
OTHER_TARGET="$TMP/preflight/other"
mkdir -p "$MEDIA_TARGET" "$OTHER_TARGET"
LOG="$TMP/preflight.log"

simulate_failure() (
    trap 'rm -f -- "${MLIST:-}" "${OLIST:-}"' EXIT
    DEV=/dev/mock
    LABEL=TEST
    VERIFY=0
    RSYNC_TIMEOUT=120
    UMOUNT_AFTER=0
    mountpoint() { return 0; }
    monitor_start() { return 0; }
    send_webhook() { return 0; }
    find() {
        if [ "$1" = "$MP" ] && [ "$failure" = scan ]; then return 1; fi
        printf 'example.jpg\0'
    }
    rsync() {
        printf '%s\n' "$*" >>"$TMP/rsync-arguments"
        return 12
    }
    eval "$PREFLIGHT"
)

for failure in scan dry-run; do
    : >"$MEDIA_TARGET/_BACKUP_DONE.txt"
    if simulate_failure; then
        echo "FAIL: $failure failure continued past preflight"
        exit 1
    fi
    [ ! -e "$MEDIA_TARGET/_BACKUP_DONE.txt" ]
    [ -s "$MEDIA_TARGET/_BACKUP_FAILED.txt" ]
    if [ "$failure" = scan ]; then
        [ ! -e "$TMP/rsync-arguments" ]
    else
        [ "$(wc -l <"$TMP/rsync-arguments")" -eq 1 ]
        grep -q -- '--dry-run' "$TMP/rsync-arguments"
    fi
done
echo "  [OK] 扫描和预检失败均清除成功回执，未启动正式传输"

(
    source nas/lib/monitor.sh
    TEST_VOLUME="$TMP/test-volume"
    mkdir -- "$TEST_VOLUME"
    TEST_VOLUME=$(realpath -- "$TEST_VOLUME")
    mountpoint() { [ "$3" = "$TEST_VOLUME" ]; }
    findmnt() {
        local path="${@: -1}"
        [ -e "$path" ] || return 1
        printf '%s\n' "$TEST_VOLUME"
    }
    [ "$(backup_directory "$TEST_VOLUME" "storage/相册 备份")" = "$TEST_VOLUME/storage/相册 备份" ]
    [ -d "$TEST_VOLUME/storage/相册 备份" ]
    if backup_directory "$TEST_VOLUME" "../outside"; then
        echo "FAIL: destination escaped the selected volume"
        exit 1
    fi
    [ ! -e "$TMP/outside" ]
)
echo "  [OK] 可在新目标卷创建备份目录，并拒绝卷外路径"

(
    source nas/lib/monitor.sh
    automatic_pause_file="$TMP/automatic-paused"
    USB_AUTOBACKUP_TRIGGER=automatic
    allow_backup_trigger
    : >"$automatic_pause_file"
    if allow_backup_trigger || automatic_backup_enabled; then
        echo "FAIL: automatic trigger passed while paused"
        exit 1
    fi
    USB_AUTOBACKUP_TRIGGER=manual allow_backup_trigger
    rm -- "$automatic_pause_file"
    allow_backup_trigger
)
echo "  [OK] 仅暂停自动触发，重新开启后恢复"

echo
echo "ALL COMMERCIAL SUITE TESTS PASSED"
