#!/usr/bin/env python3
"""Loopback-only OpenCode V2 fixture for the real iOS connection/UI flow.

    python3 scripts/approval-fixture.py
    curl -X POST localhost:4105/fixture/reset -d '{"mode":"normal"}'
    curl localhost:4105/fixture/state

No third-party dependencies, credentials, forwarding, or real shell execution.
One fixture per serial test run. See OpenCodeUITests/README.md.
"""

import argparse
import copy
import json
import re
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


ROOT = "ses_approval_root"
CHILD = "ses_approval_child"
FORM = "frm_approval_choices"
PERMISSION = "per_approval_shell"
DIRECTORY = "/fixture/approval-playground"
COMMAND = (
    "xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode "
    "-destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' "
    "-only-testing:OpenCodeUITests/ApprovalFlowTests "
    "-resultBundlePath /fixture/results/native-approval-flow-with-long-resource-name.xcresult"
)
FILES = [f"{DIRECTORY}/OpenCode/Features/Approvals/LongResourceName{i:02d}.swift" for i in range(1, 13)]
# The fixture's failures are 500s, which the app doesn't repeat: it tries a
# read or a reply again on its own after a 503 (OpenCode/Server/NetworkRetry.swift),
# so a 503 would be retried for seconds instead of reaching the screen.
FAILURE_STATUS = 500
LAST_OPTION = "Check 24: long option text wraps without hiding its selection control or description"
# The dock's own scenarios (Kit's dinner and lab examples): the root session
# asks, so its transcript shows the settled row after the reply.
# Always Allow's scope when it's long: several patterns, one far past a line.
LONG_SCOPE = [
    "xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' *",
    f"{DIRECTORY}/OpenCode/Features/Approvals/Generated/Fixtures/Snapshots/VeryLongDirectoryNameThatKeepsGoing/*",
    "git status *",
    "git diff *",
    "swift build *",
    "bun scripts/board.ts *",
    f"{DIRECTORY}/scripts/*",
    f"{DIRECTORY}/TestPlans/*",
]
DOCK_MODES = ("dinner", "dinner-multi", "dinner-text", "dinner-three", "dinner-long", "lab-shell", "lab-edit")
MODES = (
    "normal", "question", "permission", "permission-no-save", "permission-empty", "permission-long-scope",
    "submit-failure", "expired", "initial-fetch-failure", "empty-options",
    "empty-question", "many-options", "malformed-form",
) + DOCK_MODES
SLACK = {"header": "Send in Slack", "multiple": False, "custom": True,
         "question": "I found the right group DM, but Slack refused background typing. May I briefly bring Slack forward to send the ETA and menu notes?",
         "options": [{"label": "Bring Slack forward", "description": "Slack takes focus for a few seconds"},
                     {"label": "Draft it instead", "description": "Leave the message unsent in Slack"}]}
MENU = {"header": "Menu notes", "multiple": True, "custom": True, "question": "Which notes should go with the ETA?",
        "options": [{"label": "Vegetarian count", "description": "3 of 8"}, {"label": "Arrival window"},
                    {"label": "Parking"}, {"label": "Allergies", "description": "Sam: tree nuts"}]}
LONG = {"header": "Sync engine plan", "multiple": False, "custom": True,
        "question": ("Before I write the plan I need to know how conflicts resolve, because it changes the schema. "
                     "Last writer wins is simple and matches the poller today, but two people editing the same note "
                     "offline silently lose an edit. Per-field merge keeps both edits when they touch different fields, "
                     "and needs a version column per field. A full CRDT never loses an edit, but it triples the size "
                     "of every note on disk and needs a migration for 40,000 existing notes. "
                     "Which should the plan assume?"),
        "options": [{"label": "Last writer wins", "description": "Simplest; matches today"},
                    {"label": "Per-field merge", "description": "A version column per field"},
                    {"label": "Full CRDT", "description": "Never loses an edit; larger notes"}]}
