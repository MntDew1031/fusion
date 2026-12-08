#!/usr/bin/env python3
"""Local, content-free browser acceptance fixture for Fusion 287."""

import argparse
from html import escape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import time
from urllib.parse import parse_qs


ROOT = Path(__file__).resolve().parent
PAGES = {
    "/": "index.html",
    "/index": "index.html",
    "/form": "form.html",
    "/link": "link.html",
    "/popup": "popup.html",
    "/download": "harmless.txt",
    "/permission": "permission.html",
    "/request-safe": "request-safe.html",
    "/fake-password": "fake-password.html",
    "/captcha": "captcha.html",
}
MAX_BODY = 2048


class Handler(BaseHTTPRequestHandler):
    counts = {"GET": 0, "POST": 0, "rejected": 0}

    def log_message(self, *_args):
        # No URL, header, form, or upload bytes enter the request log.
        pass

    def respond(self, status, body, content_type="text/html; charset=utf-8", extra=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if extra:
            for name, value in extra.items():
                self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.counts["GET"] += 1
        if self.path in {"/oversized-download", "/staging-limit-download", "/unknown-size-download"}:
            # Announce a synthetic attachment without allocating a large body.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            if self.path == "/oversized-download":
                self.send_header("Content-Length", str(2 * 1024 ** 3 + 1))
            elif self.path == "/staging-limit-download":
                self.send_header("Content-Length", "2000000000")
            self.send_header("Content-Disposition", 'attachment; filename="fixture.bin"')
            self.end_headers()
            return
        if self.path == "/slow-download":
            # A small finite transfer leaves time to exercise the normal Cancel control.
            chunk = b"Fusion QA288 cancel fixture.\n".ljust(2048, b".")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(32 * len(chunk)))
            self.send_header("Content-Disposition", 'attachment; filename="Fusion-QA288-slow.txt"')
            self.end_headers()
            try:
                for _ in range(32):
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    time.sleep(0.5)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        name = PAGES.get(self.path)
        if name is None:
            self.counts["rejected"] += 1
            self.respond(404, b"Not found")
            return
        body = (ROOT / name).read_bytes()
        if name == "harmless.txt":
            self.respond(200, body, "text/plain; charset=utf-8", {"Content-Disposition": 'attachment; filename="harmless.txt"'})
        else:
            self.respond(200, body)

    def do_POST(self):
        self.counts["POST"] += 1
        length = self.headers.get("Content-Length", "")
        if self.path != "/result" or self.headers.get("Content-Type", "").split(";")[0] != "application/x-www-form-urlencoded" or not length.isdecimal() or int(length) > MAX_BODY:
            self.counts["rejected"] += 1
            self.respond(413 if length.isdecimal() and int(length) > MAX_BODY else 400, b"Unsupported form")
            return
        values = parse_qs(self.rfile.read(int(length)).decode("utf-8", "replace"), keep_blank_values=True)
        if set(values) != {"first", "second", "choice"} or any(len(items) != 1 or len(items[0]) > 100 for items in values.values()) or values["choice"][0] not in {"red", "blue"}:
            self.counts["rejected"] += 1
            self.respond(400, b"Invalid form")
            return
        first, second, choice = (escape(values[key][0], quote=True) for key in ("first", "second", "choice"))
        body = f'<!doctype html><html lang="en"><meta charset="utf-8"><title>Form result</title><h1>Form submitted</h1><p id="result">First: {first}; Second: {second}; Choice: {choice}</p><a href="/form">Back to form</a></html>'.encode()
        self.respond(200, body)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    if not 0 <= args.port <= 65535:
        parser.error("port must be 0–65535")
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"http://127.0.0.1:{server.server_port}/", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
