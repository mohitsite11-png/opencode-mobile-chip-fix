#!/usr/bin/env python3
"""Loopback-only native demo bridge to one explicitly selected Drive server."""
import argparse
import base64
import http.client
import json
import re
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--port", type=int, default=4116)
    # A session heavy with screenshots returns its newest page (30 messages)
    # in megabytes, which takes seconds on a phone's connection. This holds
    # each newest-page read that long; per-message and inbox reads are not held.
    parser.add_argument("--page-delay", type=float, default=0)
    args = parser.parse_args()
    root = args.artifacts.resolve()
    # Never discover or connect to the user's managed production service.
    if not (root / "files/home-demo.json").is_file():
        parser.error("Expected the ready marker from home-demo.drive.ts")
    registration = json.loads((root / "home/.local/state/opencode/service-local.json").read_text())
    endpoint = urlsplit(registration["url"])
    if endpoint.scheme != "http" or endpoint.hostname not in ("127.0.0.1", "localhost"):
        parser.error("The selected Drive service must be loopback HTTP")
    auth = "Basic " + base64.b64encode(f"opencode:{registration['password']}".encode()).decode()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def forward(self):
            if not self.path.startswith(("/api/", "/openapi.json")) or self.headers.get("Origin"):
                self.send_error(403)
                return
            connection = http.client.HTTPConnection(endpoint.hostname, endpoint.port, timeout=90)
            try:
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                headers = {"Authorization": auth}
                if self.headers.get("Content-Type"):
                    headers["Content-Type"] = self.headers["Content-Type"]
                connection.request(self.command, self.path, body=body or None, headers=headers)
                response = connection.getresponse()
                if args.page_delay and self.command == "GET" and re.fullmatch(r"/api/session/[^/]+/message(\?.*)?", self.path):
                    time.sleep(args.page_delay)
                self.send_response(response.status)
                self.send_header("Content-Type", response.getheader("Content-Type", "application/json"))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                while chunk := response.read1(65536):
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except (OSError, http.client.HTTPException):
                self.close_connection = True
            finally:
                connection.close()

        do_GET = do_POST = do_DELETE = do_PATCH = do_PUT = forward

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    print(f"Native Drive demo: http://127.0.0.1:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        (root / "files/home-demo.stop").touch()


if __name__ == "__main__":
    main()
