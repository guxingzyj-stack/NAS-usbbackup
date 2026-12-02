#!/usr/bin/env python3
"""Pure-Python cross-platform .deb builder for fnos-usb-autobackup."""

from __future__ import annotations

import argparse
import hashlib
import io
import math
import pathlib
import tarfile
import time


PACKAGE_NAME = "fnos-usb-autobackup"
DEFAULT_VERSION = "7.2.6"

FILE_MAP = [
    ("nas/bin/usb-backup.sh", "usr/local/sbin/usb-backup.sh", 0o755),
    ("nas/bin/usb-scan-all.sh", "usr/local/sbin/usb-scan-all.sh", 0o755),
    ("nas/bin/usb-camera-import.sh", "usr/local/sbin/usb-camera-import.sh", 0o755),
    ("nas/bin/usb-diag.sh", "usr/local/sbin/usb-diag.sh", 0o755),
    ("nas/bin/usb-set-ro.sh", "usr/local/sbin/usb-set-ro.sh", 0o755),
    ("nas/lib/monitor.sh", "usr/local/lib/usb-autobackup/monitor.sh", 0o644),
    ("nas/lib/backup-status.py", "usr/local/lib/usb-autobackup/backup-status.py", 0o644),
    ("nas/lib/backup-target.py", "usr/local/lib/usb-autobackup/backup-target.py", 0o644),
    ("nas/config/usb-autobackup.conf.example", "etc/usb-autobackup.conf", 0o644),
    ("nas/systemd/usb-autobackup@.service", "etc/systemd/system/usb-autobackup@.service", 0o644),
    ("nas/systemd/usb-camera-import.service", "etc/systemd/system/usb-camera-import.service", 0o644),
    ("nas/systemd/usb-scan-all.service", "etc/systemd/system/usb-scan-all.service", 0o644),
    ("nas/systemd/usb-scan-all.timer", "etc/systemd/system/usb-scan-all.timer", 0o644),
    ("nas/udev/65-usb-autobackup-ro.rules", "etc/udev/rules.d/65-usb-autobackup-ro.rules", 0o644),
    ("nas/udev/90-usb-autobackup.rules", "etc/udev/rules.d/90-usb-autobackup.rules", 0o644),
    ("nas/logrotate/usb-autobackup", "etc/logrotate.d/usb-autobackup", 0o644),
]


def normalize_lf_bytes(data: bytes) -> bytes:
    if data.startswith(b"\xef\xbb\xbf"):
        data = data[3:]
    return data.replace(b"\r\n", b"\n")


def add_dir(tf: tarfile.TarFile, arcname: str, mtime: int) -> None:
    info = tarfile.TarInfo(arcname)
    info.type = tarfile.DIRTYPE
    info.mode = 0o755
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = mtime
    tf.addfile(info)


def add_file(tf: tarfile.TarFile, arcname: str, payload: bytes, mode: int, mtime: int) -> None:
    info = tarfile.TarInfo(arcname)
    info.type = tarfile.REGTYPE
    info.mode = mode
    info.size = len(payload)
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "root"
    info.mtime = mtime
    tf.addfile(info, io.BytesIO(payload))


def build_data_tar(repo_root: pathlib.Path, mtime: int) -> tuple[bytes, int]:
    buf = io.BytesIO()
    total_bytes = 0
    created_dirs: set[str] = set()

    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        add_dir(tf, ".", mtime)
        created_dirs.add(".")

        for src_rel, dst_rel, mode in FILE_MAP:
            src_path = repo_root / src_rel
            if not src_path.is_file():
                raise FileNotFoundError(f"Missing source file: {src_path}")

            parts = dst_rel.split("/")
            for i in range(1, len(parts)):
                d = "./" + "/".join(parts[:i])
                if d not in created_dirs:
                    add_dir(tf, d, mtime)
                    created_dirs.add(d)

            payload = normalize_lf_bytes(src_path.read_bytes())
            total_bytes += len(payload)
            add_file(tf, f"./{dst_rel}", payload, mode, mtime)

    return buf.getvalue(), max(1, math.ceil(total_bytes / 1024))


