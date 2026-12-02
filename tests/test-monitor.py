#!/usr/bin/env python3
"""Use the NAS's Linux runtime and rsync to test the monitoring contract."""

import json
import runpy
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class MonitorTest(unittest.TestCase):
    def test_target_selection_and_admin_api(self):
        web = runpy.run_path(str(ROOT / "monitor/fpk/app/server.py"))
        with tempfile.TemporaryDirectory(prefix="usbbackuptarget-test-") as directory:
            root = Path(directory)
            target_dir = root / "target"
            target_dir.mkdir()
            mountinfo = root / "mountinfo"
            volume_one = "29 1 8:1 / /vol1 rw - btrfs /dev/sda1 rw\n"
            volume_two = "30 1 8:2 / /vol2 rw - btrfs /dev/sdb1 rw\n"
            external = "31 1 8:3 / /vol00 rw - exfat /dev/sdc1 rw\n"
            mountinfo.write_text(volume_two + external + volume_one, encoding="utf-8")
            source = (ROOT / "nas/lib/backup-target.py").read_text(encoding="utf-8")
            fixture = source.replace('Path("/var/lib/usb-autobackup/target")', f"Path({str(target_dir)!r})")
            fixture = fixture.replace('Path("/proc/self/mountinfo")', f"Path({str(mountinfo)!r})")
            helper = root / "backup-target.py"
            helper.write_text(fixture, encoding="utf-8")
            tools = runpy.run_path(str(helper))
            web["MonitorHandler"].settings_response.__globals__["TARGET_TOOL"] = helper

            self.assertEqual(tools["wait_for_volume"](0), "/vol1")
            self.assertEqual([x["path"] for x in tools["options"]()["choices"]], ["/vol1", "/vol2"])
            socket_path = str(root / "test.sock")
            with web["MonitorServer"](socket_path, web["MonitorHandler"]) as server:
                running = threading.Thread(target=server.serve_forever)
                running.start()
                try:
                    def select(volume, admin="true", action="set-volume"):
                        header, body = request(socket_path, admin, "target", {"volume": volume}, action).split(b"\r\n\r\n", 1)
                        return int(header.split(b" ", 2)[1]), json.loads(body)

                    def automatic(enabled, admin="true", action="set-automatic"):
                        header, body = request(socket_path, admin, "automatic", {"enabled": enabled}, action).split(b"\r\n\r\n", 1)
                        return int(header.split(b" ", 2)[1]), json.loads(body)

                    self.assertEqual(select("/vol2", admin="false")[0], 403)
                    self.assertEqual(select("/vol2", action=None)[0], 403)
                    self.assertEqual(select("/vol1/../etc")[0], 400)
                    self.assertEqual(select("/vol00")[0], 400)
                    self.assertFalse((target_dir / "volume").exists())
                    code, details = select("/vol2")
                    self.assertEqual((code, details["selected"], details["resolved"]), (200, "/vol2", "/vol2"))
                    self.assertEqual(tools["wait_for_volume"](0), "/vol2")
                    self.assertTrue(tools["automatic_enabled"]())
                    self.assertEqual(automatic(False, admin="false")[0], 403)
                    self.assertEqual(automatic(False, action="set-volume")[0], 403)
                    self.assertEqual(automatic("false")[0], 400)
                    self.assertTrue(tools["automatic_enabled"]())
                    self.assertEqual(automatic(False), (200, {"enabled": False}))
                    self.assertEqual(automatic(False), (200, {"enabled": False}))
                    _, body = request(socket_path, "true", "automatic").split(b"\r\n\r\n", 1)
                    self.assertEqual(json.loads(body), {"enabled": False})
                    self.assertEqual(tools["wait_for_volume"](0), "/vol2")
                    self.assertEqual(automatic(True), (200, {"enabled": True}))
                    self.assertTrue(tools["automatic_enabled"]())
                    mountinfo.write_text(external + volume_one, encoding="utf-8")
                    with self.assertRaises(tools["TargetError"]):
                        tools["wait_for_volume"](0)
                    self.assertIsNone(tools["options"]()["resolved"])
                    self.assertEqual(select("auto")[0], 200)
                    self.assertEqual(tools["wait_for_volume"](0), "/vol1")
                finally:
                    server.shutdown()
                    running.join()

    def test_rsync_progress_and_authenticated_history(self):
        writer = runpy.run_path(str(ROOT / "nas/lib/backup-status.py"))
        web = runpy.run_path(str(ROOT / "monitor/fpk/app/server.py"))
        with tempfile.TemporaryDirectory(prefix="usbbackupmonitor-test-") as directory:
            root = Path(directory)
            status_dir = root / "status"
            status_dir.mkdir()
            writer["main"].__globals__["STATUS_DIR"] = status_dir
            web["read_jobs"].__globals__["STATUS_DIR"] = status_dir

            source = root / "sample.bin"
            target = root / "copy.bin"
            size = 1024 * 1024
            source.write_bytes(b"x" * size)
            writer["main"](["start", "usb", "/dev/mock", "中文测试", "copying_media"])
            record_path, = status_dir.glob("*.json")
            job_id = record_path.stem
            writer["main"](["update", job_id, f"total_bytes={size}", "copied_bytes=0"])
            outcome = []

            def copy():
                outcome.append(writer["main"](["rsync", job_id, "copying_media", "0", str(size),
                                               "--bwlimit=256", str(source), str(target)]))

            thread = threading.Thread(target=copy)
            thread.start()
            updates = []
            while thread.is_alive():
                record = json.loads(record_path.read_text(encoding="utf-8"))
                updates.append(record.get("copied_bytes", 0))
                thread.join(0.15)
            self.assertEqual(outcome, [0])
            self.assertTrue(any(0 < copied < size for copied in updates), updates)
            self.assertEqual(updates, sorted(updates))
            self.assertEqual(target.read_bytes(), source.read_bytes())
            writer["main"](["update", job_id, "state=succeeded", "phase=finalizing"])
            writer["main"](["start", "camera", "PTP/MTP", "相机", "downloading"])
            camera_path, = set(status_dir.glob("*.json")) - {record_path}
            writer["main"](["update", camera_path.stem, "state=no_changes", "imported=0", "duplicates=3"])
            writer["main"](["start", "usb", "/dev/old", "旧任务", "scanning"])
            old_path, = set(status_dir.glob("*.json")) - {record_path, camera_path}
            writer["main"](["update", old_path.stem, "boot_id=old"])

            socket_path = str(root / "test.sock")
            with web["MonitorServer"](socket_path, web["MonitorHandler"]) as server:
                running = threading.Thread(target=server.serve_forever)
                running.start()
                try:
                    self.assertIn(b"403", request(socket_path).split(b"\r\n", 1)[0])
                    self.assertIn(b"403", request(socket_path, "false").split(b"\r\n", 1)[0])
                    header, body = request(socket_path, "true").split(b"\r\n\r\n", 1)
                    self.assertIn(b"200", header.split(b"\r\n", 1)[0])
                    returned = json.loads(body)
                    self.assertEqual(returned["active"], [])
                    interrupted, camera, usb = returned["history"]
                    self.assertEqual(interrupted["state"], "interrupted")
                    self.assertEqual((camera["state"], camera["duplicates"]), ("no_changes", 3))
                    self.assertEqual((usb["state"], usb["copied_bytes"]), ("succeeded", size))
                    self.assertNotIn("boot_id", usb)
                finally:
                    server.shutdown()
                    running.join()


def request(socket_path, admin=None, resource="status", data=None, action=None):
    headers = ""
    if admin is not None:
        headers = f"X-Trim-Isadmin: {admin}\r\nX-Trim-Userid: 1000\r\n"
    method, body = "GET", b""
    if data is not None:
        method, body = "POST", json.dumps(data).encode("utf-8")
        headers += f"Content-Length: {len(body)}\r\nContent-Type: application/json\r\n"
    if action is not None:
        headers += f"X-USBBackup-Action: {action}\r\n"
    with socket.socket(socket.AF_UNIX) as client:
        client.connect(socket_path)
        start = f"{method} /app/usbbackupmonitor/api/{resource} HTTP/1.0\r\n{headers}\r\n"
        client.sendall(start.encode("ascii") + body)
        with client.makefile("rb") as response:
            return response.read()


if __name__ == "__main__":
    unittest.main()
