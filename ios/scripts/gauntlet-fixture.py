#!/usr/bin/env python3
"""Timed responsiveness gauntlet for the real iOS app. Standard library, loopback only.

    python3 scripts/gauntlet-fixture.py serve     # http://127.0.0.1:4120
    python3 scripts/gauntlet-fixture.py report    # fixture action -> app mark latencies

Sessions start and finish runs, ask for permission, and answer prompts on a
clock; every REST response and SSE frame can be delayed. Responses gzip when
the client asks and spend their link profile's bandwidth, as a real server's
do. DEBUG builds post marks to `/lab/mark` so both sides share one wall clock.
Operator guide and scenario list: scripts/GAUNTLET.md.
"""

import argparse
import base64
import socket
import copy
import gzip
import http.client
import json
import pathlib
import random
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

LAB = "responsiveness-gauntlet-v1"
PORT = 4120
PROJECTS = [
    {"id": "prj_gauntlet_app", "canonical": "/fixture/gauntlet/app", "name": "Gauntlet app"},
    {"id": "prj_gauntlet_api", "canonical": "/fixture/gauntlet/api", "name": "Gauntlet api"},
]
TITLES = [
    "Investigate slow startup", "Fix composer keyboard overlap", "Review push notification plan",
    "Add cursor-paged history", "Profile transcript rendering", "Tidy attachment picker",
    "Design the new session card", "Audit SSE reconnect timing",
    "Polish the native feature tour",
]
PROSE = "I found the layout issue in `SessionView.swift`. The transcript and composer share the available height, so the keyboard is a useful stress test."
LINK_PROFILES = {
    "loopback": {"rtt": 0, "jitter": 0, "bandwidthKbps": 0},
    "tailscale": {"rtt": 60, "jitter": 20, "bandwidthKbps": 0},
    "wifi-tailnet": {"rtt": 40, "jitter": 0, "bandwidthKbps": 20_000},
    "cellular": {"rtt": 180, "jitter": 0, "bandwidthKbps": 3_000},
}
# The real V2 server negotiates gzip with URLSession, which always sends
# `Accept-Encoding: gzip`; a 40-message page is 17-24 KB on the wire instead of
# 140-242 KB (perf/diagnostics-network-findings.md). `act compression` or
# `--no-gzip serve` turns it off to reproduce identity numbers.
DEFAULT_GZIP = True
# Seconds per pacing sleep. macOS rounds a sub-millisecond `time.sleep` up to
# ~12-14 ms, so pacing in 1 KB chunks made a 3 Mbps cellular response crawl.
PACING_QUANTUM = 0.02


def send_paced(body, bytes_per_second, write):
    """Write `body` at `bytes_per_second` from a token bucket whose sleeps are
    whole `PACING_QUANTUM` quanta.

    The bucket accrues bytes from a monotonic start, so a sleep that ran long
    or a write a slow receiver held up is made up in the next write instead of
    being added to the transfer; at 3 Mbps a 17 KB gzipped page is ~3 quanta
    of overhead, not 17 sleeps of timer slack."""
    started = time.monotonic()
    sent = 0
    while sent < len(body):
        due = min(len(body), max(sent + 1, int((time.monotonic() - started) * bytes_per_second)))
        write(body[sent:due])
        sent = due
        if sent < len(body):
            remaining = started + sent / bytes_per_second - time.monotonic()
            quanta = int(remaining / PACING_QUANTUM) + 1
            time.sleep(max(PACING_QUANTUM, quanta * PACING_QUANTUM))


HEAVY_SESSION = "ses_gauntlet_heavy"
HEAVY_FIXTURE = pathlib.Path(__file__).resolve().parent.parent / "perf/fixtures/heavy-session-messages.json"
# A real 500+ message V2 session with lots of tool calls (perf/fixtures/README.md),
# served as one more root session for the performance baseline (docs/performance.md).
LONG_SESSION = "ses_gauntlet_long"
LONG_FIXTURE = pathlib.Path(__file__).resolve().parent.parent / "perf/fixtures/long-session.json"
_FIXTURE_CACHE = {}


def fixture_messages(path, key):
    """Chronological messages from a captured payload, parsed once per process.
    Each call gets its own deep copy: actions mutate the messages they serve."""
    if path not in _FIXTURE_CACHE:
        payload = json.loads(path.read_text())
        # Captures are in the server's descending API order.
        _FIXTURE_CACHE[path] = list(reversed(payload[key]))
    return copy.deepcopy(_FIXTURE_CACHE[path])
def stream_parts():
    """What `_stream_reply` streams, from the long session's own parts: a
    reasoning text, a read, a grep and a shell call, a short answer, and its
    three longest Markdown answers with code blocks."""
    if "stream" not in _FIXTURE_CACHE:
        parts = [p for m in fixture_messages(LONG_FIXTURE, "messages") for p in m.get("content") or []]
        tool = lambda name: next(p for p in parts if p.get("type") == "tool" and p.get("name") == name
                                 and (p.get("state") or {}).get("status") == "completed")
        texts = sorted((p["text"] for p in parts if p.get("type") == "text" and p.get("text")), key=len)
        reasoning = max((p["text"] for p in parts if p.get("type") == "reasoning" and p.get("text")), key=len)
        _FIXTURE_CACHE["stream"] = {
            "reasoning": reasoning, "read": tool("read"), "grep": tool("grep"), "shell": tool("shell"),
            "intro": texts[len(texts) // 2],
            # Its three longest answers with code, as one long reply.
            "answer": "\n\n".join(sorted({t for t in texts if "```" in t}, key=len)[-3:]),
        }
    return copy.deepcopy(_FIXTURE_CACHE["stream"])


CATALOG_FAMILIES = ("Cirrus", "Basalt", "Ember", "Halcyon", "Quartz", "Lumen", "Sable", "Tessera", "Vireo", "Nimbus")
KINDS = ("start", "end", "ask", "question", "resolve", "create", "latency", "compression", "reset", "reply-delay", "drop", "flap", "clear-evidence", "tour-start", "tour-finish", "tour-child-start", "tour-child-end", "shell-start", "shell-end", "shell-tool-start", "switch-chrome", "child-lookup-failure", "outage", "stream", "rewrite", "crowd", "catalog")
TOUR_IMAGE = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk"
    "/A8AAusB9Wl2nAAAAABJRU5ErkJggg=="
)

TOUR_MARKDOWN_IMAGE = (
    "iVBORw0KGgoAAAANSUhEUgAAAlgAAAFACAIAAADvaZXgAAAPoklEQVR42u3caXxU5aHA4XeGTAgI"
    "CBhKFUr9EUERgsgSRDQoKNoWd6nWXaFg3S64gIiiLfYqrrjVKlda9WLBFQW0glUMICqEJUhEaXAB"
    "BFQUQUUSMtMPgzEmAbl4SWLyPJ9mJuc9W4bfn/fMmUTSW2YGAKitok4BAEIIAEIIAEIIAEIIAEII"
    "AEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEIIAEII"
    "AEIIAEIIAEIIAEIIAJUtpXruVreb8vxuAGqeeSM6VrddiqS3zBQ/AGptFKtFCCUQQA5raQglEICq"
    "zWFUBQEItfjSYNXMCH/wgAvG9vO2AKh5MoZMrW5TwyoI4Q4qqH8AiljJLazsEG6vghIIIIdV0sJK"
    "DWGFFZRAADmswhZGVRCAqlVhCyrt9plodTtyALQw1LyvT5QPuwoCsOMuVM6kMKqCANTmFkZdEQWg"
    "Nl8jjfrzMQCEWvxHZ6KmgwDU5klh1HQQgNo8KYyaDgJQmyeFUacbgNpMCAEQwlAZl3RdFwUg7OrV"
    "0d33MaEZIQBmhAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAg"
    "hAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAg"
    "hAAghAAghAAghAAghAAghKX1P/GYt+ZOTm/a+EeuZ9B5/Uset2nd6nen/rp6Hm913jcAIawCvbOz"
    "Hpn4XK/Duv7oEJ5a8nj5ig//8eTz1fN4q/O+AVRnKTXyqOql1a2XlvbE5OmXX3zOU8+9lN608ehr"
    "L9uzUYPVH63L7tm1e5/fNWrUYNRVF6bv1SQWSxkz9qG8pe+GEObPnDTh8WldOh3YqGGDex6cMOOV"
    "uZcNPrN+/Xrj7xt9wcXXJdc8f+akrkeclnww/eW5WV06PPTIU106tT/4oHaPTpzy98cmt2nd6k8j"
    "L2nYsMGTk6f//bHJO7npkpU//syLnTIPSCQSw6+/Y9VH6+bPnDTjlblvv7Ni8vMvlxn17GP3DBpy"
    "w7qP16emxqZOvO/YUwe/+fLErkecVn79Lz79wPkXX/fRmo8funf0ivdX/vm2B7O6ZJ5+yq8uv+YW"
    "/wAAauaM8LAenWfNzX3vg1Ut9mkei6UMHzLg+Rk5Zwwc9uLLc+rXSwshDP+vCx6dNOW8i0Zedd1t"
    "o0demhwVi8U+37DxrEFXX3zljSOvHBxCuPuBCV9/vbmkgqXVTU2d9PQL5wwecf3VFz0y8bmzB48Y"
    "eM7JIYQzTzvu9nsfPnPg8OTTndx0Umpq7K23l58xcNikZ/454vLfJ1+ZNj3nkYnPlR/14r/m9M7u"
    "HkLo3rVjztzceDyRXEn5JXNey+12cIdoNBKNRtq1bR1C6Na5Q86c+d79ADV2Rtin1yHt2rY+pk/P"
    "5s2aZnXOzOqaOfLGu0MIr8yaVxyPJ0vZ6hf7bJs+1kurE40Wx+PRSOTpKTNCCCtXr23YoP6ONxFP"
    "JN7KX14cjxcVbX3r7eXxeCItrW4I4da7xv/mmOwjD89qsEf9EMJObjr5NJEIM16ZG0L450uzhw8Z"
    "EEKIF8dfe2NhhaNeeGn2tVcO+seTz/c+PGvqi6+W/k9AmSVnvbagb+8ey5avyF9WcEDb1nvUr9ft"
    "4A6TnnrBux+gZoawTjS6b6sWJ5xxabIKRxzeLZay7TCj0UgkEgkhpNSpM/CSUVsKC6PRSJdO7ZMp"
    "Ktq6deOmr75tUmLHWykqKkqO2lJYWDIbCyHcPWbEiy/PeXTilOStKzu56W0bjcfjxdueFhYWhRC2"
    "FhcnV15+1HsfrGq8Z8MGe9Rvt3/Gn27563e/0XJLvpmbd8Ul53bu2C53Uf6WLYXdu2ampsY+/WyD"
    "dz9Azbw02rnTgcuWv5d8nLtw6WGHdF6Yt6xPr0NCCEcf2SMSCSGE3MX5Rx/ZI4SQfWjXwd/eFxov"
    "1aTvTlA0Go1Gdn7rHQ5s88KM2XXrxlJjsRDCTm56W8Lr1Ene3XPsUYe9MT+v9I8qHPWvV98YdF7/"
    "JUvfLZ3t8kt+s6Xw0/WfH9370AWL83MX5Z9/5klvLljirQ9QY2eEfXod8vq8xcnHm7/Zsv6zDY89"
    "Me2igaef9dt+i5Ys27x5SwjhptvHjR556emn/Kq4uPjaG+/ZwdrmL1x6/x2jBg/5405u/bEnpk0c"
    "f+uy5e9t3PRlamrspjvGjfnj5Tu56S2FhX179xxw9ikbN301cvRdpX9U4agXXpo9ZeK9Zw8e8YNL"
    "5szN/e2Jx2z4YtOiJcu6HNx+7P2PeusDJEXSW2buplV3u+l7c5qCsf2q6iBvvmHo3yY8887y9zMP"
    "bHP10IFn/n549dx0yS2pAIQQMoZMLf103oiOZoS76NFJU0YN+8M3WwpTYyk33PyXWrJpAMwIATAj"
    "DP7WKAAIIQAIIQAIIQAIIQAIIQAIIQBCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABC"
    "CABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABCCABC"
    "CABCCABCCABCCABCCABCCABCCABCuD0njH26+4CrS552O+/KE8Y+/YOjjrtt0i78qErs37d/CKHR"
    "3q1aH/7rXV7JjxwOUDOk1Mijim8tatC8ZSQaTcTjIRLZI/3n8a1FNekA2/Y99Z3pT2xc8+HGNR/u"
    "8kp+5HAAM8JqbcPKfzf5ZdsQQuOWrb9Y/X7JHKjXFbccde1f9ut9YslUr8vZQzKOOL5kYN2GjY8a"
    "eW+jvVvVbdi4x4Wjel1+S5ezhyZ/lNaoSc+LbsgeOqbnRTekNWrS9/oH6jf9WQih5yWjD+o/KITQ"
    "rE1m1gXDkqttf/w52UNv7nPNvfsc1KPCPUzfr/32Zp9lxpbZ7Xa/OTOlbr3DLh1dMlXtc8099Rrv"
    "FUKIpsT6Xv9g6h4Nu5135WGX/Tl76Jgm+7YtWXOZxSKRSHJ4rH6DMstv79DKL1nhOQQQwqq3Ln9B"
    "83adQwjN23Ve9/aC5IsZvY5b+uzDOXcOb3vUyduOPyW2an5Owcznvn2aknXBsMVPjtu45sPMkwes"
    "ys159Y5ha/Lm1omlhhAyTx6wcn5Ozp3DV87PyTx5wLr83PT9OkQikUgksmfL1iGE9DYd1i6dn1zt"
    "li835tx59esP3nhQ/8EV7mHzA7t0PfeKBj/bp+yvpNzYMrv99rQJW7dsnn3PdSVDVi+Ys3dm9xBC"
    "s7Yd1+Xndjjx/IKZU2bfPXL+w7d1PuPS7S2WSCSSr2eedEGZ5bd3aOWXLH8OAYJLo9XBx8sWZvTq"
    "9/bzjzXbv+OKnGnJF5dMHt+yS/bPO2Sl1KuffCWRiH+8bGHJqE6n/WHlvJmfvLM4hNCsbeaCCXeH"
    "ENYsmZeIx5P9yP3fu0IIqxbM6nDiebkT7m7RqccXq1dsWFWwZ4vWKWn19tqvw4pZL4QQIpHIB3Nn"
    "hBC++nRtybZCCAced3Z6Rvt/v/LsR4vnLn3ukbQ9mx5w7GnxrUV5T/1PyTLlx5bf7TJWL5zdsf+g"
    "FbOe3zsza+X8V7MuGNag2ba+1klN23aJuNxipZLcuczya/MXVHho7Y8/p/yay5xDACGsFgq/2pRI"
    "xOs1SQ8hFH3zdfLF7gNHrF44p2DmlJKbRBLFxSUTo2hKrNHevwwhvP/a9BBCtM62kxOJRkIkUn4T"
    "n76b1+GEc5u2bre+IL+4sLBZm8w6KbEtmzaEEOJbtxZt/ip8G9uSIflTHv3eTn65cePalekZ7b//"
    "AWfZseV3u4xN61al7tEwlla/8S8yFj3+10i0zpz7RhUXFUYikb0y2icrWH6x79JbbvntHVqFay59"
    "DgGCS6OhGl0dzW1//DkfL1tU8kqTVm1WL5hdJxaLpsRCRbfYvHr7VfWbNt+35zEhhPUrlu3T8ZAQ"
    "QsmHfJ+8m9fi4J4hhBYH9/zk3bziosJvNn7eotOh6wvy1xfk79fnpE+WLymZaP7g7rXskt194NVf"
    "f7r2zfFjSr9efmz53Y5EopHvt3nN4jfa9u3/2fvvhkRi/Yr85D43b991/2P6b2+xkhfLL7+9Q9vB"
    "mgGEsNpZ+9a8Vt2OTH5ol7QiZ1qvK25t1++sos1fVtjCRCIx72+37t+3f5N92y55alzrXv2yh45p"
    "3DIjedPpkmfGt8o6MnvomFZZRy55ZnwIYd3S3LQ99yr8atNn7y9Lz2i/Lj/3/zAZT6v3+rj/Lr17"
    "21N+tz8tWNrjwlHh+1dH2/Q5afWCWSGEvCfHtereO3vozW16n7ho0v3bW6xEhctXeGg7WDPAT1Qk"
    "vWXmblp1t5vySj8tGNvP6QZg52UMmVr66bwRHc0IAUAIAUAIAUAIAUAIAUAIAUAIAUAIAUAIAUAI"
    "AUAIAUAIAUAIAUAIAUAIAUAIAUAIARBCpwAAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQA"
    "IQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQAIQQA"
    "IQQAIQQAIQQAIQQAIQQAIQQAIQSA/y8pNe+QMoZM9Xvlp6VgbL9dGzi377nOHrtDj+kPmxECgBAC"
    "gBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBAC"
    "gBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACgBACwI+QUvMOqWBsP79Xaoke"
    "0x92EsCMEACEEACEEACEEACEEACEEACEEACEEACEEACEEACEEACEEACEEAAhBAAhBAAhBAAhBAAh"
    "BAAhBAAhBAAhBAAhBAAhBAAhBAAh/GHzRnQs/TRjyFSnG4CdVKYaZZpiRggAQggAP60QujoKQHXr"
    "xe4N4e67pAtA7bFbaxKtwZEHwHSw6kNoUghAde5ItManHgDTwSoOYfmYayEAO1PBSrisGK2qia0W"
    "AlDlFazi7xFqIQBVXoRo1X7aqYUAVNiCSrvXMpLeMrMyj7bbTXkVvl4wtp+3AoAEVv43Dio7hDto"
    "oRwCSGDlf++uCkK44xYqIkBt/iyw8r99XjUh3MkcAhB8cT7U3LtG/dEZAKq8CFU5IzQ1BKDKJ0XV"
    "IoRyCCCBQiiKAOInhAAQas3NMgAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAg"
    "hAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAghAAIoVMAQG32H+U221Egv8G5"
    "AAAAAElFTkSuQmCC"
)


