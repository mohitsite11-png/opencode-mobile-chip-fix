#!/usr/bin/env python3
"""Replay session rendering in the real iOS app. Standard library, loopback only."""
import argparse
import base64
import copy
import datetime
import importlib.util
import json
import mimetypes
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib
import long_titles_fixture
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit
from urllib.request import Request, urlopen

# Reuse the approval fixture's wire contract, request validation, and SSE transport.
spec = importlib.util.spec_from_file_location("approvals", Path(__file__).with_name("approval-fixture.py"))
approvals = importlib.util.module_from_spec(spec)
spec.loader.exec_module(approvals)
ROOT, CHILD = approvals.ROOT, approvals.CHILD
# The background-work checkpoint's further subagents, beside CHILD.
BACKGROUND_CHILDREN = [
    ("ses_lab_bg_drawer", "Audit the drawer gestures"),
    ("ses_lab_bg_scroll", "Profile transcript scrolling"),
    ("ses_lab_bg_type", "Check Dynamic Type layouts"),
    ("ses_lab_bg_paging", "Review shell output paging"),
    ("ses_lab_bg_voice", "Trace the call transcript glide"),
    ("ses_lab_bg_6", "Verify Metal blur kernel"),
    ("ses_lab_bg_7", "Measure reel spring curves"),
    ("ses_lab_bg_8", "Check locale grouping commas"),
    ("ses_lab_bg_9", "Test Reduce Motion fallback"),
    ("ses_lab_bg_10", "Verify VoiceOver labels"),
    ("ses_lab_bg_11", "Audit capsule width transitions"),
]
# The background-work checkpoint's own shells for `/lab/background-work {counts}`, in order.
COUNT_SHELLS = [
    ("sh_lab_dev", "bun dev --port 3000"),
    ("sh_lab_watch", "bun test --watch"),
    ("sh_lab_lint", "bun run lint --watch"),
    ("sh_lab_story", "bun run storybook"),
    ("sh_lab_5", "bun run typecheck --watch"),
    ("sh_lab_6", "bun run build --watch"),
    ("sh_lab_7", "cargo check --workspace"),
    ("sh_lab_8", "pytest -q"),
    ("sh_lab_9", "swift test --parallel"),
    ("sh_lab_10", "bun scripts/tune-server.ts"),
    ("sh_lab_11", "python3 scripts/session-lab.py serve"),
    ("sh_lab_12", "git status --short"),
    ("sh_lab_13", "bun run format --check"),
    ("sh_lab_14", "xcodegen generate"),
    ("sh_lab_15", "xcrun simctl list devices"),
    ("sh_lab_16", "hivemind status"),
]
# The background-jobs checkpoint's jobs (`experimental.job.*`), per `/lab/jobs` scenario.
JOB_SCRIPT = "cm_lab_build"
JOB_ROOT_SHELL = ("sh_lab_job_dev", "bun dev --port 3000")
JOB_CHILD_SHELL = ("sh_lab_job_child", "bun run test:ui --watch")
JOB_SCRIPT_CODE = 'const build = await tools.shell({ command: "bun run build --release" })\nreturn build.exitCode'
# What each scenario runs: the script, the subagent's run (and its job), and which shells.
JOB_SCENARIOS = {
    "none": {"script": False, "subagent": False, "shells": ()},
    "script": {"script": True, "subagent": False, "shells": ()},
    "subagent-shell": {"script": False, "subagent": False, "shells": (JOB_CHILD_SHELL,)},
    "all": {"script": True, "subagent": True, "shells": (JOB_ROOT_SHELL,)},
}
FORK = "ses_lab_fork"
# The session-links checkpoint: sessions a reply names by their generated IDs
# (two roots and a subagent of another family), served by GET /api/session/<id>,
# and an ID no session has (404).
LINKED_SESSIONS = {
    "ses_ea0cb2871ffeNzq62aRonBKB2l": ("HOME", None),
    "ses_e9ff44bffffe07ia9B2fLdhYb2": ("OPENCODE", None),
    "ses_f1c0de5a7b3eQx81LmPa9TzK4w": ("Audit link chips", "ses_e9ff44bffffe07ia9B2fLdhYb2"),
}
LINKED_UNKNOWN = "ses_0000000000aaZzYyXxWwVvUuTt"
# Root sessions with generated IDs that `@` offers in the composer, once a test
# turns them on (`POST /lab/mentions`): the Home snapshot asks `GET /api/session`
# exactly as the mention search does, so otherwise the drawer would list them
# too. (id, title, project directory, minutes ago)
MENTION_SESSIONS = [
    ("ses_lab0mention0drawer0polish0", "Drawer polish pass", None, 4),
    ("ses_lab0mention0voice0retries0", "Voice call retries", "/fixture/home/code/harbor-api", 26),
    ("ses_lab0mention0sync0markers00", "Lab sync markers", "/fixture/home/code/tidepool-web", 95),
]
SESSION_LINKS_REPLY = f"""Two sessions touch this: `ses_ea0cb2871ffeNzq62aRonBKB2l` set up the home screen, and ses_e9ff44bffffe07ia9B2fLdhYb2 owns the client.

- Its subagent `ses_f1c0de5a7b3eQx81LmPa9TzK4w` audited the chips.
- `{LINKED_UNKNOWN}` is from another server.

This paragraph below stays put as the titles arrive."""
LAB_ICON_OPENCODE = (
    "data:image/svg+xml;utf8,"
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 512 512'>"
    "<rect width='512' height='512' fill='#131010'/>"
    "<path d='M320 224V352H192V224H320Z' fill='#5A5858'/>"
    "<path fill-rule='evenodd' clip-rule='evenodd' d='M384 416H128V96H384V416ZM320 160H192V352H320V160Z' fill='white'/>"
    "</svg>"
)
LAB_ICON_KNOBS = (
    "data:image/svg+xml;utf8,"
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'>"
    "<rect width='32' height='32' rx='8' fill='#111111'/>"
    "<rect x='7' y='10' width='18' height='3' rx='1.5' fill='#ffffff' opacity='0.4'/>"
    "<rect x='7' y='19' width='18' height='3' rx='1.5' fill='#ffffff' opacity='0.4'/>"
    "<circle cx='19' cy='11.5' r='3.5' fill='#ffffff'/>"
    "<circle cx='12' cy='20.5' r='3.5' fill='#ffffff'/>"
    "</svg>"
)
LAB_ICON_ORBIT_SVG = (
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'>"
    "<rect width='64' height='64' fill='#141824'/>"
    "<circle cx='32' cy='32' r='18' fill='none' stroke='#4da3ff' stroke-width='4' opacity='0.55'/>"
    "<circle cx='32' cy='32' r='7' fill='#ffffff'/>"
    "<circle cx='46' cy='20' r='4' fill='#4da3ff'/>"
    "</svg>"
)
# Real opencode-ios layer, wrapped exactly as V2 core's Icon Composer discovery.
LAB_ICON_IOS_LAYER = (Path(__file__).resolve().parent.parent / "AppIcon.icon/Assets/logo.svg").read_bytes()
LAB_ICON_IOS = "data:image/svg+xml;base64," + base64.b64encode((
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">'
    '<rect width="128" height="128" rx="28" fill="color(display-p3 0.075 0.063 0.063 / 1)"/>'
    '<image width="128" height="128" href="data:image/svg+xml;base64,'
    + base64.b64encode(LAB_ICON_IOS_LAYER).decode() + '"/></svg>'
).encode()).decode()
# A new session's recent projects (fictional) after the lab's own, and the
# folders `GET /api/fs/list` browses: the server's default folder is LAB_HOME.
LAB_PROJECTS = [
    {"id": "prj_lab_harbor", "canonical": "/fixture/home/code/harbor-api", "name": "harbor-api",
     "icon": {"url": LAB_ICON_IOS}},
    {"id": "prj_lab_tidepool", "canonical": "/fixture/home/code/tidepool-web", "name": "tidepool-web",
     "icon": {"url": LAB_ICON_KNOBS}},
    {"id": "prj_lab_notes", "canonical": "/fixture/home/notes/field-notes", "name": "field-notes"},
    {"id": "prj_lab_orbit", "canonical": "/fixture/home/code/orbit-cli", "name": "orbit-cli",
     "icon": {"url": "data:image/svg+xml;base64," + base64.b64encode(LAB_ICON_ORBIT_SVG.encode()).decode()}},
    {"id": "prj_lab_pantry", "canonical": "/fixture/home/side/pantry", "name": "pantry"},
]
LAB_HOME = "/fixture/home"
LAB_FOLDERS = {
    "/": ["fixture/"],
    "/fixture": ["home/"],
    "/fixture/home": ["code/", "notes/", "side/", ".config/", "todo.md"],
    "/fixture/home/.config": [],
    "/fixture/home/code": ["harbor-api/", "lantern-ios/", "orbit-cli/", "tidepool-web/"],
    "/fixture/home/code/harbor-api": ["src/", "package.json"],
    "/fixture/home/code/harbor-api/src": [],
    "/fixture/home/code/lantern-ios": ["Sources/", "Tests/", "Package.swift"],
    "/fixture/home/code/lantern-ios/Sources": [],
    "/fixture/home/code/lantern-ios/Tests": [],
    "/fixture/home/code/orbit-cli": [],
    "/fixture/home/code/tidepool-web": [],
    "/fixture/home/notes": ["field-notes/"],
    "/fixture/home/notes/field-notes": [],
    "/fixture/home/side": ["pantry/"],
    "/fixture/home/side/pantry": [],
}
LAB_SKILLS = [
    {"id": "kit-motion", "name": "kit-motion", "description": "Continuity, spring palette & tunables"},
    {"id": "puckett", "name": "puckett", "description": "Interface Craft alignment & edges"},
    {"id": "effect", "name": "effect", "description": "Effect v4 services, layers & schemas"},
    {"id": "solidjs", "name": "solidjs", "description": "SolidJS signals, stores & routing"},
    {"id": "fieldwork-prove", "name": "fieldwork-prove", "description": "Scoped repeatable proof loops"},
    {"id": "problems-board", "name": "problems-board", "description": "Operate the OpenCode team board"},
]
LAB_MCP = [
    {"name": "github", "status": {"status": "connected"}},
    {"name": "linear", "status": {"status": "needs_auth", "error": "Sign in to Linear to use its tools"}, "integrationID": "linear"},
    {"name": "sentry", "status": {"status": "failed", "error": "Connection closed: npx exited with code 1\nnpm ERR! code E404\nnpm ERR! 404 Not Found - GET https://registry.npmjs.org/@sentry%2fmcp-server - Not found"}},
    {"name": "figma", "status": {"status": "connected"}},
    {"name": "browser-control", "status": {"status": "connected"}},
    {"name": "playwright", "status": {"status": "disabled"}},
]
LAB_INTEGRATIONS = [
    {"id": "opencode", "name": "OpenCode Console", "methods": [{"id": "device", "type": "oauth", "label": "OpenCode Console account"}], "connections": [{"type": "credential", "id": "cred_lab_1", "label": "Anomaly", "method": "oauth"}]},
    {"id": "openai", "name": "OpenAI", "methods": [{"id": "chatgpt", "type": "oauth", "label": "Sign in with ChatGPT"}], "connections": [{"type": "credential", "id": "cred_lab_2", "label": "default", "method": "oauth"}]},
    {"id": "github-copilot", "name": "GitHub Copilot", "methods": [], "connections": [{"type": "credential", "id": "cred_lab_3", "label": "default", "method": "oauth"}]},
    {"id": "anthropic", "name": "Anthropic", "methods": [], "connections": [{"type": "env", "name": "ANTHROPIC_API_KEY"}]},
    {"id": "linear", "name": "Linear", "methods": [{"id": "oauth", "type": "oauth", "label": "Sign in with Linear"}], "connections": []},
]
# Seconds an MCP connect takes in the lab, so Connecting… shows.
LAB_MCP_CONNECT_DELAY = 1.4
LAB_AGENTS = [
    {"name": "explore", "description": "Fast codebase exploration", "mode": "subagent", "hidden": False},
    {"name": "general", "description": "Multi-step subagent work", "mode": "subagent", "hidden": False},
    {"name": "build", "description": "Primary build agent", "mode": "primary", "hidden": False},
    {"name": "plan", "description": "Primary planning agent", "mode": "primary", "hidden": False},
    # Agent Selection (OC-511): a custom primary agent, and a hidden one it never lists.
    {"id": "docs-writer", "name": "Docs Writer", "description": "Writes and tidies documentation. Custom agent", "mode": "primary", "hidden": False},
    {"name": "title", "description": "Names sessions", "mode": "primary", "hidden": True},
]
LAB_COMMANDS = [
    {"name": "review", "description": "Review uncommitted or branch changes"},
    {"name": "compact", "description": "Summarize earlier turns in this session"},
    {"name": "clear", "description": "Start a fresh session in this folder"},
    {"name": "undo", "description": "Revert the last assistant turn"},
    {"name": "share", "description": "Create a shareable session link"},
    {"name": "init", "description": "Generate or update AGENTS.md"},
]
LAB_AUTOCOMPLETE_FILES = [
    "OpenCode/Views/Composer/ComposerView.swift",
    "OpenCode/Views/Composer/ComposerAutocomplete.swift",
    "OpenCode/Views/Session/SessionView.swift",
    "OpenCode/Features/Session/SessionFeature.swift",
    "OpenCode/Design/GlassSurface.swift",
    "OpenCode/Design/TuningStore.swift",
    "OpenCode/Client/OpenCodeClient.swift",
    "docs/composer.md",
]
# `/lab/other-session`: other root sessions, for In-App Notices.
OTHER_UPLOAD, OTHER_LOGIN = "ses_lab_other_upload", "ses_lab_other_login"
OTHER_SESSIONS = ((OTHER_UPLOAD, "Upload tests"), (OTHER_LOGIN, "Fix login flow"))
# `/lab/other-session {"action":"archived"}`: archived roots for the Inbox
# Sidebar's Archived page, newest first, a day apart.
ARCHIVED_TITLES = ["Onboarding copy pass", "Retry budget audit", "Widget timeline fix", "Old pairing flow",
                   "Release notes draft", "Spotlight indexing", "Share sheet sizes", "Dark mode contrast"]
CONTEXT_WINDOW = 400_000
LAB_MODEL = {"id": "fixture-model", "providerID": "fixture"}
# The catalog the model picker offers: the session's model and a second one,
# both with thinking levels, so a test can switch either between sends.
LAB_MODELS = [
    {"modelID": "fixture-model", "providerID": "fixture", "name": "Fixture model", "enabled": True, "status": "active",
     "variants": [{"id": "low"}, {"id": "high"}]},
    {"modelID": "fixture-pro", "providerID": "fixture", "name": "Fixture Pro", "enabled": True, "status": "active",
     "variants": [{"id": "low"}, {"id": "high"}, {"id": "max"}]},
]


def picker_model(model_id, provider, name, variants=(), catalog_id=None):
    return {"id": catalog_id or model_id, "modelID": model_id, "providerID": provider, "name": name,
            "enabled": True, "status": "active", "variants": [{"id": v} for v in variants],
            "capabilities": {"tools": True, "input": ["text", "image"], "output": ["text"]},
            "limit": {"context": CONTEXT_WINDOW, "output": 32_000}}


# `/lab/models {catalog: "picker"}`: a fictional catalog for the model picker.
# Cirrus 4 and Basalt Pro come from several providers; Quill Coder Fast shares
# Quill Coder's API model ID (only its catalog key differs); Halcyon and
# Meridian have no icon, so they show the placeholder.
EFFORT = ("low", "medium", "high", "max")
PICKER_MODELS = [
    picker_model("cirrus-4", "opencode", "Cirrus 4", EFFORT),
    picker_model("cirrus-4-mini", "opencode", "Cirrus 4 Mini", ("low", "medium", "high")),
    picker_model("basalt-pro", "opencode", "Basalt Pro", ("low", "medium", "high")),
    picker_model("ember-3", "opencode", "Ember 3", ("minimal", "low", "medium", "high", "xhigh")),
    picker_model("quill-coder", "opencode", "Quill Coder", ("low", "medium", "high")),
    picker_model("quill-coder", "opencode", "Quill Coder Fast", ("low", "medium", "high"), catalog_id="quill-coder-fast"),
    picker_model("vendor/cirrus-4", "openrouter", "Cirrus 4", EFFORT),
    picker_model("vendor/basalt-pro", "openrouter", "Basalt Pro", ("low", "medium", "high")),
    picker_model("vendor/ember-3", "openrouter", "Ember 3", ("minimal", "low", "medium", "high", "xhigh")),
    picker_model("tundra-70b", "openrouter", "Tundra 70B"),
    picker_model("cirrus-4", "halcyon", "Cirrus 4", EFFORT),
    picker_model("lumen-r1", "halcyon", "Lumen R1", ("low", "high")),
    picker_model("wren-2", "halcyon", "Wren 2"),
    picker_model("basalt-pro", "meridian", "Basalt Pro", ("low", "medium", "high")),
    picker_model("basalt-flash", "meridian", "Basalt Flash"),
]
PICKER_DEFAULT = {"id": "cirrus-4", "providerID": "opencode", "variant": "high"}
STEPS = [
    ("intro", "A short exchange", "User bubble, assistant prose, and composer."),
    ("markdown", "Markdown and code", "Headings, lists, inline code, and a wide code block."),
    ("compaction", "Context compaction", "A context boundary rendered as a labelled rule."),
    ("compaction-states", "Compaction states", "Queued, running, completed with usage, provider, cancelled, and failed."),
    ("tool-running", "Tool in progress", "A running shell tool with partial output."),
    ("tool-completed", "Tool finished", "The same tool with its completed output."),
    ("tool-image", "Read image", "One image returned in a tool result."),
    ("tool-images", "Read image gallery", "Four images returned in one tool result."),
    ("permission", "Permission request", "A child session needs approval in the dock."),
    ("question", "A clarifying question", "A native multi-page question from the child session."),
    ("complete", "Finished response", "A completed answer with a summary and table."),
    ("error", "Tool failure", "A failed tool, recovery explanation, and available composer."),
    ("long", "Long conversation", "Scroll up, open the keyboard, and inspect long-history layout."),
    ("subagent", "Delegated task", "A child agent working on a named task; compare transcript navigation."),
    ("background-work", "Background work", "An idle session with a running subagent and two background shells in the capsule above the composer."),
    ("background-jobs", "Background jobs", "An idle session whose script and subagent moved to the background; /lab/jobs runs a script, a finished subagent's shell, or every kind at once."),
    ("history", "Paged history", "A 240-message conversation that exceeds a single server page."),
    ("far", "Far from the end", "Long replies, over twenty screens in all, for jumping to the latest from the top."),
    ("synthetic", "Queued server notice", "A shell completion is queued while a run is active."),
    ("subagent-notice", "Pending agent notice", "A subagent's completion waits in the inbox after a reply; /lab/deliver-notices delivers it."),
    ("typography", "Long-form answer", "Headings, lead-ins, lists, code, and inline code in a long explanation."),
    ("typography-session", "Session view typography", "Used N, H1–H3 headings, prose with bold and inline code, numbered list, fenced code, and Working."),
    ("typography-bugs", "Typography bug fixes", "Consecutive headings with inline code and math, file-path inline code pill, tabular digits in tables and day stamps."),
    ("days", "Days: a week-long session", "Turns over the last week with real-format IDs: a day stamp over each day's first message, the time alone after an hour's pause."),
    ("days-yesterday", "Days: last ran yesterday", "The same week ending yesterday evening; send a message to see today's stamp arrive with it."),
    ("math-diagrams", "Math and diagrams", "Inline and display math, currency that stays text, a flowchart, and a sequence diagram."),
    ("narration", "Narrated tool work", "Short paragraphs between Used N rows, like a long agent turn."),
    ("tool-groups", "Tool groups", "A long conversation with a Used N Shell group in every turn, to expand and collapse."),
    ("tool-mix-failed", "Failed tool mix", "One long Used N group of reads, shells, image edits, and a grep; the last edit failed."),
    ("inline-rows", "Inline rows", "An answered question with a quoted draft and two Used N groups (Execute, Skill, merged reads, a failed shell)."),
    ("inline-rows-running", "Inline rows, running", "The same turn still working: the last group's test is running."),
    ("tool-mix-notice-failed", "Failed shell notice", "The same group with a missing read, a failed edit, an empty grep, and a background shell that failed."),
    ("large-json-file", "Large JSON file", "A stable code link to an uploaded minified trace."),
    ("mixed-media", "Mixed media review", "One reply naming a still, a recording and Markdown review notes."),
    ("files", "Files the agent made", "Links and cards for a video, a voice note, a PDF, an image, and source the phone opens."),
    ("images-bento", "Image bentos", "Five replies naming one, two, three, four and six images in the session folder, each laid out as one bento, for Experimental → Image Previews."),
    ("images", "Images a reply names", "Two replies naming images in the session folder (one per list item, three in a paragraph, a wide strip, a tall capture), three slow reads (one trickles over 9 s, one whose header answers at once but whose pixels take 10 s, and the second of the paragraph's three from a server that answers nothing for 45 s), one outside the project, one missing, and a PDF, for Experimental → Image Previews."),
    ("spacing", "Row rhythm", "Prose between separate replies, Used N rows, and Working, for measuring row gaps."),
    ("spacing-pending", "Pending rhythm", "A steering message above Working, with a pending notice folded into Used N."),
    ("spacing-markdown", "Block rhythm", "Headings, paragraphs, lists, tasks, code, a table, and a divider in one reply."),
    ("spacing-cards", "Card rhythm", "A voice delegation, a subagent card, a tool image, a notice, and a compaction between replies."),
    ("link-previews", "Link previews", "One reply with an X post link, then one with four links (two posts, an article, a bare docs link). Launch with -lab-link-previews for fixture X posts."),
    ("rich-link-singles", "Lone link previews", "Eight replies with one link each: an issue, a commit, an X post, a video, a docs page, a deleted post, a merged PR, and a repository. Launch with -lab-link-previews."),
    ("session-links", "Session links", "A reply naming two root sessions and a subagent by ID (inline code and plain text) and an ID no session has; tapping opens them."),
    ("rich-link-arrival", "Link arrival motion", "A GitHub PR, a site and a post above a stable following paragraph; delayed metadata for frame-by-frame row-growth proof."),
    ("image-links", "Image links", "Bare and labelled direct image links, plus a PNG URL that returns HTML."),
    ("session-media", "Session media", "A session that shared a photo, tool screenshots, a video, a voice note, a PDF path, a pasted log and web links, for Session Media; its last turn can be undone (POST …/revert/stage {\"messageID\": \"msg_lab_media_undo\"}) to keep its link out."),
    ("link-icons", "Link icons", "A reply whose bare device-login URL wraps, then links with text, several in one paragraph, a GitHub PR, a private host and a long query string. Launch with -lab-link-previews (and -lab-link-icons <style>)."),
    ("rich-link-previews", "Rich link previews", "A lone GitHub PR, then six mixed links (issue, repo, an X post, a deleted post, a video, a docs page), then a PR and a commit. Launch with -lab-link-previews for fictional metadata."),
    ("playground", "Timeline playground", "A short exchange that /lab/panel grows with live events."),
    ("showcase", "Showcase", "A short exchange that /lab/showcase grows with one scripted, frame-comparable turn of every element."),
    ("shell-glyph", "Shell glyph", "A running shell tool and a background shell; /lab/shell-glyph plays bursty, then steady, then no output through both."),
    ("stream-text", "Streamed text arrival", "An active turn whose assistant reply streams through /lab/stream-text at steady, bursty, or slow cadence."),
    ("browser", "Web links", "A reply linking two local pages (/lab/page/*) for the in-app browser; no external network."),
    ("run-error-content-filter", "Run error: content filter", "A turn of 9 tools that the provider's safety filter ended; its line offers Edit (undo and edit the message)."),
    ("run-error-rate-limit", "Run error: rate limit", "A run that ended on a rate limit after the server's retries; its line offers Try Again."),
    ("run-error-network", "Run error: connection dropped", "A reply cut off when the provider connection dropped; Try Again."),
    ("run-error-context", "Run error: context too long", "A prompt too long for the model; its line offers Compact."),
    ("run-error-no-route", "Run error: before any reply", "A run that failed before any reply (an idle message): Switch Model."),
    ("run-error-stopped", "Run error: stopped", "A run the reader stopped: a quiet Interrupted line, no action."),
    ("run-retry", "Retrying", "A running turn whose step the server will retry in 30 s: the Working line counts down."),
    ("move-background", "Move to Background", "A run blocked on a test watcher with a subagent and a dev server running; Move to Background or steering moves the watcher and the run carries on."),
    ("replay", "Workload replay", "Replays a sanitized workload recording with real session families, message pages, shells, inboxes, and timed SSE streams."),
    ("empty", "Empty session", "A session with zero messages until a prompt is sent."),
]
KEYS = [row[0] for row in STEPS]
DEFAULT_REPLAY_SAMPLE = Path(__file__).resolve().parent.parent / "perf/fixtures/workload-sample.json"
LIVE_OVERRIDE_REPLAY = Path(__file__).resolve().parent.parent / "perf/fixtures/workload-live-override.json"
MOVED_WATCHER = "Command moved to the background (shell ID: sh_lab_move_watch).\nOutput is streaming to: /tmp/sh_lab_move_watch.out"
def opencode_id(prefix, ms, counter=1):
    """An ID in OpenCode's ascending format, so the app can read its time."""
    value = (ms * 0x1000 + counter) & 0xFFFFFFFFFFFF
    return f"{prefix}_{value:012x}" + "LabMessagesFix"


# Fixed when the lab starts (to ten minutes, so a restart keeps the same IDs
# and the app's cached transcript still matches).
MESSAGES_NOW = int(time.time() // 600 * 600 * 1000)


# A week-long session (fictional): (days ago, hour, minute, question, tools, answer).
DAYS_TURNS = [
    (7, 8, 25, "Can drafts survive a relaunch? Mine vanish when the app is killed.", ["rg -n DraftStore"],
     "They live only in memory: `DraftStore` keeps them in a dictionary and nothing writes them out. I can save them to the app group as JSON, one file per session."),
    (7, 8, 31, "Do it, and keep attachments out of the file.", ["swift test --filter DraftTests"],
     "Drafts now save half a second after the last keystroke and come back at launch. Attachments stay in the upload cache; the draft keeps their IDs. The 14 draft tests pass."),
    (6, 8, 18, "Yesterday's drafts came back, but the cursor jumps to the start.", ["rg -n selectedRange"],
     "The text view restored its text before its selection. It now restores both in one update, so the cursor lands where you left it."),
    (5, 8, 24, "Can saving be quieter? I see a hitch on older phones.", ["swift test --filter DraftTests"],
     "Encoding ran on the main actor. It runs in the background now: the hitch was 31 ms and is under 2 ms."),
    (5, 14, 10, "And when two windows edit one draft?", ["rg -n DraftStore"],
     "The last write wins. I'd keep that: two windows on one session are rare, and merging text would surprise more often than it helps."),
    (3, 8, 40, "Ship it to TestFlight.", ["git push"],
     "Pushed to main. Xcode Cloud is archiving build 318, and it reaches testers after beta review."),
    (1, 21, 5, "It's out. One tester says drafts duplicate after a crash.", ["rg -n atomicWrite", "swift test --filter DraftTests"],
     "Found it: a crash between saving the new copy and removing the old one left both on disk. Saving now writes a temporary file and renames it over the old one, in one step."),
]


def days_conversation(today):
    """`DAYS_TURNS` at their local clock times, days before the lab started,
    plus a turn an hour and a bit before it when `today`."""
    start = datetime.datetime.fromtimestamp(MESSAGES_NOW / 1000).astimezone()
    turns = [(start.replace(hour=hour, minute=minute, second=0, microsecond=0) - datetime.timedelta(days=days), question, tools, answer)
             for days, hour, minute, question, tools, answer in DAYS_TURNS]
    if today:
        turns.append((start - datetime.timedelta(minutes=62), "Morning. Did the duplicate fix land?", ["swift test --filter DraftTests"],
                      "Yes, in build 321. The crash test that reproduced it passes 50 runs in a row."))
    messages = []
    for when, question, tools, answer in turns:
        at = int(when.timestamp() * 1000)
        messages.append({"id": opencode_id("msg", at), "type": "user", "text": question})
        messages.append(spacing_tools(opencode_id("msg", at + 2_000), [("shell", command) for command in tools]))
        messages.append(assistant(opencode_id("msg", at + 40_000, 2), answer))
    return messages


def session_png(width=640, height=420):
    """A screenshot-sized lab image: a soft diagonal gradient with a few bars."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            t = (x / width + y / height) / 2
            r, g, b = int(40 + 60 * t), int(90 + 80 * t), int(200 - 40 * t)
            bar = 60 <= x <= width - 60 and any(top <= y <= top + 26 for top in (80, 150, 220, 290))
            raw.extend((240, 244, 250, 255) if bar else (r, g, b, 255))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b""))


PROSE = "I found the layout issue in `SessionView.swift`. The transcript and composer share the available height, so the keyboard is a useful stress test."
MARKDOWN = """## What I would change

1. Keep the composer reachable when the keyboard opens.
2. Preserve your scroll position while new text arrives.
3. Make **tool progress** easy to scan without reading every line.

---

### A small example

```swift
struct SessionSummary: Equatable {
  var title: String
  var isRunning: Bool
  var detail = "A deliberately long line to inspect horizontal scrolling on a narrow phone display"
}
```

> The fixture controls the conversation. You are looking at the actual native renderer.
"""


def preview_png(color):
    """Small, self-contained RGBA lab image; no external asset dependency."""
    width, height = 120, 90
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # PNG filter: none
        for x in range(width):
            shade = 26 if (x // 20 + y // 20) % 2 else 0
            raw.extend((min(color[0] + shade, 255), min(color[1] + shade, 255),
                        min(color[2] + shade, 255), 255))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    return "data:image/png;base64," + base64.b64encode(png).decode("ascii")


LAB_IMAGE_URIS = [preview_png(color) for color in ((55, 98, 190), (211, 132, 50), (56, 157, 123), (154, 94, 174))]

# Fictional authors and example domains only; the app's DEBUG fixtures
# (`LinkPreviewLab`) hold the matching card metadata.
# Link Icons (OC-348): Kit's reply, then every kind of inline link.
LINK_ICONS_LOGIN = ("Run `vercel login` on the devbox, then open https://vercel.com/oauth/device?user_code=SPTL-FFCD "
                    "and check the code matches the one in the terminal.")
LINK_ICONS_MIX = """The [Vercel CLI docs](https://vercel.com/docs/cli/login) cover device login.

For the upload work, read [the retry issue](https://github.com/acme/widget/issues/1234), https://example.com/status and the [background transfers guide](https://docs.example.org/guides/background-transfers), then review [acme/widget#1240](https://github.com/acme/widget/pull/1240).

The preview build runs on the devbox at http://devbox.tail1234.ts.net:3000/preview, which stays private. Search results: https://example.com/search?q=oauth+device+flow&lang=en&page=2&sort=recent&filter=docs

- [DGN-115](https://linear.app/opencode/issue/DGN-115): **Reply row growth** — Pin text to top
- [DGN-116](https://linear.app/opencode/issue/DGN-116): **Inline link icons** — Centre on cap
- [DGN-119](https://linear.app/opencode/issue/DGN-119): **Subagent notice** — Keep counts clear
- [DGN-121](https://linear.app/opencode/issue/DGN-121): **Pending request** — Answer on press
- [DGN-124](https://linear.app/opencode/issue/DGN-124): **Composer paste** — Fold long pastes
- [DGN-131](https://linear.app/opencode/issue/DGN-131): **Voice call pill** — Steady waveform
- [DGN-136](https://linear.app/opencode/issue/DGN-136): **Session Catch Up** — Skip read rows
- [DGN-138](https://linear.app/opencode/issue/DGN-138): **Drawer search** — Clear on dismiss
- [DGN-139](https://linear.app/opencode/issue/DGN-139): **Settings servers** — Retry on wake"""

LINK_PREVIEW_SINGLE = ("There’s one thread worth reading: [Example Dev on rubber-band scrolling](https://x.com/example_dev/status/1844000000000000001). "
                       "Your preview server is still at http://localhost:5173 if you want to compare.")
LINK_PREVIEW_SEVERAL = """Three more takes, and a write-up:

- [Pixel Fixture on overscroll](https://x.com/pixel_fixture/status/1844000000000000002)
- [Lab Notes measured 40 apps](https://twitter.com/labnotes_demo/status/1844000000000000003?s=46&t=AbCdEf)
- [Designing scroll physics that feel right](https://blog.example.com/posts/scroll-physics?utm_source=newsletter)

The spring constants are in https://docs.example.org/guides/springs."""

# `/lab/shell-glyph`: (seconds, bytes per second) the glyph's shells write, in order:
# bursty, then steady, then no output.
SHELL_GLYPH_SCRIPT = [(1.5, 0), (2.5, 30_000), (2.5, 0), (2.0, 24_000), (2.5, 0), (9.0, 800), (9.0, 0)]
SHELL_GLYPH_BASE = 2_048
SHELL_GLYPH_LOG = "".join(f"[{i:05d}] pass  suite/session-layout case {i:05d}  ({(i * 7) % 90 + 3} ms)\n" for i in range(4_000))


def shell_glyph_size(elapsed):
    """Bytes the glyph's shells have captured `elapsed` seconds into the script (None: not started)."""
    size = SHELL_GLYPH_BASE
    if elapsed is None:
        return size
    for seconds, rate in SHELL_GLYPH_SCRIPT:
        size += rate * min(max(0.0, elapsed), seconds)
        elapsed -= seconds
    return int(size)


# `/lab/stream-text`: deterministic token chunks and per-cadence virtual offsets (s).
STREAM_TEXT_CHUNKS = [
    # Paragraph 1 (16 chunks): wraps across 6 lines with inline bold and code.
    "Each arriving chunk ",
    "fades in over ",
    "**200 ms** while ",
    "`TopAnchoredRow`",
    " holds the text ",
    "pinned to its ",
    "top edge. When ",
    "a chunk wraps ",
    "onto a new line, ",
    "`RowGrowth` eases ",
    "the row's visible ",
    "height along a ",
    "cubic Hermite curve ",
    "as `growthMask` ",
    "softens the bottom ",
    "**28 pt**.\n\n",
    # Paragraph 2 (8 chunks): paragraph break + 4 lines ending in Working -> Copy handoff.
    "Meanwhile `ArrivingText` ",
    "pads the rest ",
    "of the paragraph ",
    "with zero-width characters ",
    "so words never reflow ",
    "mid-fade, and `BottomSpring` ",
    "rides the tail ",
    "until the reply settles.",
]

# `/lab/stream-text` with `content: "markdown"`: a reply as a model writes
# one, a few words a chunk, whose Markdown reflows as it completes (a list
# item, a code fence opening and closing, a table's header row, a heading).
STREAM_TEXT_MARKDOWN_CHUNKS = [
    "Here's what ", "changed and why ", "the view held ", "steady.\n\n",
    "## What ", "moved\n\n",
    "- The follower ", "rides the growth ", "at its own speed\n",
    "- `RowGrowth` eases ", "each new line in, ", "so nothing below ", "it jumps\n",
    "- Working stays ", "under the last ", "line the whole time\n\n",
    "1. Measure ", "the row\n", "2. Ease ", "its height\n", "3. Ride ", "the end\n\n",
    "```swift\n", "let growth = RowGrowth(\n", "  from: old,\n", "  to: measured\n", ")\n", "growth.advance(", "by: dt)\n", "```\n\n",
    "| Step ", "| Before ", "| After |\n", "|", "---", "|---", "|---|\n",
    "| Follow ", "| 18 pt ", "| 18 pt |\n", "| Grow ", "| 0.22 s ", "| 0.22 s |\n\n",
    "### Result\n\n",
    "The reply ", "streams in ", "and the end ", "stays where ", "your eye ", "already is, ",
    "with **no** ", "bounce under ", "the last line.",
]

STREAM_TEXT_CADENCES = {
    # Steady: 80 ms per chunk (~30 words/s), each chunk triggers its own ArrivalFade and line-wrap RowGrowth.
    "steady": [round(0.03 + i * 0.08, 4) for i in range(len(STREAM_TEXT_CHUNKS))],
    # Bursty: 4 rapid 40 ms bursts of 6 chunks separated by 280 ms pauses.
    "bursty": [
        round(0.03 + (i // 6) * 0.48 + (i % 6) * 0.04, 4)
        for i in range(len(STREAM_TEXT_CHUNKS))
    ],
    # Slow: 140 ms per chunk so consecutive 200 ms fades and 220 ms line-wrap growths are easy to isolate.
    "slow": [round(0.04 + i * 0.14, 4) for i in range(len(STREAM_TEXT_CHUNKS))],
}

# `/lab/showcase`: two runs with the same shape and fixed content.
SHOWCASE = [
    {
        "user": "Tidy up the upload retry and show me what changed.",
        "commands": ["rg -n 'retry' OpenCode/Uploads", "sed -n 1,80p OpenCode/Uploads/UploadQueue.swift",
                     "swift test --filter UploadQueueTests"],
        "lead": "## What changed\n\nThe upload now waits for the file to flush before it retries, and "
                "`UploadQueue.retry(after:)` backs off from half a second.\n\n- Retries stop after five attempts.\n"
                "- A cancelled upload never retries.\n- The progress row keeps its place.",
        "subagent": "Check the retry timings on a slow network",
        "subagentResult": "Retries back off as expected on a slow network.",
        "shell": "bun run fixture --port 4300",
        "steer": "Keep the old retry count as a fallback.",
        "image": "screenshots/upload-progress.png",
        "images": (0, 1),
        "blocks": "Here is the new backoff:\n\n```swift\nfunc delay(for attempt: Int) -> Duration {\n"
                  "  .milliseconds(500 * (1 << min(attempt, 4)))\n}\n```\n\n| Attempt | Delay |\n|---|---|\n"
                  "| 1 | 0.5 s |\n| 2 | 1 s |\n| 3 | 2 s |\n\nThe total wait stays bounded:\n\n"
                  "$$\n\\sum_{n=0}^{4} 0.5 \\cdot 2^{n} = 15.5\\ \\text{s}\n$$",
        "closing": "The screenshots match yesterday's layout, and the progress row stays above the composer. "
                   "[Example Dev on rubber-band scrolling](https://x.com/example_dev/status/1844000000000000001) "
                   "covers the same spring, and the notes are at https://docs.example.org/guides/springs.",
    },
    {
        "user": "Now check the drawer animation the same way.",
        "commands": ["rg -n 'DrawerSpring' OpenCode", "swift test --filter DrawerTests", "git diff --stat"],
        "lead": "### Drawer check\n\nThe drawer follows the finger and settles with `DrawerSpring.settle(velocity:)`.\n\n"
                "1. Open from the edge.\n2. Release halfway.\n3. It settles by velocity.\n\n"
                "```mermaid\nflowchart LR\n  Drag --> Release\n  Release -->|fast| Open\n  Release -->|slow| Closed\n```",
        "subagent": "Measure drawer frame times",
        "subagentResult": "Every drawer frame stays under 8 ms.",
        "shell": "bun test --watch",
        "steer": "Also check it under Reduce Motion.",
        "image": "screenshots/drawer.png",
        "images": (2, 3),
        "blocks": "Frame times stay under budget:\n\n```swift\nlet budget = Duration.milliseconds(8)\n"
                  "#expect(frames.allSatisfy { $0 < budget })\n```\n\n| Case | Worst frame |\n|---|---|\n"
                  "| Open | 6.1 ms |\n| Release | 7.4 ms |\n\n"
                  "$$\nt_{settle} \\approx \\frac{2\\pi}{\\omega} = 0.35\\ \\text{s}\n$$",
        "closing": "Under Reduce Motion the drawer cross-fades instead, and nothing else needs attention. "
                   "[Pixel Fixture on overscroll](https://x.com/pixel_fixture/status/1844000000000000002) argues for "
                   "less stretch; the guide is at https://blog.example.com/posts/scroll-physics.",
    },
]

FILES_REPLY = """I recorded the drawer animation and wrote up the change.

- The recording is `recordings/drawer-demo.mp4`.
- A voice note to go with it: [memo.m4a](/tmp/opencode-lab/files/memo.m4a).
- The write-up is in [the design spec](docs/drawer-spec.pdf), with a screenshot at `docs/drawer.png`.

The fix is in `OpenCode/SessionView.swift:12`, and the full output is in `logs/build.log`. The routing notes are in `docs/voice-routing.md`.

![Inside Session](/fixture/approval-playground/docs/session.png)

![Ringed Dot](/private/var/folders/2j/6mslx1715gx8frsyn66sf1sh0000gn/T/opencode/markers3/ringedDot.png)

![Missing Tile](/private/var/folders/2j/6mslx1715gx8frsyn66sf1sh0000gn/T/opencode/markers3/missingTile.png)"""

LAB_SWIFT = """import SwiftUI

/// The session screen: transcript above, composer below.
struct SessionView: View {
  let store: StoreOf<SessionFeature>
  @State private var showsJumpButton = false

  var body: some View {
    TranscriptView(store: store)
      .safeAreaInset(edge: .bottom) {
        // The drawer fix: the jump button shares the pill row.
        composerArea
      }
  }

  private var composerArea: some View {
    VStack(spacing: 10) {
      composerPills
      composer
    }
    .padding(.horizontal, 20)
  }
}
"""


MATH_DIAGRAMS = r"""## Math and diagrams

The area of a circle is $A = \pi r^2$, and Euler’s identity reads \(e^{i\pi} + 1 = 0\). Lunch was $5 and coffee $10, which stays text.

$$
\int_0^1 x^2\,dx = \frac{1}{3}
$$

The send path:

```mermaid
flowchart TD
  A[Composer] --> B{Running?}
  B -->|Yes| C[Steer]
  B -->|No| D[Send]
```

And the round trip:

```mermaid
sequenceDiagram
  participant App
  participant Server
  App->>Server: POST /message
  Server-->>App: Events
```
"""


TYPOGRAPHY = """## The Effect upgrade, change by change

Each item below is one of the problems the move from rc.112 to rc.118 created, and how it was solved, starting with the ones users could notice.

### 1. Permission rules could be applied in the wrong order

**Why:** V1 permission rules are applied last-match-wins, so the order you write them in is what makes them work. Effect doesn't guarantee that it keeps object key order when decoding, so relying on it was a hidden bug waiting for an upgrade.

```ts
"bash": { "*": "ask", "git status": "allow" }

// fix: decode to an ordered list
ConfigPermissionV1.Entries  →  [["*", "ask"], ["git status", "allow"]]
```

**Proof:** a canary test fails if Effect ever stops preserving order. The second reviewer diffed config output for every map type and found it identical.

### 2. No-input tools could send providers a wrong schema

**Why:** rc.118 builds schemas differently. Core and `ai` each had their own "does this tool take input?" check, and one of them went wrong for transformed schemas. Providers would have been sent `{anyOf: [object, array]}` instead of an empty object.

What changed:

- [x] `emptyInputJsonSchema` lives in one place now
- [x] the core tool runtime calls it instead of its own copy
- [ ] `ai` keeps no separate check

**Proof:** the tool schemas for all 17 built-in tools and 30+ browser tools are byte-identical to V2. The one difference is intended.

### 3. Streams ended early when a provider sent an empty chunk

**Why:** rc.118's `Stream.takeUntil` treats an empty chunk as done. Two providers send one between tool calls, so the reply stopped mid-sentence.

```swift
let events = provider.stream(request).filter { !$0.isEmpty }  // skip keep-alive chunks before they reach takeUntil
```

To check it yourself:

```sh
bun run test packages/core/test/stream.test.ts
```

**Proof:** the replay of 400 recorded sessions finishes every reply, and the keep-alive test fails without the filter.

### Summary

| Change | Users saw | Fix | Proof |
| --- | --- | --- | --- |
| Permission order | Rules applied in the wrong order after an upgrade | Decode permissions to an ordered list | Canary test and a config diff across every map type |
| Tool schemas | Providers rejected tools that take no input | One shared `emptyInputJsonSchema` | Byte-identical schemas for 47 tools |
| Empty chunks | Replies stopped mid-sentence | Filter keep-alive chunks before `takeUntil` | 400 replayed sessions |

All three ship together in rc.118."""

NARRATION = [
    ("That line is left over from a send that looked like it failed but actually went through, and nothing removes it afterwards. I'll find where it's added:",
     [("shell", "rg -n 'Could not send' OpenCode")] * 9),
    ("I'll add the state, record a lost-connection send failure, and settle it once the message turns up:",
     [("edit", "OpenCode/SessionFeature.swift")] * 8 + [("shell", "xcodebuild build")] * 2),
    ("I'll update the existing failure test for the new copy and the retries, then add a test for a message that arrives after its send was reported as failed:",
     [("edit", "OpenCodeTests/SessionFeatureTests.swift")] * 3),
    ("Now the copy. The app's vocabulary rule is \"Couldn’t <verb> <noun>\", so I'm fixing the other \"Could not…\" strings while I'm here:",
     [("shell", "python3 - <<'PY'")]),
    ("The remaining \"Could not…\" strings are just test fixtures and don't need changing. I'll make sure no app code matches on the old message text, then run the unit tests:",
     [("shell", "xcodebuild test")]),
    ("All 374 unit tests pass. One more check before answering the notifications question.", []),
]


SPACING_MARKDOWN = """## Spacing review

The first paragraph sits under the heading. It wraps onto a second line so its leading shows.

A second paragraph follows the first.

- A bullet item
- Another bullet item

- [ ] An open task
- [x] A finished task

```swift
let gap: CGFloat = 16
```

A paragraph after the code band.

| Row | Gap |
| --- | --- |
| Text | 16 |

A paragraph after the table.

---

### After the divider

The closing paragraph."""

SUBAGENT_CODE_REPLY = {"id": "msg_lab_subagent_code", "type": "assistant", "content": [{"type": "text", "text": (
    "The retry schedule lives in one place:\n\n"
    "```swift\n"
    "let retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)] // backoff for uploads on a slow network\n"
    "```\n\n"
    "Each upload waits out its delay before it tries again."
)}]}
VOICE_DELEGATION = 'Voice delegation. Treat the instruction as the user\'s request.\n{"instruction": "Check the spacing under the subagent card.", "transcript_delta": ["Check the spacing under the subagent card."]}'


def spacing_tools(identifier, tools):
    return {"id": identifier, "type": "assistant", "content": [{
        "type": "tool", "id": f"call_{identifier}_{index}", "name": name,
        "state": {"status": "completed", "input": {"command": detail} if name == "shell" else {"name": detail},
                  "content": [{"type": "text", "text": "ok"}]},
    } for index, (name, detail) in enumerate(tools)]}


def subagent_report(identifier, description, result, child=CHILD, agent="General"):
    return {"id": identifier, "type": "synthetic", "description": description,
            "text": f'<subagent sessionID="{child}" state="completed" description="{description}">\n{result}\n</subagent>',
            "metadata": {"source": "subagent", "childID": child, "agent": agent, "state": "completed"}}


def spacing_messages(checkpoint):
    if checkpoint == "spacing":
        return [
            assistant("msg_lab_spacing_a", "I'll measure the gaps between rows before changing anything."),
            assistant("msg_lab_spacing_b", "First the paragraph rhythm, then the tool rows."),
            spacing_tools("msg_lab_spacing_tools", [("shell", "rg -n gap"), ("shell", "rg -n padding")]),
            assistant("msg_lab_spacing_c", "The tool row's target overlaps its neighbours, so its gaps depend on the row after it."),
            spacing_tools("msg_lab_spacing_skill", [("skill", "ios-spacing")]),
        ]
    if checkpoint == "spacing-pending":
        return [
            assistant("msg_lab_spacing_a", "I'll measure the gaps between rows before changing anything."),
            spacing_tools("msg_lab_spacing_skill", [("skill", "ios-spacing")]),
        ]
    if checkpoint == "spacing-markdown":
        return [assistant("msg_lab_spacing_markdown", SPACING_MARKDOWN)]
    return [
        assistant("msg_lab_spacing_a", "A short reply before the voice request."),
        {"id": "msg_lab_spacing_voice", "type": "user", "text": VOICE_DELEGATION},
        {"id": "msg_lab_spacing_delegate", "type": "assistant", "content": [{
            "id": "call_lab_spacing_delegate", "type": "tool", "name": "subagent", "state": {
                "status": "completed", "input": {"agent": "general", "description": "Measure the card's gaps"},
                "metadata": {"sessionID": CHILD, "status": "running"}, "content": []}}]},
        subagent_report("msg_lab_spacing_card_done", "Measure the card's gaps", "Spacing matches TranscriptMetrics."),
        assistant("msg_lab_spacing_after_card", "The card is done. Next, an image."),
        {"id": "msg_lab_spacing_image", "type": "assistant", "content": [{
            "type": "tool", "id": "call_lab_spacing_read", "name": "read",
            "state": {"status": "completed", "input": {"path": "fixture-images"},
                      "content": [{"type": "text", "text": "Image read successfully"},
                                  {"type": "file", "mime": "image/png", "name": "preview-1.png", "uri": LAB_IMAGE_URIS[0]}]},
        }]},
        assistant("msg_lab_spacing_after_image", "That image came from a tool."),
        {"id": "msg_lab_spacing_notice", "type": "synthetic", "text": "<shell>private model-facing output</shell>",
         "description": "Finish verification", "metadata": {"source": "shell", "state": "completed"}},
        {"id": "msg_lab_spacing_compaction", "type": "compaction", "status": "completed", "reason": "auto",
         "summary": "", "recent": "", "providerContext": {"id": "ctx_lab"}},
        assistant("msg_lab_spacing_end", "The conversation continues after compaction."),
    ]


def narration_messages():
    messages = []
    for index, (text, tools) in enumerate(NARRATION):
        messages.append(assistant(f"msg_lab_narration_{index}", text))
        if tools:
            messages.append({"id": f"msg_lab_narration_{index}_tools", "type": "assistant", "content": [{
                "type": "tool", "id": f"call_lab_narration_{index}_{tool_index}", "name": name,
                "state": {"status": "completed", "input": {"command": detail} if name == "shell" else {"path": detail},
                          "content": [{"type": "text", "text": "ok"}]},
            } for tool_index, (name, detail) in enumerate(tools)]})
    return messages


def lab_pdf():
    """A one-page PDF with a heading; offsets computed so viewers accept it."""
    stream = b"BT /F1 24 Tf 72 720 Td (Drawer design spec) Tj 0 -36 Td /F1 14 Tf (Pinned rows lift and follow the finger.) Tj ET"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = []
    for index, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % index + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    return bytes(out)


_media_cache = {}


def lab_media(kind):
    """A few seconds of test-pattern video or a tone, made once with ffmpeg."""
    if kind in _media_cache:
        return _media_cache[kind]
    names = {"video": "drawer-demo.mp4", "audio": "memo.m4a", "video-bars": "bars.mp4", "video-mandel": "mandel.mp4", "audio-low": "low.m4a"}
    target = Path(UPLOAD_TMP) / "lab-media" / names[kind]
    if not target.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
        video = {"video": ("testsrc2=size=1280x720:rate=30", 8), "video-bars": ("smptehdbars=size=1280x720:rate=30", 5),
                 "video-mandel": ("mandelbrot=size=720x720:rate=30", 12)}
        if kind in video:
            source, seconds = video[kind]
            args = ["-f", "lavfi", "-i", source, "-f", "lavfi", "-i", "sine=frequency=440",
                    "-t", str(seconds), "-c:v", "libx264", "-b:v", "3M", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest"]
        else:
            args = ["-f", "lavfi", "-i", "sine=frequency=%d:duration=%d" % ((330, 6) if kind == "audio" else (196, 14)), "-c:a", "aac"]
        # Workers run the lab over ssh, whose PATH leaves out Homebrew.
        ffmpeg = shutil.which("ffmpeg") or next(
            (path for path in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg") if os.path.exists(path)), "ffmpeg"
        )
        try:
            subprocess.run([ffmpeg, "-v", "error", "-y", *args, str(target)], check=True, timeout=60)
        except (OSError, subprocess.SubprocessError):
            _media_cache[kind] = None
            return None
    _media_cache[kind] = target.read_bytes()
    return _media_cache[kind]


LAB_NOTES = """# Voice Mode: Routing

*Research notes for the session lab*

---

## Executive Summary

1. **Architecture:** keep the realtime voice model thin; it delegates work to sessions.
2. **Routing:** focus first, then the roster, with an orchestrator fallback.
   - The focused session takes most turns.
   - `HOME` is always bound.

## System Diagram

```ts
iPhone / Desktop Client
├─ Floating Orb / Call Sheet
└─ Realtime WebSocket
```

See [the design spec](drawer-spec.pdf) for the drawer it builds on.
"""


IMAGES_REPLY_ONE = """All three passes rendered. Two to look at first:

1. The isometric concept next to the model (`concept/lab-iso.png`)
2. The room in the game’s own renderer (`feedback/shots/s003-crt.png`)

The night pass made three shots: `feedback/shots/s004-night.png`, `feedback/shots/s005-atrium.png` and `feedback/shots/s006-desk.png`."""

IMAGES_REPLY_TWO = """The title strip is `concept/lab-pano.png`, and the phone build capture is `captures/phone-build.png`.

The dusk pass is still exporting to `feedback/shots/s007-dusk.png`, and the noon pass to `feedback/shots/s008-noon.png`.

Your reference is `/tmp/opencode-lab/refs/pixel-mood.png`, outside the project.

The day pass is `feedback/shots/s002-day.png`.

The palette notes are in [the brief](docs/drawer-spec.pdf)."""

# The `images` checkpoint's files: (width, height, colour). Fictional renders.
LAB_IMAGES = {
    "concept/lab-iso.png": (600, 600, (232, 226, 214)),
    "feedback/shots/s003-crt.png": (450, 600, (46, 58, 44)),
    "feedback/shots/s004-night.png": (640, 480, (22, 34, 70)),
    "feedback/shots/s005-atrium.png": (640, 360, (150, 110, 70)),
    "feedback/shots/s006-desk.png": (600, 400, (190, 170, 140)),
    "feedback/shots/s007-dusk.png": (600, 400, (200, 110, 90)),
    "feedback/shots/s008-noon.png": (640, 360, (120, 170, 210)),
    "concept/lab-pano.png": (900, 237, (60, 70, 120)),
    "captures/phone-build.png": (369, 800, (30, 30, 36)),
    # Named only by `/lab/image-reply`'s replies, so their shapes are new.
    "feedback/shots/s010-harbor.png": (800, 600, (70, 110, 140)),
    "feedback/shots/s011-roof.png": (480, 640, (150, 80, 60)),
    "feedback/shots/s012-tile.png": (640, 640, (90, 140, 90)),
}
# `/lab/image-reply`: a reply naming two images and, after more text, one
# on a slow server. Each reply's `round{n}/` folder makes its paths new to the
# phone: they're the `feedback/shots/` images of the same names.
IMAGE_REPLY = """Round {n}: two more renders, `feedback/round{n}/s010-harbor.png` and `feedback/round{n}/s011-roof.png`.

The tile close-up is still exporting to `feedback/round{n}/s012-tile.png`.

That's everything from this pass."""
# `/lab/image-reply {"partial": true}`: the same reply while its first
# paragraph has named only one image; `{"extend": true}` names the second.
IMAGE_REPLY_PARTIAL = """Round {n}: one more render, `feedback/round{n}/s010-harbor.png`"""
IMAGE_REPLY_EXTENDED = """Round {n}: one more render, `feedback/round{n}/s010-harbor.png`, and the roof, `feedback/round{n}/s011-roof.png`."""
# Bentos of one to six images (`images-bento`, `/lab/image-reply {"count": n}`):
# `feedback/shots/bento-{count}-{i}.png`, shapes chosen so each count shows
# its arrangement (a hero beside two, a wide hero above, a grid).
BENTO_SHAPES = {
    1: [(480, 360)],
    2: [(450, 300), (360, 480)],
    3: [(360, 480), (480, 360), (480, 360)],
    4: [(480, 360), (360, 480), (450, 300), (400, 400)],
    6: [(480, 360), (450, 300), (480, 270), (400, 400), (360, 480), (480, 360)],
}
BENTO_COLOURS = [(70, 110, 140), (150, 80, 60), (90, 140, 90), (200, 160, 90), (110, 90, 160), (60, 130, 150)]
for _count, _shapes in BENTO_SHAPES.items():
    for _i, (_w, _h) in enumerate(_shapes):
        LAB_IMAGES[f"feedback/shots/bento-{_count}-{_i + 1}.png"] = (_w, _h, BENTO_COLOURS[(_i + _count) % len(BENTO_COLOURS)])


def bento_names(count, folder="feedback/shots"):
    names = [f"`{folder}/bento-{count}-{i + 1}.png`" for i in range(count)]
    return names[0] if count == 1 else ", ".join(names[:-1]) + " and " + names[-1]


BENTO_REPLY = """{lead} {names}.

The lighting matches the brief; the next pass tightens the shadows."""
LAB_OUTSIDE_IMAGE = ("/tmp/opencode-lab/refs/pixel-mood.png", (600, 400, (110, 60, 150)))
# How a slow read arrives: the header and a first slice at once, the rest
# over the seconds given ("trickle"); a slow transfer, where a header-sized
# range answers at once and the whole file only after the seconds given
# ("slowbody"); or a slow server, where nothing answers for the seconds given
# ("wait").
# `POST /lab/files {"releaseImages": true}` lets them all finish at once, and
# `{"releaseImages": ["feedback/shots/s005-atrium.png"]}` only those.
LAB_IMAGE_TIMING = {
    # Held until a test releases it (the order check), or 45 s.
    "feedback/shots/s005-atrium.png": ("wait", 45.0),
    "feedback/shots/s007-dusk.png": ("trickle", 9.0),
    "feedback/shots/s008-noon.png": ("slowbody", 10.0),
    "feedback/shots/s012-tile.png": ("wait", 3.0),
}
_lab_photo_cache = {}


def lab_photo(width, height, color):
    """A render-like lab image: a soft vertical sky, a horizon, and a few lit
    panels, in `color`'s family. Cached; PNG, no external assets."""
    key = (width, height, color)
    if key in _lab_photo_cache:
        return _lab_photo_cache[key]
    raw = bytearray()
    horizon = int(height * 0.62)
    panels = [(int(width * f), int(height * 0.3), int(width * 0.09), int(height * 0.22)) for f in (0.14, 0.38, 0.62)]
    for y in range(height):
        raw.append(0)
        t = y / max(1, height - 1)
        for x in range(width):
            if y < horizon:
                shade = 1.15 - 0.45 * t
            else:
                shade = 0.55 - 0.25 * (y - horizon) / max(1, height - horizon) + (0.06 if (x // 24 + y // 24) % 2 else 0)
            r, g, b = (min(255, int(c * shade)) for c in color)
            for px, py, pw, ph in panels:
                if px <= x < px + pw and py <= y < py + ph:
                    r, g, b = 244, 236, 200
            raw.extend((r, g, b))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b""))
    _lab_photo_cache[key] = png
    return png


def lab_relative(absolute):
    """`absolute` inside the lab project, with a `feedback/round{n}/` folder
    read as `feedback/shots/`; None outside it."""
    base = approvals.DIRECTORY + "/"
    if not absolute.startswith(base):
        return None
    return re.sub(r"^feedback/round\d+/", "feedback/shots/", absolute[len(base):])


def lab_image(absolute):
    if absolute == LAB_OUTSIDE_IMAGE[0]:
        return lab_photo(*LAB_OUTSIDE_IMAGE[1])
    if lab_relative(absolute) in LAB_IMAGES:
        return lab_photo(*LAB_IMAGES[lab_relative(absolute)])
    return None


def lab_image_timing(absolute):
    return LAB_IMAGE_TIMING.get(lab_relative(absolute) or "")


def lab_file(absolute):
    """Bytes for the files the `files` and `images` checkpoints mention; None is a 404."""
    base = approvals.DIRECTORY
    if (image := lab_image(absolute)) is not None:
        return image
    if absolute == base + "/recordings/drawer-demo.mp4":
        return lab_media("video")
    if absolute in ("/tmp/opencode-lab/files/memo.m4a", base + "/recordings/voice-note.m4a"):
        return lab_media("audio")
    if absolute == base + "/recordings/standup-note.m4a":
        return lab_media("audio-low")
    if absolute == base + "/recordings/colour-check.mp4":
        return lab_media("video-bars")
    if absolute == base + "/recordings/zoom-sweep.mp4":
        return lab_media("video-mandel")
    if absolute == base + "/docs/drawer-spec.pdf":
        return lab_pdf()
    if absolute == base + "/docs/voice-routing.md":
        return LAB_NOTES.encode()
    if absolute == base + "/docs/session.png":
        return session_png()
    if absolute == "/private/var/folders/2j/6mslx1715gx8frsyn66sf1sh0000gn/T/opencode/markers3/ringedDot.png":
        return base64.b64decode(LAB_IMAGE_URIS[1].split(",", 1)[1])
    if absolute == base + "/docs/drawer.png":
        return base64.b64decode(LAB_IMAGE_URIS[0].split(",", 1)[1])
    if absolute == base + "/OpenCode/SessionView.swift":
        return LAB_SWIFT.encode()
    return None


def parse_range(header, size):
    """(start, end) for one `bytes=` range, "unsatisfiable", or None to ignore."""
    match = re.fullmatch(r"bytes=(\d*)-(\d*)", (header or "").strip())
    if not match or (match[1] == "" and match[2] == ""):
        return None
    if match[1] == "":
        suffix = int(match[2])
        if suffix == 0 or size == 0:
            return "unsatisfiable"
        return max(0, size - suffix), size - 1
    start = int(match[1])
    end = min(int(match[2]), size - 1) if match[2] else size - 1
    if start >= size or start > end:
        return "unsatisfiable"
    return start, end


def assistant(identifier, text):
    return {"id": identifier, "type": "assistant", "content": [{"type": "text", "text": text}]}


SESSION_MEDIA_REPLY = """The header clips because the title row keeps its full height under the grabber. I compared it with the spec and the current build:

- The write-up is in [the design spec](docs/drawer-spec.pdf), and the reference render is `docs/session.png`.
- Apple’s guidance on sheets: https://developer.apple.com/design/human-interface-guidelines/sheets
- The detent change landed in [#1251](https://github.com/acme/widget/pull/1251).

Want me to tighten the grabber’s reach next?"""

SESSION_MEDIA_FOLLOW_UP = """Done. The title keeps a 44 pt target and nothing moves under the grabber. Background reading, if you want it:

- [Background transfers](https://docs.example.org/guides/background-transfers)
- [Example Dev on rubber-band scrolling](https://x.com/example_dev/status/1844000000000000001)

The recording of the new drawer is `recordings/drawer-demo.mp4`, and my voice note on it is `recordings/voice-note.m4a`."""


def session_media_messages():
    """Fictional: Session Media's fixture. Three months of a session that
    shared photos, tool screenshots, videos, voice notes, image files, a PDF,
    a paste and links, and a last turn to undo (its link must not show).
    IDs carry their time (`opencode_id`), so the Media grid groups by month."""
    spec = approvals.DIRECTORY + "/docs/drawer-spec.pdf"
    log = "\n".join(f"12:04:{i:02d} drawer: header height {640 + i} > {636} (clipped)" for i in range(24))
    day = 24 * 3600 * 1000

    def at(days, n):
        return opencode_id("msg", MESSAGES_NOW - days * day, n)

    def photo(name, width, height, color):
        return {"data": base64.b64encode(lab_photo(width, height, color)).decode(), "mime": "image/png",
                "source": {"type": "inline"}, "name": name}

    return [
        # About two and a half months ago.
        {"id": at(75, 1), "type": "user", "text": "Kicking off the redesign. Reference shots from the old build.",
         "files": [photo("old-home.png", 390, 844, (40, 120, 110)), photo("old-drawer.png", 390, 844, (150, 90, 160)),
                   photo("old-settings.png", 640, 480, (180, 140, 60))]},
        assistant(at(75, 2), "Here’s the zoom sweep I recorded, `recordings/zoom-sweep.mp4`, and the concept render "
                             "`concept/lab-iso.png` with the wide pass `concept/lab-pano.png`."),
        # About six weeks ago.
        {"id": at(40, 1), "type": "user", "text": "Standup notes and the latest phone build.",
         "files": [photo("standup-board.png", 800, 600, (60, 70, 140)), photo("whiteboard.png", 600, 600, (200, 200, 190))]},
        assistant(at(40, 2), "Got them. The colour check is `recordings/colour-check.mp4`, my standup note is "
                             "`recordings/standup-note.m4a`, and the build capture is `captures/phone-build.png`."),
        # Today.
        {"id": at(0, 1), "type": "user", "text": "Here’s the drawer on my phone. The header clips.",
         "files": [photo("drawer-header.png", 390, 844, (72, 110, 190))]},
        {"id": at(0, 2), "type": "assistant", "content": [{
            "type": "tool", "id": "call_lab_media_shot", "name": "read",
            "state": {"status": "completed", "input": {"path": "fixture-images"},
                      "content": [{"type": "text", "text": "Image read successfully"}]
                        + [{"type": "file", "mime": "image/png", "name": f"simulator-{i + 1}.png", "uri": LAB_IMAGE_URIS[i]} for i in range(2)]},
        }, {
            "type": "tool", "id": "call_lab_media_spec", "name": "read",
            "state": {"status": "completed", "input": {"path": spec},
                      "content": [{"type": "text", "text": "PDF read successfully"}]},
        }]},
        assistant(at(0, 3), SESSION_MEDIA_REPLY),
        {"id": at(0, 4), "type": "user",
         "text": "Yes, and check it against this\nAttached file: `" + spec + "`",
         "metadata": {"attachments": [{"name": "drawer-spec.pdf", "mime": "application/pdf", "path": spec}]},
         "files": [{"data": base64.b64encode(log.encode()).decode(), "mime": "text/plain", "source": {"type": "inline"}}]},
        assistant(at(0, 5), SESSION_MEDIA_FOLLOW_UP),
        {"id": "msg_lab_media_undo", "type": "user", "text": "Try the layout from https://example.com/undone-layout instead"},
        assistant("msg_lab_media_undone_reply", "Here’s that layout: https://example.com/undone-layout/preview"),
    ]


def inline_rows_messages(running=False):
    """Fictional: a question whose draft the agent quoted (with the stray "?"),
    a clean Used 12 group lasting 1m 48s, and a short group whose test failed
    (or, `running`, is still running 14 s in)."""
    base = 1_760_000_000_000

    def part(call, name, input, start, end, status="completed", output="ok"):
        state = {"status": status, "input": input, "content": [{"type": "text", "text": output}]}
        if status == "error":
            state["error"] = {"type": "fixture", "message": "Fixture failure: 2 tests failed."}
        return {"type": "tool", "id": call, "name": name, "state": state,
                "time": {"created": base + start, "ran": base + start, "completed": base + end}}

    question = {"header": "Reply to Maya", "custom": True,
                "question": 'Send this in her thread: "Signed the contractor agreement and sent my new address to Payroll yesterday. Last I checked, it was waiting on admin approval."?',
                "options": [{"label": "Send it"}, {"label": "Edit first"}, {"label": "Don’t send"}]}
    calls = [
        ("execute", {"code": "return search({ namespace: 'slack', query: 'reply in thread' })"}),
        ("execute", {"code": "return await tools.slack.send({ channel: '#people-ops', thread: '1760.42', text: draft })"}),
        ("skill", {"id": "chat-ops"}),
        ("shell", {"command": "cargo clippy --all-targets --locked -- -D warnings"}),
        ("execute", {"code": "return search({ query: 'slack approved channels' })"}),
        ("shell", {"command": "rg -l 'approvedChannels' ~/code/chat-tools"}),
        ("read", {"path": "~/.config"}),
        ("read", {"path": "~/code/chat-tools/README.md"}),
        ("read", {"path": "~/code"}),
        ("read", {"path": "~/code/chat-tools"}),
        ("shell", {"command": "rg -n 'approvedChannels|config.json|signature' src"}),
        ("shell", {"command": "cargo test --locked"}),
    ]
    group = [part(f"call_ir_{i}", name, input, i * 9_000, i * 9_000 + 8_000) for i, (name, input) in enumerate(calls)]
    group[-1]["time"]["completed"] = base + 108_000
    failing = [
        part("call_ir_f0", "read", {"path": "~/code/chat-tools/config.json"}, 200_000, 201_000),
        part("call_ir_f1", "edit", {"path": "~/code/chat-tools/config.json"}, 202_000, 203_000),
        part("call_ir_f2", "shell", {"command": "cargo test --locked --test approvals"}, 204_000, 226_000, status="error",
             output="test approvals::private_channels ... FAILED"),
    ]
    messages = [
        assistant("msg_ir_lead", "Found her thread in `#people-ops`. Here’s what I’d send."),
        {"id": "msg_ir_question", "type": "assistant", "content": [{
            "type": "tool", "id": "call_ir_question", "name": "question",
            "state": {"status": "completed", "input": {"questions": [question]}, "content": [],
                      "metadata": {"answers": [["Send it"]]}}}]},
        assistant("msg_ir_why", "The send had failed because the channel wasn’t approved, so I fixed that."),
        {"id": "msg_ir_tools", "type": "assistant", "content": group},
        assistant("msg_ir_more", "Then I added the private channel and reran the approval tests."),
        {"id": "msg_ir_failed", "type": "assistant", "content": failing},
    ]
    if running:
        started = int(time.time() * 1000) - 14_000
        failing[-1] = {"type": "tool", "id": "call_ir_f2", "name": "shell",
                       "state": {"status": "running", "input": {"command": "cargo test --locked --test approvals"},
                                 "content": [{"type": "text", "text": "running 12 tests"}]},
                       "time": {"created": started, "ran": started}}
        return messages
    return messages + [assistant("msg_ir_end", "One approval test still fails on private channels; I’ll look at that next.")]


RUN_ERRORS = {
    "content-filter": {"type": "provider.content-filter", "message": "Provider blocked the response"},
    "rate-limit": {"type": "provider.rate-limit", "message": "Rate limit reached for requests. Please try again in 20s.", "status": 429},
    "network": {"type": "provider.transport", "message": "fetch failed"},
    "context": {"type": "provider.invalid-request", "message": "prompt is too long: 214733 tokens > 200000 maximum", "status": 400},
    "no-route": {"type": "provider.no-route", "message": "Model unavailable: fixture/fixture-model"},
    "stopped": {"type": "aborted", "message": "Aborted"},
}
RUN_ERROR_PROMPT = "Tighten the drawer's settle velocity and run the drawer tests."


def run_error_messages(kind):
    """Fictional: a prompt, then a turn of 9 tools over 3m 40s that ends early."""
    base = 1_760_000_000_000
    calls = [("read", {"path": f"OpenCode/Drawer{n}.swift"}) for n in range(4)] \
        + [("edit", {"path": "OpenCode/SessionDrawerContainer.swift"}), ("edit", {"path": "OpenCode/DrawerPeek.swift"})] \
        + [("shell", {"command": "swift test --filter Drawer"}) for _ in range(3)]
    parts = [{"type": "tool", "id": f"call_re_{i}", "name": name,
              "state": {"status": "completed", "input": input, "content": [{"type": "text", "text": "ok"}]},
              "time": {"created": base + i * 24_000, "ran": base + i * 24_000, "completed": base + i * 24_000 + 20_000}}
             for i, (name, input) in enumerate(calls)]
    parts[-1]["time"]["completed"] = base + 220_000
    prompt = {"id": "msg_re_prompt", "type": "user", "text": RUN_ERROR_PROMPT}
    lead = assistant("msg_re_lead", "I'll tighten the drawer's settle velocity and run the drawer tests.")
    if kind == "no-route":
        return [prompt, {"id": "msg_re_idle", "type": "idle", "outcome": "failed", "error": dict(RUN_ERRORS[kind])}]
    if kind == "retry":
        retry = {"attempt": 2, "at": int(time.time() * 1000) + 30_000, "error": dict(RUN_ERRORS["rate-limit"])}
        return [prompt, lead, {"id": "msg_re_tools", "type": "assistant", "content": parts[:3], "retry": retry}]
    if kind == "network":
        parts = parts + [{"type": "text", "text": "Checking how the drawer settles after a fast flick."}]
    error = dict(RUN_ERRORS[kind])
    # The run's idle message repeats its last step's error, as V2 records it.
    return [prompt, lead, {"id": "msg_re_tools", "type": "assistant", "content": parts, "error": error},
            {"id": "msg_re_end", "type": "idle", "outcome": "interrupted" if kind == "stopped" else "failed",
             **({} if kind == "stopped" else {"error": dict(error)})}]


def job_shell(job):
    """A shell job's shell, listed under its owner as the server lists it."""
    return {
        "id": job["shellID"], "status": "running", "command": job["command"], "cwd": approvals.DIRECTORY,
        "shell": "/bin/zsh", "file": f"/tmp/{job['shellID']}.out",
        "metadata": {"sessionID": job["sessionID"], "background": True}, "time": {"started": job["time"]["started"]},
    }


def tool(status):
    state = {"status": status, "input": {"command": "swift test --filter SessionLayoutTests", "description": "Check session layout"},
             "content": [{"type": "text", "text": "Building fixture…\n✓ composer layout\n" + ("✓ transcript scrolling\n2 tests passed." if status == "completed" else "Checking transcript scrolling…")} ]}
    if status == "error":
        state["error"] = {"type": "fixture", "message": "Fixture failure: the composer covered the last transcript row."}
    return {"id": "msg_lab_tool", "type": "assistant", "content": [{"type": "tool", "id": "call_lab_test", "name": "shell", "state": state}]}


class Fixture(approvals.Fixture):
    def __init__(self):
        super().__init__()
        # Where the fixture serves, for links to its own pages.
        self.port = 4110
        # `/lab/auth`: refuse every API request with a 401, as a server whose
        # password changed does; live event streams end so the app reconnects.
        self.rejects_auth = False
        # `/lab/reconnect`: live event streams end when this changes, so the
        # app reconnects and reconciles with a REST read.
        self.stream_epoch = 0
        # `/lab/latency`: every `/api/` read waits this long (ms), as a slow link does.
        self.api_latency_ms = 0
        # ...and the event stream's handshake this long (`eventMs`), so a resume
        # read can end before the stream connects and the reconnect reads again.
        self.event_latency_ms = 0
        # Unit tests replay the showcase faster; recordings always run at 1.
        self.showcase_time_scale = 1.0
        # `/lab/time-scale`: render-time slow-motion speed (1.0, 0.5, 0.25, 0.1).
        self.time_scale = 1.0
        self.stream_text_cadence = "steady"
        self.stream_text_paragraphs = 2
        self.stream_text_running = False
        self.stream_text = {
            "startedAt": None, "durationMs": 0, "virtualDurationMs": 0,
            "active": False, "fired": 0, "total": 0, "lateMs": 0,
            "cadence": "steady", "scale": 1.0, "moments": {},
        }
        self.generation = 0
        self.queued_inputs = []
        self.delivered_notices = []
        self.cancelled_inbox_ids = set()
        self.queue_admission_delay = 2
        self.queue_promotion_delay = 2
        # Auto Rename's wait while the server writes a title.
        self.auto_title_delay = 2.0
        self.window_stream_active = False
        self.window_stream_revision = 0
        self.window_stream_suffix = ""
        self.window_marks = []
        self.page_response_delay = 0
        self.hold_promotion = False
        # Steering messages released together are taken this far apart, one
        # per step, like a run taking them at its next steps.
        self.promotion_interval = 0
        self.last_promotion_at = 0
        # Uploads: "ok", "fail" (500 after reading), or "missing" (route and paths.tmp absent).
        self.upload_mode = "ok"
        self.upload_chunk_delay = 0
        self.uploads = []
        # File reads: Range support (off, like servers before it) and a throttle.
        self.file_ranges = False
        self.file_bytes_per_second = 0
        # Milliseconds before each file read answers: a link's round trip.
        self.file_latency_ms = 0
        # The `images` checkpoint's slow reads hold until their path is released
        # (or their time runs out): relative path -> Event.
        self.image_releases = {}
        self.held_images = set()
        self.image_link_release = threading.Event()
        self.image_link_release.set()
        self.file_reads = []
        # Phone Reports: sessions the app creates and the prompts it queues.
        # They outlive checkpoint selection, like a real server's sessions.
        self.report_sessions = {}
        self.report_prompts = []
        # The next N report prompts fail with a 500, like a server out of disk.
        self.report_failures = 0
        # The next N session prompts fail with a 502 before the server sees
        # them, like a proxy dropping the request (`/lab/send-failures`), or
        # with another status: the app retries a 5xx itself, but not a 4xx.
        self.send_failures = 0
        self.send_failure_status = 502
        # The next N reads of the root session's newest page answer 503, like a
        # server restarting: the app retries them (`/lab/page-failures`).
        self.page_failures = 0
        self.uploaded_files = {}
        # Playground: unique message IDs across resets, and live speed settings.
        self.pg_counter = 0
        self.pg_tps = 40
        self.pg_delay = 0.7
        self.pg_log = []
        # Interrupting ends parent runs without resetting the session or its child.
        self.pg_epoch = 0
        # The simulator appearance the panel last set, and the simulator to set it on.
        self.appearance = None
        self.device = None
        # The session header style the panel last chose; the DEBUG app reads it here.
        self.header_style = None
        # Workload replay mode: serves a sanitized recording with real timing, speeds, and loop.
        self.replay_bundle = None
        self.replay_file = None
        self.replay_speed = 1.0
        self.replay_loop = False
        self.replay_epoch = 0
        self.replay_started_monotonic = None
        self.replay_status = {
            "active": False, "file": None, "speed": 1.0, "loop": False,
            "startedAt": None, "durationMs": 0, "firedEvents": 0, "totalEvents": 0,
            "loopsCompleted": 0, "lateMs": 0, "primaryRootSessionID": None,
        }
        self.replay_projects = []
        self.replay_models = []
        self.replay_sessions = {}
        self.replay_all_sessions = {}
        self.replay_active_ids = set()
        self.replay_messages = {}
        self.replay_settled_messages = {}
        self.replay_inboxes = {}
        self.replay_shells = {}
        self.replay_shell_outputs = {}
        self.replay_permissions = {}
        self.replay_forms = {}
        self.replay_events = []
        self.replay_primary_root = None
        self.replay_primary_child = None
        self.select("intro")

    def select(self, checkpoint):
        if checkpoint not in KEYS:
            raise ValueError("Unknown checkpoint: " + checkpoint)
        with self.condition:
            self.checkpoint = checkpoint
            self.generation += 1
            # Folder listings: each read (its path, and any location it named),
            # and how many to fail next (`/lab/folders`).
            self.folder_reads = []
            self.folder_failures = 0
            # A staged undo's boundary (`POST …/revert/stage`), and where a new prompt made it final.
            self.revert = None
            self.revert_dropped = None
            self.revert_actions = []
            self.viewed = {}
            # The root session's folder when it's gone (a removed worktree,
            # `/lab/folder-gone`): prompts answer V2's tagged 404 until a
            # `POST …/move` takes it back to its project's folder.
            self.gone_folder = None
            self.moves = []
            self.view_receipts = []
            self.sent_messages = []
            self.prior_messages = []
            self.bottom_loading_stage = None
            self.bottom_loading_active = False
            # The session's model, as `POST …/model` last set it (`model-switched` messages record each change).
            self.session_model = dict(LAB_MODEL)
            self.model_switches = []
            # Agent Selection: each `POST …/agent` body's agent, in order.
            self.agent_switches = []
            # `fixture`, or the model picker's fictional `picker` catalog.
            self.model_catalog = "fixture"
            # What Server Voice asks (`GET /api/experimental/voice/models`):
            # `ready`, `no-key`, `too-old` (404s), or `offline` (no answer).
            self.voice_models = "ready"
            # Seconds the models answer takes: a slow server right after launch.
            self.voice_models_delay = 0
            self.queued_inputs = []
            self.delivered_notices = []
            self.cancelled_inbox_ids = set()
            self.queue_tail_count = 0
            # Every session prompt POST: its ID and what the fixture did with it.
            self.prompt_posts = []
            # Slash-command POSTs (`POST /api/session/{id}/command`) and file-search queries (`GET /api/fs/find`).
            self.command_posts = []
            self.find_queries = []
            self.mention_searches = []
            self.serves_mentions = False
            # Older roots `GET /api/session` pages through (`POST /lab/session-history`).
            self.history_sessions = 0
            # Session sheet: context usage, cost, project, and recorded actions.
            self.context_tokens = None
            self.cost = None
            self.global_project = False
            self.title_override = None
            self.auto_title_delay = 2.0
            self.first_user_text = None
            self.sheet_actions = []
            self.compactions = []
            # Seconds queued, then running, so the native rows are observable.
            self.compact_delays = (3, 3)
            self.forked = False
            # Stop presses the server received, so a test can prove one never came.
            self.interrupts = 0
            # Background work: whether it has ended, or ends on an app mark.
            self.background_ended = False
            self.background_end_mark = None
            # Extra running subagents and whether the shells run, for `/lab/background-work`.
            self.background_extra_children = []
            self.background_shells_running = True
            # `/lab/background-work {counts}`: (subagents, shells) running, or None.
            self.background_counts = None
            # `/lab/background-work {history: true}`: a long thread above the work.
            self.background_history = False
            # The ids of the counted shells running now, in COUNT_SHELLS order, and
            # every shell id this checkpoint has listed: like the server, a shell
            # that starts again gets a new id rather than an ended one's.
            self.count_shell_ids = []
            self.listed_shell_ids = set()
            # `move-background`: whether Move to Background has moved the watcher.
            self.background_moved = False
            # `background-jobs`: every job announced so far by id (Job.Info), whether
            # the subagent runs, and each `POST /api/experimental/job/<id>/cancel`.
            self.lab_jobs = {}
            self.lab_job_child_running = False
            self.job_cancels = []
            self.uploads = []
            self.file_ranges = False
            self.file_revision = ""
            self.file_bytes_per_second = 0
            self.file_latency_ms = 0
            for event in self.image_releases.values():
                event.set()
            self.image_releases = {}
            self.held_images.clear()
            self.image_link_release.set()
            self.file_reads = []
            # A test that slows promotion must not leak into the next checkpoint.
            self.queue_promotion_delay = 2
            self.queue_admission_delay = 2
            # Seconds an idle prompt waits in the inbox before delivery (`/lab/idle-admission`).
            self.idle_admission_delay = 0
            # `/lab/showcase`: its run, the subagent it holds, and its background shells.
            self.showcase = {"startedAt": None, "durationMs": 0, "active": False, "fired": 0, "lateMs": 0}
            self.showcase_running = False
            self.showcase_child_busy = 0
            self.showcase_shells = {}
            # `/lab/shell-glyph`: when its output script started (monotonic s).
            self.shell_glyph_started = None
            # `/lab/stream-text`: deterministic token stream and its running state.
            self.stream_text_running = checkpoint == "stream-text"
            self.stream_text = {
                "startedAt": None, "durationMs": 0, "virtualDurationMs": 0,
                "active": False, "fired": 0, "total": 0, "lateMs": 0,
                "cadence": self.stream_text_cadence, "scale": self.time_scale, "moments": {},
            }
            self.rejects_auth = False
            self.api_latency_ms = 0
            self.event_latency_ms = 0
            # `/lab/other-session`: other root sessions in the drawer, their runs and requests.
            self.other_sessions = {}
            self.other_permissions = []
            self.merging_active = False
            self.browsing_reply_rewrites = {}
            if checkpoint == "synthetic":
                self.queued_inputs = [{
                    "id": "msg_lab_synthetic_notice", "type": "synthetic",
                    "payload": {"text": '<shell command="echo hello">raw model-facing data</shell>',
                                "description": "echo hello", "metadata": {"source": "shell", "state": "completed"}},
                }]
            if checkpoint == "subagent-notice":
                # The inbox shape a real subagent completion takes while its parent
                # waits on something else (here, captured from a live server).
                self.queued_inputs = [{
                    "id": "msg_lab_subagent_notice", "sessionID": ROOT, "time": {"created": int(time.time() * 1000)},
                    "type": "synthetic", "delivery": "steer",
                    "payload": {"text": f'<subagent sessionID="{CHILD}" state="completed" description="Small fixes: labels, rename test, awake">\n'
                                        "The baseline rename UI run is still going.\n</subagent>",
                                "description": "Small fixes: labels, rename test, awake",
                                "metadata": {"source": "subagent", "childID": CHILD, "agent": "General", "state": "completed"}},
                }]
            if checkpoint == "compaction-states":
                self.queued_inputs = [{"id": "msg_lab_compaction_queued", "type": "compaction", "payload": {}}]
            if checkpoint == "spacing-pending":
                self.queued_inputs = [
                    {"id": "msg_lab_spacing_steer", "type": "user", "delivery": "steer",
                     "payload": {"text": "Check the steering row too."}},
                    {"id": "msg_lab_spacing_queued_notice", "type": "synthetic",
                     "payload": {"text": "<shell>raw model-facing data</shell>", "description": "swift test",
                                 "metadata": {"source": "shell", "state": "completed"}}},
                ]
            self.prompt_running = False
            self.reply_count = 0
            self.streaming_replies = 0
            # Stop ends the prompt replies streaming in this epoch.
            self.run_epoch = getattr(self, "run_epoch", 0) + 1
            self.live_replies = []
            self.reply_delay = 1.5
            self.window_stream_active = False
            self.window_stream_revision = 0
            self.window_stream_suffix = ""
            self.window_marks = []
            self.page_response_delay = 0
            self.hold_promotion = False
            self.promotion_interval = 0
            self.last_promotion_at = 0
            self.pg_active = 0
            self.pg_counter = 0
            self.pg_working = False
            self.pg_continuous = False
            self.pg_child_busy = 0
            self.pg_glyph_held = False
            self.pg_glyph_release = False
            self.replay_epoch = getattr(self, "replay_epoch", 0) + 1
            if hasattr(self, "replay_status"):
                self.replay_status["active"] = False
            mode = checkpoint if checkpoint in ("permission", "question") else "expired"
            super().reset(mode, emit_event=False)
            # Discard old pending events while keeping sequence numbers monotonic.
            self.events.clear()
            if checkpoint == "replay":
                self._prepare_replay_from_bundle()
                return self.snapshot()
            self.emit("form.created" if self.has_question else "form.replied")
            for identifier in (ROOT, CHILD):
                # Background work keeps the subagent running under an idle session.
                busy = self.running or (identifier == CHILD and checkpoint in ("background-work", "subagent"))
                self.push(
                    "session.execution.started" if busy else "session.execution.succeeded",
                    {"sessionID": identifier},
                )
            return self.snapshot()

    @property
    def running(self):
        if getattr(self, "checkpoint", None) == "replay":
            return bool(getattr(self, "replay_active_ids", None)) or bool(getattr(self, "replay_status", {}).get("active"))
        return self.prompt_running or self.window_stream_active or getattr(self, "showcase_running", False) \
            or getattr(self, "stream_text_running", False) \
            or self.pg_active > 0 or self.pg_working or self.checkpoint in ("tool-running", "shell-glyph", "permission", "question", "synthetic", "subagent-notice", "spacing", "spacing-pending", "inline-rows-running", "move-background", "run-retry", "typography-session")

    def snapshot(self):
        state = super().snapshot()
        if hasattr(self, "checkpoint"):
            state.update(lab="session-rendering-v1", checkpoint=self.checkpoint, generation=self.generation,
                         index=KEYS.index(self.checkpoint), checkpoints=[{"id": key, "title": title, "description": desc} for key, title, desc in STEPS])
            state.update(viewed=self.viewed, viewReceipts=self.view_receipts)
            state.update(windowStreamActive=self.window_stream_active, windowStreamRevision=self.window_stream_revision,
                         showcase=copy.deepcopy(self.showcase),
                         streamText=copy.deepcopy(getattr(self, "stream_text", {})),
                         timeScale=getattr(self, "time_scale", 1.0))
            state.update(windowMarks=copy.deepcopy(self.window_marks))
            state.update(revert=getattr(self, "revert", None), revertActions=copy.deepcopy(getattr(self, "revert_actions", [])))
            state.update(uploadMode=self.upload_mode, uploads=copy.deepcopy(self.uploads))
            state.update(sendFailures=self.send_failures, promptPosts=copy.deepcopy(self.prompt_posts),
                         commandPosts=copy.deepcopy(getattr(self, "command_posts", [])),
                         findQueries=copy.deepcopy(getattr(self, "find_queries", [])),
                         mentionSearches=list(getattr(self, "mention_searches", [])),
                         queuedInputs=[item["id"] for item in self.queued_inputs], running=self.running,
                         sessionModel=copy.deepcopy(self.session_model), modelSwitches=copy.deepcopy(self.model_switches),
                         agentSwitches=list(self.agent_switches))
            state.update(fileRanges=self.file_ranges, fileReads=copy.deepcopy(self.file_reads))
            state.update(contextTokens=self.context_tokens, contextWindow=CONTEXT_WINDOW, cost=self.cost,
                         globalProject=self.global_project, title=self.title(),
                         sheetActions=copy.deepcopy(self.sheet_actions), forked=self.forked, interrupts=self.interrupts,
                         interruptResumed=getattr(self, "last_interrupt_resume", None),
                         goneFolder=getattr(self, "gone_folder", None), moves=copy.deepcopy(getattr(self, "moves", [])),
                         jobs=copy.deepcopy(list(self.lab_jobs.values())), jobCancels=list(self.job_cancels))
            state.update(playground={"working": self.pg_working, "continuous": self.pg_continuous, "active": self.pg_active,
                                     "tps": self.pg_tps, "delayMs": int(self.pg_delay * 1000),
                                     "log": copy.deepcopy(self.pg_log)}, appearance=self.appearance,
                         headerStyle=copy.deepcopy(self.header_style))
            if hasattr(self, "replay_status"):
                state.update(replay=self.replay_snapshot_info())
        if hasattr(self, "folder_reads"):
            state.update(folderReads=copy.deepcopy(self.folder_reads), folderFailures=self.folder_failures)
        if hasattr(self, "report_sessions"):
            state.update(reportSessions=copy.deepcopy(self.report_sessions), reportPrompts=[
                {key: value for key, value in prompt.items() if key != "message"} for prompt in self.report_prompts])
        return state

    def title(self):
        return self.title_override or "Session rendering lab"

    def messages(self):
        messages = self.reverted(copy.deepcopy(self.checkpoint_messages()))
        if self.context_tokens is not None:
            # The TUI reads the newest assistant message with usage.
            for message in reversed(messages):
                if message.get("type") == "assistant":
                    tokens = self.context_tokens
                    message.update(model=dict(LAB_MODEL), tokens={
                        "input": tokens * 70 // 100, "output": tokens * 5 // 100, "reasoning": 0,
                        "cache": {"read": tokens - tokens * 70 // 100 - tokens * 5 // 100, "write": 0}})
                    break
        # Each compaction sits where it started, after the newest message then.
        for compaction in self.compactions:
            entry = {key: value for key, value in copy.deepcopy(compaction).items() if key != "after"}
            ids = [message.get("id") for message in messages]
            after = compaction.get("after")
            messages.insert(ids.index(after) + 1 if after in ids else 0 if after is None else len(messages), entry)
        return messages

    def checkpoint_messages(self):
        if self.checkpoint == "empty":
            return copy.deepcopy(self.sent_messages)
        if self.checkpoint == "history":
            return ([{"id": f"msg_history_{i:03d}", "type": "user", "text": f"History message {i:03d}"} for i in range(1, 241)]
                    + self.sent_messages)
        messages = [{"id": "msg_lab_user", "type": "user", "text": self.first_user_text or "Help me improve the session screen. Show me what you find and explain the changes."}]
        if self.checkpoint == "long":
            # Keep the shared rewind anchor inside the app's initial 30-message
            # REST window, while exceeding its 20-row visible window.
            for i in range(1, 13):
                if i == 12 and self.prior_messages:
                    messages += copy.deepcopy(self.prior_messages)
                suffix = self.window_stream_suffix if i == 12 else ""
                extra = self.browsing_reply_rewrites.get(i, "")
                user_text = f"Review detail {i}: what happens when the conversation gets longer?"
                reply_body = f"### Detail {i}\n\n{PROSE}{extra}\n\n- Keep earlier messages readable.\n- Leave the composer accessible.{suffix}"
                messages += [{"id": f"msg_lab_user_{i}", "type": "user", "text": user_text},
                             assistant(f"msg_lab_reply_{i}", reply_body)]
                if i == 10 and self.bottom_loading_active:
                    extra_user = "\n".join(
                        ["Review detail 10a: what happens when the conversation gets longer?"]
                        + [f"Step {k}: verify bottom alignment." for k in range(2, 10)]
                    )
                    extra_paragraphs = "\n\n".join(
                        [f"Paragraph {p}: {PROSE}" for p in range(1, 7)] + [PROSE]
                    )
                    extra_reply = (
                        f"### Detail 10a\n\n{extra_paragraphs}\n\n"
                        "- Keep earlier messages readable.\n- Leave the composer accessible."
                    )
                    messages += [
                        {"id": "msg_lab_user_10a", "type": "user", "text": extra_user},
                        assistant("msg_lab_reply_10a", extra_reply),
                    ]
            return messages + self.sent_messages
        if self.checkpoint == "far":
            # Inside the 30-message window, so the whole way is on the phone.
            for i in range(1, 15):
                messages += [{"id": f"msg_lab_far_user_{i}", "type": "user", "text": f"Far question {i}"},
                             assistant(f"msg_lab_far_reply_{i}", f"### Far part {i}\n\n" + "\n\n".join([PROSE] * 16) + f"\n\nFar reply {i} ends here.")]
            return messages + self.sent_messages
        if self.checkpoint == "tool-groups":
            # Inside the 30-message window: each turn's group has its own count,
            # so every "Used N Shell" row is unique.
            for i in range(1, 10):
                messages += [{"id": f"msg_lab_user_{i}", "type": "user", "text": f"Check step {i} of the layout fix."},
                             {"id": f"msg_lab_tools_{i}", "type": "assistant", "content": [{
                                 "type": "tool", "id": f"call_lab_group_{i}_{n}", "name": "shell",
                                 "state": {"status": "completed", "input": {"command": f"swift test --filter Step{i}Case{n}"},
                                           "content": [{"type": "text", "text": "ok"}]},
                             } for n in range(1, i + 2)]},
                             assistant(f"msg_lab_reply_{i}", f"Step {i} checks out. {PROSE}")]
            return messages + self.sent_messages
        if self.checkpoint in ("tool-mix-failed", "tool-mix-notice-failed"):
            calls = [("read", {"path": f"OpenCode/Screen{n}.swift"}) for n in range(9)] \
                + [("shell", {"command": "swift test"}), ("shell", {"command": "git status"})] \
                + [("opencode_image_edit", {"path": "pitch.png"}) for n in range(7)] + [("grep", {"pattern": "Used"})]
            failures = {17: "the edit timed out"} if self.checkpoint == "tool-mix-failed" \
                else {2: "file not found", 12: "the edit timed out", 18: "no matches"}
            content = []
            for index, (name, input) in enumerate(calls):
                state = {"status": "completed", "input": input, "content": [{"type": "text", "text": "ok"}]}
                if index in failures:
                    state.update(status="error", error={"type": "fixture", "message": f"Fixture failure: {failures[index]}."})
                content.append({"type": "tool", "id": f"call_lab_mix_{index}", "name": name, "state": state})
            messages.append({"id": "msg_lab_tool_mix", "type": "assistant", "content": content})
            if self.checkpoint == "tool-mix-notice-failed":
                messages.append({"id": "msg_lab_tool_mix_notice", "type": "synthetic",
                                 "text": "<shell>private model-facing output</shell>", "description": "swift test --parallel",
                                 "metadata": {"source": "shell", "state": "error"}})
            messages += [assistant("msg_lab_tool_mix_reply", "Six of the seven pitches came back; one edit timed out."),
                         {"id": "msg_lab_tool_one", "type": "assistant", "content": [{
                             "type": "tool", "id": "call_lab_one", "name": "grep",
                             "state": {"status": "completed", "input": {"pattern": "Failed"}, "content": [{"type": "text", "text": "ok"}]}}]}]
            return messages + self.sent_messages
        if self.checkpoint in ("inline-rows", "inline-rows-running"):
            return messages + inline_rows_messages(running=self.checkpoint == "inline-rows-running") + self.sent_messages
        if self.checkpoint == "narration":
            return messages + narration_messages() + self.sent_messages
        if self.checkpoint in ("days", "days-yesterday"):
            return days_conversation(self.checkpoint == "days") + self.sent_messages
        if self.checkpoint == "typography":
            return messages + [assistant("msg_lab_typography", TYPOGRAPHY)] + self.sent_messages
        if self.checkpoint == "typography-session":
            showcase_turn = """# Effect rc.118 upgrade

Moving from `rc.112` fixed **three subtle bugs** in how schemas and streams behave.

## Core changes

### 1. Ordered rules & stream filter

1. **Permission order:** `ConfigPermissionV1` decodes into an ordered list.
2. **Empty schemas:** `emptyInputJsonSchema` replaces the check in `ai`.

```swift
let events = provider.stream(req)
  .filter { !$0.isEmpty } // skip keep-alive
```"""
            return [
                {"id": "msg_lab_user", "type": "user", "text": "Summarize the rc.118 upgrade and check the tests."},
                spacing_tools("msg_lab_typo_tools", [
                    ("read", "packages/core/src/permission.ts"),
                    ("read", "packages/core/src/schema.ts"),
                    ("read", "packages/core/src/stream.ts"),
                    ("shell", "bun run test"),
                    ("shell", "git diff v2"),
                ]),
                assistant("msg_lab_typography", showcase_turn),
            ] + self.sent_messages
        if self.checkpoint == "typography-bugs":
            at = MESSAGES_NOW - 180 * 60_000
            reply = r"""# Upgrade `rc.118` ($\Delta t = 14\text{ ms}$)

## Why `Stream.takeUntil` changed

Check `OpenCode/SessionView.swift` alongside `ConfigPermissionV1` — **bold lead-ins** stay crisp while file links keep their background pill.

### Bound $t_1 < t_0$ in `v2`

| Case | Before | After |
| --- | --- | --- |
| Cold start | 111 ms | 89 ms |
| Warm cached | 248 ms | 114 ms |"""
            return messages + [assistant(opencode_id("msg", at + 15_000, 2), reply)] + self.sent_messages
        if self.checkpoint == "math-diagrams":
            return messages + [assistant("msg_lab_math_diagrams", MATH_DIAGRAMS)] + self.sent_messages
        if self.checkpoint.startswith("spacing"):
            return messages + spacing_messages(self.checkpoint) + self.sent_messages
        if self.checkpoint == "link-icons":
            return messages + [
                assistant("msg_lab_link_icons_login", LINK_ICONS_LOGIN),
                {"id": "msg_lab_link_icons_user", "type": "user", "text": "Where’s everything else?"},
                assistant("msg_lab_link_icons_mix", LINK_ICONS_MIX),
            ] + self.sent_messages
        if self.checkpoint == "session-links":
            return messages + [assistant("msg_lab_session_links", SESSION_LINKS_REPLY)] + self.sent_messages
        if self.checkpoint == "rich-link-arrival":
            return messages + [
                assistant("msg_lab_arrival_links", "Review [#1240](https://github.com/acme/widget/pull/1240), the [guide](https://example.com/guides/background-transfers) and [the post](https://x.com/example_dev/status/1844000000000000001)."),
                {"id": "msg_lab_arrival_question", "type": "user", "text": "What should I test next?"},
                assistant("msg_lab_arrival_below", "Check that this paragraph moves smoothly as the link titles arrive above it."),
            ] + self.sent_messages
        if self.checkpoint == "rich-link-previews":
            return messages + [
                assistant("msg_lab_rich_lone", "Not yet. [#1240](https://github.com/acme/widget/pull/1240) is still open, and one check fails on iOS 18."),
                {"id": "msg_lab_rich_user", "type": "user", "text": "Why do uploads keep retrying forever on bad networks?"},
                assistant("msg_lab_rich_links", """It’s [acme/widget#1234](https://github.com/acme/widget/issues/1234) in [acme/widget](https://github.com/acme/widget): the retry policy waits a fixed 2 s and never gives up.

[Example Dev’s post](https://x.com/example_dev/status/1844000000000000001) has the production numbers, and [this one](https://x.com/deleted_post/status/1844000000000000009) is gone. For the team: [Resilient uploads](https://www.youtube.com/watch?v=aBcD3fGh1jK) and [Background transfers](https://docs.example.org/guides/background-transfers).
"""),
                {"id": "msg_lab_rich_user_2", "type": "user", "text": "What landed?"},
                assistant("msg_lab_rich_pair", "[#1251](https://github.com/acme/widget/pull/1251) merged full jitter; the core change is [a1b2c3d](https://github.com/acme/widget/commit/a1b2c3d4e5f60718293a4b5c6d7e8f9012345678)."),
            ] + self.sent_messages
        if self.checkpoint == "image-links":
            return messages + [assistant("msg_lab_image_links", "Here’s the screenshot:\n\nhttps://images.example.com/harbor.png\n\nAnd the [portrait](https://images.example.com/portrait.PNG?size=small).\n\nThe [unavailable image](https://images.example.com/missing.png) stays a link.\n\nThat’s the full set.")] + self.sent_messages
        if self.checkpoint == "session-media":
            return messages + session_media_messages() + self.sent_messages
        if self.checkpoint == "rich-link-singles":
            def turn(i, question, answer):
                return [{"id": f"msg_lab_single_user_{i}", "type": "user", "text": question}, assistant(f"msg_lab_single_{i}", answer)]
            return messages + turn(1, "Which issue is it?", "It’s [#1234](https://github.com/acme/widget/issues/1234).") \
                + turn(2, "And the fix?", "[a1b2c3d](https://github.com/acme/widget/commit/a1b2c3d4e5f60718293a4b5c6d7e8f9012345678) on main.") \
                + turn(3, "Who posted the numbers?", "[Example Dev](https://x.com/example_dev/status/1844000000000000001) did.") \
                + turn(4, "Is there a talk?", "Yes: [Resilient uploads](https://www.youtube.com/watch?v=aBcD3fGh1jK).") \
                + turn(5, "Where are the docs?", "[Background transfers](https://docs.example.org/guides/background-transfers).") \
                + turn(6, "And the deleted post?", "[It’s gone](https://x.com/deleted_post/status/1844000000000000009).") \
                + turn(7, "And the merged PR?", "[#1251](https://github.com/acme/widget/pull/1251) merged yesterday.") \
                + turn(8, "Which repo?", "[acme/widget](https://github.com/acme/widget).") \
                + self.sent_messages
        if self.checkpoint == "images-bento":
            replies = []
            for count, ask in [(1, "Show me the harbor."), (2, "And the two street shots?"), (3, "The atrium set?"), (4, "The four night passes?"), (6, "Everything from the roof pass?")]:
                replies.append({"id": f"msg_lab_bento_user_{count}", "type": "user", "text": ask})
                replies.append(assistant(f"msg_lab_bento_{count}", BENTO_REPLY.format(lead="Here it is:" if count == 1 else f"Here are all {count}:", names=bento_names(count))))
            return messages + replies + self.sent_messages
        if self.checkpoint == "images":
            return messages + [
                assistant("msg_lab_images_one", IMAGES_REPLY_ONE),
                {"id": "msg_lab_images_user", "type": "user", "text": "And the title screen bits?"},
                assistant("msg_lab_images_two", IMAGES_REPLY_TWO),
            ] + self.sent_messages
        if self.checkpoint == "link-previews":
            return messages + [
                assistant("msg_lab_links_one", LINK_PREVIEW_SINGLE),
                {"id": "msg_lab_links_user", "type": "user", "text": "Anything else on scroll physics?"},
                assistant("msg_lab_links_several", LINK_PREVIEW_SEVERAL),
            ] + self.sent_messages
        messages.append(assistant("msg_lab_prose", PROSE))
        if self.checkpoint in ("playground", "showcase"):
            return messages + self.sent_messages
        if self.checkpoint in ("tool-image", "tool-images"):
            count = 1 if self.checkpoint == "tool-image" else 4
            messages.append({"id": "msg_lab_read_images", "type": "assistant", "content": [{
                "type": "tool", "id": "call_lab_read", "name": "read",
                "state": {"status": "completed", "input": {"path": "fixture-images"},
                          "content": [{"type": "text", "text": "Image read successfully"}]
                            + [{"type": "file", "mime": "image/png", "name": f"preview-{i + 1}.png", "uri": LAB_IMAGE_URIS[i]}
                               for i in range(count)]},
            }]})
            return messages + self.sent_messages
        if self.checkpoint == "compaction-states":
            tokens = {"input": 41200, "output": 1800, "reasoning": 240, "cache": {"read": 12000, "write": 0}}
            messages += [
                {"id": "msg_lab_compaction_done", "type": "compaction", "status": "completed", "reason": "manual", "recent": "",
                 "summary": "## Summary\n\n- Kept the composer layout plan.\n- Dropped exploratory logs.", "tokens": tokens},
                {"id": "msg_lab_compaction_provider", "type": "compaction", "status": "completed", "reason": "auto",
                 "summary": "", "recent": "", "providerContext": {"id": "ctx_lab"}},
                {"id": "msg_lab_compaction_cancelled", "type": "compaction", "status": "failed", "reason": "manual",
                 "error": {"type": "aborted", "message": "Aborted"}},
                {"id": "msg_lab_compaction_failed", "type": "compaction", "status": "failed", "reason": "auto",
                 "error": {"type": "unknown", "message": "Compaction summary reached the output token limit"}, "tokens": tokens},
                {"id": "msg_lab_compaction_running", "type": "compaction", "status": "running", "reason": "auto",
                 "summary": "", "recent": ""},
            ]
            return messages
        if self.checkpoint == "synthetic":
            messages += [tool("completed"), {
                "id": "msg_lab_completed_notice", "type": "synthetic",
                "text": "<shell>private model-facing output</shell>", "description": "Check session layout",
                "metadata": {"source": "shell", "state": "completed"},
            }, assistant("msg_lab_notice_answer", "The layout checks passed."), {
                "id": "msg_lab_standalone_notice", "type": "synthetic",
                "text": "<shell>private model-facing output</shell>", "description": "Finish verification",
                "metadata": {"source": "shell", "state": "completed"},
            }]
            return messages
        if self.checkpoint == "subagent-notice":
            messages.append(assistant("msg_lab_notice_reply", "I started a subagent on the small fixes and will pick up its result."))
            return messages + self.delivered_notices
        if self.checkpoint == "browser":
            base = f"http://127.0.0.1:{self.port}"
            messages.append(assistant("msg_lab_links", f"Two pages to read:\n\n- [Links that keep the conversation open]({base}/lab/page/article)\n- [Page reader notes]({base}/lab/page/docs)\n\nOpen one and ask me about it."))
            return messages + self.sent_messages
        if self.checkpoint == "large-json-file":
            return messages + [assistant("msg_lab_trace", "The trace payload is in `/tmp/opencode-lab/uploads/trace.json`.")]
        if self.checkpoint == "mixed-media":
            # Keep all three references in one paragraph and in reading order.
            reply = ("Review the still at `concept/lab-iso.png`, the motion in `recordings/drawer-demo.mp4`, "
                     "and the notes in `docs/voice-routing.md`.")
            return messages + [assistant("msg_lab_mixed_media", reply)] + self.sent_messages
        if self.checkpoint == "files":
            messages.append({"id": "msg_lab_write", "type": "assistant", "content": [{
                "type": "tool", "id": "call_lab_write", "name": "write",
                "state": {"status": "completed", "input": {"path": approvals.DIRECTORY + "/OpenCode/SessionView.swift"},
                          "content": [{"type": "text", "text": "Wrote file successfully."}]},
            }]})
            messages.append(assistant("msg_lab_files", FILES_REPLY))
            return messages + self.sent_messages
        if self.checkpoint == "compaction":
            messages.append({"id": "msg_lab_compaction", "type": "compaction"})
            messages.append(assistant("msg_lab_after_compaction", "The conversation continues with a fresh context window."))
            return messages
        if self.checkpoint == "background-work":
            if self.background_history:
                for i in range(1, 7):
                    messages += [{"id": f"msg_lab_user_{i}", "type": "user", "text": f"Review detail {i}: what happens when the conversation gets longer?"},
                                 assistant(f"msg_lab_reply_{i}", f"### Detail {i}\n\n{PROSE}")]
            messages.append(assistant("msg_lab_background", "The dev server and test watcher keep running in the background while QA checks the layout."))
            return messages + self.sent_messages
        if self.checkpoint == "background-jobs":
            messages.append({"id": "msg_lab_jobs_user", "type": "user", "text": "Build the release and run the UI checks, in the background."})
            messages.append(assistant("msg_lab_jobs_intro", "I'll run the build in a script and hand the UI checks to a subagent."))
            # The server ends a script's `execute` call with its job's ID once it moves to the background.
            messages.append({"id": "msg_lab_jobs_tools", "type": "assistant", "content": [
                {"id": "call_lab_jobs_execute", "type": "tool", "name": "execute", "state": {
                    "status": "completed", "input": {"code": JOB_SCRIPT_CODE},
                    "metadata": {"jobID": JOB_SCRIPT},
                    "content": [{"type": "text", "text": f"Moved to the background as job {JOB_SCRIPT}."}]}},
                {"id": "call_lab_jobs_subagent", "type": "tool", "name": "subagent", "state": {
                    "status": "completed", "input": {"agent": "general", "description": "Run the UI checks"},
                    "metadata": {"sessionID": CHILD, "status": "running" if self.lab_job_child_running else "completed"},
                    "content": []}},
            ]})
            messages.append(assistant("msg_lab_jobs_after", "Both keep going in the background; I'll report back when they finish."))
            return messages + self.sent_messages
        if self.checkpoint == "move-background":
            messages.append(assistant("msg_lab_move_intro", "A subagent is checking the layout while I run the test watcher here."))
            state = {"status": "running", "input": {"command": "bun test --watch", "description": "Watch the layout tests"},
                     "metadata": {"shellID": "sh_lab_move_watch"}, "content": []}
            if self.background_moved:
                state.update(status="completed", content=[{"type": "text", "text": MOVED_WATCHER}])
            messages.append({"id": "msg_lab_move_tool", "type": "assistant", "content": [{
                "id": "call_lab_move_watch", "type": "tool", "name": "shell", "state": state}]})
            return messages + self.sent_messages
        if self.checkpoint == "stream-text":
            messages += [
                assistant("msg_lab_stream_intro", (
                    "The transcript pins each arriving reply above the composer while the reader follows along.\n\n"
                    "- `TranscriptTextReveal` fades each arriving chunk on its own clock.\n"
                    "- `RowGrowth` eases the cell's height so new lines never snap.\n"
                    "- `growthMask` softens the bottom 28 pt while the row is still growing."
                )),
                {"id": "msg_lab_stream_hist_user", "type": "user", "text": "Why does the list hold lines with zero-width characters?"},
                assistant("msg_lab_stream_hist_reply", (
                    "Without `ArrivingText.holdsLines`, SwiftUI lays out only the characters visible so far. "
                    "When the next word crosses the right margin, the word before it can reflow onto the new line mid-fade. "
                    "Padding the unrevealed suffix with zero-width characters reserves the final line breaks up front."
                )),
                {"id": "msg_lab_stream_prompt", "type": "user", "text": "Walk me through how streamed text arrives at the bottom of the transcript."},
            ]
            return messages + self.sent_messages
        if self.checkpoint == "shell-glyph":
            messages.append(assistant("msg_lab_glyph", "The dev server keeps running in the background while the test watcher runs here."))
            messages.append({"id": "msg_lab_glyph_tool", "type": "assistant", "content": [{
                "id": "call_lab_glyph", "type": "tool", "name": "shell", "state": {
                    "status": "running", "input": {"command": "bun test --watch", "description": "Watch the layout tests"},
                    "metadata": {"shellID": "sh_lab_glyph_tool"}, "content": []}}]})
            return messages + self.sent_messages
        if self.checkpoint == "subagent":
            messages.append({"id": "msg_lab_delegate", "type": "assistant", "content": [{
                "id": "call_lab_delegate", "type": "tool", "name": "subagent", "state": {
                    "status": "completed", "input": {"agent": "general", "description": "Check the composer and transcript layout"},
                    "metadata": {"sessionID": CHILD, "status": "completed" if self.background_ended else "running"},
                    "content": []}}]})
            return messages + self.sent_messages
        if self.checkpoint.startswith("run-error-") or self.checkpoint == "run-retry":
            kind = "retry" if self.checkpoint == "run-retry" else self.checkpoint[len("run-error-"):]
            return self.reverted(messages + run_error_messages(kind) + self.sent_messages)
        if self.checkpoint != "intro":
            messages.append(assistant("msg_lab_markdown", MARKDOWN))
        if self.checkpoint in ("tool-running", "tool-completed", "permission", "question", "complete", "error"):
            status = "running" if self.checkpoint == "tool-running" else "error" if self.checkpoint == "error" else "completed"
            messages.append(tool(status))
        if self.checkpoint in ("permission", "question"):
            messages.append(assistant("msg_lab_request", "The UI checks session needs your input before it continues."))
        if self.checkpoint == "complete":
            messages.append(assistant("msg_lab_final", "## Ready to review\n\nThe fixture checks are complete. Try scrolling, copying code, expanding the tool, and typing a follow-up.\n\n| Area | Result |\n| --- | --- |\n| Composer | Ready for inspection |\n| Transcript | Ready for inspection |\n\n**No project files were changed by these simulated tools.**"))
        if self.checkpoint == "error":
            messages.append(assistant("msg_lab_final", "The layout check failed. The last message was hidden behind the composer. We can inspect that state and decide how it should look."))
        return messages + self.sent_messages

    def background_shells(self):
        """Listed with no owning call, so the app counts them as background work."""
        if self.checkpoint == "shell-glyph":
            # The dev server is background work; the test watcher's call still owns it.
            started = int(time.time() * 1000) // 600_000 * 600_000
            return [{
                "id": identifier, "status": "running", "command": command, "cwd": approvals.DIRECTORY,
                "shell": "/bin/zsh", "file": f"/tmp/{identifier}.out", "metadata": {"sessionID": ROOT},
                "time": {"started": started + offset},
            } for identifier, command, offset in (
                ("sh_lab_glyph_dev", "bun run dev --port 4300", -300_000),
                ("sh_lab_glyph_tool", "bun test --watch", -40_000),
            )]
        if self.checkpoint == "showcase":
            return [copy.deepcopy(shell) for shell in self.showcase_shells.values()]
        if self.checkpoint == "move-background":
            # The watcher's call owns it until Move to Background completes the call.
            started = int(time.time() * 1000) // 600_000 * 600_000
            return [{
                "id": identifier, "status": "running", "command": command, "cwd": approvals.DIRECTORY,
                "shell": "/bin/zsh", "file": f"/tmp/{identifier}.out", "metadata": {"sessionID": ROOT},
                "time": {"started": started + offset},
            } for identifier, command, offset in (
                ("sh_lab_move_dev", "bun run dev --port 4300", -300_000),
                ("sh_lab_move_watch", "bun test --watch", -20_000),
            )]
        if self.checkpoint == "background-jobs":
            return [job_shell(job) for job in self.lab_jobs.values() if job["kind"] == "shell" and job["status"] == "running"]
        if self.checkpoint == "background-work" and self.background_counts is not None:
            started = int(time.time() * 1000) // 600_000 * 600_000
            return [{
                "id": identifier, "status": "running", "command": command, "cwd": approvals.DIRECTORY,
                "shell": "/bin/zsh", "file": f"/tmp/{identifier}.out",
                "metadata": {"sessionID": ROOT, "background": True},
                "time": {"started": started - 60_000 * (index + 1)},
            } for index, (identifier, (_, command)) in enumerate(zip(self.count_shell_ids, COUNT_SHELLS))]
        if self.checkpoint != "background-work" or self.background_ended or not self.background_shells_running:
            return []
        # Recent enough to read as minutes, and stable across one test's reads.
        started = int(time.time() * 1000) // 600_000 * 600_000
        return [{
            "id": identifier, "status": "running", "command": command, "cwd": approvals.DIRECTORY,
            "shell": "/bin/zsh", "file": f"/tmp/{identifier}.out", "metadata": {"sessionID": owner},
            "time": {"started": started + offset},
        } for identifier, command, offset, owner in (
            ("sh_lab_dev", "bun dev --port 3000", -420_000, ROOT),
            ("sh_lab_watch", "bun test --watch", -138_000, ROOT),
            ("sh_lab_child", "bun run storybook", -60_000, CHILD),
        )]

    def background_children(self):
        """The background-work checkpoint's running subagents. Holds the lock."""
        if self.background_counts is not None:
            return ([CHILD] + [identifier for identifier, _ in BACKGROUND_CHILDREN])[:self.background_counts[0]]
        return [] if self.background_ended else [CHILD] + [identifier for identifier, _ in self.background_extra_children]

    def set_background_counts(self, subagents, shells):
        """Runs exactly this many subagents and shells, announcing each that starts or
        ends the way the server does. Holds the lock."""
        children, listed = self.background_children(), {shell["id"] for shell in self.background_shells()}
        self.listed_shell_ids |= listed
        if self.background_counts is None:
            # Counting starts from the checkpoint's own shells that are still running.
            self.count_shell_ids = []
            for identifier, _ in COUNT_SHELLS:
                if identifier not in listed:
                    break
                self.count_shell_ids.append(identifier)
        self.count_shell_ids = self.count_shell_ids[:shells]
        for base, _ in COUNT_SHELLS[len(self.count_shell_ids):shells]:
            identifier, restart = base, 1
            while identifier in self.listed_shell_ids:
                restart += 1
                identifier = f"{base}_{restart}"
            self.count_shell_ids.append(identifier)
            self.listed_shell_ids.add(identifier)
        self.background_counts = (subagents, shells)
        self.background_ended = False
        self.background_end_mark = None
        self.background_extra_children = []
        running = self.background_shells()
        for identifier in sorted(listed - {shell["id"] for shell in running}):
            self.push("shell.deleted", {"id": identifier})
        for shell in running:
            if shell["id"] not in listed:
                self.push("shell.created", {"info": copy.deepcopy(shell)})
        for identifier in self.background_children():
            if identifier not in children:
                if identifier != CHILD:
                    self.push("session.created", {"sessionID": identifier})
                self.push("session.execution.started", {"sessionID": identifier})
        for identifier in children:
            if identifier not in self.background_children():
                self.push("session.execution.succeeded", {"sessionID": identifier})

    def end_background_work(self, body):
        """`{end: "now"}` ends the subagent and shells; `{end: "onMark", mark}` waits for
        the app to post that lab mark, so the work ends at a known moment in its UI.
        `{restartAfterMs}` starts the subagent again after a delay, so its capsule
        appears while a UI test holds the list. `{subagents: n, shells: bool}` runs n
        subagents (1...6), with or without the shells. `{counts: [subagents, shells]}`
        runs exactly that many (0...6 subagents, 0...4 shells), so the capsule's
        count can step up and down. `{history: true}`, before the app loads, puts a
        long thread above it, so the list scrolls."""
        if isinstance(body, dict) and set(body) == {"history"}:
            if body["history"] is not True:
                raise ValueError("Expected {history: true}")
            with self.condition:
                if self.checkpoint != "background-work":
                    raise ValueError("Select the background-work checkpoint first")
                self.background_history = True
                return {"history": True}
        if isinstance(body, dict) and "counts" in body:
            counts = body["counts"]
            if set(body) != {"counts"} or not isinstance(counts, list) or len(counts) != 2 \
                    or any(type(c) is not int for c in counts) or not 0 <= counts[0] <= 12 or not 0 <= counts[1] <= 16:
                raise ValueError("Expected {counts: [0...12, 0...16]}")
            with self.condition:
                if self.checkpoint != "background-work":
                    raise ValueError("Select the background-work checkpoint first")
                self.set_background_counts(*counts)
                return {"counts": counts}
        if isinstance(body, dict) and "subagents" in body:
            count, shells = body["subagents"], body.get("shells", True)
            if set(body) - {"subagents", "shells"} or type(count) is not int or not 1 <= count <= 6 or type(shells) is not bool:
                raise ValueError("Expected {subagents: 1...6, shells?: bool}")
            with self.condition:
                if self.checkpoint != "background-work" or self.background_ended:
                    raise ValueError("Select the background-work checkpoint first")
                removed = [shell["id"] for shell in self.background_shells()] if not shells else []
                self.background_counts = None
                self.background_extra_children = BACKGROUND_CHILDREN[:count - 1]
                self.background_shells_running = shells
                for identifier in removed:
                    self.push("shell.deleted", {"id": identifier})
                for identifier, _ in self.background_extra_children:
                    self.push("session.created", {"sessionID": identifier})
                    self.push("session.execution.started", {"sessionID": identifier})
                return {"subagents": count, "shells": shells}
        if isinstance(body, dict) and set(body) == {"restartAfterMs"}:
            delay = body["restartAfterMs"]
            if type(delay) is not int or not 0 <= delay <= 10000:
                raise ValueError("restartAfterMs must be 0...10000")
            with self.condition:
                if self.checkpoint != "background-work" or not self.background_ended:
                    raise ValueError("End the background-work checkpoint's work first")
                generation = self.generation

            def restart():
                time.sleep(delay / 1000)
                with self.condition:
                    if self.generation == generation and self.background_ended:
                        self.background_ended = False
                        self.push("session.execution.started", {"sessionID": CHILD})

            threading.Thread(target=restart, daemon=True).start()
            return {"ended": True, "restartsAfterMs": delay}
        if not isinstance(body, dict) or body.get("end") not in ("now", "onMark") \
                or set(body) - {"end", "mark"} or (body["end"] == "onMark") != isinstance(body.get("mark"), str):
            raise ValueError("Expected {end: now}, {end: onMark, mark: string}, or {restartAfterMs}")
        with self.condition:
            # The subagent checkpoint's child can finish too, as one opened from history has.
            if self.checkpoint == "subagent" and body["end"] == "now":
                self.background_ended = True
                self.push("session.execution.succeeded", {"sessionID": CHILD})
                return {"ended": True, "endsOnMark": None}
            if self.checkpoint != "background-work":
                raise ValueError("Select the background-work checkpoint first")
            if body["end"] == "onMark":
                self.background_end_mark = body["mark"]
            else:
                self.finish_background_work()
            return {"ended": self.background_ended, "endsOnMark": self.background_end_mark}

    def finish_background_work(self):
        """Exits the shells and the subagent the way the server announces them. Holds the lock."""
        shells, children = self.background_shells(), self.background_children() or [CHILD]
        self.background_ended = True
        self.background_end_mark = None
        self.background_counts = None
        for shell in shells:
            self.push("shell.deleted", {"id": shell["id"]})
        self.background_extra_children = []
        for identifier in children:
            self.push("session.execution.succeeded", {"sessionID": identifier})

    def shell_route(self, path, query):
        directory = query.get("location[directory]", [None])[0]
        if directory is None:
            return 400, {"error": "Expected location[directory]"}
        shells = [shell for shell in self.background_shells() if shell["cwd"] == directory]
        if path == "/api/shell":
            return 200, {"location": {"directory": directory}, "data": shells}
        match = re.fullmatch(r"/api/shell/([^/]+)(/output)?", path)
        shell = next((shell for shell in shells if match and shell["id"] == match[1]), None)
        if shell is None:
            return 404, {"_tag": "ShellNotFoundError", "message": f"Shell command not found: {path}"}
        if not match[2]:
            return 200, {"location": {"directory": directory}, "data": shell}
        output = f"$ {shell['command']}\nReady in 412 ms\n"
        if self.checkpoint == "shell-glyph":
            elapsed = None if self.shell_glyph_started is None else time.monotonic() - self.shell_glyph_started
            output = SHELL_GLYPH_LOG[:shell_glyph_size(elapsed)]
        cursor = min(max(0, int(float(query.get("cursor", ["0"])[0]))), len(output))
        return 200, {"location": {"directory": directory},
                     "data": {"output": output[cursor:], "cursor": len(output), "size": len(output), "truncated": False}}

    def run_jobs(self, body):
        """`/lab/jobs {scenario}` on the background-jobs checkpoint: `script` (a
        backgrounded Code Mode script), `subagent-shell` (the subagent finished but a
        shell it started runs on), `all` (a running subagent, the script and a shell of
        the session's own) or `none`. Each job that starts or settles is announced with
        `experimental.job.updated` (and its shell with `shell.created`/`shell.deleted`),
        as the server does. `{settleSilently: id}` ends a running job with no event at
        all, as one missed while the stream was down: the list stops reporting it,
        and only a re-read (after `/lab/reconnect`) can tell the app."""
        if isinstance(body, dict) and set(body) == {"settleSilently"}:
            with self.condition:
                if self.checkpoint != "background-jobs":
                    raise ValueError("Select the background-jobs checkpoint first")
                job = self.lab_jobs.get(body["settleSilently"])
                if job is None or job["status"] != "running":
                    raise ValueError("settleSilently needs a running job's id")
                job.update(status="completed")
                job["time"]["completed"] = int(time.time() * 1000)
                if job["kind"] == "subagent":
                    self.lab_job_child_running = False
                return {"settledSilently": job["id"], "running": sorted(i for i, j in self.lab_jobs.items() if j["status"] == "running")}
        if not isinstance(body, dict) or set(body) != {"scenario"} or body["scenario"] not in JOB_SCENARIOS:
            raise ValueError("Expected {scenario: " + " | ".join(JOB_SCENARIOS) + "} or {settleSilently: id}")
        with self.condition:
            if self.checkpoint != "background-jobs":
                raise ValueError("Select the background-jobs checkpoint first")
            plan = JOB_SCENARIOS[body["scenario"]]
            now = int(time.time() * 1000)
            wanted = {}
            if plan["script"]:
                wanted[JOB_SCRIPT] = {"kind": "codemode", "id": JOB_SCRIPT, "sessionID": ROOT, "title": "Code Mode script"}
            if plan["subagent"]:
                wanted[CHILD] = {"kind": "subagent", "id": CHILD, "sessionID": ROOT, "childSessionID": CHILD,
                                 "agent": "general", "description": "Run the UI checks"}
            for identifier, command in plan["shells"]:
                owner = CHILD if (identifier, command) == JOB_CHILD_SHELL else ROOT
                wanted[identifier] = {"kind": "shell", "id": identifier, "shellID": identifier, "sessionID": owner, "command": command}
            for identifier, job in list(self.lab_jobs.items()):
                if job["status"] == "running" and identifier not in wanted:
                    self.settle_job(identifier, "completed")
            for identifier, job in wanted.items():
                if self.lab_jobs.get(identifier, {}).get("status") == "running":
                    continue
                # Started a little while ago, so the elapsed time reads as running.
                job.update(status="running", time={"started": now - 95_000})
                self.lab_jobs[identifier] = job
                if job["kind"] == "shell":
                    self.push("shell.created", {"info": job_shell(job)})
                self.push("experimental.job.updated", {"info": copy.deepcopy(job)})
            if plan["subagent"] != self.lab_job_child_running:
                self.lab_job_child_running = plan["subagent"]
                self.push("session.execution.started" if plan["subagent"] else "session.execution.succeeded", {"sessionID": CHILD})
            return {"scenario": body["scenario"], "running": sorted(i for i, j in self.lab_jobs.items() if j["status"] == "running")}

    def settle_job(self, identifier, status):
        """Ends a running job and what it ran, announcing both. Holds the lock."""
        job = self.lab_jobs[identifier]
        if job["kind"] == "shell":
            self.push("shell.deleted", {"id": job["shellID"]})
        job.update(status=status)
        job["time"]["completed"] = int(time.time() * 1000)
        self.push("experimental.job.updated", {"info": copy.deepcopy(job)})
        if job["kind"] == "subagent" and self.lab_job_child_running:
            self.lab_job_child_running = False
            self.push("session.execution.interrupted" if status == "cancelled" else "session.execution.succeeded", {"sessionID": CHILD})

    def job_route(self, query):
        """`GET /api/experimental/job`: the session's jobs (with `descendants`, its
        subagents' too), filtered by `kind` and `status`. Holds the lock."""
        session = query.get("sessionID", [None])[0]
        tree = {session} | ({CHILD} if session == ROOT and query.get("descendants", ["false"])[0] == "true" else set())
        kind, status = query.get("kind", [None])[0], query.get("status", [None])[0]
        jobs = [copy.deepcopy(job) for job in self.lab_jobs.values()
                if (session is None or job["sessionID"] in tree)
                and (kind is None or job["kind"] == kind) and (status is None or job["status"] == status)]
        return 200, {"data": jobs}

    def cancel_job(self, identifier):
        """`POST /api/experimental/job/<id>/cancel`: 204, and a running job settles as cancelled."""
        with self.condition:
            self.job_cancels.append(identifier)
            if self.lab_jobs.get(identifier, {}).get("status") == "running":
                self.settle_job(identifier, "cancelled")
        return 204, None

    def interrupt_job_child(self):
        """Stop on the background-jobs subagent: it ends interrupted, and so does its job."""
        with self.condition:
            self.interrupts += 1
            was = self.lab_job_child_running
            if self.lab_jobs.get(CHILD, {}).get("status") == "running":
                self.settle_job(CHILD, "cancelled")
            elif was:
                self.lab_job_child_running = False
                self.push("session.execution.interrupted", {"sessionID": CHILD})
        return 200, {"interrupted": was}

    def session_info(self, identifier):
        info = approvals.session(identifier if identifier != FORK else ROOT)
        info.update(id=identifier, title=self.title() if identifier == ROOT else info["title"])
        if identifier == FORK:
            info["title"] = self.title() + " (fork)"
        info["time"]["idle"] = 1789440000000 + self.generation
        if info["id"] in self.viewed:
            info["time"]["viewed"] = self.viewed[info["id"]]
        if self.global_project:
            info["projectID"] = "global"
        if identifier == ROOT and self.cost is not None:
            info["cost"] = self.cost
        if identifier == ROOT:
            info["model"] = copy.deepcopy(self.session_model)
        if identifier == ROOT and getattr(self, "revert", None):
            info["revert"] = {"messageID": self.revert}
        if identifier == ROOT and getattr(self, "gone_folder", None):
            info["location"] = {"directory": self.gone_folder}
        return info

    def reverted(self, messages):
        """V2 lists every message while an undo is staged (clients hide them); a prompt drops them."""
        dropped = getattr(self, "revert_dropped", None)
        if not dropped:
            return messages
        index = next((i for i, m in enumerate(messages) if m.get("id") == dropped), None)
        if index is None:
            return messages
        # Messages sent after the commit stay.
        kept = [m for m in messages[index:] if m in self.sent_messages and m.get("id") not in self.revert_hidden_sent]
        return messages[:index] + kept

    def stage_revert(self, body):
        if not isinstance(body, dict) or not isinstance(body.get("messageID"), str):
            return 422, {"error": "Expected {messageID}"}
        with self.condition:
            self.revert = body["messageID"]
            self.revert_actions.append({"action": "stage", "messageID": self.revert})
            self.push("session.revert.staged", {"sessionID": ROOT, "revert": {"messageID": self.revert}})
            return 200, {"data": {"messageID": self.revert}}

    def clear_revert(self):
        with self.condition:
            self.revert_actions.append({"action": "clear"})
            self.revert = None
            self.push("session.revert.cleared", {"sessionID": ROOT})
            return 204, None

    def commit_revert(self):
        """Called with the condition held, as a prompt is admitted."""
        if not getattr(self, "revert", None):
            return
        self.revert_dropped = self.revert
        self.revert_hidden_sent = {m.get("id") for m in self.sent_messages}
        self.revert_actions.append({"action": "commit", "messageID": self.revert})
        self.revert = None
        self.push("session.revert.committed", {"sessionID": ROOT, "to": self.revert_dropped})

    def export(self):
        return {"data": {"info": self.session_info(ROOT), "messages": copy.deepcopy(self.messages())}}

    def report_session(self, identifier):
        info = approvals.session(identifier)
        record = self.report_sessions[identifier]
        info.update(title=record["title"], location={"directory": record["directory"]},
                    time={"created": record["created"], "updated": record["updated"]})
        # Its project is the one at its directory, as V2 resolves it: the
        # lab's own, one of LAB_PROJECTS, or none (a folder outside them).
        if record["directory"] != approvals.DIRECTORY:
            info["projectID"] = next((p["id"] for p in LAB_PROJECTS if p["canonical"] == record["directory"]), "global")
        # Created without a model, it runs on the server's default until switched.
        info.pop("model", None)
        if "model" in record:
            info["model"] = record["model"]
        return info

    def mention_sessions(self, roots, search):
        """The composer's `@` search: the roots plus MENTION_SESSIONS, newest
        first, whose titles contain `search` (recorded as `mentionSearches`)."""
        self.mention_searches.append(search)
        rows = [self.mention_session(*mention) for mention in MENTION_SESSIONS] + roots
        rows.sort(key=lambda s: s.get("time", {}).get("updated", 0), reverse=True)
        return [s for s in rows if search.lower() in s.get("title", "").lower()]

    def mention_session(self, identifier, title, directory, minutes):
        """One of MENTION_SESSIONS, as `GET /api/session` and `/api/session/<id>` serve it."""
        now = int(time.time() * 1000)
        info = approvals.session(identifier)
        info.update(title=title, time={"created": now - minutes * 60_000, "updated": now - minutes * 60_000})
        if directory:
            info.update(location={"directory": directory},
                        projectID=next(p["id"] for p in LAB_PROJECTS if p["canonical"] == directory))
        return info

    HISTORY_TOPICS = ["Drawer search", "Release notes", "Voice retries", "Sync markers", "Model picker",
                      "Share sheet", "Catch Up order", "Widget refresh", "Transcript paging", "Pairing codes"]

    def history_session(self, index):
        """The index-th older root (`/lab/session-history`), an hour apart from a day ago."""
        now = int(time.time() * 1000)
        info = approvals.session(f"ses_lab0history{index:011d}")
        updated = now - (24 + index) * 3_600_000
        topic = self.HISTORY_TOPICS[index % len(self.HISTORY_TOPICS)]
        info.update(title=f"{topic} {index // len(self.HISTORY_TOPICS) + 1}",
                    time={"created": updated, "updated": updated, "idle": updated, "viewed": updated})
        return info

    def history_page(self, roots, query):
        """Roots, then the older history, paged by `cursor` (an offset into
        the history) and filtered by `search`, as V2's cursor pages are."""
        limit = int(query.get("limit", ["50"])[0])
        if "cursor" in query:
            search, offset = query["cursor"][0].split("|", 1)
            roots, offset = [], int(offset)
        else:
            search, offset = query.get("search", [""])[0], 0
        matches = lambda r: search.lower() in r.get("title", "").lower()
        roots = [r for r in roots if matches(r)][:limit]
        history = [h for h in map(self.history_session, range(self.history_sessions)) if matches(h)]
        end = offset + limit - len(roots)
        return {"data": roots + history[offset:end], "cursor": {"next": f"{search}|{end}"} if end < len(history) else {}}

    def other_session(self, identifier):
        record = self.other_sessions[identifier]
        info = approvals.session(identifier)
        info.update(id=identifier, title=record["title"],
                    time={"updated": record["updated"], "idle": record["idle"], "viewed": record["viewed"]})
        if record.get("archived"):
            info["time"]["archived"] = record["archived"]
        if identifier.startswith("ses_lab_other_"):
            suffix = identifier.removeprefix("ses_lab_other_")
            if suffix.isdigit():
                project = LAB_PROJECTS[(int(suffix) - 3) % len(LAB_PROJECTS)]
                info["projectID"] = project["id"]
                info["location"] = {"directory": project["canonical"]}
        return info

    def other_session_action(self, body):
        """Other sessions in the drawer, for In-App Notices: `add` lists "Upload tests"
        and "Fix login flow" (both read; `title` renames Upload tests), `many` adds `count` older read rows, `input` asks for a permission in Upload tests,
        `answer` replies to it, and `done` runs Fix login flow for `ms` and finishes it unread."""
        action = body.get("action") if isinstance(body, dict) else None
        if action == "long-titles": return long_titles_fixture.seed_long_titles(self)
        if action == "archived":
            count = body.get("count")
            if set(body) != {"action", "count"} or type(count) is not int or not 1 <= count <= 120:
                raise ValueError("Expected {action: archived, count: 1...120}")
            return self.seed_archived(count)
        if action == "many":
            count = body.get("count")
            if set(body) != {"action", "count"} or type(count) is not int or not 1 <= count <= 80:
                raise ValueError("Expected {action: many, count: 1...80}")
            return long_titles_fixture.seed_many(self, count)
        if action == "unread":
            count = body.get("count")
            if set(body) != {"action", "count"} or type(count) is not int or not 0 <= count <= 12:
                raise ValueError("Expected {action: unread, count: 0...12}")
            with self.condition:
                now = int(time.time() * 1000)
                pool = list(OTHER_SESSIONS) + [(f"ses_lab_other_{i}", f"Background check {i}") for i in range(3, 13)]
                for idx, (identifier, title) in enumerate(pool):
                    if idx < count:
                        is_new = identifier not in self.other_sessions
                        self.other_sessions[identifier] = {
                            "title": title,
                            "updated": now - idx * 1000,
                            "idle": now - idx * 1000,
                            "viewed": now - 120_000,
                            "running": False,
                        }
                        if is_new:
                            self.push("session.created", {"sessionID": identifier})
                    elif identifier in self.other_sessions:
                        rec = self.other_sessions[identifier]
                        rec["viewed"] = max(rec.get("viewed", 0), rec.get("idle", now))
                self.push("session.execution.succeeded", {"sessionID": OTHER_UPLOAD})
                return {"otherSessions": copy.deepcopy(self.other_sessions), "otherPermissions": copy.deepcopy(self.other_permissions)}
        if action not in ("add", "input", "answer", "done") or set(body) - {"action", "ms", "title"}:
            raise ValueError("Expected {action: add|input|answer|done, ms?, title?}")
        upload_title = body.get("title", OTHER_SESSIONS[0][1])
        if "title" in body and (action != "add" or type(upload_title) is not str or not upload_title):
            raise ValueError("Expected title: a non-empty string, with add")
        ms = body.get("ms", 1500)
        if type(ms) is not int or not 0 <= ms <= 10000:
            raise ValueError("Expected ms: 0...10000")
        with self.condition:
            now = int(time.time() * 1000)
            if action == "add":
                for identifier, title in OTHER_SESSIONS:
                    if identifier == OTHER_UPLOAD:
                        title = upload_title
                    if identifier not in self.other_sessions:
                        self.other_sessions[identifier] = {"title": title, "updated": now - 60_000, "idle": now - 60_000,
                                                           "viewed": now - 60_000, "running": False}
                        self.push("session.created", {"sessionID": identifier})
            elif identifier := next((i for i, _ in OTHER_SESSIONS if i not in self.other_sessions), None):
                raise ValueError("Add the other sessions first")
            elif action == "input":
                self.other_permissions = [{
                    "id": "per_lab_other_upload", "sessionID": OTHER_UPLOAD, "action": "shell",
                    "resources": ["bun run upload-tests"], "metadata": {"description": "Upload the test results"},
                }]
                self.other_sessions[OTHER_UPLOAD]["updated"] = now
                self.push("permission.asked", {"sessionID": OTHER_UPLOAD, "id": "per_lab_other_upload"})
            elif action == "answer":
                self.other_permissions = []
                self.push("permission.replied", {"sessionID": OTHER_UPLOAD, "id": "per_lab_other_upload"})
            else:
                record = self.other_sessions[OTHER_LOGIN]
                record.update(running=True, updated=now)
                self.push("session.execution.started", {"sessionID": OTHER_LOGIN})

                def finish():
                    with self.condition:
                        ended = int(time.time() * 1000)
                        record.update(running=False, updated=ended, idle=ended)
                        self.push("session.execution.succeeded", {"sessionID": OTHER_LOGIN})
                threading.Timer(ms / 1000, finish).start()
            return {"otherSessions": copy.deepcopy(self.other_sessions), "otherPermissions": copy.deepcopy(self.other_permissions)}

    def seed_archived(self, count):
        """`count` archived roots (`ses_lab_other_archived_N`), read, a day apart
        from yesterday, which only `GET /api/session?archived=true` lists."""
        with self.condition:
            now = int(time.time() * 1000)
            for index in range(1, count + 1):
                at = now - index * 86_400_000
                title = ARCHIVED_TITLES[(index - 1) % len(ARCHIVED_TITLES)]
                if index > len(ARCHIVED_TITLES):
                    title += f" {(index - 1) // len(ARCHIVED_TITLES) + 1}"
                self.other_sessions[f"ses_lab_other_archived_{index}"] = {
                    "title": title, "updated": at, "idle": at, "viewed": at, "running": False, "archived": at,
                }
            return {"otherSessions": copy.deepcopy(self.other_sessions)}

    def archived_page(self, query):
        """V2's archived list: archived other sessions, newest first, filtered
        by `search` and paged by `limit` and `cursor` (`archived|search|offset`)."""
        limit = int(query.get("limit", ["50"])[0])
        if "cursor" in query:
            _, search, offset = query["cursor"][0].split("|", 2)
            offset = int(offset)
        else:
            search, offset = query.get("search", [""])[0], 0
        rows = [self.other_session(i) for i, r in self.other_sessions.items() if r.get("archived")]
        rows = [r for r in rows if search.lower() in r["title"].lower()]
        rows.sort(key=lambda r: r["time"]["updated"], reverse=True)
        page = rows[offset:offset + limit]
        return {"data": page, "cursor": {"next": f"archived|{search}|{offset + len(page)}"} if page else {}}

    def update_other_session(self, method, identifier, body):
        """PATCH `{archived}` archives or restores another session (bumping
        `time.updated`, as V2 does); DELETE removes it."""
        with self.condition:
            record = self.other_sessions.get(identifier)
            if record is None:
                return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
            if method == "DELETE":
                del self.other_sessions[identifier]
                self.push("session.deleted", {"sessionID": identifier})
                return 204, None
            if not isinstance(body, dict) or set(body) != {"archived"} or type(body["archived"]) is not bool:
                return 422, {"error": "Expected {archived: boolean}"}
            if bool(record.get("archived")) != body["archived"]:
                now = int(time.time() * 1000)
                record["updated"] = now
                record["archived"] = now if body["archived"] else None
                self.push("session.archived" if body["archived"] else "session.unarchived", {"sessionID": identifier})
            return 204, None

    def other_session_messages(self, identifier):
        if self.checkpoint == "link-previews":
            chronological = [
                {"id": f"msg_{identifier}_user_1", "type": "user", "text": "Share the scroll and layout references."},
                assistant(f"msg_{identifier}_links_1", LINK_PREVIEW_SEVERAL),
                {"id": f"msg_{identifier}_user_2", "type": "user", "text": "Any more links on the spring curves?"},
                assistant(f"msg_{identifier}_links_2", LINK_PREVIEW_SEVERAL),
                {"id": f"msg_{identifier}_user_3", "type": "user", "text": "Summarize the remaining steps."},
                assistant(f"msg_{identifier}_prose", MARKDOWN + "\n\n" + LINK_PREVIEW_SEVERAL),
            ]
            return list(reversed(chronological))
        if identifier == OTHER_UPLOAD:
            return [
                assistant("msg_other_upload_reply", " The progress callback races the completion handler, so the last update can land after the test finishes.\n\nI want to run the suite to confirm: `bun run upload-tests`."),
                {"id": "msg_other_upload_user", "type": "user", "text": "Run the upload tests and fix whatever fails."},
            ]
        return [
            assistant("msg_other_login_reply", "The reset handler cleared the session cookie after setting the new one, so the next request looked signed out. It now rotates the cookie once, and `bun test auth` passes: 42 tests."),
            {"id": "msg_other_login_user", "type": "user", "text": "Sign-in loops back to the login page after a password reset. Fix it?"},
        ]

    def lab_mcp(self):
        if not hasattr(self, "mcp_servers"):
            self.mcp_servers = copy.deepcopy(LAB_MCP)
        return copy.deepcopy(self.mcp_servers)

    def get(self, path, query):
        with self.condition:
            if path == "/lab/state":
                return 200, self.snapshot()
            if path == "/lab/motion-quiet":
                # What the motion audit waits on, without `/lab/state`'s
                # marks: the newest `motion_trace` frame's wall time (the
                # trace records only frames that changed) and the session's
                # page reads, against this clock. Posts can land out of
                # order, so the last few chunks count.
                last, seen = 0, 0
                for mark in reversed(self.window_marks):
                    if mark.get("name") != "motion_trace":
                        continue
                    last = max([last] + [frame.get("w", 0) for frame in mark.get("frames", []) if isinstance(frame, dict)])
                    seen += 1
                    if seen >= 4:
                        break
                return 200, {"now": int(time.time() * 1000), "last": last,
                             "reads": self.reads.get(f"/api/session/{ROOT}/message", 0),
                             "playground": self.pg_active, "streaming": self.window_stream_active}
            if path == "/api/location":
                return 200, {"directory": LAB_HOME, "project": {"id": "global", "directory": LAB_HOME, "canonical": LAB_HOME}}
            if path == "/api/skill":
                directory = query.get("location[directory]", [LAB_HOME])[0]
                return 200, {"location": {"directory": directory}, "data": copy.deepcopy(LAB_SKILLS)}
            if path == "/api/mcp":
                directory = query.get("location[directory]", [LAB_HOME])[0]
                return 200, {"location": {"directory": directory}, "data": self.lab_mcp()}
            if path == "/api/integration":
                directory = query.get("location[directory]", [LAB_HOME])[0]
                return 200, {"location": {"directory": directory}, "data": copy.deepcopy(LAB_INTEGRATIONS)}
            integration = re.fullmatch(r"/api/integration/([^/]+)", path)
            if integration:
                info = next((item for item in LAB_INTEGRATIONS if item["id"] == integration[1]), None)
                if info is None:
                    return 404, {"error": "IntegrationNotFoundError"}
                return 200, {"location": {"directory": LAB_HOME}, "data": copy.deepcopy(info)}
            if re.fullmatch(r"/api/integration/[^/]+/connect/oauth/[^/]+", path):
                return 200, {"location": {"directory": LAB_HOME}, "data": {"status": "complete", "time": {"created": 0, "expires": 0}}}
            if path == "/api/agent":
                directory = query.get("location[directory]", [LAB_HOME])[0]
                return 200, {"location": {"directory": directory}, "data": copy.deepcopy(LAB_AGENTS)}
            if path == "/api/command":
                directory = query.get("location[directory]", [LAB_HOME])[0]
                return 200, {"location": {"directory": directory}, "data": copy.deepcopy(LAB_COMMANDS)}
            if path == "/api/fs/find":
                return self.find_files(query)
            if path == "/api/fs/list":
                return self.list_folder(query)
            if path == "/api/plugin":
                # No notify plugin, so Settings → Notifications offers Set Up with OpenCode.
                return 200, {"data": [{"id": "opencode.plan", "state": {"status": "active"}}]}
            if path == "/openapi.json" and self.voice_models != "too-old":
                return 200, {"paths": {"/api/experimental/voice/session": {"post": {}}}}
            if path == "/api/experimental/voice/models":
                if self.voice_models == "offline":
                    return 503, {"error": "Lab: no answer"}
                if self.voice_models == "too-old":
                    return 404, {"error": "Not found"}
                available = self.voice_models == "ready"
                return 200, {"data": {"models": [
                    {"model": "gpt-live-1", "provider": "openai", "transports": ["webrtc"], "available": available},
                    {"model": "gpt-realtime-2", "provider": "openai", "transports": ["websocket"], "available": available},
                ]}}
            if path == "/lab/header-style":
                if self.header_style is None:
                    return 404, {"error": "No header style chosen"}
                return 200, copy.deepcopy(self.header_style)
            if path == "/api/session" and (query.get("archived", [None])[0] == "true"
                                           or query.get("cursor", [""])[0].startswith("archived|")):
                return 200, self.archived_page(query)
            report = re.fullmatch(r"/api/session/(ses_lab_report_\d+)(/message)?", path)
            if report:
                if report[1] not in self.report_sessions:
                    return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
                if report[2]:
                    rows = [prompt["message"] for prompt in reversed(self.report_prompts) if prompt["sessionID"] == report[1]]
                    return 200, {"data": rows[:int(query.get("limit", [50])[0])], "cursor": {}}
                return 200, {"data": self.report_session(report[1])}
            linked = re.fullmatch(r"/api/session/(ses_[A-Za-z0-9]{26})(/message|/inbox)?", path)
            if linked and linked[1] in LINKED_SESSIONS:
                if linked[2]:
                    return 200, {"data": [assistant(f"msg_{linked[1]}", "Linked session fixture.")] if linked[2] == "/message" else [], "cursor": {}}
                title, parent = LINKED_SESSIONS[linked[1]]
                info = approvals.session(ROOT)
                info.update(id=linked[1], title=title)
                info.pop("parentID", None)
                if parent: info["parentID"] = parent
                return 200, {"data": info}
            mentioned = linked and next((m for m in MENTION_SESSIONS if m[0] == linked[1]), None)
            if mentioned:
                if linked[2]:
                    return 200, {"data": [assistant(f"msg_{linked[1]}", "Mentioned session fixture.")] if linked[2] == "/message" else [], "cursor": {}}
                return 200, {"data": self.mention_session(*mentioned)}
            if linked and linked[1] == LINKED_UNKNOWN:
                return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
            other = re.fullmatch(r"/api/session/(ses_lab_other_\w+)(/message|/inbox)?", path)
            if other:
                if other[1] not in self.other_sessions:
                    return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
                if other[2] == "/message":
                    return 200, {"data": self.other_session_messages(other[1]), "cursor": {}}
                if other[2] == "/inbox":
                    return 200, {"data": []}
                return 200, {"data": self.other_session(other[1])}
            if path in ("/api/permission/request", "/api/form") and self.gone_folder \
                    and query.get("location[directory]") == [self.gone_folder]:
                return 200, {"data": []}
            if path == "/api/permission/request" and self.other_permissions:
                status, payload = self.get_base(path, query)
                if status == 200:
                    payload["data"] = payload["data"] + copy.deepcopy(self.other_permissions)
                return status, payload
            if self.checkpoint == "replay":
                return self.get_replay(path, query)
            if path == f"/api/experimental/session/{ROOT}/export":
                self.sheet_actions.append({"action": "export", "sessionID": ROOT})
                return 200, self.export()
            if self.forked and path == f"/api/session/{FORK}":
                return 200, {"data": self.session_info(FORK)}
            if self.forked and path == f"/api/session/{FORK}/inbox":
                return 200, {"data": []}
            if self.forked and path == f"/api/session/{FORK}/message":
                return 200, {"data": list(reversed(self.messages())), "cursor": {}}
            if path == "/api/session/active" and not self.merging_active \
                    and any(r["running"] for r in self.other_sessions.values()):
                self.merging_active = True
                try:
                    status, payload = self.get(path, query)
                finally:
                    self.merging_active = False
                payload = copy.deepcopy(payload)
                payload["data"].update({i: {"type": "busy"} for i, r in self.other_sessions.items() if r["running"]})
                return status, payload
            if path == "/api/session/active":
                if self.checkpoint == "background-jobs":
                    return 200, {"data": {CHILD: {"type": "busy"}} if self.lab_job_child_running else {}}
                if self.checkpoint == "background-work":
                    active = {identifier: {"type": "busy"} for identifier in self.background_children()}
                    if self.running:
                        active[ROOT] = {"type": "busy"}
                    return 200, {"data": active}
                if self.checkpoint in ("showcase", "playground", "subagent"):
                    child_busy = self.showcase_child_busy or self.pg_child_busy \
                        or (self.checkpoint == "subagent" and not self.background_ended)
                    active = {CHILD: {"type": "busy"}} if child_busy else {}
                    if self.running:
                        active[ROOT] = {"type": "busy"}
                    return 200, {"data": active}
                if not self.running:
                    return 200, {"data": {}}
                child = (
                    self.checkpoint not in ("shell-glyph", "stream-text")
                    and not (self.bottom_loading_active or self.bottom_loading_stage is not None)
                )
                return 200, {"data": {ROOT: {"type": "busy"}, **({CHILD: {"type": "busy"}} if child else {})}}
            if path == "/api/shell" or path.startswith("/api/shell/"):
                return self.shell_route(path, query)
            if path == "/api/experimental/job":
                return self.job_route(query)
            if path == f"/api/session/{ROOT}/inbox":
                return 200, {"data": copy.deepcopy(self.queued_inputs)}
            if path == f"/api/session/{CHILD}/message" and self.checkpoint == "subagent":
                # The subagent's reply has a code band wider than the screen,
                # for the back swipe's edge and mid-screen rules.
                status, payload = self.get_base(path, query)
                payload["data"] = [SUBAGENT_CODE_REPLY] + payload.get("data", [])
                return status, payload
            if path == f"/api/session/{ROOT}/message":
                self.reads[path] = self.reads.get(path, 0) + 1
                limit = int(query.get("limit", [200])[0])
                rows = list(reversed(self.messages()))
                offset = 0
                if "cursor" in query:
                    try:
                        generation, offset = map(int, query["cursor"][0].split(":"))
                        if "order" in query or generation != self.generation or offset < 0:
                            raise ValueError()
                    except ValueError:
                        return 400, {"error": "Invalid history cursor"}
                end = offset + max(1, min(limit, 200))
                cursor = {"next": f"{self.generation}:{end}"} if end < len(rows) else {}
                return 200, {"data": rows[offset:end], "cursor": cursor}
            match = re.fullmatch(r"/api/session/" + ROOT + r"/message/([^/]+)", path)
            if match:
                found = next((m for m in self.messages() if m["id"] == match[1]), None)
                return (200, {"data": found}) if found else (404, {"error": "Unknown fixture message"})
            status, payload = self.get_base(path, query)
            if path in ("/api/model", "/api/model/default") and self.model_catalog == "picker":
                models = copy.deepcopy(PICKER_MODELS)
                return 200, {"data": models if path == "/api/model" else models[0]}
            if path in ("/api/model", "/api/model/default"):
                if path == "/api/model":
                    payload["data"] = copy.deepcopy(LAB_MODELS)
                for model in payload["data"] if isinstance(payload["data"], list) else [payload["data"]]:
                    model.update(id=model["modelID"], limit={"context": CONTEXT_WINDOW, "output": 32_000})
            if path in ("/api/session", f"/api/session/{ROOT}", f"/api/session/{CHILD}"):
                entries = payload.get("data", [])
                if path == "/api/session" and self.forked and query.get("parentID", ["null"])[0] == "null":
                    entries.insert(0, self.session_info(FORK))
                for entry in entries if isinstance(entries, list) else [entries]:
                    updated = self.session_info(entry["id"])
                    if entry["id"] == FORK:
                        continue
                    entry.update(title=updated["title"], time=updated["time"], projectID=updated["projectID"])
                    if "cost" in updated:
                        entry["cost"] = updated["cost"]
                    if "model" in updated:
                        entry["model"] = updated["model"]
                    if "revert" in updated:
                        entry["revert"] = updated["revert"]
                    entry["location"] = updated["location"]
                if path == "/api/session" and query.get("parentID", [None])[0] == "null":
                    unarchived = query.get("archived", [None])[0] == "false"
                    payload["data"] = [self.report_session(i) for i in reversed(self.report_sessions)] + entries \
                        + [self.other_session(i) for i, r in self.other_sessions.items() if not (unarchived and r.get("archived"))]
                    if getattr(self, "serves_mentions", False) and query.get("archived", [None])[0] == "false":
                        payload["data"] = self.mention_sessions(payload["data"], query.get("search", [""])[0])
                    elif self.history_sessions:
                        return status, self.history_page(payload["data"], query)
                if path == "/api/session" and "cursor" in query and self.history_sessions:
                    return 200, self.history_page([], query)
                if path == "/api/session" and query.get("parentID", [None])[0] == ROOT:
                    for identifier, title in BACKGROUND_CHILDREN if self.background_counts is not None else self.background_extra_children:
                        info = approvals.session(CHILD)
                        info.update(id=identifier, title=title)
                        payload["data"].append(info)
            return status, payload

    # -- Workload Replay Mode ------------------------------------------------

    def replay_snapshot_info(self):
        elapsed = 0
        if self.replay_status.get("active") and self.replay_started_monotonic is not None:
            elapsed = int((time.monotonic() - self.replay_started_monotonic) * 1000 * self.replay_speed)
        roots = [s for s in self.replay_sessions.values() if not s.get("parentID")]
        return {
            **copy.deepcopy(self.replay_status),
            "elapsedMs": elapsed,
            "rootSessionCount": len(roots),
            "totalSessionCount": len(self.replay_sessions),
            "activeSessionCount": len(self.replay_active_ids),
        }

    def _load_replay_bundle_file(self, file_path):
        resolved = Path(file_path).expanduser().resolve()
        if not resolved.is_file():
            raise ValueError(f"Replay recording not found: {file_path}")
        try:
            bundle = json.loads(resolved.read_text(encoding="utf-8"))
        except Exception as err:
            raise ValueError(f"Invalid replay recording JSON: {err}")
        if not isinstance(bundle, dict) or bundle.get("format") != "opencode-workload-recording-v1":
            raise ValueError("Expected format: opencode-workload-recording-v1")
        self.replay_bundle = bundle
        self.replay_file = str(resolved)
        return bundle

    def _prepare_replay_from_bundle(self):
        if self.replay_bundle is None:
            default_path = os.environ.get("OPENCODE_LAB_REPLAY_FILE") or (
                LIVE_OVERRIDE_REPLAY if LIVE_OVERRIDE_REPLAY.is_file() else DEFAULT_REPLAY_SAMPLE
            )
            self._load_replay_bundle_file(self.replay_file or default_path)
        bundle = self.replay_bundle
        initial = bundle.get("initial") or {}
        self.replay_projects = copy.deepcopy(bundle.get("projects") or [
            {"id": "prj_replay_00001", "canonical": approvals.DIRECTORY, "name": "Session lab",
             "time": {"created": 1789440000000}, "sandboxes": []}
        ])
        raw_models = copy.deepcopy(bundle.get("models") or PICKER_MODELS)
        self.replay_models = []
        for m in raw_models:
            mid = m.get("modelID") or m.get("id") or "cirrus-4"
            variants = m.get("variants") or []
            norm_variants = [v if isinstance(v, dict) else {"id": str(v)} for v in variants]
            self.replay_models.append({
                "id": m.get("id") or mid,
                "modelID": mid,
                "providerID": m.get("providerID") or "opencode",
                "name": m.get("name") or mid,
                "enabled": True,
                "status": "active",
                "variants": norm_variants,
                "capabilities": {"tools": True, "input": ["text", "image"], "output": ["text"]},
                "limit": {"context": m.get("context") or CONTEXT_WINDOW, "output": 32_000},
            })

        self.replay_all_sessions = {
            s["id"]: copy.deepcopy(s) for s in (bundle.get("sessions") or []) if isinstance(s, dict) and s.get("id")
        }
        init_sessions = initial.get("sessions") or bundle.get("sessions") or []
        self.replay_sessions = {
            s["id"]: copy.deepcopy(s) for s in init_sessions if isinstance(s, dict) and s.get("id")
        }
        for sid, s in list(self.replay_all_sessions.items()):
            if sid not in self.replay_sessions:
                self.replay_sessions[sid] = copy.deepcopy(s)

        self.replay_active_ids = set(initial.get("activeSessionIDs") or [])
        self.replay_events = copy.deepcopy(bundle.get("events") or [])
        self.replay_inboxes = {
            k: copy.deepcopy(v) for k, v in (initial.get("inboxesBySession") or {}).items() if isinstance(v, list)
        }
        self.replay_shells = {
            sh["id"]: copy.deepcopy(sh) for sh in (initial.get("shells") or []) if isinstance(sh, dict) and sh.get("id")
        }
        self.replay_shell_outputs = copy.deepcopy(initial.get("shellOutputs") or {})
        self.replay_permissions = copy.deepcopy(initial.get("permissionsByDirectory") or {})
        self.replay_forms = copy.deepcopy(initial.get("formsByDirectory") or {})

        # Build settled message lookup table for authoritative step/message settlements
        settled_source = bundle.get("settledMessagesBySession") or initial.get("messagesBySession") or {}
        self.replay_settled_messages = {}
        for sid, msgs in settled_source.items():
            if isinstance(msgs, list):
                self.replay_settled_messages[sid] = {
                    m["id"]: copy.deepcopy(m) for m in msgs if isinstance(m, dict) and m.get("id")
                }

        # Determine messages created during the event stream so they don't appear before their event
        created_in_stream = set()
        text_started_in_stream = set()
        deltas_by_part = {}
        for item in self.replay_events:
            ev = item.get("event") or {}
            etype = ev.get("type")
            d = ev.get("data") or {}
            sid = d.get("sessionID")
            mid = d.get("assistantMessageID") or d.get("messageID")
            if etype == "session.step.started" and sid and mid:
                created_in_stream.add((sid, mid))
            elif etype == "session.inbox.delivered" and sid and d.get("inboxID"):
                created_in_stream.add((sid, d["inboxID"]))
            elif etype == "session.text.started" and sid and mid:
                text_started_in_stream.add((sid, mid, d.get("ordinal", 0)))
            elif etype == "session.text.delta" and sid and mid and isinstance(d.get("delta"), str):
                pkey = (sid, mid, d.get("ordinal", 0))
                deltas_by_part[pkey] = deltas_by_part.get(pkey, "") + d["delta"]

        init_msgs_raw = initial.get("messagesBySession") or {}
        self.replay_messages = {}
        for sid, msgs in init_msgs_raw.items():
            if not isinstance(msgs, list):
                continue
            prepared = []
            for m in msgs:
                if not isinstance(m, dict) or not m.get("id"):
                    continue
                mid = m["id"]
                if (sid, mid) in created_in_stream and len(msgs) > 1:
                    continue
                mc = copy.deepcopy(m)
                if mc.get("type") == "assistant" and isinstance(mc.get("content"), list):
                    t_ord = 0
                    for part in mc["content"]:
                        if isinstance(part, dict) and part.get("type") == "text":
                            pkey = (sid, mid, t_ord)
                            t_ord += 1
                            if pkey in text_started_in_stream:
                                part["text"] = ""
                            elif pkey in deltas_by_part:
                                stream_tail = deltas_by_part[pkey]
                                full_t = part.get("text") or ""
                                if len(full_t) >= len(stream_tail):
                                    part["text"] = full_t[:len(full_t) - len(stream_tail)]
                prepared.append(mc)
            self.replay_messages[sid] = prepared

        # Ensure every session in the drawer/family has a valid initial transcript
        children_by_parent = {}
        for s in self.replay_sessions.values():
            if s.get("parentID"):
                children_by_parent.setdefault(s["parentID"], []).append(s)

        for sid, s in self.replay_sessions.items():
            if not self.replay_messages.get(sid):
                title = s.get("title") or "Session"
                children = children_by_parent.get(sid, [])
                content = []
                reports = []
                for idx, ch in enumerate(children[:4]):
                    description = ch.get("title") or "Subagent task"
                    content.append({
                        "type": "tool",
                        "id": f"call_rpl_sub_{sid}_{idx}",
                        "name": "subagent",
                        "state": {
                            "status": "completed",
                            "input": {"agent": ch.get("agent") or "explore", "description": description},
                            "content": [],
                            "metadata": {"sessionID": ch["id"], "status": "running"},
                        },
                    })
                    if ch["id"] not in self.replay_active_ids:
                        reports.append(subagent_report(f"msg_rpl_notice_{ch['id']}", description, "Completed check.",
                                                       ch["id"], ch.get("agent") or "explore"))
                content.append({"type": "text", "text": f"### {title}\n\n{PROSE}"})
                user_prefix = "You are a subagent spawned by another session.\n" if s.get("parentID") else ""
                self.replay_messages[sid] = reports + [
                    {"id": f"msg_rpl_asst_{sid}", "type": "assistant", "content": content,
                     "model": s.get("model") or dict(LAB_MODEL), "time": {"created": (s.get("time") or {}).get("updated") or 1789440000000}},
                    {"id": f"msg_rpl_user_{sid}", "type": "user", "text": user_prefix + title,
                     "time": {"created": ((s.get("time") or {}).get("updated") or 1789440000000) - 5000}},
                ]

        roots = [s for s in self.replay_sessions.values() if not s.get("parentID")]
        roots.sort(key=lambda s: (s.get("time") or {}).get("updated") or 0, reverse=True)
        primary = bundle.get("primaryRootSessionID")
        if not primary or primary not in self.replay_sessions:
            primary = roots[0]["id"] if roots else ROOT
        self.replay_primary_root = primary
        primary_children = children_by_parent.get(primary) or []
        self.replay_primary_child = primary_children[0]["id"] if primary_children else None

        duration_ms = int(bundle.get("durationMs") or (self.replay_events[-1]["tMs"] if self.replay_events else 0))
        self.replay_status.update(
            active=False,
            file=self.replay_file,
            speed=self.replay_speed,
            loop=self.replay_loop,
            startedAt=None,
            durationMs=duration_ms,
            firedEvents=0,
            totalEvents=len(self.replay_events),
            loopsCompleted=0,
            lateMs=0,
            primaryRootSessionID=self.replay_primary_root,
        )

    def _resolve_replay_session_id(self, requested_id):
        if requested_id in self.replay_sessions or requested_id in self.replay_all_sessions:
            return requested_id
        if requested_id == ROOT and self.replay_primary_root:
            return self.replay_primary_root
        if requested_id == CHILD and self.replay_primary_child:
            return self.replay_primary_child
        return requested_id

    def get_replay(self, path, query):
        if path == "/api/info":
            info = {"version": "session-rendering-lab", "pid": self.port}
            if self.upload_mode != "missing":
                info["paths"] = {"tmp": UPLOAD_TMP}
            return 200, info
        if path == "/api/project":
            return 200, copy.deepcopy(self.replay_projects)
        if path in ("/api/model", "/api/model/default"):
            models = copy.deepcopy(self.replay_models or PICKER_MODELS)
            return 200, {"data": models if path == "/api/model" else models[0]}
        if path == "/api/session/active":
            active = {sid: {"type": "running"} for sid in self.replay_active_ids}
            if self.replay_primary_root in self.replay_active_ids:
                active[ROOT] = {"type": "running"}
            return 200, {"data": active}
        if path == "/api/session":
            parent = query.get("parentID", [None])[0]
            search = query.get("search", [None])[0]
            limit = int(query.get("limit", ["50" if parent == "null" else "100"])[0])
            if parent == "null":
                roots = [copy.deepcopy(s) for s in self.replay_sessions.values() if not s.get("parentID")]
                if search:
                    q = search.lower()
                    roots = [s for s in roots if q in (s.get("title") or "").lower()]
                roots.sort(key=lambda s: (s.get("time") or {}).get("updated") or 0, reverse=True)
                for r in roots:
                    if r["id"] in self.viewed:
                        r.setdefault("time", {})["viewed"] = self.viewed[r["id"]]
                return 200, {"data": roots[:limit]}
            if parent is not None:
                target_parent = self._resolve_replay_session_id(parent)
                children = [copy.deepcopy(s) for s in self.replay_sessions.values() if s.get("parentID") == target_parent]
                children.sort(key=lambda s: (s.get("time") or {}).get("updated") or 0, reverse=True)
                return 200, {"data": children[:limit]}
            all_s = [copy.deepcopy(s) for s in self.replay_sessions.values()]
            all_s.sort(key=lambda s: (s.get("time") or {}).get("updated") or 0, reverse=True)
            return 200, {"data": all_s[:limit]}
        if path in ("/api/permission/request", "/api/form"):
            directory = query.get("location[directory]", [None])[0]
            if directory is None:
                return 400, {"error": "Expected location[directory]"}
            table = self.replay_permissions if path == "/api/permission/request" else self.replay_forms
            return 200, {"location": {"directory": directory}, "data": copy.deepcopy(table.get(directory, []))}
        if path == "/api/shell" or path.startswith("/api/shell/"):
            directory = query.get("location[directory]", [None])[0]
            if directory is None:
                return 400, {"error": "Expected location[directory]"}
            shells = [copy.deepcopy(sh) for sh in self.replay_shells.values() if sh.get("cwd") == directory]
            if path == "/api/shell":
                return 200, {"location": {"directory": directory}, "data": shells}
            match = re.fullmatch(r"/api/shell/([^/]+)(/output)?", path)
            sh = self.replay_shells.get(match[1]) if match else None
            if sh is None or sh.get("cwd") != directory:
                return 404, {"_tag": "ShellNotFoundError", "message": f"Shell command not found: {path}"}
            if not match[2]:
                return 200, {"location": {"directory": directory}, "data": copy.deepcopy(sh)}
            output = self.replay_shell_outputs.get(sh["id"], f"$ {sh.get('command', '')}\n")
            cursor = min(max(0, int(float(query.get("cursor", ["0"])[0]))), len(output))
            limit = max(0, int(float(query.get("limit", ["65536"])[0])))
            chunk = output[cursor:cursor + limit]
            return 200, {
                "location": {"directory": directory},
                "data": {"output": chunk, "cursor": cursor + len(chunk), "size": len(output), "truncated": False},
            }
        match = re.fullmatch(r"/api/session/([^/]+)(?:/(.*))?", path)
        if match:
            req_sid, suffix = match.groups()
            sid = self._resolve_replay_session_id(req_sid)
            session = self.replay_sessions.get(sid) or self.replay_all_sessions.get(sid)
            if session is None:
                return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
            if suffix is None:
                info = copy.deepcopy(session)
                if req_sid == ROOT:
                    info["id"] = ROOT
                if req_sid in self.viewed:
                    info.setdefault("time", {})["viewed"] = self.viewed[req_sid]
                elif sid in self.viewed:
                    info.setdefault("time", {})["viewed"] = self.viewed[sid]
                return 200, {"data": info}
            if suffix == "inbox":
                return 200, {"data": copy.deepcopy(self.replay_inboxes.get(sid, []))}
            if suffix == "message":
                self.reads[path] = self.reads.get(path, 0) + 1
                limit = int(query.get("limit", [200])[0])
                rows = copy.deepcopy(self.replay_messages.get(sid, []))
                if req_sid == ROOT and rows and not any(m.get("id") == "msg_lab_user" for m in rows):
                    rows[-1]["id"] = "msg_lab_user"
                offset = 0
                if "cursor" in query:
                    try:
                        generation, offset = map(int, query["cursor"][0].split(":"))
                        if "order" in query or generation != self.generation or offset < 0:
                            raise ValueError()
                    except ValueError:
                        return 400, {"error": "Invalid history cursor"}
                end = offset + max(1, min(limit, 200))
                cursor = {"next": f"{self.generation}:{end}"} if end < len(rows) else {}
                return 200, {"data": rows[offset:end], "cursor": cursor}
            if suffix.startswith("message/"):
                msg_id = suffix[len("message/"):]
                rows = self.replay_messages.get(sid, [])
                found = next((copy.deepcopy(m) for m in rows if m.get("id") == msg_id), None)
                if not found:
                    found = copy.deepcopy(self.replay_settled_messages.get(sid, {}).get(msg_id))
                return (200, {"data": found}) if found else (404, {"error": "Unknown fixture message"})
        return 404, {"error": f"Replay route not implemented: {path}"}

    def reply_replay(self, method, path, body, query=None):
        view_match = re.fullmatch(r"/api/session/([^/]+)/view", path)
        if method == "POST" and view_match:
            idle = body.get("idle") if isinstance(body, dict) else None
            if type(idle) is not int or idle < 0:
                return 400, {"error": "Expected an observed idle watermark"}
            req_sid = view_match[1]
            sid = self._resolve_replay_session_id(req_sid)
            with self.condition:
                self.viewed[req_sid] = max(self.viewed.get(req_sid, 0), idle)
                self.viewed[sid] = max(self.viewed.get(sid, 0), idle)
                if sid in self.replay_sessions:
                    self.replay_sessions[sid].setdefault("time", {})["viewed"] = self.viewed[sid]
                self.view_receipts.append({"sessionID": req_sid, "idle": idle})
                self.push("session.viewed", {"sessionID": sid, "idle": idle})
            return 204, {}
        int_match = re.fullmatch(r"/api/session/([^/]+)/interrupt", path)
        if method == "POST" and int_match:
            sid = self._resolve_replay_session_id(int_match[1])
            with self.condition:
                was = sid in self.replay_active_ids
                self.replay_active_ids.discard(sid)
                self.interrupts += 1
                if was:
                    self.push("session.execution.interrupted", {"sessionID": sid})
            return 200, {"interrupted": was}
        bg_match = re.fullmatch(r"/api/session/([^/]+)/background", path)
        if method == "POST" and bg_match:
            return 200, {"data": {"moved": []}}
        wait_match = re.fullmatch(r"/api/experimental/session/([^/]+)/wait", path)
        if method == "POST" and wait_match:
            sid = self._resolve_replay_session_id(wait_match[1])
            with self.condition:
                if self.condition.wait_for(lambda: sid not in self.replay_active_ids, timeout=10):
                    return 204, None
                return 408, {"error": "The session is still running"}
        prompt_match = re.fullmatch(r"/api/session/([^/]+)/prompt", path)
        if method == "POST" and prompt_match:
            if not isinstance(body, dict) or not isinstance(body.get("id"), str) or not isinstance(body.get("text"), str):
                return 422, {"error": "Expected a prompt id and text"}
            sid = self._resolve_replay_session_id(prompt_match[1])
            with self.condition:
                msg = echo(body)
                msg["time"] = {"created": int(time.time() * 1000)}
                self.replay_messages.setdefault(sid, []).insert(0, msg)
                self.prompt_posts.append({"id": body["id"], "outcome": "admitted", "sessionID": sid, "text": body["text"]})
                self.push("session.inbox.delivered", {"sessionID": sid, "inboxID": body["id"]})
                self.push("session.message.content.updated", {"sessionID": sid, "messageID": body["id"]})
            return 200, {"data": {"id": body["id"]}}
        return None

    def _ensure_replay_assistant_message(self, sid, msg_id, data=None):
        msgs = self.replay_messages.setdefault(sid, [])
        found = next((m for m in msgs if m.get("id") == msg_id), None)
        if found is None:
            found = {
                "id": msg_id,
                "type": "assistant",
                "content": [],
                "time": {"created": int((data or {}).get("started") or time.time() * 1000)},
            }
            if isinstance((data or {}).get("model"), dict):
                found["model"] = copy.deepcopy(data["model"])
            if isinstance((data or {}).get("agent"), str):
                found["agent"] = data["agent"]
            msgs.insert(0, found)
        return found

    def _apply_replay_event(self, etype, data):
        """Mutates in-memory REST state to match the SSE event before emitting it."""
        if not isinstance(data, dict):
            return
        now = int(time.time() * 1000)
        sid = data.get("sessionID")
        msg_id = data.get("assistantMessageID") or data.get("messageID")
        if sid:
            if sid not in self.replay_sessions and sid in self.replay_all_sessions:
                self.replay_sessions[sid] = copy.deepcopy(self.replay_all_sessions[sid])
            if sid in self.replay_sessions:
                self.replay_sessions[sid].setdefault("time", {})["updated"] = now

        if etype == "session.execution.started" and sid:
            self.replay_active_ids.add(sid)
        elif etype in ("session.execution.succeeded", "session.execution.failed", "session.execution.interrupted") and sid:
            self.replay_active_ids.discard(sid)
            if sid in self.replay_sessions:
                self.replay_sessions[sid].setdefault("time", {})["idle"] = now
        elif etype == "session.created" and sid:
            if sid not in self.replay_sessions:
                self.replay_sessions[sid] = copy.deepcopy(self.replay_all_sessions.get(sid) or {
                    "id": sid, "projectID": "prj_replay_00001", "title": "New session",
                    "time": {"created": now, "updated": now},
                    "location": {"directory": "/fixture/workspace/project-01"},
                    **({"parentID": data["parentID"]} if data.get("parentID") else {}),
                })
        elif etype == "session.renamed" and sid and isinstance(data.get("title"), str):
            if sid in self.replay_sessions:
                self.replay_sessions[sid]["title"] = data["title"]
        elif etype == "session.deleted" and sid:
            self.replay_sessions.pop(sid, None)
            self.replay_active_ids.discard(sid)
        elif etype == "session.viewed" and sid:
            idle = int(data.get("idle") or now)
            self.viewed[sid] = max(self.viewed.get(sid, 0), idle)
            if sid in self.replay_sessions:
                self.replay_sessions[sid].setdefault("time", {})["viewed"] = self.viewed[sid]
        elif etype == "session.inbox.enqueued" and sid and data.get("inboxID"):
            inbox_id = data["inboxID"]
            item = copy.deepcopy(data.get("item") or {"type": "user", "delivery": "steer", "payload": {"text": ""}})
            item["id"] = inbox_id
            inbox = [i for i in self.replay_inboxes.get(sid, []) if i.get("id") != inbox_id]
            inbox.append(item)
            self.replay_inboxes[sid] = inbox
        elif etype == "session.inbox.delivery.changed" and sid and data.get("inboxID"):
            for item in self.replay_inboxes.get(sid, []):
                if item.get("id") == data["inboxID"] and data.get("delivery"):
                    item["delivery"] = data["delivery"]
        elif etype == "session.inbox.cancelled" and sid and data.get("inboxID"):
            self.replay_inboxes[sid] = [i for i in self.replay_inboxes.get(sid, []) if i.get("id") != data["inboxID"]]
        elif etype == "session.inbox.delivered" and sid and data.get("inboxID"):
            inbox_id = data["inboxID"]
            popped = next((i for i in self.replay_inboxes.get(sid, []) if i.get("id") == inbox_id), None)
            self.replay_inboxes[sid] = [i for i in self.replay_inboxes.get(sid, []) if i.get("id") != inbox_id]
            msgs = self.replay_messages.setdefault(sid, [])
            if not any(m.get("id") == inbox_id for m in msgs):
                settled = self.replay_settled_messages.get(sid, {}).get(inbox_id)
                if settled:
                    msgs.insert(0, copy.deepcopy(settled))
                elif popped:
                    payload = popped.get("payload") or {}
                    msgs.insert(0, {
                        "id": inbox_id,
                        "type": popped.get("type", "user"),
                        "time": {"created": now},
                        **copy.deepcopy(payload),
                    })
        elif etype == "session.step.started" and sid and msg_id:
            self.replay_active_ids.add(sid)
            self._ensure_replay_assistant_message(sid, msg_id, data)
        elif etype in ("session.text.started", "session.text.delta", "session.text.ended") and sid and msg_id:
            self.replay_active_ids.add(sid)
            msg = self._ensure_replay_assistant_message(sid, msg_id, data)
            ordinal = int(data.get("ordinal") or 0)
            content = msg.setdefault("content", [])
            text_parts = [p for p in content if isinstance(p, dict) and p.get("type") == "text"]
            while len(text_parts) <= ordinal:
                new_part = {"type": "text", "text": ""}
                content.append(new_part)
                text_parts.append(new_part)
            target = text_parts[ordinal]
            if etype == "session.text.delta" and isinstance(data.get("delta"), str):
                target["text"] = (target.get("text") or "") + data["delta"]
            elif etype == "session.text.ended" and isinstance(data.get("text"), str):
                target["text"] = data["text"]
        elif etype in ("session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended") and sid and msg_id:
            self.replay_active_ids.add(sid)
            msg = self._ensure_replay_assistant_message(sid, msg_id, data)
            content = msg.setdefault("content", [])
            rpart = next((p for p in content if isinstance(p, dict) and p.get("type") == "reasoning"), None)
            if rpart is None:
                rpart = {"type": "reasoning", "text": ""}
                content.append(rpart)
            if etype == "session.reasoning.delta" and isinstance(data.get("delta"), str):
                rpart["text"] = (rpart.get("text") or "") + data["delta"]
            elif etype == "session.reasoning.ended" and isinstance(data.get("text"), str):
                rpart["text"] = data["text"]
        elif etype in ("session.tool.input.started", "session.tool.called", "session.tool.progress", "session.tool.success", "session.tool.failed") and sid and msg_id and data.get("id"):
            self.replay_active_ids.add(sid)
            msg = self._ensure_replay_assistant_message(sid, msg_id, data)
            call_id = data["id"]
            content = msg.setdefault("content", [])
            tpart = next((p for p in content if isinstance(p, dict) and p.get("type") == "tool" and p.get("id") == call_id), None)
            if tpart is None:
                tpart = {
                    "type": "tool",
                    "id": call_id,
                    "name": data.get("name") or "shell",
                    "time": {"created": now, "ran": now},
                    "state": {"status": "running", "input": {}, "content": [], "metadata": {}},
                }
                content.append(tpart)
            state = tpart.setdefault("state", {"status": "running", "input": {}, "content": [], "metadata": {}})
            if etype == "session.tool.input.started" and data.get("name"):
                tpart["name"] = data["name"]
                state["status"] = "streaming"
            elif etype == "session.tool.called":
                state["status"] = "running"
                if "input" in data:
                    state["input"] = copy.deepcopy(data["input"])
            elif etype == "session.tool.progress":
                if isinstance(data.get("metadata"), dict):
                    state["metadata"] = copy.deepcopy(data["metadata"])
            elif etype == "session.tool.success":
                state["status"] = "completed"
                if isinstance(data.get("content"), list):
                    state["content"] = copy.deepcopy(data["content"])
                if isinstance(data.get("metadata"), dict):
                    state["metadata"] = copy.deepcopy(data["metadata"])
                settled_msg = self.replay_settled_messages.get(sid, {}).get(msg_id)
                if settled_msg:
                    settled_tool = next(
                        (p for p in (settled_msg.get("content") or [])
                         if isinstance(p, dict) and p.get("type") == "tool" and p.get("id") == call_id),
                        None,
                    )
                    if settled_tool and isinstance((settled_tool.get("state") or {}).get("content"), list):
                        state["content"] = copy.deepcopy(settled_tool["state"]["content"])
            elif etype == "session.tool.failed":
                state["status"] = "error"
                state["error"] = copy.deepcopy(data.get("error") or {"type": "tool.execution", "message": "Tool failed"})
                if isinstance(data.get("content"), list):
                    state["content"] = copy.deepcopy(data["content"])
        elif etype in ("session.step.ended", "session.message.content.updated", "session.usage.updated") and sid:
            if msg_id:
                settled_msg = self.replay_settled_messages.get(sid, {}).get(msg_id)
                if settled_msg:
                    msgs = self.replay_messages.setdefault(sid, [])
                    idx = next((i for i, m in enumerate(msgs) if m.get("id") == msg_id), None)
                    if idx is not None:
                        msgs[idx] = copy.deepcopy(settled_msg)
                    else:
                        msgs.insert(0, copy.deepcopy(settled_msg))
                elif isinstance(data.get("tokens"), dict):
                    msg = self._ensure_replay_assistant_message(sid, msg_id, data)
                    msg["tokens"] = copy.deepcopy(data["tokens"])
                    if isinstance(data.get("cost"), (int, float)):
                        msg["cost"] = data["cost"]
        elif etype == "shell.created" and isinstance(data.get("info"), dict) and data["info"].get("id"):
            sh = copy.deepcopy(data["info"])
            self.replay_shells[sh["id"]] = sh
            self.replay_shell_outputs.setdefault(sh["id"], f"$ {sh.get('command', '')}\n[0001] Running...\n")
        elif etype == "shell.exited" and data.get("id"):
            sh_id = data["id"]
            if sh_id in self.replay_shells:
                self.replay_shells[sh_id]["status"] = data.get("status", "exited")
                self.replay_shells[sh_id]["exit"] = data.get("exit", 0)
        elif etype == "shell.deleted" and data.get("id"):
            self.replay_shells.pop(data["id"], None)

    def control_replay(self, body):
        """POST /lab/replay {file?, speed?: 0.1...32.0, loop?: bool, action?: start|stop|reset}."""
        if not isinstance(body, dict) or set(body) - {"file", "speed", "loop", "action"}:
            raise ValueError("Expected {file?, speed?: 0.1...32.0, loop?: bool, action?: start|stop|reset}")
        action = body.get("action", "start")
        if action not in ("start", "stop", "reset"):
            raise ValueError("action must be start, stop, or reset")
        speed = body.get("speed", self.replay_speed)
        if type(speed) not in (int, float) or not 0.1 <= float(speed) <= 32.0:
            raise ValueError("speed must be a number in 0.1...32.0")
        loop = body.get("loop", self.replay_loop)
        if type(loop) is not bool:
            raise ValueError("loop must be a boolean")
        file_path = body.get("file")
        if file_path is not None and not isinstance(file_path, str):
            raise ValueError("file must be a path string")

        with self.condition:
            self.replay_speed = float(speed)
            self.replay_loop = loop
            if file_path:
                self._load_replay_bundle_file(file_path)
            if self.checkpoint != "replay":
                self.select("replay")
            else:
                self.replay_epoch += 1
                self.replay_status["active"] = False
                self._prepare_replay_from_bundle()

            if action == "stop":
                self.window_stream_active = False
                self.showcase["active"] = False
                return self.replay_snapshot_info()
            if action == "reset":
                self.window_stream_active = False
                self.showcase["active"] = False
                self.push("server.connected", {})
                return self.replay_snapshot_info()

            generation = self.generation
            epoch = self.replay_epoch
            duration_ms = self.replay_status["durationMs"]
            scaled_duration_ms = int(duration_ms / self.replay_speed)
            self.replay_started_monotonic = time.monotonic()
            started_epoch = int(time.time() * 1000)
            self.replay_status.update(
                active=True,
                speed=self.replay_speed,
                loop=self.replay_loop,
                startedAt=started_epoch,
                firedEvents=0,
                lateMs=0,
            )
            self.window_stream_active = True
            self.showcase.update(
                startedAt=started_epoch,
                durationMs=scaled_duration_ms,
                active=True,
                fired=0,
                lateMs=0,
            )

        def run_replay():
            pass_index = 0
            while True:
                with self.condition:
                    if self.generation != generation or self.replay_epoch != epoch or not self.replay_status["active"]:
                        return
                    if pass_index > 0:
                        self._prepare_replay_from_bundle()
                        self.replay_status["active"] = True
                        self.replay_status["loopsCompleted"] = pass_index
                        self.replay_started_monotonic = time.monotonic()
                        self.push("server.connected", {})
                    events = [
                        (float(item.get("tMs", 0)) / 1000.0, item.get("event") or {})
                        for item in self.replay_events
                        if isinstance(item, dict) and (item.get("event") or {}).get("type") != "server.connected"
                    ]
                    speed_now = self.replay_speed
                    started = time.monotonic()

                for offset_s, ev in events:
                    target = started + (offset_s / speed_now)
                    wait_s = target - time.monotonic()
                    if wait_s > 0:
                        time.sleep(wait_s)
                    with self.condition:
                        if self.generation != generation or self.replay_epoch != epoch or not self.replay_status["active"]:
                            return
                        etype = ev.get("type")
                        edata = copy.deepcopy(ev.get("data") or {})
                        if etype:
                            self._apply_replay_event(etype, edata)
                            self.push(etype, edata)
                            self.replay_status["firedEvents"] += 1
                            self.window_stream_revision = self.replay_status["firedEvents"]
                            late_ms = max(0, int((time.monotonic() - target) * 1000))
                            self.replay_status["lateMs"] = max(self.replay_status["lateMs"], late_ms)
                            self.showcase["fired"] = self.replay_status["firedEvents"]
                            self.showcase["lateMs"] = self.replay_status["lateMs"]

                with self.condition:
                    if self.generation != generation or self.replay_epoch != epoch or not self.replay_status["active"]:
                        return
                    if not self.replay_loop:
                        self.replay_status["active"] = False
                        self.window_stream_active = False
                        self.showcase["active"] = False
                        return
                    pass_index += 1

        threading.Thread(target=run_replay, daemon=True).start()
        return self.replay_snapshot_info()

    def get_base(self, path, query):
        status, payload = super().get(path, query)
        payload = copy.deepcopy(payload)
        if path == "/api/info":
            payload["version"] = "session-rendering-lab"
            if self.upload_mode != "missing":
                payload["paths"] = {"tmp": UPLOAD_TMP}
        if path == "/api/project":
            payload[0]["name"] = "Session lab"
            payload[0]["icon"] = {"url": LAB_ICON_OPENCODE}
            payload += [dict(project, time={"created": 1789440000000}, sandboxes=[]) for project in LAB_PROJECTS]
        return status, payload

    def list_folder(self, query):
        """`GET /api/fs/list` as V2 answers it: entry paths relative to the
        default location (LAB_HOME), directories ending in "/", and a 500 for a
        missing folder or a file."""
        location = query.get("location[directory]", [None])[0]
        path = query.get("path", [None])[0]
        absolute = os.path.normpath(path if path and path.startswith("/") else os.path.join(location or LAB_HOME, path or "."))
        self.folder_reads.append({"path": absolute, "location": location})
        if self.folder_failures > 0:
            self.folder_failures -= 1
            return 500, {"name": "UnknownError", "data": {"message": "EACCES: permission denied"}}
        if absolute not in LAB_FOLDERS:
            return 500, {"name": "UnknownError", "data": {"message": "ENOENT: no such file or directory"}}
        base = location or LAB_HOME
        data = []
        for entry in LAB_FOLDERS[absolute]:
            folder = entry.endswith("/")
            child = os.path.join(absolute, entry.rstrip("/"))
            data.append({"path": os.path.relpath(child, base) + ("/" if folder else ""), "type": "directory" if folder else "file"})
        return 200, {"location": {"directory": base}, "data": data}

    def find_files(self, query):
        """`GET /api/fs/find` as V2 answers it: relative file paths matching `query`."""
        location = query.get("location[directory]", [LAB_HOME])[0]
        raw_query = (query.get("query", [""])[0] or "").strip().lower()
        limit = max(1, min(100, int(query.get("limit", ["30"])[0] or 30)))
        self.find_queries.append({"query": raw_query, "location": location})
        matched = []
        for path in LAB_AUTOCOMPLETE_FILES:
            if not raw_query:
                matched.append({"path": path})
                continue
            target = path.lower()
            qi = 0
            for ch in target:
                if qi < len(raw_query) and ch == raw_query[qi]:
                    qi += 1
            if qi == len(raw_query) or raw_query in target:
                matched.append({"path": path})
        return 200, {"location": {"directory": location}, "data": matched[:limit]}

    def report_reply(self, method, path, body):
        """Phone Reports: create, rename, delete, and queued prompts. None when not a report route."""
        if method == "POST" and path == "/api/session":
            directory = ((body or {}).get("location") or {}).get("directory")
            if not isinstance(directory, str):
                return 422, {"error": "Expected {location: {directory}}"}
            with self.condition:
                identifier = f"ses_lab_report_{len(self.report_sessions) + 1}"
                while identifier in self.report_sessions:
                    identifier += "0"
                now = int(time.time() * 1000)
                self.report_sessions[identifier] = {"title": "New session", "directory": directory, "created": now, "updated": now}
                self.push("session.created", {"sessionID": identifier})
                return 200, {"data": self.report_session(identifier)}
        match = re.fullmatch(r"/api/session/(ses_lab_report_\d+)(/prompt|/model)?", path)
        if not match:
            return None
        with self.condition:
            if match[1] not in self.report_sessions:
                return 404, {"name": "NotFoundError", "data": {"message": "Session not found"}}
            record = self.report_sessions[match[1]]
            if method == "PATCH" and not match[2]:
                if set(body or {}) != {"title"}:
                    return 422, {"error": "Expected {title: string}"}
                record["title"] = body["title"]
                self.push("session.renamed", {"sessionID": match[1], "title": body["title"]})
                return 204, None
            if method == "DELETE" and not match[2]:
                del self.report_sessions[match[1]]
                self.push("session.deleted", {"sessionID": match[1]})
                return 204, None
            if method == "POST" and match[2] == "/model":
                model = (body or {}).get("model")
                if set(body or {}) != {"model"} or not isinstance(model, dict) or not {"id", "providerID"} <= set(model) \
                        or not set(model) <= {"id", "providerID", "variant"}:
                    return 422, {"error": "Expected {model: {id, providerID, variant?}}"}
                record["model"] = model
                return 200, {"data": self.report_session(match[1])}
            if method == "POST" and match[2]:
                if not isinstance(body, dict) or not isinstance(body.get("id"), str) or not isinstance(body.get("text"), str):
                    return 422, {"error": "Expected a prompt id and text"}
                if self.report_failures > 0:
                    self.report_failures -= 1
                    return 500, {"name": "UnknownError", "data": {"message": "ENOSPC: no space left on device"}}
                message = echo(body)
                message["time"] = {"created": int(time.time() * 1000)}
                record["updated"] = message["time"]["created"]
                self.report_prompts.append({
                    "sessionID": match[1], "id": body["id"], "text": body["text"], "delivery": body.get("delivery"),
                    "files": [{"name": f.get("name"), "mime": f.get("mime"), "bytes": len(base64.b64decode(f.get("data", "")))}
                              for f in message.get("files", [])],
                    "attachments": ((body.get("metadata") or {}).get("attachments") or []),
                    "message": message,
                })
                return 200, {"data": {"id": body["id"]}}
        return 405, {"error": "Unsupported Phone Reports route"}

    def update_inbox(self, method, inbox_id, body):
        """PATCH changes an undelivered item's delivery; DELETE cancels it."""
        with self.condition:
            match = next((i for i in self.queued_inputs if i["id"] == inbox_id), None)
            if method == "PATCH":
                if not isinstance(body, dict) or set(body) != {"delivery"} or body["delivery"] not in ("steer", "queue"):
                    return 422, {"error": "Expected {delivery: steer|queue}"}
                if match is None:
                    return 404, {"error": "Unknown inbox item"}
                match["delivery"] = body["delivery"]
                self.push("session.inbox.delivery.changed", {"sessionID": ROOT, "inboxID": inbox_id, "delivery": body["delivery"]})
            else:
                # Unavailable items are a no-op, like the server.
                self.cancelled_inbox_ids.add(inbox_id)
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != inbox_id]
                if match is not None and match.get("type") == "user":
                    self.prompt_running = False
                self.push("session.inbox.cancelled", {"sessionID": ROOT, "inboxID": inbox_id})
            self.condition.notify_all()
        return 204, None

    def mark_root_viewed(self):
        """`/lab/viewed`: another client (the desktop) read the lab session up
        to its newest reply, as its `session.viewed` event says."""
        with self.condition:
            idle = 1789440000000 + self.generation
            self.viewed[ROOT] = max(self.viewed.get(ROOT, 0), idle)
            self.push("session.viewed", {"sessionID": ROOT, "idle": idle})
            return {"sessionID": ROOT, "idle": idle}

    def drop_streams(self):
        """`/lab/reconnect`: every live event stream ends; the app reconnects
        and reconciles with a REST read."""
        with self.condition:
            self.stream_epoch += 1
            self.condition.notify_all()
            return {"epoch": self.stream_epoch}

    def push(self, event_type, data):
        self.sequence += 1
        self.events.append((self.sequence, {"type": event_type, "data": data}))
        # The playground's continuous mode runs indefinitely; readers keep up.
        if len(self.events) > 4000:
            del self.events[:2000]
        self.condition.notify_all()

    def move_to_background(self):
        """Like the server: the blocking shell's call completes with the
        moved-output notice, and the agent carries on with a short reply."""
        with self.condition:
            if self.checkpoint != "move-background" or self.background_moved:
                return 200, {"data": {"moved": []}}
            self.background_moved = True
            generation = self.generation
            self.push("session.tool.success", {
                "sessionID": ROOT, "assistantMessageID": "msg_lab_move_tool", "id": "call_lab_move_watch",
                "content": [{"type": "text", "text": MOVED_WATCHER}], "metadata": {"shellID": "sh_lab_move_watch"},
            })

        def reply():
            time.sleep(0.6)
            text = "The watcher keeps running in the background. I’ll check its output after the subagent reports back."
            with self.condition:
                if self.generation != generation or self.prompt_posts:
                    return
                self.sent_messages.append(assistant("msg_lab_move_reply", text))
                for type_, data in (
                    ("session.text.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_reply", "ordinal": 0}),
                    ("session.text.delta", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_reply", "ordinal": 0, "delta": text}),
                    ("session.text.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_reply", "ordinal": 0, "text": text}),
                ):
                    self.push(type_, data)

        threading.Thread(target=reply, daemon=True).start()
        return 200, {"data": {"moved": ["sh_lab_move_watch"]}}

    def rename(self, body):
        """`session.update` as the V2 server answers it: a title renames, an
        empty one asks the server to write one, and a malformed body is a 400
        `InvalidRequestError` (the OpenAPI forbids other keys)."""
        title = body.get("title") if isinstance(body, dict) else None
        if set(body or {}) != {"title"} or not isinstance(title, str):
            return 400, {"_tag": "InvalidRequestError", "message": "Expected {title: string}"}
        if title == "":
            # Writing a title takes the server a moment.
            time.sleep(self.auto_title_delay)
            title = "Fix the flaky upload test"
        with self.condition:
            self.title_override = title
            self.sheet_actions.append({"action": "rename", "sessionID": ROOT, "title": title})
            self.push("session.renamed", {"sessionID": ROOT, "title": title})
        return 204, None

    def compact(self, body):
        if body != {}:
            return 422, {"error": "Expected an empty compaction request"}
        with self.condition:
            identifier = f"msg_lab_compact_{len(self.compactions) + 1}"
            generation = self.generation
            self.sheet_actions.append({"action": "compact", "sessionID": ROOT, "id": identifier})
            item = {"id": identifier, "sessionID": ROOT, "time": {"created": int(time.time() * 1000)},
                    "type": "compaction", "payload": {}, "delivery": "steer"}
            self.queued_inputs.append(copy.deepcopy(item))
            self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": identifier, "item": {"type": "compaction"}})

        queued_seconds, running_seconds = self.compact_delays

        def run():
            time.sleep(queued_seconds)
            with self.condition:
                if self.generation != generation:
                    return
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != identifier]
                newest = self.messages()
                self.compactions.append({"id": identifier, "type": "compaction", "status": "running", "reason": "manual",
                                         "summary": "", "recent": "", "after": newest[-1]["id"] if newest else None})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
                self.push("session.compaction.started", {"sessionID": ROOT, "messageID": identifier})
            time.sleep(running_seconds)
            with self.condition:
                if self.generation != generation:
                    return
                tokens = self.context_tokens or 0
                self.compactions[-1].update(status="completed", summary="## Summary\n\n- Kept the session plan.",
                                            tokens={"input": tokens, "output": 1200, "reasoning": 0, "cache": {"read": 0, "write": 0}})
                self.push("session.compaction.ended", {"sessionID": ROOT, "messageID": identifier})

        threading.Thread(target=run, daemon=True).start()
        return 200, {"data": item}

    def set_models(self, body):
        """{catalog: "fixture" | "picker"}: the model catalog; picker starts the session on Cirrus 4 at High."""
        if not isinstance(body, dict) or set(body) != {"catalog"} or body["catalog"] not in ("fixture", "picker"):
            raise ValueError('Expected {catalog: "fixture" | "picker"}')
        with self.condition:
            self.model_catalog = body["catalog"]
            self.session_model = copy.deepcopy(PICKER_DEFAULT) if body["catalog"] == "picker" else dict(LAB_MODEL)
            return {"catalog": self.model_catalog, "sessionModel": copy.deepcopy(self.session_model)}

    def switch_model(self, body):
        """Like V2's `Session.switchModel`: an unchanged model (default level
        matching none) records nothing; a change becomes a `model-switched`
        message, ahead of the prompt that applied it, and `session.model.selected`."""
        model = (body or {}).get("model") if isinstance(body, dict) else None
        if set(body or {}) != {"model"} or not isinstance(model, dict) or not {"id", "providerID"} <= set(model) \
                or not set(model) <= {"id", "providerID", "variant"}:
            return 422, {"error": "Expected {model: {id, providerID, variant?}}"}
        with self.condition:
            current = self.session_model
            def key(ref):
                return ref.get("providerID"), ref.get("id"), ref.get("variant") or "default"
            if key(current) == key(model):
                return 204, None
            identifier = opencode_id("msg", int(time.time() * 1000), len(self.model_switches) + 1)
            self.sent_messages.append({"id": identifier, "type": "model-switched", "model": copy.deepcopy(model),
                                       "previous": copy.deepcopy(current), "time": {"created": int(time.time() * 1000)}})
            self.model_switches.append({"id": identifier, "model": copy.deepcopy(model), "previous": copy.deepcopy(current)})
            self.session_model = copy.deepcopy(model)
            self.push("session.model.selected", {"sessionID": ROOT, "model": model, "previous": current})
            return 204, None

    def fork(self, body):
        if body != {}:
            return 422, {"error": "Expected an empty fork request"}
        with self.condition:
            self.forked = True
            self.sheet_actions.append({"action": "fork", "sessionID": ROOT, "fork": FORK})
            self.push("session.created", {"sessionID": FORK})
            return 200, {"data": self.session_info(FORK)}

    def reply(self, method, path, body, query=None):
        report = self.report_reply(method, path, body)
        if report is not None:
            return report
        if self.checkpoint == "replay":
            replayed = self.reply_replay(method, path, body, query)
            if replayed is not None:
                return replayed
        mcp = re.fullmatch(r"/api/experimental/mcp/([^/]+)/(connect|disconnect)", path)
        if mcp and method == "POST":
            with self.condition:
                if not any(server["name"] == mcp[1] for server in self.lab_mcp()):
                    return 404, {"error": "McpServerNotFoundError"}
            if mcp[2] == "connect":
                time.sleep(LAB_MCP_CONNECT_DELAY)
            with self.condition:
                servers = self.lab_mcp()
                for server in servers:
                    if server["name"] == mcp[1]:
                        server["status"] = {"status": "connected"} if mcp[2] == "connect" else {"status": "disabled"}
                self.mcp_servers = servers
                return 204, None
        oauth = re.fullmatch(r"/api/integration/([^/]+)/connect/oauth(?:/([^/]+))?", path)
        if oauth and method == "POST" and oauth[2] is None:
            return 200, {"location": {"directory": LAB_HOME}, "data": {"attemptID": "att_lab", "url": "https://linear.app/oauth/authorize?client_id=lab", "instructions": "", "mode": "auto", "time": {"created": 0, "expires": 0}}}
        if oauth and method == "DELETE":
            return 204, None
        item = re.fullmatch(r"/api/session/(" + ROOT + r")/inbox/([^/]+)", path)
        if item and method in ("PATCH", "DELETE"):
            return self.update_inbox(method, item[2], body)
        # Long-title and many-row drawer sessions archive and delete as the others do.
        other = re.fullmatch(r"/api/session/(ses_lab_(?:other|long|many)_\w+)", path)
        if other and method in ("PATCH", "DELETE"):
            return self.update_other_session(method, other[1], body)
        if method == "PATCH" and path == f"/api/session/{ROOT}":
            return self.rename(body)
        if method == "POST" and path == f"/api/session/{ROOT}/compact":
            return self.compact(body)
        if method == "POST" and path == f"/api/session/{ROOT}/revert/stage":
            return self.stage_revert(body)
        if method == "DELETE" and path == f"/api/session/{ROOT}/revert":
            return self.clear_revert()
        if method == "POST" and path == f"/api/session/{ROOT}/interrupt":
            return self.interrupt()
        job_cancel = re.fullmatch(r"/api/experimental/job/([^/]+)/cancel", path)
        if method == "POST" and job_cancel:
            return self.cancel_job(job_cancel[1])
        if method == "POST" and path == f"/api/session/{CHILD}/interrupt" and self.checkpoint == "background-jobs":
            return self.interrupt_job_child()
        if method == "POST" and path == f"/api/session/{ROOT}/background":
            return self.move_to_background()
        if method == "POST" and path == f"/api/session/{ROOT}/model":
            return self.switch_model(body)
        if method == "POST" and path == f"/api/session/{ROOT}/agent":
            if not isinstance(body, dict) or set(body) != {"agent"} or not isinstance(body["agent"], str):
                return 422, {"error": "Expected {agent: string}"}
            with self.condition:
                self.agent_switches.append(body["agent"])
            return 204, None
        if method == "POST" and path == f"/api/session/{ROOT}/fork":
            return self.fork(body)
        if method == "POST" and path == f"/api/session/{ROOT}/command":
            if not isinstance(body, dict) or not isinstance(body.get("name"), str) or not isinstance(body.get("text"), str):
                return 422, {"error": "Expected {name, text}"}
            with self.condition:
                command_id = f"msg_lab_command_{len(self.command_posts) + 1}"
                self.command_posts.append({
                    "id": command_id,
                    "name": body["name"],
                    "text": body["text"],
                    "delivery": body.get("delivery", "steer"),
                    "agents": copy.deepcopy(body.get("agents") or []),
                    "skills": copy.deepcopy(body.get("skills") or []),
                    "files": copy.deepcopy(body.get("files") or []),
                })
                self.sent_messages.append({
                    "id": command_id,
                    "type": "user",
                    "text": f"/{body['name']}" + (f" {body['text']}" if body["text"] else ""),
                })
                self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": command_id})
                return 204, None
        if method == "DELETE" and path == f"/api/session/{FORK}":
            with self.condition:
                if not self.forked:
                    return 404, {"error": "Unknown fixture session"}
                self.forked = False
                self.sheet_actions.append({"action": "delete", "sessionID": FORK})
                self.push("session.deleted", {"sessionID": FORK})
                return 204, None
        if method != "POST":
            return super().reply(method, path, body, query)
        if path == f"/api/session/{ROOT}/move":
            if not isinstance(body, dict) or set(body) != {"directory"} or not isinstance(body["directory"], str):
                return 422, {"error": "Expected {directory: string}"}
            # Slow enough that Moving… shows, as a real move boots the folder.
            time.sleep(0.6)
            with self.condition:
                self.moves.append(body["directory"])
                self.gone_folder = None if body["directory"] == approvals.DIRECTORY else body["directory"]
                self.push("session.moved", {"sessionID": ROOT, "projectID": "prj_approval",
                                            "location": {"directory": body["directory"]}})
            return 204, None
        prompt = re.fullmatch(r"/api/session/(" + ROOT + r")/prompt", path)
        wait = re.fullmatch(r"/api/experimental/session/(" + ROOT + r")/wait", path)
        if prompt:
            if not isinstance(body, dict) or not isinstance(body.get("id"), str) or not isinstance(body.get("text"), str):
                return 422, {"error": "Expected a prompt id and text"}
            with self.condition:
                if self.gone_folder:
                    self.prompt_posts.append({"id": body["id"], "outcome": "folder-gone"})
                    return 404, {"_tag": "LocationNotFoundError", "directory": self.gone_folder,
                                 "message": f"Location not found: {self.gone_folder}"}
                if self.send_failures > 0:
                    self.send_failures -= 1
                    self.prompt_posts.append({"id": body["id"], "outcome": "failed"})
                    return self.send_failure_status, {"error": "Fixture send failure"}
                # Like the server, an ID is admitted once: a retry of a prompt
                # that already landed returns the first admission.
                known = any(m["id"] == body["id"] for m in self.sent_messages) or any(i["id"] == body["id"] for i in self.queued_inputs)
                self.prompt_posts.append({"id": body["id"], "outcome": "duplicate" if known else "admitted",
                                          "text": body["text"], "metadata": body.get("metadata") or {},
                                          "fileCount": len(body.get("files") or []),
                                          "files": [f.get("uri") for f in (body.get("files") or []) if isinstance(f, dict) and isinstance(f.get("uri"), str)],
                                          "agents": copy.deepcopy(body.get("agents") or []),
                                          "skills": copy.deepcopy(body.get("skills") or []),
                                          "delivery": body.get("delivery", "steer"), "running": self.running,
                                          # The session's model as the prompt arrives: what an idle
                                          # send or a steer runs on.
                                          "model": copy.deepcopy(self.session_model)})
                if known:
                    return 200, {"data": {"id": body["id"]}}
                # Admitting a prompt makes a staged undo final (V2 `SessionRevert.commit`).
                self.commit_revert()
            was_steering = self.running
            if was_steering:
                # Keep admission slow enough that the UI test can prove its
                # first queued frame comes from local reducer state, not this
                # endpoint or the pending-input poll.
                time.sleep(0.2 if self.checkpoint == "move-background" else self.queue_admission_delay)
            with self.condition:
                if was_steering:
                    scheduled_generation = self.generation
                    self.queued_inputs = [i for i in self.queued_inputs if i["id"] != body["id"]] + [{
                        "id": body["id"],
                        "type": "user",
                        "delivery": body.get("delivery", "steer"),
                        "payload": inbox_payload(body),
                    }]
                    self.prompt_running = True
                    self.push("session.inbox.enqueued", {
                        "sessionID": ROOT, "inboxID": body["id"], "item": {
                            "type": "user", "delivery": body.get("delivery", "steer"), "payload": {"text": body["text"]}},
                    })

                    def promote_queued():
                        with self.condition:
                            if self.checkpoint == "move-background":
                                self.condition.wait_for(lambda: (
                                    (self.background_moved and any(
                                        i["id"] == body["id"] and i.get("delivery") == "steer" for i in self.queued_inputs
                                    ))
                                    or self.generation != scheduled_generation
                                    or body["id"] in self.cancelled_inbox_ids
                                ))
                            else:
                                self.condition.wait_for(lambda: not self.hold_promotion or self.generation != scheduled_generation)
                        time.sleep(0.5 if self.checkpoint == "move-background" else self.queue_promotion_delay)
                        with self.condition:
                            # Like the server, steering messages arrive in the order they were admitted.
                            def first_steer():
                                steering = [i["id"] for i in self.queued_inputs if i.get("type") == "user" and i.get("delivery") == "steer"]
                                return not steering or steering[0] == body["id"] or body["id"] not in steering
                            self.condition.wait_for(lambda: first_steer() or self.generation != scheduled_generation, timeout=5)
                            while self.promotion_interval and time.time() < self.last_promotion_at + self.promotion_interval:
                                self.condition.wait(timeout=self.last_promotion_at + self.promotion_interval - time.time())
                            if self.generation != scheduled_generation or body["id"] in self.cancelled_inbox_ids:
                                return
                            self.last_promotion_at = time.time()
                            self.queued_inputs = [i for i in self.queued_inputs if i["id"] != body["id"]]
                            # A queued message's turn starts on the session's model as it is now.
                            for post in self.prompt_posts:
                                if post["id"] == body["id"] and post["outcome"] == "admitted":
                                    post["deliveredModel"] = copy.deepcopy(self.session_model)
                            self.sent_messages.append(echo(body))
                            self.sent_messages += [assistant(f"msg_queue_tail_{i}", f"Queue tail message {i + 1:03}")
                                                   for i in range(self.queue_tail_count)]
                            self.prompt_running = bool(self.queued_inputs) or self.streaming_replies > 0
                            self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": body["id"]})
                            self.condition.notify_all()
                        if self.checkpoint == "move-background":
                            time.sleep(0.4)
                            text = "The watcher keeps running in the background. Checking the failing snapshot assertion now."
                            with self.condition:
                                if self.generation != scheduled_generation:
                                    return
                                self.sent_messages.append(assistant("msg_lab_move_steer_reply", text))
                                for type_, data in (
                                    ("session.text.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_steer_reply", "ordinal": 0}),
                                    ("session.text.delta", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_steer_reply", "ordinal": 0, "delta": text}),
                                    ("session.text.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_move_steer_reply", "ordinal": 0, "text": text}),
                                ):
                                    self.push(type_, data)

                    threading.Thread(target=promote_queued, daemon=True).start()
                    return 200, {"data": {"id": body["id"]}}

                # Later replies in one checkpoint are their own messages, held
                # in place from the start the way the server orders them.
                number = self.reply_count
                self.reply_count += 1
                reply_id = "msg_lab_streamed_reply" + (f"_{number + 1}" if number else "")
                placeholder = {"id": reply_id, "type": "assistant", "content": []}
                self.streaming_replies += 1
                self.prompt_running = True
                scheduled_generation = self.generation
                scheduled_epoch = self.run_epoch
                self.live_replies.append(placeholder)
                reply_delay = self.reply_delay
                admission = self.idle_admission_delay

                def deliver_idle():
                    self.sent_messages += [echo(body), placeholder]
                    self.push("session.step.started", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "agent": "build",
                        "model": {"providerID": "fixture", "id": "fixture-model"}, "started": int(time.time() * 1000)})
                    self.push("session.text.started", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0})

                self.push("session.execution.started", {"sessionID": ROOT})
                if admission:
                    # Like the server, an idle prompt is admitted to the inbox
                    # first and delivered when the run reaches its first step.
                    self.queued_inputs.append({
                        "id": body["id"], "type": "user", "delivery": body.get("delivery", "steer"),
                        "payload": inbox_payload(body),
                    })
                    self.push("session.inbox.enqueued", {
                        "sessionID": ROOT, "inboxID": body["id"], "item": {
                            "type": "user", "delivery": body.get("delivery", "steer"), "payload": {"text": body["text"]}},
                    })
                else:
                    deliver_idle()

            def finish_reply():
                if admission:
                    time.sleep(admission)
                    with self.condition:
                        if self.generation != scheduled_generation or self.run_epoch != scheduled_epoch:
                            return
                        self.queued_inputs = [i for i in self.queued_inputs if i["id"] != body["id"]]
                        self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": body["id"]})
                        deliver_idle()
                # The wait before the reply streams ends early on Stop.
                with self.condition:
                    self.condition.wait_for(lambda: self.run_epoch != scheduled_epoch or self.generation != scheduled_generation,
                                            timeout=reply_delay)
                    if self.generation != scheduled_generation or self.run_epoch != scheduled_epoch:
                        return
                suffix = f" {number + 1}" if number else ""
                text = "\n\n".join([
                    "## Streamed reply" + suffix,
                    "This answer grows beneath the message while the transcript follows it.",
                    *[f"Reply detail {index}: preserve the transcript viewport while new content arrives." for index in range(1, 15)],
                    "Final streamed message" + suffix,
                ])
                chunks = [text[index:index + 48] for index in range(0, len(text), 48)]
                for chunk in chunks:
                    time.sleep(0.075)
                    with self.condition:
                        if self.generation != scheduled_generation or self.run_epoch != scheduled_epoch:
                            return
                        self.push("session.text.delta", {
                            "sessionID": ROOT, "assistantMessageID": reply_id,
                            "ordinal": 0, "delta": chunk})
                with self.condition:
                    if self.generation != scheduled_generation or self.run_epoch != scheduled_epoch:
                        return
                    self.live_replies = [r for r in self.live_replies if r is not placeholder]
                    self.push("session.text.ended", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "text": text})
                    self.push("session.tool.input.started", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "id": "call_" + reply_id, "name": "fixture"})
                    self.push("session.tool.input.ended", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "id": "call_" + reply_id, "text": "{}"})
                    self.push("session.tool.called", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "id": "call_" + reply_id, "input": {}, "executed": True})
                    self.push("session.tool.success", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "id": "call_" + reply_id,
                        "executed": True, "content": [{"type": "text", "text": "Streaming checkpoint complete."}]})
                    placeholder["content"] = [{"type": "text", "text": text}]
                    self.streaming_replies -= 1
                    self.prompt_running = bool(self.queued_inputs) or self.streaming_replies > 0
                    self.push("session.step.ended", {
                        "sessionID": ROOT, "assistantMessageID": reply_id, "finish": "stop",
                        "cost": 0, "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}})
                    if not self.prompt_running:
                        self.push("session.execution.succeeded", {"sessionID": ROOT})

            threading.Thread(target=finish_reply, daemon=True).start()
            return 200, {"data": {"id": body["id"]}}
        if wait:
            with self.condition:
                # Promotion only delivers the prompt; an SSE-only tool or
                # streamed reply may still own the session's execution.
                if self.condition.wait_for(lambda: not self.running, timeout=30):
                    return 204, None
                return 408, {"error": "The session is still running"}
        other = re.fullmatch(r"/api/session/(ses_lab_other_\w+)/view", path)
        if other and other[1] in self.other_sessions:
            with self.condition:
                record = self.other_sessions[other[1]]
                idle = body.get("idle") if isinstance(body, dict) else None
                if type(idle) is not int or not 0 <= idle <= record["idle"]:
                    return 400, {"error": "Expected an observed idle watermark"}
                record["viewed"] = max(record["viewed"], idle)
                self.push("session.viewed", {"sessionID": other[1], "idle": idle})
                return 204, {}
        match = re.fullmatch(r"/api/session/(" + ROOT + "|" + CHILD + "|" + FORK + r")/view", path)
        if not match:
            return super().reply(method, path, body, query)
        with self.condition:
            idle = body.get("idle") if isinstance(body, dict) else None
            if type(idle) is not int or not 0 <= idle <= 1789440000000 + self.generation:
                return 400, {"error": "Expected an observed idle watermark"}
            identifier = match[1]
            self.viewed[identifier] = max(self.viewed.get(identifier, 0), idle)
            self.view_receipts.append({"sessionID": identifier, "idle": idle})
            self.push("session.viewed", {"sessionID": identifier, "idle": idle})
            return 204, {}

    def set_appearance(self, body):
        """{mode: light|dark}: `xcrun simctl ui <device> appearance` on the simulator given to `serve --device`."""
        if not isinstance(body, dict) or set(body) != {"mode"} or body["mode"] not in ("light", "dark"):
            raise ValueError("Expected {mode: light|dark}")
        if not self.device:
            raise ValueError("Start the lab with serve --device <UDID> to change the simulator appearance")
        try:
            subprocess.run(["xcrun", "simctl", "ui", self.device, "appearance", body["mode"]], check=True, timeout=15,
                           capture_output=True)
        except (OSError, subprocess.SubprocessError) as error:
            raise ValueError(f"Couldn’t set the simulator appearance: {error}")
        with self.condition:
            self.appearance = body["mode"]
        return {"appearance": body["mode"]}

    def set_header_style(self, body):
        """A SessionHeaderStyle as JSON: stored for the app to read, then announced to it."""
        number = lambda v, low=0: type(v) in (int, float) and low <= v <= 400
        def appearance(a):
            return isinstance(a, dict) and set(a) == {"opacity", "fadeStart", "fadeEnd", "curve", "blur", "fadeIn"} \
                and number(a["fadeStart"], -400) and number(a["fadeEnd"], -400) and number(a["opacity"]) and number(a["fadeIn"]) \
                and a["opacity"] <= 1 and a["curve"] in ("linear", "smoothstep") and a["blur"] in (None, "ultraThin", "thin", "regular")
        if not isinstance(body, dict) or set(body) != {"pocketExtension", "hairline", "light", "dark"} \
                or not (body["pocketExtension"] is None or number(body["pocketExtension"])) \
                or type(body["hairline"]) is not bool or not appearance(body["light"]) or not appearance(body["dark"]):
            raise ValueError("Expected {pocketExtension, hairline, light, dark} with each appearance's "
                             "{opacity, fadeStart, fadeEnd, curve, blur, fadeIn}")
        with self.condition:
            self.header_style = copy.deepcopy(body)
        if self.device:
            self.post_device("ai.opencode.lab.header-style")
        return {"headerStyle": body, "posted": bool(self.device)}

    def set_context(self, body):
        """{percent: 0...120 | null, cost?: number}: usage on the newest reply, announced like a step ending."""
        if not isinstance(body, dict) or set(body) - {"percent", "cost"} or "percent" not in body:
            raise ValueError("Expected {percent: 0...120 | null, cost?: number}")
        percent, cost = body["percent"], body.get("cost")
        if percent is not None and (type(percent) is not int or not 0 <= percent <= 120):
            raise ValueError("percent must be 0...120 or null")
        if cost is not None and (type(cost) not in (int, float) or cost < 0):
            raise ValueError("cost must be a non-negative number")
        with self.condition:
            self.context_tokens = None if percent is None else CONTEXT_WINDOW * percent // 100
            self.cost = cost
            last = next((m for m in reversed(self.messages()) if m.get("type") == "assistant"), None)
            if last is not None:
                tokens = last.get("tokens") or {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}
                self.push("session.step.ended", {"sessionID": ROOT, "assistantMessageID": last["id"], "finish": "stop",
                                                 "cost": cost or 0, "tokens": tokens})
                if cost is not None:
                    self.push("session.execution.succeeded", {"sessionID": ROOT})
            return {"contextTokens": self.context_tokens, "cost": self.cost, "messageID": last and last["id"]}

    def start_window_stream(self, duration_ms=5000, interval_ms=100):
        if self.checkpoint != "long":
            raise ValueError("window-stream requires the long checkpoint")
        if not 100 <= interval_ms <= 1000 or not interval_ms <= duration_ms <= 30000:
            raise ValueError("Expected 100...1000ms intervals and a bounded duration")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("window-stream is already active")
            scheduled_generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
            self.window_stream_suffix = ""
            self.push("session.execution.started", {"sessionID": ROOT})

        def append_text():
            steps = max(1, duration_ms // interval_ms)
            for index in range(1, steps + 1):
                time.sleep(interval_ms / 1000)
                delta = f"\n\nWindow stream update {index:03d}: the tail keeps growing while history stays anchored."
                with self.condition:
                    if self.generation != scheduled_generation or not self.window_stream_active:
                        return
                    self.window_stream_suffix += delta
                    self.window_stream_revision = index
                    self.push("session.text.delta", {
                        "sessionID": ROOT, "assistantMessageID": "msg_lab_reply_12", "ordinal": 0, "delta": delta,
                    })
            with self.condition:
                if self.generation != scheduled_generation:
                    return
                self.window_stream_active = False
                self.push("session.text.ended", {
                    "sessionID": ROOT, "assistantMessageID": "msg_lab_reply_12", "ordinal": 0,
                    "text": self.messages()[-1]["content"][0]["text"],
                })
                self.push("session.execution.succeeded", {"sessionID": ROOT})

        threading.Thread(target=append_text, daemon=True).start()
        return self.snapshot()

    def start_table_stream(self, interval_ms=1200, wide=False, replay_text=None):
        """Project a growing Markdown table through SSE before REST stores it."""
        if self.checkpoint not in ("long", "link-icons") or not 100 <= interval_ms <= 2000:
            raise ValueError("table-stream requires long or link-icons and a 100...2000ms interval")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
            self.push("session.execution.started", {"sessionID": ROOT})
            self.push("session.text.started", {
                "sessionID": ROOT, "assistantMessageID": "msg_lab_streamed_table", "ordinal": 0,
            })

        def append_table():
            text = ""
            if replay_text is not None:
                chunks = [replay_text[i:i + 80] for i in range(0, len(replay_text), 80)]
            elif wide:
                header = "| Area | Current state | Risk | Next action |\n"
                rows = [
                    ("Alpha", "Streaming markdown reaches the transcript through live SSE deltas", "Medium", "Keep the newest wrapped row visible"),
                    ("Beta", "Long cells wrap inside a horizontally scrollable native table", "High", "Measure the cell after every structural update"),
                    ("Gamma", "The durable REST snapshot arrives only after text.ended", "Low", "Do not wait for settlement before showing rows"),
                    ("Delta", "A final row lands while the response is still running", "Medium", "Show the latest row above the composer"),
                ]
                chunks = ["## Wide streaming table\n\n", header, "|---|---|---|---|\n"]
                for area, state, risk, action in rows:
                    row = f"| {area} | {state} | {risk} | {action} |\n"
                    midpoint = len(row) // 2
                    chunks += [row[:midpoint], row[midpoint:]]
                chunks.append("\nAfter the wide table.")
            else:
                chunks = [
                    "## Fruit report\n\n", "| Fruit | Color |\n", "|---|---|\n",
                    "| Apple | Red |\n", "| Pear | Gre", "en |\n",
                    "| Plum | Purple |\n", "\nAfter the table.",
                ]
            for index, delta in enumerate(chunks, 1):
                time.sleep(interval_ms / 1000)
                with self.condition:
                    if self.generation != generation or not self.window_stream_active:
                        return
                    text += delta
                    self.window_stream_revision = index
                    self.push("session.text.delta", {
                        "sessionID": ROOT, "assistantMessageID": "msg_lab_streamed_table", "ordinal": 0, "delta": delta,
                    })
            with self.condition:
                if self.generation != generation:
                    return
                self.sent_messages.append(assistant("msg_lab_streamed_table", text))
                self.window_stream_active = False
                for type_, data in (
                    ("session.text.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_streamed_table", "ordinal": 0, "text": text}),
                    ("session.step.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_streamed_table", "finish": "stop"}),
                    ("session.execution.succeeded", {"sessionID": ROOT}),
                ):
                    self.push(type_, data)

        threading.Thread(target=append_table, daemon=True).start()
        return self.snapshot()

    def start_live_tool(self, duration_ms=7000, with_image=False, settle_sibling=False):
        """A live-only tool that REST cannot project until its durable end.
        A mid-run queued send forces a page read across that gap."""
        if self.checkpoint != "long" or not 1000 <= duration_ms <= 15000:
            raise ValueError("live-tool requires long and a 1000...15000ms duration")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            for type_, data in [
                ("session.execution.started", {"sessionID": ROOT}),
                ("session.step.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool"}),
            ] + ([("session.text.delta", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "ordinal": 0, "delta": "Checking the live tool"})] if settle_sibling else []) + [
                ("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "id": "call_lab_live", "name": "read" if with_image else "shell"}),
            ]:
                self.push(type_, data)

        def finish():
            if settle_sibling:
                time.sleep(1)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.sent_messages.append({"id": "msg_lab_live_tool", "type": "assistant", "content": [{"type": "text", "text": "Checking the live tool"}]})
                    self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "ordinal": 0, "text": "Checking the live tool"})
                time.sleep(1)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.push("session.tool.progress", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "id": "call_lab_live", "metadata": {}})
                # Replay the handshake through the real SSE decoder/Home path
                # while REST still cannot return the unfinished tool.
                time.sleep(1)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.push("server.connected", {})
                time.sleep(1)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.push("session.tool.progress", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "id": "call_lab_live", "metadata": {}})
            time.sleep(duration_ms / 1000)
            with self.condition:
                if self.generation != generation:
                    return
                content = [{"type": "text", "text": "Image read successfully" if with_image else "live"}]
                if with_image:
                    content.append({"type": "file", "mime": "image/png", "name": "live-preview.png", "uri": LAB_IMAGE_URIS[0]})
                self.sent_messages = [message for message in self.sent_messages if message["id"] != "msg_lab_live_tool"]
                self.sent_messages.append({"id": "msg_lab_live_tool", "type": "assistant", "content": ([{"type": "text", "text": "Checking the live tool"}] if settle_sibling else []) + [{
                    "type": "tool", "id": "call_lab_live", "name": "read" if with_image else "shell",
                    "state": {"status": "completed", "input": {"path": "live-preview.png"} if with_image else {"command": "echo live"},
                              "content": content},
                }]})
                self.window_stream_active = False
                for type_, data in [
                    ("session.tool.success", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool",
                                              "id": "call_lab_live", "content": content}),
                    ("session.step.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_live_tool", "finish": "stop"}),
                    ("session.execution.succeeded", {"sessionID": ROOT}),
                ]:
                    self.push(type_, data)

        threading.Thread(target=finish, daemon=True).start()
        return self.snapshot()

    def start_tool_burst(self, count=6, interval_ms=900):
        """One assistant message gains tools one at a time over SSE, so the
        collapsed "Used N Shell" count changes in place (1, 2, 3, ...)."""
        if self.checkpoint != "long" or not 2 <= count <= 20 or not 200 <= interval_ms <= 3000:
            raise ValueError("tool-burst requires long, 2...20 tools and a 200...3000ms interval")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            for type_, data in [
                ("session.execution.started", {"sessionID": ROOT}),
                ("session.step.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_tool_burst"}),
            ]:
                self.push(type_, data)

        def run():
            parts = []
            for index in range(1, count + 1):
                time.sleep(interval_ms / 1000)
                with self.condition:
                    if self.generation != generation:
                        return
                    call = f"call_lab_burst_{index}"
                    content = [{"type": "text", "text": f"step {index}"}]
                    parts.append({"type": "tool", "id": call, "name": "shell", "state": {
                        "status": "completed", "input": {"command": f"echo step {index}"}, "content": content}})
                    self.window_stream_revision = index
                    for type_, data in [
                        ("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": "msg_lab_tool_burst", "id": call, "name": "shell"}),
                        ("session.tool.success", {"sessionID": ROOT, "assistantMessageID": "msg_lab_tool_burst", "id": call, "content": content}),
                    ]:
                        self.push(type_, data)
            with self.condition:
                if self.generation != generation:
                    return
                self.sent_messages.append({"id": "msg_lab_tool_burst", "type": "assistant", "content": parts})
                self.window_stream_active = False
                for type_, data in [
                    ("session.step.ended", {"sessionID": ROOT, "assistantMessageID": "msg_lab_tool_burst", "finish": "stop"}),
                    ("session.execution.succeeded", {"sessionID": ROOT}),
                ]:
                    self.push(type_, data)

        threading.Thread(target=run, daemon=True).start()
        return self.snapshot()

    def start_delegations(self, count=4, interval_ms=900):
        """Voice delegations in quick succession while the reader follows: each
        request is steered in from elsewhere (pending, then delivered) and
        answered with variable-height content (code, a table, an image, tool
        groups); the next request arrives while the previous answer streams."""
        if self.checkpoint != "long" or not 1 <= count <= 12 or not 200 <= interval_ms <= 3000:
            raise ValueError("delegations requires long, 1...12 requests and a 200...3000ms interval")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
            self.push("session.execution.started", {"sessionID": ROOT})
        requests = [
            "Check why the upload test keeps failing on CI.",
            "Show me the retry helper.",
            "Compare the two upload paths.",
            "Read the failing screenshot.",
            "Summarize what changed.",
        ]
        answers = [
            "The upload test fails when the fixture server answers before the file is flushed.",
            "Here is the retry helper:\n\n```swift\nfunc retry<T>(_ attempts: Int, _ body: () async throws -> T) async rethrows -> T {\n  for _ in 1..<attempts {\n    if let value = try? await body() { return value }\n  }\n  return try await body()\n}\n```",
            "| Path | Streams | Retries |\n|---|---|---|\n| Direct | Yes | No |\n| Staged | No | Yes |\n| Resumable | Yes | Yes |",
            "The screenshot shows the composer covering the progress row.",
            "Two files changed, and the flaky wait is gone.\n\n- Upload waits for the flush.\n- Retries back off.",
        ]

        def delegation(text, first):
            # Only a call's first delegation into a session carries the long header.
            header = ("Voice delegation. Instruction is the user's own spoken words since the previous delegation."
                      if first else "Voice delegation (continued). Same fields as before.")
            return (header + "\n{\n"
                    f'  "instruction" : "{text.lower()}",\n  "transcript_delta" : [\n    "user: {text.lower()}"\n  ],\n'
                    f'  "voice" : "{text}"\n}}')

        def run():
            interval = interval_ms / 1000
            for index in range(count):
                user_id, reply_id = f"msg_lab_delegation_{index}", f"msg_lab_delegation_reply_{index}"
                body = {"id": user_id, "text": delegation(requests[index % len(requests)], index == 0)}
                reply = {"id": reply_id, "type": "assistant", "content": []}
                with self.condition:
                    if self.generation != generation:
                        return
                    self.queued_inputs.append({"id": user_id, "type": "user", "delivery": "steer", "payload": {"text": body["text"]}})
                    self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": user_id, "item": {
                        "type": "user", "delivery": "steer", "payload": {"text": body["text"]}}})
                time.sleep(interval * 0.4)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.queued_inputs = [i for i in self.queued_inputs if i["id"] != user_id]
                    self.sent_messages += [echo(body), reply]
                    self.window_stream_revision += 1
                    self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": user_id})
                    self.push("session.step.started", {"sessionID": ROOT, "assistantMessageID": reply_id})
                time.sleep(interval * 0.2)
                parts = []
                if index % 2 == 0 or index % 4 == 3:
                    image = index % 4 == 3
                    call = f"call_lab_delegation_{index}"
                    name = "read" if image else "shell"
                    content = [{"type": "text", "text": "Image read successfully" if image else "ok"}]
                    if image:
                        content.append({"type": "file", "mime": "image/png", "name": "failure.png", "uri": LAB_IMAGE_URIS[index % len(LAB_IMAGE_URIS)]})
                    with self.condition:
                        if self.generation != generation:
                            return
                        self.push("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": reply_id, "id": call, "name": name})
                    time.sleep(interval * 0.2)
                    parts.append({"type": "tool", "id": call, "name": name, "state": {
                        "status": "completed", "input": {"path": "failure.png"} if image else {"command": "swift test --filter Upload"},
                        "content": content}})
                    with self.condition:
                        if self.generation != generation:
                            return
                        self.push("session.tool.success", {"sessionID": ROOT, "assistantMessageID": reply_id, "id": call, "content": content})
                text = answers[index % len(answers)]
                with self.condition:
                    self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0})
                for start in range(0, len(text), 32):
                    time.sleep(0.04)
                    with self.condition:
                        if self.generation != generation:
                            return
                        self.push("session.text.delta", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "delta": text[start:start + 32]})
                with self.condition:
                    if self.generation != generation:
                        return
                    parts.append({"type": "text", "text": text})
                    reply["content"] = parts
                    self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "text": text})
                    self.push("session.step.ended", {"sessionID": ROOT, "assistantMessageID": reply_id, "finish": "stop"})
            with self.condition:
                # Like the server, the run doesn't finish while a steering
                # message waits in the inbox: it's delivered into the run first.
                self.condition.wait_for(lambda: self.generation != generation or not any(
                    i.get("delivery") == "steer" for i in self.queued_inputs), timeout=30)
                if self.generation != generation:
                    return
                self.window_stream_active = False
                self.push("session.execution.succeeded", {"sessionID": ROOT})

        threading.Thread(target=run, daemon=True).start()
        return self.snapshot()

    def start_outside_send(self, page_delay_ms, think_ms=5000):
        """A message sent into the idle session from outside its composer, as the
        voice agent sends one. Like the server, it admits, delivers and starts the
        run at once (`session.inbox.enqueued` carrying the message, `.delivered`,
        `session.execution.started`), so the inbox is already empty when the app
        asks; only the newest-page read has it, and that read is held
        `pageDelayMs`, as on a session heavy with screenshots. The reply streams
        after `thinkMs`; `windowStreamActive` is true until the run ends."""
        if self.checkpoint != "long" or not 0 <= page_delay_ms <= 8000 or not 0 <= think_ms <= 15000:
            raise ValueError("outside-send requires long, pageDelayMs 0...8000 and thinkMs 0...15000")
        user_id, reply_id = "msg_lab_outside_send", "msg_lab_outside_send_reply"
        text = ("Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n"
                '  "instruction" : "check why the upload test keeps failing on ci",\n'
                '  "transcript_delta" : [\n    "user: check why the upload test keeps failing on ci"\n  ],\n'
                '  "voice" : "Check why the upload test keeps failing on CI."\n}')
        answer = "The upload test fails when the fixture server answers before the file is flushed. Waiting for the flush fixes it."
        reply = {"id": reply_id, "type": "assistant", "content": []}
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
            self.page_response_delay = page_delay_ms / 1000
            item = {"type": "user", "delivery": "steer", "payload": {"text": text}}
            self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": user_id, "item": item})
            self.sent_messages += [echo({"id": user_id, "text": text}), reply]
            self.window_stream_revision += 1
            self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": user_id})
            self.push("session.execution.started", {"sessionID": ROOT})
            self.push("session.step.started", {"sessionID": ROOT, "assistantMessageID": reply_id})

        def run():
            time.sleep(think_ms / 1000)
            with self.condition:
                if self.generation != generation:
                    return
                self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0})
            for start in range(0, len(answer), 24):
                time.sleep(0.05)
                with self.condition:
                    if self.generation != generation:
                        return
                    self.push("session.text.delta", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "delta": answer[start:start + 24]})
            with self.condition:
                if self.generation != generation:
                    return
                reply["content"] = [{"type": "text", "text": answer}]
                self.window_stream_revision += 1
                self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "text": answer})
                self.push("session.step.ended", {"sessionID": ROOT, "assistantMessageID": reply_id, "finish": "stop"})
                self.window_stream_active = False
                self.push("session.execution.succeeded", {"sessionID": ROOT})

        threading.Thread(target=run, daemon=True).start()
        return self.snapshot()

    def catch_up(self, count=None, shape=None):
        """Appends rows without any events, as if they arrived while the app
        was away; the app sees them on its next refresh. `count` rows of mixed
        sizes, or a `shape` of the New divider's cases: one reply (`reply`),
        three short messages (`short`), a reply taller than the screen
        (`long`), one shorter than the screen but not with the keyboard up
        (`medium`), ten replies of one run, thirty rows (`many`), forty rows
        over ten turns the reader sent from another client (`turns`), 34
        short replies, more than the first page holds (`deep`), or a
        long message of the reader's and one tool call under Working with a
        subagent busy (`working-tool`)."""
        if shape is not None:
            return self.catch_up_shape(shape)
        if self.checkpoint not in ("long", "empty") or type(count) is not int or not 1 <= count <= 100:
            raise ValueError("catch-up requires long or empty and a count of 1...100")
        with self.condition:
            start = len(self.sent_messages)
            for index in range(start, start + count):
                if index % 2 == 0:
                    self.sent_messages.append({"id": f"msg_lab_catch_up_{index:03}", "type": "user",
                                               "text": f"Catch-up question {index:03}"})
                else:
                    paragraphs = 1 + index % 4
                    text = "\n\n".join(f"Catch-up answer {index:03}, part {part + 1}: the transcript lands on the new end."
                                        for part in range(paragraphs))
                    self.sent_messages.append(assistant(f"msg_lab_catch_up_{index:03}", text))
            return {"added": count, "last": self.sent_messages[-1]["id"]}

    def catch_up_shape(self, shape):
        shapes = ("reply", "short", "long", "medium", "many", "turns", "deep", "bottom-loading", "working-tool")
        if self.checkpoint != "long" or shape not in shapes:
            raise ValueError("catch-up shape requires long and one of " + ", ".join(shapes))
        if shape == "bottom-loading":
            with self.condition:
                was = self.running
                self.pg_working = True
                self.bottom_loading_stage = "await_session"
                self.bottom_loading_active = False
                self.pg_execution_changed(was)
                self.emit("form.replied")
                return {"added": 2, "last": "msg_lab_reply_11"}

        def tool_part(call, command, output):
            return {"type": "tool", "id": call, "name": "shell", "state": {
                "status": "completed", "input": {"command": command, "description": command},
                "content": [{"type": "text", "text": output}]}}

        def reply(identifier, text, command=None):
            content = [tool_part(f"call_{identifier}", command, "ok")] if command else []
            content.append({"type": "text", "text": text})
            return {"id": identifier, "type": "assistant", "content": content}

        long_text = "\n\n".join([
            "### What was wrong",
            "The app and the share extension both created their upload session with the same identifier. "
            "The system treats that as one background session, so every upload from the app queued behind "
            "whatever the extension still had in flight. Backgrounding the app let the system drain that queue, "
            "which is why they all finished at once.",
            "### What changed",
            "- The app now uses its own foreground session.\n- The extension keeps background mode under its own identifier.\n"
            "- A failed upload resets the progress ring and shows Retry.",
            "```swift\nlet configuration = URLSessionConfiguration.default\nconfiguration.httpMaximumConnectionsPerHost = 3\n"
            "session = URLSession(configuration: configuration)\n```",
            "### Tests",
            "The upload tests passed 20 runs in a row on the simulator. The flaky one, three uploads finishing in order, "
            "was the same bug: it timed out whenever the extension's test ran first.",
            "I left the thumbnail cache alone. It already keys its entries by the file's content, so the new session "
            "doesn't change what it stores or when it evicts.",
            "Nothing else needs attention before the next build.",
        ])
        with self.condition:
            base = len(self.sent_messages)
            def mid(index):
                return f"msg_lab_return_{base + index:03}"
            if shape == "working-tool":
                # The reader's long message from another client, then one tool
                # call under Working with a subagent busy: everything new fits.
                lines = [f"Line {n}: the New divider should only show when what's new is off the page." for n in range(1, 19)]
                was = self.running
                self.pg_working = True
                added = [{"id": mid(0), "type": "user", "text": "\n".join(lines)},
                         {"id": mid(1), "type": "assistant", "content": [
                             tool_part(f"call_{mid(1)}", "git status --short", "M OpenCode/Transcript/NewMessagesMark.swift")]}]
                self.sent_messages.extend(added)
                self.pg_execution_changed(was)
                return {"added": len(added), "last": self.sent_messages[-1]["id"]}
            if shape == "reply":
                added = [reply(mid(0), "Both targets used the same background session, so the app's uploads waited "
                                       "behind the extension's. The app now has its own session.", "swift test --filter Upload")]
            elif shape == "short":
                added = [reply(mid(0), "Found it: the two targets shared one session. Fixed."),
                         {"id": mid(1), "type": "user", "text": "Run the upload tests too."},
                         reply(mid(2), "All 48 upload tests pass.")]
            elif shape == "long":
                # Well past the screen plus the divider's overflow allowance
                # (transcript.reveal.newOverflow): a reply only a few lines
                # taller reads from the end with no divider.
                follow_up = "\n\n".join([
                    "### Follow-ups",
                    "- Watch the first TestFlight build for uploads that stall after the app returns from the background.\n"
                    "- Check that a share started while the app uploads still lands in the extension's own queue.\n"
                    "- Retire the old shared identifier once every installed build has moved off it.",
                    "The background session's old identifier stays registered on devices that still run an older build, "
                    "so for one release the extension also drains anything left under it. After that the cleanup can go.",
                ])
                added = [reply(mid(0), long_text + "\n\n" + follow_up, "swift test --filter Upload")]
            elif shape == "deep":
                # More replies than the first page holds (30): the window
                # opens inside what's new, and the divider moves up once the
                # earlier page comes in.
                added = [reply(mid(n), f"Step {n + 1} of 34: the upload queue drains in order.") for n in range(34)]
            elif shape == "medium":
                # Shorter than the screen, taller than it with the keyboard up.
                medium = "\n\n".join(block for block in long_text.split("\n\n") if not block.startswith("```"))
                added = [reply(mid(0), medium.rsplit("\n\n", 1)[0], "swift test --filter Upload")]
            else:
                steps = ["Gave the app its own foreground session.", "Upload tests pass.",
                         "The progress ring now resets after a failure.", "Built and installed on the simulator.",
                         "Retry now keeps the file's original name.", "The share extension's tests pass.",
                         "Raised the queue's limit to three connections.", "Three photos upload in 2.1 s, down from 9.8 s.",
                         "Removed the workaround that paused the queue on launch.", "Everything passes. Ready for review."]
                added = []
                for turn, text in enumerate(steps):
                    if shape == "turns":
                        added.append({"id": mid(2 * turn), "type": "user", "text": f"Next step {turn + 1}, please."})
                    added.append(reply(mid(2 * turn + 1), text, f"make step-{turn + 1}"))
            self.sent_messages.extend(added)
            return {"added": len(added), "last": self.sent_messages[-1]["id"]}

    def handle_bottom_loading_get(self, path, query):
        with self.condition:
            stage = self.bottom_loading_stage
            if stage is None:
                return None
            if path == f"/api/session/{ROOT}/message" and query.get("limit") in (["8"], ["40"], ["80"]):
                return 0.0
            if stage == "await_session" and path == f"/api/session/{ROOT}":
                self.bottom_loading_stage = "opening_session"
                should_wait_session = True
            else:
                should_wait_session = False
        if should_wait_session:
            time.sleep(0.55)
            with self.condition:
                self.bottom_loading_stage = "await_messages"
                self.api_latency_ms = 0
            return 0.0
        with self.condition:
            if (
                self.bottom_loading_stage == "await_messages"
                and path == f"/api/session/{ROOT}/message"
                and query.get("limit") == ["30"]
            ):
                self.bottom_loading_stage = None
                self.bottom_loading_active = True
                self.api_latency_ms = 0
                tall_delta = (
                    "\n\n"
                    + "\n\n".join(
                        [f"Paragraph {p}: {PROSE}" for p in range(1, 12)] + [PROSE]
                    )
                    + "\n\n- Keep earlier messages readable.\n- Leave the composer accessible."
                )
                self.push("session.text.delta", {
                    "sessionID": ROOT,
                    "assistantMessageID": "msg_lab_reply_10",
                    "ordinal": 0,
                    "delta": tall_delta,
                })
                self.push("session.text.ended", {
                    "sessionID": ROOT,
                    "assistantMessageID": "msg_lab_reply_10",
                    "ordinal": 0,
                    "text": "",
                })
                self.emit("form.replied")
                return 0.06
            return None

    def start_arrivals(self, interval_ms=700):
        """Rows arrive at the bottom of an open, following transcript: a user
        message sent from elsewhere, the Working line, a "Used N Shell" group
        that grows in place, then a streamed reply."""
        if self.checkpoint not in ("long", "subagent") or not 300 <= interval_ms <= 3000:
            raise ValueError("arrivals requires long or subagent and a 300...3000ms interval")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
        message = "msg_lab_arrival_reply"
        user = {"id": "msg_lab_arrival_user", "text": "Can you also check the release notes?"}
        text = "\n\n".join([
            "The release notes are up to date.",
            "Both shell checks passed, and the changelog lists every user-facing change in this build.",
            "Nothing else needs attention before the next upload.",
        ])

        def run():
            def step(events, wait=interval_ms / 1000):
                time.sleep(wait)
                with self.condition:
                    if self.generation != generation:
                        return False
                    self.window_stream_revision += 1
                    for type_, data in events():
                        self.push(type_, data)
                return True

            def deliver():
                self.sent_messages.append(echo(user))
                return [("session.inbox.delivered", {"sessionID": ROOT, "inboxID": user["id"]}),
                        ("session.execution.started", {"sessionID": ROOT})]

            parts = []

            def tool_finished(index):
                content = [{"type": "text", "text": f"check {index} passed"}]
                parts.append({"type": "tool", "id": f"call_lab_arrival_{index}", "name": "shell", "state": {
                    "status": "completed", "input": {"command": f"./scripts/check-release {index}"}, "content": content}})
                return [("session.tool.success", {"sessionID": ROOT, "assistantMessageID": message, "id": f"call_lab_arrival_{index}", "content": content})]

            plan = [
                deliver,
                lambda: [("session.step.started", {"sessionID": ROOT, "assistantMessageID": message}),
                         ("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": message, "id": "call_lab_arrival_1", "name": "shell"})],
                lambda: tool_finished(1),
                lambda: [("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": message, "id": "call_lab_arrival_2", "name": "shell"})],
                lambda: tool_finished(2),
                lambda: [("session.text.started", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0})],
            ]
            for events in plan:
                if not step(events):
                    return
            for index in range(0, len(text), 24):
                chunk = text[index:index + 24]
                if not step(lambda: [("session.text.delta", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0, "delta": chunk})], 0.06):
                    return
            with self.condition:
                if self.generation != generation:
                    return
                parts.append({"type": "text", "text": text})
                self.sent_messages.append({"id": message, "type": "assistant", "content": parts})
                self.window_stream_active = False
                for type_, data in [
                    ("session.text.ended", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0, "text": text}),
                    ("session.step.ended", {"sessionID": ROOT, "assistantMessageID": message, "finish": "stop"}),
                    ("session.execution.succeeded", {"sessionID": ROOT}),
                ]:
                    self.push(type_, data)

        threading.Thread(target=run, daemon=True).start()
        return self.snapshot()

    def image_reply(self, partial=False, extend=False, count=None):
        """A reply naming images whose shapes the phone hasn't seen joins the
        end (`partial`: its paragraph has named one so far), or the last
        partial one names its second image (`extend`)."""
        if self.checkpoint not in ("images", "images-bento"):
            raise ValueError("image-reply requires images or images-bento")
        with self.condition:
            if extend:
                message = self.sent_messages[-1] if self.sent_messages else None
                n = getattr(self, "image_reply_partial", None)
                if not message or n is None:
                    raise ValueError("extend needs a partial image reply")
                message["content"][0]["text"] = IMAGE_REPLY_EXTENDED.format(n=n)
                self.image_reply_partial = None
            elif count is not None:
                n = len(self.sent_messages) + 1
                text = BENTO_REPLY.format(lead=f"Round {n}: {count} renders from this pass,", names=bento_names(count, f"feedback/round{n}"))
                message = assistant(f"msg_lab_image_reply_{n:03}", text)
                self.sent_messages.append(message)
                self.image_reply_partial = None
            else:
                n = len(self.sent_messages) + 1
                message = assistant(f"msg_lab_image_reply_{n:03}", (IMAGE_REPLY_PARTIAL if partial else IMAGE_REPLY).format(n=n))
                self.sent_messages.append(message)
                self.image_reply_partial = n if partial else None
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": message["id"]})
        return {"id": message["id"]}

    def tall_arrival(self):
        """One reply taller than the screen joins the end in a single update."""
        if self.checkpoint != "long":
            raise ValueError("tall-arrival requires long")
        with self.condition:
            text = "\n\n".join(f"Tall arrival paragraph {i}: one update brings more than a screen of text at once."
                                for i in range(1, 25)) + "\n\nThe tall arrival ends here."
            message = assistant(f"msg_lab_tall_{len(self.sent_messages):03}", text)
            self.sent_messages.append(message)
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": message["id"]})
        return {"id": message["id"]}

    def browsing_update(self, target=4, step=1):
        """Rewrites `msg_lab_reply_{target}` (above the browsing anchor) and
        appends a new reply at the tail, pushing content.updated so the open
        session reconciles both."""
        if self.checkpoint != "long" or not 1 <= target <= 12 or not 1 <= step <= 4:
            raise ValueError("browsing-update requires long, target 1...12 and step 1...4")
        block = (
            f"\n\n```swift\nfunc holdReadingAnchor{step}(in collectionView: UICollectionView, minY: CGFloat) -> CGFloat {{\n"
            f"  let screenY = minY - collectionView.contentOffset.y\n"
            f"  return screenY\n"
            f"}}\n```\n\n"
            f"Update {step} expanded reply {target} above the viewport while new messages arrived below."
        )
        with self.condition:
            self.browsing_reply_rewrites[target] = self.browsing_reply_rewrites.get(target, "") + block
            tail_id = f"msg_lab_browsing_tail_{step:02d}"
            self.sent_messages.append(assistant(tail_id, f"New tail message {step} arrived while browsing."))
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": f"msg_lab_reply_{target}"})
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": tail_id})
            return {"target": f"msg_lab_reply_{target}", "tail": tail_id, "step": step}

    def start_turn(self, interval_ms=800):
        """One realistic turn arrives at a following reader, a row at a time:
        a user message from elsewhere with Working, a "Used N Shell" group
        growing from 1 to 2, a streamed paragraph, a read tool whose image
        collage loads, a shell notice that folds into the group, a second
        streamed paragraph, and the reply's end as the run finishes."""
        if self.checkpoint != "long" or not 300 <= interval_ms <= 3000:
            raise ValueError("turn requires long and a 300...3000ms interval")
        with self.condition:
            if self.window_stream_active:
                raise ValueError("a stream is already active")
            generation = self.generation
            self.window_stream_active = True
            self.window_stream_revision = 0
        first, second = "msg_lab_turn_tools", "msg_lab_turn_image"
        user = {"id": "msg_lab_turn_user", "text": "Check the release build once more."}
        notice = {"id": "msg_lab_turn_notice", "type": "synthetic", "delivery": "steer",
                  "payload": {"text": "<shell>raw model-facing data</shell>", "description": "swift build",
                              "metadata": {"source": "shell", "state": "completed"}}}
        paragraphs = [
            "Both release checks passed, and the build is signed for TestFlight.",
            "The screenshot matches the layout from yesterday's review, so nothing else needs attention.",
        ]

        def run():
            def step(events, wait=interval_ms / 1000):
                time.sleep(wait)
                with self.condition:
                    if self.generation != generation:
                        return False
                    self.window_stream_revision += 1
                    for type_, data in events():
                        self.push(type_, data)
                return True

            def stream(message, text):
                if not step(lambda: [("session.text.started", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0})]):
                    return False
                for index in range(0, len(text), 18):
                    chunk = text[index:index + 18]
                    if not step(lambda: [("session.text.delta", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0, "delta": chunk})], 0.08):
                        return False
                return step(lambda: [("session.text.ended", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": 0, "text": text})], 0.1)

            first_parts, second_parts = [], []

            def deliver():
                self.sent_messages.append(echo(user))
                return [("session.inbox.delivered", {"sessionID": ROOT, "inboxID": user["id"]}),
                        ("session.execution.started", {"sessionID": ROOT})]

            def shell_finished(index):
                content = [{"type": "text", "text": f"check {index} passed"}]
                first_parts.append({"type": "tool", "id": f"call_lab_turn_{index}", "name": "shell", "state": {
                    "status": "completed", "input": {"command": f"./scripts/check-release {index}"}, "content": content}})
                return [("session.tool.success", {"sessionID": ROOT, "assistantMessageID": first, "id": f"call_lab_turn_{index}", "content": content})]

            def first_ended():
                self.sent_messages.append({"id": first, "type": "assistant", "content": first_parts + [{"type": "text", "text": paragraphs[0]}]})
                return [("session.step.ended", {"sessionID": ROOT, "assistantMessageID": first, "finish": "tool-calls"}),
                        ("session.step.started", {"sessionID": ROOT, "assistantMessageID": second}),
                        ("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": second, "id": "call_lab_turn_read", "name": "read"})]

            def image_read():
                content = [{"type": "text", "text": "Image read successfully"},
                           {"type": "file", "mime": "image/png", "name": "release.png", "uri": LAB_IMAGE_URIS[1]}]
                second_parts.append({"type": "tool", "id": "call_lab_turn_read", "name": "read", "state": {
                    "status": "completed", "input": {"path": "release.png"}, "content": content}})
                return [("session.tool.success", {"sessionID": ROOT, "assistantMessageID": second, "id": "call_lab_turn_read", "content": content})]

            def notice_enqueued():
                self.queued_inputs.append(copy.deepcopy(notice))
                return [("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": notice["id"], "item": {
                    key: value for key, value in notice.items() if key != "id"}})]

            def notice_delivered():
                self.queued_inputs = [item for item in self.queued_inputs if item["id"] != notice["id"]]
                self.sent_messages.append({"id": notice["id"], "type": "synthetic", **notice["payload"]})
                return [("session.inbox.delivered", {"sessionID": ROOT, "inboxID": notice["id"]})]

            plan = [
                deliver,
                lambda: [("session.step.started", {"sessionID": ROOT, "assistantMessageID": first}),
                         ("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": first, "id": "call_lab_turn_1", "name": "shell"})],
                lambda: shell_finished(1),
                lambda: [("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": first, "id": "call_lab_turn_2", "name": "shell"})],
                lambda: shell_finished(2),
            ]
            for events in plan:
                if not step(events):
                    return
            if not stream(first, paragraphs[0]):
                return
            for events in (first_ended, image_read, notice_enqueued, notice_delivered):
                if not step(events):
                    return
            if not stream(second, paragraphs[1]):
                return
            with self.condition:
                if self.generation != generation:
                    return
                second_parts.append({"type": "text", "text": paragraphs[1]})
                self.sent_messages.append({"id": second, "type": "assistant", "content": second_parts})
                self.window_stream_active = False
                for type_, data in [
                    ("session.step.ended", {"sessionID": ROOT, "assistantMessageID": second, "finish": "stop"}),
                    ("session.execution.succeeded", {"sessionID": ROOT}),
                ]:
                    self.push(type_, data)

        threading.Thread(target=run, daemon=True).start()
        return self.snapshot()

    def start_shell_glyph(self):
        """Plays SHELL_GLYPH_SCRIPT through both of the checkpoint's shells: their
        captures grow at its rates. Reports its clock as `showcase` (`startedAt`,
        `durationMs`, `active`), so `scripts/lab-compare.sh` trims recordings to it."""
        if self.checkpoint != "shell-glyph":
            raise ValueError("Select the shell-glyph checkpoint first")
        duration = sum(seconds for seconds, _ in SHELL_GLYPH_SCRIPT)
        with self.condition:
            if self.showcase["active"]:
                raise ValueError("The shell glyph script is already playing")
            generation = self.generation
            self.shell_glyph_started = time.monotonic()
            self.showcase.update(startedAt=int(time.time() * 1000), durationMs=int(duration * 1000), active=True, fired=0, lateMs=0)

        def finish():
            time.sleep(duration)
            with self.condition:
                if self.generation == generation:
                    self.showcase["active"] = False

        threading.Thread(target=finish, daemon=True).start()
        return {"durationMs": int(duration * 1000)}

    def set_time_scale(self, scale):
        """Sets the render-time slow-motion speed scale (e.g. 1.0, 0.5, 0.25, 0.1)."""
        if not isinstance(scale, (int, float)) or isinstance(scale, bool) or not 0.05 <= float(scale) <= 2.0:
            raise ValueError("Expected scale in 0.05...2.0")
        with self.condition:
            self.time_scale = round(float(scale), 4)
            return {"scale": self.time_scale, "wallMultiplier": round(1.0 / self.time_scale, 4)}

    def start_stream_text(self, body=None):
        """Streams a fixed, repeatable assistant reply over SSE on the lab-scaled clock.
        Supports cadences: `steady` (~30 words/s), `bursty` (4 rapid bursts + pauses),
        and `slow` (140 ms per chunk). Mirrors `showcase` status so `testScenario`
        and `record-moment.sh` can drive it uniformly."""
        if self.checkpoint != "stream-text":
            raise ValueError("Select the stream-text checkpoint first")
        body = body or {}
        if not isinstance(body, dict) or set(body) - {"cadence", "scale", "paragraphs", "content"}:
            raise ValueError("Expected {cadence?: steady|bursty|slow, scale?: 0.05...2.0, paragraphs?: 1|2, content?: prose|markdown}")
        content = body.get("content", "prose")
        if content not in ("prose", "markdown"):
            raise ValueError("Expected content in (prose, markdown)")
        cadence = body.get("cadence", self.stream_text_cadence)
        if cadence not in STREAM_TEXT_CADENCES:
            raise ValueError(f"Expected cadence in {sorted(STREAM_TEXT_CADENCES)}")
        paragraphs = body.get("paragraphs", self.stream_text_paragraphs)
        if paragraphs not in (1, 2):
            raise ValueError("Expected paragraphs in (1, 2)")
        if "scale" in body:
            self.set_time_scale(body["scale"])

        chunk_count = 16 if paragraphs == 1 else len(STREAM_TEXT_CHUNKS)
        chunks = list(STREAM_TEXT_CHUNKS[:chunk_count])
        if paragraphs == 1:
            chunks[-1] = chunks[-1].rstrip("\n")
        offsets = list(STREAM_TEXT_CADENCES[cadence][:chunk_count])
        if content == "markdown":
            # About 60 chunks a second, at the cadence's rhythm.
            chunks = list(STREAM_TEXT_MARKDOWN_CHUNKS)
            chunk_count = len(chunks)
            step = {"steady": 0.05, "bursty": 0.02, "slow": 0.12}[cadence]
            offsets = [round(0.03 + i * step + (0.3 * (i // 8) if cadence == "bursty" else 0), 4) for i in range(chunk_count)]
        full_text = "".join(chunks)
        end_offset = round((offsets[-1] if offsets else 0.04) + 0.08, 4)
        message_id = "msg_lab_stream_reply"

        moments = {
            "arrival": {"startSec": 0.0, "endSec": round(min(end_offset, offsets[min(11, len(offsets) - 1)] + 0.16), 4)},
            "line-wrap": {"startSec": round(offsets[min(3, len(offsets) - 1)], 4), "endSec": round(offsets[min(14, len(offsets) - 1)] + 0.16, 4)},
            "settle": {"startSec": round(offsets[max(0, len(offsets) - 6)], 4), "endSec": round(end_offset + 0.35, 4)},
        }
        if paragraphs == 2 and len(offsets) > 16:
            moments["paragraph-break"] = {
                "startSec": round(offsets[14], 4),
                "endSec": round(offsets[min(20, len(offsets) - 1)] + 0.16, 4),
            }

        with self.condition:
            if self.stream_text["active"] or self.showcase["active"]:
                raise ValueError("A stream-text run is already active")
            generation = self.generation
            scale = self.time_scale
            wall_multiplier = self.showcase_time_scale / scale
            virtual_duration_ms = int(round(end_offset * 1000))
            wall_duration_ms = int(round(end_offset * (1.0 / scale) * 1000))
            total_events = chunk_count + 2
            self.stream_text_running = True
            self.stream_text = {
                "startedAt": None,
                "durationMs": wall_duration_ms,
                "virtualDurationMs": virtual_duration_ms,
                "active": True,
                "fired": 0,
                "total": total_events,
                "lateMs": 0,
                "cadence": cadence,
                "scale": scale,
                "paragraphs": paragraphs,
                "moments": moments,
            }
            self.showcase.update(
                startedAt=None,
                durationMs=wall_duration_ms,
                active=True,
                fired=0,
                lateMs=0,
            )

        events = []

        def start_step():
            self.sent_messages = [m for m in self.sent_messages if m.get("id") != message_id]
            self.sent_messages.append({"id": message_id, "type": "assistant", "content": [{"type": "text", "text": ""}]})
            self.push("session.step.started", {"sessionID": ROOT, "assistantMessageID": message_id})
            self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": message_id, "ordinal": 0})

        events.append((0.0, 0, start_step))
        accumulated = []
        for idx, (offset, chunk) in enumerate(zip(offsets, chunks), start=1):
            accumulated.append(chunk)
            sofar = "".join(accumulated)

            def push_chunk(delta=chunk, partial=sofar):
                for m in self.sent_messages:
                    if m.get("id") == message_id:
                        m["content"] = [{"type": "text", "text": partial}]
                self.push("session.text.delta", {"sessionID": ROOT, "assistantMessageID": message_id, "ordinal": 0, "delta": delta})

            events.append((offset, idx, push_chunk))

        def finish_step():
            for m in self.sent_messages:
                if m.get("id") == message_id:
                    m["content"] = [{"type": "text", "text": full_text}]
            self.stream_text_running = False
            self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": message_id, "ordinal": 0, "text": full_text})
            self.push("session.step.ended", {"sessionID": ROOT, "assistantMessageID": message_id, "finish": "stop"})
            self.push("session.execution.succeeded", {"sessionID": ROOT})

        events.append((end_offset, len(events), finish_step))

        def run():
            started = time.monotonic()
            now_ms = int(time.time() * 1000)
            with self.condition:
                if self.generation != generation:
                    return
                self.stream_text["startedAt"] = now_ms
                self.showcase["startedAt"] = now_ms
            for offset, _, fn in events:
                target = started + offset * wall_multiplier
                wait = target - time.monotonic()
                if wait > 0:
                    time.sleep(wait)
                with self.condition:
                    if self.generation != generation:
                        return
                    fn()
                    late = max(0, int((time.monotonic() - target) * 1000))
                    self.stream_text["fired"] += 1
                    self.stream_text["lateMs"] = max(self.stream_text["lateMs"], late)
                    self.showcase["fired"] = self.stream_text["fired"]
                    self.showcase["lateMs"] = self.stream_text["lateMs"]
            with self.condition:
                if self.generation == generation:
                    self.stream_text["active"] = False
                    self.showcase["active"] = False

        threading.Thread(target=run, daemon=True).start()
        return {
            "durationMs": wall_duration_ms,
            "virtualDurationMs": virtual_duration_ms,
            "events": total_events,
            "cadence": cadence,
            "scale": scale,
            "moments": moments,
        }

    # Showcase: one scripted turn of every element, at fixed offsets.

    def start_showcase(self):
        """Two runs, about 39 s, that show every transcript element at least
        twice: a user message from elsewhere, Working, a Used N group growing
        1 → 3, word-paced prose (40 words/s) with headings, lists, inline
        code, code blocks, tables, math and Mermaid, an image collage, link
        cards, a subagent card running then finished, a background shell, a
        notice folding into its group, a steering message promoting, a
        permission and a question appearing and resolving, and the reply end.

        Every event has a fixed offset from t=0 and fixed content. The runner
        waits for each offset against one monotonic start, so a late event
        never pushes later ones back; `/lab/state` reports `showcase.startedAt`
        (host epoch ms of t=0) for trimming recordings, and `lateMs`, the
        worst lateness of any event."""
        if self.checkpoint != "showcase":
            raise ValueError("showcase requires the showcase checkpoint")
        with self.condition:
            if self.showcase["active"]:
                raise ValueError("the showcase is already running")
            generation = self.generation
        events = []  # (offset s, order, fn)

        def at(offset, fn):
            events.append((round(offset, 3), len(events), fn))

        def wall(offset):
            return self.showcase["startedAt"] + int(offset * 1000)

        def user_from_elsewhere(offset, identifier, text):
            def fn():
                self.sent_messages.append({"id": identifier, "type": "user", "text": text})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
                self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": identifier})
                self.showcase_running = True
                self.push("session.execution.started", {"sessionID": ROOT})
            at(offset, fn)

        def step(offset, message):
            stored = {"id": message, "type": "assistant", "content": []}

            def fn():
                self.sent_messages.append(stored)
                self.push("session.step.started", {"sessionID": ROOT, "assistantMessageID": message, "agent": "build",
                                                   "model": dict(LAB_MODEL), "started": wall(offset)})
            at(offset, fn)
            return stored

        def end_step(offset, stored, finish):
            at(offset, lambda: self.push("session.step.ended", {
                "sessionID": ROOT, "assistantMessageID": stored["id"], "finish": finish, "cost": 0,
                "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}}))

        def tool(start, end, stored, call, name, input, output, images=(), metadata=None):
            def started():
                running = {"type": "tool", "id": call, "name": name, "time": {"created": wall(start), "ran": wall(start)},
                           "state": {"status": "running", "input": input, "metadata": metadata or {}, "content": []}}
                stored["content"].append(running)
                self.push("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": stored["id"], "id": call, "name": name})
                self.push("session.tool.called", {"sessionID": ROOT, "assistantMessageID": stored["id"], "id": call,
                                                  "input": input, "executed": True})
                if metadata:
                    self.push("session.tool.progress", {"sessionID": ROOT, "assistantMessageID": stored["id"], "id": call,
                                                        "metadata": metadata})
                if name == "subagent":
                    self.showcase_child_busy += 1
                    self.push("session.execution.started", {"sessionID": CHILD})

            def finished():
                content = [{"type": "text", "text": output}] + [
                    {"type": "file", "mime": "image/png", "name": f"screenshot-{index + 1}.png", "uri": LAB_IMAGE_URIS[image]}
                    for index, image in enumerate(images)]
                state = {"status": "completed", "input": input, "content": content, **({"metadata": metadata} if metadata else {})}
                index = next(i for i, part in enumerate(stored["content"]) if part.get("id") == call)
                stored["content"][index] = {"type": "tool", "id": call, "name": name, "state": state,
                                            "time": {"created": wall(start), "ran": wall(start)}}
                self.push("session.tool.success", {"sessionID": ROOT, "assistantMessageID": stored["id"], "id": call,
                                                   "content": content, "metadata": metadata or {}})
                if images:
                    # SSE carries only text output; the images arrive with the REST settlement.
                    self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": stored["id"]})
            at(start, started)
            at(end, finished)

        def text(offset, stored, ordinal, value):
            """Word-sized deltas at 40 words/s; returns the offset after text.ended."""
            message = stored["id"]
            at(offset, lambda: self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal}))
            for index, token in enumerate(re.findall(r"\s*\S+", value)):
                at(offset + 0.025 * (index + 1), lambda token=token: self.push("session.text.delta", {
                    "sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal, "delta": token}))
            done = offset + 0.025 * (len(re.findall(r"\s*\S+", value)) + 1) + 0.05

            def ended():
                stored["content"].append({"type": "text", "text": value})
                self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal, "text": value})
            at(done, ended)
            return done

        def shell(start, end, identifier, command, notice):
            def created():
                self.showcase_shells[identifier] = {
                    "id": identifier, "status": "running", "command": command, "cwd": approvals.DIRECTORY,
                    "shell": "/bin/zsh", "file": f"/tmp/{identifier}.out",
                    "metadata": {"sessionID": ROOT, "background": True}, "time": {"started": wall(start)}}
                self.push("shell.created", {"info": copy.deepcopy(self.showcase_shells[identifier])})

            item = {"id": notice, "type": "synthetic", "delivery": "steer",
                    "payload": {"text": f'<shell command="{command}">fixture output</shell>', "description": command,
                                "metadata": {"source": "shell", "state": "completed"}}}

            def exited():
                self.showcase_shells.pop(identifier, None)
                self.push("shell.deleted", {"id": identifier})
                self.queued_inputs.append(copy.deepcopy(item))
                self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": notice, "item": {
                    key: value for key, value in item.items() if key != "id"}})
            at(start, created)
            at(end, exited)

        def notice_delivered(offset, notice):
            def fn():
                item = next(i for i in self.queued_inputs if i["id"] == notice)
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != notice]
                self.sent_messages.append({"id": notice, "type": "synthetic", **item["payload"]})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": notice})
            at(offset, fn)

        def steering(enqueued, delivered, identifier, value):
            item = {"id": identifier, "type": "user", "delivery": "steer", "payload": {"text": value}}

            def enqueue():
                self.queued_inputs.append(copy.deepcopy(item))
                self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": identifier, "item": copy.deepcopy(item)})

            def deliver():
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != identifier]
                self.sent_messages.append({"id": identifier, "type": "user", "text": value})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
            at(enqueued, enqueue)
            at(delivered, deliver)

        def request(asked, resolved, kind):
            def ask():
                if kind == "permission":
                    self.has_permission = True
                    self.push("permission.asked", {"sessionID": self.owner})
                else:
                    self.has_question = True
                    self.push("form.created", {"form": copy.deepcopy(self.form)})

            def resolve():
                if kind == "permission":
                    self.has_permission = False
                    self.push("permission.replied", {"sessionID": self.owner})
                else:
                    self.has_question = False
                    self.push("form.replied", {"sessionID": self.owner})
            at(asked, ask)
            at(resolved, resolve)

        def run_ended(offset):
            def fn():
                self.showcase_running = False
                self.push("session.execution.succeeded", {"sessionID": ROOT})
            at(offset, fn)

        def child_finished(offset, notice, script):
            def fn():
                self.showcase_child_busy -= 1
                self.push("session.execution.succeeded", {"sessionID": CHILD})
                self.deliver_subagent_report(notice, script["subagent"], script["subagentResult"])
            at(offset, fn)

        for number, base, script in ((1, 0.0, SHOWCASE[0]), (2, 21.0, SHOWCASE[1])):
            prefix = f"msg_lab_showcase_{number}"
            user_from_elsewhere(base, prefix + "_user", script["user"])
            first = step(base + 0.5, prefix + "_tools")
            for index, command in enumerate(script["commands"]):
                start = base + 0.8 + 1.2 * index
                tool(start, start + 0.8, first, f"call_{prefix}_shell_{index}", "shell", {"command": command}, "ok")
            t = text(base + 4.4, first, 0, script["lead"])
            subagent = t + 0.4
            tool(subagent, subagent, first, f"call_{prefix}_subagent", "subagent",
                 {"agent": "general", "description": script["subagent"]}, "Launched", metadata={"sessionID": CHILD, "status": "running"})
            child_finished(base + 11.0, prefix + "_subagent_done", script)
            shell(subagent + 0.6, base + 13.4, f"sh_lab_showcase_{number}", script["shell"], prefix + "_notice")
            steering(subagent + 1.2, base + 11.6, prefix + "_steer", script["steer"])
            request(base + 8.0, base + 10.0, "permission" if number == 1 else "question")
            end_step(base + 11.3, first, "tool-calls")
            second = step(base + 12.0, prefix + "_image")
            tool(base + 12.2, base + 13.0, second, f"call_{prefix}_read", "read", {"path": script["image"]},
                 "Image read successfully", images=script["images"])
            end_step(base + 13.2, second, "tool-calls")
            # Delivered between steps, next to the read's group, which it folds into.
            notice_delivered(base + 14.2, prefix + "_notice")
            third = step(base + 14.4, prefix + "_answer")
            t = text(base + 14.6, third, 0, script["blocks"])
            t = text(t + 0.4, third, 1, script["closing"])
            end_step(t + 0.4, third, "stop")
            run_ended(t + 0.4)
        duration = max(offset for offset, _, _ in events)

        def run():
            nonlocal events
            events.sort(key=lambda event: (event[0], event[1]))
            started = time.monotonic()
            with self.condition:
                if self.generation != generation:
                    return
                scale = self.showcase_time_scale / getattr(self, "time_scale", 1.0)
                wall_duration_ms = int(duration * (1.0 / getattr(self, "time_scale", 1.0)) * 1000)
                self.showcase.update(startedAt=int(time.time() * 1000), durationMs=wall_duration_ms, active=True, fired=0, lateMs=0)
            for offset, _, fn in events:
                time.sleep(max(0.0, started + offset * scale - time.monotonic()))
                with self.condition:
                    if self.generation != generation:
                        return
                    fn()
                    self.showcase["fired"] += 1
                    self.showcase["lateMs"] = max(self.showcase["lateMs"], int((time.monotonic() - started - offset * scale) * 1000))
            with self.condition:
                if self.generation == generation:
                    self.showcase["active"] = False

        with self.condition:
            wall_duration_ms = int(duration * (1.0 / getattr(self, "time_scale", 1.0)) * 1000)
            # Claimed before the thread starts, so a second request is refused.
            self.showcase.update(active=True, startedAt=None, fired=0, lateMs=0, durationMs=wall_duration_ms)
        # The scheduled closures read startedAt from the record, set at t=0.
        threading.Thread(target=run, daemon=True).start()
        return {"durationMs": wall_duration_ms, "events": len(events)}

    # Timeline playground: independent, overlapping live events for /lab/panel.

    def play(self, body):
        """POST /lab/play {action, tps?, delayMs?, everyMs?}: start one live event."""
        if not isinstance(body, dict) or set(body) - {"action", "tps", "delayMs", "everyMs"} or body.get("action") not in PLAY_ACTIONS:
            raise ValueError("Expected {action: " + "|".join(PLAY_ACTIONS) + ", tps?, delayMs?, everyMs?}")
        tps, delay, every = body.get("tps", self.pg_tps), body.get("delayMs", int(self.pg_delay * 1000)), body.get("everyMs", 4000)
        if type(tps) is not int or not 1 <= tps <= 500 or type(delay) is not int or not 50 <= delay <= 5000 \
                or type(every) is not int or not 500 <= every <= 60000:
            raise ValueError("Expected tps 1...500, delayMs 50...5000, everyMs 500...60000")
        action = body["action"]
        if action == "voice-replay":
            return self.replay_voice_reveal()
        if action.startswith("glyph-"):
            return self.glyph(action[len("glyph-"):])
        with self.condition:
            self.pg_tps, self.pg_delay = tps, delay / 1000
            generation = (self.generation, self.pg_epoch)
            self.pg_log = self.pg_log[-49:] + [{"action": action, "t": round(time.time(), 1)}]
            if action == "settings":
                pass
            elif action in ("working-start", "working-stop"):
                was = self.running
                self.pg_working = action == "working-start"
                self.pg_execution_changed(was)
            elif action == "continuous-stop":
                self.pg_continuous = False
            elif action == "continuous-start":
                if not self.pg_continuous:
                    self.pg_continuous = True
                    threading.Thread(target=self.pg_continuous_loop, args=(generation, every / 1000), daemon=True).start()
            else:
                threading.Thread(target=getattr(self, "pg_" + action.replace("-", "_")), args=(generation,), daemon=True).start()
            return {"action": action, "tps": tps, "delayMs": delay, "working": self.pg_working,
                    "continuous": self.pg_continuous, "running": self.running}

    def pg_live(self, generation):
        return (self.generation, self.pg_epoch) == generation

    def interrupt(self, resume=False):
        """Stop, like the server's interrupt: the running reply ends Stopped
        and the playground's runs and steering end. With `resume`, as the
        web app, the TUI and the iOS app ask, steering messages waiting in
        the inbox start the next run; queued ones stay parked. Answers
        `{interrupted}`: whether a run was going."""
        with self.condition:
            self.interrupts += 1
            self.last_interrupt_resume = resume
            was = self.running
            if self.streaming_replies:
                self.run_epoch += 1
                for reply in self.live_replies:
                    reply["error"] = {"type": "aborted", "message": "Step interrupted"}
                self.live_replies = []
                self.streaming_replies = 0
                self.prompt_running = False
            self.pg_epoch += 1
            self.pg_active = 0
            self.pg_working = False
            self.pg_continuous = False
            for item in [i for i in self.queued_inputs if i["id"].startswith("msg_pg_")]:
                self.push("session.inbox.cancelled", {"sessionID": ROOT, "inboxID": item["id"]})
            self.queued_inputs = [i for i in self.queued_inputs if not i["id"].startswith("msg_pg_")]
            if was and not self.running:
                self.push("session.execution.interrupted", {"sessionID": ROOT})
            steering = [i for i in self.queued_inputs if i.get("type") == "user" and i.get("delivery") == "steer"]
            if resume and steering and not self.running:
                threading.Thread(target=self.resume_steering, args=(self.generation, self.run_epoch), daemon=True).start()
            self.condition.notify_all()
        return 200, {"interrupted": was}

    def resume_steering(self, generation, epoch):
        """The run Stop's `resume` starts: it takes the steering messages and answers them."""
        time.sleep(0.4)
        reply_id = f"msg_lab_resumed_{epoch}"
        placeholder = {"id": reply_id, "type": "assistant", "content": []}
        with self.condition:
            if (self.generation, self.run_epoch) != (generation, epoch):
                return
            steering = [i for i in self.queued_inputs if i.get("type") == "user" and i.get("delivery") == "steer"]
            if not steering:
                return
            self.prompt_running = True
            self.streaming_replies += 1
            self.live_replies.append(placeholder)
            self.push("session.execution.started", {"sessionID": ROOT})
            for item in steering:
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != item["id"]]
                self.sent_messages.append(echo({"id": item["id"], "text": item["payload"]["text"],
                                                "metadata": item["payload"].get("metadata") or {}}))
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": item["id"]})
            self.sent_messages.append(placeholder)
            self.push("session.step.started", {
                "sessionID": ROOT, "assistantMessageID": reply_id, "agent": "build",
                "model": {"providerID": "fixture", "id": "fixture-model"}, "started": int(time.time() * 1000)})
            self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0})
        text = "Picking up your steer: switching to the new plan now."
        for index in range(0, len(text), 12):
            time.sleep(0.08)
            with self.condition:
                if (self.generation, self.run_epoch) != (generation, epoch):
                    return
                self.push("session.text.delta", {"sessionID": ROOT, "assistantMessageID": reply_id,
                                                  "ordinal": 0, "delta": text[index:index + 12]})
        with self.condition:
            if (self.generation, self.run_epoch) != (generation, epoch):
                return
            placeholder["content"] = [{"type": "text", "text": text}]
            self.live_replies = [r for r in self.live_replies if r is not placeholder]
            self.streaming_replies -= 1
            self.prompt_running = self.streaming_replies > 0
            self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": reply_id, "ordinal": 0, "text": text})
            self.push("session.step.ended", {
                "sessionID": ROOT, "assistantMessageID": reply_id, "finish": "stop",
                "cost": 0, "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}})
            if not self.prompt_running:
                self.push("session.execution.succeeded", {"sessionID": ROOT})

    def pg_id(self, kind):
        self.pg_counter += 1
        return f"msg_pg_{self.pg_counter:05d}_{kind}"

    def pg_execution_changed(self, was):
        if self.running and not was:
            self.push("session.execution.started", {"sessionID": ROOT})
        elif was and not self.running:
            self.push("session.execution.succeeded", {"sessionID": ROOT})

    def pg_begin(self):
        was = self.running
        self.pg_active += 1
        self.pg_execution_changed(was)

    def pg_end(self, failed=False):
        was = self.running
        self.pg_active = max(0, self.pg_active - 1)
        if failed and was and not self.running:
            self.push("session.execution.failed", {"sessionID": ROOT})
        else:
            self.pg_execution_changed(was)

    def pg_sleep(self, generation, factor=1.0):
        time.sleep(self.pg_delay * factor)
        return self.pg_live(generation)

    def pg_run(self, generation, plan, error=None):
        """One assistant message: stream `plan` parts in order, inside its own run.
        A plan entry is ("text", markdown) or ("tool", {name, input, output?, image?, fail?, metadata?, hold?})."""
        with self.condition:
            if not self.pg_live(generation):
                return
            self.pg_begin()
            message = self.pg_id("reply")
            stored = {"id": message, "type": "assistant", "content": []}
            self.sent_messages.append(stored)
            self.push("session.step.started", {
                "sessionID": ROOT, "assistantMessageID": message, "agent": "build",
                "model": dict(LAB_MODEL), "started": int(time.time() * 1000)})
        try:
            if not self.pg_parts(generation, message, stored, plan):
                return
            with self.condition:
                if not self.pg_live(generation):
                    return
                if error:
                    stored["error"] = error
                    self.push("session.step.failed", {"sessionID": ROOT, "assistantMessageID": message, "error": error})
                    self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": message})
                else:
                    self.push("session.step.ended", {
                        "sessionID": ROOT, "assistantMessageID": message, "finish": "stop", "cost": 0,
                        "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}})
        finally:
            with self.condition:
                if self.pg_live(generation):
                    self.pg_end(failed=bool(error))

    def pg_parts(self, generation, message, stored, plan):
        ordinal = 0
        for kind, value in plan:
            if kind == "text":
                with self.condition:
                    if not self.pg_live(generation):
                        return False
                    self.push("session.text.started", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal})
                for token in re.findall(r"\s*\S+", value):
                    time.sleep(1 / self.pg_tps)
                    with self.condition:
                        if not self.pg_live(generation):
                            return False
                        self.push("session.text.delta", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal, "delta": token})
                with self.condition:
                    if not self.pg_live(generation):
                        return False
                    stored["content"].append({"type": "text", "text": value})
                    self.push("session.text.ended", {"sessionID": ROOT, "assistantMessageID": message, "ordinal": ordinal, "text": value})
                ordinal += 1
                continue
            call = f"call_{message}_{len(stored['content'])}"
            with self.condition:
                if not self.pg_live(generation):
                    return False
                started = int(time.time() * 1000)
                self.push("session.tool.input.started", {"sessionID": ROOT, "assistantMessageID": message, "id": call, "name": value["name"]})
                self.push("session.tool.called", {"sessionID": ROOT, "assistantMessageID": message, "id": call,
                                                  "input": value["input"], "executed": True})
                if value.get("metadata"):
                    self.push("session.tool.progress", {"sessionID": ROOT, "assistantMessageID": message, "id": call,
                                                        "metadata": value["metadata"]})
            hold = value.get("hold", 1.5)
            if hold and not self.pg_sleep(generation, hold):
                return False
            content = [{"type": "text", "text": value.get("output", "ok")}]
            if value.get("image") is not None:
                content.append({"type": "file", "mime": "image/png", "name": f"preview-{value['image'] + 1}.png",
                                "uri": LAB_IMAGE_URIS[value["image"] % len(LAB_IMAGE_URIS)]})
            state = {"status": "error" if value.get("fail") else "completed", "input": value["input"], "content": content}
            if value.get("metadata"):
                state["metadata"] = value["metadata"]
            if value.get("fail"):
                state["error"] = {"type": "fixture", "message": value["fail"]}
            with self.condition:
                if not self.pg_live(generation):
                    return False
                stored["content"].append({"type": "tool", "id": call, "name": value["name"], "state": state,
                                          "time": {"created": started, "ran": started}})
                if value.get("fail"):
                    self.push("session.tool.failed", {"sessionID": ROOT, "assistantMessageID": message, "id": call,
                                                      "error": {"message": value["fail"]}, "content": content})
                else:
                    self.push("session.tool.success", {"sessionID": ROOT, "assistantMessageID": message, "id": call,
                                                       "content": content, "metadata": value.get("metadata") or {}})
                if value.get("image") is not None:
                    # SSE carries only text output; the image arrives with the REST settlement.
                    self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": message})
        return True

    def pg_reply_short(self, generation):
        self.pg_run(generation, [("text", PG_SHORT[self.pg_counter % len(PG_SHORT)])])

    def pg_reply_long(self, generation):
        self.pg_run(generation, [("text", PG_LONG)])

    def pg_reply_table(self, generation):
        self.pg_run(generation, [("text", PG_TABLE)])

    def pg_reply_code(self, generation):
        self.pg_run(generation, [("text", PG_CODE)])

    def pg_reply_image(self, generation):
        self.pg_run(generation, [
            ("tool", {"name": "read", "input": {"path": "screenshots/composer.png"}, "output": "Image read successfully",
                      "image": self.pg_counter % len(LAB_IMAGE_URIS), "hold": 1}),
            ("text", "The screenshot shows the composer sitting just above the keyboard, with the last row still visible."),
        ])

    def pg_tool(self, generation):
        self.pg_run(generation, [
            ("tool", {"name": "shell", "input": {"command": "swift test --filter TranscriptLayoutTests", "description": "Run layout tests"},
                      "output": "✓ composer layout\n✓ transcript scrolling\n2 tests passed.", "hold": 3}),
            ("text", "Both layout tests pass."),
        ])

    def pg_tool_burst(self, generation):
        commands = ["rg -n 'safeAreaInset' OpenCode", "rg -n 'TranscriptMetrics' OpenCode", "sed -n 1,80p OpenCode/SessionView.swift",
                    "git diff --stat", "swift build", "swift test --filter Composer", "rg -n 'jumpToLatest'", "git status --short"]
        self.pg_run(generation, [("text", "I'll look through the transcript layout code:")] + [
            ("tool", {"name": "shell", "input": {"command": command}, "output": "ok", "hold": 1}) for command in commands
        ] + [("text", "Found it: the jump button and the pill row measure the composer separately.")])

    def pg_tool_error(self, generation):
        self.pg_run(generation, [
            ("tool", {"name": "shell", "input": {"command": "swift test --filter UploadTests"}, "output": "✗ testResumesUpload",
                      "fail": "Command exited with code 1", "hold": 2}),
            ("text", "The upload test failed; the fixture answered before the file was flushed."),
        ])

    def pg_child_activity(self, generation):
        """The subagent's own live events while its card runs: it thinks, calls a few tools, then streams text,
        which the app's activity glyphs show as Thinking, Tool Burst and Streaming Output."""
        with self.condition:
            message = self.pg_id("child")
        steps = [(1.4, None)] + [(0.25, ("tool", i)) for i in range(3)] + [(0.9, None)] + [(0.1, ("text", i)) for i in range(8)]
        for pause, step in steps:
            time.sleep(self.pg_delay * pause / 0.7)
            with self.condition:
                if self.generation != generation:
                    return
                if step is None:
                    continue
                kind, i = step
                if kind == "tool":
                    call = f"call_{message}_{i}"
                    self.push("session.tool.input.started", {"sessionID": CHILD, "assistantMessageID": message, "id": call, "name": "read"})
                    self.push("session.tool.called", {"sessionID": CHILD, "assistantMessageID": message, "id": call,
                                                      "input": {"path": f"OpenCode/File{i}.swift"}, "executed": True})
                    self.push("session.tool.success", {"sessionID": CHILD, "assistantMessageID": message, "id": call,
                                                       "content": [{"type": "text", "text": "ok"}], "metadata": {}})
                else:
                    self.push("session.text.delta", {"sessionID": CHILD, "assistantMessageID": message, "ordinal": 0,
                                                     "delta": " spacing"})

    def deliver_subagent_report(self, identifier, description, result):
        self.sent_messages.append(subagent_report(identifier, description, result))
        self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
        self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": identifier})

    def pg_subagent(self, generation, glyph=False):
        description = "Explore upload retries" if glyph else "Audit transcript spacing"
        result = "Retries are scheduled in UploadQueue." if glyph else "Spacing matches TranscriptMetrics."
        with self.condition:
            if not self.pg_live(generation):
                if glyph and self.generation == generation[0]:
                    self.pg_glyph_held = False
                return
            self.pg_child_busy += 1
            self.push("session.execution.started", {"sessionID": CHILD})
            self.pg_run(generation, [("tool", {"name": "subagent", "input": {"agent": "general", "description": description},
                                              "output": "Launched", "metadata": {"sessionID": CHILD, "status": "running"}, "hold": 0})])
        # The parent run has settled. Only the child waits or streams activity.
        if glyph:
            with self.condition:
                self.condition.wait_for(lambda: self.generation != generation[0] or self.pg_glyph_release)
        else:
            self.pg_child_activity(generation[0])
        with self.condition:
            if self.generation != generation[0]:
                return
            if glyph:
                self.pg_glyph_held = False
            self.pg_child_busy -= 1
            if not self.pg_child_busy:
                self.push("session.execution.succeeded", {"sessionID": CHILD})
                self.deliver_subagent_report(self.pg_id("subagent_done"), description, result)

    def pg_error(self, generation):
        self.pg_run(generation, [("text", "Checking the release notes before the upload")],
                    error={"type": "provider", "message": "Rate limit exceeded, retry in 30 seconds"})

    def deliver_notices(self):
        """Delivers pending synthetic notices as the server does: the history
        message keeps the inbox ID, then the run continues with a reply."""
        with self.condition:
            notices = [i for i in self.queued_inputs if i["type"] == "synthetic"]
            self.queued_inputs = [i for i in self.queued_inputs if i["type"] != "synthetic"]
            for item in notices:
                self.delivered_notices.append({"id": item["id"], "type": "synthetic", "time": {"created": int(time.time() * 1000)},
                                               **item["payload"]})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": item["id"]})
            if notices:
                reply = assistant(f"msg_lab_after_notice_{len(self.delivered_notices)}", "The subagent's small fixes are in.")
                self.delivered_notices.append(reply)
                self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": reply["id"]})
            return {"delivered": [item["id"] for item in notices]}

    def pg_user_message(self, generation):
        with self.condition:
            if not self.pg_live(generation):
                return
            identifier = self.pg_id("user")
            self.sent_messages.append({"id": identifier, "type": "user", "text": PG_USER[self.pg_counter % len(PG_USER)]})
            self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": identifier})

    def pg_pending_message(self, generation, delivery, text, hold):
        """A user message pending in the inbox during a run, then delivered and answered."""
        with self.condition:
            if not self.pg_live(generation):
                return
            self.pg_begin()
            identifier = self.pg_id(delivery)
            item = {"id": identifier, "type": "user", "delivery": delivery, "payload": {"text": text}}
            self.queued_inputs.append(item)
            self.push("session.inbox.enqueued", {"sessionID": ROOT, "inboxID": identifier, "item": copy.deepcopy(item)})
        try:
            if not self.pg_sleep(generation, hold):
                return
            with self.condition:
                if not self.pg_live(generation) or identifier in self.cancelled_inbox_ids:
                    return
                self.queued_inputs = [i for i in self.queued_inputs if i["id"] != identifier]
                self.sent_messages.append({"id": identifier, "type": "user", "text": text})
                self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
            self.pg_run(generation, [("text", PG_SHORT[self.pg_counter % len(PG_SHORT)])])
        finally:
            with self.condition:
                if self.pg_live(generation):
                    self.pg_end()

    def pg_steering(self, generation):
        self.pg_pending_message(generation, "steer", PG_STEER[self.pg_counter % len(PG_STEER)], 3)

    def pg_queued(self, generation):
        self.pg_pending_message(generation, "queue", PG_QUEUE[self.pg_counter % len(PG_QUEUE)], 6)

    def pg_voice_text(self):
        request = PG_VOICE[self.pg_counter % len(PG_VOICE)]
        return ("Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n"
                f'  "instruction" : "{request.lower()}",\n  "transcript_delta" : [\n    "user: {request.lower()}"\n  ],\n'
                f'  "voice" : "{request}"\n}}')

    def pg_voice(self, generation):
        self.pg_pending_message(generation, "steer", self.pg_voice_text(), 2.5)

    def pg_voice_delivered(self, generation):
        """A Voice message delivered at once, as when the session is idle, then answered."""
        with self.condition:
            if not self.pg_live(generation):
                return
            identifier = self.pg_id("voice")
            self.sent_messages.append({"id": identifier, "type": "user", "text": self.pg_voice_text()})
            self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": identifier})
        if self.pg_sleep(generation):
            self.pg_reply_short(generation)

    def post_device(self, name):
        """Posts a Darwin notification inside the simulator; the DEBUG app observes the lab's."""
        if not self.device:
            raise ValueError("Start the lab with serve --device <UDID> to reach the app")
        try:
            subprocess.run(["xcrun", "simctl", "spawn", self.device, "notifyutil", "-p", name],
                           check=True, timeout=15, capture_output=True)
        except (OSError, subprocess.SubprocessError) as error:
            raise ValueError(f"Couldn’t reach the app: {error}")

    def pg_agent_message(self, generation):
        """A prompt another session's agent forwarded here (the internal plugin's cross-session prompt), then answered."""
        with self.condition:
            if not self.pg_live(generation):
                return
            identifier = self.pg_id("agent")
            self.sent_messages.append({"id": identifier, "type": "user", "text": PG_AGENT[self.pg_counter % len(PG_AGENT)],
                                       "metadata": {"anomaly.session": {"originSessionID": "ses_lab_other"}}})
            self.push("session.inbox.delivered", {"sessionID": ROOT, "inboxID": identifier})
            self.push("session.message.content.updated", {"sessionID": ROOT, "messageID": identifier})
        if self.pg_sleep(generation):
            self.pg_reply_short(generation)

    def replay_voice_reveal(self):
        """The newest agent's message reveals again."""
        self.post_device("ai.opencode.lab.agent-message-reveal")
        return {"action": "voice-replay"}

    def glyph(self, command):
        """Drives the subagent activity glyphs: a state or the showcase holds a subagent running so its card and
        the capsule show; live hands them back to the app's own signals; end finishes the held subagent."""
        if command == "end":
            with self.condition:
                self.pg_glyph_release = True
                self.condition.notify_all()
            return {"action": "glyph-end"}
        if command in GLYPH_STATES + ("showcase",):
            with self.condition:
                if not self.pg_glyph_held:
                    self.pg_glyph_held = True
                    self.pg_glyph_release = False
                    threading.Thread(target=self.pg_subagent, args=((self.generation, self.pg_epoch), True), daemon=True).start()
        # UI tests post the notification from the test runner; the panel needs a device.
        if self.device:
            self.post_device("ai.opencode.lab.activity." + command)
        return {"action": "glyph-" + command, "posted": bool(self.device)}

    def pg_request(self, generation, kind):
        """A child-owned permission or question that holds the run until answered."""
        with self.condition:
            if not self.pg_live(generation):
                return
            self.pg_begin()
            if kind == "permission":
                self.has_permission = True
                self.push("permission.asked", {"sessionID": CHILD})
            else:
                self.has_question = True
                self.push("form.created", {"form": copy.deepcopy(self.form)})
            answered = self.condition.wait_for(
                lambda: not self.pg_live(generation) or not (self.has_permission if kind == "permission" else self.has_question))
        if answered and self.pg_live(generation):
            self.pg_run(generation, [("text", "Thanks, continuing with that answer.")])
        with self.condition:
            if self.pg_live(generation):
                self.pg_end()

    def pg_permission(self, generation):
        self.pg_request(generation, "permission")

    def pg_question(self, generation):
        self.pg_request(generation, "question")

    def pg_compaction(self, generation):
        with self.condition:
            if not self.pg_live(generation):
                return
            self.pg_begin()
            self.compact_delays = (max(1.0, self.pg_delay * 3), max(1.0, self.pg_delay * 4))
            self.compact({})
        time.sleep(sum(self.compact_delays) + 0.2)
        with self.condition:
            if self.pg_live(generation):
                self.pg_end()

    def pg_continuous_loop(self, generation, every):
        def conversation(generation):
            self.pg_user_message(generation)
            self.pg_reply_short(generation)

        rotation = [conversation, self.pg_tool, self.pg_reply_long, self.pg_tool_burst, self.pg_steering, self.pg_reply_table,
                    self.pg_reply_code, self.pg_voice, self.pg_reply_image, self.pg_subagent]
        index = 0
        while True:
            with self.condition:
                if not self.pg_live(generation) or not self.pg_continuous:
                    return
            started = time.monotonic()
            rotation[index % len(rotation)](generation)
            index += 1
            remaining = every - (time.monotonic() - started)
            deadline = time.monotonic() + max(0.0, remaining)
            while time.monotonic() < deadline:
                with self.condition:
                    if not self.pg_live(generation) or not self.pg_continuous:
                        return
                time.sleep(min(0.2, max(0.0, deadline - time.monotonic())))


GLYPH_STATES = ("idle", "startup", "thinking", "longWork", "tool", "streaming", "waiting", "handoff", "done", "failed")
PLAY_ACTIONS = ("reply-short", "reply-long", "reply-table", "reply-code", "reply-image", "tool", "tool-burst", "tool-error",
                "subagent", "user-message", "steering", "queued", "permission", "question", "compaction", "error", "voice",
                "voice-delivered", "voice-replay", "agent-message",
                *("glyph-" + name for name in GLYPH_STATES + ("showcase", "live", "preview", "end")),
                "working-start", "working-stop", "continuous-start", "continuous-stop", "settings")
PG_SHORT = [
    "Done. The composer stays above the keyboard now.",
    "That's fixed; the jump button no longer covers the last row.",
    "Yes. Both paths retry, but only the staged one resumes.",
]
PG_USER = [
    "Can you also check the release notes?",
    "What happens when the keyboard opens mid-stream?",
    "Run the layout tests again, please.",
]
PG_STEER = ["Also keep the jump button in the pill row.", "Use the shared spring, not a new one.", "Skip the iPad layout for now."]
PG_QUEUE = ["After that, update the changelog.", "Then open a pull request.", "Afterwards, rerun the UI tests."]
PG_AGENT = ["The release branch is cut; please rerun the upload tests on it.", "Ryan's session finished the API change; update the client."]
PG_VOICE = ["Check why the upload test keeps failing.", "Summarize what changed.", "Is the build green yet?"]
PG_LONG = "\n\n".join([
    "## What changed",
    "The transcript and the composer used to measure the keyboard separately, so for one frame after the keyboard "
    "opened the last row sat behind the composer. Now both read the same safe-area inset, and the transcript only "
    "follows new content when the reader is already at the bottom.",
    "- The jump button shares the pill row with pending messages.",
    "- Streaming text grows in place instead of reloading its row.",
    "- A finished reply gets its copy button once the session stops.",
    "Scrolling up while a reply streams keeps your place: new words land below the fold and the jump button appears. "
    "Tapping it travels with a spring when the bottom is close, and jumps when it's far away.",
    "I also checked Reduce Motion: the send flight is skipped and rows cross-fade instead.",
])
PG_TABLE = """Here's how the three upload paths compare:

| Path | Streams | Retries | Resumes |
| --- | --- | --- | --- |
| Direct | Yes | No | No |
| Staged | No | Yes | Yes |
| Resumable | Yes | Yes | Yes |
| Background session | Yes | Yes | After relaunch |

Resumable is the only one that never re-sends bytes."""
PG_CODE = """The retry helper is small:

```swift
func retry<T>(_ attempts: Int, delay: Duration = .milliseconds(200), _ body: () async throws -> T) async throws -> T {
  for attempt in 1..<attempts {
    do { return try await body() } catch { try await Task.sleep(for: delay * attempt) }
  }
  return try await body()
}
```

It backs off linearly and rethrows the last error."""


PAGE = """<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>OpenCode · Session Lab</title><style>
body{font:16px system-ui;background:#111;color:#eee;max-width:720px;margin:48px auto;padding:0 24px}h1{letter-spacing:-1px}p{color:#aaa;line-height:1.5}
button{font:inherit;color:inherit;border:1px solid #444;background:#222;padding:12px 16px;border-radius:10px;cursor:pointer}button:hover,button.active{background:#444;border-color:#aaa}.steps{display:grid;gap:10px;margin:24px 0}.steps button{text-align:left}small{display:block;color:#aaa;margin-top:5px}nav{display:flex;gap:10px}code{color:#ccc}#status{min-height:48px}</style>
<style>:root{color-scheme:dark}html[data-theme=light]{color-scheme:light}html[data-theme=light] body{background:#f5f5f1;color:#252522}html[data-theme=light] p,html[data-theme=light] small{color:#62665c}html[data-theme=light] button{background:white;border-color:#bec4b4}html[data-theme=light] button.active,html[data-theme=light] button:hover{background:#e0e9d5}</style>
<label>Appearance <select aria-label="Page appearance" id="appearance"><option value="light">Light</option><option value="dark">Dark</option></select></label>
<p>OPENCODE / NATIVE IOS</p><h1>Session rendering lab</h1>
<p>Keep Simulator beside this window. Select a checkpoint to render it in the real app. Scroll, expand tools, and try the keyboard there. Each selection resets the simulated requests.</p>
<nav><button onclick="step(-1)">← Previous</button><button onclick="select('intro')">Restart</button><button onclick="step(1)">Next →</button><button id="fail-send" onclick="failNextSend()">Fail Next Send</button></nav>
<p id="status">Loading…</p><div class="steps" id="steps"></div>
<p>Progression is manual. Live updates still use the app's normal REST/SSE path. Commands shown in the conversation are simulated; approval replies affect only this fixture.</p>
<script>
const appearance=document.querySelector('#appearance');appearance.value=localStorage.getItem('session-review-theme')||(matchMedia('(prefers-color-scheme: dark)').matches?'dark':'light');document.documentElement.dataset.theme=appearance.value;appearance.onchange=()=>{document.documentElement.dataset.theme=appearance.value;localStorage.setItem('session-review-theme',appearance.value)};
let state;async function refresh(){let r=await fetch('/lab/state');if(!r.ok)throw Error('State unavailable');state=await r.json();document.querySelector('#status').textContent='session/'+state.checkpoint+' · revision '+state.generation;let list=document.querySelector('#steps');list.replaceChildren();for(let s of state.checkpoints){let b=document.createElement('button');b.className=s.id===state.checkpoint?'active':'';b.append(document.createTextNode(s.title));let d=document.createElement('small');d.textContent=s.description;b.append(d);b.onclick=()=>select(s.id);list.append(b)}}
async function select(checkpoint){try{let r=await fetch('/lab/select',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({checkpoint})});if(!r.ok)throw Error(await r.text());await refresh()}catch(e){document.querySelector('#status').textContent=e.message}}
async function failNextSend(){let b=document.querySelector('#fail-send');try{let r=await fetch('/lab/send-failures',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({count:1})});if(!r.ok)throw Error(await r.text());b.textContent='Next Send Fails'}catch(e){document.querySelector('#status').textContent=e.message}}
function step(n){if(state)select(state.checkpoints[Math.max(0,Math.min(state.checkpoints.length-1,state.index+n))].id)}refresh().catch(e=>document.querySelector('#status').textContent=e.message);
new EventSource('/api/event').onmessage=()=>refresh().catch(e=>document.querySelector('#status').textContent=e.message);
</script>"""


PANEL = """<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Timeline Playground</title><style>
:root{color-scheme:light dark;--bg:#f4f4f2;--fg:#1c1c1a;--muted:#6b6b66;--line:#d4d4cf;--btn:#fff;--on:#2f6fde}
@media(prefers-color-scheme:dark){:root{--bg:#141414;--fg:#ededea;--muted:#8f8f8a;--line:#333;--btn:#202020;--on:#4c8dff}}
body{font:14px system-ui;background:var(--bg);color:var(--fg);margin:0}
.layout{display:grid;grid-template-columns:minmax(360px,440px) minmax(320px,560px);gap:28px;justify-content:center;padding:16px}
.live{position:sticky;top:16px;height:calc(100vh - 32px);display:flex;flex-direction:column;gap:6px}
#screen{flex:1;width:100%;border:0;border-radius:18px;background:#000}
#liveStatus{margin:0;min-height:18px;color:var(--muted);text-align:center}
@media(max-width:860px){.layout{grid-template-columns:minmax(0,560px)}.live{position:static;height:min(86vh,900px)}}
h2{font-size:11px;font-weight:600;letter-spacing:.06em;text-transform:uppercase;color:var(--muted);margin:16px 0 6px}
.row{display:flex;flex-wrap:wrap;gap:6px;align-items:center}
button{font:inherit;color:inherit;background:var(--btn);border:1px solid var(--line);border-radius:8px;padding:7px 11px;cursor:pointer}
button:hover{border-color:var(--muted)}button:active{transform:translateY(1px)}button.on{background:var(--on);border-color:var(--on);color:#fff}
label{display:grid;grid-template-columns:110px 1fr 56px;gap:8px;align-items:center;margin:4px 0;color:var(--muted)}
input[type=range]{width:100%}output{text-align:right;color:var(--fg);font-variant-numeric:tabular-nums}
#status{margin-top:16px;min-height:18px;color:var(--muted);font-variant-numeric:tabular-nums}
</style>
<main class="layout">
<section class="live"><iframe id="screen" title="Simulator" allow="clipboard-read; clipboard-write"></iframe><p id="liveStatus">Starting the live view…</p></section>
<section class="controls">
<h2>Reply</h2><div class="row">
<button data-play="reply-short">Short</button><button data-play="reply-long">Long</button>
<button data-play="reply-table">Table</button><button data-play="reply-code">Code</button><button data-play="reply-image">Image</button></div>
<h2>Tools</h2><div class="row">
<button data-play="tool">Tool</button><button data-play="tool-burst">Burst</button>
<button data-play="subagent">Subagent</button><button data-play="tool-error">Tool Error</button></div>
<h2>Messages</h2><div class="row">
<button data-play="user-message">User Message</button><button data-play="steering">Steering</button>
<button data-play="queued">Queued</button></div>
<h2>Voice</h2><div class="row">
<button data-play="voice-delivered">Voice Message</button><button data-play="voice">Voice Steering</button>
<button data-play="agent-message">Agent Message</button><button data-play="voice-replay">Replay Reveal</button></div>
<h2>Status Orb</h2><div class="row">
<button data-play="glyph-idle">Idle</button><button data-play="glyph-startup">Starting Up</button>
<button data-play="glyph-thinking">Thinking</button><button data-play="glyph-longWork">Long Work</button>
<button data-play="glyph-tool">Tool Burst</button><button data-play="glyph-streaming">Streaming</button>
<button data-play="glyph-waiting">Waiting</button><button data-play="glyph-handoff">Handing Off</button>
<button data-play="glyph-done">Done</button><button data-play="glyph-failed">Failed</button></div>
<div class="row" style="margin-top:6px">
<button data-play="glyph-showcase">Realistic Turns</button><button data-play="glyph-live">Live Signals</button>
<button data-play="glyph-preview">120 pt Preview</button><button data-play="glyph-end">End Subagent</button></div>
<h2>Session</h2><div class="row">
<button data-play="permission">Permission</button><button data-play="question">Question</button>
<button data-play="compaction">Compaction</button><button data-play="error">Error</button>
<button id="working">Working</button></div>
<h2>Continuous</h2><div class="row"><button id="continuous">Start</button></div>
<label>Every<input id="every" type="range" min="1" max="20" step="0.5" value="4"><output id="everyOut"></output></label>
<h2>Speed</h2>
<label>Tokens / second<input id="tps" type="range" min="2" max="200" value="40"><output id="tpsOut"></output></label>
<label>Event delay<input id="delay" type="range" min="100" max="3000" step="50" value="700"><output id="delayOut"></output></label>
<h2>Simulator</h2><div class="row">
<button data-appearance="light">Light</button><button data-appearance="dark">Dark</button><button id="reset">Reset Session</button></div>
<h2 id="headerTitle">Header</h2><div class="row">
<button data-header="A">A</button><button data-header="C">C</button><button data-header="D">D</button>
<button data-header="F">F</button><button data-header="G">G</button></div>
<label>Pocket<input data-h="pocketExtension" type="range" min="-2" max="120" step="2"><output></output></label>
<label>Fade start<input data-h="fadeStart" type="range" min="-80" max="80" step="1"><output></output></label>
<label>Fade end<input data-h="fadeEnd" type="range" min="-40" max="160" step="1"><output></output></label>
<label>Opacity<input data-h="opacity" type="range" min="0" max="1" step="0.01"><output></output></label>
<label>Blur<select data-h="blur"><option value="">None</option><option value="ultraThin">Ultra Thin</option><option value="thin">Thin</option><option value="regular">Regular</option></select><span></span></label>
<div id="status"></div>
</section>
</main>
<script>
const $=s=>document.querySelector(s),status=$('#status');let state={};
const settings=()=>({tps:+$('#tps').value,delayMs:+$('#delay').value,everyMs:Math.round(+$('#every').value*1000)});
function labels(){$('#tpsOut').textContent=$('#tps').value;$('#delayOut').textContent=$('#delay').value+' ms';$('#everyOut').textContent=$('#every').value+' s'}
async function post(path,body){let r=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
 let text=await r.text();if(!r.ok)throw Error(JSON.parse(text||'{}').error||r.statusText);return text?JSON.parse(text):{}}
async function run(label,fn){try{await fn();status.textContent=label;refresh()}catch(e){status.textContent=e.message}}
const play=action=>run(action,()=>post('/lab/play',{action,...settings()}));
document.querySelectorAll('[data-play]').forEach(b=>b.onclick=()=>play(b.dataset.play));
document.querySelectorAll('[data-appearance]').forEach(b=>b.onclick=()=>run(b.dataset.appearance,()=>post('/lab/appearance',{mode:b.dataset.appearance})));
$('#working').onclick=()=>play(state.working?'working-stop':'working-start');
$('#continuous').onclick=()=>play(state.continuous?'continuous-stop':'continuous-start');
$('#reset').onclick=()=>run('reset',()=>post('/lab/select',{checkpoint:'playground'}));
['#tps','#delay','#every'].forEach(s=>{$(s).oninput=labels;$(s).onchange=()=>post('/lab/play',{action:'settings',...settings()}).catch(e=>status.textContent=e.message)});
async function refresh(){try{let s=await (await fetch('/lab/state')).json();state=s.playground||{};
 $('#working').classList.toggle('on',!!state.working);$('#continuous').classList.toggle('on',!!state.continuous);
 $('#continuous').textContent=state.continuous?'Stop':'Start';
 if(s.appearance)document.querySelectorAll('[data-appearance]').forEach(b=>b.classList.toggle('on',b.dataset.appearance===s.appearance));
 if(s.checkpoint!=='playground')status.textContent='Reset Session to start';}catch(e){status.textContent='Lab unavailable'}}
labels();refresh();setInterval(refresh,1000);
// Header styles: mirrors SessionHeaderStyle.preset(_:), in points from the header's bottom edge.
// Sliders edit the simulator's current appearance; Pocket below 0 turns the system edge off.
const ap=o=>({opacity:0,fadeStart:0,fadeEnd:0,curve:'smoothstep',blur:null,fadeIn:24,...o});
const HEADER={
 A:{pocketExtension:0,hairline:false,light:ap(),dark:ap()},
 C:{pocketExtension:null,hairline:false,light:ap({opacity:1,fadeStart:-20,fadeEnd:38}),dark:ap({opacity:1,fadeStart:-20,fadeEnd:38})},
 D:{pocketExtension:62,hairline:false,light:ap({opacity:.94,fadeStart:-38,fadeEnd:56,blur:'regular'}),dark:ap({opacity:.9,fadeStart:-46,fadeEnd:56,blur:'regular'})},
 F:{pocketExtension:42,hairline:false,light:ap({opacity:1,fadeStart:-2,fadeEnd:46}),dark:ap({opacity:.96,fadeStart:-21,fadeEnd:36})},
 G:{pocketExtension:36,hairline:false,light:ap({opacity:.35,fadeStart:-18,fadeEnd:36,blur:'thin'}),dark:ap({opacity:.92,fadeStart:-18,fadeEnd:36,blur:'ultraThin'})}};
let header=null,headerPreset=null,headerTimer=0,mode='light';
function syncHeader(){$('#headerTitle').textContent='Header · '+(mode==='dark'?'Dark':'Light');
 document.querySelectorAll('[data-header]').forEach(b=>b.classList.toggle('on',b.dataset.header===headerPreset));
 if(!header)return;document.querySelectorAll('[data-h]').forEach(el=>{let k=el.dataset.h,v=k==='pocketExtension'?header.pocketExtension:header[mode][k];
  if(document.activeElement!==el)el.value=v??(k==='pocketExtension'?-2:'');let out=el.nextElementSibling;
  if(out&&out.tagName==='OUTPUT')out.textContent=v==null?'Off':k==='opacity'?(+v).toFixed(2):v})}
function sendHeader(){clearTimeout(headerTimer);headerTimer=setTimeout(()=>run('header '+(headerPreset||'edited'),()=>post('/lab/header-style',header)),60)}
document.querySelectorAll('[data-header]').forEach(b=>b.onclick=()=>{header=structuredClone(HEADER[b.dataset.header]);headerPreset=b.dataset.header;syncHeader();sendHeader()});
document.querySelectorAll('[data-h]').forEach(el=>el.oninput=()=>{if(!header)header=structuredClone(HEADER.A);let k=el.dataset.h;
 if(k==='pocketExtension')header.pocketExtension=+el.value<0?null:+el.value;else header[mode][k]=k==='blur'?(el.value||null):+el.value;headerPreset=null;syncHeader();sendHeader()});
setInterval(async()=>{try{let s=await (await fetch('/lab/state')).json();mode=s.appearance||mode;if(!header&&s.headerStyle)header=s.headerStyle;syncHeader()}catch(e){}},1000);
syncHeader();
// The live view: the lab runs serve-sim while this tab checks in, and stops it once no tab does.
let generation=0;
async function checkIn(){if(document.hidden)return;try{let live=await post('/lab/live',{});
 if(live.generation!==generation){generation=live.generation;$('#screen').src=live.url}
 $('#liveStatus').textContent=''}catch(e){$('#liveStatus').textContent=e.message}}
document.addEventListener('visibilitychange',checkIn);checkIn();setInterval(checkIn,5000);
</script>"""


class LiveView:
    """The simulator's screen in the panel, through serve-sim (Apache-2.0, `bun add -g serve-sim`):
    its preview streams the screen (H.264, or MJPEG) and turns clicks, drags, scrolls and keys into
    touches on the simulator. It runs only while a panel tab is open: the panel checks in every few
    seconds, and after IDLE seconds without one the preview stops."""

    IDLE = 15

    def __init__(self):
        self.lock = threading.Lock()
        self.process = None
        self.port = None
        self.generation = 0
        self.seen = 0.0
        threading.Thread(target=self.watch, daemon=True).start()

    @staticmethod
    def binary():
        found = shutil.which("serve-sim")
        if found:
            return found
        bun = Path.home() / ".bun/bin/serve-sim"
        return str(bun) if bun.exists() else None

    @staticmethod
    def free_port():
        for port in range(3300, 3400):
            with socket.socket() as probe:
                try:
                    probe.bind(("127.0.0.1", port))
                except OSError:
                    continue
                return port
        raise ValueError("No free port in 3300-3399 for the live view")

    def check_in(self, device):
        if not device:
            raise ValueError("Start the lab with serve --device <UDID> to see the simulator here")
        with self.lock:
            self.seen = time.monotonic()
            if self.process is None or self.process.poll() is not None:
                self.start(device)
            return {"url": f"http://127.0.0.1:{self.port}/", "generation": self.generation}

    def start(self, device):
        binary = self.binary()
        if not binary:
            raise ValueError("Install the live view with: bun add -g serve-sim")
        self.port = self.free_port()
        log = open(Path(__file__).resolve().parent.parent / ".lab-output" / "live-view.log", "ab") \
            if (Path(__file__).resolve().parent.parent / ".lab-output").is_dir() else subprocess.DEVNULL
        self.process = subprocess.Popen(
            [binary, device, "--port", str(self.port), "--panes", "none", "--fit"],
            stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        self.generation += 1
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise ValueError("The live view stopped while starting (see .lab-output/live-view.log)")
            try:
                with urlopen(f"http://127.0.0.1:{self.port}/api", timeout=1):
                    return
            except OSError:
                time.sleep(0.25)
        self.stop_locked()
        raise ValueError("The live view didn't start in time")

    def stop_locked(self):
        if self.process and self.process.poll() is None:
            try:
                os.killpg(self.process.pid, signal.SIGTERM)
                self.process.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                try:
                    os.killpg(self.process.pid, signal.SIGKILL)
                except OSError:
                    pass
        self.process = None

    def stop(self):
        with self.lock:
            self.stop_locked()

    def watch(self):
        while True:
            time.sleep(2)
            with self.lock:
                if self.process and time.monotonic() - self.seen > self.IDLE:
                    self.stop_locked()


# Local pages for the in-app browser (Experimental). The `browser` checkpoint
# links them; the app allows loopback pages only in DEBUG lab runs.
BROWSER_PAGES = {
    "article": ("Links that keep the conversation open", """
<p class="dek">A reading test for the in-app browser: scroll, select, and ask about this page.</p>
<p>Until now, tapping a link opened a browser that covered the whole screen, and the conversation with it.</p>
<p>In the new version the page pushes in like any screen, and Ask sends your question with the page attached.</p>
<h2>What the agent receives</h2>
<p>Only when you send: the address, the title, your selection, and the text on screen, never form fields.</p>
<form><label>Search this site <input name="q" value="hidden-form-value"></label>
<label>Password <input type="password" value="hidden-password-value"></label></form>
<p>Read the <a href="/lab/page/docs">page reader notes</a> next.</p>
""" + "".join(f"<p>Paragraph {i} keeps the page long enough to scroll before going back to the session.</p>" for i in range(1, 31))),
    "docs": ("Page reader notes", """
<p>The reader runs in its own JavaScript world, caps visible text at 4 KB, and skips inputs and passwords.</p>
<p>Go back to the <a href="/lab/page/article">article</a>.</p>
"""),
}


def browser_page(name):
    title, body = BROWSER_PAGES[name]
    return ("<!doctype html><html><head><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
            f"<title>{title}</title><style>body{{font:17px -apple-system,system-ui;margin:0 20px 40px;line-height:1.5}}"
            "h1{font-size:28px}.dek{color:#666}input{font:inherit}@media(prefers-color-scheme:dark){body{background:#000;color:#eee}}</style>"
            f"</head><body><h1>{title}</h1>{body}</body></html>")


UPLOAD_TMP = "/tmp/opencode-lab"
MAX_UPLOAD_BYTES = 512 * 1024 * 1024


def echo(body):
    """The stored user message for a prompt: metadata kept, data URIs inline."""
    message = {"id": body["id"], "type": "user", "text": body["text"]}
    if isinstance(body.get("metadata"), dict):
        message["metadata"] = body["metadata"]
    files = []
    for file in body.get("files") or []:
        uri = file.get("uri", "")
        match = re.fullmatch(r"data:([^;,]+);base64,(.*)", uri, re.S)
        if match:
            files.append({"data": match[2], "mime": match[1], "source": {"type": "inline"}, **({"name": file["name"]} if "name" in file else {})})
    if files:
        message["files"] = files
    return message


def inbox_payload(body):
    """A prompt as the inbox lists it: text, metadata, and its inline files."""
    payload = {"text": body["text"], "metadata": body.get("metadata") or {}}
    if "files" in echo(body):
        payload["files"] = echo(body)["files"]
    return payload


class Handler(approvals.Handler):
    def event_stream(self):
        fixture = self.server.fixture
        if fixture.rejects_auth:
            return self.respond(401, {"error": "Unauthorized"})
        if fixture.event_latency_ms:
            time.sleep(fixture.event_latency_ms / 1000)
        with fixture.condition:
            cursor = fixture.sequence
            epoch = fixture.stream_epoch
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
                    fixture.condition.wait_for(lambda: fixture.sequence > cursor or fixture.rejects_auth or fixture.stream_epoch != epoch, timeout=5)
                    if fixture.rejects_auth:
                        return  # The stream ends; the app's reconnect meets the 401.
                    if fixture.stream_epoch != epoch:
                        return  # `/lab/reconnect`: the app reconnects and reads again.
                    events = [(sequence, event) for sequence, event in fixture.events if sequence > cursor]
                    cursor = fixture.sequence
                for _, event in events:
                    self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
                if not events:
                    self.wfile.write(b": heartbeat\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def write_file(self):
        """POST /api/experimental/fs/write: stream the raw body, return the resolved path."""
        fixture = self.server.fixture
        url = urlsplit(self.path)
        query = parse_qs(url.query)
        if fixture.upload_mode == "missing":
            self.rfile.read(int(self.headers.get("Content-Length", "0") or 0))
            return self.respond(404, None)
        length = int(self.headers.get("Content-Length", "0") or 0)
        if self.headers.get("Content-Type") != "application/octet-stream" or not 0 <= length <= MAX_UPLOAD_BYTES:
            self.close_connection = True
            return self.respond(400, {"error": "Expected an octet-stream body"})
        target = query.get("path", [""])[0]
        if not target.startswith(UPLOAD_TMP + "/uploads/"):
            return self.respond(400, {"error": "Expected a path in the server tmp uploads directory"})
        remaining = length
        retained = bytearray() if length <= 4 * 1024 * 1024 else None
        while remaining > 0:
            chunk = self.rfile.read(min(remaining, 64 * 1024))
            if not chunk:
                break
            remaining -= len(chunk)
            if retained is not None:
                retained += chunk
            if fixture.upload_chunk_delay:
                time.sleep(fixture.upload_chunk_delay)
        directory = query.get("location[directory]", [None])[0]
        with fixture.condition:
            fixture.uploads.append({"path": target, "bytes": length - remaining, "directory": directory})
            if retained is not None:
                fixture.uploaded_files[target] = bytes(retained)
        if fixture.upload_mode == "fail":
            return self.respond(500, {"error": "Fixture upload failure"})
        self.respond(200, {"location": {"directory": directory or approvals.DIRECTORY}, "data": {"path": target}})

    def do_PATCH(self):
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 4096:
            self.close_connection = True
            return self.respond(413, {"error": "Fixture request too large"})
        try:
            body = json.loads(self.rfile.read(length)) if length else None
        except ValueError:
            return self.respond(400, {"error": "Expected JSON"})
        self.respond(*self.server.fixture.reply("PATCH", urlsplit(self.path).path, body))

    def read_file(self):
        """GET /api/fs/read/<path>?location[directory]=…, with optional Range support and a throttle."""
        fixture = self.server.fixture
        url = urlsplit(self.path)
        query = parse_qs(url.query)
        relative = unquote(url.path[len("/api/fs/read/"):])
        location = query.get("location[directory]", [approvals.DIRECTORY])[0]
        absolute = re.sub(r"/+", "/", location.rstrip("/") + "/" + relative)
        with fixture.condition:
            data = fixture.uploaded_files.get(absolute)
        data = data if data is not None else lab_file(absolute)
        with fixture.condition:
            # Images are read from a V2 server, which honours ranges.
            ranges = fixture.file_ranges or fixture.checkpoint in ("images", "images-bento", "session-media")
            revision = fixture.file_revision
            rate, latency = fixture.file_bytes_per_second, fixture.file_latency_ms
        if latency:
            time.sleep(latency / 1000)
        requested = self.headers.get("Range")
        status, start, end = 200, 0, (len(data) - 1 if data is not None else -1)
        tag = f'"{zlib.crc32(data):08x}-{len(data)}{revision}"' if data is not None else None
        if data is None:
            status = 404
        elif tag and self.headers.get("If-None-Match") == tag:
            status = 304
        elif ranges and requested:
            parsed = parse_range(requested, len(data))
            if parsed == "unsatisfiable":
                status = 416
            elif parsed:
                status, (start, end) = 206, parsed
        with fixture.condition:
            fixture.file_reads.append({"path": absolute, "location": location, "range": requested, "status": status})
        timing = lab_image_timing(absolute) if status != 404 else None
        with fixture.condition:
            release = fixture.image_releases.setdefault(absolute, threading.Event())
            held = absolute in fixture.held_images
        header_only = status == 206 and start == 0 and end - start < 256 * 1024
        if timing and (timing[0] == "wait" or (timing[0] == "slowbody" and not header_only and status != 304)):
            release.wait(None if held else timing[1])
        if status == 404:
            return self.respond(404, {"name": "FileNotFoundError", "data": {"path": relative}})
        if status == 304:
            self.send_response(304)
            self.send_header("ETag", tag)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(status)
        self.send_header("ETag", tag)
        self.send_header("Content-Type", mimetypes.guess_type(absolute)[0] or "application/octet-stream")
        if ranges:
            self.send_header("Accept-Ranges", "bytes")
        if status == 416:
            self.send_header("Content-Range", f"bytes */{len(data)}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        body = data[start:end + 1]
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            if timing and timing[0] == "trickle":
                # The header and a first slice now, the rest in ten steps.
                first = body[:1024]
                self.wfile.write(first)
                self.wfile.flush()
                rest = body[len(first):]
                step = max(1, -(-len(rest) // 10))
                for offset in range(0, len(rest), step):
                    # Released, the rest still arrives over a few frames.
                    if release.wait(None if held else timing[1] / 10):
                        time.sleep(0.05)
                    self.wfile.write(rest[offset:offset + step])
                    self.wfile.flush()
                return
            for offset in range(0, len(body), 32 * 1024):
                self.wfile.write(body[offset:offset + 32 * 1024])
                if rate:
                    time.sleep(32 * 1024 / rate)
        except (BrokenPipeError, ConnectionResetError):
            # The phone cancels a probe or a stream range once it has enough.
            self.close_connection = True

    def do_GET(self):
        req_path = urlsplit(self.path).path
        req_query = parse_qs(urlsplit(self.path).query)
        bottom_delay = self.server.fixture.handle_bottom_loading_get(req_path, req_query)
        if bottom_delay is not None:
            if bottom_delay > 0:
                time.sleep(bottom_delay)
        elif self.server.fixture.api_latency_ms and req_path.startswith("/api/") and req_path != "/api/event":
            time.sleep(self.server.fixture.api_latency_ms / 1000)
        if req_path == "/api/experimental/voice/models" and self.server.fixture.voice_models_delay:
            time.sleep(self.server.fixture.voice_models_delay)
        if self.server.fixture.rejects_auth and req_path.startswith("/api/") and req_path != "/api/event":
            return self.respond(401, {"error": "Unauthorized"})
        if req_path == f"/api/session/{ROOT}/message" and "cursor" not in req_query:
            with self.server.fixture.condition:
                fails = self.server.fixture.page_failures > 0
                if fails:
                    self.server.fixture.page_failures -= 1
            if fails:
                return self.respond(503, {"error": "Fixture page failure"})
        if urlsplit(self.path).path == f"/api/session/{ROOT}/message" and self.server.fixture.page_response_delay:
            # Capture the window first, then let inbox and per-message reads
            # overtake it. The native promotion test exercises that ordering.
            url = urlsplit(self.path)
            result = self.server.fixture.get(url.path, parse_qs(url.query))
            time.sleep(self.server.fixture.page_response_delay)
            return self.respond(*result)
        if urlsplit(self.path).path.startswith("/api/fs/read/"):
            return self.read_file()
        page = re.fullmatch(r"/lab/page/([a-z]+)", urlsplit(self.path).path)
        image_link = re.fullmatch(r"/lab/image-link/(harbor\.png|portrait\.PNG|missing\.png)", urlsplit(self.path).path)
        if image_link:
            self.server.fixture.image_link_release.wait(8)
            name = image_link[1]
            body = b"<html>Not an image</html>" if name == "missing.png" else session_png(360, 600) if name == "portrait.PNG" else session_png(640, 360)
            self.send_response(200)
            self.send_header("Content-Type", "text/html" if name == "missing.png" else "image/png")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            # Header shape precedes pixels, exercising thumbnail row growth.
            self.wfile.write(body[:128])
            self.wfile.flush()
            if name != "missing.png":
                time.sleep(0.8)
            self.wfile.write(body[128:])
            return
        if page and page[1] in BROWSER_PAGES:
            body = browser_page(page[1]).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if urlsplit(self.path).path in ("/", "/lab/panel"):
            body = (PANEL if urlsplit(self.path).path == "/lab/panel" else PAGE).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            super().do_GET()

    def do_POST(self):
        # Browser mutations must originate in this loopback control page.
        origin = self.headers.get("Origin")
        if origin and origin != f"http://127.0.0.1:{self.server.server_port}":
            return self.respond(403, {"error": "Unexpected origin"})
        path = urlsplit(self.path).path
        if path == "/fixture/reset":
            return self.respond(404, {"error": "Use /lab/select"})
        if re.fullmatch(r"/api/session/ses_lab_report_\d+/prompt", path):
            # A report carries its screenshot inline: allow more than the 64 KB control limit.
            length = int(self.headers.get("Content-Length", "0") or 0)
            if not 0 < length <= 4 * 1024 * 1024:
                self.close_connection = True
                return self.respond(413, {"error": "Fixture request too large"})
            try:
                body = json.loads(self.rfile.read(length))
            except ValueError:
                return self.respond(400, {"error": "Expected JSON"})
            return self.respond(*self.server.fixture.reply("POST", path, body))
        if path == f"/api/session/{ROOT}/interrupt":
            # Stop's only parameter is in its query; any body is read and ignored.
            self.rfile.read(max(0, min(65536, int(self.headers.get("Content-Length", "0") or 0))))
            resume = parse_qs(urlsplit(self.path).query).get("resume", ["false"])[0] == "true"
            return self.respond(*self.server.fixture.interrupt(resume=resume))
        if path == "/api/experimental/fs/write":
            return self.write_file()
        if path not in ("/lab/first-user", "/lab/files", "/lab/upload", "/lab/select", "/lab/reply-delay", "/lab/queue-tail", "/lab/idle-admission", "/lab/window-stream", "/lab/table-stream", "/lab/tool-burst", "/lab/arrivals", "/lab/turn", "/lab/tall-arrival", "/lab/browsing-update", "/lab/image-reply", "/lab/delegations", "/lab/live-tool", "/lab/mark", "/lab/context", "/lab/models", "/lab/voice-models", "/lab/project", "/lab/folder-gone", "/lab/report-failures", "/lab/send-failures", "/lab/page-failures", "/lab/background-work", "/lab/jobs", "/lab/play", "/lab/appearance", "/lab/live", "/lab/catch-up", "/lab/viewed", "/lab/reconnect", "/lab/deliver-notices", "/lab/header-style", "/lab/showcase", "/lab/shell-glyph", "/lab/stream-text", "/lab/time-scale", "/lab/outside-send", "/lab/auth", "/lab/latency", "/lab/other-session", "/lab/mentions", "/lab/session-history", "/lab/folders", "/lab/replay", "/lab/capture"):
            return super().do_POST()
        try:
            length = int(self.headers.get("Content-Length", "0"))
            max_len = 8 * 1024 * 1024 if path == "/lab/capture" else (131072 if path in ("/lab/mark", "/lab/table-stream") else (4096 if path == "/lab/replay" else 1024))
            if not 0 < length <= max_len:
                self.close_connection = True
                return self.respond(413, {"error": "Expected a small checkpoint request"})
            body = json.loads(self.rfile.read(length))
            if path == "/lab/replay":
                return self.respond(200, self.server.fixture.control_replay(body))
            if path == "/lab/capture":
                if not isinstance(body, dict) or not isinstance(body.get("name"), str) or not re.fullmatch(r"[A-Za-z0-9._-]+", body["name"]) or not isinstance(body.get("png"), str):
                    raise ValueError("Expected {name, png}")
                out_dir = Path(__file__).resolve().parent.parent / ".lab-output"
                out_dir.mkdir(parents=True, exist_ok=True)
                out_file = out_dir / (body["name"] if body["name"].endswith(".png") else body["name"] + ".png")
                out_file.write_bytes(base64.b64decode(body["png"]))
                return self.respond(200, {"saved": str(out_file)})
            if path == "/lab/mark":
                if not isinstance(body, dict) or not isinstance(body.get("name"), str):
                    raise ValueError("Expected a named lab mark")
                allowed = {"name", "t", "sessionID", "changed", "inserted", "removed", "ids", "vanished", "reappeared", "rows", "insertedIDs", "reconfigured", "reloaded", "order", "frames", "composer", "moment", "index", "pre", "post", "scale", "offsetMs"}
                if set(body) - allowed:
                    raise ValueError("Unexpected lab mark fields")
                with self.server.fixture.condition:
                    fixture = self.server.fixture
                    fixture.window_marks.append(copy.deepcopy(body))
                    if fixture.background_end_mark == body["name"]:
                        fixture.finish_background_work()
                return self.respond(204, None)
            if path == "/lab/background-work":
                return self.respond(200, self.server.fixture.end_background_work(body))
            if path == "/lab/jobs":
                return self.respond(200, self.server.fixture.run_jobs(body))
            if path == "/lab/files":
                if not isinstance(body, dict) or set(body) - {"ranges", "revision", "bytesPerSecond", "releaseImages", "holdImages", "latencyMs", "holdImageLinks"}:
                    raise ValueError("Expected {ranges?: boolean, bytesPerSecond?: 0...100000000, releaseImages?: true, latencyMs?: 0...5000}")
                if "holdImageLinks" in body:
                    held = body["holdImageLinks"]
                    if type(held) is not bool:
                        raise ValueError("Expected holdImageLinks: boolean")
                    event = self.server.fixture.image_link_release
                    event.clear() if held else event.set()
                    return self.respond(200, {"holdImageLinks": held})
                if "latencyMs" in body:
                    latency = body["latencyMs"]
                    if type(latency) is not int or not 0 <= latency <= 5000:
                        raise ValueError("Expected latencyMs: 0...5000")
                    with self.server.fixture.condition:
                        self.server.fixture.file_latency_ms = latency
                    if set(body) == {"latencyMs"}:
                        return self.respond(200, {"latencyMs": latency})
                if "holdImages" in body:
                    paths = body["holdImages"]
                    if not isinstance(paths, list) or not all(isinstance(p, str) and p in LAB_IMAGE_TIMING for p in paths):
                        raise ValueError("Expected holdImages: slow image paths")
                    with self.server.fixture.condition:
                        self.server.fixture.held_images.update(approvals.DIRECTORY + "/" + p for p in paths)
                    return self.respond(200, {"holdImages": paths})
                released = body.get("releaseImages")
                if released is not None:
                    base = approvals.DIRECTORY + "/"
                    paths = [base + p for p in (LAB_IMAGE_TIMING if released is True else released)]
                    with self.server.fixture.condition:
                        for path in paths:
                            self.server.fixture.image_releases.setdefault(path, threading.Event()).set()
                    return self.respond(200, {"releaseImages": released})
                ranges = body.get("ranges", False)
                rate = body.get("bytesPerSecond", 0)
                if type(ranges) is not bool or type(rate) is not int or not 0 <= rate <= 100_000_000:
                    raise ValueError("Expected {ranges?: boolean, bytesPerSecond?: 0...100000000}")
                revision = body.get("revision", "")
                if not isinstance(revision, str) or not re.fullmatch(r"[a-zA-Z0-9-]{0,64}", revision):
                    raise ValueError("Expected an alphanumeric file revision (up to 64 characters, hyphens allowed)")
                with self.server.fixture.condition:
                    if "revision" in body:
                        self.server.fixture.file_revision = "-" + revision if revision else ""
                    self.server.fixture.file_ranges = ranges
                    self.server.fixture.file_bytes_per_second = rate
                return self.respond(200, {"ranges": ranges, "bytesPerSecond": rate})
            if path == "/lab/upload":
                if not isinstance(body, dict) or set(body) - {"mode", "chunkDelayMs"} or body.get("mode", "ok") not in ("ok", "fail", "missing"):
                    raise ValueError("Expected {mode?: ok|fail|missing, chunkDelayMs?: 0...2000}")
                delay = body.get("chunkDelayMs", 0)
                if type(delay) is not int or not 0 <= delay <= 2000:
                    raise ValueError("chunkDelayMs must be 0...2000")
                with self.server.fixture.condition:
                    self.server.fixture.upload_mode = body.get("mode", "ok")
                    self.server.fixture.upload_chunk_delay = delay / 1000
                return self.respond(200, {"uploadMode": self.server.fixture.upload_mode, "chunkDelayMs": delay})
            if path == "/lab/first-user":
                # The opening user message's text, e.g. a voice delegation prompt.
                if not isinstance(body, dict) or not isinstance(body.get("text"), str):
                    raise ValueError("Expected {text: string}")
                with self.server.fixture.condition:
                    self.server.fixture.first_user_text = body["text"]
                return self.respond(200, {"text": body["text"]})
            if path == "/lab/play":
                return self.respond(200, self.server.fixture.play(body))
            if path == "/lab/appearance":
                return self.respond(200, self.server.fixture.set_appearance(body))
            if path == "/lab/header-style":
                return self.respond(200, self.server.fixture.set_header_style(body))
            if path == "/lab/live":
                return self.respond(200, self.server.live.check_in(self.server.fixture.device))
            if path == "/lab/context":
                return self.respond(200, self.server.fixture.set_context(body))
            if path == "/lab/models":
                return self.respond(200, self.server.fixture.set_models(body))
            if path == "/lab/voice-models":
                states = ("ready", "no-key", "too-old", "offline")
                delay = body.get("delay", 0) if isinstance(body, dict) else None
                if (not isinstance(body, dict) or "state" not in body or not set(body) <= {"state", "delay"}
                        or body["state"] not in states or type(delay) not in (int, float) or not 0 <= delay <= 10):
                    raise ValueError("Expected {state: " + " | ".join(states) + ", delay?: 0...10 seconds}")
                with self.server.fixture.condition:
                    self.server.fixture.voice_models = body["state"]
                    self.server.fixture.voice_models_delay = delay
                return self.respond(200, {"state": body["state"], "delay": delay})
            if path == "/lab/report-failures":
                if not isinstance(body, dict) or set(body) != {"count"} or type(body["count"]) is not int or not 0 <= body["count"] <= 100:
                    raise ValueError("Expected {count: 0...100}")
                with self.server.fixture.condition:
                    self.server.fixture.report_failures = body["count"]
                return self.respond(200, {"count": body["count"]})
            if path == "/lab/send-failures":
                if not isinstance(body, dict) or not {"count"} <= set(body) <= {"count", "status"} or type(body["count"]) is not int or not 0 <= body["count"] <= 100:
                    raise ValueError("Expected {count: 0...100, status?: 400...599}")
                status = body.get("status", 502)
                if type(status) is not int or not 400 <= status <= 599:
                    raise ValueError("status must be 400...599")
                with self.server.fixture.condition:
                    self.server.fixture.send_failures = body["count"]
                    self.server.fixture.send_failure_status = status
                return self.respond(200, {"count": body["count"]})
            if path == "/lab/page-failures":
                if not isinstance(body, dict) or set(body) != {"count"} or type(body["count"]) is not int or not 0 <= body["count"] <= 20:
                    raise ValueError("Expected {count: 0...20}")
                with self.server.fixture.condition:
                    self.server.fixture.page_failures = body["count"]
                return self.respond(200, {"count": body["count"]})
            if path == "/lab/folders":
                if not isinstance(body, dict) or set(body) != {"fail"} or type(body["fail"]) is not int or not 0 <= body["fail"] <= 10:
                    raise ValueError("Expected {fail: 0...10}")
                with self.server.fixture.condition:
                    self.server.fixture.folder_failures = body["fail"]
                return self.respond(200, {"fail": body["fail"]})
            if path == "/lab/folder-gone":
                if not isinstance(body, dict) or set(body) != {"directory"} or not (body["directory"] is None or isinstance(body["directory"], str)):
                    raise ValueError("Expected {directory: string or null}")
                with self.server.fixture.condition:
                    self.server.fixture.gone_folder = body["directory"]
                return self.respond(200, {"directory": body["directory"]})
            if path == "/lab/project":
                if not isinstance(body, dict) or set(body) != {"global"} or type(body["global"]) is not bool:
                    raise ValueError("Expected {global: boolean}")
                with self.server.fixture.condition:
                    self.server.fixture.global_project = body["global"]
                return self.respond(200, {"global": body["global"]})
            if path == "/lab/select":
                if not isinstance(body, dict) or set(body) != {"checkpoint"} or not isinstance(body["checkpoint"], str):
                    raise ValueError("Expected {checkpoint: string}")
                return self.respond(200, self.server.fixture.select(body["checkpoint"]))
            if path == "/lab/reply-delay":
                if not isinstance(body, dict) or set(body) != {"ms"} or type(body["ms"]) is not int or not 0 <= body["ms"] <= 180000:
                    raise ValueError("Expected {ms: 0...180000}")
                with self.server.fixture.condition:
                    self.server.fixture.reply_delay = body["ms"] / 1000
                return self.respond(200, {"replyDelayMs": body["ms"]})
            if path == "/lab/queue-tail":
                if not isinstance(body, dict) or set(body) - {"count", "promotionDelayMs", "pageDelayMs", "holdPromotion", "admissionDelayMs", "promotionIntervalMs"} or type(body.get("count")) is not int or not 0 <= body["count"] <= 100:
                    raise ValueError("Expected {count: 0...100, promotionDelayMs?: 0...30000}")
                admission = body.get("admissionDelayMs", 2000)
                if type(admission) is not int or not 0 <= admission <= 10000:
                    raise ValueError("admissionDelayMs must be 0...10000")
                delay = body.get("promotionDelayMs", 2000)
                if type(delay) is not int or not 0 <= delay <= 30000:
                    raise ValueError("promotionDelayMs must be 0...30000")
                page_delay = body.get("pageDelayMs", 0)
                if type(page_delay) is not int or not 0 <= page_delay <= 2000:
                    raise ValueError("pageDelayMs must be 0...2000")
                if type(body.get("holdPromotion", False)) is not bool:
                    raise ValueError("holdPromotion must be a boolean")
                interval = body.get("promotionIntervalMs", 0)
                if type(interval) is not int or not 0 <= interval <= 10000:
                    raise ValueError("promotionIntervalMs must be 0...10000")
                with self.server.fixture.condition:
                    self.server.fixture.queue_tail_count = body["count"]
                    self.server.fixture.queue_promotion_delay = delay / 1000
                    self.server.fixture.page_response_delay = page_delay / 1000
                    self.server.fixture.hold_promotion = body.get("holdPromotion", False)
                    self.server.fixture.queue_admission_delay = admission / 1000
                    self.server.fixture.promotion_interval = interval / 1000
                    self.server.fixture.condition.notify_all()
                return self.respond(200, {"count": body["count"]})
            if path == "/lab/idle-admission":
                if not isinstance(body, dict) or set(body) != {"ms"} or type(body["ms"]) is not int or not 0 <= body["ms"] <= 5000:
                    raise ValueError("Expected {ms: 0...5000}")
                with self.server.fixture.condition:
                    self.server.fixture.idle_admission_delay = body["ms"] / 1000
                return self.respond(200, {"ms": body["ms"]})
            if path == "/lab/live-tool":
                if not isinstance(body, dict) or set(body) - {"durationMs", "withImage", "settleSibling"} or "durationMs" not in body:
                    raise ValueError("Expected {durationMs: integer, withImage?: boolean, settleSibling?: boolean}")
                if any(type(body.get(key, False)) is not bool for key in ("withImage", "settleSibling")):
                    raise ValueError("withImage and settleSibling must be booleans")
                return self.respond(200, self.server.fixture.start_live_tool(int(body["durationMs"]), body.get("withImage", False), body.get("settleSibling", False)))
            if path == "/lab/tool-burst":
                if not isinstance(body, dict) or set(body) - {"count", "intervalMs"}:
                    raise ValueError("Expected optional count and intervalMs")
                return self.respond(200, self.server.fixture.start_tool_burst(int(body.get("count", 6)), int(body.get("intervalMs", 900))))
            if path == "/lab/outside-send":
                if not isinstance(body, dict) or set(body) - {"pageDelayMs", "thinkMs"} or any(type(body.get(key, 0)) is not int for key in ("pageDelayMs", "thinkMs")):
                    raise ValueError("Expected {pageDelayMs?: integer, thinkMs?: integer}")
                return self.respond(200, self.server.fixture.start_outside_send(body.get("pageDelayMs", 0), body.get("thinkMs", 5000)))
            if path == "/lab/delegations":
                if not isinstance(body, dict) or set(body) - {"count", "intervalMs"}:
                    raise ValueError("Expected optional count and intervalMs")
                return self.respond(200, self.server.fixture.start_delegations(int(body.get("count", 4)), int(body.get("intervalMs", 900))))
            if path == "/lab/deliver-notices":
                if body != {}:
                    raise ValueError("Expected {}")
                return self.respond(200, self.server.fixture.deliver_notices())
            if path == "/lab/viewed":
                return self.respond(200, self.server.fixture.mark_root_viewed())
            if path == "/lab/reconnect":
                return self.respond(200, self.server.fixture.drop_streams())
            if path == "/lab/catch-up":
                if not isinstance(body, dict) or set(body) not in ({"count"}, {"shape"}):
                    raise ValueError("Expected {count} or {shape}")
                return self.respond(200, self.server.fixture.catch_up(body.get("count"), body.get("shape")))
            if path == "/lab/arrivals":
                if not isinstance(body, dict) or set(body) - {"intervalMs"}:
                    raise ValueError("Expected optional intervalMs")
                return self.respond(200, self.server.fixture.start_arrivals(int(body.get("intervalMs", 700))))
            if path == "/lab/image-reply":
                if not isinstance(body, dict) or set(body) - {"partial", "extend", "count"} \
                        or not all(type(body[k]) is bool for k in body if k != "count") \
                        or ("count" in body and body["count"] not in BENTO_SHAPES):
                    raise ValueError("Expected {partial?: bool, extend?: bool, count?: 1|2|3|4|6}")
                return self.respond(200, self.server.fixture.image_reply(body.get("partial", False), body.get("extend", False), body.get("count")))
            if path == "/lab/tall-arrival":
                if body != {}:
                    raise ValueError("Expected {}")
                return self.respond(200, self.server.fixture.tall_arrival())
            if path == "/lab/browsing-update":
                if not isinstance(body, dict) or set(body) - {"target", "step"}:
                    raise ValueError("Expected optional target and step")
                return self.respond(200, self.server.fixture.browsing_update(int(body.get("target", 4)), int(body.get("step", 1))))
            if path == "/lab/showcase":
                if body != {}:
                    raise ValueError("Expected {}")
                return self.respond(200, self.server.fixture.start_showcase())
            if path == "/lab/stream-text":
                return self.respond(200, self.server.fixture.start_stream_text(body))
            if path == "/lab/time-scale":
                if not isinstance(body, dict) or set(body) != {"scale"}:
                    raise ValueError("Expected {scale: 0.05...2.0}")
                return self.respond(200, self.server.fixture.set_time_scale(body["scale"]))
            if path == "/lab/other-session":
                return self.respond(200, self.server.fixture.other_session_action(body))
            if path == "/lab/mentions":
                if not isinstance(body, dict) or set(body) != {"enabled"} or type(body["enabled"]) is not bool:
                    raise ValueError("Expected {enabled: boolean}")
                with self.server.fixture.condition:
                    self.server.fixture.serves_mentions = body["enabled"]
                return self.respond(200, {"enabled": body["enabled"]})
            if path == "/lab/session-history":
                if not isinstance(body, dict) or set(body) != {"count"} or type(body["count"]) is not int or not 0 <= body["count"] <= 500:
                    raise ValueError("Expected {count: 0...500}")
                with self.server.fixture.condition:
                    self.server.fixture.history_sessions = body["count"]
                return self.respond(200, {"count": body["count"]})
            if path == "/lab/latency":
                valid = lambda value: type(value) is int and 0 <= value <= 5000
                if not isinstance(body, dict) or not {"ms"} <= set(body) <= {"ms", "eventMs"} or not all(map(valid, body.values())):
                    raise ValueError("Expected {ms: 0...5000, eventMs?: 0...5000}")
                self.server.fixture.api_latency_ms = body["ms"]
                self.server.fixture.event_latency_ms = body.get("eventMs", 0)
                return self.respond(200, {"latencyMs": body["ms"], "eventLatencyMs": self.server.fixture.event_latency_ms})
            if path == "/lab/auth":
                if not isinstance(body, dict) or set(body) != {"reject"} or type(body["reject"]) is not bool:
                    raise ValueError("Expected {reject: bool}")
                with self.server.fixture.condition:
                    self.server.fixture.rejects_auth = body["reject"]
                    self.server.fixture.condition.notify_all()
                return self.respond(200, {"rejectsAuth": body["reject"]})
            if path == "/lab/shell-glyph":
                if body != {}:
                    raise ValueError("Expected {}")
                return self.respond(200, self.server.fixture.start_shell_glyph())
            if path == "/lab/turn":
                if not isinstance(body, dict) or set(body) - {"intervalMs"}:
                    raise ValueError("Expected optional intervalMs")
                return self.respond(200, self.server.fixture.start_turn(int(body.get("intervalMs", 800))))
            if path == "/lab/table-stream":
                if not isinstance(body, dict) or set(body) - {"intervalMs", "wide", "text"}:
                    raise ValueError("Expected optional intervalMs, wide and text")
                if type(body.get("wide", False)) is not bool:
                    raise ValueError("wide must be a boolean")
                replay_text = body.get("text")
                if replay_text is not None and (not isinstance(replay_text, str) or not 0 < len(replay_text) <= 32000):
                    raise ValueError("text must contain 1...32000 characters")
                return self.respond(200, self.server.fixture.start_table_stream(int(body.get("intervalMs", 1200)), body.get("wide", False), replay_text))
            if not isinstance(body, dict) or set(body) - {"durationMs", "intervalMs"}:
                raise ValueError("Expected optional durationMs and intervalMs")
            self.respond(200, self.server.fixture.start_window_stream(
                int(body.get("durationMs", 5000)), int(body.get("intervalMs", 100))))
        except (ValueError, UnicodeDecodeError) as error:
            self.respond(400, {"error": str(error)})


def server(port):
    result = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    result.daemon_threads = True
    # The `images` checkpoint's renders take about a second each to make;
    # made now, a read's time is only what a test asks for.
    threading.Thread(
        target=lambda: [lab_photo(*spec) for spec in [*LAB_IMAGES.values(), LAB_OUTSIDE_IMAGE[1]]], daemon=True
    ).start()
    result.fixture = Fixture()
    result.fixture.port = port
    result.live = LiveView()
    return result


def request(port, checkpoint=None):
    base = f"http://127.0.0.1:{port}"
    # Prove target identity before writing; never send control to a real server.
    with urlopen(base + "/lab/state", timeout=5) as response:
        state = json.load(response)
    if state.get("lab") != "session-rendering-v1":
        raise ValueError("Target is not a session-rendering lab")
    if checkpoint is not None:
        with urlopen(Request(base + "/lab/select", data=json.dumps({"checkpoint": checkpoint}).encode(), headers={"Content-Type": "application/json"}), timeout=5) as response:
            state = json.load(response)
    return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=4110)
    sub = parser.add_subparsers(dest="command", required=True)
    serve = sub.add_parser("serve", help="Serve fixture and browser checkpoint controller")
    serve.add_argument("--device", help="Simulator UDID the playground panel's appearance buttons change")
    serve.add_argument("--checkpoint", choices=KEYS, help="Initial checkpoint")
    serve.add_argument("--replay", help="Path to a sanitized workload recording JSON to replay")
    serve.add_argument("--speed", type=float, default=1.0, help="Replay speed multiplier (e.g. 0.5, 1, 2, 4)")
    serve.add_argument("--loop", action="store_true", help="Loop the workload recording continuously")
    serve.add_argument("--no-autostart", action="store_true", help="Load the recording at t=0 without starting the stream until /lab/replay")
    sub.add_parser("list", help="List available checkpoints")
    sub.add_parser("state", help="Read current checkpoint and request receipts as JSON")
    select = sub.add_parser("show", help="Render a checkpoint")
    select.add_argument("checkpoint", choices=KEYS)
    sub.add_parser("next", help="Advance one checkpoint")
    replay_cmd = sub.add_parser("replay", help="Start, stop, or reset workload replay on a running lab server")
    replay_cmd.add_argument("file", nargs="?", help="Optional workload recording JSON path")
    replay_cmd.add_argument("--speed", type=float, default=1.0, help="Replay speed multiplier (0.5, 1, 2, 4)")
    replay_cmd.add_argument("--loop", action="store_true", help="Loop the recording continuously")
    replay_cmd.add_argument("--action", choices=("start", "stop", "reset"), default="start")
    window_stream = sub.add_parser("window-stream", help="Grow the last assistant message in 100ms increments")
    window_stream.add_argument("--duration", type=float, default=5.0)
    window_stream.add_argument("--interval-ms", type=int, default=100)
    launch = sub.add_parser("open", help="Launch the installed app on the specified simulator")
    launch.add_argument("--device", required=True, help="Explicit simulator UDID")
    capture = sub.add_parser("capture", help="Save simulator PNG plus checkpoint metadata")
    capture.add_argument("--device", required=True)
    capture.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.command == "list":
        print(json.dumps(STEPS, indent=2))
        return
    if args.command == "serve":
        instance = server(args.port)
        instance.fixture.device = args.device
        if args.replay or args.checkpoint == "replay":
            instance.fixture.control_replay({
                **({"file": args.replay} if args.replay else {}),
                "speed": args.speed,
                "loop": args.loop,
                "action": "reset" if args.no_autostart else "start",
            })
        elif args.checkpoint:
            instance.fixture.select(args.checkpoint)
        print(f"Session lab: http://127.0.0.1:{instance.server_port} (Ctrl-C to stop)", flush=True)
        # A detached lab is stopped with SIGTERM; either way the live view stops with it.
        def interrupt(*_):
            raise KeyboardInterrupt
        signal.signal(signal.SIGTERM, interrupt)
        try:
            instance.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            instance.live.stop()
            instance.server_close()
        return
    state = request(args.port, args.checkpoint if args.command == "show" else None)
    if args.command == "next":
        state = request(args.port, KEYS[min(state["index"] + 1, len(KEYS) - 1)])
    if args.command == "replay":
        base = f"http://127.0.0.1:{args.port}"
        payload = {"speed": args.speed, "loop": args.loop, "action": args.action}
        if args.file:
            payload["file"] = str(Path(args.file).expanduser().resolve())
        with urlopen(Request(base + "/lab/replay", data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"}), timeout=5) as response:
            state = json.load(response)
    if args.command == "window-stream":
        base = f"http://127.0.0.1:{args.port}"
        payload = {"durationMs": int(args.duration * 1000), "intervalMs": args.interval_ms}
        with urlopen(Request(base + "/lab/window-stream", data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"}), timeout=5) as response:
            state = json.load(response)
    if args.command == "open":
        base = f"http://127.0.0.1:{args.port}"
        subprocess.run(["xcrun", "simctl", "launch", args.device, "ai.opencode.mobilecode"], check=True)
        print(f"App launched. Enter {base} manually with an empty password, then select ‘Session rendering lab’.")
        return
    if args.command == "capture":
        if args.output.exists() or args.output.with_suffix(".json").exists():
            raise ValueError("Capture already exists; choose a new output path")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["xcrun", "simctl", "io", args.device, "screenshot", str(args.output)], check=True)
        state["simulatorID"] = args.device
        state["sourceRevision"] = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=Path(__file__).resolve().parent.parent, text=True).strip()
        state["sourceDirty"] = bool(subprocess.check_output(["git", "status", "--porcelain"], cwd=Path(__file__).resolve().parent.parent, text=True).strip())
        args.output.with_suffix(".json").write_text(json.dumps(state, indent=2) + "\n")
    print(json.dumps(state, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