ETA = {"header": "ETA", "question": "What ETA should I give? Maps says 7:40 with traffic.", "options": [], "custom": True}
LAB_COMMAND = "rm -rf .lab-output"
EDIT_FILE = "OpenCode/Transcript/TranscriptEntryView.swift"
EDIT_PATCH = (
    f"Index: {EDIT_FILE}\n===================================================================\n"
    f"--- {EDIT_FILE}\n+++ {EDIT_FILE}\n@@ -508,12 +508,6 @@\n"
    "         if index < questions.count - 1 { Divider() }\n       }\n"
    "-      Button(expanded ? \"Hide Raw Input\" : \"Show Raw Input\") {\n"
    "-        disclosure.toggle(\\.tools, id, in: entry.id)\n-      }\n"
    "-      .font(.footnote.weight(.medium)).buttonStyle(.plain).foregroundStyle(.secondary)\n"
    "-      .frame(minHeight: 44).contentShape(.rect)\n"
    "-      if expanded { wrappedCode(call.input.displayText, style: .secondary) }\n     }\n"
)
DECLINED = "The user declined this tool call"
DISMISSED = "The user dismissed this question"


def session(identifier):
    value = {
        "id": identifier, "projectID": "prj_approval", "title": "Approval playground",
        "time": {"updated": 1788602400000}, "location": {"directory": DIRECTORY},
        "model": {"id": "fixture-model", "providerID": "fixture"},
    }
    if identifier == CHILD:
        value.update(title="UI checks", parentID=ROOT, agent="QA")
    return value


def questions(mode):
    dock = {"dinner": [SLACK], "dinner-multi": [MENU], "dinner-text": [ETA], "dinner-three": [SLACK, MENU, ETA], "dinner-long": [LONG]}
    if mode in dock:
        return copy.deepcopy(dock[mode])
    if mode in ("lab-shell", "lab-edit"):
        return []
    if mode == "empty-question":
        return []
    if mode == "empty-options":
        return [{"header": "Details", "question": "What should we verify?", "options": [], "custom": True}]
    if mode == "many-options":
        return [{
            "header": "Coverage", "question": "Which checks should run?", "multiple": True, "custom": False,
            "options": [{
                "label": f"Check {i:02d}" if i < 24 else LAST_OPTION,
                "description": "Verify native interaction, readable text, scrolling, and keyboard behavior on a narrow screen.",
            } for i in range(1, 25)],
        }]
    return [
        {"header": "Interface", "question": "How should we handle approval requests?", "multiple": False,
         "custom": False, "options": [
             {"label": "Use native controls", "description": "A focused sheet with clear choices and safe actions."},
             {"label": "Keep the compact dock", "description": "Keep requests below the conversation."},
         ]},
        {"header": "Verification", "question": "What should we verify?", "options": [], "custom": True},
    ]


def tool_message(state=None, mode="normal"):
    if mode == "lab-edit":
        return {"id": "msg_approval_edit", "type": "assistant", "content": [{
            "type": "tool", "id": "call_approval_edit", "name": "edit",
            "state": {"status": "running", "input": {"path": EDIT_FILE}, "content": [], **(state or {})},
        }]}
    command = LAB_COMMAND if mode == "lab-shell" else COMMAND
    description = "Clear the old lab output" if mode == "lab-shell" else "Run native approval UI checks"
    running = {"status": "running", "input": {"command": command, "description": description},
               "content": [], "metadata": {"files": [{"file": path} for path in FILES]} if mode != "lab-shell" else {}}
    return {"id": "msg_approval_shell", "type": "assistant", "content": [{
        "type": "tool", "id": "call_approval_shell", "name": "shell", "state": {**running, **(state or {})},
    }]}


def question_form(prompts, owner=CHILD):
    # Match packages/core/src/tool/plugin/question.ts:toField, including its
    # unconditional custom=true and optional (not required) fields.
    return {
        "id": FORM, "sessionID": owner, "title": "Questions",
        "metadata": {"kind": "question", "tool": {"messageID": "msg_approval_question", "id": "call_approval_question"}},
        "fields": [{
            "key": f"q{index}", "title": prompt["header"], "description": prompt["question"],
            "type": "multiselect" if prompt.get("multiple") else "string", "custom": True,
            "options": [{"value": option["label"], **option} for option in prompt["options"]],
        } for index, prompt in enumerate(prompts)],
    }


