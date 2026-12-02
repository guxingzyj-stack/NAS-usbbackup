#!/usr/bin/env python3
"""Build an fnOS FPK with the official fnpack already installed on a build host."""

import argparse
import hashlib
import io
import shlex
import struct
import subprocess
import tarfile
import zlib
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "monitor" / "fpk"

REMOTE_BUILD = """
set -eu
stage=$(mktemp -d /tmp/usbbackupmonitor-build.XXXXXX)
trap 'rm -rf -- "$stage"' EXIT
cd "$stage"
/usr/local/bin/fnpack create usbbackupmonitor >&2
cd usbbackupmonitor
tar -xf -
rm -f -- app/.DS_Store app/ui/.DS_Store
chmod 0755 cmd/*
/usr/local/bin/fnpack build "$@" >&2
set -- ./*.fpk
[ "$#" -eq 1 ] && [ -s "$1" ]
cat "$1"
"""


def icon(size):
    def chunk(name, data):
        return (struct.pack(">I", len(data)) + name + data
                + struct.pack(">I", zlib.crc32(name + data)))

    pixels = bytearray()
    for row in range(size):
        pixels.append(0)
        y = (row + 0.5) / size
        for column in range(size):
            x = (column + 0.5) / size
            color = (19, 58, 81)
            if 0.22 < x < 0.78 and 0.58 < y < 0.76:
                color = (103, 225, 185)
            if 0.46 < x < 0.54 and 0.20 < y < 0.54:
                color = (240, 255, 249)
            if 0.43 < y < 0.58 and abs(x - 0.5) < 0.58 - y:
                color = (240, 255, 249)
            pixels.extend(color)
    header = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")


def package_input():
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as archive:
        wizard = tarfile.TarInfo("wizard")
        wizard.type = tarfile.DIRTYPE
        wizard.mode = 0o755
        archive.addfile(wizard)
        for source in sorted(PACKAGE.rglob("*")):
            if source.is_file():
                name = source.relative_to(PACKAGE).as_posix()
                mode = 0o755 if name.startswith("cmd/") else 0o644
                add_file(archive, name, source.read_bytes(), mode)
        for size, name in [(64, "ICON.PNG"), (256, "ICON_256.PNG")]:
            image = icon(size)
            add_file(archive, name, image, 0o644)
            add_file(archive, f"app/ui/images/icon_{size}.png", image, 0o644)
    return buffer.getvalue()


def add_file(archive, name, data, mode):
    member = tarfile.TarInfo(name)
    member.size = len(data)
    member.mode = mode
    archive.addfile(member, io.BytesIO(data))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builder", default="ZYJ@192.168.0.31")
    parser.add_argument("--out-dir", type=Path, default=ROOT / "dist")
    parser.add_argument("--unsigned", action="store_true", help="Build an unsigned package for local testing")
    args = parser.parse_args()
    fields = dict(line.split("=", 1) for line in (PACKAGE / "manifest").read_text(encoding="utf-8").splitlines())
    command = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
               "-o", "ConnectTimeout=10", "--", args.builder, f"bash -c {shlex.quote(REMOTE_BUILD)} fnpack-builder"]
    if args.unsigned:
        command[-1] += " --nosign"
    result = subprocess.run(command, input=package_input(), stdout=subprocess.PIPE, check=True)
    with tarfile.open(fileobj=io.BytesIO(result.stdout)) as package:
        members = {member.name.removeprefix("./") for member in package.getmembers()}
        if not {"manifest", "app.tgz"} <= members:
            raise ValueError(f"Unexpected FPK contents: {sorted(members)}")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    output = args.out_dir / f'{fields["appname"]}_{fields["version"]}_arm64.fpk'
    output.write_bytes(result.stdout)
    print(f"BUILT_FPK={output}")
    print(f"SHA256={hashlib.sha256(result.stdout).hexdigest()}")


if __name__ == "__main__":
    main()
