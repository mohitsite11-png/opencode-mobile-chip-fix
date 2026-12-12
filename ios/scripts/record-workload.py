#!/usr/bin/env python3
"""Read-only workload recorder and privacy sanitizer for OpenCode V2.

Connects to the local managed `opencode2` service (read-only: GET requests and
SSE subscription only, never mutating sessions, sending prompts, or fanning out
location-scoped reads), sanitizes all text, paths, commands, model names, and
IDs in memory BEFORE writing to disk, and saves the replayable recording plus
workload shape statistics under ~/code/home/artifacts/workload-recordings/.

Usage:
    python3 scripts/record-workload.py --duration 1200 \
      --output ~/code/home/artifacts/workload-recordings/live-20m.json
    python3 scripts/record-workload.py --synthetic \
      --output perf/fixtures/workload-sample.json
"""

import argparse
import base64
import collections
import copy
import hashlib
import json
import math
import os
import pathlib
import re
import signal
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib

DEFAULT_OUTPUT_DIR = pathlib.Path("~/code/home/artifacts/workload-recordings").expanduser()
SERVICE_STATE_PATH = pathlib.Path("~/.local/state/opencode/service.json").expanduser()
ATTENTION_DIRECTORY_LIMIT = 8
HOT_ROOT_LIMIT = 18

# Fictional model catalog matching scripts/session-lab.py PICKER_MODELS.
FICTIONAL_MODELS = [
    {"id": "cirrus-4", "modelID": "cirrus-4", "providerID": "opencode", "name": "Cirrus 4",
     "variants": ["low", "medium", "high", "max"], "context": 400_000},
    {"id": "cirrus-4-mini", "modelID": "cirrus-4-mini", "providerID": "opencode", "name": "Cirrus 4 Mini",
     "variants": ["low", "medium", "high"], "context": 400_000},
    {"id": "basalt-pro", "modelID": "basalt-pro", "providerID": "opencode", "name": "Basalt Pro",
     "variants": ["low", "medium", "high"], "context": 400_000},
    {"id": "ember-3", "modelID": "ember-3", "providerID": "opencode", "name": "Ember 3",
     "variants": ["minimal", "low", "medium", "high", "xhigh"], "context": 400_000},
    {"id": "quill-coder", "modelID": "quill-coder", "providerID": "opencode", "name": "Quill Coder",
     "variants": ["low", "medium", "high"], "context": 400_000},
    {"id": "lumen-r1", "modelID": "lumen-r1", "providerID": "halcyon", "name": "Lumen R1",
     "variants": ["low", "high"], "context": 400_000},
    {"id": "tundra-70b", "modelID": "tundra-70b", "providerID": "openrouter", "name": "Tundra 70B",
     "variants": [], "context": 200_000},
    {"id": "wren-2", "modelID": "wren-2", "providerID": "halcyon", "name": "Wren 2",
     "variants": [], "context": 200_000},
]

# Safe syntax/language tokens preserved on code fences and syntax-highlighted blocks.
SAFE_CODE_LANGS = {
    "swift", "python", "py", "ts", "tsx", "js", "jsx", "json", "sh", "bash", "zsh",
    "diff", "patch", "html", "css", "md", "markdown", "yaml", "yml", "toml", "sql",
    "rust", "rs", "go", "c", "cpp", "objc", "mermaid", "text", "txt", "xml",
}

SAFE_SYNTAX_KEYWORDS = {
    "import", "func", "let", "var", "struct", "class", "enum", "protocol", "extension",
    "return", "if", "else", "for", "while", "in", "switch", "case", "default", "break",
    "continue", "guard", "defer", "async", "await", "try", "catch", "throw", "throws",
    "private", "public", "internal", "static", "final", "nonisolated", "mutating",
    "true", "false", "nil", "null", "self", "super", "init", "deinit", "def", "from",
    "const", "function", "export", "type", "interface", "void", "Int", "String", "Bool",
    "Double", "CGFloat", "Data", "Date", "URL", "Set", "Array", "Dictionary", "View",
}

# Hardcoded dictionary of safe neutral words grouped by length for structure-preserving sanitization.
WORD_BANK_RAW = [
    "a", "i", "x", "y", "n", "k", "t",
    "to", "in", "on", "at", "by", "of", "or", "is", "it", "as", "be", "do", "ok", "id", "up",
    "the", "and", "for", "are", "but", "not", "all", "can", "had", "has", "one", "our", "out",
    "row", "run", "set", "map", "key", "bar", "top", "end", "new", "old", "gap", "box", "log",
    "that", "with", "from", "this", "will", "have", "more", "when", "some", "time", "very",
    "view", "cell", "list", "item", "page", "card", "pill", "dock", "menu", "icon", "text",
    "code", "tool", "call", "step", "turn", "pass", "test", "sync", "load", "read", "send",
    "state", "frame", "layer", "panel", "sheet", "group", "table", "block", "field", "label",
    "title", "model", "event", "batch", "delta", "queue", "steer", "shell", "agent", "draft",
    "width", "inset", "scale", "point", "pixel", "color", "theme", "style", "clock", "timer",
    "spring", "motion", "scroll", "header", "footer", "button", "toggle", "picker", "status",
    "output", "result", "metric", "buffer", "window", "offset", "anchor", "target", "action",
    "drawer", "folder", "server", "stream", "render", "update", "layout", "bounds", "margin",
    "session", "message", "history", "summary", "section", "content", "request", "project",
    "preview", "gallery", "collage", "divider", "counter", "measure", "profile", "fixture",
    "subagent", "composer", "timeline", "snapshot", "response", "activity", "progress",
    "viewport", "baseline", "position", "duration", "interval", "throttle", "callback",
    "workspace", "directory", "animation", "indicator", "highlight", "selection", "alignment",
    "transition", "disclosure", "appearance", "connection", "navigation", "background",
    "measurement", "placeholder", "integration", "interaction", "diagnostics", "performance",
    "configuration", "accessibility", "reconciliation", "implementation", "transformation",
]

WORDS_BY_LEN = collections.defaultdict(list)
for _w in WORD_BANK_RAW:
    WORDS_BY_LEN[len(_w)].append(_w)

SAFE_AGENTS = ("build", "explore", "general", "plan", "qa", "review")
SAFE_TOOLS = {
    "shell", "bash", "read", "edit", "write", "grep", "glob", "subagent", "question",
    "execute", "skill", "webfetch", "websearch", "todowrite", "todoread", "fixture",
}
SAFE_FILE_EXTENSIONS = {
    ".swift", ".py", ".ts", ".tsx", ".js", ".json", ".md", ".sh", ".yml", ".yaml",
    ".html", ".css", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf", ".mp4", ".mov",
    ".m4a", ".txt", ".log", ".lock", ".toml", ".sql", ".rs", ".go", ".m", ".h",
}
ID_PREFIX_RE = re.compile(r"^(ses|msg|prt|call|toolu|sh|frm|per|prj|req|run)_([0-9a-fA-F]{12})([A-Za-z0-9_-]+)$")
GENERIC_ID_RE = re.compile(r"^(ses|msg|prt|call|toolu|sh|frm|per|prj|req|run)_([A-Za-z0-9_-]+)$")
URL_RE = re.compile(r"https?://[^\s)\]>\"'`]+")
TOKEN_OR_URL_RE = re.compile(r"(https?://[^\s)\]>\"'`]+)|(\[[xX]\](?=\s))|([A-Za-z0-9]+)")


def synthetic_png_data_uri(seed=0):
    """Small deterministic RGBA PNG data URI so no real screenshot bytes touch disk."""
    width, height = 96, 72
    palette = (
        (55, 98, 190),
        (211, 132, 50),
        (56, 157, 123),
        (154, 94, 174),
    )
    base = palette[seed % len(palette)]
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            shade = 24 if ((x // 16 + y // 16) % 2) else 0
            raw.extend((
                min(255, base[0] + shade),
                min(255, base[1] + shade),
                min(255, base[2] + shade),
                255,
            ))

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes(raw)))
        + chunk(b"IEND", b"")
    )
    return "data:image/png;base64," + base64.b64encode(png).decode("ascii")


SYNTHETIC_IMAGE_URIS = [synthetic_png_data_uri(i) for i in range(4)]


