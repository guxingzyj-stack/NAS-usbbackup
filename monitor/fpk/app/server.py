"""Backup monitoring and settings through the fnOS gateway."""

import grp
import json
import os
import re
import socketserver
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from urllib.parse import urlsplit

PREFIX = "/app/usbbackupmonitor"
PAGE = Path(__file__).with_name("index.html")
STATUS_DIR = Path("/var/lib/usb-autobackup/status")
BOOT_ID = Path("/proc/sys/kernel/random/boot_id")
TARGET_TOOL = Path("/usr/local/lib/usb-autobackup/backup-target.py")
FIELDS = {
    "id", "kind", "device", "label", "phase", "state", "message", "unplug_tip",
    "started_at", "updated_at", "finished_at", "total_bytes", "copied_bytes",
    "speed_bps", "imported", "duplicates", "volume",
}


def read_jobs():
    try:
        names = sorted((entry for entry in STATUS_DIR.iterdir()
                        if re.fullmatch(r"[0-9]+-[a-f0-9]{12}\.json", entry.name)), reverse=True)
    except OSError:
        return {"available": False, "active": [], "history": []}

    boot_id = BOOT_ID.read_text(encoding="ascii").strip()
    active, history = [], []
    for path in names[:100]:
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(record, dict) or record.get("schema") != 1:
            continue
        result = {key: value for key, value in record.items() if key in FIELDS}
        if result.get("state") == "running" and record.get("boot_id") != boot_id:
            result["state"] = "interrupted"
            result["message"] = "NAS 已重启，请重新备份并核对源设备。"
        if result.get("state") == "running":
            active.append(result)
        else:
            history.append(result)
    return {"available": True, "active": active, "history": history[:30], "now": int(time.time())}


class MonitorHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def respond(self, status, kind, body):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def is_admin(self):
        admin = self.headers.get_all("X-Trim-Isadmin", [])
        user = self.headers.get_all("X-Trim-Userid", [])
        return admin == ["true"] and len(user) == 1 and user[0].isascii() and user[0].isdigit()

    def json_response(self, status, data):
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.respond(status, "application/json; charset=utf-8", body)

    def settings_response(self, *args):
        if not TARGET_TOOL.is_file():
            self.json_response(503, {"error": "请先升级备份后台到 v7.2.6 或更新版本。"})
            return
        try:
            result = subprocess.run([sys.executable, "-I", "-X", "utf8", str(TARGET_TOOL), *args],
                                    capture_output=True, timeout=5)
            if result.returncode == 0:
                self.json_response(200, json.loads(result.stdout))
            elif result.returncode == 2 and args[0] == "select":
                self.json_response(400, {"error": "请选择已挂载的 NAS 存储空间。"})
            elif result.returncode == 2 and args[0] in ("automatic", "set-automatic"):
                self.json_response(503, {"error": "请先升级备份后台到 v7.2.6 或更新版本。"})
            else:
                self.json_response(503, {"error": "无法读取或保存备份设置，请检查后台权限。"})
        except (OSError, ValueError, subprocess.TimeoutExpired):
            self.json_response(503, {"error": "备份设置暂时不可用，请稍后刷新。"})

    def do_GET(self):
        if not self.is_admin():
            self.respond(403, "text/plain; charset=utf-8", b"Administrator session required.")
            return

        path = urlsplit(self.path).path
        if path in (PREFIX, f"{PREFIX}/"):
            self.respond(200, "text/html; charset=utf-8", PAGE.read_bytes())
        elif path == f"{PREFIX}/api/status":
            self.json_response(200, read_jobs())
        elif path == f"{PREFIX}/api/target":
            self.settings_response("options")
        elif path == f"{PREFIX}/api/automatic":
            self.settings_response("automatic")
        else:
            self.respond(404, "text/plain; charset=utf-8", b"Not found.")

    def do_POST(self):
        if not self.is_admin():
            self.json_response(403, {"error": "请登录 NAS 管理员账号。"})
            return
        path = urlsplit(self.path).path
        action = {f"{PREFIX}/api/target": "set-volume", f"{PREFIX}/api/automatic": "set-automatic"}.get(path)
        if action is None:
            self.json_response(404, {"error": "操作不存在。"})
            return
        # A browser on any other origin would need an allowed CORS preflight.
        if self.headers.get_all("X-USBBackup-Action", []) != [action]:
            self.json_response(403, {"error": "请从飞牛应用页面保存设置。"})
            return
        try:
            lengths = self.headers.get_all("Content-Length", [])
            if len(lengths) != 1 or not 0 < int(lengths[0]) <= 256 or self.headers.get_content_type() != "application/json":
                raise ValueError("Invalid body")
            data = json.loads(self.rfile.read(int(lengths[0])))
            if not isinstance(data, dict):
                raise ValueError("Invalid settings")
            if action == "set-volume":
                if data.keys() != {"volume"} or not isinstance(data["volume"], str):
                    raise ValueError("Invalid destination")
                if not re.fullmatch(r"auto|/vol(ume)?[1-9][0-9]*", data["volume"], flags=re.ASCII):
                    raise ValueError("Invalid destination")
                operation, value = "select", data["volume"]
            else:
                if data.keys() != {"enabled"} or type(data["enabled"]) is not bool:
                    raise ValueError("Invalid automatic setting")
                operation, value = "set-automatic", "on" if data["enabled"] else "off"
        except ValueError:
            self.json_response(400, {"error": "无效的备份设置。"})
            return
        self.settings_response(operation, value)


class MonitorServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def main(socket_path):
    os.umask(0o117)
    with MonitorServer(socket_path, MonitorHandler) as server:
        os.chown(socket_path, -1, grp.getgrnam("www-data").gr_gid)
        os.chmod(socket_path, 0o660)
        server.serve_forever()


if __name__ == "__main__":
    main(sys.argv[1])
