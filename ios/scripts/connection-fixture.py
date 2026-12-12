#!/usr/bin/env python3
"""Read-only iOS connection-race/error fixture; stdlib only, loopback only.
Run: python3 connection-fixture.py [--ports 4161 4162] [--self-test]
Control either port: POST /fixture/config {"delays_ms":{"A":6000,"B":150},
"reset_metrics":true}; optional "statuses":{"A":503} injects a session-list error.
{"reset":true} resets delays, statuses and metrics.
GET /fixture/metrics reports only sanitized API request metadata.
"""
import argparse
import errno
import http.client
import json
import os
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

LOCK = threading.RLock()
STOP = threading.Event()
DELAYS = {"A": 0, "B": 0}
STATUSES = {"A": 200, "B": 200}
REQUESTS = []
UPDATED = int(time.time() * 1000) - 60_000


def metrics():
    with LOCK:
        counts = {}
        for row in REQUESTS:
            key = f'{row["server"]} {row["method"]} {row["route"]} {row["scope"]}'
            count = counts.setdefault(key, {"started": 0, "finished": 0})
            count["started"] += 1
            count["finished"] += row["finish_ms"] is not None
        return {"config": {"delays_ms": dict(DELAYS), "statuses": dict(STATUSES)}, "counts": counts,
                "requests": [dict(row) for row in REQUESTS]}


def configure(body):
    if not isinstance(body, dict) or set(body) - {"delays_ms", "statuses", "reset", "reset_metrics"}:
        raise ValueError()
    delays = body.get("delays_ms", {})
    if not isinstance(delays, dict) or set(delays) - {"A", "B"}:
        raise ValueError()
    if any(type(v) is not int or not 0 <= v <= 60_000 for v in delays.values()):
        raise ValueError()
    statuses = body.get("statuses", {})
    if not isinstance(statuses, dict) or set(statuses) - {"A", "B"}:
        raise ValueError()
    if any(type(v) is not int or v not in {200, 401, 403, 404, 429, 500, 503} for v in statuses.values()):
        raise ValueError()
    if any(type(body.get(k, False)) is not bool for k in ("reset", "reset_metrics")):
        raise ValueError()
    with LOCK:
        if body.get("reset"):
            DELAYS.update(A=0, B=0)
            STATUSES.update(A=200, B=200)
        DELAYS.update(delays)
        STATUSES.update(statuses)
        if body.get("reset") or body.get("reset_metrics"):
            REQUESTS.clear()  # Old in-flight records stay outside the new epoch.
        return metrics()