class WorkloadSanitizer:
    """Deterministic, structure-preserving privacy sanitizer.

    Replaces all user/assistant prose, tool inputs/outputs, commands, paths,
    titles, model names, and IDs in memory before any bytes are written to disk.
    """

    def __init__(self, salt=None):
        self.salt = (salt or os.urandom(16).hex()).encode("utf-8")
        self.lock = threading.RLock()
        self.id_map = {}
        self.reverse_id_map = {}
        self.id_counters = collections.Counter()
        self.dir_map = {}
        self.path_component_map = {}
        self.model_map = {}
        self.provider_map = {}
        # Track streaming message parts so sanitized deltas concatenate to the
        # exact same string as sanitized text.ended / REST message content.
        self.part_accumulators = {}

    def _hash_int(self, text):
        digest = hashlib.blake2b(text.encode("utf-8", errors="replace"), key=self.salt[:32], digest_size=8).digest()
        return int.from_bytes(digest, "big")

    def map_id(self, raw_id, default_prefix="id"):
        if not isinstance(raw_id, str) or not raw_id:
            return raw_id
        if raw_id == "null" or raw_id == "global":
            return raw_id
        with self.lock:
            if raw_id in self.id_map:
                return self.id_map[raw_id]
            m = ID_PREFIX_RE.match(raw_id)
            if m:
                prefix, hex_ts, suffix = m.groups()
                self.id_counters[prefix] += 1
                idx = self.id_counters[prefix]
                tag = f"Rpl{idx:05d}"
                if len(tag) < len(suffix):
                    pad = "x" * (len(suffix) - len(tag))
                    tag = tag + pad
                else:
                    tag = tag[:max(6, len(suffix))]
                mapped = f"{prefix}_{hex_ts}{tag}"
            else:
                m2 = GENERIC_ID_RE.match(raw_id)
                prefix = m2.group(1) if m2 else default_prefix
                self.id_counters[prefix] += 1
                idx = self.id_counters[prefix]
                mapped = f"{prefix}_replay_{idx:05d}"
            self.id_map[raw_id] = mapped
            self.reverse_id_map[mapped] = raw_id
            return mapped

    def map_model_ref(self, model_obj):
        if not isinstance(model_obj, dict):
            return {"id": "cirrus-4", "providerID": "opencode"}
        raw_id = str(model_obj.get("id") or model_obj.get("modelID") or "default")
        raw_provider = str(model_obj.get("providerID") or "opencode")
        key = f"{raw_provider}/{raw_id}"
        with self.lock:
            if key not in self.model_map:
                choice = FICTIONAL_MODELS[len(self.model_map) % len(FICTIONAL_MODELS)]
                self.model_map[key] = choice
            choice = self.model_map[key]
        result = {"id": choice["id"], "providerID": choice["providerID"]}
        variant = model_obj.get("variant")
        if isinstance(variant, str) and variant in ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"):
            result["variant"] = variant
        return result

    def map_directory(self, raw_dir):
        if not isinstance(raw_dir, str) or not raw_dir:
            return "/fixture/workspace/project-01"
        with self.lock:
            if raw_dir in self.dir_map:
                return self.dir_map[raw_dir]
            idx = len(self.dir_map) + 1
            mapped = f"/fixture/workspace/project-{idx:02d}"
            self.dir_map[raw_dir] = mapped
            return mapped

    def map_path(self, raw_path):
        if not isinstance(raw_path, str) or not raw_path:
            return raw_path
        with self.lock:
            for raw_dir, mapped_dir in sorted(self.dir_map.items(), key=lambda kv: -len(kv[0])):
                if raw_path == raw_dir:
                    return mapped_dir
                if raw_path.startswith(raw_dir + "/"):
                    rel = raw_path[len(raw_dir) + 1:]
                    return mapped_dir + "/" + self._map_relative_path(rel)
            if raw_path.startswith("/") or raw_path.startswith("~"):
                rel = raw_path.lstrip("~/")
                return "/fixture/workspace/" + self._map_relative_path(rel)
            return self._map_relative_path(raw_path)

    def _map_relative_path(self, rel):
        parts = [p for p in rel.split("/") if p]
        out = []
        for i, part in enumerate(parts):
            if part in (".", "..", "src", "docs", "scripts", "tests", "packages", "OpenCode"):
                out.append(part)
                continue
            is_last = i == len(parts) - 1
            base, ext = os.path.splitext(part)
            ext_lower = ext.lower() if ext.lower() in SAFE_FILE_EXTENSIONS else (".txt" if ext else "")
            with self.lock:
                key = (is_last, part)
                if key not in self.path_component_map:
                    n = len(self.path_component_map) + 1
                    if is_last and ext_lower:
                        self.path_component_map[key] = f"File{n:03d}{ext_lower}"
                    else:
                        self.path_component_map[key] = f"module-{n:02d}"
                out.append(self.path_component_map[key])
        return "/".join(out) if out else "File001.swift"

    def _replacement_word(self, word, preserve_syntax=False):
        if not word:
            return word
        if preserve_syntax and (word in SAFE_SYNTAX_KEYWORDS or word.lower() in SAFE_CODE_LANGS):
            return word
        if word.isdigit():
            # Preserve digit count deterministically.
            h = self._hash_int(word)
            digits = "".join(str((h >> (3 * i)) % 10) for i in range(len(word)))
            if len(digits) > 1 and digits[0] == "0":
                digits = "1" + digits[1:]
            return digits
        length = len(word)
        h = self._hash_int(word)
        candidates = WORDS_BY_LEN.get(length)
        if candidates:
            chosen = candidates[h % len(candidates)]
        else:
            # Build a compound token of the exact same length.
            pieces = []
            rem = length
            step = 0
            while rem > 0:
                take = min(rem, 7 if rem >= 7 else rem)
                bank = WORDS_BY_LEN.get(take) or ["a" * take]
                pieces.append(bank[(h + step * 31) % len(bank)])
                rem -= take
                step += 1
            chosen = "".join(pieces)[:length]
        if word.isupper():
            return chosen.upper()
        if word[0].isupper():
            return chosen[0].upper() + chosen[1:]
        return chosen

    def _sanitize_url(self, url):
        target_len = len(url)
        prefix = "https://example.com/"
        if target_len <= len(prefix):
            return prefix[:target_len]
        h = self._hash_int(url)
        slug = f"doc-{h % 10000:04d}/item"
        padded = (prefix + slug + "-section-notes-reference-guide")[:target_len]
        if len(padded) < target_len:
            padded += "x" * (target_len - len(padded))
        return padded

    def sanitize_text(self, text, preserve_syntax=False):
        """Replaces prose/code words with deterministic same-length placeholders
        while preserving Markdown structure, line breaks, tables, lists, code
        fences, and emojis."""
        if not isinstance(text, str) or not text:
            return text
        if text in (
            "The user declined this tool call",
            "The user dismissed this question",
            "Image read successfully",
        ):
            return text
        if text.startswith("You are a subagent spawned by another session."):
            preamble = "You are a subagent spawned by another session."
            return preamble + self.sanitize_text(text[len(preamble):], preserve_syntax=preserve_syntax)
        if text.startswith("Voice delegation"):
            nl = text.find("\n")
            if nl != -1:
                header = text[:nl]
                try:
                    payload = json.loads(text[nl + 1:])
                    if isinstance(payload, dict):
                        sanitized_payload = {}
                        for k, v in payload.items():
                            if k == "instruction" and isinstance(v, str):
                                sanitized_payload[k] = self.sanitize_text(v)
                            elif k == "voice" and isinstance(v, str):
                                sanitized_payload[k] = self.sanitize_text(v)
                            elif k == "transcript_delta" and isinstance(v, list):
                                sanitized_payload[k] = [
                                    ("user: " + self.sanitize_text(item[6:])) if isinstance(item, str) and item.startswith("user: ")
                                    else self.sanitize_text(str(item))
                                    for item in v
                                ]
                            else:
                                sanitized_payload[k] = self.sanitize_text(str(v)) if isinstance(v, str) else v
                        return header + "\n" + json.dumps(sanitized_payload, indent=2)
                except ValueError:
                    pass

        lines = text.split("\n")
        out_lines = []
        in_fence = False
        in_mermaid = False
        mermaid_lines = 0

        for line in lines:
            stripped = line.strip()
            if stripped.startswith("```"):
                lang = stripped[3:].strip().lower()
                if not in_fence:
                    in_fence = True
                    in_mermaid = lang == "mermaid"
                    mermaid_lines = 0
                    safe_lang = lang if lang in SAFE_CODE_LANGS else ("swift" if lang else "")
                    indent = line[:len(line) - len(line.lstrip())]
                    out_lines.append(f"{indent}```{safe_lang}")
                else:
                    in_fence = False
                    in_mermaid = False
                    indent = line[:len(line) - len(line.lstrip())]
                    out_lines.append(f"{indent}```")
                continue

            if in_mermaid:
                mermaid_lines += 1
                if mermaid_lines == 1:
                    out_lines.append("flowchart LR")
                else:
                    out_lines.append(f"  N{mermaid_lines - 1}[Step {mermaid_lines - 1}] --> N{mermaid_lines}[Step {mermaid_lines}]")
                continue

            # Replace URLs, preserve [x] task markers, and replace word runs in one pass.
            is_code = in_fence or preserve_syntax
            def _replace_match(m):
                if m.group(1) is not None:
                    return self._sanitize_url(m.group(1))
                if m.group(2) is not None:
                    return m.group(2)
                return self._replacement_word(m.group(3), preserve_syntax=is_code)
            line_clean = TOKEN_OR_URL_RE.sub(_replace_match, line)
            out_lines.append(line_clean)

        return "\n".join(out_lines)

    def sanitize_command(self, command):
        if not isinstance(command, str) or not command:
            return "swift test --filter TranscriptTests"
        lines = command.splitlines()
        first = self.sanitize_text(lines[0], preserve_syntax=True)
        if len(lines) == 1:
            return first
        rest = [self.sanitize_text(line, preserve_syntax=True) for line in lines[1:]]
        return "\n".join([first] + rest)

    def sanitize_tool_input(self, tool_name, raw_input):
        if not isinstance(raw_input, dict):
            if isinstance(raw_input, str):
                return self.sanitize_text(raw_input, preserve_syntax=True)
            return raw_input
        out = {}
        for k, v in raw_input.items():
            if k in ("path", "filePath", "file_path", "cwd", "directory", "workdir") and isinstance(v, str):
                out[k] = self.map_path(v)
            elif k == "command" and isinstance(v, str):
                out[k] = self.sanitize_command(v)
            elif k == "code" and isinstance(v, str):
                out[k] = "await tools.workspace.inspect({ limit: 10 });\n" + self.sanitize_text(v, preserve_syntax=True)
            elif k == "agent" and isinstance(v, str):
                out[k] = v if v in SAFE_AGENTS else "explore"
            elif k == "questions" and isinstance(v, list):
                out[k] = [self._sanitize_question_prompt(q) for q in v if isinstance(q, dict)]
            elif isinstance(v, str):
                out[k] = self.sanitize_text(v)
            elif isinstance(v, list):
                out[k] = [self.map_path(x) if k in ("paths", "files", "images") and isinstance(x, str)
                          else self.sanitize_tool_input(tool_name, x) for x in v]
            elif isinstance(v, dict):
                out[k] = self.sanitize_tool_input(tool_name, v)
            else:
                out[k] = v
        return out

    def _sanitize_question_prompt(self, prompt):
        out = {}
        for k, v in prompt.items():
            if k in ("header", "question", "title", "description") and isinstance(v, str):
                out[k] = self.sanitize_text(v)
            elif k == "options" and isinstance(v, list):
                opts = []
                for opt in v:
                    if isinstance(opt, dict):
                        o = dict(opt)
                        for ok in ("label", "value", "description"):
                            if isinstance(o.get(ok), str):
                                o[ok] = self.sanitize_text(o[ok])
                        opts.append(o)
                out[k] = opts
            else:
                out[k] = v
        return out

    def sanitize_metadata(self, metadata):
        if not isinstance(metadata, dict):
            return {}
        out = {}
        for k, v in metadata.items():
            if k in ("source", "state", "status", "delivery", "outcome"):
                out[k] = v
            elif k == "agent" and isinstance(v, str):
                out[k] = v if v in SAFE_AGENTS else "explore"
            elif k in ("sessionID", "childID", "parentID", "originSessionID") and isinstance(v, str):
                out[k] = self.map_id(v, "ses")
            elif k == "shellID" and isinstance(v, str):
                out[k] = self.map_id(v, "sh")
            elif k in ("messageID", "assistantMessageID") and isinstance(v, str):
                out[k] = self.map_id(v, "msg")
            elif k == "anomaly.session" and isinstance(v, dict):
                inner = {}
                if isinstance(v.get("originSessionID"), str):
                    inner["originSessionID"] = self.map_id(v["originSessionID"], "ses")
                out[k] = inner
            elif k == "notification":
                # Strip callback URLs and tokens completely.
                if isinstance(v, dict) and v.get("always") is True:
                    out[k] = {"always": True}
            elif k == "answers" and isinstance(v, list):
                out[k] = [
                    [self.sanitize_text(ans) for ans in group if isinstance(ans, str)]
                    if isinstance(group, list) else []
                    for group in v
                ]
            elif k == "attachments" and isinstance(v, list):
                atts = []
                for att in v:
                    if isinstance(att, dict):
                        mapped_path = self.map_path(att.get("path", "file.txt"))
                        atts.append({
                            "name": os.path.basename(mapped_path),
                            "mime": att.get("mime", "text/plain"),
                            "path": mapped_path,
                        })
                out[k] = atts
            elif k == "files" and isinstance(v, list):
                files = []
                for f in v:
                    if isinstance(f, dict):
                        entry = {}
                        if isinstance(f.get("file"), str):
                            entry["file"] = self.map_path(f["file"])
                        if isinstance(f.get("patch"), str):
                            entry["patch"] = self.sanitize_text(f["patch"], preserve_syntax=True)
                        for fk in ("additions", "deletions", "status"):
                            if fk in f:
                                entry[fk] = f[fk]
                        files.append(entry)
                out[k] = files
            elif k in ("exit", "timeout", "background", "truncated"):
                out[k] = v
            elif isinstance(v, str):
                out[k] = self.sanitize_text(v)
            elif isinstance(v, (int, float, bool)) or v is None:
                out[k] = v
            elif isinstance(v, dict):
                out[k] = self.sanitize_metadata(v)
        return out

    def sanitize_project(self, project):
        if not isinstance(project, dict):
            return project
        pid = self.map_id(project.get("id", "prj_default"), "prj")
        canonical = self.map_directory(project.get("canonical") or project.get("directory") or "/fixture/workspace/project")
        name = os.path.basename(canonical)
        return {
            "id": pid,
            "canonical": canonical,
            "name": name,
            "time": project.get("time") or {"created": 1789440000000},
            "sandboxes": [],
        }

    def sanitize_session(self, session):
        if not isinstance(session, dict):
            return session
        sid = self.map_id(session.get("id", "ses_default"), "ses")
        loc_dir = ((session.get("location") or {}).get("directory")
                   or session.get("directory")
                   or "/fixture/workspace/project-01")
        mapped_dir = self.map_directory(loc_dir)
        pid = self.map_id(session.get("projectID", "prj_default"), "prj")
        out = {
            "id": sid,
            "projectID": pid,
            "title": self.sanitize_text(session.get("title") or "Session") if session.get("title") else "Untitled session",
            "time": copy.deepcopy(session.get("time") or {"updated": int(time.time() * 1000)}),
            "location": {"directory": mapped_dir},
        }
        if session.get("parentID"):
            out["parentID"] = self.map_id(session["parentID"], "ses")
        if session.get("agent"):
            agent = session["agent"]
            out["agent"] = agent if agent in SAFE_AGENTS else "build"
        if session.get("model"):
            out["model"] = self.map_model_ref(session["model"])
        if isinstance(session.get("cost"), (int, float)):
            out["cost"] = session["cost"]
        if isinstance(session.get("tokens"), dict):
            out["tokens"] = copy.deepcopy(session["tokens"])
        if isinstance(session.get("revert"), dict) and session["revert"].get("messageID"):
            out["revert"] = {"messageID": self.map_id(session["revert"]["messageID"], "msg")}
        if isinstance(session.get("metadata"), dict):
            out["metadata"] = self.sanitize_metadata(session["metadata"])
        return out

    def sanitize_tool_content_list(self, content_list):
        if not isinstance(content_list, list):
            return []
        out = []
        img_idx = 0
        for part in content_list:
            if not isinstance(part, dict):
                continue
            ptype = part.get("type")
            if ptype == "text":
                out.append({
                    "type": "text",
                    "text": self.sanitize_text(part.get("text") or "", preserve_syntax=True),
                })
            elif ptype == "file":
                mime = part.get("mime") or "image/png"
                if mime.startswith("image/"):
                    out.append({
                        "type": "file",
                        "mime": "image/png",
                        "name": f"preview-{img_idx + 1}.png",
                        "uri": SYNTHETIC_IMAGE_URIS[img_idx % len(SYNTHETIC_IMAGE_URIS)],
                    })
                    img_idx += 1
        return out

    def sanitize_message(self, message):
        if not isinstance(message, dict):
            return message
        mid = self.map_id(message.get("id", "msg_default"), "msg")
        mtype = message.get("type", "assistant")
        out = {"id": mid, "type": mtype}
        if isinstance(message.get("time"), dict):
            out["time"] = copy.deepcopy(message["time"])
        if isinstance(message.get("metadata"), dict):
            out["metadata"] = self.sanitize_metadata(message["metadata"])
        if isinstance(message.get("tokens"), dict):
            out["tokens"] = copy.deepcopy(message["tokens"])
        if isinstance(message.get("cost"), (int, float)):
            out["cost"] = message["cost"]
        if isinstance(message.get("model"), dict):
            out["model"] = self.map_model_ref(message["model"])
        if isinstance(message.get("previous"), dict):
            out["previous"] = self.map_model_ref(message["previous"])
        if isinstance(message.get("agent"), str):
            out["agent"] = message["agent"] if message["agent"] in SAFE_AGENTS else "build"
        if isinstance(message.get("status"), str):
            out["status"] = message["status"]
        if isinstance(message.get("outcome"), str):
            out["outcome"] = message["outcome"]
        if isinstance(message.get("exit"), int):
            out["exit"] = message["exit"]
        if isinstance(message.get("shellID"), str):
            out["shellID"] = self.map_id(message["shellID"], "sh")
        if isinstance(message.get("command"), str):
            out["command"] = self.sanitize_command(message["command"])
        if isinstance(message.get("output"), dict) and isinstance(message["output"].get("output"), str):
            out["output"] = {"output": self.sanitize_text(message["output"]["output"], preserve_syntax=True)}
        if isinstance(message.get("name"), str):
            out["name"] = self.sanitize_text(message["name"])
        if isinstance(message.get("description"), str):
            out["description"] = self.sanitize_text(message["description"])
        if isinstance(message.get("summary"), str):
            out["summary"] = self.sanitize_text(message["summary"])
        if "providerContext" in message and message["providerContext"] is not None:
            out["providerContext"] = {"compacted": True}
        if isinstance(message.get("error"), dict):
            err = message["error"]
            out["error"] = {
                "type": err.get("type") or "provider",
                "message": self.sanitize_text(err.get("message") or "Operation failed"),
                **({"status": err["status"]} if isinstance(err.get("status"), int) else {}),
            }
        if isinstance(message.get("retry"), dict):
            r = message["retry"]
            out["retry"] = {
                "attempt": r.get("attempt", 1),
                "at": r.get("at", int(time.time() * 1000) + 5000),
                "error": {
                    "type": (r.get("error") or {}).get("type") or "rate_limit",
                    "message": self.sanitize_text(((r.get("error") or {}).get("message")) or "Rate limit reached"),
                },
            }
        if isinstance(message.get("text"), str):
            out["text"] = self.sanitize_text(message["text"])
        if isinstance(message.get("files"), list):
            san_files = []
            for idx, f in enumerate(message["files"]):
                if not isinstance(f, dict):
                    continue
                mime = f.get("mime") or "image/png"
                if mime.startswith("image/"):
                    uri = SYNTHETIC_IMAGE_URIS[idx % len(SYNTHETIC_IMAGE_URIS)]
                    b64 = uri.split(",", 1)[1]
                    san_files.append({
                        "mime": "image/png",
                        "data": b64,
                        "name": f"image-{idx + 1}.png",
                        "source": {"type": "inline"},
                    })
                elif mime.startswith("text/"):
                    raw_bytes = b""
                    if isinstance(f.get("data"), str):
                        try:
                            raw_bytes = base64.b64decode(f["data"])
                        except Exception:
                            raw_bytes = b"Pasted text content\n" * 16
                    san_txt = self.sanitize_text(raw_bytes.decode("utf-8", errors="replace"), preserve_syntax=True)
                    san_files.append({
                        "mime": "text/plain",
                        "data": base64.b64encode(san_txt.encode("utf-8")).decode("ascii"),
                        "name": "Pasted Text",
                        "source": {"type": "inline"},
                    })
            if san_files:
                out["files"] = san_files

        if isinstance(message.get("content"), list):
            parts = []
            text_ordinal = 0
            for part in message["content"]:
                if not isinstance(part, dict):
                    continue
                ptype = part.get("type")
                if ptype == "text":
                    key = (mid, "text", text_ordinal)
                    text_ordinal += 1
                    raw_txt = part.get("text") or ""
                    with self.lock:
                        streamed = self.part_accumulators.get(key)
                    if streamed and len(streamed) == len(raw_txt):
                        san_txt = streamed
                    else:
                        san_txt = self.sanitize_text(raw_txt)
                    parts.append({"type": "text", "text": san_txt})
                elif ptype == "reasoning":
                    parts.append({"type": "reasoning", "text": self.sanitize_text(part.get("text") or "")})
                elif ptype == "tool":
                    call_id = self.map_id(part.get("id") or "call_default", "call")
                    raw_name = part.get("name") or "shell"
                    tname = raw_name if raw_name in SAFE_TOOLS else "shell"
                    state = part.get("state") or {}
                    san_state = {
                        "status": state.get("status") or "completed",
                        "input": self.sanitize_tool_input(tname, state.get("input") or {}),
                        "content": self.sanitize_tool_content_list(state.get("content") or []),
                        "metadata": self.sanitize_metadata(state.get("metadata") or {}),
                    }
                    if isinstance(state.get("error"), dict):
                        san_state["error"] = {
                            "type": state["error"].get("type") or "tool.execution",
                            "message": self.sanitize_text(state["error"].get("message") or "Tool failed"),
                        }
                    tpart = {
                        "type": "tool",
                        "id": call_id,
                        "name": tname,
                        "state": san_state,
                    }
                    if isinstance(part.get("time"), dict):
                        tpart["time"] = copy.deepcopy(part["time"])
                    parts.append(tpart)
            out["content"] = parts
        return out

    def sanitize_inbox_item(self, item):
        if not isinstance(item, dict):
            return item
        iid = self.map_id(item.get("id", "msg_inbox"), "msg")
        itype = item.get("type", "user")
        out = {
            "id": iid,
            "type": itype,
            "delivery": item.get("delivery") or "steer",
        }
        if isinstance(item.get("sessionID"), str):
            out["sessionID"] = self.map_id(item["sessionID"], "ses")
        if isinstance(item.get("time"), dict):
            out["time"] = copy.deepcopy(item["time"])
        payload = item.get("payload")
        if isinstance(payload, dict):
            san_payload = {}
            if isinstance(payload.get("text"), str):
                san_payload["text"] = self.sanitize_text(payload["text"])
            if isinstance(payload.get("description"), str):
                san_payload["description"] = self.sanitize_text(payload["description"])
            if isinstance(payload.get("metadata"), dict):
                san_payload["metadata"] = self.sanitize_metadata(payload["metadata"])
            out["payload"] = san_payload
        return out

    def sanitize_shell(self, shell):
        if not isinstance(shell, dict):
            return shell
        sh_id = self.map_id(shell.get("id", "sh_default"), "sh")
        cwd = self.map_directory(shell.get("cwd") or "/fixture/workspace/project-01")
        return {
            "id": sh_id,
            "status": shell.get("status") or "running",
            "command": self.sanitize_command(shell.get("command") or "bun run test"),
            "cwd": cwd,
            "shell": "/bin/zsh",
            "file": f"/tmp/{sh_id}.out",
            "metadata": self.sanitize_metadata(shell.get("metadata") or {}),
            "time": copy.deepcopy(shell.get("time") or {"started": int(time.time() * 1000)}),
            **({"exit": shell["exit"]} if isinstance(shell.get("exit"), (int, float)) else {}),
        }

    def sanitize_permission(self, perm):
        if not isinstance(perm, dict):
            return perm
        pid = self.map_id(perm.get("id", "per_default"), "per")
        sid = self.map_id(perm.get("sessionID", "ses_default"), "ses")
        action = perm.get("action") or "shell"
        resources = [
            self.sanitize_command(r) if action == "shell" else self.map_path(r)
            for r in (perm.get("resources") or []) if isinstance(r, str)
        ]
        out = {
            "id": pid,
            "sessionID": sid,
            "action": action,
            "resources": resources,
            "save": ["*"],
            "metadata": self.sanitize_metadata(perm.get("metadata") or {}),
        }
        if isinstance(perm.get("source"), dict):
            src = perm["source"]
            out["source"] = {
                "type": src.get("type", "tool"),
                "messageID": self.map_id(src.get("messageID", "msg_default"), "msg"),
                "id": self.map_id(src.get("id", "call_default"), "call"),
            }
        return out

    def sanitize_form(self, form):
        if not isinstance(form, dict):
            return form
        fid = self.map_id(form.get("id", "frm_default"), "frm")
        raw_sid = form.get("sessionID", "global")
        sid = "global" if raw_sid == "global" else self.map_id(raw_sid, "ses")
        fields = []
        for idx, field in enumerate(form.get("fields") or []):
            if not isinstance(field, dict):
                continue
            f_out = {
                "key": field.get("key") or f"q{idx}",
                "title": self.sanitize_text(field.get("title") or "Question"),
                "description": self.sanitize_text(field.get("description") or "Choose an option"),
                "type": field.get("type") or "string",
                "custom": bool(field.get("custom", True)),
                "options": [
                    {
                        "value": self.sanitize_text(opt.get("value") or opt.get("label") or f"Option {i + 1}"),
                        "label": self.sanitize_text(opt.get("label") or f"Option {i + 1}"),
                        **({"description": self.sanitize_text(opt["description"])}
                           if isinstance(opt.get("description"), str) else {}),
                    }
                    for i, opt in enumerate(field.get("options") or []) if isinstance(opt, dict)
                ],
            }
            fields.append(f_out)
        meta = form.get("metadata") or {}
        san_meta = {"kind": meta.get("kind", "question")}
        if isinstance(meta.get("tool"), dict):
            san_meta["tool"] = {
                "messageID": self.map_id(meta["tool"].get("messageID", "msg_default"), "msg"),
                "id": self.map_id(meta["tool"].get("id", "call_default"), "call"),
            }
        return {
            "id": fid,
            "sessionID": sid,
            "title": self.sanitize_text(form.get("title") or "Questions"),
            "metadata": san_meta,
            "fields": fields,
        }

    def sanitize_event(self, event):
        """Sanitizes one SSE event frame `{type, data}` in memory."""
        if not isinstance(event, dict):
            return None
        etype = event.get("type")
        if not isinstance(etype, str):
            return None
        data = event.get("data")
        if not isinstance(data, dict):
            return {"type": etype, "data": {}}

        out = {}
        if isinstance(data.get("sessionID"), str):
            out["sessionID"] = self.map_id(data["sessionID"], "ses")
        if isinstance(data.get("parentID"), str):
            out["parentID"] = self.map_id(data["parentID"], "ses")
        if isinstance(data.get("assistantMessageID"), str):
            out["assistantMessageID"] = self.map_id(data["assistantMessageID"], "msg")
        if isinstance(data.get("messageID"), str):
            out["messageID"] = self.map_id(data["messageID"], "msg")
        if isinstance(data.get("inboxID"), str):
            out["inboxID"] = self.map_id(data["inboxID"], "msg")
        if isinstance(data.get("ordinal"), int):
            out["ordinal"] = data["ordinal"]
        if isinstance(data.get("idle"), (int, float)):
            out["idle"] = data["idle"]
        if isinstance(data.get("started"), (int, float)):
            out["started"] = data["started"]
        if isinstance(data.get("cost"), (int, float)):
            out["cost"] = data["cost"]
        if isinstance(data.get("tokens"), dict):
            out["tokens"] = copy.deepcopy(data["tokens"])
        if isinstance(data.get("finish"), str):
            out["finish"] = data["finish"]
        if isinstance(data.get("executed"), bool):
            out["executed"] = data["executed"]
        if isinstance(data.get("exit"), (int, float)):
            out["exit"] = data["exit"]
        if isinstance(data.get("status"), str):
            out["status"] = data["status"]
        if isinstance(data.get("delivery"), str):
            out["delivery"] = data["delivery"]
        if isinstance(data.get("agent"), str):
            out["agent"] = data["agent"] if data["agent"] in SAFE_AGENTS else "build"
        if isinstance(data.get("model"), dict):
            out["model"] = self.map_model_ref(data["model"])
        if isinstance(data.get("previous"), dict):
            out["previous"] = self.map_model_ref(data["previous"])
        if isinstance(data.get("title"), str):
            out["title"] = self.sanitize_text(data["title"])
        if isinstance(data.get("revert"), dict) and isinstance(data["revert"].get("messageID"), str):
            out["revert"] = {"messageID": self.map_id(data["revert"]["messageID"], "msg")}

        # Tool or shell IDs in `id`
        if isinstance(data.get("id"), str):
            prefix = "sh" if etype.startswith("shell.") else "call"
            out["id"] = self.map_id(data["id"], prefix)

        if etype == "session.tool.input.started" and isinstance(data.get("name"), str):
            raw_name = data["name"]
            out["name"] = raw_name if raw_name in SAFE_TOOLS else "shell"

        # Streaming text / reasoning / tool-input deltas and endings
        msg_id = out.get("assistantMessageID") or out.get("messageID") or "msg_stream"
        ordinal = out.get("ordinal", 0)
        if etype in ("session.text.delta", "session.reasoning.delta", "session.tool.input.delta"):
            raw_delta = data.get("delta") or ""
            kind = "text" if "text" in etype else ("reasoning" if "reasoning" in etype else "tool_input")
            part_key = (msg_id, kind, out.get("id") if kind == "tool_input" else ordinal)
            san_delta = self.sanitize_text(raw_delta, preserve_syntax=(kind == "tool_input"))
            with self.lock:
                self.part_accumulators[part_key] = self.part_accumulators.get(part_key, "") + san_delta
            out["delta"] = san_delta
        elif etype in ("session.text.ended", "session.reasoning.ended", "session.tool.input.ended"):
            raw_text = data.get("text") or ""
            kind = "text" if "text" in etype else ("reasoning" if "reasoning" in etype else "tool_input")
            part_key = (msg_id, kind, out.get("id") if kind == "tool_input" else ordinal)
            with self.lock:
                accum = self.part_accumulators.get(part_key)
            if accum and len(accum) == len(raw_text):
                out["text"] = accum
            else:
                san_text = self.sanitize_text(raw_text, preserve_syntax=(kind == "tool_input"))
                with self.lock:
                    self.part_accumulators[part_key] = san_text
                out["text"] = san_text
        elif isinstance(data.get("delta"), str):
            out["delta"] = self.sanitize_text(data["delta"])
        elif isinstance(data.get("text"), str):
            out["text"] = self.sanitize_text(data["text"])

        if isinstance(data.get("input"), (dict, str)):
            out["input"] = self.sanitize_tool_input("tool", data["input"])
        if isinstance(data.get("metadata"), dict):
            out["metadata"] = self.sanitize_metadata(data["metadata"])
        if isinstance(data.get("content"), list):
            out["content"] = self.sanitize_tool_content_list(data["content"])
        if isinstance(data.get("error"), dict):
            err = data["error"]
            out["error"] = {
                "type": err.get("type") or "tool.execution",
                "message": self.sanitize_text(err.get("message") or "Operation failed"),
            }
        if isinstance(data.get("info"), dict):
            out["info"] = self.sanitize_shell(data["info"])
        if isinstance(data.get("form"), dict):
            out["form"] = self.sanitize_form(data["form"])
        if isinstance(data.get("item"), dict):
            item_out = self.sanitize_inbox_item({"id": out.get("inboxID", "msg_inbox"), **data["item"]})
            item_out.pop("id", None)
            out["item"] = item_out

        return {"type": etype, "data": out}


