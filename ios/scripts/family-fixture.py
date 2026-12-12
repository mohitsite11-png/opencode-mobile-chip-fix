#!/usr/bin/env python3
"""Loopback-only, read-only HTTP fixture for native session-family benchmarks."""

import argparse
import copy
import json
import math
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit


ROOT_ID = "root"
DIRECTORY = "/fixture/family-benchmark"
PROJECT_ID = "project_family_benchmark"
MODEL = {
    "modelID": "fixture-model", "providerID": "fixture",
    "name": "Fixture model", "enabled": True, "status": "active",
}


class Metrics:
    def __init__(self):
        self.condition = threading.Condition()
        self.generation = 0
        self.streams = 0
        self._clear()

    def _clear(self):
        self.requests = []
        self.parents = []
        self.active_calls = 0
        self.in_flight = 0
        self.children_in_flight = 0
        self.peak = 0
        self.child_peak = 0

    def start(self, method, path, kind, parent):
        with self.condition:
            self.in_flight += 1
            if kind == "children":
                self.children_in_flight += 1
                self.parents.append(parent)
            if kind == "active":
                self.active_calls += 1
            self.peak = max(self.peak, self.in_flight)
            self.child_peak = max(self.child_peak, self.children_in_flight)
            request = {
                "id": len(self.requests) + 1, "method": method, "path": path,
                "kind": kind, "parentID": parent,
                "startedAtUnixMs": time.time_ns() / 1_000_000,
                "startedAtMonotonicSeconds": time.monotonic(),
                "finishedAtUnixMs": None, "finishedAtMonotonicSeconds": None,
                "durationMs": None, "status": None, "outcome": None,
                "concurrencyAtStart": self.in_flight,
                "childConcurrencyAtStart": self.children_in_flight,
            }
            self.requests.append(request)
            self.condition.notify_all()
            return request

    def finish(self, request, status, outcome):
        with self.condition:
            request["finishedAtUnixMs"] = time.time_ns() / 1_000_000
            request["finishedAtMonotonicSeconds"] = time.monotonic()
            request["durationMs"] = (
                request["finishedAtMonotonicSeconds"] - request["startedAtMonotonicSeconds"]
            ) * 1000
            request["status"] = status
            request["outcome"] = outcome
            self.in_flight -= 1
            if request["kind"] == "children":
                self.children_in_flight -= 1
            self.condition.notify_all()

    def reset(self):
        with self.condition:
            # A client can receive the last byte just before its handler's
            # finish bookkeeping. Wait for that small tail, never erase a
            # still-running request or include its finish in the next trial.
            if not self.condition.wait_for(lambda: self.in_flight == 0, timeout=1):
                return False
            self.generation += 1
            self._clear()
            return True

    def stream(self, delta):
        with self.condition:
            self.streams += delta

    def snapshot(self):
        with self.condition:
            return {
                "generation": self.generation,
                "requestedParentIDs": list(self.parents),
                "activeCalls": self.active_calls,
                "requestCount": len(self.requests),
                "finishedRequests": len(self.requests) - self.in_flight,
                "inFlight": self.in_flight, "maxConcurrency": self.peak,
                "childRequestsInFlight": self.children_in_flight,
                "maxChildConcurrency": self.child_peak,
                "openEventStreams": self.streams,
                "requests": copy.deepcopy(self.requests),
            }


class FixtureServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port=4165, children=30, delay_ms=200, heartbeat_seconds=5):
        if (children < 0 or not math.isfinite(delay_ms) or delay_ms < 0
                or not math.isfinite(heartbeat_seconds) or heartbeat_seconds <= 0):
            raise ValueError("children/delay must be nonnegative; heartbeat must be positive")
        self.children = children
        self.delay_ms = delay_ms
        self.heartbeat_seconds = heartbeat_seconds
        self.metrics = Metrics()
        self.stopping = threading.Event()
        self.sessions = {ROOT_ID: self.session(ROOT_ID, "Family loading benchmark")}
        self.child_ids = [f"child-{index:02d}" for index in range(1, children + 1)]
        for index, child in enumerate(self.child_ids, 1):
            self.sessions[child] = self.session(child, f"Worker {index:02d}", index)
        super().__init__(("127.0.0.1", port), FixtureHandler)

    @staticmethod
    def session(session_id, title, index=0):
        session = {
            "id": session_id, "title": title, "projectID": PROJECT_ID,
            "location": {"directory": DIRECTORY},
            "time": {"updated": 1_788_566_400_000 - index * 1000},
            "model": {"id": MODEL["modelID"], "providerID": MODEL["providerID"]},
            "agent": "build" if index == 0 else "explore",
        }
        if index:
            session["parentID"] = ROOT_ID
        return session

    @property
    def config(self):
        return {
            "baseURL": f"http://127.0.0.1:{self.server_address[1]}",
            "rootSessionID": ROOT_ID, "directory": DIRECTORY,
            "children": self.children, "delayMs": self.delay_ms,
        }

    def delay(self):
        time.sleep(self.delay_ms / 1000)

    def messages(self, session_id):
        title = self.sessions[session_id]["title"]
        text = (
            f"This HTTP fixture contains {self.children} worker sessions. "
            "Open Session family when discovery finishes. No model runs are active."
            if session_id == ROOT_ID else
            f"{title} fixture transcript. No model or tool was executed."
        )
        # The native client requests newest-first and reverses for display.
        return [
            {"id": f"{session_id}-assistant", "type": "assistant",
             "content": [{"type": "text", "text": text}]},
            {"id": f"{session_id}-user", "type": "user",
             "text": "Inspect this session's family."},
        ]

    def shutdown(self):
        self.stopping.set()
        super().shutdown()


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass  # Never capture credentials, request headers, or bodies.

    def send_json(self, status, value):
        body = json.dumps(value, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()

    def do_GET(self):
        url = urlsplit(self.path)
        path = unquote(url.path)
        query = parse_qs(url.query, keep_blank_values=True)
        if path == "/fixture/metrics":
            self.send_json(200, {"config": self.server.config, **self.server.metrics.snapshot()})
            return
        if path == "/api/event":
            self.events()
            return

        parent = query.get("parentID", [None])[0] if path == "/api/session" else None
        kind = "children" if parent not in (None, "null") else "other"
        if path == "/api/session/active":
            kind = "active"
        request = self.server.metrics.start("GET", path, kind, parent)
        status, outcome = 500, "failed"
        try:
            if kind in ("children", "active"):
                self.server.delay()
            try:
                status, body = self.route(path, query, parent)
            except ValueError:
                status, body = 400, {"error": "limit must be a nonnegative integer"}
            self.send_json(status, body)
            outcome = "sent"
        except (BrokenPipeError, ConnectionResetError):
            outcome = "disconnected"
        finally:
            self.server.metrics.finish(request, status, outcome)

    def route(self, path, query, parent):
        limit = int(query.get("limit", ["100"])[0])
        if limit < 0:
            raise ValueError("invalid limit")
        if path == "/api/info":
            return 200, {"version": "family-fixture", "pid": os.getpid()}
        if path == "/api/project":
            return 200, [{"id": PROJECT_ID, "name": "Family benchmark", "canonical": DIRECTORY}]
        if path == "/api/session":
            if parent in (None, "null"):
                return 200, {"data": [self.server.sessions[ROOT_ID]][:limit]}
            if parent == ROOT_ID:
                return 200, {"data": [self.server.sessions[key] for key in self.server.child_ids[:limit]]}
            if parent in self.server.sessions:
                return 200, {"data": []}
        if path == "/api/session/active":
            return 200, {"data": {}}
        if path == "/api/model":
            return 200, {"data": [MODEL]}
        if path == "/api/model/default":
            return 200, {"data": MODEL}
        if path in ("/api/permission/request", "/api/form"):
            return 200, {"data": []}
        parts = path.strip("/").split("/")
        if len(parts) >= 3 and parts[:2] == ["api", "session"] and parts[2] in self.server.sessions:
            session_id = parts[2]
            if len(parts) == 3:
                return 200, {"data": self.server.sessions[session_id]}
            if parts[3:] == ["inbox"]:
                return 200, {"data": []}
            messages = self.server.messages(session_id)
            if parts[3:] == ["message"]:
                if query.get("order", ["desc"])[0] == "asc":
                    messages.reverse()
                return 200, {"data": messages[:limit]}
            if len(parts) == 5 and parts[3] == "message":
                message = next((message for message in messages if message["id"] == parts[4]), None)
                if message:
                    return 200, {"data": message}
        return 404, {"error": "Unknown fixture resource"}

    def events(self):
        self.server.metrics.stream(1)
        self.close_connection = True
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            self.wfile.write(b'data: {"type":"server.connected","data":{}}\n\n')
            self.wfile.flush()
            while not self.server.stopping.wait(self.server.heartbeat_seconds):
                self.wfile.write(b": heartbeat\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            self.server.metrics.stream(-1)

    def do_POST(self):
        self.close_connection = True  # No request body is needed or retained.
        path = urlsplit(self.path).path
        if path == "/fixture/reset":
            if self.server.metrics.reset():
                self.send_json(200, {"reset": True, "config": self.server.config,
                                     **self.server.metrics.snapshot()})
            else:
                self.send_json(409, {"error": "Requests are still in flight; stop traffic before resetting"})
            return
        self.reject_write()

    def reject_write(self):
        self.close_connection = True
        path = urlsplit(self.path).path
        status = 405 if path.startswith("/api/") else 404
        request = self.server.metrics.start(self.command, path, "other", None)
        outcome = "failed"
        try:
            self.send_json(status, {"error": "Read-only fixture; this write is not implemented"})
            outcome = "sent"
        except (BrokenPipeError, ConnectionResetError):
            outcome = "disconnected"
        finally:
            self.server.metrics.finish(request, status, outcome)

    do_PUT = reject_write
    do_PATCH = reject_write
    do_DELETE = reject_write


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=4165)
    parser.add_argument("--children", type=int, default=30)
    parser.add_argument("--delay-ms", type=float, default=200)
    args = parser.parse_args()
    if (not 0 <= args.port <= 65535 or args.children < 0
            or not math.isfinite(args.delay_ms) or args.delay_ms < 0):
        parser.error("port must be 0..65535; children/delay-ms must be nonnegative and finite")
    server = FixtureServer(args.port, args.children, args.delay_ms)
    print(json.dumps({"fixture": "family-discovery", **server.config}), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.stopping.set()
        server.server_close()


if __name__ == "__main__":
    main()
