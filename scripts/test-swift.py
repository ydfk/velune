#!/usr/bin/env python3
"""在回环地址提供合成订阅服务，运行 Swift 测试后关闭，不记录请求 URL。"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[1]
CONTENT = b"rules:\n  - MATCH,DIRECT\n"
FLAKY_LOCK = threading.Lock()
FLAKY_COUNTS = {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, body=b"", headers=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        try:
            if path == "/ok":
                self.send(200, CONTENT, {"ETag": '"v1"', "Subscription-Userinfo": "upload=3; download=5; total=100; expire=1800000000"})
            elif path == "/conditional":
                if self.headers.get("If-None-Match") == '"v1"':
                    self.send(304, headers={"ETag": '"v1"', "Subscription-Userinfo": "upload=4; download=6"})
                else:
                    self.send(200, CONTENT, {"ETag": '"v1"'})
            elif path == "/huge-declared":
                self.send_response(200)
                self.send_header("Content-Length", str(16 * 1024 * 1024 + 1))
                self.end_headers()
                for _ in range(256):
                    self.wfile.write(b"x" * 65536)
                self.wfile.write(b"x")
            elif path == "/huge-stream":
                self.send_response(200)
                self.end_headers()
                for _ in range(257):
                    self.wfile.write(b"x" * 65536)
                    self.wfile.flush()
            elif path == "/error":
                self.send(503, b"synthetic server error")
            elif path == "/flaky-502":
                case = parse_qs(urlsplit(self.path).query).get("case", ["default"])[0]
                with FLAKY_LOCK:
                    count = FLAKY_COUNTS.get(case, 0) + 1
                    FLAKY_COUNTS[case] = count
                if count == 1:
                    self.send(502, b"synthetic bad gateway")
                else:
                    self.send(200, CONTENT, {"ETag": '"v1"'})
            elif path == "/ua-clash-verge":
                ua = self.headers.get("User-Agent", "")
                if "clash-verge/" in ua:
                    self.send(200, CONTENT, {"ETag": '"v1"'})
                else:
                    self.send(502, b"synthetic gateway ua rejection")
            elif path == "/empty":
                self.send(200)
            elif path == "/redirect":
                self.send(302, headers={"Location": "/ok"})
            elif path == "/redirect-other-origin":
                self.send(302, headers={"Location": f"http://localhost:{self.server.server_port}/header-check"})
            elif path == "/redirect-unconditional-304":
                self.send(302, headers={"Location": f"http://localhost:{self.server.server_port}/unconditional-304"})
            elif path == "/unconditional-304":
                self.send(304)
            elif path == "/header-check":
                self.send(200, b"etag-forwarded" if self.headers.get("If-None-Match") else b"etag-absent")
            elif path == "/resource-redirect":
                self.send(302, headers={"Location": "/resource-header-check"})
            elif path == "/resource-redirect-other":
                self.send(302, headers={"Location": f"http://localhost:{self.server.server_port}/resource-header-check"})
            elif path == "/resource-header-check":
                self.send(200, b"authorization-present" if self.headers.get("Authorization") else b"authorization-absent")
            elif path == "/resource-large":
                self.send(200, b"x" * (5 * 1024 * 1024))
            elif path == "/slow":
                self.send_response(200)
                self.send_header("Content-Length", str(len(CONTENT)))
                self.end_headers()
                time.sleep(2)
                self.wfile.write(CONTENT)
            else:
                self.send(404)
        except (BrokenPipeError, ConnectionResetError):
            pass


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    env = os.environ.copy()
    env["VELUNE_SUBSCRIPTION_FIXTURE_PORT"] = str(server.server_port)
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    try:
        result = subprocess.run(["swift", "test", *sys.argv[1:]], cwd=ROOT, env=env)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)
    return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