def private_forbidden_tokens():
    """Words a recording must never contain, kept outside the repository."""
    tokens = {t.strip() for t in os.environ.get("RECORD_WORKLOAD_FORBIDDEN", "").split(",") if t.strip()}
    path = pathlib.Path.home() / ".config" / "opencode-ios" / "forbidden-tokens"
    if path.exists():
        tokens |= {line.strip() for line in path.read_text().splitlines() if line.strip() and not line.startswith("#")}
    return tokens


def verify_sanitized_json(serialized_json, forbidden_substrings):
    """Raises ValueError if any forbidden substring (home path, hostname, raw ID) appears."""
    lower = serialized_json.lower()
    for token in forbidden_substrings:
        if token and len(token) >= 4 and token.lower() in lower:
            raise ValueError(f"Sanitization audit failed: found forbidden token of length {len(token)}")


def percentile(values, p):
    if not values:
        return 0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, int(math.ceil((p / 100.0) * len(ordered))) - 1))
    return ordered[idx]


def summary_distribution(values):
    if not values:
        return {"count": 0, "min": 0, "p50": 0, "p90": 0, "max": 0, "mean": 0}
    return {
        "count": len(values),
        "min": round(min(values), 2),
        "p50": round(percentile(values, 50), 2),
        "p90": round(percentile(values, 90), 2),
        "max": round(max(values), 2),
        "mean": round(sum(values) / len(values), 2),
    }