class Fixture:
    def __init__(self):
        self.condition = threading.Condition(threading.RLock())
        self.events = []
        self.sequence = 0
        self.reset("normal", emit_event=False)

    def emit(self, event_type, data=None):
        self.sequence += 1
        if data is None:
            data = {"form": self.form} if event_type == "form.created" else {"sessionID": self.owner}
        self.events.append((self.sequence, {"type": event_type, "data": data}))
        self.events = self.events[-100:]
        self.condition.notify_all()

    def reset(self, mode, emit_event=True):
        if mode not in MODES:
            raise ValueError(f"Unknown mode. Choose one of: {', '.join(MODES)}")
        with self.condition:
            self.mode = mode
            self.posts = []
            self.reads = {}
            self.failures_remaining = 1 if mode == "submit-failure" else 0
            self.owner = ROOT if mode in DOCK_MODES else CHILD
            self.questions = questions(mode)
            self.form = question_form(self.questions, self.owner)
            self.question_state = None
            self.tool_state = None
            self.permission = {
                "id": PERMISSION, "sessionID": self.owner, "action": "shell", "resources": [COMMAND] + FILES,
                "save": ["xcodebuild test *", f"{DIRECTORY}/OpenCode/Features/Approvals/*"],
                "metadata": {"description": "Run native approval UI checks"},
                "source": {"type": "tool", "messageID": "msg_approval_shell", "id": "call_approval_shell"},
            }
            if mode == "lab-shell":
                self.permission.update(resources=[LAB_COMMAND], save=["rm *"], metadata={})
            if mode == "lab-edit":
                self.permission.update(
                    action="edit", resources=[EDIT_FILE], save=["*"],
                    metadata={"files": [{"file": EDIT_FILE, "patch": EDIT_PATCH, "additions": 0, "deletions": 6, "status": "modified"}]},
                    source={"type": "tool", "messageID": "msg_approval_edit", "id": "call_approval_edit"})
            self.has_question = mode not in ("permission", "permission-no-save", "permission-empty", "permission-long-scope", "expired", "lab-shell", "lab-edit")
            self.has_permission = mode in ("normal", "permission", "permission-no-save", "permission-empty", "permission-long-scope", "malformed-form", "lab-shell", "lab-edit")
            if mode == "permission-no-save":
                self.permission.pop("save")
            if mode == "permission-long-scope":
                self.permission["save"] = list(LONG_SCOPE)
            if mode == "permission-empty":
                self.permission.update(resources=[], save=[])
                self.permission.pop("source")
                self.permission.pop("metadata")
            if emit_event:
                self.emit("form.replied" if mode == "expired" else "form.created")
            return self.snapshot()

    def snapshot(self):
        with self.condition:
            return copy.deepcopy({
                "mode": self.mode, "rootSessionID": ROOT, "childSessionID": CHILD,
                "pendingFormIDs": [FORM] if self.has_question else [],
                "pendingPermissionIDs": [PERMISSION] if self.has_permission else [],
                "posts": self.posts, "reads": self.reads, "failuresRemaining": self.failures_remaining,
            })

    def get(self, path, query):
        with self.condition:
            self.reads[path] = self.reads.get(path, 0) + 1
            if path == "/fixture/state":
                return 200, self.snapshot()
            if path == "/api/info":
                return 200, {"version": "approval-fixture", "pid": 4105}
            if path == "/api/project":
                return 200, [{"id": "prj_approval", "canonical": DIRECTORY, "name": "Approval playground"}]
            if path == "/api/session":
                parent = query.get("parentID", [None])[0]
                ids = [ROOT] if parent == "null" else [CHILD] if parent == ROOT else [] if parent else [ROOT, CHILD]
                return 200, {"data": [session(identifier) for identifier in ids]}
            if path == "/api/session/active":
                return 200, {"data": {}}
            if path in ("/api/model", "/api/model/default"):
                model = {"modelID": "fixture-model", "providerID": "fixture", "name": "Fixture model", "enabled": True, "status": "active"}
                return 200, {"data": [model] if path == "/api/model" else model}
            if path in ("/api/permission/request", "/api/form"):
                if query.get("location[directory]") != [DIRECTORY]:
                    return 400, {"error": "Expected location[directory]"}
                if self.mode == "initial-fetch-failure":
                    return FAILURE_STATUS, {"error": "Fixture: pending-request fetch unavailable until reset"}
                if path == "/api/form":
                    values = [self.form] if self.has_question else []
                    return 200, {"data": {"malformed": True} if self.mode == "malformed-form" else copy.deepcopy(values)}
                values = [self.permission] if self.has_permission else []
                return 200, {"data": copy.deepcopy(values)}
            match = re.fullmatch(r"/api/session/([^/]+)(?:/(.*))?", path)
            if match and match[1] in (ROOT, CHILD):
                identifier, suffix = match.groups()
                if suffix is None:
                    return 200, {"data": session(identifier)}
                if suffix == "inbox":
                    return 200, {"data": []}
                if suffix in ("message/msg_approval_shell", "message/msg_approval_edit") and identifier == self.owner:
                    return 200, {"data": tool_message(self.tool_state, self.mode)}
                if suffix == "message":
                    if identifier == ROOT and self.owner == ROOT:
                        return 200, {"data": self.dock_messages()}
                    if identifier == ROOT:
                        messages = [
                            {"id": "msg_root_assistant", "type": "assistant", "content": [{"type": "text", "text": "QA is checking the native approval flow. Review the requests from UI checks when you are ready."}]},
                            {"id": "msg_root_user", "type": "user", "text": "Make questions and permissions clear and comfortable to use on iPhone."},
                        ]
                    else:
                        messages = [self.question_message(), tool_message(self.tool_state)]
                    return 200, {"data": messages}
            return 404, {"error": f"Fixture route not implemented: {path}"}

    def question_message(self):
        state = self.question_state or {"status": "running" if self.has_question else "completed"}
        return {"id": "msg_approval_question", "type": "assistant", "content": [{
            "type": "tool", "id": "call_approval_question", "name": "question",
            "state": {"input": {"questions": self.questions}, "content": [], **state},
        }]}

    def dock_messages(self):
        """Newest first, like the server: the asking tool, then the turn."""
        if self.mode in ("lab-shell", "lab-edit"):
            user = "Clear the old lab output and rerun the screenshots." if self.mode == "lab-shell" else "Drop Show Raw Input from the question card."
            text = "The old captures would mix with the new run, so I’ll clear them first." if self.mode == "lab-shell" else "It’s the card’s only use of the disclosure state, so that goes too."
            asking = tool_message(self.tool_state, self.mode)
        elif self.mode == "dinner-long":
            user = "Plan the move from polling to push-based sync."
            text = "I’ve mapped the poller and the three places that depend on its timing."
            asking = self.question_message()
        else:
            user = "Tell the dinner group I’m 10 minutes out and send the menu notes."
            text = "I found the right group DM for Friday’s dinner."
            asking = self.question_message()
        return [asking,
                {"id": "msg_root_assistant", "type": "assistant", "content": [{"type": "text", "text": text}]},
                {"id": "msg_root_user", "type": "user", "text": user}]

    def settle(self, kind, action, body, message):
        """Settles the asking tool the way the server does, then says so live."""
        if kind == "form":
            message_id, call_id = "msg_approval_question", "call_approval_question"
            if action == "reply":
                answer = body["answer"]
                answers = []
                for index in range(len(self.questions)):
                    value = answer.get(f"q{index}")
                    answers.append(value if isinstance(value, list) else [] if value is None else [value])
                self.question_state = {"status": "completed", "metadata": {"answers": answers}}
            else:
                error = {"type": "tool.execution", "message": message} if message else {"type": "aborted", "message": DISMISSED}
                self.question_state = {"status": "error", "error": error}
            state = self.question_state
        else:
            message_id, call_id = ("msg_approval_edit", "call_approval_edit") if self.mode == "lab-edit" else ("msg_approval_shell", "call_approval_shell")
            if body["decision"] == "reject":
                error = {"type": "permission.rejected", "message": message} if message else {"type": "aborted", "message": DECLINED}
                self.tool_state = {"status": "error", "error": error}
            else:
                self.tool_state = {"status": "completed", "content": [{"type": "text", "text": "Done"}]}
            state = self.tool_state
        event = "session.tool.failed" if state["status"] == "error" else "session.tool.success"
        self.emit(event, {"sessionID": self.owner, "assistantMessageID": message_id, "id": call_id,
                          "metadata": state.get("metadata", {}), "content": state.get("content", []),
                          **({"error": state["error"]} if "error" in state else {})})

    def reply(self, method, path, body, query=None):
        with self.condition:
            message = (query or {}).get("message", [None])[0]
            match = re.fullmatch(r"/api/session/([^/]+)/(form|permission)/([^/]+)(?:/(reply))?", path)
            # Current V2 cancels a form with a bodiless DELETE of the form itself.
            if not match or (method == "DELETE") != (match[4] is None) or method == "DELETE" and match[2] != "form":
                return 404, {"error": "Fixture does not accept this mutation"}
            owner, kind, request_id, action = match.groups()
            action = action or "cancel"
            live = self.has_permission if kind == "permission" else self.has_question
            expected_id = {"form": FORM, "permission": PERMISSION}[kind]
            status = 204
            if owner != self.owner or request_id != expected_id or not live:
                status = 404
            elif kind == "form" and action == "reply":
                answer = body.get("answer") if isinstance(body, dict) else None
                fields = {field["key"]: field for field in self.form["fields"]}
                if (not isinstance(answer, dict) or set(body) != {"answer"} or not set(answer) <= set(fields)
                        or not all(isinstance(value, list) and all(isinstance(item, str) for item in value)
                                   if fields[key]["type"] == "multiselect" else isinstance(value, str)
                                   for key, value in answer.items())):
                    status = 422
            elif kind == "form" and (action != "cancel" or body is not None):
                status = 422
            elif kind == "permission" and (action != "reply" or not isinstance(body, dict)
                    or set(body) - {"message"} != {"decision"} or body["decision"] not in ("once", "always", "reject")
                    or not isinstance(body.get("message", ""), str)
                    or body["decision"] == "always" and not self.permission.get("save")):
                status = 422
            if kind == "permission" and isinstance(body, dict):
                message = body.get("message")
            if status == 204 and self.failures_remaining:
                self.failures_remaining -= 1
                status = FAILURE_STATUS
            self.posts.append({"index": len(self.posts) + 1, "method": method, "path": path, "sessionID": owner,
                               "requestID": request_id, "kind": kind, "action": action, "message": message,
                               "payload": body, "status": status, "accepted": status == 204})
            if status == 204:
                if kind != "permission":
                    self.has_question = False
                else:
                    self.has_permission = False
                suffix = {"cancel": "cancelled", "reply": "replied"}[action]
                self.emit(f"{kind}.{suffix}")
                self.settle(kind, action, body, message)
            return status, None if status == 204 else {"error": "Fixture reply rejected", "status": status}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass  # Never log headers or credential values; inspect /fixture/state.

    def respond(self, status, payload):
        body = b"" if status == 204 else json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/api/event":
            return self.event_stream()
        self.respond(*self.server.fixture.get(url.path, parse_qs(url.query)))

    def do_DELETE(self):
        url = urlsplit(self.path)
        self.respond(*self.server.fixture.reply("DELETE", url.path, None, parse_qs(url.query)))

    def do_POST(self):
        path = urlsplit(self.path).path
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > 65536:
                self.close_connection = True
                return self.respond(413, {"error": "Fixture request too large"})
            body = json.loads(self.rfile.read(length)) if length else None
            if path == "/fixture/reset":
                if not isinstance(body, dict):
                    raise ValueError("Expected a JSON object with mode")
                return self.respond(200, self.server.fixture.reset(body.get("mode", "normal"), body.get("emitEvent", True)))
            self.respond(*self.server.fixture.reply("POST", path, body))
        except (ValueError, UnicodeDecodeError) as error:
            self.respond(400, {"error": str(error)})

    def event_stream(self):
        fixture = self.server.fixture
        with fixture.condition:
            cursor = fixture.sequence
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            self.wfile.write(b'data: {"type":"server.connected"}\n\n')
            self.wfile.flush()
            while True:
                with fixture.condition:
                    fixture.condition.wait_for(lambda: fixture.sequence > cursor, timeout=5)
                    events = [(sequence, event) for sequence, event in fixture.events if sequence > cursor]
                    cursor = fixture.sequence
                for _, event in events:
                    self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
                if not events:
                    self.wfile.write(b": heartbeat\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


def server(port):
    instance = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    instance.daemon_threads = True
    instance.fixture = Fixture()
    return instance


class FixtureContractTests(unittest.TestCase):
    """Run with --self-test; exercises the actual HTTP handler on an ephemeral port."""

    def setUp(self):
        self.server = server(0)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path, payload=None, post=False, method=None):
        request = urllib.request.Request(self.base + path, method=method or ("POST" if post else "GET"),
                                         data=json.dumps(payload).encode() if payload is not None else None)
        try:
            response = urllib.request.urlopen(request, timeout=3)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response) if response.status != 204 else None

    def test_family_and_contract_envelopes(self):
        self.assertEqual(self.request("/api/info")[1]["version"], "approval-fixture")
        self.assertIsInstance(self.request("/api/project")[1], list)
        self.assertEqual(self.request("/api/session?parentID=null")[1]["data"][0]["id"], ROOT)
        child = self.request(f"/api/session?parentID={ROOT}")[1]["data"][0]
        self.assertEqual((child["id"], child["agent"]), (CHILD, "QA"))
        self.assertEqual(self.request(f"/api/session?parentID={CHILD}")[1], {"data": []})
        form = self.request("/api/form?location%5Bdirectory%5D=" + DIRECTORY)[1]["data"][0]
        self.assertEqual(form["metadata"]["kind"], "question")
        self.assertEqual([field["key"] for field in form["fields"]], ["q0", "q1"])
        self.assertEqual(self.request("/api/question/request")[0], 404)
        self.assertEqual(self.request("/api/permission/request")[0], 400)
        self.assertEqual(self.request(f"/api/session/{CHILD}/message/msg_approval_shell")[1]["data"], tool_message())
        self.assertEqual(self.request(f"/api/session/{CHILD}/inbox")[1], {"data": []})
        for removed in ("/api/health", "/api/form/request?location%5Bdirectory%5D=" + DIRECTORY, f"/api/session/{CHILD}/pending"):
            self.assertEqual(self.request(removed)[0], 404)

    def test_retry_preserves_request_and_records_exact_owner_and_answers(self):
        self.request("/fixture/reset", {"mode": "submit-failure"}, True)
        payload = {"answer": {"q0": "Use native controls", "q1": "Keyboard and scrolling"}}
        path = f"/api/session/{CHILD}/form/{FORM}/reply"
        self.assertEqual(self.request(path, payload, True)[0], FAILURE_STATUS)
        self.assertEqual(self.request("/fixture/state")[1]["pendingFormIDs"], [FORM])
        self.assertEqual(self.request(path, payload, True)[0], 204)
        state = self.request("/fixture/state")[1]
        self.assertEqual([post["status"] for post in state["posts"]], [FAILURE_STATUS, 204])
        self.assertEqual(state["posts"][1]["payload"], payload)
        self.assertEqual(state["posts"][1]["sessionID"], CHILD)
        self.assertEqual(state["pendingFormIDs"], [])
        self.assertEqual(self.request(path, payload, True)[0], 404)

    def test_wrong_owner_and_unsaveable_permission_are_rejected(self):
        self.request("/fixture/reset", {"mode": "permission-no-save"}, True)
        self.assertEqual(self.request(f"/api/session/{ROOT}/permission/{PERMISSION}/reply", {"decision": "once"}, True)[0], 404)
        path = f"/api/session/{CHILD}/permission/{PERMISSION}/reply"
        self.assertEqual(self.request(path, {"reply": "once"}, True)[0], 422)
        self.assertEqual(self.request(path, {"decision": "always"}, True)[0], 422)
        self.assertEqual(self.request(path, {"decision": "once"}, True)[0], 204)

    def test_edge_modes_and_expiration(self):
        for mode in MODES:
            self.assertEqual(self.request("/fixture/reset", {"mode": mode}, True)[0], 200)
        self.request("/fixture/reset", {"mode": "initial-fetch-failure"}, True)
        route = "/api/form?location%5Bdirectory%5D=" + DIRECTORY
        self.assertEqual(self.request(route)[0], FAILURE_STATUS)
        self.request("/fixture/reset", {"mode": "empty-question"}, True)
        self.assertEqual(self.request(route)[1]["data"][0]["fields"], [])
        self.assertEqual(self.request(f"/api/session/{CHILD}/form/{FORM}/cancel", post=True)[0], 404)
        self.assertEqual(self.request(f"/api/session/{CHILD}/form/{FORM}", method="DELETE")[0], 204)
        self.assertEqual(self.request(f"/api/session/{CHILD}/form/{FORM}", method="DELETE")[0], 404)
        cancel = self.request("/fixture/state")[1]["posts"][0]
        self.assertEqual((cancel["method"], cancel["action"], cancel["status"]), ("DELETE", "cancel", 204))
        self.request("/fixture/reset", {"mode": "expired"}, True)
        self.assertEqual(self.request(route)[1], {"data": []})
        self.assertEqual(self.request("/fixture/reset", {"mode": "typo"}, True)[0], 400)

    def test_dock_modes_settle_their_tool_with_the_reason(self):
        self.request("/fixture/reset", {"mode": "lab-shell"}, True)
        path = f"/api/session/{ROOT}/permission/{PERMISSION}/reply"
        self.assertEqual(self.request(path, {"decision": "reject", "message": "Use run-2"}, True)[0], 204)
        state = self.request("/fixture/state")[1]
        self.assertEqual(state["posts"][0]["message"], "Use run-2")
        shell = self.request(f"/api/session/{ROOT}/message")[1]["data"][0]["content"][0]
        self.assertEqual(shell["state"]["error"], {"type": "permission.rejected", "message": "Use run-2"})
        self.request("/fixture/reset", {"mode": "dinner"}, True)
        form = self.request("/api/form?location%5Bdirectory%5D=" + DIRECTORY)[1]["data"][0]
        self.assertEqual(form["sessionID"], ROOT)
        reply = f"/api/session/{ROOT}/form/{FORM}/reply"
        self.assertEqual(self.request(reply, {"answer": {"q0": "Bring Slack forward"}}, True)[0], 204)
        question = self.request(f"/api/session/{ROOT}/message")[1]["data"][0]["content"][0]
        self.assertEqual(question["state"]["metadata"], {"answers": [["Bring Slack forward"]]})
        self.request("/fixture/reset", {"mode": "dinner"}, True)
        self.assertEqual(self.request(f"/api/session/{ROOT}/form/{FORM}?message=Draft%20it", method="DELETE")[0], 204)
        self.assertEqual(self.request("/fixture/state")[1]["posts"][0]["message"], "Draft it")
        self.request("/fixture/reset", {"mode": "lab-edit"}, True)
        permission = self.request("/api/permission/request?location%5Bdirectory%5D=" + DIRECTORY)[1]["data"][0]
        self.assertIn("-      Button(expanded", permission["metadata"]["files"][0]["patch"])

    def test_modern_payload_is_singular_answer(self):
        path = f"/api/session/{CHILD}/form/{FORM}/reply"
        self.assertEqual(self.request(path, {"answers": [["Wrong envelope"]]}, True)[0], 422)
        self.assertEqual(self.request(path, {"answer": {"q0": ["Wrong field type"]}}, True)[0], 422)
        self.assertEqual(self.request(path, {"answer": {"q9": "Unknown field"}}, True)[0], 422)

    def test_sse_reports_connection_and_server_expiration(self):
        with urllib.request.urlopen(self.base + "/api/event", timeout=3) as response:
            self.assertEqual(response.headers["Content-Type"], "text/event-stream")
            self.assertEqual(json.loads(response.readline().decode()[6:])["type"], "server.connected")
            self.assertEqual(response.readline(), b"\n")
            self.request("/fixture/reset", {"mode": "expired"}, True)
            event = json.loads(response.readline().decode()[6:])
            self.assertEqual(event, {"type": "form.replied", "data": {"sessionID": CHILD}})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=4105)
    parser.add_argument("--mode", choices=MODES, default="normal")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        unittest.main(argv=[__file__])
    else:
        httpd = server(args.port)
        httpd.fixture.reset(args.mode, emit_event=False)
        print(f"Approval fixture: http://127.0.0.1:{httpd.server_port} ({args.mode})", flush=True)
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            httpd.server_close()
