#!/usr/bin/env python3
"""Export the native lab's exact fixture payloads without changing the live lab."""
import importlib.util
import json
from pathlib import Path

root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("session_lab", root / "scripts/session-lab.py")
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
fixture = lab.Fixture()
states = []
for key, title, description in lab.STEPS:
    fixture.select(key)
    def get(path, query=None):
        status, payload = fixture.get(path, query or {})
        assert status == 200, (path, status)
        return payload
    query = {"location[directory]": [lab.approvals.DIRECTORY]}
    def messages(identifier):
        rows = []
        page_query = {"order": ["desc"], "limit": ["200"]}
        while True:
            page = get(f"/api/session/{identifier}/message", page_query)
            rows.extend(page["data"])
            cursor = page.get("cursor", {}).get("next")
            if not cursor:
                return list(reversed(rows))
            page_query = {"cursor": [cursor], "limit": ["200"]}
    states.append({
        "id": key, "title": title, "description": description,
        "directory": lab.approvals.DIRECTORY,
        "sessions": get("/api/session")["data"],
        "project": get("/api/project")[0],
        "messages": {identifier: messages(identifier)
                     for identifier in [lab.ROOT, lab.CHILD]},
        "permissions": get("/api/permission/request", query)["data"],
        "forms": get("/api/form", query)["data"],
        "active": get("/api/session/active")["data"],
    })
print(json.dumps(states))