class LiveWorkloadRecorder:
    """Records and sanitizes a live window from the local opencode2 service."""

    def __init__(self, duration_seconds, output_path):
        self.duration_seconds = duration_seconds
        self.output_path = pathlib.Path(output_path).expanduser().resolve()
        self.sanitizer = WorkloadSanitizer()
        self.lock = threading.RLock()
        self.stopping = threading.Event()
        self.started_monotonic = time.monotonic()
        self.started_epoch_ms = int(time.time() * 1000)

        # Sanitized state captured for replay
        self.projects = []
        self.initial_sessions = {}
        self.sessions = {}
        self.initial_active_ids = []
        self.known_parents = {}  # raw_id -> raw_parent_id
        self.initial_messages_by_session = {}  # sanitized_sid -> [sanitized_msg (newest first) at t=0]
        self.messages_by_session = {}  # sanitized_sid -> [sanitized_msg (newest first) latest]
        self.inboxes_by_session = {}  # sanitized_sid -> [sanitized_inbox_item]
        self.shells_by_id = {}  # sanitized_sh_id -> sanitized_shell
        self.shell_outputs = {}  # sanitized_sh_id -> sanitized_str
        self.permissions_by_dir = {}  # sanitized_dir -> [sanitized_perm]
        self.forms_by_dir = {}  # sanitized_dir -> [sanitized_form]
        self.events = []  # [{tMs, event}]
        self.rest_reads = []  # [{tMs, kind, durationMs, status, bytes, sessionID?}]

        # Telemetry & shape stats
        self.event_counts = collections.Counter()
        self.events_per_second_buckets = collections.Counter()
        self.text_delta_sizes = []
        self.reasoning_delta_sizes = []
        self.tool_input_delta_sizes = []
        self.tool_output_sizes = []
        self.tool_call_counts = collections.Counter()
        self.active_counts_timeline = []
        self.unique_active_raw_ids = set()
        self.last_message_fetch_by_raw_sid = {}
        # Private words (a tailnet name, internal model names) never live in
        # this file: they come from RECORD_WORKLOAD_FORBIDDEN (comma-separated)
        # or ~/.config/opencode-ios/forbidden-tokens (one per line).
        self.forbidden_tokens = {
            os.environ.get("USER", "kit"),
            str(pathlib.Path.home()),
        } | private_forbidden_tokens()

    def _load_service_auth(self):
        info = json.loads(SERVICE_STATE_PATH.read_text())
        url = info.get("url") or "http://127.0.0.1:4096"
        parsed = urllib.parse.urlsplit(url)
        port = parsed.port or 4096
        base_url = f"http://127.0.0.1:{port}"
        pw = info.get("password") or ""
        if pw:
            self.forbidden_tokens.add(pw)
        token = base64.b64encode(f"opencode:{pw}".encode("utf-8")).decode("ascii")
        return base_url, {"Authorization": f"Basic {token}"}

    def elapsed_ms(self):
        return max(0, int((time.monotonic() - self.started_monotonic) * 1000))

    def get_json(self, base_url, headers, path, kind, session_id=None, timeout=15):
        t0 = time.monotonic()
        t_ms = self.elapsed_ms()
        req = urllib.request.Request(
            base_url + path,
            headers={**headers, "Accept": "application/json"},
            method="GET",
        )
        status = 200
        raw_bytes = b""
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status = resp.status
                raw_bytes = resp.read()
                payload = json.loads(raw_bytes)
        except urllib.error.HTTPError as err:
            status = err.code
            payload = None
        except Exception:
            status = 0
            payload = None
        dur_ms = round((time.monotonic() - t0) * 1000, 2)
        with self.lock:
            entry = {
                "tMs": t_ms,
                "kind": kind,
                "durationMs": dur_ms,
                "status": status,
                "bytes": len(raw_bytes),
            }
            if session_id:
                entry["sessionID"] = self.sanitizer.map_id(session_id, "ses")
            self.rest_reads.append(entry)
        return status, payload

    def _resolve_active_ancestry(self, base_url, headers, active_raw_ids, root_raw_ids):
        for r in root_raw_ids:
            self.known_parents[r] = None
        fetched = set()
        while True:
            unknown = []
            for start in active_raw_ids:
                curr = start
                seen = set()
                while curr and curr not in seen:
                    seen.add(curr)
                    if curr not in self.known_parents:
                        if curr not in fetched:
                            unknown.append(curr)
                        break
                    curr = self.known_parents[curr]
            if not unknown:
                break
            batch = unknown[:6]
            fetched.update(batch)
            for raw_sid in batch:
                st, payload = self.get_json(base_url, headers, f"/api/session/{raw_sid}", "session.get", session_id=raw_sid)
                if st == 200 and isinstance(payload, dict) and isinstance(payload.get("data"), dict):
                    sdata = payload["data"]
                    parent = sdata.get("parentID")
                    self.known_parents[raw_sid] = parent
                    san_s = self.sanitizer.sanitize_session(sdata)
                    with self.lock:
                        self.sessions[san_s["id"]] = san_s
                else:
                    self.known_parents[raw_sid] = None

    def _busy_root_raw_ids(self, active_raw_ids, root_raw_ids):
        root_set = set(root_raw_ids)
        busy = set()
        for aid in active_raw_ids:
            curr = aid
            seen = set()
            while curr and curr not in seen:
                seen.add(curr)
                if curr in root_set:
                    busy.add(curr)
                curr = self.known_parents.get(curr)
        return busy

    def _capture_session_messages_and_inbox(self, base_url, headers, raw_sid, initial=False):
        now = time.monotonic()
        with self.lock:
            last = self.last_message_fetch_by_raw_sid.get(raw_sid, 0.0)
            if not initial and now - last < 0.75:
                return
            self.last_message_fetch_by_raw_sid[raw_sid] = now

        san_sid = self.sanitizer.map_id(raw_sid, "ses")
        st_in, inbox_payload = self.get_json(
            base_url, headers, f"/api/session/{raw_sid}/inbox", "session.inbox", session_id=raw_sid
        )
        if st_in == 200 and isinstance(inbox_payload, dict) and isinstance(inbox_payload.get("data"), list):
            san_items = [self.sanitizer.sanitize_inbox_item(item) for item in inbox_payload["data"]]
            with self.lock:
                self.inboxes_by_session[san_sid] = san_items

        st_m, msg_payload = self.get_json(
            base_url, headers, f"/api/session/{raw_sid}/message?order=desc&limit=40", "session.messages", session_id=raw_sid
        )
        if st_m == 200 and isinstance(msg_payload, dict) and isinstance(msg_payload.get("data"), list):
            san_msgs = []
            for m in msg_payload["data"]:
                if isinstance(m, dict):
                    for part in m.get("content") or []:
                        if isinstance(part, dict) and part.get("type") == "tool":
                            tname = part.get("name") or "tool"
                            self.tool_call_counts[tname if tname in SAFE_TOOLS else "other"] += 1
                            for c in (part.get("state") or {}).get("content") or []:
                                if isinstance(c, dict) and c.get("type") == "text" and isinstance(c.get("text"), str):
                                    self.tool_output_sizes.append(len(c["text"].encode("utf-8")))
                    san_msgs.append(self.sanitizer.sanitize_message(m))
            with self.lock:
                existing = self.messages_by_session.get(san_sid, [])
                by_id = {m["id"]: m for m in reversed(existing)}
                for m in reversed(san_msgs):
                    by_id[m["id"]] = m
                # Keep newest-first API order.
                merged = list(reversed(list(by_id.values())))
                self.messages_by_session[san_sid] = merged
                if initial and san_sid not in self.initial_messages_by_session:
                    self.initial_messages_by_session[san_sid] = copy.deepcopy(san_msgs)

    def _discover_family(self, base_url, headers, root_raw_id):
        q = urllib.parse.urlencode({"parentID": root_raw_id, "order": "desc", "limit": "100"})
        st, payload = self.get_json(base_url, headers, f"/api/session?{q}", "session.children", session_id=root_raw_id)
        if st != 200 or not isinstance(payload, dict) or not isinstance(payload.get("data"), list):
            return
        for child in payload["data"]:
            if not isinstance(child, dict) or not child.get("id"):
                continue
            cid = child["id"]
            self.known_parents[cid] = root_raw_id
            san_c = self.sanitizer.sanitize_session(child)
            with self.lock:
                self.sessions[san_c["id"]] = san_c
                if san_c["id"] not in self.initial_sessions:
                    self.initial_sessions[san_c["id"]] = copy.deepcopy(san_c)

    def capture_initial_state(self, base_url, headers):
        st_p, proj_payload = self.get_json(base_url, headers, "/api/project", "project.list")
        if st_p == 200 and isinstance(proj_payload, list):
            with self.lock:
                self.projects = [self.sanitizer.sanitize_project(p) for p in proj_payload if isinstance(p, dict)]

        st_s, sess_payload = self.get_json(
            base_url, headers, "/api/session?parentID=null&order=desc&limit=50", "session.list"
        )
        raw_roots = (sess_payload or {}).get("data") or [] if st_s == 200 else []
        raw_root_ids = []
        for s in raw_roots:
            if isinstance(s, dict) and s.get("id"):
                raw_root_ids.append(s["id"])
                san_s = self.sanitizer.sanitize_session(s)
                with self.lock:
                    self.sessions[san_s["id"]] = san_s
                    self.initial_sessions[san_s["id"]] = copy.deepcopy(san_s)

        st_a, act_payload = self.get_json(base_url, headers, "/api/session/active", "session.active")
        active_raw_ids = list(((act_payload or {}).get("data") or {}).keys()) if st_a == 200 else []
        with self.lock:
            self.unique_active_raw_ids.update(active_raw_ids)
            self.active_counts_timeline.append({"tMs": self.elapsed_ms(), "count": len(active_raw_ids)})
            self.initial_active_ids = [self.sanitizer.map_id(aid, "ses") for aid in active_raw_ids]

        self._resolve_active_ancestry(base_url, headers, active_raw_ids, raw_root_ids)
        with self.lock:
            for sid, s in self.sessions.items():
                if sid not in self.initial_sessions:
                    self.initial_sessions[sid] = copy.deepcopy(s)

        busy_roots = self._busy_root_raw_ids(active_raw_ids, raw_root_ids)

        # Bounded location-scoped reads: strictly follow HomeFeature.attentionDirectories (<= 8 hot directories).
        hot_raw_roots = [
            s for s in raw_roots
            if isinstance(s, dict) and (s.get("id") in busy_roots or s.get("id") in raw_root_ids[:1])
        ]
        seen_dirs = []
        for s in hot_raw_roots:
            d = ((s.get("location") or {}).get("directory"))
            if d and d not in seen_dirs and len(seen_dirs) < ATTENTION_DIRECTORY_LIMIT:
                seen_dirs.append(d)

        for idx, raw_dir in enumerate(seen_dirs):
            qdir = urllib.parse.quote(raw_dir, safe="")
            san_dir = self.sanitizer.map_directory(raw_dir)
            st_perm, perm_payload = self.get_json(
                base_url, headers, f"/api/permission/request?location[directory]={qdir}", "permission.list", timeout=30
            )
            if st_perm == 200 and isinstance(perm_payload, dict) and isinstance(perm_payload.get("data"), list):
                with self.lock:
                    self.permissions_by_dir[san_dir] = [
                        self.sanitizer.sanitize_permission(p) for p in perm_payload["data"] if isinstance(p, dict)
                    ]
            st_form, form_payload = self.get_json(
                base_url, headers, f"/api/form?location[directory]={qdir}", "form.list", timeout=30
            )
            if st_form == 200 and isinstance(form_payload, dict) and isinstance(form_payload.get("data"), list):
                with self.lock:
                    self.forms_by_dir[san_dir] = [
                        self.sanitizer.sanitize_form(f) for f in form_payload["data"] if isinstance(f, dict)
                    ]
            if idx == 0:
                st_sh, sh_payload = self.get_json(
                    base_url, headers, f"/api/shell?location[directory]={qdir}", "shell.list", timeout=20
                )
                if st_sh == 200 and isinstance(sh_payload, dict) and isinstance(sh_payload.get("data"), list):
                    for sh in sh_payload["data"]:
                        if isinstance(sh, dict) and sh.get("id"):
                            san_sh = self.sanitizer.sanitize_shell(sh)
                            with self.lock:
                                self.shells_by_id[san_sh["id"]] = san_sh
                            if sh.get("status") == "running":
                                raw_sh_id = sh["id"]
                                st_out, out_payload = self.get_json(
                                    base_url, headers,
                                    f"/api/shell/{raw_sh_id}/output?location[directory]={qdir}&cursor=0&limit=65536",
                                    "shell.output",
                                )
                                if st_out == 200 and isinstance(out_payload, dict) and isinstance(out_payload.get("data"), dict):
                                    raw_out = out_payload["data"].get("output") or ""
                                    with self.lock:
                                        self.shell_outputs[san_sh["id"]] = self.sanitizer.sanitize_text(raw_out, preserve_syntax=True)

        # Discover families and load initial messages for busy roots + top recent roots.
        hot_session_ids = []
        for r in raw_root_ids:
            if r in busy_roots or len(hot_session_ids) < HOT_ROOT_LIMIT:
                hot_session_ids.append(r)
        for r in hot_session_ids[:HOT_ROOT_LIMIT]:
            self._discover_family(base_url, headers, r)
            self._capture_session_messages_and_inbox(base_url, headers, r, initial=True)

        for aid in active_raw_ids[:16]:
            if aid not in hot_session_ids:
                self._capture_session_messages_and_inbox(base_url, headers, aid, initial=True)

    def _stream_events(self, base_url, headers):
        while not self.stopping.is_set() and self.elapsed_ms() < self.duration_seconds * 1000:
            req = urllib.request.Request(
                base_url + "/api/event",
                headers={**headers, "Accept": "text/event-stream"},
                method="GET",
            )
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    while not self.stopping.is_set() and self.elapsed_ms() < self.duration_seconds * 1000:
                        raw_line = resp.readline()
                        if not raw_line:
                            break
                        line = raw_line.decode("utf-8", errors="replace").strip()
                        if not line.startswith("data:"):
                            continue
                        try:
                            raw_ev = json.loads(line[5:])
                        except ValueError:
                            continue
                        t_ms = self.elapsed_ms()
                        etype = raw_ev.get("type")
                        if not isinstance(etype, str):
                            continue
                        raw_data = raw_ev.get("data") if isinstance(raw_ev.get("data"), dict) else {}
                        raw_sid = raw_data.get("sessionID")

                        # Measure raw delta sizes before sanitizing
                        if etype == "session.text.delta" and isinstance(raw_data.get("delta"), str):
                            self.text_delta_sizes.append(len(raw_data["delta"].encode("utf-8")))
                        elif etype == "session.reasoning.delta" and isinstance(raw_data.get("delta"), str):
                            self.reasoning_delta_sizes.append(len(raw_data["delta"].encode("utf-8")))
                        elif etype == "session.tool.input.delta" and isinstance(raw_data.get("delta"), str):
                            self.tool_input_delta_sizes.append(len(raw_data["delta"].encode("utf-8")))
                        elif etype == "session.tool.input.started" and isinstance(raw_data.get("name"), str):
                            tname = raw_data["name"]
                            self.tool_call_counts[tname if tname in SAFE_TOOLS else "other"] += 1
                        elif etype == "session.tool.success" and isinstance(raw_data.get("content"), list):
                            for c in raw_data["content"]:
                                if isinstance(c, dict) and c.get("type") == "text" and isinstance(c.get("text"), str):
                                    self.tool_output_sizes.append(len(c["text"].encode("utf-8")))

                        san_ev = self.sanitizer.sanitize_event(raw_ev)
                        if san_ev is None:
                            continue
                        with self.lock:
                            self.events.append({"tMs": t_ms, "event": san_ev})
                            self.event_counts[etype] += 1
                            self.events_per_second_buckets[t_ms // 1000] += 1
                            if etype == "shell.created" and isinstance(san_ev.get("data", {}).get("info"), dict):
                                sh_info = san_ev["data"]["info"]
                                if sh_info.get("id"):
                                    self.shells_by_id[sh_info["id"]] = sh_info

                        # Trigger bounded read-only follow-up fetches for newly active/settled sessions
                        if isinstance(raw_sid, str) and raw_sid:
                            san_sid = self.sanitizer.map_id(raw_sid, "ses")
                            if san_sid not in self.sessions:
                                threading.Thread(
                                    target=self._fetch_unknown_session,
                                    args=(base_url, headers, raw_sid),
                                    daemon=True,
                                ).start()
                            elif etype in (
                                "session.step.ended",
                                "session.execution.succeeded",
                                "session.execution.failed",
                                "session.message.content.updated",
                            ):
                                threading.Thread(
                                    target=self._capture_session_messages_and_inbox,
                                    args=(base_url, headers, raw_sid, False),
                                    daemon=True,
                                ).start()
            except Exception:
                if not self.stopping.is_set():
                    time.sleep(0.5)

    def _fetch_unknown_session(self, base_url, headers, raw_sid):
        st, payload = self.get_json(base_url, headers, f"/api/session/{raw_sid}", "session.get", session_id=raw_sid)
        if st == 200 and isinstance(payload, dict) and isinstance(payload.get("data"), dict):
            sdata = payload["data"]
            self.known_parents[raw_sid] = sdata.get("parentID")
            san_s = self.sanitizer.sanitize_session(sdata)
            with self.lock:
                self.sessions[san_s["id"]] = san_s
            self._capture_session_messages_and_inbox(base_url, headers, raw_sid, initial=True)

    def build_stats(self):
        with self.lock:
            duration_s = max(0.001, self.elapsed_ms() / 1000.0)
            sessions_list = list(self.sessions.values())
            roots = [s for s in sessions_list if not s.get("parentID")]
            children_by_parent = collections.defaultdict(list)
            for s in sessions_list:
                if s.get("parentID"):
                    children_by_parent[s["parentID"]].append(s["id"])

            def family_size_and_depth(root_id):
                total = 0
                max_depth = 0
                queue = [(root_id, 0)]
                seen = {root_id}
                while queue:
                    curr, d = queue.pop(0)
                    max_depth = max(max_depth, d)
                    for ch in children_by_parent.get(curr, []):
                        if ch not in seen:
                            seen.add(ch)
                            total += 1
                            queue.append((ch, d + 1))
                return total, max_depth

            family_sizes = []
            family_depths = []
            for r in roots:
                sz, dp = family_size_and_depth(r["id"])
                family_sizes.append(sz)
                family_depths.append(dp)

            non_empty_families = [sz for sz in family_sizes if sz > 0]
            eps_values = list(self.events_per_second_buckets.values())
            ten_sec_buckets = collections.Counter()
            for sec, cnt in self.events_per_second_buckets.items():
                ten_sec_buckets[sec // 10] += cnt
            ten_sec_rates = [cnt / 10.0 for cnt in ten_sec_buckets.values()]

            active_counts = [entry["count"] for entry in self.active_counts_timeline]
            events_by_session = collections.Counter()
            for item in self.events:
                sid = (item.get("event") or {}).get("data", {}).get("sessionID")
                if sid:
                    events_by_session[sid] += 1

            rest_by_kind = collections.defaultdict(list)
            rest_bytes_by_kind = collections.defaultdict(list)
            for r in self.rest_reads:
                if r.get("status") == 200:
                    rest_by_kind[r["kind"]].append(r["durationMs"])
                    rest_bytes_by_kind[r["kind"]].append(r["bytes"])

            total_messages = sum(len(msgs) for msgs in self.messages_by_session.values())

            return {
                "recordedAt": self.started_epoch_ms,
                "durationSeconds": round(duration_s, 2),
                "projectsCount": len(self.projects),
                "sessions": {
                    "totalSeen": len(sessions_list),
                    "rootCount": len(roots),
                    "subagentCount": len(sessions_list) - len(roots),
                    "rootsWithSubagents": len(non_empty_families),
                    "subagentsPerRoot": summary_distribution(family_sizes),
                    "subagentsPerNonEmptyFamily": summary_distribution(non_empty_families),
                    "maxFamilyDepth": max(family_depths, default=0),
                    "concurrentActive": summary_distribution(active_counts),
                    "uniqueActiveSessions": len(self.unique_active_raw_ids),
                    "sessionsWithMessagesCaptured": len(self.messages_by_session),
                    "totalMessagesCaptured": total_messages,
                },
                "stream": {
                    "totalEvents": len(self.events),
                    "meanEventsPerSecond": round(len(self.events) / duration_s, 2),
                    "peak1sEventsPerSecond": max(eps_values, default=0),
                    "peak10sEventsPerSecond": round(max(ten_sec_rates, default=0.0), 2),
                    "activeEventSeconds": len(eps_values),
                    "byType": dict(self.event_counts.most_common()),
                    "topActiveSessionsByEvents": dict(events_by_session.most_common(10)),
                },
                "deltas": {
                    "textDeltaBytes": summary_distribution(self.text_delta_sizes),
                    "reasoningDeltaBytes": summary_distribution(self.reasoning_delta_sizes),
                    "toolInputDeltaBytes": summary_distribution(self.tool_input_delta_sizes),
                },
                "tools": {
                    "callsByTool": dict(self.tool_call_counts.most_common()),
                    "outputBytes": summary_distribution(self.tool_output_sizes),
                    "shellsCaptured": len(self.shells_by_id),
                },
                "restReads": {
                    "totalRequests": len(self.rest_reads),
                    "latencyMsByKind": {k: summary_distribution(v) for k, v in sorted(rest_by_kind.items())},
                    "payloadBytesByKind": {k: summary_distribution(v) for k, v in sorted(rest_bytes_by_kind.items())},
                },
            }

    def build_bundle(self):
        with self.lock:
            stats = self.build_stats()
            top_sessions = list(stats["stream"]["topActiveSessionsByEvents"].keys())
            roots = [s for s in self.sessions.values() if not s.get("parentID")]
            roots.sort(key=lambda s: (s.get("time") or {}).get("updated") or 0, reverse=True)
            primary_root = None
            # Pick the root with the most stream events (or whose child had the most stream events)
            parent_map = {s["id"]: s.get("parentID") for s in self.sessions.values()}
            for sid in top_sessions:
                curr = sid
                seen = set()
                while curr and curr not in seen:
                    seen.add(curr)
                    if not parent_map.get(curr) and curr in self.sessions:
                        primary_root = curr
                        break
                    curr = parent_map.get(curr)
                if primary_root:
                    break
            if not primary_root and roots:
                primary_root = roots[0]["id"]

            return {
                "format": "opencode-workload-recording-v1",
                "privacy": {
                    "sanitizedInMemoryBeforeWrite": True,
                    "textReplacedWithDeterministicSameLengthPlaceholders": True,
                    "idsRemappedConsistently": True,
                    "modelsReplacedWithFictionalCatalog": True,
                },
                "startedAtEpochMs": self.started_epoch_ms,
                "durationMs": self.elapsed_ms(),
                "primaryRootSessionID": primary_root,
                "stats": stats,
                "models": copy.deepcopy(FICTIONAL_MODELS),
                "projects": copy.deepcopy(self.projects),
                "initial": {
                    "sessions": list(self.initial_sessions.values()),
                    "activeSessionIDs": list(self.initial_active_ids),
                    "messagesBySession": copy.deepcopy(self.initial_messages_by_session),
                    "inboxesBySession": copy.deepcopy(self.inboxes_by_session),
                    "shells": list(self.shells_by_id.values()),
                    "shellOutputs": copy.deepcopy(self.shell_outputs),
                    "permissionsByDirectory": copy.deepcopy(self.permissions_by_dir),
                    "formsByDirectory": copy.deepcopy(self.forms_by_dir),
                },
                "settledMessagesBySession": copy.deepcopy(self.messages_by_session),
                "sessions": list(self.sessions.values()),
                "events": copy.deepcopy(self.events),
                "restReads": copy.deepcopy(self.rest_reads),
            }

    def write_checkpoint(self):
        bundle = self.build_bundle()
        serialized = json.dumps(bundle, ensure_ascii=False, separators=(",", ":"))
        verify_sanitized_json(serialized, self.forbidden_tokens)
        self.output_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = self.output_path.with_suffix(".json.tmp")
        tmp_path.write_text(serialized + "\n", encoding="utf-8")
        tmp_path.replace(self.output_path)

        stats_path = self.output_path.with_suffix(".stats.json")
        stats_tmp = stats_path.with_suffix(".json.tmp")
        stats_tmp.write_text(json.dumps(bundle["stats"], indent=2) + "\n", encoding="utf-8")
        stats_tmp.replace(stats_path)
        return bundle["stats"]

    def run(self):
        base_url, headers = self._load_service_auth()
        stream_thread = threading.Thread(target=self._stream_events, args=(base_url, headers), daemon=True)
        stream_thread.start()
        self.capture_initial_state(base_url, headers)
        self.write_checkpoint()

        last_poll = time.monotonic()
        last_checkpoint = time.monotonic()
        while not self.stopping.is_set() and self.elapsed_ms() < self.duration_seconds * 1000:
            time.sleep(0.5)
            now = time.monotonic()
            if now - last_poll >= 30.0:
                last_poll = now
                st_a, act_payload = self.get_json(base_url, headers, "/api/session/active", "session.active")
                if st_a == 200 and isinstance(act_payload, dict):
                    aids = list((act_payload.get("data") or {}).keys())
                    with self.lock:
                        self.unique_active_raw_ids.update(aids)
                        self.active_counts_timeline.append({"tMs": self.elapsed_ms(), "count": len(aids)})
            if now - last_checkpoint >= 30.0:
                last_checkpoint = now
                self.write_checkpoint()

        self.stopping.set()
        stream_thread.join(timeout=2.0)
        return self.write_checkpoint()


def build_synthetic_sample():
    """Builds a small, deterministic synthetic workload sample safe to commit."""
    sanitizer = WorkloadSanitizer(salt="synthetic-sample-v1")
    base_ms = 1789850000000

    def sid(idx, ms_offset=0):
        val = ((base_ms + ms_offset) * 0x1000 + idx) & 0xFFFFFFFFFFFF
        return f"ses_{val:012x}RplSample{idx:02d}"

    def mid(idx, ms_offset=0):
        val = ((base_ms + ms_offset) * 0x1000 + idx) & 0xFFFFFFFFFFFF
        return f"msg_{val:012x}RplSample{idx:02d}"

    projects = [
        {"id": "prj_replay_00001", "canonical": "/fixture/workspace/project-01", "name": "project-01",
         "time": {"created": base_ms - 86_400_000}, "sandboxes": []},
        {"id": "prj_replay_00002", "canonical": "/fixture/workspace/project-02", "name": "project-02",
         "time": {"created": base_ms - 86_400_000}, "sandboxes": []},
    ]
    root1 = sid(1, 0)
    child1a = sid(2, 1000)
    child1b = sid(3, 2000)
    root2 = sid(4, -60_000)
    root3 = sid(5, -180_000)

    sessions = [
        {
            "id": root1, "projectID": "prj_replay_00001",
            "title": "Audit transcript scroll and streaming layout",
            "time": {"created": base_ms - 300_000, "updated": base_ms, "idle": base_ms - 10_000},
            "location": {"directory": "/fixture/workspace/project-01"},
            "model": {"id": "cirrus-4", "providerID": "opencode", "variant": "high"},
            "agent": "build", "cost": 0.42,
        },
        {
            "id": child1a, "projectID": "prj_replay_00001", "parentID": root1,
            "title": "Profile markdown block parsing",
            "time": {"created": base_ms - 120_000, "updated": base_ms - 5_000},
            "location": {"directory": "/fixture/workspace/project-01"},
            "model": {"id": "cirrus-4-mini", "providerID": "opencode", "variant": "medium"},
            "agent": "explore", "cost": 0.08,
        },
        {
            "id": child1b, "projectID": "prj_replay_00001", "parentID": root1,
            "title": "Check drawer row switch timing",
            "time": {"created": base_ms - 90_000, "updated": base_ms - 2_000},
            "location": {"directory": "/fixture/workspace/project-01"},
            "model": {"id": "basalt-pro", "providerID": "opencode", "variant": "high"},
            "agent": "general", "cost": 0.11,
        },
        {
            "id": root2, "projectID": "prj_replay_00002",
            "title": "Verify background shell output paging",
            "time": {"created": base_ms - 600_000, "updated": base_ms - 60_000, "idle": base_ms - 60_000},
            "location": {"directory": "/fixture/workspace/project-02"},
            "model": {"id": "ember-3", "providerID": "opencode", "variant": "high"},
            "agent": "build", "cost": 0.19,
        },
        {
            "id": root3, "projectID": "prj_replay_00001",
            "title": "Refine composer attachment transitions",
            "time": {"created": base_ms - 900_000, "updated": base_ms - 180_000, "idle": base_ms - 180_000, "viewed": base_ms - 180_000},
            "location": {"directory": "/fixture/workspace/project-01"},
            "model": {"id": "cirrus-4", "providerID": "opencode", "variant": "high"},
            "agent": "build", "cost": 0.31,
        },
    ]

    m1_user = "msg_lab_user"
    m1_asst = mid(2, -40_000)
    m2_user = mid(3, -10_000)
    m2_stream = mid(4, 500)

    messages_by_session = {
        root1: [
            {
                "id": m2_user, "type": "user", "time": {"created": base_ms - 10_000},
                "text": "Trace the streaming burst while two subagents and a background shell are active.",
            },
            {
                "id": m1_asst, "type": "assistant", "time": {"created": base_ms - 40_000},
                "model": {"id": "cirrus-4", "providerID": "opencode", "variant": "high"},
                "tokens": {"input": 42000, "output": 850, "reasoning": 200, "cache": {"read": 30000, "write": 1200}},
                "content": [
                    {
                        "type": "tool", "id": "call_replay_00001", "name": "read",
                        "state": {
                            "status": "completed",
                            "input": {"path": "/fixture/workspace/project-01/OpenCode/File001.swift"},
                            "content": [{"type": "text", "text": "1: import SwiftUI\n2: struct TranscriptRowView: View {}"}],
                            "metadata": {},
                        },
                    },
                    {
                        "type": "tool", "id": "call_replay_00002", "name": "subagent",
                        "state": {
                            "status": "completed",
                            "input": {"agent": "explore", "description": "Profile markdown block parsing", "notify": False},
                            "content": [],
                            "metadata": {"sessionID": child1a, "status": "running"},
                        },
                    },
                    {
                        "type": "text",
                        "text": "## Initial findings\n\n- Streaming deltas coalesce in 75 ms batches.\n- Subagent status updates arrive on the shared event stream.",
                    },
                ],
            },
            {
                "id": m1_user, "type": "user", "time": {"created": base_ms - 50_000},
                "text": "Inspect the transcript layout under concurrent subagent load.",
            },
        ],
        child1a: [
            {
                "id": mid(10, -110_000), "type": "assistant", "time": {"created": base_ms - 110_000},
                "content": [{"type": "text", "text": "Scanning inline cache and code fence segments."}],
            },
            {
                "id": mid(9, -120_000), "type": "user", "time": {"created": base_ms - 120_000},
                "text": "You are a subagent spawned by another session.\nProfile markdown block parsing.",
            },
        ],
        root2: [
            {
                "id": mid(20, -60_000), "type": "assistant", "time": {"created": base_ms - 60_000},
                "content": [{"type": "text", "text": "Background shell output paging verified up to 1 MB window."}],
            },
            {
                "id": mid(19, -70_000), "type": "user", "time": {"created": base_ms - 70_000},
                "text": "Verify shell output cursor paging.",
            },
        ],
    }

    stream_text = (
        "### Streaming replay verification\n\n"
        "The replay server drives both the drawer activity indicators and live transcript rows:\n\n"
        "1. Subagents emit tool bursts and text deltas concurrently.\n"
        "2. Background shells update their capture size.\n"
        "3. Steering messages enqueue and deliver on the recorded timeline.\n\n"
        "```swift\nlet speed: Double = 2.0\nlet interval = baseDelay / speed\n```\n\n"
        "| Metric | Value |\n| --- | --- |\n| Active sessions | 3 |\n| Peak rate | 24 ev/s |"
    )

    events = [
        {"tMs": 100, "event": {"type": "session.execution.started", "data": {"sessionID": root1}}},
        {"tMs": 200, "event": {"type": "session.step.started", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "agent": "build",
            "model": {"id": "cirrus-4", "providerID": "opencode", "variant": "high"}, "started": base_ms + 200,
        }}},
        {"tMs": 350, "event": {"type": "session.tool.input.started", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "id": "call_replay_00003", "name": "shell",
        }}},
        {"tMs": 500, "event": {"type": "session.tool.called", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "id": "call_replay_00003",
            "input": {"command": "swift test --filter TranscriptMotionTests", "description": "Run motion suite"},
            "executed": True,
        }}},
        {"tMs": 750, "event": {"type": "session.text.delta", "data": {
            "sessionID": child1a, "assistantMessageID": mid(10, -110_000), "ordinal": 0, "delta": " Completed check.",
        }}},
        {"tMs": 1100, "event": {"type": "session.tool.success", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "id": "call_replay_00003",
            "content": [{"type": "text", "text": "Test Suite 'TranscriptMotionTests' passed (0.42 seconds)."}],
            "metadata": {},
        }}},
        {"tMs": 1250, "event": {"type": "session.text.started", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "ordinal": 0,
        }}},
    ]

    t_cursor = 1300
    for token in re.findall(r"\s*\S+", stream_text):
        events.append({
            "tMs": t_cursor,
            "event": {
                "type": "session.text.delta",
                "data": {"sessionID": root1, "assistantMessageID": m2_stream, "ordinal": 0, "delta": token},
            },
        })
        t_cursor += 40

    steer_id = mid(5, t_cursor)
    events.extend([
        {"tMs": t_cursor + 100, "event": {"type": "session.inbox.enqueued", "data": {
            "sessionID": root1, "inboxID": steer_id,
            "item": {"type": "user", "delivery": "steer", "payload": {"text": "Also check the drawer badge state."}},
        }}},
        {"tMs": t_cursor + 600, "event": {"type": "session.text.ended", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "ordinal": 0, "text": stream_text,
        }}},
        {"tMs": t_cursor + 700, "event": {"type": "session.step.ended", "data": {
            "sessionID": root1, "assistantMessageID": m2_stream, "finish": "stop", "cost": 0.03,
            "tokens": {"input": 44000, "output": 420, "reasoning": 80, "cache": {"read": 32000, "write": 500}},
        }}},
        {"tMs": t_cursor + 850, "event": {"type": "session.inbox.delivered", "data": {
            "sessionID": root1, "inboxID": steer_id,
        }}},
        {"tMs": t_cursor + 1100, "event": {"type": "session.execution.succeeded", "data": {"sessionID": child1a}}},
        {"tMs": t_cursor + 1300, "event": {"type": "session.execution.succeeded", "data": {"sessionID": root1}}},
    ])

    duration_ms = t_cursor + 1500
    shells = [
        {
            "id": "sh_replay_00001", "status": "running", "command": "bun run dev --port 4300",
            "cwd": "/fixture/workspace/project-01", "shell": "/bin/zsh", "file": "/tmp/sh_replay_00001.out",
            "metadata": {"sessionID": root1, "background": True}, "time": {"started": base_ms - 60_000},
        }
    ]
    shell_outputs = {
        "sh_replay_00001": "$ bun run dev --port 4300\n[0001] Ready on http://localhost:4300\n[0002] Watching files...\n"
    }

    return {
        "format": "opencode-workload-recording-v1",
        "privacy": {
            "sanitizedInMemoryBeforeWrite": True,
            "textReplacedWithDeterministicSameLengthPlaceholders": True,
            "idsRemappedConsistently": True,
            "modelsReplacedWithFictionalCatalog": True,
            "syntheticSample": True,
        },
        "startedAtEpochMs": base_ms,
        "durationMs": duration_ms,
        "primaryRootSessionID": root1,
        "stats": {
            "recordedAt": base_ms,
            "durationSeconds": round(duration_ms / 1000.0, 2),
            "projectsCount": len(projects),
            "sessions": {
                "totalSeen": len(sessions),
                "rootCount": 3,
                "subagentCount": 2,
                "rootsWithSubagents": 1,
                "subagentsPerRoot": {"count": 3, "min": 0, "p50": 0, "p90": 2, "max": 2, "mean": 0.67},
                "subagentsPerNonEmptyFamily": {"count": 1, "min": 2, "p50": 2, "p90": 2, "max": 2, "mean": 2.0},
                "maxFamilyDepth": 1,
                "concurrentActive": {"count": 1, "min": 3, "p50": 3, "p90": 3, "max": 3, "mean": 3.0},
                "uniqueActiveSessions": 3,
                "sessionsWithMessagesCaptured": len(messages_by_session),
                "totalMessagesCaptured": sum(len(v) for v in messages_by_session.values()),
            },
            "stream": {
                "totalEvents": len(events),
                "meanEventsPerSecond": round(len(events) / (duration_ms / 1000.0), 2),
                "peak1sEventsPerSecond": 25,
                "peak10sEventsPerSecond": round(len(events) / (duration_ms / 1000.0), 2),
                "activeEventSeconds": max(1, duration_ms // 1000),
                "byType": dict(collections.Counter(e["event"]["type"] for e in events)),
                "topActiveSessionsByEvents": {root1: len(events) - 2, child1a: 2},
            },
            "deltas": {
                "textDeltaBytes": {"count": len(events) - 12, "min": 2, "p50": 6, "p90": 10, "max": 14, "mean": 6.2},
                "reasoningDeltaBytes": {"count": 0, "min": 0, "p50": 0, "p90": 0, "max": 0, "mean": 0},
                "toolInputDeltaBytes": {"count": 0, "min": 0, "p50": 0, "p90": 0, "max": 0, "mean": 0},
            },
            "tools": {
                "callsByTool": {"shell": 1, "read": 1, "subagent": 1},
                "outputBytes": {"count": 2, "min": 47, "p50": 55, "p90": 55, "max": 55, "mean": 51.0},
                "shellsCaptured": 1,
            },
            "restReads": {
                "totalRequests": 8,
                "latencyMsByKind": {"session.list": {"count": 1, "min": 4.2, "p50": 4.2, "p90": 4.2, "max": 4.2, "mean": 4.2}},
                "payloadBytesByKind": {"session.list": {"count": 1, "min": 1840, "p50": 1840, "p90": 1840, "max": 1840, "mean": 1840}},
            },
        },
        "models": copy.deepcopy(FICTIONAL_MODELS),
        "projects": projects,
        "initial": {
            "sessions": sessions,
            "activeSessionIDs": [root1, child1a, child1b],
            "messagesBySession": messages_by_session,
            "inboxesBySession": {root1: []},
            "shells": shells,
            "shellOutputs": shell_outputs,
            "permissionsByDirectory": {},
            "formsByDirectory": {},
        },
        "sessions": sessions,
        "events": events,
        "restReads": [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration", type=int, default=1200, help="Recording window in seconds (default: 1200 = 20 min)")
    parser.add_argument("--output", type=pathlib.Path, help="Output JSON path (default: ~/code/home/artifacts/workload-recordings/workload-<timestamp>.json)")
    parser.add_argument("--synthetic", action="store_true", help="Write a deterministic synthetic sample instead of recording live")
    args = parser.parse_args()

    if args.synthetic:
        out = (args.output or pathlib.Path("perf/fixtures/workload-sample.json")).expanduser().resolve()
        sample = build_synthetic_sample()
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(sample, indent=2) + "\n", encoding="utf-8")
        print(json.dumps({"written": str(out), "stats": sample["stats"]}, indent=2))
        return

    ts = time.strftime("%Y-%m-%d-%H%M%S")
    output = args.output or (DEFAULT_OUTPUT_DIR / f"workload-{ts}.json")
    recorder = LiveWorkloadRecorder(duration_seconds=args.duration, output_path=output)

    def handle_signal(*_):
        recorder.stopping.set()

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    stats = recorder.run()
    print(json.dumps({"written": str(recorder.output_path), "stats": stats}, indent=2))


if __name__ == "__main__":
    main()
