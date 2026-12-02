# Shared status reporting for the USB backup and camera import entry points.
monitor_id=""
monitor_writer=/usr/local/lib/usb-autobackup/backup-status.py
automatic_pause_file=/var/lib/usb-autobackup/target/automatic-paused

automatic_backup_enabled() {
    [ ! -e "$automatic_pause_file" ] && [ ! -L "$automatic_pause_file" ]
}

allow_backup_trigger() {
    [ "${USB_AUTOBACKUP_TRIGGER:-manual}" != automatic ] || automatic_backup_enabled
}

monitor_start() {
    [ -z "$monitor_id" ] && [ -r "$monitor_writer" ] || return 0
    monitor_id=$(/usr/bin/python3 "$monitor_writer" start "$@" 2>>"$LOG") || monitor_id=""
}

monitor_update() {
    [ -n "$monitor_id" ] || return 0
    /usr/bin/python3 "$monitor_writer" update "$monitor_id" "$@" 2>>"$LOG" || true
}

monitor_finish() {
    monitor_update "state=$1" "${@:2}"
    monitor_id=""
}

monitor_rsync() {
    local phase="$1" offset="$2" expected="$3"
    shift 3
    if [ -n "$monitor_id" ]; then
        /usr/bin/python3 "$monitor_writer" rsync "$monitor_id" "$phase" "$offset" "$expected" "$@"
    else
        rsync "$@"
    fi
}

backup_volume() {
    /usr/bin/python3 -I "${BASH_SOURCE[0]%/*}/backup-target.py" resolve "$1"
}

backup_directory() {
    local volume="$1" name="$2" path parent
    mountpoint -q -- "$volume" || return 1
    path=$(realpath -m -- "$volume/$name") || return 1
    [[ "$path" == "$volume/"* ]] || return 1
    parent="$path"
    while [ ! -e "$parent" ]; do
        [[ "$parent" == "$volume/"* ]] || return 1
        parent="${parent%/*}"
    done
    [ "$(findmnt -n -o TARGET --target "$parent")" = "$volume" ] || return 1
    mkdir -p -- "$path" || return 1
    [ "$(findmnt -n -o TARGET --target "$path")" = "$volume" ] || return 1
    printf '%s\n' "$path"
}
