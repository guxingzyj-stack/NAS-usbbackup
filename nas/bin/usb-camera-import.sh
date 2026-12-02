#!/usr/bin/env bash
# =============================================================================
# 相机 PTP/MTP 直连自动抓取脚本（通过 gphoto2 导入相册目录）
# =============================================================================
set -uo pipefail

CONF_FILE="${USB_AUTOBACKUP_CONF:-/etc/usb-autobackup.conf}"
if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

MEDIA_ROOT_NAME="${MEDIA_ROOT_NAME:-1000/Photos/U盘导入}"
TARGET_UID="${TARGET_UID:-1000}"
TARGET_GID="${TARGET_GID:-root}"
LOG="${LOG_FILE:-/var/log/usb-backup.log}"
RUN=/run/usb-autobackup
MONITOR_LIB=/usr/local/lib/usb-autobackup/monitor.sh
[ -r "$MONITOR_LIB" ] || MONITOR_LIB="$(dirname -- "${BASH_SOURCE[0]}")/../lib/monitor.sh"
source "$MONITOR_LIB" || exit 1
allow_backup_trigger || exit 0

mkdir -p "$RUN"
exec 9>"$RUN/camera.lock"
flock -w 3600 9 || { echo "[$(date '+%F %T')] [CAM] 相机任务已在运行" >>"$LOG"; exit 0; }
allow_backup_trigger || exit 0

log() {
    mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
    echo "[$(date '+%F %T')] [CAM] $*" >>"$LOG"
}

command -v gphoto2 >/dev/null 2>&1 || { log "未安装 gphoto2，跳过相机导入"; exit 0; }
command -v sha256sum >/dev/null 2>&1 || { log "缺少 sha256sum，无法校验相机导入文件"; exit 1; }

import_batch() (
    local work files dest path size digest duplicates=0 imported=0
    local -a previous_batches=()
    local -A incoming_sizes=() known_digests=()

    # 暂存和发布位于同一文件系统，下载成功后才让相册看到整个批次。
    work=$(mktemp -d "$DEST_BASE/.usb-camera-import.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    files="$work/files"
    mkdir -- "$files" || return 1

    monitor_update phase=downloading
    log "开始下载相机文件到暂存目录"
    if ! (cd "$files" && gphoto2 --get-all-files --filename './%F/%f.%C' </dev/null) 2>&1 | tail -50 >>"$LOG"; then
        log "相机下载失败，本次批次未导入"
        monitor_update "message=相机下载失败，本次批次未导入"
        return 1
    fi

    monitor_update phase=deduplicating
    find "$files" -type f -printf '%s\0%p\0' >"$work/incoming" || return 1
    while IFS= read -r -d '' size && IFS= read -r -d '' path; do
        incoming_sizes[$size]=1
    done <"$work/incoming"
    if [ ! -s "$work/incoming" ]; then
        log "相机没有可导入的文件"
        monitor_finish no_changes imported=0 duplicates=0
        return 0
    fi

    # 历史时间戳目录直接参与去重，无需修改或迁移既有归档。
    for path in "$DEST_BASE"/相机_*; do
        if [ -d "$path" ] && [ ! -L "$path" ]; then
            previous_batches+=("$path")
        fi
    done
    if [ "${#previous_batches[@]}" -gt 0 ]; then
        find "${previous_batches[@]}" -type f -printf '%s\0%p\0' >"$work/previous" || return 1
        while IFS= read -r -d '' size && IFS= read -r -d '' path; do
            [ "${incoming_sizes[$size]:-0}" = 1 ] || continue
            digest=$(sha256sum <"$path") || return 1
            known_digests[${digest%% *}]=1
        done <"$work/previous"
    fi

    while IFS= read -r -d '' size && IFS= read -r -d '' path; do
        digest=$(sha256sum <"$path") || return 1
        digest=${digest%% *}
        if [ "${known_digests[$digest]:-0}" = 1 ]; then
            rm -- "$path" || return 1
            duplicates=$((duplicates + 1))
        else
            known_digests[$digest]=1
            imported=$((imported + 1))
        fi
    done <"$work/incoming"

    if [ "$imported" -eq 0 ]; then
        log "无新文件，跳过 ${duplicates} 个内容相同的文件"
        monitor_finish no_changes imported=0 "duplicates=$duplicates"
        return 0
    fi

    monitor_update phase=publishing
    find "$files" -mindepth 1 -type d -empty -delete || return 1
    chown -R "${TARGET_UID}:${TARGET_GID}" "$files" || return 1
    chmod -R u+rwX,go+rX "$files" || return 1
    dest="$DEST_BASE/相机_${CAM_NAME}_$(date +%Y%m%d-%H%M%S)"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        dest="${dest}_${work##*.}"
    fi
    # 旧版 GNU mv 的 -n 跳过时也会返回 0，确认暂存目录确实已移走。
    mv -nT -- "$files" "$dest" && [ ! -e "$files" ] || return 1
    log "相机导入完成：新增 ${imported} 个，跳过 ${duplicates} 个内容相同的文件 -> $dest"
    monitor_finish succeeded "imported=$imported" "duplicates=$duplicates"
)

monitor_start camera PTP/MTP 相机 mounting
trap 'if [ -n "$monitor_id" ]; then monitor_finish failed; fi' EXIT
trap 'monitor_finish interrupted "message=相机导入中断"; exit 130' INT TERM HUP
if ! VOL=$(backup_volume 60 2>&1); then
    log "$VOL"
    monitor_update "message=$VOL"
    exit 1
fi
monitor_update "volume=$VOL"
if ! DEST_BASE=$(backup_directory "$VOL" "$MEDIA_ROOT_NAME"); then
    log "无法在 $VOL 创建相册目标目录"
    monitor_update "message=无法在 $VOL 创建相册目标目录"
    exit 1
fi

log "===== 检测到相机 (PTP/MTP) ====="
monitor_update phase=connecting
gphoto2 --auto-detect 2>&1 | tee -a "$LOG" >/dev/null

for _i in $(seq 1 15); do
    if gphoto2 --summary >/dev/null 2>&1; then
        break
    fi
    sleep 2
done
if ! gphoto2 --summary >/dev/null 2>&1; then
    log "相机未就绪或未被 gphoto2 识别，放弃"
    monitor_update "message=相机未就绪或无法识别"
    exit 1
fi
gphoto2 --summary 2>&1 | head -20 >>"$LOG"

CAM_NAME=$(gphoto2 --auto-detect 2>/dev/null | tail -n +3 | head -n1 \
    | awk '{for(i=1;i<=NF-2;i++) printf "%s_",$i}' \
    | LC_ALL=C tr -c 'A-Za-z0-9._-' '_' | cut -c1-30)
[ -z "${CAM_NAME:-}" ] && CAM_NAME="camera"
monitor_update "label=$CAM_NAME"

if ! import_batch; then
    log "相机导入失败，详见前面的日志"
    exit 1
fi
monitor_id=""
log "===== 相机任务结束 ====="
