"""HTTP contract checks for the native session-rendering fixture."""
import base64
import importlib.util
import json
import tempfile
from pathlib import Path
import threading
import time
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen

spec = importlib.util.spec_from_file_location("session_lab", Path(__file__).with_name("session-lab.py"))
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
recorder_spec = importlib.util.spec_from_file_location("record_workload", Path(__file__).with_name("record-workload.py"))
record_workload = importlib.util.module_from_spec(recorder_spec)
recorder_spec.loader.exec_module(record_workload)


class SessionLabTests(unittest.TestCase):
    def setUp(self):
        self.server = lab.server(0)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path, body=None, origin=None):
        headers = {"Content-Type": "application/json"}
        if origin:
            headers["Origin"] = origin
        request = Request(self.base + path, data=json.dumps(body).encode() if body is not None else None, headers=headers)
        try:
            response = urlopen(request, timeout=3)
        except HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response) if response.status != 204 else None

    def select(self, key):
        status, state = self.request("/lab/select", {"checkpoint": key})
        self.assertEqual(status, 200)
        self.assertEqual(state["checkpoint"], key)
        return state

    def test_header_style_is_stored_for_the_app(self):
        self.assertEqual(self.request("/lab/header-style")[0], 404)
        appearance = {"opacity": 0.35, "fadeStart": -18, "fadeEnd": 36, "curve": "smoothstep", "blur": "thin", "fadeIn": 24}
        style = {"pocketExtension": 36, "hairline": False, "light": appearance, "dark": {**appearance, "blur": None}}
        self.assertEqual(self.request("/lab/header-style", style)[0], 200)
        self.assertEqual(self.request("/lab/header-style"), (200, style))
        self.assertEqual(self.request("/lab/state")[1]["headerStyle"], style)
        self.assertEqual(self.request("/lab/header-style", {**style, "light": {**appearance, "curve": "wobbly"}})[0], 400)

    def test_model_switch_is_recorded_ahead_of_the_prompt_like_v2(self):
        self.select("markdown")
        models = self.request("/api/model")[1]["data"]
        self.assertEqual([m["name"] for m in models], ["Fixture model", "Fixture Pro"])
        self.assertEqual([v["id"] for v in models[1]["variants"]], ["low", "high", "max"])
        root = f"/api/session/{lab.ROOT}"
        # Unchanged (no level is the default level): nothing recorded.
        self.assertEqual(self.request(root + "/model", {"model": {"id": "fixture-model", "providerID": "fixture", "variant": "default"}})[0], 204)
        self.assertEqual(self.request(root + "/model", {"model": {"id": "fixture-pro"}})[0], 422)
        pro = {"id": "fixture-pro", "providerID": "fixture", "variant": "high"}
        self.assertEqual(self.request(root + "/model", {"model": pro})[0], 204)
        self.assertEqual(self.request(root + "/model", {"model": pro})[0], 204)
        state = self.request("/lab/state")[1]
        self.assertEqual(state["sessionModel"], pro)
        self.assertEqual(len(state["modelSwitches"]), 1)
        self.assertEqual(self.request(root)[1]["data"]["model"], pro)
        status, _ = self.request(root + "/prompt", {"id": "msg_lab_after_switch", "text": "Think harder"})
        self.assertEqual(status, 200)
        rows = list(reversed(self.request(root + "/message?limit=200")[1]["data"]))
        switch = next(i for i, m in enumerate(rows) if m["type"] == "model-switched")
        self.assertEqual(rows[switch]["model"], pro)
        self.assertEqual(rows[switch]["previous"], lab.LAB_MODEL)
        self.assertEqual(rows[switch + 1]["id"], "msg_lab_after_switch")
        # A checkpoint starts back on the session's own model.
        self.assertEqual(self.select("markdown")["sessionModel"], lab.LAB_MODEL)

    def test_replay_keeps_overlap_anchor_and_resets_requests(self):
        self.assertEqual(self.request("/api/info")[1]["version"], "session-rendering-lab")
        initial = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
        for key in lab.KEYS:
            self.select(key)
            messages = self.request(f"/api/session/{lab.ROOT}/message?limit=200")[1]["data"]
            if key == "empty":
                self.assertEqual(messages, [])
            elif key not in ("history", "days", "days-yesterday"):
                self.assertEqual(messages[-1]["id"], "msg_lab_user")
            self.assertEqual(len({m["id"] for m in messages}), len(messages))
        state = self.select("intro")
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/message")[1]["data"], initial)
        self.assertEqual(state["posts"], [])
        self.assertEqual(state["pendingFormIDs"], [])

    def test_history_cursor_reaches_oldest_message_and_rejects_stale_cursor(self):
        self.select("history")
        path = f"/api/session/{lab.ROOT}/message"
        query = "?limit=40&order=desc"
        rows = []
        cursors = []
        while True:
            status, page = self.request(path + query)
            self.assertEqual(status, 200)
            self.assertEqual(len(page["data"]), 40)
            rows.extend(page["data"])
            cursor = page["cursor"].get("next")
            if cursor is None:
                break
            self.assertNotIn(cursor, cursors)
            cursors.append(cursor)
            query = f"?limit=40&cursor={cursor}"
        self.assertEqual([row["id"] for row in rows], [f"msg_history_{i:03d}" for i in range(240, 0, -1)])
        self.assertEqual(self.request(path + f"?cursor={cursors[0]}&order=desc")[0], 400)
        self.select("history")
        self.assertEqual(self.request(path + f"?cursor={cursors[0]}")[0], 400)

    def test_native_approval_receipts_have_real_owner_and_reject_duplicates(self):
        self.select("permission")
        suffix = f"/permission/{lab.approvals.PERMISSION}/reply"
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}" + suffix, {"decision": "once"})[0], 404)
        self.assertEqual(self.request(f"/api/session/{lab.CHILD}" + suffix, {"decision": "once"})[0], 204)
        self.assertEqual(self.request(f"/api/session/{lab.CHILD}" + suffix, {"decision": "once"})[0], 404)
        state = self.request("/lab/state")[1]
        self.assertEqual([post["accepted"] for post in state["posts"]], [False, True, False])
        self.assertEqual(state["pendingPermissionIDs"], [])
        self.select("permission")
        self.assertEqual(self.request("/lab/state")[1]["pendingPermissionIDs"], [lab.approvals.PERMISSION])

    def test_checkpoint_changes_invalidate_live_app_and_active_snapshot(self):
        with urlopen(self.base + "/api/event", timeout=3) as stream:
            self.assertIn(b"server.connected", stream.readline())
            stream.readline()
            self.select("tool-running")
            events = [json.loads(stream.readline()[6:])]
            stream.readline()
            events.append(json.loads(stream.readline()[6:]))
            self.assertEqual(events[-1]["type"], "session.execution.started")
            self.assertEqual(events[-1]["data"]["sessionID"], lab.ROOT)
            self.assertIn(lab.ROOT, self.request("/api/session/active")[1]["data"])
        self.select("complete")
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})

    def write(self, path, data, directory="/fixture/approval-playground"):
        query = f"location%5Bdirectory%5D={directory}&path={path}"
        request = Request(f"{self.base}/api/experimental/fs/write?{query}", data=data,
                          headers={"Content-Type": "application/octet-stream"})
        try:
            response = urlopen(request, timeout=3)
        except HTTPError as error:
            response = error
        with response:
            body = response.read()
            return response.status, json.loads(body) if body else None

    def test_uploads_follow_the_fs_write_contract_and_echo_desktop_metadata(self):
        self.assertEqual(self.request("/api/info")[1]["paths"], {"tmp": lab.UPLOAD_TMP})
        path = lab.UPLOAD_TMP + "/uploads/0d4c/clip.mov"
        status, payload = self.write(path, b"\x00\x00movie")
        self.assertEqual((status, payload["data"]["path"]), (200, path))
        self.assertEqual(self.request("/lab/state")[1]["uploads"],
                         [{"path": path, "bytes": 7, "directory": "/fixture/approval-playground"}])
        self.assertEqual(self.write("/etc/passwd", b"x")[0], 400)

        self.server.fixture.reply_delay = 0
        metadata = {"displayText": "Look", "comments": [], "attachments": [{"name": "clip.mov", "mime": "video/quicktime", "path": path}]}
        prompt = {"id": "msg_file_test", "text": f"Look\nAttached file: `{path}`", "metadata": metadata,
                  "files": [{"uri": "data:application/pdf;base64,JVBERg==", "name": "Spec.pdf"}]}
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 200)
        sent = next(m for m in self.request(f"/api/session/{lab.ROOT}/message")[1]["data"] if m["id"] == "msg_file_test")
        self.assertEqual(sent["metadata"], metadata)
        self.assertEqual(sent["files"], [{"data": "JVBERg==", "mime": "application/pdf", "source": {"type": "inline"}, "name": "Spec.pdf"}])

        self.assertEqual(self.request("/lab/upload", {"mode": "fail"})[0], 200)
        self.assertEqual(self.write(path, b"x")[0], 500)
        self.assertEqual(self.request("/lab/upload", {"mode": "missing"})[0], 200)
        self.assertNotIn("paths", self.request("/api/info")[1])
        self.assertEqual(self.write(path, b"x"), (404, None))
        self.assertEqual(self.request("/lab/upload", {"mode": "sideways"})[0], 400)

    def test_running_prompt_moves_from_inbox_into_history(self):
        self.select("tool-running")
        self.server.fixture.queue_admission_delay = 0.01
        # Leave a deterministic observation window for the inbox snapshot;
        # thread scheduling can otherwise promote before the immediate GET.
        self.server.fixture.queue_promotion_delay = 0.05
        prompt = {"id": "msg_queued_test", "text": "Promote this queued message"}
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 200)
        queued = self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]
        self.assertEqual(queued[0]["id"], prompt["id"])
        self.assertEqual(queued[0]["payload"]["text"], prompt["text"])
        time.sleep(0.08)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        history = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
        self.assertIn(prompt["id"], [message["id"] for message in history])

    def test_queued_prompt_can_switch_to_steering_or_be_cancelled(self):
        self.select("tool-running")
        self.server.fixture.queue_admission_delay = 0.01
        self.server.fixture.queue_promotion_delay = 0.3
        inbox = f"/api/session/{lab.ROOT}/inbox"

        def call(method, path, body=None):
            data = json.dumps(body).encode() if body is not None else None
            request = Request(self.base + path, data=data, method=method, headers={"Content-Type": "application/json"})
            with urlopen(request, timeout=3) as response:
                return response.status

        prompt = {"id": "msg_queue_then_steer", "text": "Later", "delivery": "queue"}
        self.request(f"/api/session/{lab.ROOT}/prompt", prompt)
        self.assertEqual(call("PATCH", f"{inbox}/{prompt['id']}", {"delivery": "steer"}), 204)
        self.assertEqual(self.request(inbox)[1]["data"][0]["delivery"], "steer")

        cancelled = {"id": "msg_queue_then_cancel", "text": "Never mind", "delivery": "queue"}
        self.request(f"/api/session/{lab.ROOT}/prompt", cancelled)
        self.assertEqual(call("DELETE", f"{inbox}/{cancelled['id']}"), 204)
        self.assertEqual([item["id"] for item in self.request(inbox)[1]["data"]], [prompt["id"]])
        time.sleep(0.4)
        history = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
        self.assertNotIn(cancelled["id"], [message["id"] for message in history])

    def test_delayed_prompt_completions_do_not_mutate_a_new_checkpoint(self):
        self.server.fixture.queue_admission_delay = 0.01
        self.server.fixture.queue_promotion_delay = 0.05

        for checkpoint in ("intro", "tool-running"):
            self.select(checkpoint)
            prompt = {"id": "msg_stale_" + checkpoint, "text": "Do not cross checkpoints"}
            self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 200)
            expected = self.select("markdown")
            time.sleep(1.6 if checkpoint == "intro" else 0.1)
            self.assertEqual(self.request("/lab/state")[1], expected)
            history = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
            self.assertNotIn(prompt["id"], [message["id"] for message in history])

    def test_window_stream_grows_one_assistant_message_in_place(self):
        self.select("long")
        before = next(message for message in self.server.fixture.messages() if message["id"] == "msg_lab_reply_12")
        status, state = self.request("/lab/window-stream", {"durationMs": 300, "intervalMs": 100})
        self.assertEqual(status, 200)
        self.assertTrue(state["windowStreamActive"])
        time.sleep(0.45)
        after = next(message for message in self.server.fixture.messages() if message["id"] == "msg_lab_reply_12")
        self.assertEqual(self.request("/lab/state")[1]["windowStreamRevision"], 3)
        self.assertGreater(len(after["content"][0]["text"]), len(before["content"][0]["text"]))
        self.assertEqual([message["id"] for message in self.server.fixture.messages()].count("msg_lab_reply_12"), 1)

    def test_outside_send_is_delivered_at_once_and_only_a_held_page_has_it(self):
        self.select("long")
        sequence = self.server.fixture.sequence
        status, state = self.request("/lab/outside-send", {"pageDelayMs": 300, "thinkMs": 100})
        self.assertEqual(status, 200)
        self.assertTrue(state["windowStreamActive"])
        events = [event for number, event in self.server.fixture.events if number > sequence]
        self.assertEqual([event["type"] for event in events[:4]], [
            "session.inbox.enqueued", "session.inbox.delivered", "session.execution.started", "session.step.started"])
        self.assertIn("instruction", events[0]["data"]["item"]["payload"]["text"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        started = time.monotonic()
        page = self.request(f"/api/session/{lab.ROOT}/message")[1]
        self.assertGreaterEqual(time.monotonic() - started, 0.3)
        self.assertIn("msg_lab_outside_send", json.dumps(page))
        time.sleep(1.5)
        self.assertFalse(self.request("/lab/state")[1]["windowStreamActive"])

    def test_synthetic_inbox_has_distinct_human_and_model_facing_payloads(self):
        self.select("synthetic")
        queued = self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]
        self.assertEqual(len(queued), 1)
        self.assertEqual(queued[0]["type"], "synthetic")
        self.assertEqual(queued[0]["payload"]["description"], "echo hello")
        self.assertIn("<shell", queued[0]["payload"]["text"])

    def test_delivered_subagent_notice_keeps_its_inbox_id(self):
        self.select("subagent-notice")
        queued = self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]
        self.assertEqual([(item["type"], item["payload"]["metadata"]["source"]) for item in queued], [("synthetic", "subagent")])
        status, delivered = self.request("/lab/deliver-notices", {})
        self.assertEqual(status, 200)
        self.assertEqual(delivered["delivered"], [queued[0]["id"]])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        messages = self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]
        notice = next(message for message in messages if message["id"] == queued[0]["id"])
        self.assertEqual(notice["type"], "synthetic")
        self.assertEqual(notice["description"], queued[0]["payload"]["description"])
        self.assertEqual(notice["metadata"], queued[0]["payload"]["metadata"])

    def test_tool_result_images_use_the_real_file_data_uri_contract(self):
        for checkpoint, count in (("tool-image", 1), ("tool-images", 4)):
            self.select(checkpoint)
            messages = self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]
            tool = next(message for message in messages if message["id"] == "msg_lab_read_images")["content"][0]
            files = [part for part in tool["state"]["content"] if part["type"] == "file"]
            self.assertEqual(len(files), count)
            for file in files:
                self.assertEqual(file["mime"], "image/png")
                prefix, encoded = file["uri"].split(",", 1)
                self.assertEqual(prefix, "data:image/png;base64")
                self.assertTrue(base64.b64decode(encoded).startswith(b"\x89PNG\r\n\x1a\n"))

    def test_live_tool_is_sse_only_until_durable_settlement(self):
        self.select("long")
        self.request("/lab/live-tool", {"durationMs": 1000})
        ids = [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]]
        self.assertNotIn("msg_lab_live_tool", ids)
        self.assertTrue(self.request("/lab/state")[1]["windowStreamActive"])
        time.sleep(1.2)
        ids = [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]]
        self.assertIn("msg_lab_live_tool", ids)

    def test_idle_wait_includes_live_tools_after_steering_promotion(self):
        self.select("long")
        self.server.fixture.queue_admission_delay = 0
        self.server.fixture.queue_promotion_delay = 0.05
        self.request("/lab/live-tool", {"durationMs": 1000})
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_wait", "text": "Also check", "delivery": "steer"})
        status, _ = self.request(f"/api/experimental/session/{lab.ROOT}/wait", {})
        self.assertEqual(status, 204)
        self.assertFalse(self.request("/lab/state")[1]["windowStreamActive"], "A promoted prompt does not end the live tool's run")

    def test_live_read_image_arrives_only_at_tool_settlement(self):
        self.select("long")
        self.request("/lab/live-tool", {"durationMs": 1000, "withImage": True})
        messages = self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]
        self.assertNotIn("msg_lab_live_tool", [m["id"] for m in messages])
        time.sleep(1.2)
        messages = self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]
        tool = next(m for m in messages if m["id"] == "msg_lab_live_tool")["content"][0]
        self.assertEqual(tool["name"], "read")
        self.assertEqual([part["type"] for part in tool["state"]["content"]], ["text", "file"])

    def test_sibling_settlement_returns_text_while_tool_is_still_live(self):
        self.select("long")
        self.request("/lab/live-tool", {"durationMs": 1000, "settleSibling": True})
        time.sleep(1.3)
        path = f"/api/session/{lab.ROOT}/message/msg_lab_live_tool"
        self.assertEqual([p["type"] for p in self.request(path)[1]["data"]["content"]], ["text"])
        self.assertTrue(self.events("session.tool.input.started"))
        self.assertTrue(self.events("session.text.ended"))
        self.assertTrue(self.request("/lab/state")[1]["windowStreamActive"])
        time.sleep(4)
        self.assertEqual([p["type"] for p in self.request(path)[1]["data"]["content"]], ["text", "tool"])
        self.assertTrue(self.events("session.tool.progress"))
        self.assertTrue(self.events("server.connected"))

    def test_table_stream_projects_rows_before_rest_settlement(self):
        self.select("long")
        self.request("/lab/table-stream", {"intervalMs": 100})
        time.sleep(0.45)
        state = self.request("/lab/state")[1]
        self.assertTrue(state["windowStreamActive"])
        self.assertGreaterEqual(state["windowStreamRevision"], 4)
        self.assertNotIn("msg_lab_streamed_table", [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]])
        with self.server.fixture.condition:
            projected = [event for _, event in self.server.fixture.events if event["type"] == "session.text.delta"]
        self.assertTrue(any("| Apple | Red |" in event["data"]["delta"] for event in projected))
        time.sleep(0.55)
        settled = next(m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"] if m["id"] == "msg_lab_streamed_table")
        self.assertIn("| Plum | Purple |", settled["content"][0]["text"])

    def test_tool_burst_grows_one_message_one_tool_at_a_time(self):
        self.select("long")
        self.request("/lab/tool-burst", {"count": 3, "intervalMs": 200})
        time.sleep(0.5)
        with self.server.fixture.condition:
            started = [event["data"] for _, event in self.server.fixture.events if event["type"] == "session.tool.input.started"]
        self.assertGreaterEqual(len(started), 2)
        self.assertEqual({data["assistantMessageID"] for data in started}, {"msg_lab_tool_burst"})
        time.sleep(0.5)
        burst = next(m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"] if m["id"] == "msg_lab_tool_burst")
        self.assertEqual(len(burst["content"]), 3)

    def test_table_replay_preserves_text_through_projection_and_settlement(self):
        self.select("long")
        text = "| Agent | Status |\n|---|---|\n" + "| Worker | `some_long_argument` |\n" * 35
        self.assertEqual(self.request("/lab/table-stream", {"intervalMs": 100, "text": text})[0], 200)
        deadline = time.monotonic() + 5
        while self.request("/lab/state")[1]["windowStreamActive"] and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(self.request("/lab/state")[1]["windowStreamActive"])
        self.assertEqual("".join(event["delta"] for event in self.events("session.text.delta")), text)
        settled = next(m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"] if m["id"] == "msg_lab_streamed_table")
        self.assertEqual(settled["content"][0]["text"], text)
        self.assertEqual(self.events("session.text.ended")[-1]["text"], text)
        for invalid in ["", 42, "x" * 32001]:
            self.assertEqual(self.request("/lab/table-stream", {"text": invalid})[0], 400)

    def test_arrivals_deliver_a_user_message_then_tools_then_a_reply(self):
        self.select("long")
        self.request("/lab/arrivals", {"intervalMs": 300})
        time.sleep(0.45)
        ids = [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]]
        self.assertIn("msg_lab_arrival_user", ids)
        self.assertTrue(self.request("/lab/state")[1]["windowStreamActive"])
        time.sleep(5)
        state = self.request("/lab/state")[1]
        self.assertFalse(state["windowStreamActive"])
        reply = next(m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"] if m["id"] == "msg_lab_arrival_reply")
        self.assertEqual([part["type"] for part in reply["content"]], ["tool", "tool", "text"])

    def test_turn_settles_tools_an_image_a_notice_and_two_replies(self):
        self.select("long")
        self.request("/lab/turn", {"intervalMs": 300})
        deadline = time.monotonic() + 15
        while self.request("/lab/state")[1]["windowStreamActive"] and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertFalse(self.request("/lab/state")[1]["windowStreamActive"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        messages = {m["id"]: m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]}
        self.assertEqual([part["type"] for part in messages["msg_lab_turn_tools"]["content"]], ["tool", "tool", "text"])
        self.assertEqual([part["type"] for part in messages["msg_lab_turn_image"]["content"]], ["tool", "text"])
        self.assertEqual(messages["msg_lab_turn_notice"]["type"], "synthetic")
        self.assertIn("msg_lab_turn_user", messages)
        self.assertEqual(self.events("session.execution.succeeded")[-1]["sessionID"], lab.ROOT)

    def run_showcase(self):
        self.select("showcase")
        self.server.fixture.showcase_time_scale = 0.02
        with self.server.fixture.condition:
            first = self.server.fixture.sequence
        started = self.request("/lab/showcase", {})
        self.assertEqual(started[0], 200)
        self.assertEqual(self.request("/lab/showcase", {})[0], 400, "One showcase at a time")
        deadline = time.monotonic() + 10
        while self.request("/lab/state")[1]["showcase"]["active"] and time.monotonic() < deadline:
            time.sleep(0.05)
        state = self.request("/lab/state")[1]["showcase"]
        self.assertFalse(state["active"])
        self.assertEqual(state["fired"], started[1]["events"])
        with self.server.fixture.condition:
            events = [event for sequence, event in self.server.fixture.events if sequence > first]
        return started[1], events

    def test_showcase_is_the_same_scripted_turn_every_time(self):
        def shape(events):
            # Times are relative to each run's t=0; the rest must match exactly.
            def strip(value):
                if isinstance(value, dict):
                    return {key: strip(item) for key, item in value.items() if key not in ("started", "time")}
                return [strip(item) for item in value] if isinstance(value, list) else value
            return [(event["type"], strip(event["data"])) for event in events if not event["type"].startswith("server.")]
        first, events = self.run_showcase()
        self.assertTrue(30_000 <= first["durationMs"] <= 40_000, first)
        second, again = self.run_showcase()
        self.assertEqual(first, second)
        self.assertEqual(shape(events), shape(again))
        types = [event["type"] for event in events]
        for kind in ("session.execution.started", "session.inbox.enqueued", "permission.asked", "permission.replied",
                     "form.created", "form.replied", "shell.created", "shell.deleted", "session.execution.succeeded"):
            self.assertIn(kind, types)
        self.assertEqual(types.count("session.execution.started") - sum(
            1 for event in events if event["type"] == "session.execution.started" and event["data"]["sessionID"] == lab.CHILD), 2)
        messages = self.request(f"/api/session/{lab.ROOT}/message?limit=60")[1]["data"]
        text = json.dumps(messages)
        for marker in ("## What changed", "```swift", "| Attempt | Delay |", "$$", "```mermaid", "https://x.com/",
                       "Keep the old retry count", "Also check it under Reduce Motion"):
            self.assertIn(marker, text)
        kinds = [(m["type"], [p.get("name") or p["type"] for p in m.get("content", [])]) for m in reversed(messages)]
        tools = [name for _, names in kinds for name in names if name not in ("text",)]
        self.assertEqual(tools.count("subagent"), 2)
        self.assertEqual(tools.count("read"), 2)
        self.assertEqual(tools.count("shell"), 6)
        notices = [m for m in reversed(messages) if m["type"] == "synthetic"]
        self.assertEqual([m["metadata"]["source"] for m in notices], ["subagent", "shell"] * 2)
        for notice, script in zip(notices[::2], lab.SHOWCASE):
            self.assertEqual(notice["metadata"]["childID"], lab.CHILD)
            self.assertIn(script["subagentResult"], notice["text"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        self.assertEqual(self.request("/api/shell?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY)[1]["data"], [])

    def test_tall_arrival_adds_one_long_reply(self):
        self.select("long")
        identifier = self.request("/lab/tall-arrival", {})[1]["id"]
        message = next(m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"] if m["id"] == identifier)
        self.assertTrue(message["content"][0]["text"].endswith("The tall arrival ends here."))
        self.assertEqual(self.events("session.message.content.updated")[-1]["messageID"], identifier)

    def test_stream_text_replays_deterministic_chunks_across_cadences_and_scales(self):
        self.server.fixture.showcase_time_scale = 0.02
        for cadence, scale, paragraphs in (("steady", 1.0, 2), ("bursty", 0.25, 2), ("slow", 0.1, 1)):
            self.select("stream-text")
            self.assertTrue(self.request("/lab/state")[1]["running"])
            self.assertEqual(self.request("/lab/time-scale", {"scale": scale})[0], 200)
            with self.server.fixture.condition:
                first_seq = self.server.fixture.sequence
            started = self.request("/lab/stream-text", {"cadence": cadence, "paragraphs": paragraphs})
            self.assertEqual(started[0], 200)
            self.assertEqual(started[1]["cadence"], cadence)
            self.assertEqual(started[1]["scale"], scale)
            self.assertAlmostEqual(
                started[1]["durationMs"],
                started[1]["virtualDurationMs"] / scale,
                delta=5,
            )
            self.assertIn("arrival", started[1]["moments"])
            self.assertIn("settle", started[1]["moments"])
            deadline = time.monotonic() + 5
            while self.request("/lab/state")[1]["streamText"]["active"] and time.monotonic() < deadline:
                time.sleep(0.02)
            state = self.request("/lab/state")[1]
            self.assertFalse(state["streamText"]["active"])
            self.assertFalse(state["showcase"]["active"])
            self.assertFalse(state["running"])
            self.assertEqual(state["streamText"]["fired"], started[1]["events"])
            with self.server.fixture.condition:
                deltas = [
                    event["data"]["delta"]
                    for seq, event in self.server.fixture.events
                    if seq > first_seq and event["type"] == "session.text.delta"
                ]
            expected_chunks = list(lab.STREAM_TEXT_CHUNKS[: (16 if paragraphs == 1 else len(lab.STREAM_TEXT_CHUNKS))])
            if paragraphs == 1:
                expected_chunks[-1] = expected_chunks[-1].rstrip("\n")
            self.assertEqual(deltas, expected_chunks)
            reply = next(
                m for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]
                if m["id"] == "msg_lab_stream_reply"
            )
            self.assertEqual(reply["content"][0]["text"], "".join(expected_chunks))
        self.assertEqual(self.request("/lab/time-scale", {"scale": 0.0})[0], 400)
        self.assertEqual(self.request("/lab/stream-text", {"cadence": "invalid"})[0], 400)

    def test_delegations_steer_in_and_answer_in_order(self):
        self.select("long")
        self.request("/lab/delegations", {"count": 3, "intervalMs": 200})
        time.sleep(0.03)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"][0]["id"], "msg_lab_delegation_0")
        time.sleep(3)
        self.assertFalse(self.request("/lab/state")[1]["windowStreamActive"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        ids = [m["id"] for m in reversed(self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"])]
        tail = [i for i in ids if i.startswith("msg_lab_delegation")]
        self.assertEqual(tail, [f"msg_lab_delegation{kind}_{n}" for n in range(3) for kind in ("", "_reply")])

    def test_repeated_prompts_keep_history_and_their_own_replies(self):
        self.select("long")
        self.server.fixture.reply_delay = 0
        self.server.fixture.queue_admission_delay = 0.01
        self.server.fixture.queue_promotion_delay = 0.05
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_first", "text": "First"})
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_second", "text": "Second"})
        time.sleep(0.2)
        ids = [m["id"] for m in reversed(self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"])]
        self.assertEqual(ids[-3:], ["msg_first", "msg_lab_streamed_reply", "msg_second"])
        time.sleep(3)
        self.assertFalse(self.server.fixture.prompt_running)
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_third", "text": "Third"})
        ids = [m["id"] for m in reversed(self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"])]
        self.assertEqual(ids[-2:], ["msg_third", "msg_lab_streamed_reply_2"])

    def test_failed_send_then_retry_admits_its_id_once(self):
        self.select("intro")
        self.server.fixture.reply_delay = 0
        self.assertEqual(self.request("/lab/send-failures", {"count": 1}), (200, {"count": 1}))
        prompt = {"id": "msg_retry", "text": "Retry me"}
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 502)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/message/msg_retry")[0], 404)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 200)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", prompt)[0], 200)
        ids = [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=40")[1]["data"]]
        self.assertEqual(ids.count("msg_retry"), 1)
        state = self.request("/lab/state")[1]
        self.assertEqual([p["outcome"] for p in state["promptPosts"]], ["failed", "admitted", "duplicate"])
        self.assertEqual(state["sendFailures"], 0)
        self.assertEqual(self.request("/lab/send-failures", {"count": -1})[0], 400)
        # A 4xx, which the app doesn't retry on its own.
        self.assertEqual(self.request("/lab/send-failures", {"count": 1, "status": 400}), (200, {"count": 1}))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_refused", "text": "No"})[0], 400)
        self.assertEqual(self.request("/lab/send-failures", {"count": 1, "status": 200})[0], 400)

    def test_idle_admission_lists_a_send_in_the_inbox_until_its_first_step(self):
        self.select("long")
        self.server.fixture.reply_delay = 0
        self.assertEqual(self.request("/lab/idle-admission", {"ms": 150}), (200, {"ms": 150}))
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_idle", "text": "Check it"})
        inbox = self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]
        self.assertEqual([(i["id"], i["delivery"]) for i in inbox], [("msg_idle", "steer")])
        history = [m["id"] for m in self.request(f"/api/session/{lab.ROOT}/message?limit=5")[1]["data"]]
        self.assertNotIn("msg_idle", history)
        time.sleep(0.3)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        history = [m["id"] for m in reversed(self.request(f"/api/session/{lab.ROOT}/message?limit=5")[1]["data"])]
        self.assertEqual(history[-2:], ["msg_idle", "msg_lab_streamed_reply"])
        events = [event["type"] for _, event in self.server.fixture.events]
        self.assertLess(events.index("session.inbox.enqueued"), events.index("session.inbox.delivered"))
        self.select("long")
        self.assertEqual(self.server.fixture.idle_admission_delay, 0)
        self.assertEqual(self.request("/lab/idle-admission", {"ms": -1})[0], 400)

    def test_wide_table_stream_splits_long_rows_before_settlement(self):
        self.select("long")
        self.request("/lab/table-stream", {"intervalMs": 100, "wide": True})
        time.sleep(0.55)
        self.assertTrue(self.request("/lab/state")[1]["windowStreamActive"])
        with self.server.fixture.condition:
            deltas = [event["data"]["delta"] for _, event in self.server.fixture.events if event["type"] == "session.text.delta"]
        self.assertIn("|---|---|---|---|\n", deltas)
        self.assertTrue(any(delta.startswith("| Alpha |") and not delta.endswith("|\n") for delta in deltas))

    def test_window_snapshot_marks_record_diff_counts(self):
        self.select("long")
        mark = {"name": "snapshot_apply", "t": 123, "sessionID": lab.ROOT,
                "changed": 1, "inserted": 0, "removed": 0}
        self.assertEqual(self.request("/lab/mark", mark)[0], 204)
        self.assertEqual(self.request("/lab/state")[1]["windowMarks"], [mark])

    def test_reply_delay_is_validated_and_reset_by_checkpoint_selection(self):
        self.assertEqual(self.request("/lab/reply-delay", {"ms": 4000})[0], 200)
        self.assertEqual(self.server.fixture.reply_delay, 4)
        self.assertEqual(self.request("/lab/reply-delay", {"ms": 180001})[0], 400)
        self.assertEqual(self.request("/lab/reply-delay", {"ms": 1.5})[0], 400)
        self.select("long")
        self.assertEqual(self.server.fixture.reply_delay, 1.5)

    def read(self, path, location=None, range_header=None, if_none_match=None):
        query = "" if location is None else "?location%5Bdirectory%5D=" + location
        request = Request(self.base + "/api/fs/read/" + path + query, headers={"Range": range_header} if range_header else {})
        if if_none_match:
            request.add_header("If-None-Match", if_none_match)
        try:
            response = urlopen(request, timeout=3)
        except HTTPError as error:
            response = error
        with response:
            return response.status, dict(response.headers), response.read()

    def test_file_reads_serve_the_files_checkpoint_with_optional_ranges(self):
        self.select("files")
        spec = lab.lab_pdf()
        status, headers, body = self.read("docs/drawer-spec.pdf", range_header="bytes=0-1")
        self.assertEqual((status, body), (200, spec), "Ranges start off, like servers without support")
        self.assertNotIn("Accept-Ranges", headers)
        self.assertEqual(self.read("logs/build.log")[0], 404)
        self.assertEqual(self.read("SessionView.swift", lab.approvals.DIRECTORY + "/OpenCode")[2], lab.LAB_SWIFT.encode())

        self.assertEqual(self.request("/lab/files", {"ranges": True})[0], 200)
        status, headers, body = self.read("docs/drawer-spec.pdf", range_header="bytes=0-1")
        self.assertEqual((status, body, headers["Content-Range"]), (206, spec[:2], f"bytes 0-1/{len(spec)}"))
        self.assertEqual(self.read("docs/drawer-spec.pdf", range_header="bytes=-4")[2], spec[-4:])
        self.assertEqual(self.read("docs/drawer-spec.pdf", range_header="bytes=10-")[2], spec[10:])
        status, headers, _ = self.read("docs/drawer-spec.pdf", range_header=f"bytes={len(spec)}-")
        self.assertEqual((status, headers["Content-Range"]), (416, f"bytes */{len(spec)}"))
        self.assertEqual(self.read("docs/drawer-spec.pdf", range_header="lines=1-2")[0], 200)
        reads = self.request("/lab/state")[1]["fileReads"]
        self.assertEqual(reads[-1]["path"], lab.approvals.DIRECTORY + "/docs/drawer-spec.pdf")
        self.assertEqual(self.request("/lab/files", {"ranges": "yes"})[0], 400)
        self.select("files")
        self.assertFalse(self.server.fixture.file_ranges, "Selecting a checkpoint resets file reads")

    def test_file_revision_controls_cold_and_warm_downloads(self):
        path = "docs/drawer-spec.pdf"
        self.select("files")
        cached = self.read(path)[1]["ETag"]
        self.assertEqual(self.request("/lab/files", {"revision": "run-1"})[0], 200)
        status, headers, _ = self.read(path, if_none_match=cached)
        self.assertEqual(status, 200)
        self.select("files")
        self.assertEqual(self.read(path, if_none_match=cached)[0], 304)
        self.assertEqual(self.request("/lab/files", {"revision": "run-1"})[0], 200)
        self.assertEqual(self.read(path, if_none_match=headers["ETag"])[0], 304)

    def patch(self, path, body):
        request = Request(self.base + path, data=json.dumps(body).encode(), method="PATCH",
                          headers={"Content-Type": "application/json"})
        try:
            response = urlopen(request, timeout=3)
        except HTTPError as error:
            response = error
        with response:
            return response.status

    def delete(self, path):
        try:
            response = urlopen(Request(self.base + path, method="DELETE"), timeout=3)
        except HTTPError as error:
            response = error
        with response:
            return response.status

    def events(self, event_type):
        with self.server.fixture.condition:
            return [event["data"] for _, event in self.server.fixture.events if event["type"] == event_type]

    def test_picker_catalog_lists_fictional_models_and_records_switches(self):
        self.select("markdown")
        self.assertEqual(self.request("/lab/models", {"catalog": "picker"})[0], 200)
        models = self.request("/api/model")[1]["data"]
        self.assertEqual(len([m for m in models if m["name"] == "Cirrus 4"]), 3)
        fast = next(m for m in models if m["name"] == "Quill Coder Fast")
        self.assertEqual((fast["id"], fast["modelID"]), ("quill-coder-fast", "quill-coder"))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["model"], lab.PICKER_DEFAULT)
        switch = {"id": "basalt-pro", "providerID": "meridian", "variant": "low"}
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/model", {"model": switch})[0], 200)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["model"], switch)
        self.assertEqual(self.request("/lab/state")[1]["modelSwitches"], [switch])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/model", {"model": {"id": 1}})[0], 422)
        self.select("markdown")
        self.assertEqual(self.request("/api/model")[1]["data"][0]["id"], "fixture-model")

    def test_picker_catalog_lists_fictional_models_and_records_switches(self):
        self.select("markdown")
        self.assertEqual(self.request("/lab/models", {"catalog": "picker"})[0], 200)
        models = self.request("/api/model")[1]["data"]
        self.assertEqual(len([m for m in models if m["name"] == "Cirrus 4"]), 3)
        fast = next(m for m in models if m["name"] == "Quill Coder Fast")
        self.assertEqual((fast["id"], fast["modelID"]), ("quill-coder-fast", "quill-coder"))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["model"], lab.PICKER_DEFAULT)
        switch = {"id": "basalt-pro", "providerID": "meridian", "variant": "low"}
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/model", {"model": switch})[0], 204)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["model"], switch)
        self.assertEqual([s["model"] for s in self.request("/lab/state")[1]["modelSwitches"]], [switch])
        self.select("markdown")
        self.assertEqual(self.request("/api/model")[1]["data"][0]["id"], "fixture-model")

    def test_context_usage_lands_on_the_newest_reply_with_the_model_window(self):
        self.select("markdown")
        model = self.request("/api/model")[1]["data"][0]
        self.assertEqual((model["id"], model["limit"]["context"]), ("fixture-model", lab.CONTEXT_WINDOW))
        newest = self.request(f"/api/session/{lab.ROOT}/message?order=desc&limit=8")[1]["data"]
        self.assertNotIn("tokens", newest[0])
        status, state = self.request("/lab/context", {"percent": 85, "cost": 1.25})
        self.assertEqual((status, state["contextTokens"], state["messageID"]), (200, 340_000, "msg_lab_markdown"))
        newest = self.request(f"/api/session/{lab.ROOT}/message?order=desc&limit=8")[1]["data"]
        tokens = newest[0]["tokens"]
        self.assertEqual(newest[0]["model"], lab.LAB_MODEL)
        self.assertEqual(tokens["input"] + tokens["output"] + tokens["reasoning"] + tokens["cache"]["read"] + tokens["cache"]["write"], 340_000)
        self.assertNotIn("tokens", newest[1], "Only the newest reply carries usage")
        self.assertEqual(self.events("session.step.ended")[-1]["assistantMessageID"], "msg_lab_markdown")
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["cost"], 1.25)
        self.assertEqual(self.request("/lab/context", {"percent": 121})[0], 400)
        self.assertEqual(self.request("/lab/context", {"percent": None})[1]["contextTokens"], None)
        self.select("markdown")
        self.assertIsNone(self.request("/lab/state")[1]["contextTokens"], "Selecting a checkpoint resets usage")

    def test_global_project_hides_the_project(self):
        self.select("intro")
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["projectID"], "prj_approval")
        self.assertEqual(self.request("/lab/project", {"global": True})[0], 200)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["projectID"], "global")
        self.assertEqual(self.request("/api/session?parentID=null")[1]["data"][0]["projectID"], "global")
        self.assertEqual(self.request("/lab/project", {"global": "yes"})[0], 400)

    def test_mention_search_adds_generated_sessions_only_for_the_composer(self):
        self.select("intro")
        drawer = self.request("/api/session?parentID=null")[1]["data"]
        self.assertFalse(any(s["id"].startswith("ses_lab0mention") for s in drawer))
        # The Home snapshot asks exactly as the mention search does: off until a test turns them on.
        home = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        self.assertFalse(any(s["id"].startswith("ses_lab0mention") for s in home))
        self.assertEqual(self.request("/lab/state")[1]["mentionSearches"], [])
        self.assertEqual(self.request("/lab/mentions", {"enabled": True})[0], 200)
        self.assertEqual(self.request("/lab/mentions", {"enabled": "yes"})[0], 400)
        mentions = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        self.assertEqual(mentions[0]["title"], "Drawer polish pass")
        self.assertIn(lab.ROOT, [s["id"] for s in mentions])
        found = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50&search=voice")[1]["data"]
        self.assertEqual([s["title"] for s in found], ["Voice call retries"])
        self.assertEqual(found[0]["projectID"], "prj_lab_harbor")
        self.assertEqual(self.request("/lab/state")[1]["mentionSearches"], ["", "voice"])
        # A tapped mention opens its session.
        opened = self.request("/api/session/ses_lab0mention0drawer0polish0")[1]["data"]
        self.assertEqual((opened["id"], opened["title"]), ("ses_lab0mention0drawer0polish0", "Drawer polish pass"))
        self.assertEqual(self.request("/api/session/ses_lab0mention0drawer0polish0/message")[0], 200)

    def test_archived_sessions_list_page_search_and_unarchive_like_v2(self):
        self.select("intro")
        self.assertEqual(self.request("/lab/other-session", {"action": "archived", "count": 0})[0], 400)
        self.assertEqual(self.request("/lab/other-session", {"action": "archived", "count": 10})[0], 200)
        # The inbox's own list leaves them out; the archived list has only them, newest first.
        home = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        self.assertFalse(any(s["id"].startswith("ses_lab_other_archived_") for s in home))
        first = self.request("/api/session?parentID=null&archived=true&order=desc&limit=4")[1]
        self.assertEqual([s["id"] for s in first["data"]], [f"ses_lab_other_archived_{i}" for i in range(1, 5)])
        self.assertTrue(all("archived" in s["time"] for s in first["data"]))
        rest = self.request("/api/session?limit=50&cursor=" + first["cursor"]["next"])[1]
        self.assertEqual(len(rest["data"]), 6)
        self.assertEqual(self.request("/api/session?limit=50&cursor=" + rest["cursor"]["next"])[1], {"data": [], "cursor": {}})
        found = self.request("/api/session?parentID=null&archived=true&order=desc&limit=50&search=pairing")[1]["data"]
        self.assertEqual([s["title"] for s in found], ["Old pairing flow"])

        # Unarchive restores it to the inbox's list, newest, and says so; archiving again hides it.
        archived = "ses_lab_other_archived_3"
        self.assertEqual(self.patch(f"/api/session/{archived}", {"archived": "no"}), 422)
        self.assertEqual(self.patch(f"/api/session/{archived}", {"archived": False}), 204)
        self.assertEqual(self.events("session.unarchived"), [{"sessionID": archived}])
        home = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        restored = next(s for s in home if s["id"] == archived)
        self.assertNotIn("archived", restored["time"])
        self.assertEqual(len(self.request("/api/session?parentID=null&archived=true&limit=50")[1]["data"]), 9)
        self.assertEqual(self.patch(f"/api/session/{archived}", {"archived": True}), 204)
        self.assertEqual(self.events("session.archived"), [{"sessionID": archived}])
        self.assertEqual(self.request("/api/session?parentID=null&archived=true&limit=1")[1]["data"][0]["id"], archived)

        # Delete removes it everywhere.
        self.assertEqual(self.delete(f"/api/session/{archived}"), 204)
        self.assertEqual(self.events("session.deleted"), [{"sessionID": archived}])
        self.assertEqual(len(self.request("/api/session?parentID=null&archived=true&limit=50")[1]["data"]), 9)
        self.assertEqual(self.patch(f"/api/session/{archived}", {"archived": False}), 404)

    def test_long_title_sessions_archive_like_other_sessions(self):
        self.select("intro")
        self.assertEqual(self.request("/lab/other-session", {"action": "long-titles"})[0], 200)
        long = "ses_lab_long_5"
        self.assertEqual(self.patch(f"/api/session/{long}", {"archived": True}), 204)
        self.assertEqual(self.events("session.archived"), [{"sessionID": long}])
        home = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        self.assertFalse(any(s["id"] == long for s in home))
        archived = self.request("/api/session?parentID=null&archived=true&limit=50")[1]["data"]
        self.assertEqual([s["id"] for s in archived], [long])
        self.assertEqual(self.patch(f"/api/session/{long}", {"archived": False}), 204)
        home = self.request("/api/session?parentID=null&archived=false&order=desc&limit=50")[1]["data"]
        self.assertTrue(any(s["id"] == long for s in home))

    def test_rename_patches_the_title_and_announces_it(self):
        self.select("intro")
        self.assertEqual(self.patch(f"/api/session/{lab.ROOT}", {"title": "Renamed lab"}), 204)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["title"], "Renamed lab")
        self.assertEqual(self.request("/api/session?parentID=null")[1]["data"][0]["title"], "Renamed lab")
        self.assertEqual(self.events("session.renamed")[-1], {"sessionID": lab.ROOT, "title": "Renamed lab"})
        # Auto Rename: an empty title asks the server to write one.
        self.server.fixture.auto_title_delay = 0
        self.assertEqual(self.patch(f"/api/session/{lab.ROOT}", {"title": ""}), 204)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}")[1]["data"]["title"], "Fix the flaky upload test")
        for body in ({"title": 3}, {"title": "x", "extra": 1}):
            self.assertEqual(self.patch(f"/api/session/{lab.ROOT}", body), 400)
        self.assertEqual(self.request("/lab/state")[1]["sheetActions"], [
            {"action": "rename", "sessionID": lab.ROOT, "title": "Renamed lab"},
            {"action": "rename", "sessionID": lab.ROOT, "title": "Fix the flaky upload test"},
        ])

    def test_compaction_queues_runs_and_settles_with_context_cleared(self):
        self.select("markdown")
        self.request("/lab/context", {"percent": 97})
        self.server.fixture.compact_delays = (0.5, 0.1)
        status, payload = self.request(f"/api/session/{lab.ROOT}/compact", {})
        self.assertEqual((status, payload["data"]["type"]), (200, "compaction"))
        identifier = payload["data"]["id"]
        inbox = self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]
        self.assertIn(identifier, [item["id"] for item in inbox])
        deadline = time.time() + 5
        while time.time() < deadline and not self.events("session.compaction.ended"):
            time.sleep(0.05)
        newest = self.request(f"/api/session/{lab.ROOT}/message?order=desc&limit=8")[1]["data"][0]
        self.assertEqual((newest["id"], newest["type"], newest["status"]), (identifier, "compaction", "completed"))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/compact", {"id": "msg_x"})[0], 422)

    def test_fork_serves_a_new_root_session_and_export_is_the_transfer_data(self):
        self.select("complete")
        status, payload = self.request(f"/api/session/{lab.ROOT}/fork", {})
        self.assertEqual((status, payload["data"]["id"]), (200, lab.FORK))
        self.assertNotIn("parentID", payload["data"])
        roots = self.request("/api/session?parentID=null")[1]["data"]
        self.assertEqual([root["id"] for root in roots], [lab.FORK, lab.ROOT])
        forked = self.request(f"/api/session/{lab.FORK}/message?order=desc&limit=30")[1]["data"]
        original = self.request(f"/api/session/{lab.ROOT}/message?order=desc&limit=30")[1]["data"]
        self.assertEqual(forked, original)
        exported = self.request(f"/api/experimental/session/{lab.ROOT}/export")[1]["data"]
        self.assertEqual(exported["info"]["id"], lab.ROOT)
        self.assertEqual([m["id"] for m in exported["messages"]], [m["id"] for m in reversed(original)])
        self.assertEqual(self.delete(f"/api/session/{lab.FORK}"), 204)
        self.assertEqual(self.delete(f"/api/session/{lab.FORK}"), 404)
        self.assertEqual(self.delete(f"/api/session/{lab.ROOT}"), 404, "The lab's own session is never deleted")
        self.assertEqual(self.events("session.deleted")[-1], {"sessionID": lab.FORK})
        self.assertEqual([a["action"] for a in self.request("/lab/state")[1]["sheetActions"]], ["fork", "export", "delete"])
        self.request(f"/api/session/{lab.ROOT}/fork", {})
        self.select("complete")
        self.assertEqual(self.request(f"/api/session/{lab.FORK}")[0], 404, "Selecting a checkpoint forgets the fork")

    def test_background_work_lists_an_active_subagent_and_two_shells(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])
        self.select("background-work")
        self.assertEqual(self.request("/api/session/active")[1]["data"], {lab.CHILD: {"type": "busy"}})
        self.assertEqual(self.request(f"/api/session?parentID={lab.ROOT}")[1]["data"][0]["id"], lab.CHILD)
        shells = self.request("/api/shell" + directory)[1]["data"]
        root = [shell["command"] for shell in shells if shell["metadata"] == {"sessionID": lab.ROOT}]
        self.assertEqual(root, ["bun dev --port 3000", "bun test --watch"])
        # The subagent's session has background work of its own.
        self.assertEqual([shell["metadata"]["sessionID"] for shell in shells].count(lab.CHILD), 1)
        self.assertEqual(self.request("/api/shell")[0], 400)
        page = self.request(f"/api/shell/{shells[0]['id']}/output" + directory + "&cursor=0")[1]["data"]
        self.assertEqual(page["cursor"], page["size"])
        self.assertTrue(page["output"].startswith("$ bun dev --port 3000"))
        self.select("intro")
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])

    def test_background_work_runs_more_subagents_without_shells(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        self.assertEqual(self.request("/lab/background-work", {"subagents": 5})[0], 400)
        self.select("background-work")
        for bad in ({"subagents": 0}, {"subagents": 7}, {"subagents": 2, "shells": 1}, {"subagents": 2, "end": "now"}):
            self.assertEqual(self.request("/lab/background-work", bad)[0], 400)
        self.assertEqual(self.request("/lab/background-work", {"subagents": 5, "shells": False})[1], {"subagents": 5, "shells": False})
        self.assertEqual(len(self.request("/api/session/active")[1]["data"]), 5)
        children = self.request(f"/api/session?parentID={lab.ROOT}")[1]["data"]
        self.assertEqual([child["id"] for child in children], [lab.CHILD] + [i for i, _ in lab.BACKGROUND_CHILDREN[:4]])
        self.assertTrue(all(child["parentID"] == lab.ROOT for child in children))
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])
        self.assertEqual(self.request("/lab/background-work", {"end": "now"})[1], {"ended": True, "endsOnMark": None})
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})
        self.select("background-work")
        self.assertEqual(len(self.request("/api/session/active")[1]["data"]), 1)
        self.assertEqual(len(self.request("/api/shell" + directory)[1]["data"]), 3)

    def test_background_work_steps_its_counts_up_and_down(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        self.assertEqual(self.request("/lab/background-work", {"counts": [1, 1]})[0], 400)
        self.select("background-work")
        for bad in ({"counts": [13, 0]}, {"counts": [0, 17]}, {"counts": [1]}, {"counts": [1, 1], "end": "now"}):
            self.assertEqual(self.request("/lab/background-work", bad)[0], 400)

        def running():
            shells = self.request("/api/shell" + directory)[1]["data"]
            return len(self.request("/api/session/active")[1]["data"]), [shell["id"] for shell in shells]

        self.assertEqual(self.request("/lab/background-work", {"counts": [0, 0]})[1], {"counts": [0, 0]})
        self.assertEqual(running(), (0, []))
        self.assertEqual(self.events("session.execution.succeeded")[-1], {"sessionID": lab.CHILD})
        # A shell starting again gets a new id, as on the server.
        self.request("/lab/background-work", {"counts": [0, 1]})
        self.assertEqual(running(), (0, ["sh_lab_dev_2"]))
        created = self.events("shell.created")[-1]["info"]
        self.assertEqual((created["id"], created["metadata"]["background"]), ("sh_lab_dev_2", True))
        self.request("/lab/background-work", {"counts": [2, 2]})
        self.assertEqual(running(), (2, ["sh_lab_dev_2", "sh_lab_watch_2"]))
        children = self.request(f"/api/session?parentID={lab.ROOT}")[1]["data"]
        self.assertIn(lab.BACKGROUND_CHILDREN[0][0], [child["id"] for child in children])
        self.request("/lab/background-work", {"counts": [1, 1]})
        self.assertEqual(running(), (1, ["sh_lab_dev_2"]))
        self.assertEqual(self.events("shell.deleted")[-1], {"id": "sh_lab_watch_2"})
        self.request("/lab/background-work", {"counts": [1, 2]})
        self.assertEqual(running(), (1, ["sh_lab_dev_2", "sh_lab_watch_3"]))
        self.assertEqual(self.request("/lab/background-work", {"end": "now"})[1], {"ended": True, "endsOnMark": None})
        self.assertEqual(running(), (0, []))

    def test_shell_glyph_grows_both_shells_bursty_then_steady_then_quiet(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        self.select("shell-glyph")
        self.assertEqual(self.request("/api/session/active")[1]["data"], {lab.ROOT: {"type": "busy"}})
        shells = [shell["id"] for shell in self.request("/api/shell" + directory)[1]["data"]]
        self.assertEqual(shells, ["sh_lab_glyph_dev", "sh_lab_glyph_tool"])

        def size(identifier):
            return self.request(f"/api/shell/{identifier}/output" + directory + "&cursor=9007199254740991&limit=1")[1]["data"]["size"]

        self.assertEqual(size("sh_lab_glyph_dev"), lab.SHELL_GLYPH_BASE, "Nothing grows until the script plays")
        self.assertEqual(self.request("/lab/shell-glyph", {})[1]["durationMs"], 29_000)
        self.assertEqual(self.request("/lab/shell-glyph", {})[0], 400, "One script at a time")
        self.assertTrue(self.request("/lab/state")[1]["showcase"]["active"])
        self.assertEqual(lab.shell_glyph_size(1.0), lab.SHELL_GLYPH_BASE)
        self.assertEqual(lab.shell_glyph_size(2.5), lab.SHELL_GLYPH_BASE + 30_000)
        self.assertEqual(lab.shell_glyph_size(20.0) - lab.shell_glyph_size(15.0), 4_000, "Steady: 800 B/s")
        self.assertEqual(lab.shell_glyph_size(28.0), lab.shell_glyph_size(22.0), "Then no output")
        self.server.fixture.shell_glyph_started -= 2.5
        self.assertAlmostEqual(size("sh_lab_glyph_tool"), size("sh_lab_glyph_dev"), delta=3_000, msg="Both play the script")
        self.assertGreater(size("sh_lab_glyph_dev"), lab.SHELL_GLYPH_BASE + 25_000)
        self.select("intro")
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])

    def test_background_work_ends_now_or_on_an_app_mark(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        self.assertEqual(self.request("/lab/background-work", {"end": "now"})[0], 400)
        self.select("background-work")
        for bad in ({"end": "later"}, {"end": "onMark"}, {"end": "now", "mark": "x"}, {"end": "now", "extra": 1}):
            self.assertEqual(self.request("/lab/background-work", bad)[0], 400)
        state = self.request("/lab/background-work", {"end": "onMark", "mark": "background_work_close"})[1]
        self.assertEqual(state, {"ended": False, "endsOnMark": "background_work_close"})
        self.assertEqual(self.request("/lab/mark", {"name": "unrelated"})[0], 204)
        self.assertEqual(len(self.request("/api/shell" + directory)[1]["data"]), 3)
        self.assertEqual(self.request("/lab/mark", {"name": "background_work_close"})[0], 204)
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})
        events = [event for _, event in self.server.fixture.events]
        self.assertEqual([e["data"]["id"] for e in events if e["type"] == "shell.deleted"], ["sh_lab_dev", "sh_lab_watch", "sh_lab_child"])
        self.assertIn({"type": "session.execution.succeeded", "data": {"sessionID": lab.CHILD}}, events)
        self.assertEqual(self.request("/lab/background-work", {"restartAfterMs": 20000})[0], 400)
        self.assertEqual(self.request("/lab/background-work", {"restartAfterMs": 0})[1], {"ended": True, "restartsAfterMs": 0})
        deadline = time.time() + 2
        while self.request("/api/session/active")[1]["data"] == {} and time.time() < deadline:
            time.sleep(0.02)
        self.assertEqual(self.request("/api/session/active")[1]["data"], {lab.CHILD: {"type": "busy"}})
        self.assertEqual(self.request("/lab/background-work", {"restartAfterMs": 0})[0], 400, "Already running")
        # Selecting the checkpoint again brings the work back.
        self.select("background-work")
        self.assertEqual(len(self.request("/api/shell" + directory)[1]["data"]), 3)
        self.assertEqual(self.request("/lab/background-work", {"end": "now"})[1], {"ended": True, "endsOnMark": None})

    def test_background_jobs_run_each_scenario_and_cancel(self):
        directory = "?location%5Bdirectory%5D=" + lab.approvals.DIRECTORY.replace("/", "%2F")
        listing = f"/api/experimental/job?sessionID={lab.ROOT}&descendants=true&status=running"

        def running():
            return sorted((job["kind"], job["id"], job["sessionID"]) for job in self.request(listing)[1]["data"])

        self.assertEqual(self.request(listing), (200, {"data": []}))
        self.assertEqual(self.request("/lab/jobs", {"scenario": "script"})[0], 400, "Only on its checkpoint")
        self.select("background-jobs")
        for bad in ({}, {"scenario": "later"}, {"scenario": "script", "extra": 1}):
            self.assertEqual(self.request("/lab/jobs", bad)[0], 400)
        # The script's label comes from the execute call that moved it.
        rows = self.request(f"/api/session/{lab.ROOT}/message?limit=200")[1]["data"]
        execute = next(part for m in rows for part in m.get("content", []) if part.get("name") == "execute")
        self.assertEqual(execute["state"]["metadata"], {"jobID": lab.JOB_SCRIPT})
        self.assertTrue(execute["state"]["input"]["code"].startswith("const build = await tools.shell("))

        self.assertEqual(self.request("/lab/jobs", {"scenario": "script"})[1], {"scenario": "script", "running": [lab.JOB_SCRIPT]})
        self.assertEqual(running(), [("codemode", lab.JOB_SCRIPT, lab.ROOT)])
        started = self.events("experimental.job.updated")[-1]["info"]
        self.assertEqual((started["status"], started["title"], set(started["time"])), ("running", "Code Mode script", {"started"}))
        self.assertEqual(self.request(f"/api/experimental/job/{lab.JOB_SCRIPT}/cancel", {}), (204, None))
        settled = self.events("experimental.job.updated")[-1]["info"]
        self.assertEqual((settled["id"], settled["status"], "completed" in settled["time"]), (lab.JOB_SCRIPT, "cancelled", True))
        self.assertEqual(running(), [])
        # Cancelling a job that already finished does nothing.
        events = len(self.server.fixture.events)
        self.assertEqual(self.request(f"/api/experimental/job/{lab.JOB_SCRIPT}/cancel", {})[0], 204)
        self.assertEqual(len(self.server.fixture.events), events)

        # A finished subagent whose shell runs on: only its child's shell job.
        child_shell = lab.JOB_CHILD_SHELL[0]
        self.request("/lab/jobs", {"scenario": "subagent-shell"})
        self.assertEqual(running(), [("shell", child_shell, lab.CHILD)])
        self.assertEqual(self.request(f"/api/experimental/job?sessionID={lab.ROOT}&status=running")[1]["data"], [],
                         "Without descendants only the session's own jobs")
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})
        self.assertEqual([s["metadata"]["sessionID"] for s in self.request("/api/shell" + directory)[1]["data"]], [lab.CHILD])
        self.assertEqual(self.events("shell.created")[-1]["info"]["id"], child_shell)
        self.request(f"/api/experimental/job/{child_shell}/cancel", {})
        self.assertEqual(self.events("shell.deleted")[-1], {"id": child_shell})
        self.assertEqual(self.request("/api/shell" + directory)[1]["data"], [])

        # Every kind at once, then Stop on the running subagent ends it and its job.
        self.request("/lab/jobs", {"scenario": "all"})
        self.assertEqual(running(), [("codemode", lab.JOB_SCRIPT, lab.ROOT), ("shell", lab.JOB_ROOT_SHELL[0], lab.ROOT),
                                     ("subagent", lab.CHILD, lab.ROOT)])
        self.assertEqual(self.request("/api/session/active")[1]["data"], {lab.CHILD: {"type": "busy"}})
        self.assertEqual(self.events("session.execution.started")[-1], {"sessionID": lab.CHILD})
        self.assertEqual(self.request(f"/api/session/{lab.CHILD}/interrupt?resume=true", {}), (200, {"interrupted": True}))
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})
        self.assertEqual(self.events("session.execution.interrupted")[-1], {"sessionID": lab.CHILD})
        self.assertNotIn(lab.CHILD, [job[1] for job in running()])
        self.request("/lab/jobs", {"scenario": "none"})
        self.assertEqual(running(), [])
        self.assertEqual(self.request("/lab/state")[1]["jobCancels"], [lab.JOB_SCRIPT, lab.JOB_SCRIPT, child_shell])
        self.select("background-jobs")
        self.assertEqual(self.request("/lab/state")[1]["jobs"], [])

    def test_background_jobs_settle_silently_until_a_reread(self):
        listing = f"/api/experimental/job?sessionID={lab.ROOT}&descendants=true&status=running"
        self.select("background-jobs")
        self.assertEqual(self.request("/lab/jobs", {"settleSilently": lab.JOB_SCRIPT})[0], 400, "Nothing running yet")
        self.request("/lab/jobs", {"scenario": "script"})
        events = len(self.server.fixture.events)
        self.assertEqual(self.request("/lab/jobs", {"settleSilently": lab.JOB_SCRIPT})[1],
                         {"settledSilently": lab.JOB_SCRIPT, "running": []})
        self.assertEqual(len(self.server.fixture.events), events, "No event announces it")
        self.assertEqual(self.request(listing)[1]["data"], [], "Only the list knows")
        self.assertEqual(self.request("/lab/jobs", {"settleSilently": lab.JOB_SCRIPT})[0], 400, "Already settled")

    def test_catch_up_appends_rows_without_events(self):
        self.select("long")
        self.assertEqual(self.request("/lab/catch-up", {"count": 0})[0], 400)
        events = len(self.server.fixture.events)
        self.assertEqual(self.request("/lab/catch-up", {"count": 5})[1], {"added": 5, "last": "msg_lab_catch_up_004"})
        self.assertEqual(len(self.server.fixture.events), events)
        rows = self.request(f"/api/session/{lab.ROOT}/message?limit=5")[1]["data"]
        self.assertEqual(rows[0]["id"], "msg_lab_catch_up_004")
        self.select("intro")
        self.assertEqual(self.request("/lab/catch-up", {"count": 5})[0], 400)

    def test_unknown_controls_and_real_work_are_rejected(self):
        original = self.request("/lab/state")[1]
        self.assertEqual(self.request("/lab/select", {"checkpoint": "typo"})[0], 400)
        self.assertEqual(self.request("/lab/select", {"checkpoint": "complete"}, "https://example.com")[0], 403)
        self.assertEqual(self.request("/lab/select", {"checkpoint": []})[0], 400)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", {"text": "execute something"})[0], 422)
        self.assertEqual(self.request("/lab/state")[1]["generation"], original["generation"])

    def test_playground_streams_settles_and_interrupts(self):
        self.select("playground")
        self.assertEqual(self.request("/lab/play", {"action": "reply-short", "tps": 500, "delayMs": 50})[0], 200)
        self.assertEqual(self.request("/lab/play", {"action": "tool", "tps": 500, "delayMs": 50})[0], 200)
        deadline = time.time() + 5
        while self.request("/lab/state")[1]["playground"]["active"] and time.time() < deadline:
            time.sleep(0.05)
        messages = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
        replies = [m for m in messages if m["id"].startswith("msg_pg_")]
        self.assertEqual(len(replies), 2)
        tool = next(part for m in replies for part in m["content"] if part["type"] == "tool")
        self.assertEqual(tool["state"]["status"], "completed")
        self.assertEqual(self.request("/api/session/active")[1], {"data": {}})

        self.request("/lab/play", {"action": "steering", "delayMs": 2000})
        self.request("/lab/play", {"action": "continuous-start"})
        self.assertIn(lab.ROOT, self.request("/api/session/active")[1]["data"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/interrupt", {}), (200, {"interrupted": True}))
        state = self.request("/lab/state")[1]["playground"]
        self.assertEqual((state["active"], state["continuous"]), (0, False))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1], {"data": []})
        self.assertEqual(self.request("/lab/play", {"action": "nope"})[0], 400)
        self.assertEqual(self.request("/lab/appearance", {"mode": "dark"})[0], 400)
        self.assertEqual(self.request("/lab/play", {"action": "voice-replay"})[0], 400)

    def test_glyph_subagent_settles_launch_then_reports_to_idle_parent(self):
        self.select("playground")
        self.assertEqual(self.request("/lab/play", {"action": "glyph-thinking"})[0], 200)
        fixture = self.server.fixture
        with fixture.condition:
            self.assertTrue(fixture.condition.wait_for(lambda: fixture.pg_child_busy, timeout=2))
        self.assertEqual(self.request("/api/session/active")[1]["data"], {lab.CHILD: {"type": "busy"}})
        history = f"/api/session/{lab.ROOT}/message"
        launch = self.request(history)[1]["data"][0]["content"][0]["state"]
        self.assertEqual(launch["status"], "completed")
        self.assertEqual(launch["metadata"], {"sessionID": lab.CHILD, "status": "running"})
        self.assertEqual(self.request("/lab/play", {"action": "glyph-end"})[0], 200)
        with fixture.condition:
            self.assertTrue(fixture.condition.wait_for(lambda: not fixture.pg_child_busy, timeout=2))
        notice = self.request(history)[1]["data"][0]
        self.assertEqual(notice["type"], "synthetic")
        self.assertEqual(notice["metadata"]["childID"], lab.CHILD)
        self.assertIn("Retries are scheduled in UploadQueue.", notice["text"])
        self.assertEqual(self.request("/api/session/active")[1]["data"], {})

    def test_stop_with_resume_runs_the_steering_messages_and_keeps_the_queue(self):
        self.select("intro")
        self.request("/lab/reply-delay", {"ms": 30000})
        self.request("/lab/queue-tail", {"count": 0, "promotionDelayMs": 0, "holdPromotion": True, "admissionDelayMs": 0})
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_first", "text": "Check the build"})[0], 200)
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_steer", "text": "Use staging", "delivery": "steer"})
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_queued", "text": "Then deploy", "delivery": "queue"})
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/interrupt?resume=true", {}), (200, {"interrupted": True}))
        deadline = time.time() + 5
        while time.time() < deadline:
            messages = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
            resumed = next((m for m in messages if m["id"].startswith("msg_lab_resumed_")), None)
            if resumed and resumed["content"] and not self.request("/api/session/active")[1]["data"]:
                break
            time.sleep(0.05)
        ids = [m["id"] for m in messages]
        stopped = next(m for m in messages if m["id"] == "msg_lab_streamed_reply")
        self.assertEqual(stopped["error"]["type"], "aborted")
        self.assertIn("msg_steer", ids, "The steering message ran in the next run")
        self.assertTrue(any(i.startswith("msg_lab_resumed_") for i in ids))
        self.assertEqual([i["id"] for i in self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]], ["msg_queued"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/interrupt?resume=true", {}), (200, {"interrupted": False}))

    def test_stop_without_resume_leaves_steering_messages_waiting(self):
        self.select("intro")
        self.request("/lab/reply-delay", {"ms": 30000})
        self.request("/lab/queue-tail", {"count": 0, "promotionDelayMs": 0, "holdPromotion": True, "admissionDelayMs": 0})
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_first", "text": "Check the build"})
        self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_steer", "text": "Use staging", "delivery": "steer"})
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/interrupt", {}), (200, {"interrupted": True}))
        time.sleep(0.8)
        self.assertEqual(self.request("/api/session/active")[1], {"data": {}})
        self.assertEqual([i["id"] for i in self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]], ["msg_steer"])

    def test_playground_voice_message_arrives_delivered(self):
        self.select("playground")
        self.assertEqual(self.request("/lab/play", {"action": "voice-delivered", "tps": 500, "delayMs": 50})[0], 200)
        deadline = time.time() + 5
        while time.time() < deadline:
            messages = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
            if any(m["type"] == "assistant" and m["id"].startswith("msg_pg_") for m in messages):
                break
            time.sleep(0.05)
        voice = next(m for m in messages if m["id"].startswith("msg_pg_") and m["type"] == "user")
        self.assertTrue(voice["text"].startswith("Voice delegation."))
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1], {"data": []})

    def test_move_to_background_completes_watcher_and_promotes_steer(self):
        self.select("move-background")
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/prompt", {"id": "msg_steer_1", "text": "Check the snapshot", "delivery": "steer"})[0], 200)
        time.sleep(0.3)
        self.assertEqual([i["id"] for i in self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"]], ["msg_steer_1"])
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/background", {})[1], {"data": {"moved": ["sh_lab_move_watch"]}})
        deadline = time.time() + 3
        while time.time() < deadline:
            messages = self.request(f"/api/session/{lab.ROOT}/message")[1]["data"]
            if any(m["id"] == "msg_lab_move_steer_reply" for m in messages):
                break
            time.sleep(0.05)
        self.assertEqual(self.request(f"/api/session/{lab.ROOT}/inbox")[1]["data"], [])
        self.assertTrue(any(m["id"] == "msg_steer_1" for m in messages))
        self.assertTrue(any(m["id"] == "msg_lab_move_steer_reply" for m in messages))

    def test_workload_sanitizer_preserves_markdown_structure_and_strips_private_content(self):
        sanitizer = record_workload.WorkloadSanitizer(salt="unit-test-salt")
        raw_md = (
            "## SecretPlan for SuperSecretProject 🚀\n\n"
            "- [x] Check `/Users/alice/private/key.pem` and https://internal.corp.local/token?secret=xyz987\n"
            "- [ ] Run `sk-proj-9988776655443322` check ☕\n\n"
            "```swift\n"
            "func computeSecretValue(input: String) -> Int {\n"
            "  return 42\n"
            "}\n"
            "```\n\n"
            "| ColumnAlpha | ColumnBeta |\n"
            "| --- | --- |\n"
            "| PrivateCellOne | PrivateCellTwo |"
        )
        sanitized = sanitizer.sanitize_text(raw_md)
        self.assertEqual(len(sanitized.splitlines()), len(raw_md.splitlines()))
        self.assertEqual(len(sanitized), len(raw_md))
        for forbidden in ("SecretPlan", "SuperSecretProject", "alice", "key.pem", "internal.corp", "xyz987", "sk-proj", "PrivateCell"):
            self.assertNotIn(forbidden.lower(), sanitized.lower())
        # Structure is preserved: heading, task list markers, code fence + swift keyword, table pipes, emojis.
        self.assertTrue(sanitized.startswith("## "))
        self.assertIn("- [x] ", sanitized)
        self.assertIn("- [ ] ", sanitized)
        self.assertIn("```swift\nfunc ", sanitized)
        self.assertIn("| --- | --- |", sanitized)
        self.assertIn("🚀", sanitized)
        self.assertIn("☕", sanitized)

        # ID remapping is deterministic and preserves the 12-hex timestamp prefix.
        raw_sid = "ses_ecbf5e0b9ffeIrOHT5OMg2FT62"
        mapped_sid = sanitizer.map_id(raw_sid, "ses")
        self.assertEqual(mapped_sid, sanitizer.map_id(raw_sid, "ses"))
        self.assertTrue(mapped_sid.startswith("ses_ecbf5e0b9ffe"))
        self.assertNotEqual(mapped_sid, raw_sid)
        self.assertEqual(len(mapped_sid), len(raw_sid))

    def test_workload_replay_serves_families_shells_and_timed_events_at_multiple_speeds(self):
        status, info = self.request("/lab/replay", {"speed": 8.0, "loop": False, "action": "reset"})
        self.assertEqual(status, 200)
        self.assertEqual(info["rootSessionCount"], 3)
        self.assertEqual(info["totalSessionCount"], 5)
        primary = info["primaryRootSessionID"]

        # Root list and family children
        roots = self.request("/api/session?parentID=null&order=desc&limit=50")[1]["data"]
        self.assertEqual(len(roots), 3)
        children = self.request(f"/api/session?parentID={primary}&order=desc&limit=100")[1]["data"]
        self.assertEqual(len(children), 2)
        self.assertTrue(all(c["parentID"] == primary for c in children))

        # Shells and output paging for the primary session's directory
        directory = roots[0]["location"]["directory"]
        qdir = "?location%5Bdirectory%5D=" + directory.replace("/", "%2F")
        shells = self.request("/api/shell" + qdir)[1]["data"]
        self.assertEqual(len(shells), 1)
        out_page = self.request(f"/api/shell/{shells[0]['id']}/output" + qdir + "&cursor=0&limit=1024")[1]["data"]
        self.assertIn("bun run dev", out_page["output"])

        # Start replay at 16x speed and verify streaming deltas and settlement
        status, started = self.request("/lab/replay", {"speed": 16.0, "loop": False, "action": "start"})
        self.assertEqual(status, 200)
        self.assertTrue(started["active"])
        deadline = time.monotonic() + 3.0
        while self.request("/lab/state")[1]["replay"]["active"] and time.monotonic() < deadline:
            time.sleep(0.03)
        final_replay = self.request("/lab/state")[1]["replay"]
        self.assertFalse(final_replay["active"])
        self.assertEqual(final_replay["firedEvents"], final_replay["totalEvents"])
        msgs = self.request(f"/api/session/{primary}/message?order=desc&limit=40")[1]["data"]
        self.assertTrue(any("Streaming replay verification" in json.dumps(m) for m in msgs))

        # Verify validation of speed and loop
        self.assertEqual(self.request("/lab/replay", {"speed": 0.01})[0], 400)
        self.assertEqual(self.request("/lab/replay", {"action": "invalid"})[0], 400)

        # Verify loop=True wraps around and increments loopsCompleted, and stop halts it
        status, loop_info = self.request("/lab/replay", {"speed": 32.0, "loop": True, "action": "start"})
        self.assertEqual(status, 200)
        self.assertTrue(loop_info["loop"])
        deadline = time.monotonic() + 3.0
        while self.request("/lab/state")[1]["replay"]["loopsCompleted"] < 1 and time.monotonic() < deadline:
            time.sleep(0.03)
        self.assertGreaterEqual(self.request("/lab/state")[1]["replay"]["loopsCompleted"], 1)
        status, stopped = self.request("/lab/replay", {"action": "stop"})
        self.assertEqual(status, 200)
        self.assertFalse(stopped["active"])


if __name__ == "__main__":
    unittest.main()