def now_ms():
    return int(time.time() * 1000)


SIMULATOR_UDID = re.compile(r"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}")
SCREENSHOTS = {}
SCREENSHOTS_LOCK = threading.Lock()


def schedule_screenshot(body):
    """Captures the simulator display after a delay. XCUITest gestures block
    the runner until the finger lifts; this sees the screen mid-gesture."""
    udid, name = body.get("udid", ""), body.get("name", "")
    delay = body.get("delayMs", 0)
    if not SIMULATOR_UDID.fullmatch(udid) or not name or not isinstance(delay, int) or not 0 <= delay <= 30_000:
        return 400, {"error": "Expected a simulator udid, a name, and delayMs up to 30000"}

    def capture():
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "shot.png"
            result = subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", "--type=png", str(path)], capture_output=True, text=True)
            entry = {"png": base64.b64encode(path.read_bytes()).decode()} if result.returncode == 0 else {"error": result.stderr.strip()}
        with SCREENSHOTS_LOCK:
            SCREENSHOTS[name] = entry

    with SCREENSHOTS_LOCK:
        SCREENSHOTS.pop(name, None)
    threading.Timer(delay / 1000, capture).start()
    return 200, {"scheduled": name}


def screenshot_result(name):
    with SCREENSHOTS_LOCK:
        entry = SCREENSHOTS.get(name)
    return {"ready": entry is not None, **(entry or {})}


def session_id(index):
    return f"ses_gauntlet_{index:02d}"


TOUR_SESSION = session_id(9)
TOUR_CHILD = "ses_gauntlet_tour_child"
TOUR_FORM = "frm_gauntlet_tour"
SHELL_TICK_SECONDS = 0.25
SHELL_LINES = (
    "  ➜  Local:   http://localhost:3000/",
    "  ✓ Compiled /session in {ms} ms ({modules} modules)",
    "  GET /api/session 200 in {ms}ms",
    "  ○ Watching for file changes in ./OpenCode…",
    "  warn - Fast Refresh had to perform a full reload while editing SessionView.swift",
)


def shell_line(index):
    template = SHELL_LINES[index % len(SHELL_LINES)]
    return f"[{index:04d}] " + template.format(ms=12 + (index * 37) % 400, modules=180 + index % 40) + "\n"