def routes(label):
    name = {"A": "Alpha", "B": "Beta"}[label]
    slug = name.lower()
    session_id, project_id = f"ses_fixture_{slug}", f"prj_fixture_{slug}"
    model = {"modelID": "fixture", "providerID": "fixture", "name": "Fixture (read only)",
             "enabled": True, "status": "active"}
    session = {"id": session_id, "projectID": project_id, "title": f"{name} server session",
               "time": {"updated": UPDATED}, "location": {"directory": f"/fixture/{slug}"},
               "model": {"id": "fixture", "providerID": "fixture"}, "parentID": None}
    message = {"id": f"msg_fixture_{slug}", "type": "assistant", "content": [
        {"type": "text", "text": f"{name} server snapshot. Read-only connection test; no work is running."}]}
    return {
        "/api/info": {"version": "2.0.0-fixture", "pid": os.getpid()},
        "/api/project": [{"id": project_id, "name": f"{name} fixture", "canonical": f"/fixture/{slug}"}],
        "/api/session": {"data": [session]}, "/api/session/active": {"data": {}},
        "/api/model": {"data": [model]}, "/api/model/default": {"data": model},
        "/api/permission/request": {"data": []}, "/api/form": {"data": []},
        f"/api/session/{session_id}": {"data": session},
        f"/api/session/{session_id}/message": {"data": [message]},
        f"/api/session/{session_id}/message/{message['id']}": {"data": message},
        f"/api/session/{session_id}/inbox": {"data": []}, "/api/event": None,
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass  # Never log headers, credentials, bodies, or raw request targets.

    def send_json(self, status, body):
        data = json.dumps(body, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        if self.command != "HEAD":
            self.wfile.write(data)
            self.wfile.flush()

    def dispatch(self):
        parsed = urlsplit(self.path)
        path, label = parsed.path, self.server.label
        if path == "/fixture/metrics" and self.command == "GET":
            return self.send_json(200, metrics())
        if path == "/fixture/config" and self.command == "POST":
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 16_384:
                    raise ValueError()
                body = json.loads(self.rfile.read(length))
                return self.send_json(200, configure(body))
            except (ValueError, UnicodeError):
                return self.send_json(400, {"error": "Invalid fixture configuration"})
        table = self.server.routes
        root = path == "/api/session" and parse_qs(parsed.query).get("parentID", ["null"]) == ["null"]
        with LOCK:
            delay = DELAYS[label] if root and self.command == "GET" else 0
            root_status = STATUSES[label]
            row = {"server": label, "method": self.command,
                   "route": path if path in table else "/<unknown>",
                   "scope": ("root" if root else "children") if path == "/api/session" else "",
                   "start_ms": round(time.time() * 1000), "finish_ms": None,
                   "delay_ms": delay, "status": None, "outcome": "in_flight"}
            REQUESTS.append(row)
        try:
            status = 200 if self.command == "GET" and path in table else 404
            if status == 200 and root:
                status = root_status
            with LOCK:
                row["status"] = status
            if status >= 400:
                STOP.wait(delay / 1000)
                self.send_json(status, {"error": "Injected session-list failure" if root and self.command == "GET" else "Unsupported fixture route or method"})
            elif path == "/api/event":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                self.wfile.write(b'data: {"type":"server.connected","data":{}}\n\n: heartbeat\n\n')
                self.wfile.flush()
                while not STOP.wait(15):
                    self.wfile.write(b": heartbeat\n\n")
                    self.wfile.flush()
            else:
                STOP.wait(delay / 1000)
                self.send_json(200, {"data": []} if path == "/api/session" and not root else table[path])
            outcome = "finished"
        except OSError:
            outcome = "disconnected"  # A successful socket write is NOT proof the app applied a snapshot.
        finally:
            with LOCK:
                row.update(finish_ms=round(time.time() * 1000), outcome=locals().get("outcome", "error"))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = dispatch


def bind(ports):
    servers = []
    try:
        for label, port in zip(("A", "B"), ports):
            server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
            server.label, server.routes = label, routes(label)
            servers.append(server)
        return servers
    except OSError:
        for server in servers:
            server.server_close()
        raise


def self_test(servers):
    def request(index, path, body=None, method=None):
        conn = http.client.HTTPConnection("127.0.0.1", servers[index].server_port, timeout=12)
        conn.request(method or ("POST" if body is not None else "GET"), path,
                     body=json.dumps(body) if body is not None else None)
        response = conn.getresponse()
        status, payload = response.status, json.loads(response.read())
        conn.close()
        return status, payload

    for i, label in enumerate(("A", "B")):
        for path, expected in servers[i].routes.items():
            if path != "/api/event":
                assert request(i, path) == (200, expected), (label, path)
        assert request(i, "/api/session?parentID=ses_fixture_alpha")[1] == {"data": []}
        for method in ("POST", "PUT", "PATCH", "DELETE"):
            assert request(i, "/api/session", {}, method)[0] == 404
        conn = http.client.HTTPConnection("127.0.0.1", servers[i].server_port, timeout=3)
        conn.request("GET", "/api/event")
        stream = conn.getresponse()
        assert stream.status == 200 and stream.getheader("Content-Type") == "text/event-stream"
        assert json.loads(stream.readline()[5:])["type"] == "server.connected"
        assert stream.readline() == b"\n" and stream.readline() == b": heartbeat\n"
        stream.close()
        conn.close()
    assert request(1, "/fixture/config", {"delays_ms": {"A": 6000, "B": 150}, "reset_metrics": True})[0] == 200
    with ThreadPoolExecutor(2) as pool:
        alpha = pool.submit(request, 0, "/api/session?parentID=null")
        deadline = time.monotonic() + 3
        while not request(1, "/fixture/metrics")[1]["requests"]:
            assert time.monotonic() < deadline
            time.sleep(.01)
        beta = pool.submit(request, 1, "/api/session?parentID=null")
        assert beta.result()[1]["data"][0]["title"] == "Beta server session"
        assert not alpha.done()
        assert alpha.result()[1]["data"][0]["title"] == "Alpha server session"
    rows = request(0, "/fixture/metrics")[1]["requests"]
    a, b = (next(row for row in rows if row["server"] == label) for label in ("A", "B"))
    assert a["start_ms"] <= b["start_ms"] < b["finish_ms"] < a["finish_ms"]
    assert a["finish_ms"] - a["start_ms"] >= 5900
    assert request(0, "/fixture/config", {"delays_ms": {"A": -1}})[0] == 400
    assert request(0, "/fixture/config", {"delays_ms": {"A": 0}, "statuses": {"A": 503}})[0] == 200
    assert request(0, "/api/session")[0] == 503
    reset = request(1, "/fixture/config", {"reset": True})[1]
    assert reset == {"config": {"delays_ms": {"A": 0, "B": 0}, "statuses": {"A": 200, "B": 200}}, "counts": {}, "requests": []}
    print("SELF-TEST PASS: both ports, envelopes, SSE, write 404s, 6000/150ms race, shared reset", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ports", nargs=2, type=int, default=[4161, 4162], metavar=("A", "B"))
    parser.add_argument("--self-test", action="store_true", help="Run HTTP checks and exit; fallback to ephemeral ports if busy")
    args = parser.parse_args()
    try:
        servers = bind(args.ports)
    except OSError as error:
        if not args.self_test or error.errno != errno.EADDRINUSE:
            parser.exit(1, "Cannot bind requested loopback ports; choose --ports A B. No existing process was stopped.\n")
        print("Requested port busy; self-test using two OS-assigned ephemeral ports.", flush=True)
        servers = bind([0, 0])
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        print(f"{server.label}: http://127.0.0.1:{server.server_port}", flush=True)
    try:
        self_test(servers) if args.self_test else STOP.wait()
    except KeyboardInterrupt:
        pass
    finally:
        STOP.set()
        for server in servers:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    main()
