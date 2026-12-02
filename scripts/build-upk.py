#!/usr/bin/env python3
"""Build native UGOS Pro packages for both supported architectures."""

import argparse
import json
import os
import re
import runpy
import shlex
import shutil
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
ARCHES = ("amd64", "arm64")


def read_rules():
    script = (ROOT / "nas/bin/usb-backup.sh").read_text(encoding="utf-8")

    def array(name):
        match = re.search(rf"^{name}=\(\n(.*?)^\)", script, flags=re.M | re.S)
        if not match:
            raise ValueError(f"Missing {name} in the fnOS USB policy")
        return shlex.split(match[1])

    return {"media": array("IMAGE_EXTS") + array("VIDEO_EXTS"), "prune": array("PRUNE_DIRS")}


def build_web(stage):
    source = ROOT / "ugos/frontend"
    frontend = stage / "frontend"
    frontend.mkdir()
    for name in ("package.json", "package-lock.json", "bridge.js"):
        shutil.copy2(source / name, frontend)
    html = (ROOT / "monitor/fpk/app/index.html").read_text(encoding="utf-8")
    start, script, end = re.fullmatch(r"(.*)<script>(.*?)</script>(.*)", html, re.S).groups()
    (frontend / "dashboard.js").write_text("import './bridge.js';\n" + script, encoding="utf-8")
    www = stage / "rootfs_common/www"
    www.mkdir(parents=True)
    (www / "index.html").write_text(
        start + '<script defer src="./dashboard.js"></script>' + end, encoding="utf-8"
    )
    subprocess.run(["npm", "ci", "--no-audit", "--no-fund"], cwd=frontend, check=True)
    subprocess.run(
        [str(frontend / "node_modules/.bin/esbuild"), "dashboard.js", "--bundle", "--format=iife",
         "--target=es2020", "--legal-comments=linked", f"--outfile={www / 'dashboard.js'}"],
        cwd=frontend, check=True,
    )
    icon = runpy.run_path(str(ROOT / "scripts/build-fpk.py"))["icon"](256)
    (www.parent / "icon.png").write_bytes(icon)
    (www / "icon.png").write_bytes(icon)
    (www.parent / "media.json").write_text(json.dumps(read_rules()) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=int, required=True, help="UGOS build number, 1–9999")
    parser.add_argument("--output", type=Path, default=ROOT / "dist", help="directory for the two UPKs")
    args = parser.parse_args()
    if not 1 <= args.build <= 9999:
        parser.error("--build must be between 1 and 9999")
    for program in ("go", "node", "npm", "ugcli"):
        if not shutil.which(program):
            parser.error(f"{program} must be installed in the Linux build environment")

    with tempfile.TemporaryDirectory(prefix="usbbackup-upk-") as directory:
        stage = Path(directory)
        shutil.copy2(ROOT / "ugos/project.yaml", stage)
        build_web(stage)
        for arch in ARCHES:
            binary = stage / f"rootfs_{arch}/bin/usbbackup"
            binary.parent.mkdir(parents=True)
            subprocess.run(
                ["go", "build", "-trimpath", "-buildvcs=false", "-ldflags=-s -w", "-o", str(binary), "."],
                cwd=ROOT / "ugos", env={**os.environ, "GOOS": "linux", "GOARCH": arch, "CGO_ENABLED": "0"},
                check=True,
            )
        subprocess.run(["ugcli", "pack", "--build", str(args.build)], cwd=stage, check=True)
        packages = sorted((stage / "build_dir/pkgs/upk").glob("*.upk"))
        if len(packages) != len(ARCHES) or {pkg.name.split("_")[0] for pkg in packages} != set(ARCHES):
            raise RuntimeError(f"Expected amd64 and arm64 packages, found {packages}")
        args.output.mkdir(parents=True, exist_ok=True)
        for package in packages:
            result = args.output / package.name
            shutil.copy2(package, result)
            print(result)


if __name__ == "__main__":
    main()
