#!/usr/bin/env python3
"""Share one destination policy between the backup jobs and the fnOS app."""

import json
import os
import re
import stat
import sys
import tempfile
import time
from pathlib import Path

TARGET_DIR = Path("/var/lib/usb-autobackup/target")
MOUNTINFO = Path("/proc/self/mountinfo")
VOLUME = re.compile(r"/vol(ume)?([1-9][0-9]*)")
AUTO = "auto"


class TargetError(ValueError):
    pass


def mounted_volumes():
    mounts = set()
    for line in MOUNTINFO.read_text(encoding="utf-8", errors="replace").splitlines():
        fields = line.split()
        if len(fields) > 4 and VOLUME.fullmatch(fields[4]):
            mounts.add(fields[4])
    return sorted(mounts, key=lambda path: (path.startswith("/volume"), int(VOLUME.fullmatch(path)[2])))


def read_selection():
    try:
        fd = os.open(TARGET_DIR / "volume", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return AUTO
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            raise TargetError("备份目标配置无效，请重新选择存储空间。")
        try:
            data = source.read(65)
            if len(data) > 64:
                raise TargetError("备份目标配置无效，请重新选择存储空间。")
            selected = data.decode("ascii").strip()
        except UnicodeDecodeError as error:
            raise TargetError("备份目标配置无效，请重新选择存储空间。") from error
    if selected != AUTO and not VOLUME.fullmatch(selected):
        raise TargetError("备份目标配置无效，请重新选择存储空间。")
    return selected


def resolve(selection, available):
    if selection == AUTO:
        return available[0] if available else None
    return selection if selection in available else None


def wait_for_volume(seconds):
    selection = read_selection()
    deadline = time.monotonic() + seconds
    while True:
        target = resolve(selection, mounted_volumes())
        if target:
            return target
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(1, remaining))
    if selection == AUTO:
        raise TargetError("没有找到已挂载的 NAS 数据卷。")
    raise TargetError(f"备份目标 {selection} 未挂载。")


def options():
    volumes = mounted_volumes()
    choices = []
    for volume in volumes:
        try:
            fs = os.statvfs(volume)
            choices.append({"path": volume, "free_bytes": fs.f_bavail * fs.f_frsize})
        except OSError:
            choices.append({"path": volume, "free_bytes": None})
    try:
        selected = read_selection()
        return {"selected": selected, "resolved": resolve(selected, volumes), "choices": choices}
    except (OSError, TargetError):
        return {"selected": None, "resolved": None, "choices": choices}


def sync_target_dir():
    directory = os.open(TARGET_DIR, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def automatic_enabled():
    try:
        (TARGET_DIR / "automatic-paused").lstat()
    except FileNotFoundError:
        return True
    return False


def set_automatic(mode):
    marker = TARGET_DIR / "automatic-paused"
    if mode == "on":
        marker.unlink(missing_ok=True)
    elif mode == "off":
        try:
            fd = os.open(marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o640)
        except FileExistsError:
            pass
        else:
            os.close(fd)
    else:
        raise TargetError("无效的自动备份状态。")
    sync_target_dir()


def save_selection(selection):
    if selection != AUTO and selection not in mounted_volumes():
        raise TargetError("请选择已挂载的 NAS 存储空间。")
    fd, temporary = tempfile.mkstemp(prefix=".volume-", dir=TARGET_DIR)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as output:
            os.fchmod(output.fileno(), 0o640)
            output.write(selection + "\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, TARGET_DIR / "volume")
        sync_target_dir()
    finally:
        Path(temporary).unlink(missing_ok=True)


def main(args):
    if args[0] == "resolve":
        print(wait_for_volume(int(args[1])))
    elif args[0] == "options":
        print(json.dumps(options(), ensure_ascii=False))
    elif args[0] == "select":
        save_selection(args[1])
        print(json.dumps(options(), ensure_ascii=False))
    elif args[0] == "automatic":
        print(json.dumps({"enabled": automatic_enabled()}))
    elif args[0] == "set-automatic":
        set_automatic(args[1])
        print(json.dumps({"enabled": automatic_enabled()}))
    else:
        raise TargetError("不支持的备份目标操作。")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except TargetError as error:
        print(error, file=sys.stderr)
        sys.exit(2)
    except OSError:
        print("无法读取或保存备份目标，请检查 NAS 挂载和配置权限。", file=sys.stderr)
        sys.exit(1)