def build_control_tar(repo_root: pathlib.Path, version: str, installed_kb: int, mtime: int) -> bytes:
    control_text = (
        f"Package: {PACKAGE_NAME}\n"
        f"Version: {version}\n"
        "Section: utils\n"
        "Priority: optional\n"
        "Architecture: all\n"
        f"Installed-Size: {installed_kb}\n"
        "Maintainer: usb-auto-backup <noreply@local>\n"
        "Depends: bash, rsync, ntfs-3g, exfatprogs, util-linux, python3, passwd\n"
        "Recommends: gphoto2, logrotate\n"
        "Description: Automatic read-only USB/SD/camera backup for fnOS\n"
        " Automatically mounts inserted USB drives and SD cards read-only,\n"
        " routes photos and videos to the fnOS Photos library and archives\n"
        " other files separately by partition UUID.\n"
    ).encode("utf-8")

    conffiles_text = b"/etc/usb-autobackup.conf\n"

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        add_dir(tf, ".", mtime)
        add_file(tf, "./control", control_text, 0o644, mtime)
        add_file(tf, "./conffiles", conffiles_text, 0o644, mtime)

        for script_name in ("postinst", "prerm", "postrm"):
            script_path = repo_root / "packaging" / "deb" / script_name
            if not script_path.is_file():
                raise FileNotFoundError(f"Missing maintainer script: {script_path}")
            payload = normalize_lf_bytes(script_path.read_bytes())
            add_file(tf, f"./{script_name}", payload, 0o755, mtime)

    return buf.getvalue()


def ar_member(name: str, payload: bytes, mtime: int) -> bytes:
    header = (
        f"{name:<16}"
        f"{mtime:<12}"
        f"{0:<6}"
        f"{0:<6}"
        f"{'100644':<8}"
        f"{len(payload):<10}"
        "`\n"
    ).encode("ascii")
    if len(header) != 60:
        raise ValueError(f"Invalid ar header length for {name}: {len(header)}")
    pad = b"\n" if len(payload) % 2 == 1 else b""
    return header + payload + pad


def build_deb(repo_root: pathlib.Path, out_dir: pathlib.Path, version: str) -> pathlib.Path:
    mtime = int(time.time())
    data_tgz, installed_kb = build_data_tar(repo_root, mtime)
    control_tgz = build_control_tar(repo_root, version, installed_kb, mtime)

    deb_bytes = (
        b"!<arch>\n"
        + ar_member("debian-binary", b"2.0\n", mtime)
        + ar_member("control.tar.gz", control_tgz, mtime)
        + ar_member("data.tar.gz", data_tgz, mtime)
    )

    out_dir.mkdir(parents=True, exist_ok=True)
    out_path = out_dir / f"{PACKAGE_NAME}_{version}_all.deb"
    out_path.write_bytes(deb_bytes)
    return out_path


def main() -> None:
    parser = argparse.ArgumentParser(description="Build .deb package for fnos-usb-autobackup")
    parser.add_argument("--version", default=DEFAULT_VERSION, help="Base package version")
    parser.add_argument("--dev", action="store_true", help="Append timestamp dev suffix")
    parser.add_argument("--out-dir", default="dist", help="Output directory")
    args = parser.parse_args()

    version = args.version
    if args.dev:
        version = f"{version}+{time.strftime('%Y%m%d.%H%M%S')}"

    repo_root = pathlib.Path(__file__).resolve().parent.parent
    out_dir = (repo_root / args.out_dir).resolve()
    deb_path = build_deb(repo_root, out_dir, version)
    sha256 = hashlib.sha256(deb_path.read_bytes()).hexdigest()
    print(f"BUILT_DEB={deb_path}")
    print(f"VERSION={version}")
    print(f"SIZE={deb_path.stat().st_size}")
    print(f"SHA256={sha256}")


if __name__ == "__main__":
    main()
