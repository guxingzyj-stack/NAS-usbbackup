#!/usr/bin/env python3
"""Write task snapshots and collect progress from a running rsync process."""

import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

STATUS_DIR = Path("/var/lib/usb-autobackup/status")
PROGRESS = re.compile(rb"^\s*([0-9,]+)\s+[0-9]{1,3}%\s+")
NUMBERS = {"total_bytes", "copied_bytes", "speed_bps", "imported", "duplicates"}
BOOT_ID = Path("/proc/sys/kernel/random/boot_id")


def record_path(job_id):
    if not re.fullmatch(r"[0-9]+-[a-f0-9]{12}", job_id):
        raise ValueError("Invalid job ID")
    return STATUS_DIR / f"{job_id}.json"


def write_record(path, record):
    record["updated_at"] = int(time.time())
    terminal = record["state"] != "running"
    if terminal:
        record["finished_at"] = record["updated_at"]

    fd, temporary = tempfile.mkstemp(prefix=".status-", dir=STATUS_DIR)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            os.fchmod(output.fileno(), 0o640)
            json.dump(record, output, ensure_ascii=False)
            if terminal:
                output.flush()
                os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def update(path, fields):
    record = json.loads(path.read_text(encoding="utf-8"))
    record.update(fields)
    write_record(path, record)


def rsync_progress(job_id, phase, offset, expected, args):
    path = record_path(job_id)
    latest_bytes = 0
    previous_bytes = 0
    last_write = time.monotonic()
    last_output = b""
    command = ["rsync", "--info=progress2,name0", "--no-human-readable", "--outbuf=N", *args]
    with subprocess.Popen(command, stdout=subprocess.PIPE) as transfer:
        while chunk := transfer.stdout.read1(8192):
            records = re.split(rb"[\r\n]", last_output + chunk)
            last_output = records.pop()
            if len(last_output) > 65536:
                last_output = b""
            for line in records:
                match = PROGRESS.match(line)
                if match:
                    reported = int(match[1].replace(b",", b""))
                    latest_bytes = max(latest_bytes, min(reported, expected))
                elif line.strip():
                    sys.stdout.buffer.write(line + b"\n")
            current = time.monotonic()
            if current - last_write >= 1:
                rate = int((latest_bytes - previous_bytes) / (current - last_write))
                try:
                    update(path, {"phase": phase, "copied_bytes": offset + latest_bytes, "speed_bps": rate})
                except (OSError, ValueError) as error:
                    print(f"Backup status update failed: {error}", file=sys.stderr)
                previous_bytes = latest_bytes
                last_write = current
        result = transfer.wait()
    if result == 0:
        try:
            update(path, {"copied_bytes": offset + expected, "speed_bps": 0})
        except (OSError, ValueError) as error:
            print(f"Backup status update failed: {error}", file=sys.stderr)
    return result if result >= 0 else 128 - result


def main(args):
    action, *args = args
    if action == "start":
        kind, device, label, phase = args
        job_id = f"{time.time_ns()}-{uuid.uuid4().hex[:12]}"
        write_record(record_path(job_id), {
            "schema": 1,
            "id": job_id,
            "kind": kind,
            "device": device,
            "label": label,
            "phase": phase,
            "state": "running",
            "boot_id": BOOT_ID.read_text(encoding="ascii").strip(),
            "started_at": int(time.time()),
        })
        print(job_id)
    elif action == "update":
        job_id, *pairs = args
        fields = {}
        for pair in pairs:
            key, value = pair.split("=", 1)
            fields[key] = int(value) if key in NUMBERS else value
        update(record_path(job_id), fields)
    elif action == "rsync":
        job_id, phase, offset, expected, *options = args
        return rsync_progress(job_id, phase, int(offset), int(expected), options)
    else:
        raise ValueError(f"Unknown status action: {action}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError) as error:
        sys.exit(f"Backup status failed: {error}")
