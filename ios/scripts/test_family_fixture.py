#!/usr/bin/env python3
"""Actual-HTTP fixture checks. Every test owns an ephemeral loopback port."""

import concurrent.futures
import http.client
import importlib.util
import json
from pathlib import Path
import threading
import unittest
from unittest import mock
import urllib.error
import urllib.request


spec = importlib.util.spec_from_file_location("family_fixture", Path(__file__).with_name("family-fixture.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class FamilyFixtureTests(unittest.TestCase):
    def setUp(self):
        self.server = fixture.FixtureServer(port=0, children=30, delay_ms=0, heartbeat_seconds=0.01)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.base_url = self.server.config["baseURL"]

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.assertFalse(self.thread.is_alive())

    def request(self, path, method="GET"):
        request = urllib.request.Request(self.base_url + path, method=method)
        try:
            response = urllib.request.urlopen(request, timeout=5)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response)

    def get(self, path):
        status, body = self.request(path)
        self.assertEqual(status, 200, body)
        return body

    def idle_metrics(self):
        with self.server.metrics.condition:
            self.assertTrue(self.server.metrics.condition.wait_for(
                lambda: self.server.metrics.in_flight == 0, timeout=3
            ))
        return self.get("/fixture/metrics")

    def test_home_and_session_contract(self):
        self.assertEqual(self.get("/api/info")["version"], "family-fixture")
        project = self.get("/api/project")[0]
        root = self.get("/api/session?parentID=null&order=desc&limit=50")["data"][0]
        self.assertEqual(root["id"], "root")
        self.assertEqual(root["title"], "Family loading benchmark")
        self.assertEqual(root["projectID"], project["id"])
        self.assertEqual(root["location"]["directory"], project["canonical"])
        self.assertEqual(self.get("/api/session/root")["data"], root)
        self.assertEqual(self.idle_metrics()["requestedParentIDs"], [])

    def test_root_has_thirty_leaves_and_every_leaf_is_queried(self):
        children = self.get("/api/session?parentID=root&order=desc&limit=100")["data"]
        self.assertEqual(len(children), 30)
        self.assertEqual([child["title"] for child in children], [f"Worker {i:02d}" for i in range(1, 31)])
        for child in children:
            self.assertEqual(child["parentID"], "root")
            self.assertEqual(self.get(f'/api/session?parentID={child["id"]}')["data"], [])
        self.assertEqual(self.get("/api/session/active")["data"], {})
        metrics = self.idle_metrics()
        self.assertEqual(metrics["requestedParentIDs"], ["root"] + [child["id"] for child in children])
        self.assertEqual(metrics["activeCalls"], 1)
        self.assertEqual(metrics["requestCount"], 32)
        self.assertEqual(metrics["finishedRequests"], 32)
        for request in metrics["requests"]:
            self.assertEqual(request["status"], 200)
            self.assertEqual(request["outcome"], "sent")
            self.assertIsNotNone(request["finishedAtUnixMs"])
            self.assertGreaterEqual(request["durationMs"], 0)  # accounting, not a latency threshold

    def test_delay_applies_only_to_family_queries_and_active_status(self):
        with mock.patch.object(self.server, "delay", wraps=self.server.delay) as delay:
            self.get("/api/session?parentID=null")
            self.get("/api/session")
            self.get("/api/info")
            self.get("/api/session/root/message")
            self.get("/api/permission/request")
            self.get("/api/form")
            self.assertEqual(delay.call_count, 0)
            self.get("/api/session?parentID=root")
            self.get("/api/session?parentID=child-01")
            self.get("/api/session/active")
            self.assertEqual(delay.call_count, 3)

    def test_models_requests_and_transcripts(self):
        model = self.get("/api/model")["data"][0]
        self.assertEqual(self.get("/api/model/default")["data"], model)
        self.assertEqual(self.get("/api/session/root")["data"]["model"]["id"], model["modelID"])
        for route in ("permission/request", "form"):
            self.assertEqual(self.get(f"/api/{route}?location%5Bdirectory%5D=%2Ffixture")["data"], [])
        # Current V2 serves questions as forms and removed this route.
        self.assertEqual(self.request("/api/question/request")[0], 404)
        for session_id in ("root", "child-01", "child-30"):
            messages = self.get(f"/api/session/{session_id}/message?order=desc&limit=30")["data"]
            self.assertEqual([message["type"] for message in messages], ["assistant", "user"])
            self.assertEqual(self.get(f'/api/session/{session_id}/message/{messages[0]["id"]}')["data"], messages[0])
            self.assertEqual(self.get(f"/api/session/{session_id}/inbox")["data"], [])

    def test_sse_has_only_connected_and_comment_heartbeat(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=3)
        try:
            connection.request("GET", "/api/event")
            response = connection.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(response.getheader("Content-Type"), "text/event-stream")
            event = response.readline().decode().strip()
            self.assertEqual(json.loads(event.removeprefix("data: ")), {"type": "server.connected", "data": {}})
            self.assertEqual(response.readline(), b"\n")
            self.assertEqual(response.readline(), b": heartbeat\n")
            self.assertEqual(response.readline(), b"\n")
            self.assertEqual(self.get("/fixture/metrics")["requestCount"], 0)
            # Open SSE must not prevent a fresh finite-request measurement.
            self.assertEqual(self.request("/fixture/reset", "POST")[0], 200)
            response.close()
        finally:
            connection.close()

    def test_metrics_observe_real_concurrent_requests_and_reject_busy_reset(self):
        release = threading.Event()

        def held_delay():
            if not release.wait(timeout=5):
                raise RuntimeError("test failed to release delayed requests")

        routes = ["/api/session?parentID=root", "/api/session?parentID=child-01",
                  "/api/session?parentID=child-02", "/api/session/active"]
        with mock.patch.object(self.server, "delay", side_effect=held_delay):
            with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                futures = [pool.submit(self.request, route) for route in routes]
                try:
                    with self.server.metrics.condition:
                        self.assertTrue(self.server.metrics.condition.wait_for(
                            lambda: self.server.metrics.in_flight == 4, timeout=3
                        ))
                    metrics = self.get("/fixture/metrics")
                    self.assertEqual(metrics["inFlight"], 4)
                    self.assertEqual(metrics["maxConcurrency"], 4)
                    self.assertEqual(metrics["maxChildConcurrency"], 3)
                    self.assertEqual(self.request("/fixture/reset", "POST")[0], 409)
                finally:
                    release.set()
                for future in futures:
                    self.assertEqual(future.result(timeout=3)[0], 200)
        before = self.idle_metrics()
        status, reset = self.request("/fixture/reset", "POST")
        self.assertEqual(status, 200)
        self.assertEqual(reset["generation"], before["generation"] + 1)
        self.assertEqual(reset["requests"], [])
        self.assertEqual(reset["activeCalls"], 0)
        self.assertEqual(reset["maxConcurrency"], 0)

    def test_unknown_resources_and_writes_never_fake_success(self):
        for path in ("/unknown", "/api/session/unknown", "/api/session?parentID=unknown"):
            self.assertEqual(self.request(path)[0], 404)
        for method, path in (("POST", "/api/session"), ("POST", "/api/session/root/prompt"),
                             ("PATCH", "/api/session/root"), ("DELETE", "/api/session/root"),
                             ("PUT", "/api/unknown")):
            self.assertEqual(self.request(path, method)[0], 405)
        self.assertEqual(self.request("/unknown", "POST")[0], 404)

    def test_limits_and_invalid_configuration(self):
        self.assertEqual(len(self.get("/api/session?parentID=root&limit=2")["data"]), 2)
        self.assertEqual(self.request("/api/session?parentID=root&limit=-1")[0], 400)
        self.assertEqual(self.request("/api/session?parentID=root&limit=bad")[0], 400)
        with self.assertRaises(ValueError):
            fixture.FixtureServer(port=0, children=-1)


if __name__ == "__main__":
    unittest.main()