class Fixture:
    def __init__(self):
        self.condition = threading.Condition(threading.RLock())
        self.events = []
        self.sequence = 0
        self.archive = {"timeline": [], "marks": [], "reads": []}
        self.reset()
        threading.Thread(target=self._tick_shells, daemon=True).start()

    def _tick_shells(self):
        """Running shells write a line every tick, like a dev server's log."""
        while True:
            time.sleep(SHELL_TICK_SECONDS)
            with self.condition:
                for shell_id, shell in self.shells.items():
                    if shell["status"] == "running":
                        output = self.shell_output[shell_id]
                        output += shell_line(output.count(b"\n")).encode()

    # -- control -------------------------------------------------------------

    def reset(self):
        with self.condition:
            self.gzip_enabled = getattr(self, "gzip_enabled", DEFAULT_GZIP)
            base = 1789600000000
            self.sessions = {}
            for index, title in enumerate(TITLES, start=1):
                project = PROJECTS[index % len(PROJECTS)]
                updated = base + index * 60000
                older = []
                if index == 1:
                    # The measured non-prefetched row must fill the client's
                    # initial page so decode/layout cost is not benchmarked on
                    # an unrealistically tiny five-message transcript.
                    for message_index in range(55):
                        if message_index % 2 == 0:
                            older.append({
                                "id": f"msg_{index:02d}_history_{message_index:02d}",
                                "type": "user",
                                "text": f"Historical question {message_index}: keep this page representative of a real conversation.",
                            })
                        else:
                            older.append({
                                "id": f"msg_{index:02d}_history_{message_index:02d}",
                                "type": "assistant",
                                "content": [{"type": "text", "text": PROSE + "\n\n- Preserve ordering\n- Keep the first frame measurable"}],
                            })
                self.sessions[session_id(index)] = {
                    "id": session_id(index), "projectID": project["id"], "title": title,
                    "directory": project["canonical"], "updated": updated, "idle": updated, "viewed": None,
                    "running": False, "permission": None,
                    "messages": older + [
                        {"id": f"msg_{index:02d}_user_1", "type": "user", "text": f"{title}. Show me what you find."},
                        {"id": f"msg_{index:02d}_reply_1", "type": "assistant", "content": [{"type": "text", "text": PROSE}]},
                        {"id": f"msg_{index:02d}_user_2", "type": "user", "text": "Keep the earlier messages readable."},
                        {"id": f"msg_{index:02d}_user_3", "type": "user", "text": "And leave the composer accessible."},
                        {"id": f"msg_{index:02d}_reply_2", "type": "assistant", "content": [{"type": "text", "text": f"### {title}\n\nDone. The composer stays reachable and history keeps its position."}]},
                    ],
                }
            tour = self.sessions[TOUR_SESSION]
            tour["messages"] = self._tour_messages(tool_status="completed", streaming=False)
            tour["form"] = None
            self.tour_child_running = False
            self.child_lookup_fails = False
            self.outage = False
            self.crowd_projects = []
            self.catalog = []
            self.shells = {}
            self.shell_output = {}
            self.sessions[HEAVY_SESSION] = {
                "id": HEAVY_SESSION, "projectID": PROJECTS[0]["id"], "title": "Heavy session",
                "directory": PROJECTS[0]["canonical"], "updated": base - 60_000, "idle": base - 60_000,
                "viewed": None, "running": False, "permission": None,
                # The fixture stores chronological rows and reverses them for the
                # server's descending message API.
                "messages": fixture_messages(HEAVY_FIXTURE, "data"),
            }
            self.sessions[LONG_SESSION] = {
                "id": LONG_SESSION, "projectID": PROJECTS[0]["id"], "title": "Long session",
                "directory": PROJECTS[0]["canonical"], "updated": base - 120_000, "idle": base - 120_000,
                "viewed": None, "running": False, "permission": None,
                "messages": fixture_messages(LONG_FIXTURE, "messages"),
            }
            self.flap_generation = getattr(self, "flap_generation", 0) + 1
            self.stream_generation = getattr(self, "stream_generation", 0) + 1
            self.latency = {"rtt": 0, "jitter": 0, "listExtra": 0, "bandwidthKbps": 0}
            self.reply_delay_ms = 1500
            self.drop_until = 0
            self.drop_status = None
            self.drop_streams = True
            # Reset starts a new scenario but keeps the evidence: `report`
            # spans every scenario since the fixture started.
            if hasattr(self, "timeline"):
                self.archive["timeline"] += self.timeline
                self.archive["marks"] += self.marks
                self.archive["reads"] += self.reads
                for timer in self.timers:
                    timer.cancel()
            self.timeline = []
            self.marks = []
            self.posts = []
            self.reads = []
            self.created = 0
            self.events.clear()
            self.timers = []
            self.record("latency", **self.latency)
            self.condition.notify_all()

    def emit(self, event_type, data):
        with self.condition:
            self.sequence += 1
            self.events.append((self.sequence, {"type": event_type, "data": data}))
            self.events = self.events[-200:]
            self.condition.notify_all()

    def record(self, action, session=None, **extra):
        entry = {"action": action, "sessionID": session, "t": now_ms(), **extra}
        with self.condition:
            self.timeline.append(entry)
        return entry

    def act(self, body):
        kind = body.get("action")
        if kind not in KINDS:
            raise ValueError(f"Unknown action. Choose one of: {', '.join(KINDS)}")
        sid = body.get("sessionID")
        with self.condition:
            if kind == "reset":
                self.reset()
                return self.snapshot()
            if kind == "clear-evidence":
                self.archive = {"timeline": [], "marks": [], "reads": []}
                self.timeline = []
                self.marks = []
                self.reads = []
                self.record("latency", **self.latency)
                return self.snapshot()
            if kind == "latency":
                profile = LINK_PROFILES.get(body.get("profile", ""), {})
                rtt = int(body.get("rttMs", profile.get("rtt", self.latency["rtt"])))
                jitter = int(body.get("jitterMs", profile.get("jitter", self.latency["jitter"])))
                list_extra = int(body.get("listExtraMs", profile.get("listExtra", 0)))
                bandwidth = int(body.get("bandwidthKbps", profile.get("bandwidthKbps", self.latency["bandwidthKbps"])))
                if not 0 <= rtt <= 5000 or not 0 <= jitter <= rtt + 1 or not 0 <= list_extra <= 5000 or not 0 <= bandwidth <= 1_000_000:
                    raise ValueError("Latency must satisfy 0 <= rtt <= 5000, jitter <= rtt, 0 <= listExtra <= 5000, 0 <= bandwidthKbps <= 1000000")
                self.latency = {"rtt": rtt, "jitter": jitter, "listExtra": list_extra, "bandwidthKbps": bandwidth}
                self.record("latency", **self.latency)
                return self.snapshot()
            if kind == "reply-delay":
                self.reply_delay_ms = max(0, int(body.get("ms", 1500)))
                return self.snapshot()
            if kind == "child-lookup-failure":
                # One subagent's metadata read failing, as a lookup can time out
                # on a slow link: `GET /api/session/<tour child>` answers 503.
                self.child_lookup_fails = bool(body.get("enabled", False))
                self.record("child-lookup-failure", enabled=self.child_lookup_fails)
                return self.snapshot()
            if kind == "outage":
                # The server going away: live event streams end, and every
                # API request (the stream included) answers 503 until it's
                # turned off again.
                self.outage = bool(body.get("enabled", False))
                self.record("outage", enabled=self.outage)
                self.condition.notify_all()
                return self.snapshot()
            if kind == "drop":
                # A network fault for `ms`: every API request (and the open
                # event streams) loses its connection with no response, or
                # answers `status` (e.g. 503) instead. `"streams": false`
                # leaves the event stream alone, as when one pooled request
                # connection goes stale while the stream's holds.
                ms = int(body.get("ms", 3000))
                status = body.get("status")
                if not 0 <= ms <= 120_000 or (status is not None and not 400 <= int(status) <= 599):
                    raise ValueError("Drop needs 0 <= ms <= 120000 and an optional 4xx/5xx status")
                self.drop_until = now_ms() + ms
                self.drop_status = int(status) if status is not None else None
                self.drop_streams = bool(body.get("streams", True))
                self.record("drop", ms=ms, status=self.drop_status, streams=self.drop_streams)
                self.condition.notify_all()
                return self.snapshot()
            if kind == "flap":
                # A flapping link: a `drop` of `dropMs` every `everyMs` until
                # turned off (or reset), each recorded like a single drop.
                self.flap_generation += 1
                enabled = bool(body.get("enabled", False))
                drop_ms, every_ms = int(body.get("dropMs", 3000)), int(body.get("everyMs", 10_000))
                if enabled and not 0 < drop_ms < every_ms <= 600_000:
                    raise ValueError("Flap needs 0 < dropMs < everyMs <= 600000")
                self.record("flap", enabled=enabled, dropMs=drop_ms, everyMs=every_ms)
                if enabled:
                    threading.Thread(target=self._flap, args=(self.flap_generation, drop_ms, every_ms), daemon=True).start()
                return self.snapshot()
            if kind == "compression":
                self.gzip_enabled = bool(body.get("enabled", False))
                self.record("compression", enabled=self.gzip_enabled)
                return self.snapshot()
            if kind == "catalog":
                # A heavy user's model catalogue: `providers` providers of
                # `models` models each, every other one with thinking levels
                # (the model-picker scenarios). The session's model stays first.
                providers, per = int(body.get("providers", 14)), int(body.get("models", 18))
                if not 1 <= providers <= 40 or not 1 <= per <= 60:
                    raise ValueError("Catalog needs 1 <= providers <= 40 and 1 <= models <= 60")
                self.catalog = [
                    {"modelID": f"model-{p:02d}-{m:02d}", "providerID": f"provider-{p:02d}",
                     "name": f"{CATALOG_FAMILIES[(p + m) % len(CATALOG_FAMILIES)]} {m + 1}.{p % 5}",
                     "enabled": True, "status": "active", "limit": {"context": 200000},
                     **({"variants": [{"id": v} for v in ("low", "medium", "high", "max")]} if m % 2 == 0 else {})}
                    for p in range(1, providers + 1) for m in range(per)
                ]
                self.record("catalog", providers=providers, models=per)
                return self.snapshot()
            if kind == "crowd":
                # A drawer at a heavy user's scale: `count` more sessions,
                # newest first, spread over the two projects and `projects`
                # more, so the list scrolls (the drawer-scroll scenario).
                count, extra = int(body.get("count", 50)), int(body.get("projects", 6))
                if not 1 <= count <= 200 or not 0 <= extra <= 20:
                    raise ValueError("Crowd needs 1 <= count <= 200 and 0 <= projects <= 20")
                self.crowd_projects = [{"id": f"prj_gauntlet_crowd_{i}", "canonical": f"/fixture/gauntlet/crowd-{i}",
                                        "name": f"Crowd {i}"} for i in range(1, extra + 1)]
                pool, t = PROJECTS + self.crowd_projects, now_ms()
                for i in range(1, count + 1):
                    sid, project, updated = f"ses_gauntlet_crowd_{i:02d}", pool[i % len(pool)], t - i * 90_000
                    self.sessions[sid] = {
                        "id": sid, "projectID": project["id"], "title": f"{TITLES[i % len(TITLES)]} ({i})",
                        "directory": project["canonical"], "updated": updated, "idle": updated, "viewed": updated,
                        "running": False, "permission": None, "messages": [
                            {"id": f"msg_{sid}_user", "type": "user", "text": f"Crowd session {i}. Show me what you find."},
                            {"id": f"msg_{sid}_reply", "type": "assistant", "content": [{"type": "text", "text": PROSE}]},
                        ],
                    }
                    self.emit("session.created", {"sessionID": sid})
                self.record("crowd", count=count, projects=extra)
                return self.snapshot()
            if kind == "create":
                self.created += 1
                project = PROJECTS[0]
                session = self._create(project["canonical"], body.get("title") or f"Created session {self.created}")
                self.record("create", session["id"])
                return self.snapshot()
            session = self.sessions.get(sid)
            if session is None:
                raise ValueError("Unknown sessionID")
            if kind == "start":
                self._start(session)
                self.record("start", sid)
            elif kind == "switch-chrome":
                # A completed reply with usage and a server-admitted queue,
                # retained while visiting other sessions.
                for message in reversed(session["messages"]):
                    if message.get("type") == "assistant":
                        message.update(model={"id": "gauntlet-model", "providerID": "gauntlet"},
                                       tokens={"input": 80000, "output": 0, "reasoning": 0,
                                               "cache": {"read": 0, "write": 0}})
                        break
                session["inbox"] = [{"id": "msg_switch_queued", "type": "user", "delivery": "queue",
                                     "payload": {"text": "Check the result when this finishes"}}]
                self.emit("session.inbox.enqueued", {"sessionID": sid, "inboxID": "msg_switch_queued"})
                self.record("switch-chrome", sid)
            elif kind == "end":
                self._finish(session, body.get("text") or "Finished. Nothing else needed.")
                self.record("end", sid)
            elif kind == "ask":
                self._ask(session)
                self.record("ask", sid)
            elif kind == "question":
                self._question(session)
                self.record("ask", sid)
            elif kind == "resolve":
                self._resolve(session)
                self.record("resolve", sid)
            elif kind == "shell-start":
                # A user `!` command: the server flags it as background work.
                # `bytes` seeds earlier output, to exercise Load Earlier.
                shell_id = self._start_shell(session, body.get("text") or "bun dev", background=True,
                                             seed=int(body.get("bytes", 0)))
                self.record("shell-start", sid, shellID=shell_id)
            elif kind == "shell-tool-start":
                # The agent runs a shell tool and waits on it: foreground work
                # the app can offer to move to the background.
                command = body.get("text") or "bun run build --watch"
                shell_id = self._start_shell(session, command, background=False)
                started = now_ms() - int(body.get("elapsedMs", 0))
                message_id = f"msg_{sid}_fg_{shell_id}"
                session["messages"].append({"id": message_id, "type": "assistant", "content": [{
                    "type": "tool", "id": f"call_{shell_id}", "name": "shell",
                    "time": {"created": started, "ran": started},
                    "state": {"status": "running", "input": {"command": command, "description": "Build and watch"},
                              "metadata": {"shellID": shell_id}, "content": []},
                }]})
                self._start(session)
                self.emit("session.message.content.updated", {"sessionID": sid, "messageID": message_id})
                self.record("shell-tool-start", sid, shellID=shell_id)
            elif kind == "stream":
                # A long reply streamed like a model: reasoning, tool calls,
                # then Markdown with code, a step at a time (`_stream_reply`).
                pace = int(body.get("paceMs", 30))
                if not 5 <= pace <= 1000:
                    raise ValueError("Stream needs 5 <= paceMs <= 1000")
                self._start(session)
                worker = threading.Thread(target=self._stream_reply, args=(sid, self.stream_generation, pace), daemon=True)
                worker.start()
                self.record("stream", sid, paceMs=pace)
            elif kind == "rewrite":
                # History changed while the app was away: each answer `fromEnd`
                # messages back grows a paragraph, and `append` short answers
                # land after the last. No events: a reconnect's snapshot is
                # the only way the app learns of it.
                edited, appended = self._rewrite(session, [int(k) for k in body.get("fromEnd", [2, 28])],
                                                 int(body.get("append", 2)))
                self.record("rewrite", sid, edited=edited, appended=appended)
            elif kind == "shell-end":
                exit_code = int(body.get("exit", 0))
                for shell_id, shell in self.shells.items():
                    if shell["metadata"]["sessionID"] == sid and shell["status"] == "running":
                        shell.update(status="exited", exit=exit_code)
                        shell["time"]["completed"] = now_ms()
                        self.shell_output[shell_id] += f"Process exited with code {exit_code}\n".encode()
                        self.emit("shell.exited", {"id": shell_id, "exit": exit_code, "status": "exited"})
                self.record("shell-end", sid)
            elif kind in ("tour-child-start", "tour-child-end"):
                self.tour_child_running = kind == "tour-child-start"
                event = "session.execution.started" if self.tour_child_running else "session.execution.succeeded"
                self.emit(event, {"sessionID": TOUR_CHILD})
                self.record("start" if self.tour_child_running else "end", TOUR_CHILD)
            elif kind == "tour-start":
                if sid != TOUR_SESSION:
                    raise ValueError("tour-start requires the tour session")
                session["messages"] = self._tour_messages(tool_status="running", streaming=True)
                self._start(session)
                self.record("start", sid)
            elif kind == "tour-finish":
                if sid != TOUR_SESSION:
                    raise ValueError("tour-finish requires the tour session")
                session["messages"] = self._tour_messages(tool_status="completed", streaming=False)
                session["running"] = False
                session["updated"] = session["idle"] = now_ms()
                self.emit("session.execution.succeeded", {"sessionID": sid})
                self.record("end", sid)
            return self.snapshot()

    def _rewrite(self, session, from_end, append):
        messages, edited = session["messages"], []
        for back in from_end:
            message = messages[-back] if 0 < back <= len(messages) else {}
            text = next((p for p in message.get("content", []) if p.get("type") == "text"), None)
            if message.get("type") != "assistant" or text is None:
                raise ValueError(f"Rewrite needs an answer with text {back} messages from the end")
            text["text"] += ("\n\nEdited while you were away: this answer gained a paragraph, so its row grows "
                             "by a few lines and every row below it moves down unless the list holds its place.")
            edited.append(message["id"])
        appended = []
        for index in range(append):
            message_id = f"msg_rewrite_{now_ms()}_{index}"
            messages.append({"id": message_id, "type": "assistant", "agent": "build",
                             "model": {"id": "gauntlet-model", "providerID": "gauntlet"},
                             "time": {"created": now_ms(), "completed": now_ms()}, "finish": "stop", "cost": 0,
                             "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}},
                             "content": [{"type": "text", "text": f"Added while you were away, {index + 1} of {append}."}]})
            appended.append(message_id)
        session["updated"] = now_ms()
        return edited, appended

    def _stream_reply(self, sid, generation, pace_ms):
        """Three steps, each its own assistant message as on a V2 server:
        reasoning with a read and a grep, a short answer with a shell call,
        then the long session's longest Markdown answer with code. Two words
        a delta every `pace_ms`; the REST messages follow along, so a reload
        mid-stream shows what has streamed. Ends with a `fixture_stream_end` mark."""
        parts = stream_parts()
        tokens = {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}
        steps = [
            [("reasoning", parts["reasoning"]), ("tool", parts["read"]), ("tool", parts["grep"])],
            [("text", parts["intro"]), ("tool", parts["shell"])],
            [("text", parts["answer"])],
        ]

        def live():
            session = self.sessions.get(sid)
            return session is not None and session["running"] and self.stream_generation == generation

        for index, step in enumerate(steps):
            message_id = f"msg_stream_{now_ms()}_{index}"
            with self.condition:
                if not live():
                    return
                message = {"id": message_id, "type": "assistant", "agent": "build",
                           "model": {"id": "gauntlet-model", "providerID": "gauntlet"},
                           "time": {"created": now_ms()}, "content": []}
                self.sessions[sid]["messages"].append(message)
                self.emit("session.step.started", {"sessionID": sid, "assistantMessageID": message_id, "agent": "build",
                          "model": {"providerID": "gauntlet", "id": "gauntlet-model"}, "started": now_ms()})
            ordinals = {"text": 0, "reasoning": 0}
            for kind, source in step:
                base = {"sessionID": sid, "assistantMessageID": message_id}
                if kind == "tool":
                    part = copy.deepcopy(source)
                    part["id"] = f"call_stream_{now_ms()}_{len(message['content'])}"
                    final_state = part["state"]
                    with self.condition:
                        if not live():
                            return
                        part["state"] = {"status": "running", "input": final_state.get("input", {}), "content": []}
                        message["content"].append(part)
                        self.emit("session.tool.input.started", {**base, "id": part["id"], "name": part["name"]})
                        self.emit("session.tool.called", {**base, "id": part["id"], "input": final_state.get("input", {}), "executed": True})
                    time.sleep(0.6)
                    with self.condition:
                        if not live():
                            return
                        part["state"] = final_state
                        self.emit("session.tool.success", {**base, "id": part["id"], "content": final_state.get("content", []),
                                  "metadata": final_state.get("metadata", {})})
                    continue
                ordinal = ordinals[kind]
                ordinals[kind] += 1
                part = {"type": kind, "text": ""}
                with self.condition:
                    if not live():
                        return
                    message["content"].append(part)
                    self.emit(f"session.{kind}.started", {**base, "ordinal": ordinal})
                words = re.findall(r"\s*\S+", source)
                # Paced on the wall clock: a slow tick sends the words it
                # fell behind on in one delta, as a busy server batches them.
                started, sent = time.monotonic(), 0
                while sent < len(words):
                    time.sleep(max(0.0, started + (sent // 2 + 1) * pace_ms / 1000 - time.monotonic()))
                    due = min(len(words), max(sent + 2, int((time.monotonic() - started) * 1000 / pace_ms) * 2))
                    delta, sent = "".join(words[sent:due]), due
                    with self.condition:
                        if not live():
                            return
                        part["text"] += delta
                        self.emit(f"session.{kind}.delta", {**base, "ordinal": ordinal, "delta": delta})
                with self.condition:
                    part["text"] = source
                    self.emit(f"session.{kind}.ended", {**base, "ordinal": ordinal, "text": source})
            with self.condition:
                if not live():
                    return
                last = index == len(steps) - 1
                message.update(finish="stop" if last else "tool-calls", cost=0, tokens=copy.deepcopy(tokens))
                message["time"]["completed"] = now_ms()
                self.emit("session.step.ended", {"sessionID": sid, "assistantMessageID": message_id,
                          "finish": message["finish"], "cost": 0, "tokens": copy.deepcopy(tokens)})
        with self.condition:
            if not live():
                return
            session = self.sessions[sid]
            session["running"] = False
            session["updated"] = session["idle"] = now_ms()
            self.emit("session.execution.succeeded", {"sessionID": sid})
            self.record("end", sid, auto=True)
            self.marks.append({"name": "fixture_stream_end", "sessionID": sid, "t": now_ms(), "received": now_ms()})

    def _flap(self, generation, drop_ms, every_ms):
        while True:
            with self.condition:
                if self.flap_generation != generation:
                    return
                self.drop_until = now_ms() + drop_ms
                self.drop_status = None
                self.drop_streams = True
                self.record("drop", ms=drop_ms, status=None, streams=True, flap=True)
                self.condition.notify_all()
            time.sleep(every_ms / 1000)

    def _start_shell(self, session, command, background, seed=0):
        shell_id = f"sh_gauntlet_{len(self.shells) + 1}"
        metadata = {"sessionID": session["id"], **({"background": True} if background else {})}
        self.shells[shell_id] = {
            "id": shell_id, "status": "running", "command": command,
            "cwd": session["directory"], "shell": "/bin/zsh", "file": f"/tmp/{shell_id}.out",
            "metadata": metadata, "time": {"started": now_ms()},
        }
        output = bytearray(f"$ {command.splitlines()[0] if command else ''}\n".encode())
        while len(output) < seed:
            output += shell_line(output.count(b"\n")).encode()
        self.shell_output[shell_id] = output
        self.emit("shell.created", {"info": copy.deepcopy(self.shells[shell_id])})
        return shell_id

    def shell_route(self, path, query):
        """`GET /api/shell/{id}` and `/output`, as `packages/core/src/shell.ts` pages them."""
        match = re.fullmatch(r"/api/shell/([^/]+)(/output)?", path)
        directory = query.get("location[directory]", [None])[0]
        shell = self.shells.get(match[1]) if match else None
        if directory is None:
            return 400, {"error": "Expected location[directory]"}
        if shell is None or shell["cwd"] != directory:
            return 404, {"_tag": "ShellNotFoundError", "message": f"Shell command not found: {match[1] if match else path}"}
        if not match[2]:
            return 200, {"location": {"directory": directory}, "data": copy.deepcopy(shell)}
        output = self.shell_output[shell["id"]]
        try:
            cursor = int(float(query.get("cursor", ["0"])[0]))
            limit = int(float(query.get("limit", ["65536"])[0]))
        except ValueError:
            return 400, {"error": "Expected numeric cursor and limit"}
        size = len(output)
        if cursor >= size:
            page = {"output": "", "cursor": size, "size": size, "truncated": False}
        else:
            start = max(0, cursor)
            chunk = bytes(output[start:start + max(0, limit)])
            page = {"output": chunk.decode("utf-8", "replace"), "cursor": start + len(chunk), "size": size, "truncated": False}
        return 200, {"location": {"directory": directory}, "data": page}

    def remove_shell(self, path, query):
        match = re.fullmatch(r"/api/shell/([^/]+)", path)
        if not match or query.get("location[directory]", [None])[0] is None:
            return 400, {"error": "Expected /api/shell/{id}?location[directory]="}
        with self.condition:
            shell = self.shells.pop(match[1], None)
            if shell is not None:
                del self.shell_output[shell["id"]]
                self.posts.append({"path": path, "method": "DELETE", "t": now_ms()})
                self.record("shell-stop", shell["metadata"]["sessionID"], shellID=shell["id"])
                self.emit("shell.deleted", {"id": shell["id"]})
        return 204, None

    def _background(self, session):
        """Moves the run's blocking shell tools into background observation."""
        moved = []
        for message in session["messages"]:
            for part in message.get("content") or []:
                state = part.get("state") or {}
                if part.get("type") != "tool" or part.get("name") != "shell" or state.get("status") != "running":
                    continue
                shell_id = state["metadata"]["shellID"]
                text = f"Command moved to the background (shell ID: {shell_id}).\nOutput is streaming to: /tmp/{shell_id}.out"
                state.update(status="completed", content=[{"type": "text", "text": text}])
                part["time"]["completed"] = now_ms()
                self.emit("session.tool.success", {"sessionID": session["id"], "assistantMessageID": message["id"],
                          "id": part["id"], "content": [{"type": "text", "text": text}], "metadata": {"shellID": shell_id}})
                moved.append(shell_id)
        self.posts.append({"path": f"/api/session/{session['id']}/background", "moved": moved, "t": now_ms()})
        self.record("background", session["id"], moved=moved)
        if moved and session["running"]:
            # The agent gets its tool result and carries on, streaming a reply.
            timer = threading.Timer(0.4, self._streamed_finish, (session["id"],
                                    "The build keeps watching in the background. I’ll pick up its output when you need it."))
            timer.daemon = True
            timer.start()
            self.timers.append(timer)

    def _streamed_finish(self, sid, text):
        with self.condition:
            session = self.sessions.get(sid)
            if not session or not session["running"]:
                return
            reply_id = f"msg_{sid}_reply_{now_ms()}"
            session["messages"].append({"id": reply_id, "type": "assistant", "content": [{"type": "text", "text": text}]})
            self.emit("session.text.started", {"sessionID": sid, "assistantMessageID": reply_id, "ordinal": 0})
            self.emit("session.text.ended", {"sessionID": sid, "assistantMessageID": reply_id, "ordinal": 0, "text": text})
            self.emit("session.step.ended", {"sessionID": sid, "assistantMessageID": reply_id, "finish": "stop", "cost": 0,
                      "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}})
            session["running"] = False
            session["updated"] = session["idle"] = now_ms()
            self.emit("session.execution.succeeded", {"sessionID": sid})
            self.record("end", sid, auto=True)

    def mark(self, body):
        if not isinstance(body, dict) or not isinstance(body.get("name"), str):
            raise ValueError("Expected {name: string, sessionID?: string, t?: number}")
        entry = {**body, "name": body["name"], "sessionID": body.get("sessionID"),
                 "t": int(body.get("t") or now_ms()), "received": now_ms()}
        with self.condition:
            self.marks.append(entry)
            # The smoothness suite posts two frame windows a second.
            self.marks = self.marks[-20000:]
        return entry

    def record_read(self, method, path, query, started, status, response_bytes):
        entry = {
            "method": method, "path": path, "query": query,
            "start": started, "end": now_ms(), "status": status,
            "responseBytes": response_bytes,
        }
        entry["duration"] = entry["end"] - entry["start"]
        with self.condition:
            self.reads.append(entry)
            self.reads = self.reads[-5000:]
        return entry

    # -- choreography ---------------------------------------------------------

    def _tour_messages(self, tool_status, streaming):
        tool_output = "Inspecting SessionView.swift…\n✓ message identity\n" + (
            "Checking drawer gestures…" if tool_status == "running" else "✓ drawer gestures\n2 checks passed."
        )
        streamed = (
            "I’m tracing the transcript and drawer states now…"
            if streaming else
            "## Tour ready\n\nThe transcript stays readable while updates arrive, and every control remains native.\n\n| Area | Result |\n| --- | --- |\n| Messages | Stable |\n| Drawer | Responsive |"
        )
        return [
            {"id": "msg_tour_user", "type": "user", "text": "Give me a quick tour of the session experience."},
            {"id": "msg_tour_image", "type": "user", "text": "Here’s the tiny reference image.",
             "files": [{"mime": "image/png", "data": TOUR_IMAGE}]},
            {"id": "msg_tour_markdown", "type": "assistant", "content": [{"type": "text", "text":
                "## What we’ll verify\n\n- Streaming answers stay anchored\n- `inline code` remains legible\n- Tools and requests are easy to scan\n\n![Agent image preview](data:image/png;base64," + TOUR_MARKDOWN_IMAGE + ")\n\n```swift\nstruct TourBeat {\n  let title: String\n  let isReady: Bool\n  let detail = \"A deliberately long line that proves horizontal code scrolling wins before the session drawer\"\n}\n```"}]},
            {"id": "msg_tour_tool", "type": "assistant", "content": [{"type": "tool", "id": "call_tour_shell", "name": "shell", "state": {
                "status": tool_status,
                "input": {"command": "swift test --filter FeatureTour", "description": "Verify the native tour"},
                "content": [{"type": "text", "text": tool_output}],
            }}]},
            {"id": "msg_tour_stream", "type": "assistant", "content": [{"type": "text", "text": streamed}]},
            {"id": "msg_tour_compaction", "type": "compaction"},
            {"id": "msg_tour_delegate", "type": "assistant", "content": [{"type": "tool", "id": "call_tour_delegate", "name": "subagent", "state": {
                "status": "completed", "input": {"agent": "general", "description": "Review the drawer choreography"},
                "metadata": {"sessionID": TOUR_CHILD, "status": "running"}, "content": [],
            }}]},
            {"id": "msg_tour_delegate_done", "type": "synthetic", "description": "Review the drawer choreography",
             "text": f'<subagent sessionID="{TOUR_CHILD}" state="completed">\nDrawer choreography looks good.\n</subagent>',
             "metadata": {"source": "subagent", "childID": TOUR_CHILD, "state": "completed", "agent": "General"}},
        ]

    def _create(self, directory, title):
        index = len(self.sessions) + 1
        sid = f"ses_gauntlet_new_{index:02d}"
        project = next(p for p in PROJECTS if p["canonical"] == directory)
        t = now_ms()
        self.sessions[sid] = {
            "id": sid, "projectID": project["id"], "title": title, "directory": directory,
            "updated": t, "idle": t, "viewed": None, "running": False, "permission": None, "messages": [],
        }
        self.emit("session.created", {"sessionID": sid})
        return self.sessions[sid]

    def _start(self, session):
        session["running"] = True
        session["updated"] = now_ms()
        self.emit("session.execution.started", {"sessionID": session["id"]})

    def _finish(self, session, text):
        count = sum(1 for m in session["messages"] if m["type"] == "assistant") + 1
        session["messages"].append({"id": f"{session['id']}_reply_{count}_{now_ms()}", "type": "assistant",
                                    "content": [{"type": "text", "text": text}]})
        session["running"] = False
        session["updated"] = session["idle"] = now_ms()
        self.emit("session.execution.succeeded", {"sessionID": session["id"]})
        self.condition.notify_all()

    def _ask(self, session):
        session["permission"] = {
            "id": f"per_{session['id']}", "sessionID": session["id"], "action": "shell",
            "resources": ["swift test --filter SessionLayoutTests"], "save": ["swift test *"],
            "metadata": {"description": "Run the layout tests"},
        }
        if not session["running"]:
            self._start(session)
        self.emit("permission.asked", {"sessionID": session["id"]})

    def _question(self, session):
        session["form"] = {
            "id": TOUR_FORM, "sessionID": session["id"], "title": "Tour question",
            "metadata": {"kind": "question", "tool": {"messageID": "msg_tour_question", "id": "call_tour_question"}},
            "fields": [{
                "key": "focus", "type": "string", "title": "Next stop",
                "description": "What should the tour show next?", "custom": True,
                "options": [
                    {"value": "Session drawer", "label": "Session drawer", "description": "Pins, search, and status at a glance."},
                    {"value": "New session", "label": "New session", "description": "Choose a folder and model."},
                ],
            }],
        }
        if not session["running"]:
            self._start(session)
        self.emit("form.created", {"form": copy.deepcopy(session["form"])})

    def _resolve(self, session):
        session["permission"] = None
        session["form"] = None
        self.emit("permission.replied", {"sessionID": session["id"]})

    def _prompt(self, session, body):
        text = body.get("text", "") if isinstance(body, dict) else ""
        message_id = body.get("id") if isinstance(body, dict) else None
        if not isinstance(message_id, str) or not message_id.startswith("msg_"):
            return 422, {"error": "Expected a client-minted msg_ id"}
        if any(m["id"] == message_id for m in session["messages"]):
            return 200, {"data": {"id": message_id}}
        session["messages"].append({"id": message_id, "type": "user", "text": text})
        self.posts.append({"path": f"/api/session/{session['id']}/prompt", "id": message_id, "text": text, "t": now_ms()})
        self.record("prompt", session["id"], messageID=message_id)
        self._start(session)
        tour_reply_id = f"msg_tour_send_reply_{message_id}"
        if session["id"] == TOUR_SESSION:
            session["messages"].append({
                "id": tour_reply_id, "type": "assistant",
                "content": [{"type": "text", "text": ""}],
            })
        self.emit("session.inbox.enqueued", {"sessionID": session["id"], "inboxID": message_id,
                  "item": {"type": "user", "delivery": "interrupt", "payload": {"text": text}}})
        if session["id"] == TOUR_SESSION:
            self.emit("session.step.started", {"sessionID": session["id"], "assistantMessageID": tour_reply_id,
                      "agent": "build", "model": {"providerID": "fixture", "id": "fixture-model"}, "started": now_ms()})
            self.emit("session.text.started", {"sessionID": session["id"], "assistantMessageID": tour_reply_id, "ordinal": 0})
            timer = threading.Timer(self.reply_delay_ms / 1000, self._timed_tour_finish,
                                    (session["id"], tour_reply_id))
        else:
            reply = f"Reply to: {text[:60]}"
            timer = threading.Timer(self.reply_delay_ms / 1000, self._timed_finish, (session["id"], reply))
        timer.daemon = True
        timer.start()
        self.timers.append(timer)
        return 200, {"data": {"id": message_id}}

    def _timed_finish(self, sid, reply):
        with self.condition:
            session = self.sessions.get(sid)
            if session and session["running"]:
                self._finish(session, reply)
                self.record("end", sid, auto=True)

    def _timed_tour_finish(self, sid, reply_id):
        final = "The reply streams in beneath the anchored bubble, one native update at a time."
        for chunk in ("The reply streams in ", "beneath the anchored bubble, ", "one native update at a time."):
            with self.condition:
                session = self.sessions.get(sid)
                if not session or not session["running"]:
                    return
            self.emit("session.text.delta", {"sessionID": sid, "assistantMessageID": reply_id,
                      "ordinal": 0, "delta": chunk})
            time.sleep(0.09)
        with self.condition:
            session = self.sessions.get(sid)
            if not session or not session["running"]:
                return
            reply = next((message for message in session["messages"] if message["id"] == reply_id), None)
            if reply:
                reply["content"][0]["text"] = final
            self.emit("session.text.ended", {"sessionID": sid, "assistantMessageID": reply_id,
                      "ordinal": 0, "text": final})
            self.emit("session.step.ended", {"sessionID": sid, "assistantMessageID": reply_id,
                      "finish": "stop", "cost": 0,
                      "tokens": {"input": 0, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}})
            session["running"] = False
            session["updated"] = session["idle"] = now_ms()
            self.emit("session.execution.succeeded", {"sessionID": sid})
            self.record("end", sid, auto=True)

    # -- read model -----------------------------------------------------------

    def _sleep(self, ms):
        if ms > 0:
            time.sleep(ms / 1000)

    def one_way(self):
        """Half an RTT with jitter: the request leg, the response leg, or a pushed SSE frame."""
        with self.condition:
            rtt, jitter = self.latency["rtt"], self.latency["jitter"]
        return max(0.0, (rtt + random.uniform(-jitter, jitter)) / 2)

    def before_read(self):
        self._sleep(self.one_way())

    def dropping(self, path=""):
        """The status a dropped request answers (0: lose the connection), or None."""
        with self.condition:
            if now_ms() >= self.drop_until or (path == "/api/event" and not self.drop_streams):
                return None
            return self.drop_status or 0

    def after_read(self, path):
        """The session list is the heavy call on a real server; `listExtra` lets it
        land after `/api/session/active` so an execution event can slip in between."""
        extra = self.latency["listExtra"] if path == "/api/session" else 0
        self._sleep(self.one_way() + extra)

    def snapshot(self):
        with self.condition:
            return copy.deepcopy({
                "lab": LAB, "latency": self.latency, "gzipEnabled": self.gzip_enabled, "replyDelayMs": self.reply_delay_ms,
                "sessions": [{"id": s["id"], "title": s["title"], "running": s["running"],
                              "needsInput": s["permission"] is not None, "messages": len(s["messages"])}
                             for s in self.sessions.values()],
                "timeline": self.timeline, "marks": self.marks, "posts": self.posts, "reads": self.reads,
                "archive": self.archive,
            })

    def wire_session(self, session):
        value = {
            "id": session["id"], "projectID": session["projectID"], "title": session["title"],
            "time": {"updated": session["updated"], "idle": session["idle"]},
            "location": {"directory": session["directory"]},
            "model": {"id": "gauntlet-model", "providerID": "gauntlet"},
        }
        if session["viewed"] is not None:
            value["time"]["viewed"] = session["viewed"]
        return value

    def wire_tour_child(self):
        root = self.sessions[TOUR_SESSION]
        return {
            "id": TOUR_CHILD, "parentID": TOUR_SESSION, "projectID": root["projectID"],
            "title": "Review the drawer choreography", "agent": "General",
            "time": {"updated": root["updated"], "idle": root["idle"]},
            "location": {"directory": root["directory"]},
            "model": {"id": "gauntlet-model", "providerID": "gauntlet"},
        }

    def get(self, path, query):
        with self.condition:
            if path == "/lab/state":
                return 200, self.snapshot()
            if path == "/lab/marks":
                # Marks by name (`name` repeats; a trailing * matches a prefix),
                # across resets: cheaper to poll than the whole state.
                names = query.get("name", [])
                def wanted(mark):
                    return not names or any(mark["name"] == n or (n.endswith("*") and mark["name"].startswith(n[:-1])) for n in names)
                marks = [m for m in self.archive["marks"] + self.marks if wanted(m)]
                return 200, {"marks": sorted(marks, key=lambda m: m["t"])}
            if path == "/lab/perf":
                # Every mark and fixture action across resets, without the
                # row evidence (lists and objects) that runs to megabytes.
                def scalars(entry):
                    return {k: v for k, v in entry.items() if not isinstance(v, (list, dict))}
                return 200, {
                    "marks": sorted((scalars(m) for m in self.archive["marks"] + self.marks), key=lambda m: m["t"]),
                    "timeline": sorted(self.archive["timeline"] + self.timeline, key=lambda e: e["t"]),
                }
            if path == "/api/info":
                return 200, {"version": "gauntlet", "pid": PORT}
            if path == "/api/project":
                return 200, copy.deepcopy(PROJECTS + self.crowd_projects)
            if path == "/api/session":
                parent = query.get("parentID", [None])[0]
                if parent == TOUR_SESSION:
                    return 200, {"data": [self.wire_tour_child()]}
                if parent not in (None, "null"):
                    return 200, {"data": []}
                rows = sorted(self.sessions.values(), key=lambda s: s["updated"], reverse=True)
                limit = int(query.get("limit", [50])[0])
                return 200, {"data": [self.wire_session(s) for s in rows[:limit]]}
            if path == "/api/session/active":
                active = {sid: {"type": "busy"} for sid, s in self.sessions.items() if s["running"]}
                if self.tour_child_running:
                    active[TOUR_CHILD] = {"type": "busy"}
                return 200, {"data": active}
            if path in ("/api/model", "/api/model/default"):
                model = {"modelID": "gauntlet-model", "providerID": "gauntlet", "name": "Gauntlet model", "enabled": True, "status": "active", "limit": {"context": 100000},
                         **({"variants": [{"id": v} for v in ("low", "medium", "high", "max")]} if self.catalog else {})}
                return 200, {"data": [model] + copy.deepcopy(self.catalog) if path == "/api/model" else model}
            if path == "/api/question/request":
                return 404, {"error": "Route removed: questions are forms"}
            if path == "/api/shell":
                directory = query.get("location[directory]", [None])[0]
                if directory is None:
                    return 400, {"error": "Expected location[directory]"}
                running = [copy.deepcopy(s) for s in self.shells.values()
                           if s["cwd"] == directory and s["status"] == "running"]
                return 200, {"location": {"directory": directory}, "data": running}
            if path.startswith("/api/shell/"):
                return self.shell_route(path, query)
            if path in ("/api/permission/request", "/api/form"):
                directory = query.get("location[directory]", [None])[0]
                if directory is None:
                    return 400, {"error": "Expected location[directory]"}
                if path == "/api/form":
                    pending = [copy.deepcopy(s["form"]) for s in self.sessions.values()
                               if s.get("form") and s["directory"] == directory]
                    return 200, {"data": pending}
                pending = [copy.deepcopy(s["permission"]) for s in self.sessions.values()
                           if s["permission"] and s["directory"] == directory]
                return 200, {"data": pending}
            match = re.fullmatch(r"/api/session/([^/]+)(?:/(.*))?", path)
            if match and match[1] == TOUR_CHILD:
                suffix = match[2]
                if suffix is None:
                    if self.child_lookup_fails:
                        return 503, {"error": "Lookup timed out"}
                    return 200, {"data": self.wire_tour_child()}
                if suffix == "inbox":
                    return 200, {"data": []}
                if suffix == "message":
                    return 200, {"data": [
                        {"id": "msg_tour_child_reply", "type": "assistant", "content": [{"type": "text", "text": "## Drawer review\n\nPinned sessions, search, and the close gesture all look ready."}]},
                        {"id": "msg_tour_child_user", "type": "user", "text": "Review the drawer choreography."},
                    ]}
            if match and match[1] in self.sessions:
                session, suffix = self.sessions[match[1]], match[2]
                if suffix is None:
                    return 200, {"data": self.wire_session(session)}
                if suffix == "inbox":
                    return 200, {"data": copy.deepcopy(session.get("inbox", []))}
                if suffix == "message":
                    rows = list(reversed(session["messages"]))
                    limit = max(1, min(int(query.get("limit", [200])[0]), 200))
                    offset = 0
                    if "cursor" in query:
                        try:
                            offset = int(query["cursor"][0])
                        except ValueError:
                            return 400, {"error": "Invalid history cursor"}
                    end = offset + limit
                    cursor = {"next": str(end)} if end < len(rows) else {}
                    return 200, {"data": rows[offset:end], "cursor": cursor}
                message = re.fullmatch(r"message/([^/]+)", suffix)
                if message:
                    found = next((m for m in session["messages"] if m["id"] == message[1]), None)
                    return (200, {"data": found}) if found else (404, {"error": "Unknown message"})
            return 404, {"error": f"Gauntlet route not implemented: {path}"}

    def post(self, path, body):
        if path == "/api/session":
            directory = (body or {}).get("location", {}).get("directory") if isinstance(body, dict) else None
            if directory not in {p["canonical"] for p in PROJECTS}:
                return 400, {"error": "Unknown project directory"}
            with self.condition:
                session = self._create(directory, "New Session")
                self.record("create", session["id"], viaAPI=True)
                return 200, {"data": self.wire_session(session)}
        match = re.fullmatch(r"/api/(experimental/)?session/([^/]+)/(.+)", path)
        if not match or match[2] not in self.sessions or bool(match[1]) != (match[3] == "wait"):
            return 404, {"error": "Gauntlet does not accept this mutation"}
        _, sid, suffix = match.groups()
        if suffix == "wait":
            with self.condition:
                self.condition.wait_for(lambda: not self.sessions[sid]["running"], timeout=60)
            return 200, {"data": {}}
        with self.condition:
            session = self.sessions[sid]
            if suffix == "prompt":
                return self._prompt(session, body)
            if suffix == "view":
                idle = body.get("idle") if isinstance(body, dict) else None
                if type(idle) is not int:
                    return 400, {"error": "Expected an observed idle watermark"}
                session["viewed"] = max(session["viewed"] or 0, idle)
                self.emit("session.viewed", {"sessionID": sid, "idle": idle})
                return 204, None
            if suffix == "model":
                return 200, {"data": {}}
            if suffix == "interrupt":
                if session["running"]:
                    self._finish(session, "Interrupted.")
                return 204, None
            if suffix == "background":
                self._background(session)
                return 204, None
            permission = re.fullmatch(r"permission/([^/]+)/reply", suffix)
            if permission:
                if not session["permission"] or session["permission"]["id"] != permission[1]:
                    return 404, {"error": "No such pending permission"}
                if not isinstance(body, dict) or body.get("decision") not in ("once", "always", "reject"):
                    return 422, {"error": "Expected {decision}"}
                self.posts.append({"path": path, "decision": body["decision"], "t": now_ms()})
                self._resolve(session)
                self.record("resolve", sid, viaAPI=True)
                return 204, None
            form = re.fullmatch(r"form/([^/]+)/reply", suffix)
            if form:
                if not session.get("form") or session["form"]["id"] != form[1]:
                    return 404, {"error": "No such pending form"}
                answer = body.get("answer") if isinstance(body, dict) else None
                if not isinstance(answer, dict) or not isinstance(answer.get("focus"), str):
                    return 422, {"error": "Expected a focus answer"}
                self.posts.append({"path": path, "answer": answer, "t": now_ms()})
                session["form"] = None
                self.emit("form.replied", {"sessionID": sid})
                return 204, None
        return 404, {"error": f"Gauntlet route not implemented: {path}"}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def write_chunk(self, chunk):
        self.wfile.write(chunk)
        self.wfile.flush()

    def respond(self, status, payload):
        body = b"" if status == 204 else json.dumps(payload, ensure_ascii=False).encode()
        compressed = (bool(body) and self.server.fixture.gzip_enabled
                      and "gzip" in self.headers.get("Accept-Encoding", "").lower())
        if compressed:
            # Level 6 is what servers emit; it keeps the wire bytes honest
            # rather than flattering them with the slowest setting.
            body = gzip.compress(body, compresslevel=6)
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        if compressed:
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            # The lab's own routes stay at full speed under a throttled link.
            bandwidth = 0 if self.path.startswith("/lab/") else self.server.fixture.latency["bandwidthKbps"]
            if bandwidth > 0 and body:
                send_paced(body, bandwidth * 1000 / 8, self.write_chunk)
            else:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
        return len(body)

    def unavailable(self):
        """During an outage every API request answers 503."""
        if not self.server.fixture.outage:
            return False
        self.respond(503, {"error": "Gauntlet outage"})
        return True

    def dropped(self, method, path):
        """Applies an active `drop`; true when this request was dropped."""
        fault = self.server.fixture.dropping(path)
        if fault is None:
            return False
        self.server.fixture.record_read(method, path, "", now_ms(), fault, 0)
        if fault:
            self.close_connection = True
            self.respond(fault, {"error": "Gauntlet network fault"})
        else:
            self.lose_connection()
        return True

    def lose_connection(self):
        self.close_connection = True
        try:
            self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path.startswith("/api/") and self.unavailable():
            return
        if not url.path.startswith("/lab/") and self.dropped("GET", url.path):
            return
        if url.path == "/api/event":
            return self.event_stream()
        if url.path == "/lab/screenshot":
            return self.respond(200, screenshot_result(parse_qs(url.query).get("name", [""])[0]))
        control = url.path.startswith("/lab/")
        started = now_ms()
        if not control:
            self.server.fixture.before_read()
        status, payload = self.server.fixture.get(url.path, parse_qs(url.query))
        if not control:
            self.server.fixture.after_read(url.path)
        size = self.respond(status, payload)
        if not control:
            self.server.fixture.record_read("GET", url.path, url.query, started, status, size)

    def do_POST(self):
        path = urlsplit(self.path).path
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > 4_000_000:
                self.close_connection = True
                return self.respond(413, {"error": "Request too large"})
            body = json.loads(self.rfile.read(length)) if length else None
            if path == "/lab/act":
                return self.respond(200, self.server.fixture.act(body if isinstance(body, dict) else {}))
            if path == "/lab/mark":
                return self.respond(200, self.server.fixture.mark(body))
            if path == "/lab/screenshot":
                return self.respond(*schedule_screenshot(body if isinstance(body, dict) else {}))
            if self.unavailable():
                return
            if self.dropped("POST", path):
                return
            started = now_ms()
            self.server.fixture.before_read()
            status, payload = self.server.fixture.post(path, body)
            self.server.fixture.after_read(path)
            size = 0 if status == 204 else len(json.dumps(payload, ensure_ascii=False).encode())
            self.server.fixture.record_read("POST", path, "", started, status, size)
            self.respond(status, payload)
        except (ValueError, UnicodeDecodeError) as error:
            self.respond(400, {"error": str(error)})

    def do_DELETE(self):
        url = urlsplit(self.path)
        path = url.path
        if self.unavailable():
            return
        if self.dropped("DELETE", path):
            return
        started = now_ms()
        self.server.fixture.before_read()
        if path.startswith("/api/shell/"):
            status, payload = self.server.fixture.remove_shell(path, parse_qs(url.query))
            self.server.fixture.after_read(path)
            self.server.fixture.record_read("DELETE", path, url.query, started, status, 0)
            return self.respond(status, payload)
        match = re.fullmatch(r"/api/session/([^/]+)", path)
        with self.server.fixture.condition:
            if not match or match[1] not in self.server.fixture.sessions:
                status, payload = 404, {"error": "Unknown session"}
            else:
                sid = match[1]
                del self.server.fixture.sessions[sid]
                self.server.fixture.emit("session.deleted", {"sessionID": sid})
                self.server.fixture.record("delete", sid, viaAPI=True)
                status, payload = 204, None
        self.server.fixture.after_read(path)
        size = 0 if status == 204 else len(json.dumps(payload, ensure_ascii=False).encode())
        self.server.fixture.record_read("DELETE", path, "", started, status, size)
        self.respond(status, payload)

    def event_stream(self):
        fixture = self.server.fixture
        started = now_ms()
        with fixture.condition:
            cursor = fixture.sequence
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            fixture.before_read()
            initial = b'data: {"type":"server.connected"}\n\n'
            self.wfile.write(initial)
            self.wfile.flush()
            fixture.record_read("GET", "/api/event", "", started, 200, len(initial))
            while True:
                with fixture.condition:
                    cut = lambda: fixture.drop_streams and now_ms() < fixture.drop_until
                    fixture.condition.wait_for(lambda: fixture.sequence > cursor or fixture.outage or cut(), timeout=5)
                    if fixture.outage:
                        break
                    if cut():
                        return self.lose_connection()
                    events = [event for sequence, event in fixture.events if sequence > cursor]
                    cursor = fixture.sequence
                if events:
                    fixture.before_read()
                    for event in events:
                        self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
                else:
                    self.wfile.write(b": heartbeat\n\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


def server(port):
    instance = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    instance.daemon_threads = True
    instance.fixture = Fixture()
    return instance


# -- report ---------------------------------------------------------------------

PAIRS = {
    # fixture action -> app marks that prove the UI caught up
    "start": ("indicator:running",),
    "end": ("indicator:idle",),
    "ask": ("indicator:attention",),
    # After a resolve the row is running (ask started it) or idle.
    "resolve": ("indicator:running", "indicator:idle"),
}


def latencies(state):
    """Pair each timeline action with the first matching app mark for that session,
    across the current scenario and everything archived by earlier resets."""
    rows = []
    archive = state.get("archive", {"timeline": [], "marks": []})
    marks = sorted(archive["marks"] + state["marks"], key=lambda m: m["t"])
    timeline = archive["timeline"] + state["timeline"]
    changes = [(a["t"], a.get("rtt", 0)) for a in timeline if a["action"] == "latency"]

    def rtt_at(t):
        return next((rtt for at, rtt in reversed(changes) if at <= t), 0)

    for action in timeline:
        expected = PAIRS.get(action["action"])
        if not expected:
            continue
        rtt = rtt_at(action["t"])
        match = next((m for m in marks if m["sessionID"] == action["sessionID"] and m["name"] in expected and m["t"] >= action["t"]), None)
        rows.append({"action": action["action"], "sessionID": action["sessionID"], "rtt": rtt,
                     "ms": (match["t"] - action["t"]) if match else None})
    taps = [m for m in marks if m["name"] == "session_tap"]
    for tap in taps:
        frame = next((m for m in marks if m["sessionID"] == tap["sessionID"] and m["name"] == "session_first_frame" and m["t"] >= tap["t"]), None)
        rows.append({"action": "open", "sessionID": tap["sessionID"], "rtt": rtt_at(tap["t"]), "ms": (frame["t"] - tap["t"]) if frame else None})
    for launch in (m for m in marks if m["name"] == "app_launch"):
        frame = next((m for m in marks if m["name"] in ("session_first_frame", "draft_first_frame") and m["t"] >= launch["t"]), None)
        action = "cold_draft" if frame and frame["name"] == "draft_first_frame" else "cold_session"
        rows.append({"action": action, "sessionID": frame.get("sessionID") if frame else None,
                      "rtt": rtt_at(launch["t"]), "ms": (frame["t"] - launch["t"]) if frame else None})
    for tap in (m for m in marks if m["name"] == "send_tap"):
        admitted = next((m for m in marks if m["sessionID"] == tap["sessionID"] and m["name"] == "prompt_admitted" and m["t"] >= tap["t"]), None)
        rows.append({"action": "send", "sessionID": tap["sessionID"], "rtt": rtt_at(tap["t"]), "ms": (admitted["t"] - tap["t"]) if admitted else None})
    for started in (a for a in timeline if a["action"] == "start"):
        session_id = started["sessionID"]
        resume = next((m for m in marks if m["sessionID"] == session_id and m["name"] == "session_resume" and m["t"] >= started["t"]), None)
        if not resume:
            continue
        working = next((m for m in marks if m["sessionID"] == session_id and m["name"] in ("session_working_visible", "indicator:running") and m["t"] >= started["t"]), None)
        data = next((m for m in marks if m["sessionID"] == session_id and m["name"] == "session_data" and m["t"] >= resume["t"]), None)
        visible_ms = max(0, working["t"] - resume["t"]) if working else None
        rows.append({"action": "resume_visible", "sessionID": session_id, "rtt": rtt_at(resume["t"]), "ms": visible_ms})
        rows.append({"action": "resume_data", "sessionID": session_id, "rtt": rtt_at(resume["t"]), "ms": (data["t"] - resume["t"]) if data else None})
    return rows


def summarize(rows):
    out = {}
    for row in rows:
        key = f"{row['action']}@rtt{row['rtt']}"
        out.setdefault(key, []).append(row["ms"])
    summary = {}
    for action, values in out.items():
        measured = sorted(v for v in values if v is not None)
        summary[action] = {
            "n": len(values), "missing": len(values) - len(measured),
            "p50": measured[len(measured) // 2] if measured else None,
            "p95": measured[min(len(measured) - 1, int(len(measured) * 0.95))] if measured else None,
            "max": measured[-1] if measured else None,
        }
    return summary


def heavy_metrics(state):
    archive = state.get("archive", {"timeline": [], "marks": [], "reads": []})
    marks = sorted(archive["marks"] + state["marks"], key=lambda mark: mark["t"])
    reads = archive.get("reads", []) + state["reads"]
    timeline = archive["timeline"] + state["timeline"]
    changes = [entry for entry in timeline if entry["action"] == "latency"]
    compression_changes = [entry for entry in timeline if entry["action"] == "compression"]
    phases = [mark for mark in marks if mark["name"].startswith("benchmark_phase:")]
    taps = [mark for mark in marks if mark["name"] == "session_tap" and mark["sessionID"] == HEAVY_SESSION]
    grouped = {}

    def percentile(values, fraction):
        ordered = sorted(values)
        return ordered[min(len(ordered) - 1, int(len(ordered) * fraction))] if ordered else None

    for index, tap in enumerate(taps):
        end = taps[index + 1]["t"] if index + 1 < len(taps) else float("inf")
        phase = next((mark["name"].split(":", 1)[1] for mark in reversed(phases) if mark["t"] <= tap["t"]), "unknown")
        link = next((entry for entry in reversed(changes) if entry["t"] <= tap["t"]), {})
        profile = next((name for name, value in LINK_PROFILES.items()
                        if value["rtt"] == link.get("rtt") and value["bandwidthKbps"] == link.get("bandwidthKbps")),
                       f"rtt-{link.get('rtt', 0)}")
        compressed = next((entry["enabled"] for entry in reversed(compression_changes) if entry["t"] <= tap["t"]), state.get("gzipEnabled", False))
        frame = next((mark for mark in marks if tap["t"] <= mark["t"] < end and mark["name"] == "session_first_frame" and mark["sessionID"] == HEAVY_SESSION), None)
        layout = next((mark for mark in marks if tap["t"] <= mark["t"] < end and mark["name"] == "session_layout_done" and mark["sessionID"] == HEAVY_SESSION), None)
        starts = [mark for mark in marks if tap["t"] <= mark["t"] < end and mark["name"] == "transcript_decode_start" and mark["sessionID"] == HEAVY_SESSION]
        decode_ms = []
        for start in starts:
            finish = next((mark for mark in marks if start["t"] <= mark["t"] < end and mark["name"] == "transcript_decode_end" and mark["sessionID"] == HEAVY_SESSION), None)
            if finish:
                decode_ms.append(finish["t"] - start["t"])
        wire_bytes = sum(read["responseBytes"] for read in reads
                         if read["path"] == f"/api/session/{HEAVY_SESSION}/message"
                         and tap["t"] <= read["start"] < (frame["t"] if frame else end))
        grouped.setdefault(f"{phase}:{profile}:{'gzip' if compressed else 'identity'}", []).append({
            "firstFrameMs": frame["t"] - tap["t"] if frame else None,
            "layoutDoneMs": layout["t"] - tap["t"] if layout else None,
            "wireBytesBeforeFrame": wire_bytes,
            "decodeMs": max(decode_ms) if decode_ms else 0,
        })
    return {
        key: {
            "n": len(rows),
            "firstFrameP50": percentile([row["firstFrameMs"] for row in rows if row["firstFrameMs"] is not None], .5),
            "firstFrameP95": percentile([row["firstFrameMs"] for row in rows if row["firstFrameMs"] is not None], .95),
            "layoutDoneP50": percentile([row["layoutDoneMs"] for row in rows if row["layoutDoneMs"] is not None], .5),
            "layoutDoneP95": percentile([row["layoutDoneMs"] for row in rows if row["layoutDoneMs"] is not None], .95),
            "wireBytesP50": percentile([row["wireBytesBeforeFrame"] for row in rows], .5),
            "peakDecodeMs": max(row["decodeMs"] for row in rows),
            "runs": rows,
        }
        for key, rows in grouped.items()
    }


# -- CLI ------------------------------------------------------------------------

def call(port, path, body=None):
    base = f"http://127.0.0.1:{port}"
    request = urllib.request.Request(base + path, method="POST" if body is not None else "GET",
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.load(response)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=PORT)
    parser.add_argument("--no-gzip", action="store_true",
                        help="serve identity bodies; the default gzips when the client accepts it, like the real server")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("state")
    sub.add_parser("report")
    sub.add_parser("self-test")
    act = sub.add_parser("act")
    act.add_argument("action", choices=KINDS)
    act.add_argument("sessionID", nargs="?")
    act.add_argument("--rtt", type=int)
    act.add_argument("--jitter", type=int)
    act.add_argument("--list-extra", type=int, help="extra ms on the session-list response only")
    act.add_argument("--bandwidth", type=int, help="response bandwidth in kilobits per second; 0 is unlimited")
    act.add_argument("--enabled", action="store_true", help="enable the selected boolean action")
    act.add_argument("--profile", choices=sorted(LINK_PROFILES))
    act.add_argument("--text")
    act.add_argument("--ms", type=int)
    act.add_argument("--status", type=int, help="drop: answer this status instead of losing the connection")
    act.add_argument("--keep-streams", action="store_true", help="drop: leave open event streams alone")
    act.add_argument("--drop-ms", type=int, help="flap: how long each drop lasts")
    act.add_argument("--every-ms", type=int, help="flap: how often a drop starts")
    act.add_argument("--pace-ms", type=int, help="stream: ms between deltas (default 30)")
    act.add_argument("--from-end", type=int, action="append", help="rewrite: an answer this many messages back (repeat; default 2 and 28)")
    act.add_argument("--append", type=int, help="rewrite: answers to add after the last (default 2)")
    act.add_argument("--count", type=int, help="crowd: sessions to add (default 50)")
    act.add_argument("--projects", type=int, help="crowd: projects to add (default 6)")
    args = parser.parse_args()
    if args.command == "serve":
        instance = server(args.port)
        instance.fixture.gzip_enabled = not args.no_gzip
        print(f"Gauntlet: http://127.0.0.1:{instance.server_port} (Ctrl-C to stop)", flush=True)
        try:
            instance.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            instance.server_close()
        return
    if args.command == "self-test":
        unittest.main(argv=[__file__])
        return
    state = call(args.port, "/lab/state")
    if state.get("lab") != LAB:
        raise ValueError("Target is not a responsiveness gauntlet")
    if args.command == "act":
        body = {"action": args.action, "sessionID": args.sessionID}
        if args.rtt is not None: body["rttMs"] = args.rtt
        if args.jitter is not None: body["jitterMs"] = args.jitter
        if args.list_extra is not None: body["listExtraMs"] = args.list_extra
        if args.bandwidth is not None: body["bandwidthKbps"] = args.bandwidth
        if args.action in ("compression", "child-lookup-failure", "outage", "flap"): body["enabled"] = args.enabled
        if args.drop_ms is not None: body["dropMs"] = args.drop_ms
        if args.every_ms is not None: body["everyMs"] = args.every_ms
        if args.pace_ms is not None: body["paceMs"] = args.pace_ms
        if args.from_end: body["fromEnd"] = args.from_end
        if args.append is not None: body["append"] = args.append
        if args.count is not None: body["count"] = args.count
        if args.projects is not None: body["projects"] = args.projects
        if args.profile: body["profile"] = args.profile
        if args.text: body["text"] = args.text
        if args.ms is not None: body["ms"] = args.ms
        if args.status is not None: body["status"] = args.status
        if args.keep_streams: body["streams"] = False
        state = call(args.port, "/lab/act", body)
    if args.command == "report":
        rows = latencies(state)
        print(json.dumps({"latency": state["latency"], "summary": summarize(rows), "heavy": heavy_metrics(state), "rows": rows}, indent=2))
        return
    print(json.dumps({k: v for k, v in state.items() if k not in ("marks", "timeline", "reads")}, indent=2))


class GauntletContractTests(unittest.TestCase):
    def setUp(self):
        self.server = server(0)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.port = self.server.server_port

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path, body=None):
        try:
            return 200, call(self.port, path, body)
        except urllib.error.HTTPError as error:
            with error:
                return error.code, None

    def fetch(self, path, accept_gzip=True):
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}",
                                         headers={"Accept-Encoding": "gzip"} if accept_gzip else {})
        with urllib.request.urlopen(request) as response:
            return response.headers.get("Content-Encoding"), response.read()

    def test_shells_list_by_location_and_end_per_session(self):
        def listed():
            return {p["canonical"]: [(s["command"], s["metadata"]) for s in self.request(
                f"/api/shell?location%5Bdirectory%5D={urllib.parse.quote(p['canonical'])}")[1]["data"]]
                for p in PROJECTS}
        self.assertEqual(self.request("/api/shell")[0], 400)
        call(self.port, "/lab/act", {"action": "shell-start", "sessionID": TOUR_SESSION, "text": "bun dev"})
        self.assertEqual(sorted(sum(listed().values(), [])), [("bun dev", {"sessionID": TOUR_SESSION, "background": True})])
        self.assertEqual(sum(1 for rows in listed().values() if rows), 1, "listed only in the owner's location")
        call(self.port, "/lab/act", {"action": "shell-end", "sessionID": TOUR_SESSION})
        self.assertEqual(sum(listed().values(), []), [])

    def test_a_failing_child_lookup_leaves_the_active_list_alone(self):
        call(self.port, "/lab/act", {"action": "tour-child-start", "sessionID": TOUR_SESSION})
        self.assertIn(TOUR_CHILD, self.request("/api/session/active")[1]["data"])
        call(self.port, "/lab/act", {"action": "child-lookup-failure", "enabled": True})
        self.assertEqual(self.request(f"/api/session/{TOUR_CHILD}")[0], 503)
        self.assertEqual(self.request(f"/api/session/{TOUR_CHILD}/message")[0], 200)
        self.assertIn(TOUR_CHILD, self.request("/api/session/active")[1]["data"])
        call(self.port, "/lab/act", {"action": "reset"})
        self.assertEqual(self.request(f"/api/session/{TOUR_CHILD}")[0], 200)

    def test_shell_output_pages_by_byte_cursor_grows_and_stops(self):
        call(self.port, "/lab/act", {"action": "shell-start", "sessionID": TOUR_SESSION, "text": "bun dev", "bytes": 5000})
        location = "location%5Bdirectory%5D=" + urllib.parse.quote(self.server.fixture.sessions[TOUR_SESSION]["directory"])
        self.assertEqual(self.request(f"/api/shell/sh_gauntlet_1/output?location%5Bdirectory%5D=/elsewhere")[0], 404)
        info = self.request(f"/api/shell/sh_gauntlet_1?{location}")[1]["data"]
        self.assertEqual((info["status"], info["command"]), ("running", "bun dev"))
        probe = self.request(f"/api/shell/sh_gauntlet_1/output?{location}&cursor=9007199254740991&limit=1")[1]["data"]
        self.assertEqual((probe["output"], probe["cursor"]), ("", probe["size"]))
        self.assertGreaterEqual(probe["size"], 5000)
        page = self.request(f"/api/shell/sh_gauntlet_1/output?{location}&cursor=0&limit=100")[1]["data"]
        self.assertEqual(page["cursor"], 100, "cursors count bytes, not characters")
        self.assertTrue(page["output"].startswith("$ bun dev\n"))
        time.sleep(SHELL_TICK_SECONDS * 3)
        grown = self.request(f"/api/shell/sh_gauntlet_1/output?{location}&cursor={probe['size']}")[1]["data"]
        self.assertGreater(grown["size"], probe["size"], "running shells keep writing")
        self.assertEqual(grown["cursor"], grown["size"])
        call(self.port, "/lab/act", {"action": "shell-end", "sessionID": TOUR_SESSION, "exit": 2})
        info = self.request(f"/api/shell/sh_gauntlet_1?{location}")[1]["data"]
        self.assertEqual((info["status"], info["exit"]), ("exited", 2), "exited shells stay readable")
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}/api/shell/sh_gauntlet_1?{location}", method="DELETE")
        with urllib.request.urlopen(request) as response:
            self.assertEqual(response.status, 204)
        self.assertEqual(self.request(f"/api/shell/sh_gauntlet_1?{location}")[0], 404)

    def test_background_moves_a_blocking_shell_tool(self):
        sid = TOUR_SESSION
        call(self.port, "/lab/act", {"action": "shell-tool-start", "sessionID": sid, "text": "bun run build --watch"})
        location = "location%5Bdirectory%5D=" + urllib.parse.quote(self.server.fixture.sessions[sid]["directory"])
        listed = self.request(f"/api/shell?{location}")[1]["data"]
        self.assertEqual([(s["id"], s["metadata"]) for s in listed], [("sh_gauntlet_1", {"sessionID": sid})])
        part = self.request(f"/api/session/{sid}/message?limit=1")[1]["data"][0]["content"][0]
        self.assertEqual((part["name"], part["state"]["status"]), ("shell", "running"))
        self.assertIn("ran", part["time"])
        self.assertIn(sid, self.request("/api/session/active")[1]["data"])
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}/api/session/{sid}/background", method="POST")
        with urllib.request.urlopen(request) as response:
            self.assertEqual(response.status, 204)
        moved = self.request(f"/api/session/{sid}/message?limit=1")[1]["data"][0]["content"][0]
        self.assertEqual(moved["state"]["status"], "completed")
        self.assertIn("moved to the background", moved["state"]["content"][0]["text"])
        time.sleep(0.6)
        self.assertNotIn(sid, self.request("/api/session/active")[1]["data"], "the agent continues and finishes")
        self.assertIn("keeps watching", self.request(f"/api/session/{sid}/message?limit=1")[1]["data"][0]["content"][0]["text"])
        self.assertEqual(len(self.request(f"/api/shell?{location}")[1]["data"]), 1, "the shell keeps running")

    def test_snapshot_routes_and_paging(self):
        self.assertEqual(self.request("/api/info")[1]["version"], "gauntlet")
        sessions = self.request("/api/session?parentID=null&order=desc&limit=50")[1]["data"]
        self.assertEqual(len(sessions), len(TITLES) + 2, "plus the heavy and long sessions")
        self.assertEqual(sessions[0]["title"], TITLES[-1], "newest first")
        self.assertEqual(self.request("/api/session/active")[1], {"data": {}})
        page = self.request(f"/api/session/{session_id(1)}/message?order=desc&limit=2")[1]
        self.assertEqual(len(page["data"]), 2)
        self.assertEqual(page["cursor"], {"next": "2"})
        rest = self.request(f"/api/session/{session_id(1)}/message?limit=40&cursor=2")[1]
        self.assertEqual(len(rest["data"]), 40)
        self.assertEqual(rest["cursor"], {"next": "42"})

    def test_long_session_pages_and_flapping_drops(self):
        sessions = [s["id"] for s in self.request("/api/session?limit=50")[1]["data"]]
        self.assertEqual(sessions[-1], LONG_SESSION, "the long session lists last")
        page = self.request(f"/api/session/{LONG_SESSION}/message?limit=40")[1]
        self.assertEqual((len(page["data"]), page["cursor"]), (40, {"next": "40"}))
        self.assertGreaterEqual(len(self.server.fixture.sessions[LONG_SESSION]["messages"]), 500)
        self.request("/lab/act", {"action": "flap", "enabled": True, "dropMs": 100, "everyMs": 300})
        time.sleep(0.75)
        self.request("/lab/act", {"action": "flap", "enabled": False})
        self.request("/lab/mark", {"name": "row_evidence", "rows": [{"rowID": "a"}]})
        perf = self.request("/lab/perf")[1]
        self.assertNotIn("rows", next(m for m in perf["marks"] if m["name"] == "row_evidence"))
        drops = [e for e in perf["timeline"] if e["action"] == "drop"]
        self.assertGreaterEqual(len(drops), 2)
        self.assertTrue(all(d["flap"] and d["ms"] == 100 for d in drops))
        self.request("/lab/mark", {"name": "perf_switch_complete", "ms": 5})
        self.request("/lab/mark", {"name": "session_tap"})
        self.assertEqual([m["name"] for m in self.request("/lab/marks?name=perf_*")[1]["marks"]], ["perf_switch_complete"])

    def test_choreography_and_marks_pair_into_latencies(self):
        sid = session_id(3)
        state = self.request("/lab/act", {"action": "start", "sessionID": sid})[1]
        self.assertTrue(next(s for s in state["sessions"] if s["id"] == sid)["running"])
        self.assertIn(sid, self.request("/api/session/active")[1]["data"])
        self.request("/lab/mark", {"name": "indicator:running", "sessionID": sid})
        self.request("/lab/act", {"action": "ask", "sessionID": sid})
        pending = self.request("/api/permission/request?location%5Bdirectory%5D=/fixture/gauntlet/api")[1]["data"]
        self.assertEqual([p["sessionID"] for p in pending], [sid])
        self.request("/lab/mark", {"name": "indicator:attention", "sessionID": sid})
        self.request("/lab/act", {"action": "end", "sessionID": sid})
        self.request("/lab/mark", {"name": "session_tap", "sessionID": sid})
        self.request("/lab/mark", {"name": "session_first_frame", "sessionID": sid})
        # Evidence survives a reset, and the new scenario starts at rtt 0.
        time.sleep(0.002)  # keep millisecond timestamps strictly ordered
        self.request("/lab/act", {"action": "latency", "rttMs": 100, "jitterMs": 0})
        self.request("/lab/act", {"action": "reset"})
        self.request("/lab/act", {"action": "start", "sessionID": sid})
        self.request("/lab/mark", {"name": "indicator:running", "sessionID": sid})
        rows = latencies(self.request("/lab/state")[1])
        self.assertEqual([(r["action"], r["rtt"]) for r in rows], [("start", 0), ("ask", 0), ("end", 0), ("start", 0), ("open", 0)])
        self.assertIsNotNone(rows[0]["ms"])
        self.assertIsNone(rows[2]["ms"], "no idle mark was posted")
        summary = summarize(rows)
        self.assertEqual(summary["end@rtt0"]["missing"], 1)
        self.assertEqual(summary["open@rtt0"]["n"], 1)
        self.assertEqual(self.request(f"/api/session/{sid}/view", {"idle": "late"})[0], 400)

    def test_prompt_is_idempotent_and_replies_on_a_clock(self):
        sid = session_id(2)
        self.request("/lab/act", {"action": "reply-delay", "ms": 50})
        status, payload = self.request(f"/api/session/{sid}/prompt", {"id": "msg_abc", "text": "hello"})
        self.assertEqual((status, payload["data"]["id"]), (200, "msg_abc"))
        self.assertEqual(self.request(f"/api/session/{sid}/prompt", {"id": "msg_abc", "text": "hello"})[0], 200)
        self.assertEqual(self.request(f"/api/session/{sid}/prompt", {"text": "no id"})[0], 422)
        self.assertEqual(self.request(f"/api/experimental/session/{sid}/wait", {})[0], 200)
        messages = self.request(f"/api/session/{sid}/message?limit=10")[1]["data"]
        self.assertEqual(messages[1]["id"], "msg_abc")
        self.assertEqual(messages[0]["type"], "assistant")
        self.assertEqual(sum(1 for m in messages if m["id"] == "msg_abc"), 1)

    def test_tour_prompt_fills_one_streamed_reply_in_place(self):
        self.request("/lab/act", {"action": "tour-start", "sessionID": TOUR_SESSION})
        self.request("/lab/act", {"action": "reply-delay", "ms": 500})
        self.request(f"/api/session/{TOUR_SESSION}/prompt", {"id": "msg_tour_test", "text": "show send"})
        messages = self.request(f"/api/session/{TOUR_SESSION}/message?limit=20")[1]["data"]
        reply = next(message for message in messages if message["id"] == "msg_tour_send_reply_msg_tour_test")
        # The durable projection starts empty; live text exists only in SSE
        # until session.text.ended replaces the complete value.
        self.assertEqual(reply["content"][0]["text"], "")
        self.assertEqual(self.request(f"/api/experimental/session/{TOUR_SESSION}/wait", {})[0], 200)
        messages = self.request(f"/api/session/{TOUR_SESSION}/message?limit=20")[1]["data"]
        reply = next(message for message in messages if message["id"] == "msg_tour_send_reply_msg_tour_test")
        self.assertIn("reply streams in beneath", reply["content"][0]["text"])
        self.assertEqual(sum(1 for message in messages if message["id"] == reply["id"]), 1)

    def test_create_session_and_latency_bounds(self):
        created = self.request("/api/session", {"location": {"directory": "/fixture/gauntlet/app"}})[1]["data"]
        self.assertTrue(created["id"].startswith("ses_gauntlet_new_"))
        self.assertEqual(self.request("/api/session", {"location": {"directory": "/elsewhere"}})[0], 400)
        self.assertEqual(self.request("/lab/act", {"action": "latency", "rttMs": 9000})[0], 400)
        state = self.request("/lab/act", {"action": "latency", "profile": "tailscale"})[1]
        self.assertEqual(state["latency"], {**LINK_PROFILES["tailscale"], "listExtra": 0})
        started = time.time()
        self.request("/api/info")
        self.assertGreaterEqual(time.time() - started, 0.03)
        self.request("/lab/act", {"action": "latency", "rttMs": 0, "jitterMs": 0, "listExtraMs": 120})
        started = time.time()
        self.request("/api/session?parentID=null")
        self.assertGreaterEqual(time.time() - started, 0.11)

    def test_a_reset_restores_mutated_captured_messages(self):
        fixture = self.server.fixture
        for sid in (HEAVY_SESSION, LONG_SESSION):
            original = json.dumps(fixture.sessions[sid]["messages"], sort_keys=True)
            self.request("/lab/act", {"action": "switch-chrome", "sessionID": sid})
            self.assertNotEqual(json.dumps(fixture.sessions[sid]["messages"], sort_keys=True), original)
            self.request("/lab/act", {"action": "reset"})
            self.assertEqual(json.dumps(fixture.sessions[sid]["messages"], sort_keys=True), original, sid)

    def test_heavy_session_paging_gzip_and_bandwidth(self):
        first = self.request(f"/api/session/{HEAVY_SESSION}/message?order=desc&limit=12")[1]
        second = self.request(f"/api/session/{HEAVY_SESSION}/message?limit=40&cursor=12")[1]
        self.assertEqual(len(first["data"]), 12)
        self.assertEqual(first["cursor"], {"next": "12"})
        self.assertEqual(len(second["data"]), 40)
        self.assertEqual(second["cursor"], {"next": "52"})
        self.request("/lab/act", {"action": "compression", "enabled": True})
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/api/session/{HEAVY_SESSION}/message?limit=200",
            headers={"Accept-Encoding": "gzip"},
        )
        with urllib.request.urlopen(request) as response:
            compressed = response.read()
            self.assertEqual(response.headers["Content-Encoding"], "gzip")
        self.assertLess(len(compressed), HEAVY_FIXTURE.stat().st_size)
        self.assertEqual(len(json.loads(gzip.decompress(compressed))["data"]), 200)

    def test_gzip_is_negotiated_by_default_and_the_flag_turns_it_off(self):
        path = f"/api/session/{LONG_SESSION}/message?limit=40"
        encoding, compressed = self.fetch(path)
        self.assertEqual(encoding, "gzip", "URLSession always accepts gzip, and the real server compresses")
        identity = self.fetch(path, accept_gzip=False)[1]
        self.assertEqual(json.loads(gzip.decompress(compressed))["data"], json.loads(identity)["data"])
        self.assertLess(len(compressed), len(identity) // 2, "a page is kilobytes on the wire, not a quarter megabyte")
        call(self.port, "/lab/act", {"action": "compression", "enabled": False})
        self.assertIsNone(self.fetch(path)[0], "the flag turns it off")
        call(self.port, "/lab/act", {"action": "compression", "enabled": True})
        self.assertEqual(self.fetch(path)[0], "gzip")

    def test_pacing_sends_the_profile_rate_within_a_tenth(self):
        width = 375_000  # one second of the cellular profile's 3 Mbps
        writes, started = [], time.monotonic()
        send_paced(b"\0" * width, 3_000 * 1000 / 8,
                   lambda chunk: writes.append((time.monotonic() - started, len(chunk))))
        elapsed = time.monotonic() - started
        self.assertEqual(sum(size for _, size in writes), width)
        self.assertGreaterEqual(elapsed, 0.9)
        self.assertLessEqual(elapsed, 1.1)
        self.assertLessEqual(len(writes), 60, "one write per 20 ms quantum, not per 1 KB chunk")
        sent = 0
        for at, size in writes:
            sent += size
            if sent >= width / 2:
                break
        self.assertAlmostEqual(at, 0.5, delta=0.05, msg="half the bytes arrive at half the time")

    def test_a_throttled_cellular_response_takes_its_bandwidth_time(self):
        self.request("/lab/act", {"action": "latency", "rttMs": 0, "jitterMs": 0, "bandwidthKbps": 3000})
        started = time.monotonic()
        encoding, body = self.fetch(f"/api/session/{LONG_SESSION}/message?limit=100")
        elapsed = time.monotonic() - started
        self.assertEqual(encoding, "gzip")
        expected = len(body) / (3_000 * 1000 / 8)
        self.assertGreaterEqual(elapsed, expected * 0.8, "the response takes its profile's time on the wire")
        self.assertLessEqual(elapsed, expected * 1.25 + 0.05, "and no 1 KB-chunk timer-slack amplification")

    def test_an_outage_ends_the_stream_and_refuses_requests_until_it_lifts(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/api/event", timeout=3) as response:
            self.assertEqual(json.loads(response.readline().decode()[6:])["type"], "server.connected")
            response.readline()
            call(self.port, "/lab/act", {"action": "outage", "enabled": True})
            self.assertEqual(response.read(), b"", "the live stream ends")
        self.assertEqual(self.request("/api/event")[0], 503)
        self.assertEqual(self.request("/api/session")[0], 503)
        self.assertEqual(self.request("/lab/state")[0], 200, "the lab's own routes stay up")
        call(self.port, "/lab/act", {"action": "outage", "enabled": False})
        self.assertEqual(self.request("/api/session")[0], 200)

    def test_drop_loses_connections_or_answers_a_status_then_heals(self):
        stream = urllib.request.urlopen(f"http://127.0.0.1:{self.port}/api/event", timeout=3)
        self.assertEqual(json.loads(stream.readline().decode()[6:])["type"], "server.connected")
        self.request("/lab/act", {"action": "drop", "ms": 300})
        self.assertEqual(stream.read().strip(), b"")
        stream.close()
        with self.assertRaises((urllib.error.URLError, http.client.HTTPException, ConnectionError)):
            call(self.port, "/api/info")
        time.sleep(0.35)
        self.assertEqual(self.request("/api/info")[0], 200)
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/api/event", timeout=3) as kept:
            kept.readline()
            kept.readline()
            self.request("/lab/act", {"action": "drop", "ms": 300, "streams": False})
            with self.assertRaises((urllib.error.URLError, http.client.HTTPException, ConnectionError)):
                call(self.port, "/api/info")
            self.request("/lab/act", {"action": "start", "sessionID": session_id(4)})
            self.assertEqual(json.loads(kept.readline().decode()[6:])["type"], "session.execution.started")
        time.sleep(0.35)
        self.request("/lab/act", {"action": "drop", "ms": 300, "status": 503})
        self.assertEqual(self.request("/api/info")[0], 503)
        self.assertEqual(self.request("/lab/act", {"action": "drop", "ms": 1, "status": 200})[0], 400)
        time.sleep(0.35)
        self.assertEqual(self.request("/api/info")[0], 200)

    def test_a_stream_lands_three_steps_and_the_rest_messages_match(self):
        before = len(self.request(f"/api/session/{LONG_SESSION}/message?limit=200")[1]["data"])
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/api/event", timeout=10) as response:
            response.readline(), response.readline()
            self.request("/lab/act", {"action": "stream", "sessionID": LONG_SESSION, "paceMs": 5})
            types = []
            while "session.execution.succeeded" not in types:
                line = response.readline().decode()
                if line.startswith("data: "):
                    types.append(json.loads(line[6:])["type"])
        self.assertEqual(types.count("session.step.started"), 3)
        self.assertEqual(types.count("session.tool.success"), 3)
        self.assertGreater(types.count("session.text.delta"), 100)
        self.assertEqual([types.count(f"session.{k}.ended") for k in ("reasoning", "text")], [1, 2])
        newest = self.request(f"/api/session/{LONG_SESSION}/message?limit=3")[1]["data"]
        self.assertEqual([[p["type"] for p in m["content"]] for m in reversed(newest)],
                         [["reasoning", "tool", "tool"], ["text", "tool"], ["text"]])
        self.assertEqual(newest[0]["content"][0]["text"], stream_parts()["answer"])
        self.assertTrue(all(p["state"]["status"] == "completed" for m in newest for p in m["content"] if p["type"] == "tool"))
        self.assertEqual(len(self.request("/lab/marks?name=fixture_stream_end")[1]["marks"]), 1)
        self.assertEqual(len(self.request(f"/api/session/{LONG_SESSION}/message?limit=200")[1]["data"]), min(200, before + 3))

    def test_a_rewrite_edits_history_and_appends_without_events(self):
        newest = self.request(f"/api/session/{LONG_SESSION}/message?limit=40")[1]["data"]
        self.request("/lab/act", {"action": "rewrite", "sessionID": LONG_SESSION, "fromEnd": [2, 28], "append": 2})
        after = self.request(f"/api/session/{LONG_SESSION}/message?limit=42")[1]["data"]
        self.assertEqual([m["content"][0]["text"] for m in after[:2]], ["Added while you were away, 2 of 2.", "Added while you were away, 1 of 2."])
        changed = [old["id"] for old, new in zip(newest, after[2:]) if old != new]
        self.assertEqual(len(changed), 2)
        timeline = self.request("/lab/state")[1]["timeline"]
        self.assertEqual(timeline[-1]["action"], "rewrite")
        self.assertEqual(sorted(timeline[-1]["edited"]), sorted(changed))
        self.assertEqual(self.request("/lab/act", {"action": "rewrite", "sessionID": LONG_SESSION, "fromEnd": [5]})[0], 400,
                         "only answers with text")

    def test_a_crowd_fills_the_drawer_across_projects(self):
        act = lambda action, sid=None, **body: call(self.port, "/lab/act", {"action": action, "sessionID": sid, **body})
        act("crowd", count=50, projects=6)
        sessions = self.request("/api/session?parentID=null&order=desc&limit=100")[1]["data"]
        self.assertEqual(len(sessions), len(TITLES) + 2 + 50)
        self.assertEqual(len(self.request("/api/project")[1]), len(PROJECTS) + 6)
        self.assertEqual(len({s["location"]["directory"] for s in sessions}), len(PROJECTS) + 6)
        act("stream", "ses_gauntlet_crowd_03", paceMs=30)
        self.assertIn("ses_gauntlet_crowd_03", self.request("/api/session/active")[1]["data"])
        act("reset")
        self.assertEqual(len(self.request("/api/project")[1]), len(PROJECTS))

    def test_sse_delivers_choreography(self):
        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/api/event", timeout=3) as response:
            self.assertEqual(json.loads(response.readline().decode()[6:])["type"], "server.connected")
            response.readline()
            self.request("/lab/act", {"action": "start", "sessionID": session_id(4)})
            event = json.loads(response.readline().decode()[6:])
            self.assertEqual(event, {"type": "session.execution.started", "data": {"sessionID": session_id(4)}})


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, urllib.error.URLError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
