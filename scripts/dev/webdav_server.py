#!/usr/bin/env python3
"""开发联调用的最小 WebDAV 服务。仅用于验证手机端的导入链路。

不要用于生产：没有锁、没有 Range、没有 TLS、没有分块上传，
只实现了 karaoke 导入所需的 OPTIONS / PROPFIND / GET / HEAD。

用法：
    python3 scripts/dev/webdav_server.py --dir dist --port 8099 \\
        --user karaoke --password karaoke

    # 模拟认证失败，验证 App 的 401 提示
    python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 401

    # 模拟不是 WebDAV 的服务器（405），验证提示文案
    python3 scripts/dev/webdav_server.py --dir dist --port 8099 --fail 405
"""

from __future__ import annotations

import argparse
import base64
import os
import posixpath
import sys
from datetime import datetime, timezone
from email.utils import format_datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote, urlparse


class WebDavHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "karaoke-dev-webdav/0.1"

    root: str = "."
    user: str = ""
    password: str = ""
    fail_status: int = 0

    # ---- 公共 -----------------------------------------------------------

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("[webdav] %s - %s\n" % (self.address_string(), fmt % args))

    def _authorized(self) -> bool:
        if not self.user and not self.password:
            return True
        expected = "Basic " + base64.b64encode(
            f"{self.user}:{self.password}".encode()
        ).decode()
        if self.headers.get("Authorization", "") != expected:
            self._send_empty(401, extra={"WWW-Authenticate": 'Basic realm="karaoke"'})
            return False
        return True

    def _send_empty(self, status: int, extra: dict | None = None) -> None:
        self.send_response(status)
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _url_path(self) -> str:
        return unquote(urlparse(self.path).path)

    def _fs_path(self, url_path: str) -> str:
        relative = url_path.strip("/")
        if not relative:
            return self.root
        return os.path.join(self.root, *relative.split("/"))

    def _read_body(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)

    def _maybe_fail(self) -> bool:
        if self.fail_status:
            self._send_empty(self.fail_status)
            return True
        return False

    # ---- 方法 -----------------------------------------------------------

    def do_OPTIONS(self) -> None:  # noqa: N802
        self.send_response(200)
        self.send_header("DAV", "1,2")
        self.send_header("Allow", "OPTIONS, GET, HEAD, PROPFIND")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_PROPFIND(self) -> None:  # noqa: N802
        self._read_body()
        if self._maybe_fail() or not self._authorized():
            return

        url_path = self._url_path()
        fs_path = self._fs_path(url_path)
        if not os.path.exists(fs_path):
            self._send_empty(404)
            return

        depth = self.headers.get("Depth", "1")
        targets = [url_path]
        if depth != "0" and os.path.isdir(fs_path):
            for name in sorted(os.listdir(fs_path)):
                if name.startswith("."):
                    continue
                base = url_path if url_path.endswith("/") else url_path + "/"
                targets.append(posixpath.join(base, name))

        parts = [
            '<?xml version="1.0" encoding="utf-8"?>',
            '<D:multistatus xmlns:D="DAV:">',
        ]
        for target in targets:
            full = self._fs_path(target)
            try:
                stat = os.stat(full)
            except OSError:
                continue
            is_dir = os.path.isdir(full)
            href = quote(target if target.startswith("/") else "/" + target)
            if is_dir and not href.endswith("/"):
                href += "/"
            parts.append("<D:response>")
            parts.append(f"<D:href>{href}</D:href>")
            parts.append("<D:propstat><D:prop>")
            if is_dir:
                parts.append("<D:resourcetype><D:collection/></D:resourcetype>")
            else:
                parts.append("<D:resourcetype/>")
                parts.append(f"<D:getcontentlength>{stat.st_size}</D:getcontentlength>")
            parts.append(
                "<D:getlastmodified>%s</D:getlastmodified>"
                % format_datetime(
                    datetime.fromtimestamp(stat.st_mtime, timezone.utc), usegmt=True
                )
            )
            parts.append(
                "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            )
        parts.append("</D:multistatus>")

        payload = "\n".join(parts).encode("utf-8")
        self.send_response(207)
        self.send_header("Content-Type", "application/xml; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self) -> None:  # noqa: N802
        if self._maybe_fail() or not self._authorized():
            return
        fs_path = self._fs_path(self._url_path())
        if not os.path.isfile(fs_path):
            self._send_empty(404)
            return

        size = os.path.getsize(fs_path)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(size))
        self.end_headers()
        with open(fs_path, "rb") as handle:
            while True:
                chunk = handle.read(256 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def do_HEAD(self) -> None:  # noqa: N802
        if self._maybe_fail() or not self._authorized():
            return
        fs_path = self._fs_path(self._url_path())
        if not os.path.isfile(fs_path):
            self._send_empty(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(os.path.getsize(fs_path)))
        self.end_headers()


def main() -> int:
    parser = argparse.ArgumentParser(description="karaoke 联调用最小 WebDAV 服务")
    parser.add_argument("--dir", default="dist", help="对外暴露的本地目录")
    parser.add_argument("--port", type=int, default=8099)
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--user", default="", help="Basic 认证用户名，留空则不校验")
    parser.add_argument("--password", default="")
    parser.add_argument(
        "--fail",
        type=int,
        default=0,
        help="所有请求固定返回该状态码，用于验证 App 的错误分类",
    )
    args = parser.parse_args()

    root = os.path.abspath(args.dir)
    if not os.path.isdir(root):
        print(f"目录不存在：{root}", file=sys.stderr)
        return 1

    WebDavHandler.root = root
    WebDavHandler.user = args.user
    WebDavHandler.password = args.password
    WebDavHandler.fail_status = args.fail

    server = ThreadingHTTPServer((args.bind, args.port), WebDavHandler)
    print(f"WebDAV 已启动：http://{args.bind}:{args.port}/  →  {root}")
    if args.user:
        print(f"Basic 认证：{args.user} / {'*' * len(args.password)}")
    if args.fail:
        print(f"注意：所有请求固定返回 {args.fail}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
