#!/usr/bin/env python3
"""Enforce repo rules that agents repeatedly got wrong (see AGENTS.md).

Run by `scripts/test-tier.sh` and `ci_scripts/ci_post_clone.sh`:
  python3 scripts/correct-check.py

It also runs the lints that live beside it, with their self-tests: lab launch
switches stay DEBUG-only (lab_switch_check.py), source paths named in docs exist
(doc_path_check.py), OpenCode/'s subsystem layout (restructure.py), Liquid Glass
(glass_check.py, test_glass_check.py), `#expect` conditions Swift Testing
drops (expect_check.py, test_expect_check.py), the merge drivers (merge-driver.py), and the
UI test quarantine file (quarantine.py --check).

Line-level exceptions must sit on the offending line with a reason, an expiry
date, and human approval:
  // correct-allow: <rule> -- <reason> (expires YYYY-MM-DD, approved by <Name>)

The `tap-target` rules (docs/architecture.md "Tap targets") take a lighter
escape hatch, on the offending line or the line above it:
  // tap-target: ok <reason>
"""
from __future__ import annotations

import datetime as dt
import json
import re
import subprocess
import sys
import unittest
from pathlib import Path

import doc_path_check
import expect_check
import lab_switch_check
import motion_static_check
import restructure
from glass_check import check_liquid_glass

ROOT = Path(__file__).resolve().parent.parent
TARGET_DIRS = ("OpenCode", "OpenCodeShare", "OpenCodeWidgets", "OpenCodeNotifications")

ALLOW_RE = re.compile(
    r"//\s*correct-allow:\s*(?P<rule>[a-z0-9-]+)\s*(?:--|—|-)\s*(?P<reason>\S.*?)\s*"
    r"\(\s*expires\s+(?P<expires>\d{4}-\d{2}-\d{2})\s*,\s*approved by\s+(?P<approver>[A-Za-z][A-Za-z0-9 _.-]*)\s*\)"
)

PASTEBOARD_ALLOWLIST = {
    "OpenCode/Browser/LinkMenu.swift",  # UniversalLinksClient.liveValue implementation
    "OpenCode/Composer/ComposerTextInput.swift",  # UIKit UITextView responder paste/canPerformAction hook
    "OpenCode/App/OpenCodeApp.swift",  # DEBUG -lab-pasteboard-string launch-argument seed
    "OpenCode/Tuning/TuningRemote.swift",  # DEBUG remote tuning JSON import/export helper
}

OPEN_URL_ALLOWLIST = {
    "OpenCode/Browser/LinkMenu.swift",  # UniversalLinksClient.liveValue implementation
    "OpenCode/System/Notifications/SessionNotifications.swift",  # SessionNotifications system-settings redirect
    "OpenCode/Core/ActiveScene.swift",  # OpenURLEffect.activeScene: opens from the window that asked (Multiple Windows)
}

VIEW_DECL_RE = re.compile(
    r"\b(?:struct|extension)\s+(?P<name>[A-Za-z_]\w*)\b[^{]*:\s*[^{]*\bView\b"
)
TYPE_OR_EXT_DECL_RE = re.compile(
    r"\b(?P<kind>struct|class|actor|enum|protocol|extension)\s+(?P<name>[A-Za-z_]\w*)\b"
)
VIEW_RETURN_RE = re.compile(r"(?:->|:)\s*some\s+View\b")

ERROR_COPY_RE = re.compile(r'"[^"]*\b(?:could not|unable to|couldn\'t)\b[^"]*"', re.IGNORECASE)

LOG_OR_PREDICATE_CALL_RE = re.compile(
    r"(?:"
    r"\bAppLog\b"
    r"|\blogger\."
    r"|\bLogger\b"
    r"|\b(?:NSLog|os_log|print|debugPrint|assertionFailure|preconditionFailure|fatalError)\s*$"
    r"|\.(?:noteCurrent|record)\s*$"
    r"|\.(?:contains|localizedCaseInsensitiveContains|localizedStandardContains|hasPrefix|hasSuffix|starts|range|replacingOccurrences)\s*$"
    r")"
)

# Pre-existing lines kept untouched to avoid product or test-fixture behavior changes;
# any new occurrence fails.
ERROR_COPY_ALLOWLIST = {
    ("OpenCode/Server/OpenCodeClient+Transport.swift", 'catch { throw OpenCodeClientError(message: "The \\(name) could not be encoded.") }'),  # pre-existing client encoding error
    ("OpenCode/Tuning/Playgrounds/PlaygroundFixtureEngine+TranscriptPresets.swift", 'error: "Could not find oldString in file",'),  # pre-existing server tool-error fixture string
    ("OpenCode/Voice/LiveRTC.swift", 'throw RealtimeClientError.closed("The voice connection couldn\'t be set up.")'),  # pre-existing WebRTC setup error
    (
        "OpenCode/Voice/VoiceDelegator.swift",
        'function("list_sessions", "Recent root sessions, newest first. Each has working, unread, needs_input (a pending permission or question), pinned (with pinned_order), and on_screen; \\"unknown\\" means the app couldn\'t tell.", [',
    ),  # pre-existing OpenAI Realtime tool schema description
    ("OpenCode/Voice/VoiceTranscript.swift", '"[COMPLETE] The OpenCode session could not take that request: \\(message)"'),  # pre-existing voice delegation protocol string
}

SHARED_SINGLETON_RE = re.compile(r"\bstatic\s+(?:let|var)\s+shared\b")
PRIVATE_MODIFIER_RE = re.compile(r"\b(?:private|fileprivate)\b")

# Cross-file hardware, UIKit, cache, and lab-trace coordinators documented in docs/architecture.md §2.
# Single-file DependencyKey backings must use `private`/`fileprivate static let shared`.
SHARED_SINGLETON_ALLOWLIST = {
    ("OpenCode/Session/AgentActivity/AgentActivitySource.swift", "static let shared = AgentActivityLedger()"),  # cross-file activity ledger coordinator (docs/architecture.md §2)
    ("OpenCode/Session/AgentActivity/AgentActivitySource.swift", "static let shared = AgentActivityLab()"),  # cross-file DEBUG activity lab coordinator (docs/architecture.md §2)
    ("OpenCode/Media/AgentFiles/AgentImagePreviews.swift", "static let shared = AgentImagePreviews("),  # cross-file image preview memory/disk cache (docs/architecture.md §2)
    ("OpenCode/Media/AgentFiles/AgentImageVisibility.swift", "static let shared = AgentImageVisibility()"),  # cross-file viewport visibility tracker (docs/architecture.md §2)
    ("OpenCode/Browser/BrowserWebViews.swift", "static let shared = BrowserWebViews()"),  # cross-file WKWebView pool coordinator (docs/architecture.md §2)
    ("OpenCode/Diagnostics/Diagnostics.swift", "static let shared: DiagnosticsRecorder = {"),  # cross-file diagnostics recorder backing (docs/architecture.md §2)
    ("OpenCode/Composer/DictationClient.swift", "static let shared = DictationLevels()"),  # cross-file 60 Hz dictation audio meter (docs/architecture.md §2)
    ("OpenCode/Drawer/DrawerPeek.swift", "static let shared = DrawerKeyboardMonitor()"),  # cross-file UIKit keyboard frame monitor (docs/architecture.md §2)
    ("OpenCode/Diagnostics/GlassMorphTrace.swift", "static let shared = ComposerExpandTrace()"),  # cross-file composer morph lab trace (docs/architecture.md §2)
    ("OpenCode/Core/HapticsClient.swift", "static let shared = LiveHaptics()"),  # cross-file UIKit feedback generator owner (docs/architecture.md §2)
    ("OpenCode/Media/LinkPreviews/SiteIcon.swift", "static let shared: SiteIconLoader = {"),  # cross-file favicon loader cache (docs/architecture.md §2)
    ("OpenCode/System/LiveActivity/DictationActivity.swift", "static var shared: LiveActivityCommands<DictationCommand> { sharedDictationCommands }"),  # cross-target ActivityKit command inbox (docs/architecture.md §2)
    ("OpenCode/System/LiveActivity/VoiceCallActivity.swift", "static var shared: LiveActivityCommands<VoiceCallCommand> { sharedVoiceCallCommands }"),  # cross-target ActivityKit command inbox (docs/architecture.md §2)
    ("OpenCode/Media/MediaPresentation.swift", "static let shared = MediaZoomSources()"),  # cross-file UIKit zoom transition source registry (docs/architecture.md §2)
    ("OpenCode/Media/Mermaid/MermaidRenderer.swift", "static let shared = MermaidRenderer()"),  # cross-file Mermaid SVG/CGImage cache (docs/architecture.md §2)
    ("OpenCode/Server/NetworkPath.swift", "static let shared = ServerContact()"),  # cross-file network reachability timestamp tracker (docs/architecture.md §2)
    ("OpenCode/Server/NetworkPath.swift", "static let shared = NetworkPathMonitor()"),  # cross-file NWPathMonitor wrapper (docs/architecture.md §2)
    ("OpenCode/Server/OpenCodeReadCache.swift", "static let shared = OpenCodeReadCache()"),  # cross-file REST read cache (docs/architecture.md §2)
    ("OpenCode/Transcript/OpenCodeMarkdownBlock+InlineCache.swift", "static let shared = InlineCache()"),  # cross-file inline markdown/highlight cache (docs/architecture.md §2)
    ("OpenCode/System/Notifications/SessionNotifications.swift", "static let shared = SessionNotifications()"),  # cross-file UNUserNotificationCenter delegate (docs/architecture.md §2)
    ("OpenCode/System/Intents/SystemAction.swift", "static let shared = SystemActionInbox()"),  # cross-target AppIntent/shortcut action inbox (docs/architecture.md §2)
    ("OpenCode/Session/TitleBreathing.swift", "static let shared = TitleLoadingReplay()"),  # cross-file title shimmer phase coordinator (docs/architecture.md §2)
    ("OpenCode/Diagnostics/Traces/MotionWatch.swift", "static let shared = MotionWatch()"),  # cross-file hitch/jump ring-buffer recorder (docs/architecture.md §2)
    ("OpenCode/Transcript/TranscriptListViewController.swift", "static let shared = WorkingHandoffTrace()"),  # cross-file working-row handoff lab trace (docs/architecture.md §2)
    ("OpenCode/Transcript/TranscriptMotionTrace.swift", "static let shared = TranscriptMotionTrace()"),  # cross-file transcript per-frame motion trace (docs/architecture.md §2)
    ("OpenCode/Tuning/AnimationTimeScale.swift", "static let shared = AnimationTimeScale()"),  # cross-file animation slow-motion scale (docs/architecture.md §2)
    ("OpenCode/Tuning/MotionXRay.swift", "static let shared = MotionXRay()"),  # cross-file DEBUG per-frame presentation layer & spring recorder (docs/architecture.md §2)
    ("OpenCode/Tuning/TuningOverlay.swift", "static let shared = TuningOverlay()"),  # cross-file tuning window coordinator (docs/architecture.md §2)
    ("OpenCode/Tuning/TuningStore.swift", "static let shared = TuningStore(defaults: .standard)"),  # cross-file live Tunable store (docs/architecture.md §2)
    ("OpenCode/Voice/FloatingCall.swift", "static let shared = FloatingCallCenter()"),  # cross-file floating call pill coordinator (docs/architecture.md §2)
    ("OpenCode/Voice/VoiceAudioClient.swift", "static let shared = VoiceAudioLevels()"),  # cross-file 60 Hz voice audio meter (docs/architecture.md §2)
    ("OpenCode/Voice/VoiceCallSounds.swift", "static let shared = VoiceCallSounds()"),  # cross-file voice call sound synth (docs/architecture.md §2)
}

HAPTICS_RE = re.compile(r"\bUI(?:Impact|Selection|Notification)?FeedbackGenerator\b|\.sensoryFeedback\s*\(")
HAPTICS_ALLOWLIST = {
    "OpenCode/Core/HapticsClient.swift",  # HapticsClient and LiveHaptics implementation
    "OpenCodeShare/ShareView.swift",  # Share extension (exempted by AGENTS.md §Haptics)
}


def swift_files() -> list[Path]:
    out: list[Path] = []
    for d in TARGET_DIRS:
        base = ROOT / d
        if base.exists():
            # Build-time registries (scripts/registries.py), absent until a build.
            out.extend(sorted(p for p in base.rglob("*.swift") if not p.name.endswith(".generated.swift")))
    return out


def code_part(line: str) -> str:
    """Return the line with trailing // comments stripped (outside simple quotes)."""
    in_str = False
    escaped = False
    for i, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == '"':
            in_str = not in_str
            continue
        if not in_str and line[i : i + 2] == "//":
            return line[:i]
    return line


def has_valid_inline_allow(line: str, rule: str, rel: str, lineno: int, errors: list[str]) -> bool:
    if "correct-allow:" not in line:
        return False
    m = ALLOW_RE.search(line)
    if not m:
        errors.append(
            f"{rel}:{lineno}: [correct-allow] Malformed inline exception; use "
            f"`// correct-allow: {rule} -- <reason> (expires YYYY-MM-DD, approved by <Name>)`."
        )
        return True
    if m.group("rule") != rule:
        return False
    try:
        expires = dt.date.fromisoformat(m.group("expires"))
    except ValueError:
        errors.append(f"{rel}:{lineno}: [correct-allow] Invalid expiry date `{m.group('expires')}`.")
        return True
    if expires < dt.date.today():
        errors.append(
            f"{rel}:{lineno}: [correct-allow] Exception for `{rule}` expired on {m.group('expires')}."
        )
        return True
    return True


def strip_strings(code: str) -> str:
    """Replace string literal bodies with empty quotes so brace/paren counts ignore strings."""
    out: list[str] = []
    in_str = False
    escaped = False
    for ch in code:
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == '"':
            in_str = not in_str
            out.append('"')
            continue
        if not in_str:
            out.append(ch)
    return "".join(out)


def view_scope_lines(lines: list[str]) -> set[int]:
    """Return 1-based line numbers that lie inside a SwiftUI `View` declaration or `some View` helper."""
    view_types: set[str] = set()
    non_view_types: set[str] = set()
    cleaned_lines: list[str] = []

    for raw in lines:
        clean = strip_strings(code_part(raw))
        cleaned_lines.append(clean)
        for vm in VIEW_DECL_RE.finditer(clean):
            view_types.add(vm.group("name"))
        for tm in TYPE_OR_EXT_DECL_RE.finditer(clean):
            if tm.group("kind") != "extension" and tm.group("name") not in view_types:
                non_view_types.add(tm.group("name"))
    non_view_types -= view_types

    in_view: set[int] = set()
    brace_depth = 0
    scope_stack: list[tuple[int, bool]] = []
    pending_view: bool | None = None
    paren_depth = 0

    for idx, clean in enumerate(cleaned_lines, 1):
        m = TYPE_OR_EXT_DECL_RE.search(clean)
        if m:
            if VIEW_DECL_RE.search(clean):
                pending_view = True
            elif m.group("kind") == "extension":
                name = m.group("name")
                pending_view = name in view_types
            else:
                pending_view = False
        elif not (scope_stack and scope_stack[-1][1]) and any(
            paren_depth + clean[: vm.start()].count("(") - clean[: vm.start()].count(")") <= 0
            for vm in VIEW_RETURN_RE.finditer(clean)
        ):
            # A `-> some View` inside the parameter list (a @ViewBuilder closure) doesn't make a View scope.
            pending_view = True
        paren_depth = max(0, paren_depth + clean.count("(") - clean.count(")"))

        line_in_view = bool(scope_stack and scope_stack[-1][1])
        for ch in clean:
            if ch == "{":
                if pending_view is not None:
                    scope_stack.append((brace_depth, pending_view))
                    pending_view = None
                brace_depth += 1
                if scope_stack and scope_stack[-1][1]:
                    line_in_view = True
            elif ch == "}":
                brace_depth = max(0, brace_depth - 1)
                while scope_stack and brace_depth <= scope_stack[-1][0]:
                    scope_stack.pop()
        if line_in_view:
            in_view.add(idx)

    return in_view


def check_view_side_effects(rel: str, lines: list[str], errors: list[str]) -> None:
    in_view_lines = view_scope_lines(lines)
    for idx, raw in enumerate(lines, 1):
        code = code_part(raw)
        if not code.strip():
            continue

        if re.search(r"\bUIPasteboard\b", code) and rel not in PASTEBOARD_ALLOWLIST:
            if not has_valid_inline_allow(raw, "view-side-effects", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [view-side-effects] Direct `UIPasteboard` access outside PasteboardClient. "
                    f"Send a reducer action and use `@Dependency(\\.pasteboard)` (`OpenCode/Browser/LinkMenu.swift`)."
                )

        if re.search(r"\bUIApplication\.shared\.open\b", code) and rel not in OPEN_URL_ALLOWLIST:
            if not has_valid_inline_allow(raw, "view-side-effects", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [view-side-effects] Direct `UIApplication.shared.open` call. "
                    f"Send a reducer action and use `@Dependency(\\.openURL)` or `@Dependency(\\.universalLinks)` (`OpenCode/Browser/LinkMenu.swift`)."
                )

        if idx in in_view_lines and re.search(r"(?<![.\w])\$[A-Za-z_]\w*\.withLock\b", code):
            if not has_valid_inline_allow(raw, "view-side-effects", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [view-side-effects] Direct `@Shared` `$key.withLock` mutation in a View. "
                    f"Send a reducer action and mutate `@Shared` in the reducer only when the value changes (`OpenCode/Core/SharedKeys.swift`)."
                )


def is_non_user_facing_error_string(lines: list[str], line_idx: int, match_start: int) -> bool:
    """Return True if the string literal at (line_idx, match_start) is inside a log call or substring predicate."""
    prefix_parts = [strip_strings(code_part(lines[i])) for i in range(max(0, line_idx - 8), line_idx)]
    prefix_parts.append(strip_strings(code_part(lines[line_idx])[:match_start]))
    prefix = "\n".join(prefix_parts)

    paren_depth = 0
    for pos in range(len(prefix) - 1, -1, -1):
        ch = prefix[pos]
        if ch == ")":
            paren_depth += 1
        elif ch == "(":
            if paren_depth > 0:
                paren_depth -= 1
            else:
                callee = prefix[:pos].rstrip()
                if LOG_OR_PREDICATE_CALL_RE.search(callee):
                    return True
    return False


def check_error_copy(rel: str, lines: list[str], errors: list[str]) -> None:
    if (
        rel.startswith(("OpenCodeTests/", "OpenCodeUITests/"))
        or "/Tests/" in rel
        or rel.endswith(("Tests.swift", "Test.swift"))
    ):
        return
    for idx, raw in enumerate(lines, 1):
        raw_code = code_part(raw)
        code = raw_code.strip()
        if not code or (rel, code) in ERROR_COPY_ALLOWLIST:
            continue
        for m in ERROR_COPY_RE.finditer(raw_code):
            if is_non_user_facing_error_string(lines, idx - 1, m.start()):
                continue
            if not has_valid_inline_allow(raw, "error-copy", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [error-copy] Forbidden phrasing in string literal (`{code}`). "
                    f"Write error copy as “Couldn’t <verb> <noun>” with a curly apostrophe (U+2019), "
                    f"never “Could not”, “Unable to”, or straight “Couldn't” (`AGENTS.md` §UI vocabulary)."
                )
            break


# Private/fileprivate `static let shared` in files without a `DependencyKey`
# (Metal fragment pipelines, CADisplayLink samplers, and DEBUG trace hooks).
PRIVATE_SINGLETON_ALLOWLIST = {
    ("OpenCode/App/LaunchBloom.swift", "fileprivate static let shared = LaunchBloomController()"),  # window-level launch bloom overlay controller
    ("OpenCode/Diagnostics/PerfFrameSampler.swift", "fileprivate static let shared = PerfFrameLink()"),  # CADisplayLink frame sampler
    ("OpenCode/Diagnostics/PerfFrameSampler.swift", "fileprivate static let shared = PerfLatencyLink()"),  # CADisplayLink latency sampler
    ("OpenCode/Diagnostics/PerfTimeline.swift", "fileprivate static let shared = PerfFrames()"),  # perf signpost frame counter
    ("OpenCode/Diagnostics/PerfTransitionWindow.swift", "fileprivate static let shared = PerfTransitionLink()"),  # PERF-only CADisplayLink transition window
    ("OpenCode/Diagnostics/ComposerFocusTrace.swift", "fileprivate static let shared = ComposerFocusTrace()"),  # DEBUG composer focus-morph lab trace
    ("OpenCode/Diagnostics/TouchProbe.swift", "fileprivate static let shared = TouchProbeRuntime()"),  # DEBUG touch-probe window hook
    ("OpenCode/Drawer/CatchUpStack+Gestures.swift", "fileprivate static let shared = CatchUpSwipeTrace()"),  # DEBUG Catch Up swipe trace
    ("OpenCode/Drawer/CatchUpDriftField.swift", 'nonisolated private static let shared = DotScopeMetalShared.make(fragment: "catchUpDriftFragment")'),  # compiled Metal fragment pipeline
    ("OpenCode/Session/AgentActivity/AgentActivityGlyph.swift", "fileprivate static let shared = AgentActivityGlyphModels()"),  # 60 Hz glyph model pool
    ("OpenCode/Settings/ConnectionScope.swift", 'nonisolated private static let shared = DotScopeMetalShared.make(fragment: "connectionScopeFragment")'),  # compiled Metal fragment pipeline
    ("OpenCode/Voice/DotScopeView.swift", 'nonisolated private static let shared = DotScopeMetalShared.make(fragment: "dotScopeFragment")'),  # compiled Metal fragment pipeline
}

# Pre-existing `.shared` reads inside reducers: `TuningFeature` drives the
# 60–120 Hz CADisplayLink slow-motion time scale (`AnimationTimeScale.shared`).
REDUCER_SINGLETON_ALLOWLIST = {
    ("OpenCode/Tuning/TuningFeature.swift", "AnimationTimeScale.shared.reset()"),  # resets CADisplayLink slow-motion scale when tuning stops or turns off (lines 189, 234)
    ("OpenCode/Tuning/TuningFeature.swift", "let applied = AnimationTimeScale.shared.setScale(scale)"),  # applies remote tuning slow-motion scale to display-link clock (line 384)
    ("OpenCode/Tuning/TuningFeature.swift", "let applied = AnimationTimeScale.shared.setScale(requested)"),  # applies playground command slow-motion scale to display-link clock (line 402)
}

REDUCER_ATTR_RE = re.compile(r"@Reducer\b")
REDUCER_CONF_RE = re.compile(r":\s*[^{]*\bReducer\b")
REDUCER_NAME_RE = re.compile(r"(?:Feature|Reducer)$")
REDUCER_BODY_RE = re.compile(r"\bfunc\s+reduce\s*\(\s*into\b|\bvar\s+body\s*:\s*some\s+Reducer\b")
REDUCER_TYPE_DECL_RE = re.compile(
    r"\b(?P<kind>struct|class|actor|enum|extension)\s+(?P<name>[A-Za-z_][\w.]*)"
)
NON_REDUCER_FEATURE_TYPES = {
    "ExperimentalFeature",
    "ExperimentalFeatures",
    "WhatsNewFeatureRow",
    "Reducer",
}
KNOWN_REDUCER_TYPES = {
    "VoiceCallLogging",
    "VoiceTimeline",
    "WhatsNewAcrossHomes",
}
REDUCER_SHARED_READ_RE = re.compile(
    r"\b(?!(?:self|state)\b)[A-Za-z_]\w*\.shared\b|(?<![\w.])\.shared\b"
)


def reducer_scope_lines(lines: list[str]) -> set[int]:
    """Return 1-based line numbers that lie inside a TCA `@Reducer`, `*Feature`/`*Reducer` type or extension."""
    in_reducer: set[int] = set()
    brace_depth = 0
    scope_stack: list[tuple[int, bool]] = []
    pending_reducer: bool | None = None
    pending_attr = False

    for idx, raw in enumerate(lines, 1):
        clean = strip_strings(code_part(raw))
        if REDUCER_ATTR_RE.search(clean):
            pending_attr = True
        m = REDUCER_TYPE_DECL_RE.search(clean)
        if m:
            root = m.group("name").split(".")[0]
            if root in NON_REDUCER_FEATURE_TYPES:
                is_red = False
            else:
                is_red = (
                    pending_attr
                    or root in KNOWN_REDUCER_TYPES
                    or bool(REDUCER_NAME_RE.search(root))
                    or bool(REDUCER_CONF_RE.search(clean))
                )
            pending_reducer = is_red
            pending_attr = False
        elif not (scope_stack and scope_stack[-1][1]) and REDUCER_BODY_RE.search(clean):
            pending_reducer = True

        line_in_reducer = bool(scope_stack and scope_stack[-1][1])
        for ch in clean:
            if ch == "{":
                if pending_reducer is not None:
                    scope_stack.append((brace_depth, pending_reducer))
                    pending_reducer = None
                brace_depth += 1
                if scope_stack and scope_stack[-1][1]:
                    line_in_reducer = True
            elif ch == "}":
                brace_depth = max(0, brace_depth - 1)
                while scope_stack and brace_depth <= scope_stack[-1][0]:
                    scope_stack.pop()
        if line_in_reducer:
            in_reducer.add(idx)

    return in_reducer


def check_reducer_singletons(rel: str, lines: list[str], errors: list[str]) -> None:
    in_reducer_lines = reducer_scope_lines(lines)
    if not in_reducer_lines:
        return
    for idx in sorted(in_reducer_lines):
        raw = lines[idx - 1]
        code = code_part(raw).strip()
        if not code or SHARED_SINGLETON_RE.search(code):
            continue
        clean = strip_strings(code)
        if REDUCER_SHARED_READ_RE.search(clean) and (rel, code) not in REDUCER_SINGLETON_ALLOWLIST:
            if not (
                has_valid_inline_allow(raw, "reducer-singleton", rel, idx, errors)
                or has_valid_inline_allow(raw, "shared-singleton", rel, idx, errors)
            ):
                errors.append(
                    f"{rel}:{idx}: [reducer-singleton] Direct `.shared` access in a reducer (`{code}`). "
                    f"Inject a `@Dependency` client instead of reading a singleton from a reducer (`AGENTS.md` §Architecture)."
                )


def check_shared_singletons(rel: str, lines: list[str], errors: list[str]) -> None:
    has_dependency_key = any("DependencyKey" in code_part(l) for l in lines)
    for idx, raw in enumerate(lines, 1):
        code = code_part(raw).strip()
        if not code:
            continue
        if SHARED_SINGLETON_RE.search(code):
            if not PRIVATE_MODIFIER_RE.search(code):
                if (rel, code) not in SHARED_SINGLETON_ALLOWLIST:
                    if not has_valid_inline_allow(raw, "shared-singleton", rel, idx, errors):
                        errors.append(
                            f"{rel}:{idx}: [shared-singleton] Non-private `static let/var shared` (`{code}`). "
                            f"Expose shared services through a `DependencyKey` (`@Dependency(\\.foo)`) and keep "
                            f"any process-wide backing instance `private`/`fileprivate static let shared` (`docs/architecture.md` §2)."
                        )
            elif not has_dependency_key and (rel, code) not in PRIVATE_SINGLETON_ALLOWLIST:
                if not has_valid_inline_allow(raw, "shared-singleton", rel, idx, errors):
                    errors.append(
                        f"{rel}:{idx}: [shared-singleton] `private`/`fileprivate static let/var shared` without a `DependencyKey` in `{rel}` (`{code}`). "
                        f"Expose business services through a `DependencyKey` (`@Dependency(\\.foo)`) (`AGENTS.md` §Architecture)."
                    )
    check_reducer_singletons(rel, lines, errors)


def check_haptics(rel: str, lines: list[str], errors: list[str]) -> None:
    if rel in HAPTICS_ALLOWLIST:
        return
    for idx, raw in enumerate(lines, 1):
        code = code_part(raw).strip()
        if not code:
            continue
        if HAPTICS_RE.search(code):
            if not has_valid_inline_allow(raw, "haptics", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [haptics] Direct `UIFeedbackGenerator` or `.sensoryFeedback` (`{code}`). "
                    f"Use `@Dependency(\\.haptics)` (`play` / `prepare`) or `.haptic(_:trigger:condition:)` (`OpenCode/Core/HapticsClient.swift`)."
                )


def registries_script():
    """`scripts/registries.py`, which lists `Entries/` and `Features/` at build time."""
    import importlib.util

    spec = importlib.util.spec_from_file_location("registries", ROOT / "scripts/registries.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


TAP_TARGET_OK_RE = re.compile(r"//\s*tap-target:\s*ok\s+\S")
TAP_TARGET_DEFINITIONS = {"OpenCode/Core/TapTarget.swift", "OpenCode/Core/Glass.swift"}
ROUND_SHAPE_RE = re.compile(r"\.contentShape\((?:\.interaction,\s*)?(?:\.circle|Circle\(\)|\.capsule|Capsule\(\))")
INTERACTIVE_GLASS_RE = re.compile(r"openCodeGlass\(.*?\binteractive:\s*(?!false\b)[^,)\s]|glassEffect\(.*?\.interactive\(\)")
# Views that take all the room they're offered: under `openCodeTapTarget()`'s
# minimum-only frame they stretch to split a row with their neighbours.
FLEXIBLE_BASE_RE = re.compile(
    r"^(?:Color(?:\.\w+|\()|(?:Rectangle|RoundedRectangle|UnevenRoundedRectangle|Capsule|Circle|Ellipse|ContainerRelativeShape|Spacer)\(|GeometryReader\b)"
)
EXACT_WIDTH_RE = re.compile(r"\.frame\(.*(?<!\w)width:")
EXACT_HEIGHT_RE = re.compile(r"\.frame\(.*(?<!\w)height:")
FADED_OUT_RE = re.compile(r"^\.opacity\((?:0(?:\.0)?\)|.*\?\s*0(?:\.0)?\s*:|.*:\s*0(?:\.0)?\s*\))")
HIDDEN_RE = re.compile(r"^\.hidden\(\)")
CENTRE_TAP_RE = re.compile(r"(?<![\w.])(?!app\.coordinate)[\w\]\)\[\"\.]+\.coordinate\(withNormalizedOffset:\s*CGVector\(dx:\s*0\.5,\s*dy:\s*0\.5\)\)\.tap\(\)")
TAP_TARGET_HELP = "Give the control `.openCodeTapTarget()` or `.openCodeGlassCircle(_:)` (OpenCode/Core/TapTarget.swift)"


def tap_target_ok(lines: list[str], idx: int) -> bool:
    """`// tap-target: ok <reason>` on line `idx` (1-based) or the line above."""
    return any(TAP_TARGET_OK_RE.search(lines[i - 1]) for i in (idx, idx - 1) if 1 <= i <= len(lines))


def tap_target_chain(stripped: list[str], idx: int) -> list[str]:
    """The modifier chain ending on line `idx` (1-based), its base view first."""
    line = stripped[idx - 1]
    if not line.startswith("."):
        return [line]
    chain = [line]
    i = idx - 2
    while i >= 0:
        prev = stripped[i]
        if prev:
            chain.insert(0, prev)
            if not prev.startswith("."):
                break
        i -= 1
    return chain


def check_tap_targets(rel: str, lines: list[str], errors: list[str]) -> None:
    """One owner for hit shapes: no round content shapes, no interactive glass
    without the shared target, no faded-out view left taking touches or
    VoiceOver focus, and no UI-test tap that skips the hit test."""
    if rel in TAP_TARGET_DEFINITIONS:
        return
    if rel.startswith("OpenCodeUITests/"):
        for idx, raw in enumerate(lines, 1):
            code = code_part(raw)
            if CENTRE_TAP_RE.search(code) and not tap_target_ok(lines, idx):
                errors.append(
                    f"{rel}:{idx}: [tap-target] A coordinate tap at an element's centre skips XCTest's hit test "
                    f"and hides tap-area bugs (OC-466). Use `tap(_:)` (or `tapDrawn(_:)` for controls XCTest wrongly "
                    f"calls unhittable), or justify it: `// tap-target: ok <reason>`."
                )
        return
    if not rel.startswith(TARGET_DIRS):
        return
    stripped = [code_part(l).strip() for l in lines]
    for idx, code in enumerate(stripped, 1):
        if not code or tap_target_ok(lines, idx):
            continue
        if ROUND_SHAPE_RE.search(code):
            errors.append(
                f"{rel}:{idx}: [tap-target] A circle or capsule content shape takes fewer touches than the "
                f"control's frame, glass and VoiceOver outline (OC-466). {TAP_TARGET_HELP}."
            )
        if "openCodeTapTarget(" in code:
            chain = tap_target_chain(stripped, idx)
            if FLEXIBLE_BASE_RE.search(chain[0]) and not (
                any(EXACT_WIDTH_RE.search(c) for c in chain) and any(EXACT_HEIGHT_RE.search(c) for c in chain)
            ):
                errors.append(
                    f"{rel}:{idx}: [tap-target] `openCodeTapTarget()` only sets a minimum, so a flexible "
                    f"`{chain[0].split('.')[0].split('(')[0]}` under it stretches across the room it's offered and "
                    f"moves its neighbours (OC-471). Pin its size first: `.frame(width: 44, height: 44)`."
                )
        if INTERACTIVE_GLASS_RE.search(code):
            chain = stripped[idx - 1 : idx + 7]
            if not any("openCodeTapTarget(" in c for c in chain):
                errors.append(
                    f"{rel}:{idx}: [tap-target] Interactive glass lights for any touch on it, so its control must "
                    f"take touches across the same frame. {TAP_TARGET_HELP}, or `// tap-target: ok <reason>` "
                    f"for glass that isn't a control."
                )
        faded = FADED_OUT_RE.search(code)
        hidden = HIDDEN_RE.search(code)
        if faded or hidden:
            window = stripped[max(0, idx - 8) : idx + 10]
            needs = ["accessibilityHidden("] if hidden else ["allowsHitTesting(", "accessibilityHidden("]
            # Always hidden from VoiceOver is decoration: its control owns the touch.
            decoration = any("accessibilityHidden(true)" in c for c in window)
            missing = [] if decoration and not hidden else [
                n for n in needs
                if not any(n in c or (n == "allowsHitTesting(" and "disabled(" in c) for c in window)
            ]
            if missing:
                what = "`.hidden()`" if hidden else "A view faded to opacity 0"
                errors.append(
                    f"{rel}:{idx}: [tap-target] {what} still takes "
                    f"{'VoiceOver focus' if hidden else 'touches and VoiceOver focus'}: add "
                    f"{' and '.join('`.' + n + '…)`' for n in missing)} beside it, or `// tap-target: ok <reason>`."
                )


def run_tap_target_self_tests() -> None:
    errs: list[str] = []
    check_tap_targets("OpenCode/Session/X.swift", [
        "Image(systemName: \"xmark\")",
        "  .frame(width: 44, height: 44)",
        "  .openCodeGlass(in: .circle, interactive: true)",
        "  .contentShape(.circle)",
    ], errs)
    assert len(errs) == 2 and all("[tap-target]" in e for e in errs), f"self-test failed: round glass passed: {errs}"
    errs = []
    check_tap_targets("OpenCode/Session/X.swift", [
        "Image(systemName: \"xmark\")",
        "  .openCodeGlassCircle(44)",
        "Text(\"Undo\")",
        "  .openCodeGlass(in: .capsule, interactive: canUndo)",
        "  .openCodeTapTarget()",
        "  .openCodeGlass(in: .capsule, interactive: false)",
        "Color.clear",
        "  .opacity(isShown ? 1 : 0)",
        "  .allowsHitTesting(isShown)",
        "  .accessibilityHidden(!isShown)",
        "Text(\"Measure\")",
        "  .hidden()",
        "  .accessibilityHidden(true)",
        "  .contentShape(.circle) // tap-target: ok a dial's round face is its control",
        "  .background(color.opacity(0))",
    ], errs)
    assert not errs, f"self-test failed: shared targets rejected: {errs}"
    errs = []
    check_tap_targets("OpenCode/Session/X.swift", ["Text(\"A\")", "  .opacity(gone ? 0 : 1)"], errs)
    assert len(errs) == 1 and "touches" in errs[0], f"self-test failed: faded view passed: {errs}"
    errs = []
    check_tap_targets("OpenCodeUITests/XTests.swift", [
        "send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()",
        "app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()",
        "// tap-target: ok drawn under the keyboard's accessory, which XCTest calls unhittable",
        "row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()",
    ], errs)
    assert len(errs) == 1 and ":1:" in errs[0], f"self-test failed: centre taps: {errs}"
    errs = []
    check_tap_targets("OpenCode/Session/X.swift", [
        "Color.clear",
        "  .openCodeTapTarget()",
        "Rectangle().fill(.clear).openCodeTapTarget()",
        "Color.clear",
        "  .frame(minWidth: 44, minHeight: 44)",
        "  .openCodeTapTarget()",
        "Color.clear",
        "  .frame(width: 44, height: 44)",
        "  // A comment.",
        "  .openCodeTapTarget()",
        "Image(systemName: \"mic\")",
        "  .openCodeTapTarget()",
    ], errs)
    assert len(errs) == 3 and all(f"X.swift:{n}:" in e for e, n in zip(errs, (2, 3, 6))), f"self-test failed: flexible targets: {errs}"
    errs = []
    check_tap_targets("OpenCode/Session/X.swift", [
        "Color.clear.openCodeGlass(in: .rect(cornerRadius: r), interactive: interactive)",
        "Color.clear.openCodeGlass(in: .rect(cornerRadius: r), interactive: false)",
    ], errs)
    assert len(errs) == 1 and ":1:" in errs[0], f"self-test failed: nested-paren glass: {errs}"


def run_self_tests() -> None:
    # 1. view-side-effects: reducer `state.$key.withLock` and non-View model `$key.withLock`
    # in a file that also declares a `View` (e.g. CatchUpStack.swift, TranscriptImageViewer.swift)
    # must pass; direct `$key.withLock` inside a `View` must fail.
    mixed_view_file = [
        "@Reducer struct CatchUpFeature {",
        "  func reduce(into state: inout State, action: Action) -> Effect<Action> {",
        "    state.$isMuted.withLock { $0 = true }",
        "    return .none",
        "  }",
        "}",
        "final class CatchUpCoordinator {",
        "  @Shared(.isMuted) var isMuted = false",
        "  func reset() { $isMuted.withLock { $0 = false } }",
        "}",
        "struct CatchUpView: View {",
        "  @Shared(.isMuted) var isMuted = false",
        "  var body: some View { Text(\"ok\") }",
        "}",
    ]
    errs: list[str] = []
    check_view_side_effects("OpenCode/Drawer/CatchUpStack.swift", mixed_view_file, errs)
    assert not errs, f"self-test failed: expected mixed reducer/view file to pass, got {errs}"

    bad_view_file = mixed_view_file[:-2] + [
        '  var body: some View { Button("Mute") { $isMuted.withLock { $0 = true } } }',
        "}",
    ]
    errs = []
    check_view_side_effects("OpenCode/Drawer/CatchUpStack.swift", bad_view_file, errs)
    assert len(errs) == 1 and "[view-side-effects]" in errs[0], (
        f"self-test failed: expected View $key.withLock to fail, got {errs}"
    )

    # 2. error-copy: AppLog/log calls, substring predicates (.contains / .localizedCaseInsensitiveContains),
    # and test files must pass; user-facing error copy must fail.
    non_user_facing_lines = [
        'AppLog.network.error("Could not connect to server")',
        "AppLog.voice.warning(",
        '  "Couldn\'t open audio session"',
        ")",
        "voiceCallLog.noteCurrent(",
        '  .audio, "WebRTC couldn\'t connect; trying a WebSocket"',
        ")",
        'NSLog("Unable to bind socket")',
        'if message.contains("Could not find") || detail.localizedCaseInsensitiveContains("unable to connect") {',
        '  let matched = raw.localizedStandardContains("couldn\'t")',
        "}",
    ]
    errs = []
    check_error_copy("OpenCode/Session/SessionFeature.swift", non_user_facing_lines, errs)
    assert not errs, f"self-test failed: expected log and predicate lines to pass, got {errs}"

    errs = []
    check_error_copy("OpenCodeTests/SessionFeatureTests.swift", ['let msg = "Could not load session"'], errs)
    assert not errs, f"self-test failed: expected test file to be skipped, got {errs}"

    errs = []
    check_error_copy(
        "OpenCode/Composer/DictationClient.swift",
        ['case .audioFormatUnavailable: "Dictation couldn\'t start an audio session."'],
        errs,
    )
    assert len(errs) == 1 and "[error-copy]" in errs[0], (
        f"self-test failed: expected DictationClient straight apostrophe to fail, got {errs}"
    )

    errs = []
    check_error_copy(
        "OpenCode/Session/SessionView.swift",
        ['Label("Could Not Load Session", systemImage: "exclamationmark.triangle")'],
        errs,
    )
    assert len(errs) == 1 and "[error-copy]" in errs[0], (
        f"self-test failed: expected SessionView 'Could Not' to fail, got {errs}"
    )

    # 3. shared-singleton & reducer-singleton: unallowlisted singletons and `.shared`
    # reads inside reducers must fail; DependencyKey private backings and reducer
    # state properties (`state.sharedSend`) must pass.
    errs = []
    check_shared_singletons(
        "OpenCode/Session/NewService.swift",
        ["final class NewService { static let shared = NewService() }"],
        errs,
    )
    assert len(errs) == 1 and "[shared-singleton]" in errs[0], (
        f"self-test failed: expected public static let shared to fail, got {errs}"
    )

    errs = []
    check_shared_singletons(
        "OpenCode/Session/NewService.swift",
        ["final class NewService { fileprivate static let shared = NewService() }"],
        errs,
    )
    assert len(errs) == 1 and "[shared-singleton]" in errs[0], (
        f"self-test failed: expected private singleton without DependencyKey to fail, got {errs}"
    )

    errs = []
    check_shared_singletons(
        "OpenCode/Session/NewService.swift",
        [
            "extension NewServiceClient: DependencyKey { static let liveValue = Self() }",
            "final class NewService { fileprivate static let shared = NewService() }",
        ],
        errs,
    )
    assert not errs, f"self-test failed: expected DependencyKey backing to pass, got {errs}"

    errs = []
    check_shared_singletons(
        "OpenCode/Session/SessionFeature+Send.swift",
        [
            "extension SessionFeature {",
            "  func send(_ state: inout State) -> Effect<Action> {",
            "    guard let send = state.sharedSend else { return .none }",
            "    SessionNotifications.shared.forget(serverKey: \"k\")",
            "    return .none",
            "  }",
            "}",
        ],
        errs,
    )
    assert len(errs) == 1 and "[reducer-singleton]" in errs[0] and ":4:" in errs[0], (
        f"self-test failed: expected reducer .shared read to fail, got {errs}"
    )


def check_registries(errors: list[str]) -> None:
    """[registries] What's New entries register from their own files."""
    module = registries_script()
    module.whats_new(errors)
    module.check(errors)


def run_registries_self_tests() -> None:
    module = registries_script()
    entry = '  static let x: WhatsNewEntry = .smaller(id: "x", day: "2026-10-31", title: "X")'
    assert not module.stray_errors(module.WHATS_NEW_DIR / "2026-10-31-01-x.swift", entry), "self-test failed: entry file flagged"
    errs = module.stray_errors(ROOT / "OpenCode/Settings/WhatsNew/WhatsNewMore.swift", entry)
    assert errs and "[registries]" in errs[0], f"self-test failed: entry outside Entries/ passed: {errs}"


def check_hot_effects(rel: str, lines: list[str], errors: list[str]) -> None:
    """Content batches may retune keyed timers, never allocate one per batch.

    Track the case's indentation so nested event switches don't end its scope.
    This is intentionally a narrow lint, complemented by clock/task-count tests.
    """
    if not rel.startswith("OpenCode/"):
        return
    hot_indent: int | None = None
    for lineno, raw in enumerate(lines, 1):
        code = strip_strings(code_part(raw))
        indent = len(code) - len(code.lstrip())
        if re.match(r"\s*(?:case\b|default\s*:)", code):
            if hot_indent is not None and indent <= hot_indent:
                hot_indent = None
            if re.match(r"\s*case\s+(?:let\s+)?\.contentBatch\b", code):
                hot_indent = indent
        if hot_indent is not None and re.search(r"\.cancellable\s*\(|\bsleepWatchdog\s*\(", code):
            if not has_valid_inline_allow(raw, "hot-effect-churn", rel, lineno, errors):
                errors.append(
                    f"{rel}:{lineno}: [hot-effect-churn] Don't create/cancel timer effects in contentBatch; "
                    "update the inactivity deadline and retune only on session/cadence changes (watchdog)."
                )


def run_hot_effect_self_tests() -> None:
    bad = ["    case let .contentBatch(id, events):", "      switch event {",
           "      case .textDelta: break", "      default: break", "      }",
           "      return .run { _ in }.cancellable(id: timer, cancelInFlight: true)",
           "    case .task:", "      return .run { _ in }.cancellable(id: timer, cancelInFlight: true)"]
    errors: list[str] = []
    check_hot_effects("OpenCode/Session/Test.swift", bad, errors)
    assert len(errors) == 1 and ":6:" in errors[0], errors
    errors = []
    check_hot_effects("OpenCode/Session/Test.swift", [
        "case .contentBatch:", "  return watchdog(&state)",
        "case .watchdogElapsed:", "  return sleepWatchdog(schedule, generation: generation)",
    ], errors)
    assert not errors, errors



def check_perf_caches(rel: str, lines: list[str], errors: list[str]) -> None:
    code = "\n".join(code_part(line) for line in lines)
    # These fixed-size icon/map caches predate the transcript budget. Do not
    # expand this exception to caches that accept arbitrary image dimensions.
    fixed_size = {"OpenCode/Transcript/InlineLinkIcons.swift", "OpenCode/Composer/SharedLocation.swift"}
    if rel not in fixed_size and re.search(r"NSCache\s*<[^>]*\bUIImage\b", code):
        if "totalCostLimit" not in code or not re.search(r"setObject\([^\n]*\bcost:", code):
            errors.append(f"{rel}:1: [image-cache-budget] Image caches need a decoded-pixel cost and totalCostLimit, or DecodedImageCache's hard budget.")
    if rel == "OpenCode/Session/SessionView.swift" and not re.search(r"\.environment\(\\\.dotScopeCovered,\s*store\.isCovered\)", code):
        errors.append(f"{rel}:1: [covered-scope-pause] Session coverage must reach the common Metal scope boundary.")


def run_perf_cache_self_tests() -> None:
    errors: list[str] = []
    check_perf_caches("OpenCode/X.swift", ["let cache = NSCache<NSString, UIImage>()", "cache.setObject(image, forKey: key)"], errors)
    assert len(errors) == 1 and "image-cache-budget" in errors[0]
    errors = []
    check_perf_caches("OpenCode/X.swift", ["let cache = NSCache<NSString, UIImage>()", "cache.totalCostLimit = budget", "cache.setObject(image, forKey: key, cost: bytes)"], errors)
    assert not errors
    check_perf_caches("OpenCode/Session/SessionView.swift", ["struct SessionView {}"], errors)
    assert len(errors) == 1 and "covered-scope-pause" in errors[0]


TUNABLE_DECL_RE = re.compile(
    r"^\s*static\s+let\s+(?P<prop>[A-Za-z_]\w*)\s*=\s*(?P<kind>Tunable(?:Spring)?(?:<\s*(?P<choice>[A-Za-z_]\w*)\s*>)?)\s*\(\s*\"(?P<key>[^\"]+)\""
)
TUNABLE_TABLE_TOKEN_RE = re.compile(
    r"\b(?:[A-Za-z_]\w*\.)?[A-Za-z_]\w*(?:\.(?:duration|bounce))?\.(?:descriptor|preset)\b"
)
QUALIFIED_REF_RE = re.compile(r"\b([A-Za-z_]\w*)\.([A-Za-z_]\w*)\b")
VALUE_OF_REF_RE = re.compile(r"\bvalue\s*\(\s*of:\s*(?:[A-Za-z_]\w*\.)?([A-Za-z_]\w*)")
CASE_RETURN_REF_RE = re.compile(r"\bcase\s+\.[A-Za-z_]\w*\s*:\s*(?:return\s+)?([A-Za-z_]\w*)\b")
TERNARY_SPRING_REF_RE = re.compile(r"\?\s*([A-Za-z_]\w*)\s*:\s*([A-Za-z_]\w*)\s*\)\s*\.\s*(?:animation|spring)\b")
STRING_KEY_RE = re.compile(r'"([a-zA-Z0-9_.]+)"')
TYPEALIAS_RE = re.compile(r"\btypealias\s+([A-Za-z_]\w*)\s*=\s*([A-Za-z_]\w*)")
CHOICE_ENUM_RE = re.compile(r"\benum\s+(?P<name>[A-Za-z_]\w*)\s*:[^{]*\bTunableChoice\b")
STITCHABLE_RE = re.compile(r"\[\[\s*stitchable\s*\]\]\s+[A-Za-z0-9_]+\s+(?P<name>[A-Za-z_]\w*)\s*\(")
SHADER_LIB_REF_RE = re.compile(
    r'\bShaderLibrary\.(?P<dot>[A-Za-z_]\w*)\b|\bShaderLibrary\s*\[\s*dynamicMember:\s*"(?P<dyn>[A-Za-z_]\w*)"\s*\]'
)

# Pre-existing unread Tunables in untouched / in-flight areas:
# - Shared Motion vocabulary constants (`OpenCode/Core/Motion/MotionConstants.swift`), the canonical
#   springs and fades call sites adopt as they move off literals, so some have no reader yet
#   (docs/motion.md §4).
# - In-flight photo study (`ComposerMorph.swift`).
UNUSED_TUNABLE_ALLOWLIST: set[tuple[str, str]] = {
    # Shared Motion vocabulary (docs/motion.md §4)
    ("OpenCode/Core/Motion/MotionConstants.swift", "motion.geometry.blurSheet"),
    ("OpenCode/Core/Motion/MotionConstants.swift", "motion.geometry.blurBackdrop"),
    ("OpenCode/Core/Motion/MotionConstants.swift", "motion.geometry.panelRise"),
    # In-flight photo study (OC-425)
    ("OpenCode/Composer/ComposerMorph.swift", "composer.morph.photoScrollExpand"),
}

UNUSED_SHADER_ALLOWLIST: set[tuple[str, str]] = set()

# The experiments' one table (`case name = "key"`); its own `row` switch doesn't count as a read.
EXPERIMENT_TABLE = "OpenCode/Settings/Experimental/ExperimentalFeature.swift"

UNUSED_FLAG_ALLOWLIST: set[tuple[str, str]] = set()


def metal_files() -> list[Path]:
    out: list[Path] = []
    for d in TARGET_DIRS:
        base = ROOT / d
        if base.exists():
            out.extend(sorted(base.rglob("*.metal")))
    return out


def check_unused_tunables_and_flags(
    swift_sources: dict[str, list[str]],
    errors: list[str],
) -> None:
    """Enforce `unused-tunable` and `unused-flag` across the target Swift files."""
    decls: list[tuple[str, int, str, str, str | None, str, str]] = []
    choice_enums: list[tuple[str, int, str, str]] = []
    exp_cases: list[tuple[str, int, str, str]] = []
    qual_reads: set[tuple[str, str]] = set()
    file_prop_reads: set[tuple[str, str]] = set()
    key_reads: set[str] = set()
    typealiases: dict[tuple[str, str], str] = {}
    dot_member_reads_by_file: dict[str, set[str]] = {}
    type_token_reads: set[tuple[str, int, str]] = set()

    for rel, lines in swift_sources.items():
        owner = ""
        in_reg_call = False
        reg_paren = 0
        dot_members: set[str] = set()
        dot_member_reads_by_file[rel] = dot_members

        for idx, raw in enumerate(lines, 1):
            code = code_part(raw)
            if not code.strip():
                continue

            for m in re.finditer(r"\.([A-Za-z_]\w*)\b", code):
                dot_members.add(m.group(1))

            cm = CHOICE_ENUM_RE.search(code)
            if cm:
                choice_enums.append((rel, idx, cm.group("name"), raw))

            if rel == EXPERIMENT_TABLE:
                em = re.match(r"^\s*case\s+([A-Za-z_]\w*)\s*=\s*\"", code)
                if em:
                    exp_cases.append((rel, idx, em.group(1), raw))

            for tm in TYPE_OR_EXT_DECL_RE.finditer(code):
                owner = tm.group("name")
            for tam in TYPEALIAS_RE.finditer(code):
                typealiases[(rel, tam.group(1))] = tam.group(2)

            dm = TUNABLE_DECL_RE.match(code)
            if dm:
                decls.append((
                    rel,
                    idx,
                    owner,
                    dm.group("prop"),
                    dm.group("choice"),
                    dm.group("key"),
                    raw,
                ))
                continue

            if in_reg_call:
                reg_paren += code.count("(") - code.count(")")
                if reg_paren <= 0:
                    in_reg_call = False
                continue
            if re.search(r"\bstore\.register\s*\(", code):
                reg_paren = code.count("(") - code.count(")")
                if reg_paren > 0:
                    in_reg_call = True
                continue
            if re.search(r"\bfor\s+spring\s+in\s+\[", code):
                continue

            cleaned = TUNABLE_TABLE_TOKEN_RE.sub("", code)
            for qm in QUALIFIED_REF_RE.finditer(cleaned):
                lhs, rhs = qm.group(1), qm.group(2)
                qual_reads.add((lhs, rhs))
                if lhs == "Self" and owner:
                    qual_reads.add((owner, rhs))
                if (rel, lhs) in typealiases:
                    qual_reads.add((typealiases[(rel, lhs)], rhs))
                file_prop_reads.add((rel, lhs))
            for vm in VALUE_OF_REF_RE.finditer(cleaned):
                file_prop_reads.add((rel, vm.group(1)))
            for crm in CASE_RETURN_REF_RE.finditer(cleaned):
                file_prop_reads.add((rel, crm.group(1)))
            for tsm in TERNARY_SPRING_REF_RE.finditer(cleaned):
                file_prop_reads.add((rel, tsm.group(1)))
                file_prop_reads.add((rel, tsm.group(2)))
            for km in STRING_KEY_RE.finditer(cleaned):
                key_reads.add(km.group(1))
            for idm in re.finditer(r"\b([A-Za-z_]\w*)\b", cleaned):
                type_token_reads.add((rel, idx, idm.group(1)))

    read_choice_types: set[str] = set()
    for rel, idx, owner, prop, choice_type, key, raw in decls:
        is_read = (
            (owner, prop) in qual_reads
            or (rel, prop) in file_prop_reads
            or key in key_reads
        )
        if is_read:
            if choice_type:
                read_choice_types.add(choice_type)
            continue
        if (rel, key) in UNUSED_TUNABLE_ALLOWLIST:
            continue
        if not has_valid_inline_allow(raw, "unused-tunable", rel, idx, errors):
            errors.append(
                f'{rel}:{idx}: [unused-tunable] Tunable `{owner}.{prop}` (`"{key}"`) is declared but never read '
                f"outside its declaration and tuning tables. Read `.value` (or `store.value(of:)`), or delete it."
            )

    for rel, idx, name, raw in exp_cases:
        used_elsewhere = any(
            other_rel != rel and name in members
            for other_rel, members in dot_member_reads_by_file.items()
        )
        if used_elsewhere or (rel, name) in UNUSED_FLAG_ALLOWLIST:
            continue
        if not has_valid_inline_allow(raw, "unused-flag", rel, idx, errors):
            errors.append(
                f"{rel}:{idx}: [unused-flag] ExperimentalFeature `.{name}` has no reads outside `{rel}`. "
                f"Gate the feature on `experimentalFeatures.isEnabled(.{name})` or remove the dead flag."
            )

    for rel, idx, ename, raw in choice_enums:
        if ename in read_choice_types:
            continue
        used_outside_decl = any(
            tok == ename and not (r == rel and line_no == idx)
            for r, line_no, tok in type_token_reads
        )
        if used_outside_decl or (rel, ename) in UNUSED_FLAG_ALLOWLIST:
            continue
        if not has_valid_inline_allow(raw, "unused-flag", rel, idx, errors):
            errors.append(
                f"{rel}:{idx}: [unused-flag] Study enum `{ename}` (`TunableChoice`) has no active reads. "
                f"Read its `Tunable<{ename}>` or delete the unused enum."
            )


def check_unused_shaders(
    swift_sources: dict[str, list[str]],
    metal_sources: dict[str, list[str]],
    errors: list[str],
) -> None:
    """Enforce `unused-shader`: every Metal `[[ stitchable ]]` function is referenced via `ShaderLibrary` in Swift."""
    referenced_shaders: set[str] = set()
    for lines in swift_sources.values():
        for raw in lines:
            code = code_part(raw)
            for m in SHADER_LIB_REF_RE.finditer(code):
                name = m.group("dot") or m.group("dyn")
                if name:
                    referenced_shaders.add(name)

    for rel, lines in metal_sources.items():
        text = "\n".join(code_part(l) for l in lines)
        for m in STITCHABLE_RE.finditer(text):
            name = m.group("name")
            if name in referenced_shaders or (rel, name) in UNUSED_SHADER_ALLOWLIST:
                continue
            idx = text[: m.start()].count("\n") + 1
            raw = lines[idx - 1] if 1 <= idx <= len(lines) else ""
            if not has_valid_inline_allow(raw, "unused-shader", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [unused-shader] Metal `[[ stitchable ]]` function `{name}` has no "
                    f"`ShaderLibrary.{name}` reference in Swift. Reference it from Swift or delete the dead shader."
                )


def run_unused_code_self_tests() -> None:
    errs: list[str] = []
    swift_fixture = {
        EXPERIMENT_TABLE: [
            "enum ExperimentalFeature: String, CaseIterable {",
            '  case usedFlag = "used-flag"',
            '  case deadFlag = "dead-flag"',
            "  private var row: Row {",
            "    switch self {",
            '    case .usedFlag: Row("Used", .drawer, "")',
            '    case .deadFlag: Row("Dead", .drawer, "")',
            "    }",
            "  }",
            "}",
        ],
        "OpenCode/Session/Feature.swift": [
            "enum UsedStudy: String, TunableChoice { case a, b }",
            "enum DeadStudy: String, TunableChoice { case a, b }",
            "enum MyTunables {",
            '  static let active = Tunable<UsedStudy>("my.active", "Active", default: .a)',
            '  static let dead = Tunable<DeadStudy>("my.dead", "Dead", default: .a)',
            "  static let descriptors = [active.descriptor, dead.descriptor]",
            "  static func register(in store: TuningStore = .shared) {",
            "    store.register(active, dead)",
            "  }",
            "}",
            "func check(exp: ExperimentalFeatures) -> Bool {",
            "  _ = ShaderLibrary.activeShader(.float(1))",
            "  return exp.isEnabled(.usedFlag) && MyTunables.active.value == .a",
            "}",
        ],
    }
    metal_fixture = {
        "OpenCode/Session/Shaders.metal": [
            "[[ stitchable ]] half4 activeShader(float2 pos, half4 color, float x) { return color; }",
            "[[ stitchable ]] half4 deadShader(float2 pos, half4 color) { return color; }",
        ],
    }
    check_unused_tunables_and_flags(swift_fixture, errs)
    check_unused_shaders(swift_fixture, metal_fixture, errs)
    assert len(errs) == 4, f"self-test failed: expected 4 unused errors, got {errs}"
    assert any("[unused-tunable]" in e and "MyTunables.dead" in e for e in errs), f"missing unused-tunable: {errs}"
    assert any("[unused-flag]" in e and ".deadFlag" in e for e in errs), f"missing deadFlag: {errs}"
    assert any("[unused-flag]" in e and "DeadStudy" in e for e in errs), f"missing DeadStudy: {errs}"
    assert any("[unused-shader]" in e and "deadShader" in e for e in errs), f"missing deadShader: {errs}"


# ---- Ratchets: ceilings in scripts/ratchets.d/*.txt (`rule path count`, sorted, one per line) may only go down. ----
# Each source folder has its own fragment (`OpenCode/Composer/…` → `OpenCode-Composer.txt`, `OpenCodeTests/…` →
# `OpenCodeTests.txt`), so branches working in different areas never edit the same file; they're merged on read.
# Growing past a ceiling fails. Sitting below it fails for the count rules, but a file-length ceiling has slack:
# branches add and remove lines all day, and an exact count made every one of them edit the same line.
# `--record-ratchets` lowers ceilings to today's counts (never raises one); scripts/merge-driver.py keeps
# the lower ceiling when branches meet. A file back under MAX_FILE_LINES must drop its line.
#
# `motion-violation` is the one folder rule: its path is an area (`OpenCode/Composer/`) and its count
# sums every motion-language finding (`docs/motion.md` §3) in that area's files, so the six subsystem
# migrations each lower their own single line.
RATCHETS_DIR = ROOT / "scripts" / "ratchets.d"
MAX_FILE_LINES = 1200
RATCHET_RULES = (
    "empty-catch", "file-length", "motion-violation", "try-optional-write", "unused-property-wrapper",
    "view-dependency", "view-singleton", "write-only-private-var",
)

_WRITE_OR_SEND_NAME = (
    r"(?:write|createDirectory|removeItem|moveItem|copyItem|setResourceValues|send|send[A-Z]\w*|post|post[A-Z]\w*)"
)
# `try?` must be applied to the call itself: the operand starts with an optional `await`, then a dotted chain
# (each link may carry one level of call parens) that ends in the send or write call.
TRY_OPTIONAL_OPERAND_RE = re.compile(
    r"^(?:await\s+)?(?:[\w?!]+(?:\([^()]*\))?\.)*" + _WRITE_OR_SEND_NAME + r"\s*\("
)
EMPTY_CATCH_RE = re.compile(r"\bcatch\b(?:\s+[^{\n]*)?\{\s*\}")
# System singletons are fine in a View; what the rule targets is app business singletons.
SYSTEM_SHARED_TYPES = (
    "UIApplication|NotificationCenter|FileManager|URLSession|UIDevice|UIScreen|PHPhotoLibrary|WidgetCenter|"
    "UIMenuController|URLCache|HTTPCookieStorage|UNUserNotificationCenter|SKStoreReviewController|"
    "CLLocationManager|MPRemoteCommandCenter|BGTaskScheduler|AVAudioSession|UIAccessibility|WKProcessPool"
)
VIEW_SHARED_READ_RE = re.compile(
    r"(?<![\w$.@])(?!(?:" + SYSTEM_SHARED_TYPES + r")\.)[A-Z]\w*\.shared\b(?!\s*\()"
)
# `@Dependency(\.haptics)` is the vocabulary AGENTS.md prescribes for Views; other dependencies still count.
VIEW_DEPENDENCY_RE = re.compile(r"@Dependency\s*\((?!\s*\\\.haptics\b)")


def ratchets_rel(rel: str) -> str:
    """The fragment holding `rel`'s ceilings: its top folder, plus the next one under OpenCode/.

    A folder rule passes `OpenCode/Composer/` (trailing slash), which lands in the same fragment.
    """
    parts = rel.split("/")
    area = "-".join(parts[:2]) if len(parts) > 2 else parts[0]
    return f"scripts/ratchets.d/{area}.txt"


def load_ratchets() -> dict[str, dict[str, int]]:
    out: dict[str, dict[str, int]] = {rule: {} for rule in RATCHET_RULES}
    for path in sorted(RATCHETS_DIR.glob("*.txt")) if RATCHETS_DIR.exists() else []:
        frag = path.relative_to(ROOT).as_posix()
        for n, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) != 3 or parts[0] not in RATCHET_RULES or not parts[2].isdigit():
                raise SystemExit(f"{frag}:{n}: expected `<rule> <path> <count>` with a known rule")
            if ratchets_rel(parts[1]) != frag:
                raise SystemExit(f"{frag}:{n}: `{parts[1]}` belongs in {ratchets_rel(parts[1])}")
            if parts[1] in out[parts[0]]:
                raise SystemExit(f"{frag}:{n}: `{parts[0]} {parts[1]}` is listed twice")
            out[parts[0]][parts[1]] = int(parts[2])
    return out


def write_ratchets(data: dict[str, dict[str, int]]) -> None:
    rows = sorted((rule, path, n) for rule, entries in data.items() for path, n in entries.items())
    frags: dict[str, str] = {}
    for rule, path, n in rows:
        frags[ratchets_rel(path)] = frags.get(ratchets_rel(path), "") + f"{rule} {path} {n}\n"
    RATCHETS_DIR.mkdir(parents=True, exist_ok=True)
    for old in RATCHETS_DIR.glob("*.txt"):
        if old.relative_to(ROOT).as_posix() not in frags:
            old.unlink()
    for frag, text in frags.items():
        (ROOT / frag).write_text(text, encoding="utf-8")


def ratchet_compare(rule: str, rel: str, actual: int, allow: dict[str, int], help_text: str,
                    errors: list[str], lines_hint: str = "", floor: int = 0, slack: bool = False) -> None:
    allowed = allow.get(rel, floor)
    label = rel.rstrip("/")
    if actual > allowed:
        errors.append(f"{label}:1: [{rule}] {actual} found{lines_hint}, ceiling is {allowed} in {ratchets_rel(rel)}. {help_text}")
    elif actual < allowed and rel in allow and not (slack and actual > floor):
        action = (f"lower `{label}` to `{actual}`" if actual > floor else f"remove the `{rule} {rel}` line")
        errors.append(
            f"{label}:1: [{rule}] only {actual} found but the ceiling is {allowed}: {action} in `{ratchets_rel(rel)}` "
            f"(or run `--record-ratchets`)."
        )


def line_hint(hits: list[int]) -> str:
    return f" (lines {', '.join(str(i) for i in hits[:8])})" if hits else ""


MOTION_HELP = (
    "Name a `Motion.<role>` instead (`Motion.microIn`, `Motion.layout`, `Motion.panelOpen`, "
    "`Motion.reduced` … docs/motion.md §3); `bun scripts/motion-check.ts --changed --strict` lists the "
    "new lines, and `// motion-allow: <rule> -- <reason>` documents a real exception."
)


def motion_area(rel: str) -> str:
    """`OpenCode/Composer/Foo.swift` → `OpenCode/Composer/`: one motion ceiling per area."""
    parts = rel.split("/")
    return f"{parts[0]}/{parts[1]}/" if len(parts) > 2 else f"{parts[0]}/"


def check_motion(swift_sources: dict[str, list[str]], allow: dict[str, int], errors: list[str]) -> None:
    counts: dict[str, int] = {}
    examples: dict[str, list[str]] = {}
    for rel, lines in swift_sources.items():
        errors.extend(motion_static_check.motion_allow_errors(rel, lines))
        hits = motion_static_check.motion_findings(rel, lines)
        if not hits:
            continue
        area = motion_area(rel)
        counts[area] = counts.get(area, 0) + len(hits)
        examples.setdefault(area, []).extend(f"{rel}:{line} [{rule}]" for line, rule in hits[:3])
    for area in sorted(set(counts) | set(allow)):
        hint = ""
        if examples.get(area):
            hint = " Now: " + ", ".join(examples[area][:4]) + "."
        ratchet_compare("motion-violation", area, counts.get(area, 0), allow, MOTION_HELP + hint, errors)


def file_length_check(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    ratchet_compare("file-length", rel, len(lines), allow,
                    "Split the file along a real seam.", errors, floor=MAX_FILE_LINES, slack=True)


def try_optional_write_hits(rel: str, lines: list[str], errors: list[str]) -> list[int]:
    code = [strip_strings(code_part(raw)) for raw in lines]
    hits: list[int] = []
    for idx, text in enumerate(code):
        for m in re.finditer(r"\btry\?", text):
            operand = text[m.end():].strip()
            call_idx = idx
            if not operand:
                call_idx = next((j for j in range(idx + 1, len(code)) if code[j].strip()), idx)
                operand = code[call_idx].strip() if call_idx != idx else ""
            if TRY_OPTIONAL_OPERAND_RE.match(operand):
                if has_valid_inline_allow(lines[idx], "try-optional-write", rel, idx + 1, errors) or \
                   has_valid_inline_allow(lines[call_idx], "try-optional-write", rel, call_idx + 1, errors):
                    continue
                hits.append(idx + 1)
    return hits


def check_try_optional_writes(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = try_optional_write_hits(rel, lines, errors)
    ratchet_compare("try-optional-write", rel, len(hits), allow,
                    "Don't swallow network sends or file writes with `try?`; catch and log through `AppLog`.",
                    errors, line_hint(hits))


def empty_catch_hits(lines: list[str]) -> list[int]:
    cleaned = "\n".join(strip_strings(code_part(line)) for line in lines)
    return [cleaned.count("\n", 0, m.start()) + 1 for m in EMPTY_CATCH_RE.finditer(cleaned)]


def check_empty_catch(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = empty_catch_hits(lines)
    ratchet_compare("empty-catch", rel, len(hits), allow,
                    "Handle or log the error through `AppLog` instead of `catch {}`.", errors, line_hint(hits))


def view_singleton_hits(lines: list[str]) -> list[int]:
    scope = view_scope_lines(lines)
    hits = []
    for idx, raw in enumerate(lines, 1):
        if idx not in scope:
            continue
        code = strip_strings(code_part(raw))
        if VIEW_SHARED_READ_RE.search(code) or VIEW_DEPENDENCY_RE.search(raw.split("//")[0]):
            hits.append(idx)
    return hits


def check_view_singletons(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = view_singleton_hits(lines)
    ratchet_compare("view-singleton", rel, len(hits), allow,
                    "Views get values from stores or the environment: no business `.shared` reads or `@Dependency` "
                    "(except haptics) in a View.", errors, line_hint(hits))


# ---- view-dependency, unused-property-wrapper, write-only-private-var ----
VIEW_OR_MODIFIER_DECL_RE = re.compile(
    r"\b(?P<kind>struct|extension)\s+(?P<name>[A-Za-z_]\w*)\b[^{]*:\s*[^{]*\b(?:View|ViewModifier)\b(?!\w)"
)
DEPENDENCY_ATTR_RE = re.compile(r"@Dependency\s*\(")
PROPERTY_WRAPPER_RE = re.compile(r"@(?:Environment|ScaledMetric|State|FocusState|GestureState|Dependency)\b")
PRIVATE_VAR_RE = re.compile(r"\bprivate\s+(?:static\s+)?var\s+(?P<name>[A-Za-z_]\w*)\b")


def view_or_modifier_lines(lines: list[str]) -> set[int]:
    """1-based lines inside a `View` or `ViewModifier` struct (or an extension that declares the conformance,
    or extends a type this file declares as one)."""
    cleaned = [strip_strings(code_part(raw)) for raw in lines]
    names = {m.group("name") for clean in cleaned for m in VIEW_OR_MODIFIER_DECL_RE.finditer(clean)}
    inside: set[int] = set()
    depth = 0
    stack: list[int] = []
    pending = False
    for idx, clean in enumerate(cleaned, 1):
        m = TYPE_OR_EXT_DECL_RE.search(clean)
        if m and not stack:
            pending = bool(VIEW_OR_MODIFIER_DECL_RE.search(clean)) or (
                m.group("kind") == "extension" and m.group("name") in names
            )
        line_inside = bool(stack)
        for ch in clean:
            if ch == "{":
                if pending:
                    stack.append(depth)
                    pending = False
                    line_inside = True
                depth += 1
            elif ch == "}":
                depth = max(0, depth - 1)
                while stack and depth <= stack[-1]:
                    stack.pop()
        if line_inside:
            inside.add(idx)
    return inside


def view_dependency_hits(rel: str, lines: list[str], errors: list[str]) -> list[int]:
    scope = view_or_modifier_lines(lines)
    return [
        idx for idx, raw in enumerate(lines, 1)
        if idx in scope and DEPENDENCY_ATTR_RE.search(strip_strings(code_part(raw)))
        and not has_valid_inline_allow(raw, "view-dependency", rel, idx, errors)
    ]


def check_view_dependencies(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = view_dependency_hits(rel, lines, errors)
    ratchet_compare("view-dependency", rel, len(hits), allow,
                    "No `@Dependency` in a View or ViewModifier: send an action to the reducer, or play haptics "
                    "with `.haptic(_:trigger:condition:)`.", errors, line_hint(hits))


def _private_var_decls(lines: list[str]) -> list[tuple[int, str, str, str]]:
    """(1-based line, name, code of the declaration line, code of the line above) for each `private var`."""
    cleaned = [strip_strings(code_part(raw)) for raw in lines]
    out = []
    for idx, clean in enumerate(cleaned):
        for m in PRIVATE_VAR_RE.finditer(clean):
            above = next((cleaned[j] for j in range(idx - 1, -1, -1) if cleaned[j].strip()), "")
            out.append((idx + 1, m.group("name"), clean, above))
    return out


def type_scopes(cleaned: list[str]) -> list[tuple[str, int, int]]:
    """(type name, first line, last line) for each type or extension body, 1-based, nested ones included."""
    scopes: list[tuple[str, int, int]] = []
    stack: list[tuple[str, int, int]] = []  # (name, start line, depth before its brace)
    depth = 0
    pending: str | None = None
    for idx, clean in enumerate(cleaned, 1):
        m = TYPE_OR_EXT_DECL_RE.search(clean)
        if m and m.group("kind") != "protocol":
            pending = m.group("name")
        for ch in clean:
            if ch == "{":
                if pending is not None:
                    stack.append((pending, idx, depth))
                    pending = None
                depth += 1
            elif ch == "}":
                depth = max(0, depth - 1)
                while stack and depth <= stack[-1][2]:
                    name, start, _ = stack.pop()
                    scopes.append((name, start, idx))
    return scopes


def unused_property_wrapper_hits(rel: str, lines: list[str], errors: list[str]) -> list[int]:
    cleaned = [strip_strings(code_part(raw)) for raw in lines]
    scopes = type_scopes(cleaned)
    hits = []
    for lineno, name, clean, above in _private_var_decls(lines):
        before = clean[: clean.find("private")]
        if not (PROPERTY_WRAPPER_RE.search(before) or (not before.strip() and PROPERTY_WRAPPER_RE.match(above.strip()) and not re.search(r"\b(?:var|let|func)\b", above))):
            continue
        # Its enclosing type, with every body this file gives that type (extensions too).
        owner = min((sc for sc in scopes if sc[1] <= lineno <= sc[2]), key=lambda sc: sc[2] - sc[1], default=None)
        region = [(sc[1], sc[2]) for sc in scopes if owner and sc[0] == owner[0]] or [(1, len(lines))]
        use = re.compile(r"(?<![\w$])[$_]?" + re.escape(name) + r"\b")
        # Raw code (comments dropped, strings kept): a use inside `"\\(name)"` counts.
        if any(use.search(code_part(lines[i - 1])) for a, b in region for i in range(a, b + 1) if i != lineno):
            continue
        if not has_valid_inline_allow(lines[lineno - 1], "unused-property-wrapper", rel, lineno, errors):
            hits.append(lineno)
    return hits


def check_unused_property_wrappers(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = unused_property_wrapper_hits(rel, lines, errors)
    ratchet_compare("unused-property-wrapper", rel, len(hits), allow,
                    "Delete the unread `@Environment`/`@State`/`@Dependency` (and similar) property: an unused "
                    "environment read still invalidates the view.", errors, line_hint(hits))


def write_only_private_var_hits(rel: str, lines: list[str], errors: list[str]) -> list[int]:
    cleaned = [strip_strings(code_part(raw)) for raw in lines]
    hits = []
    for lineno, name, clean, _ in _private_var_decls(lines):
        # Observers and computed properties do work on a write; attributes other than
        # `@ObservationIgnored` (`@Published`, wrappers) may too.
        if "{" in clean[clean.find(name):] or re.sub(r"@ObservationIgnored\b", "", clean[: clean.find("private")]).count("@"):
            continue
        use = re.compile(r"(?<![\w$])" + re.escape(name) + r"\b")
        writes = reads = 0
        for i, raw in enumerate(lines, 1):
            if i == lineno:
                continue
            c = code_part(raw)
            for m in use.finditer(c):
                if re.match(r"\s*=(?!=)", c[m.end():]):
                    writes += 1
                else:
                    reads += 1
        if writes and not reads and not has_valid_inline_allow(lines[lineno - 1], "write-only-private-var", rel, lineno, errors):
            hits.append(lineno)
    return hits


def check_write_only_private_vars(rel: str, lines: list[str], allow: dict[str, int], errors: list[str]) -> None:
    hits = write_only_private_var_hits(rel, lines, errors)
    ratchet_compare("write-only-private-var", rel, len(hits), allow,
                    "This `private var` is only ever assigned: delete it, or keep it with a `correct-allow` "
                    "saying what holding it keeps alive.", errors, line_hint(hits))


def run_view_state_self_tests() -> None:
    def errs(fn, lines, allow=None):
        out: list[str] = []
        fn("OpenCode/A.swift", lines, allow or {}, out)
        return out

    # view-dependency: Views and ViewModifiers (haptics included), not reducers or plain types.
    src = [
        "struct Chip: View {", "  @Dependency(\\.haptics) private var haptics", "  var body: some View { Text(\"\") }", "}",
        "struct Fade: ViewModifier {", "  @Dependency(\\.router) var router", "  func body(content: Content) -> some View { content }", "}",
        "extension Chip {", "  struct Inner { @Dependency(\\.clock) var clock }", "}",
        "@Reducer struct Feature {", "  @Dependency(\\.haptics) var haptics", "}",
        "enum Loader {", "  static func load() { @Dependency(\\.cache) var cache }", "}",
        "struct Model: Equatable { @Dependency(\\.uuid) var uuid }",
        "struct Row: View { // @Dependency(\\.x) in a comment", "  let s = \"@Dependency(\"", "  var body: some View { EmptyView() }", "}",
    ]
    out = errs(check_view_dependencies, src)
    assert len(out) == 1 and "3 found" in out[0] and "lines 2, 6, 10" in out[0], f"self-test failed: view-dependency {out}"
    assert not errs(check_view_dependencies, src, {"OpenCode/A.swift": 3}), "self-test failed: view-dependency ratchet"

    # unused-property-wrapper: unread wrappers fail; `$x`, `_x`, and a wrapper on the line above count.
    src = [
        "struct V: View {",
        "  @Environment(\\.colorScheme) private var colorScheme",
        "  @Environment(\\.displayScale) private var displayScale",
        "  @State private var text = \"\"",
        "  @FocusState private var focused: Bool",
        "  @ScaledMetric(relativeTo: .body)",
        "  private var size: CGFloat = 20",
        "  @Dependency(\\.haptics) private var haptics",
        "  @GestureState private var drag = CGSize.zero",
        "  private var plain = 1",
        "  var body: some View { TextField(\"\", text: $text).focused($focused).scaleEffect(displayScale).onAppear { _ = _drag } }",
        "}",
    ]
    out = errs(check_unused_property_wrappers, src)
    assert len(out) == 1 and "3 found" in out[0] and "lines 2, 7, 8" in out[0], f"self-test failed: unused-property-wrapper {out}"
    src = [
        "struct Chip: View {", "  @Environment(\\.accessibilityReduceMotion) private var reduceMotion",
        "  var body: some View { Text(\"\") }", "}",
        "struct Other: View {", "  @Environment(\\.accessibilityReduceMotion) private var reduceMotion",
        "  var body: some View { Text(\"\").animation(reduceMotion ? nil : .default) }", "}",
        "extension Other {", "  struct Nested {}", "}",
        "extension Chip {", "  func row() -> some View { Text(\"\") }", "}",
    ]
    out = errs(check_unused_property_wrappers, src)
    assert len(out) == 1 and "1 found" in out[0] and "lines 2)" in out[0], f"self-test failed: unused-property-wrapper scope {out}"
    src[-2] = "  func row() -> some View { Text(\"\\(reduceMotion)\") }"
    assert not errs(check_unused_property_wrappers, src), "self-test failed: unused-property-wrapper interpolation"
    src[-2] = "  func row() -> some View { Text(\"\").opacity(reduceMotion ? 1 : 0) }"
    assert not errs(check_unused_property_wrappers, src), "self-test failed: unused-property-wrapper extension use"

    # write-only-private-var: assigned and never read fails; compound writes, reads, observers and wrappers pass.
    src = [
        "final class Trace {",
        "  private var lastX: CGFloat?",
        "  @ObservationIgnored private var lastSeen = false",
        "  private var count = 0",
        "  private var shown = false",
        "  private var level = 0 { didSet { publish() } }",
        "  @Published private var value = 0",
        "  private var never = 0",
        "  func record(x: CGFloat) {",
        "    lastX = x; self.lastSeen = true; count += 1",
        "    shown = true; if shown == false { }",
        "    level = 2; value = 3",
        "  }",
        "}",
    ]
    out = errs(check_write_only_private_vars, src)
    assert len(out) == 1 and "2 found" in out[0] and "lines 2, 3" in out[0], f"self-test failed: write-only-private-var {out}"
    allowed = ["private var token: Any? // correct-allow: write-only-private-var -- holds the observer (expires 2099-01-01, approved by Kit)",
               "func f() { token = 1 }"]
    assert not errs(check_write_only_private_vars, allowed), "self-test failed: write-only-private-var allow"


def check_ratchet_entries_exist(ratchets: dict[str, dict[str, int]], seen: set[str], errors: list[str]) -> None:
    for rule, entries in ratchets.items():
        for rel in entries:
            # Folder rules (`OpenCode/Composer/`) name an area, not a file.
            if rel.endswith("/"):
                if not (ROOT / rel).is_dir():
                    errors.append(f"{ratchets_rel(rel)}:1: [{rule}] `{rel}` no longer exists: remove its `{rule}` line.")
            elif rel not in seen:
                errors.append(f"{ratchets_rel(rel)}:1: [{rule}] `{rel}` no longer exists: remove its `{rule}` line.")


def run_ratchet_self_tests() -> None:
    def errs(fn, rel, lines, allow=None):
        out: list[str] = []
        fn(rel, lines, allow or {}, out)
        return out

    A = "OpenCode/A.swift"
    # file-length: over the limit, at the limit, within a ceiling, over a ceiling, slack, and fully split.
    out: list[str] = []
    file_length_check(A, ["x"] * 1201, {}, out)
    assert len(out) == 1 and "[file-length]" in out[0], out
    out = []
    file_length_check(A, ["x"] * 1500, {A: 1500}, out)
    file_length_check("OpenCode/B.swift", ["x"] * 1200, {}, out)
    assert not out, out
    file_length_check(A, ["x"] * 1501, {A: 1500}, out)
    assert len(out) == 1, out
    out = []
    file_length_check(A, ["x"] * 1400, {A: 1500}, out)
    assert not out, out
    out = []
    file_length_check(A, ["x"] * 900, {A: 1500}, out)
    assert len(out) == 1 and "remove the" in out[0], out

    # slack and missing files for count rules
    out = errs(check_empty_catch, A, ["let x = 1"], {A: 2})
    assert len(out) == 1 and f"remove the `empty-catch {A}` line" in out[0], out
    out = errs(check_empty_catch, A, ["a {} catch {}"], {A: 2})
    assert len(out) == 1 and f"lower `{A}` to `1`" in out[0], out
    out = []
    check_ratchet_entries_exist({"empty-catch": {"OpenCode/Gone.swift": 1}}, {A}, out)
    assert len(out) == 1 and "no longer exists" in out[0], out

    # motion-violation: one ceiling per folder, summed across its files
    assert motion_area("OpenCode/Composer/Foo.swift") == "OpenCode/Composer/"
    assert motion_area("OpenCodeShare/ShareView.swift") == "OpenCodeShare/"
    assert ratchets_rel("OpenCode/Composer/") == "scripts/ratchets.d/OpenCode-Composer.txt"
    assert ratchets_rel("OpenCodeShare/") == "scripts/ratchets.d/OpenCodeShare.txt"
    sources = {
        "OpenCode/Session/A.swift": [".animation(.snappy, value: x)"],
        "OpenCode/Session/B.swift": [".spring(duration: 0.2, bounce: 0)", "let y = 1"],
        "OpenCode/Core/Motion/MotionRoles.swift": [".spring(duration: 0.2, bounce: 0)"],
    }
    out = []
    check_motion(sources, {}, out)
    assert len(out) == 1 and "2 found" in out[0] and "OpenCode/Session:1" in out[0], out
    assert not any("OpenCode/Core/Motion" in e for e in out), "the roles are exempt"
    out = []
    check_motion(sources, {"OpenCode/Session/": 2}, out)
    assert not out, out
    out = []
    check_motion({"OpenCode/Session/A.swift": ["let a = Motion.layout.animation"]}, {"OpenCode/Session/": 2}, out)
    assert len(out) == 1 and "remove the" in out[0], out
    out = []
    check_motion({"OpenCode/Session/A.swift": ["// motion-allow: raw-spring"]}, {}, out)
    assert len(out) == 1 and "[motion-allow]" in out[0], out
    out = []
    check_ratchet_entries_exist({"motion-violation": {"OpenCode/Gone/": 1}}, set(), out)
    assert len(out) == 1 and "no longer exists" in out[0], out

    # try-optional-write
    out = errs(check_try_optional_writes, A, [
        "try? data.write(to: url)", "try? await client.send(x)", "try? decode(x)",
        "// try? data.write(to: url)", 'let s = "try? x.write(to: u)"',
        "try? await post(", "  body)",
        "let v = try? decode(x) ?? other.send(y)",
        "try?", "  fm.removeItem(at: u)",
        "try? Data(contentsOf: u).write(to: v)",
        "try? JSONEncoder().encode(x)",
    ])
    assert len(out) == 1 and "5 found" in out[0] and "lines 1, 2, 6, 9, 11" in out[0], out
    out = errs(check_try_optional_writes, A, ["try? data.write(to: url)"], {A: 1})
    assert not out, out
    out = errs(check_try_optional_writes, A, [
        "try? data.write(to: url) // correct-allow: try-optional-write -- best effort cache (expires 2099-01-01, approved by Kit)"])
    assert not out, out
    out = errs(check_try_optional_writes, A, ["try? data.write(to: url) // correct-allow: try-optional-write -- nope"])
    assert any("Malformed" in e for e in out), out

    # empty-catch
    out = errs(check_empty_catch, A, ["do { try x() } catch {}", "} catch {", "  log()", "}", "} catch let e {", "}",
                                       "} catch { }"])
    assert len(out) == 1 and "3 found" in out[0], out
    assert not errs(check_empty_catch, A, ['let s = "catch {}"'])

    # view-singleton
    view = ["struct FooView: View {", "  @Dependency(\\.router) var router", "  @Dependency(\\.haptics) var haptics",
            "  var body: some View {", "    Text(Thing.shared.name)", "    Text(UIApplication.shared.name)",
            "    Text(Metrics.shared(for: x).name)", "    Text(NotificationCenter.default.name)", "  }", "}",
            "enum Model {", "  static let x = Thing.shared", "}"]
    out = errs(check_view_singletons, A, view)
    assert len(out) == 1 and "2 found" in out[0] and "lines 2, 5" in out[0], out
    assert not errs(check_view_singletons, A, view, {A: 2})
    # a function that only takes a @ViewBuilder parameter is not a View scope
    plain = ["final class Presenter {", "  func present(", "    id: String,", "    @ViewBuilder content: (State) -> some View",
             "  ) {", "    let w = Zoom.shared.window(id)", "  }", "}"]
    assert not errs(check_view_singletons, A, plain)
    plain = ["func present(@ViewBuilder content: () -> some View) {", "  let w = Zoom.shared.window", "}"]
    assert not errs(check_view_singletons, A, plain)
    # a protocol extension named ...View that doesn't conform to View is not a View scope
    plain = ["protocol ZoomSourceView: UIView {}", "extension ZoomSourceView {", "  func hide() { Zoom.shared.hide() }", "}"]
    assert not errs(check_view_singletons, A, plain)
    # but a real helper returning some View still counts
    helper = ["extension Foo {", "  func row() -> some View {", "    Text(Thing.shared.name)", "  }", "}"]
    assert len(errs(check_view_singletons, A, helper)) == 1


def record_ratchets() -> int:
    """Rewrite scripts/ratchets.d/ from today's tree, lowering ceilings and dropping graduated lines.

    An existing ceiling never goes up (a file over it still fails the check); a file newly over the
    limit gets a line, which review should question."""
    current = load_ratchets()
    out: dict[str, dict[str, int]] = {rule: {} for rule in RATCHET_RULES}
    for d in TARGET_DIRS + ("OpenCodeTests", "OpenCodeUITests"):
        base = ROOT / d
        for path in sorted(base.rglob("*.swift")) if base.exists() else []:
            rel = path.relative_to(ROOT).as_posix()
            lines = path.read_text(encoding="utf-8").splitlines()
            if len(lines) > MAX_FILE_LINES:
                out["file-length"][rel] = len(lines)
            if d not in TARGET_DIRS:
                continue
            if rel.startswith(motion_static_check.MOTION_SCANNED_PREFIXES):
                motion = len(motion_static_check.motion_findings(rel, lines))
                if motion:
                    area = motion_area(rel)
                    out["motion-violation"][area] = out["motion-violation"].get(area, 0) + motion
            for rule, hits in (
                ("try-optional-write", try_optional_write_hits(rel, lines, [])),
                ("empty-catch", empty_catch_hits(lines)),
                ("view-singleton", view_singleton_hits(lines) if rel.startswith("OpenCode/") else []),
                ("view-dependency", view_dependency_hits(rel, lines, []) if rel.startswith("OpenCode/") else []),
                ("unused-property-wrapper", unused_property_wrapper_hits(rel, lines, []) if rel.startswith("OpenCode/") else []),
                ("write-only-private-var", write_only_private_var_hits(rel, lines, []) if rel.startswith("OpenCode/") else []),
            ):
                if hits:
                    out[rule][rel] = len(hits)
    for rule, entries in out.items():
        for rel, n in entries.items():
            entries[rel] = min(n, current[rule].get(rel, n))
    write_ratchets(out)
    print({k: (len(v), sum(v.values())) for k, v in out.items()})
    return 0


def check_drawer_footer_hits(swift_sources: dict[str, list[str]], errors: list[str]) -> None:
    """Guard the two invariants that prevent drawer session rows from stealing
    New Session / Call / Settings taps:
    1. `drawerControlsRaisedTargets` stays inside (before) `.ignoresSafeArea()`
       in `drawerContent`, so `DrawerNavigation`'s `NavigationStack` never
       shifts the raised targets upward by the bottom safe area.
    2. `DrawerListController` instantiates `DrawerListCollectionView` and sets
       `footerBand` so rows scrolled behind the footer never receive touches.
    """
    drawer_rel = "OpenCode/Drawer/HomeView+Drawer.swift"
    if drawer_rel in swift_sources:
        lines = swift_sources[drawer_rel]
        in_drawer_content = False
        brace_depth = 0
        saw_ignores_before_overlay = False
        saw_ignores_after_overlay = False
        overlay_line: int | None = None
        for idx, raw in enumerate(lines, 1):
            code = code_part(raw)
            if not in_drawer_content:
                if "func drawerContent(" in code:
                    in_drawer_content = True
                    brace_depth = code.count("{") - code.count("}")
                continue
            stripped = code.strip()
            if brace_depth == 1 and stripped.startswith(".ignoresSafeArea("):
                if overlay_line is None:
                    saw_ignores_before_overlay = True
                else:
                    saw_ignores_after_overlay = True
            if "drawerControlsRaisedTargets(" in stripped:
                overlay_line = idx
            brace_depth += code.count("{") - code.count("}")
            if brace_depth <= 0:
                break
        if overlay_line is not None and (saw_ignores_before_overlay or not saw_ignores_after_overlay):
            errors.append(
                f"{drawer_rel}:{overlay_line}: [drawer-footer-hits] `drawerControlsRaisedTargets` sits "
                f"outside `.ignoresSafeArea()`; `DrawerNavigation`'s bottom safe area lifts it above "
                f"New Session and Settings so rows beneath take their taps. Keep the overlay inside `.ignoresSafeArea()`."
            )

    list_rel = "OpenCode/Drawer/DrawerListController.swift"
    if list_rel in swift_sources:
        joined = "\n".join(code_part(l) for l in swift_sources[list_rel])
        if "DrawerListCollectionView(" not in joined or "footerBand" not in joined:
            errors.append(
                f"{list_rel}:1: [drawer-footer-hits] `DrawerListController` must use "
                f"`DrawerListCollectionView` with `footerBand` so rows scrolled beneath New Session, "
                f"Call and Settings can never take touches."
            )


def run_drawer_footer_self_tests() -> None:
    errs: list[str] = []
    check_drawer_footer_hits({
        "OpenCode/Drawer/HomeView+Drawer.swift": [
            "  private func drawerContent() -> some View {",
            "    Group { sessionList }",
            "    .ignoresSafeArea()",
            "    .overlay(alignment: .bottom) {",
            "      drawerControlsRaisedTargets(insets: insets, footerBottom: footerBottom)",
            "    }",
            "  }",
        ],
        "OpenCode/Drawer/DrawerListController.swift": [
            "let collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)",
        ],
    }, errs)
    assert len(errs) == 2 and all("[drawer-footer-hits]" in e for e in errs), (
        f"self-test failed: broken drawer footer hits passed: {errs}"
    )

    errs = []
    check_drawer_footer_hits({
        "OpenCode/Drawer/HomeView+Drawer.swift": [
            "  private func drawerContent() -> some View {",
            "    Group { sessionList }",
            "    .overlay(alignment: .bottom) {",
            "      drawerControlsRaisedTargets(insets: insets, footerBottom: footerBottom)",
            "    }",
            "    .ignoresSafeArea()",
            "  }",
        ],
        "OpenCode/Drawer/DrawerListController.swift": [
            "let collectionView = DrawerListCollectionView(frame: view.bounds, collectionViewLayout: layout)",
            "(collectionView as? DrawerListCollectionView)?.footerBand = footerBand",
        ],
    }, errs)
    assert not errs, f"self-test failed: valid drawer footer hits rejected: {errs}"


def run_neighbour_self_tests() -> None:
    for lint in (lab_switch_check, doc_path_check, restructure, motion_static_check):
        lint.run_self_tests()
    glass = unittest.TestLoader().loadTestsFromName("test_glass_check")
    result = unittest.TextTestRunner(stream=open("/dev/null", "w"), verbosity=0).run(glass)
    assert result.wasSuccessful(), f"self-test failed: test_glass_check {result.failures + result.errors}"
    expect = unittest.TestLoader().loadTestsFromName("test_expect_check")
    result = unittest.TextTestRunner(stream=open("/dev/null", "w"), verbosity=0).run(expect)
    assert result.wasSuccessful(), f"self-test failed: test_expect_check {result.failures + result.errors}"
    driver = subprocess.run([sys.executable, str(ROOT / "scripts" / "merge-driver.py"), "self-test"],
                            capture_output=True, text=True)
    assert driver.returncode == 0, f"self-test failed: merge-driver.py\n{driver.stdout}{driver.stderr}"
    quarantine = subprocess.run([sys.executable, str(ROOT / "scripts" / "quarantine.py"), "--check"],
                                capture_output=True, text=True)
    assert quarantine.returncode == 0, f"TestPlans/quarantine.json:\n{quarantine.stdout}{quarantine.stderr}"
    if "warning:" in quarantine.stderr:
        print(quarantine.stderr.strip(), file=sys.stderr)


def main() -> int:
    if "--record-ratchets" in sys.argv:
        return record_ratchets()
    run_self_tests()
    run_registries_self_tests()
    run_tap_target_self_tests()
    run_hot_effect_self_tests()

    run_perf_cache_self_tests()
    run_ratchet_self_tests()
    run_unused_code_self_tests()
    run_view_state_self_tests()
    run_drawer_footer_self_tests()
    run_neighbour_self_tests()
    errors: list[str] = []
    for lint in (lab_switch_check, doc_path_check, restructure):
        lint.check(errors)
    expect_check.check(errors)
    if (ROOT / "docs/code-health/passes").exists():
        errors.append(
            "docs/code-health/passes:1: [code-health] Pass records live on the code-health branch, not main: "
            "`bun scripts/code-health.ts import <this branch>`, then delete the folder (docs/code-health.md)."
        )
    ratchets = load_ratchets()
    seen: set[str] = set()
    files = swift_files()
    swift_sources: dict[str, list[str]] = {}
    for path in files:
        rel = path.relative_to(ROOT).as_posix()
        lines = path.read_text(encoding="utf-8").splitlines()
        swift_sources[rel] = lines
        check_view_side_effects(rel, lines, errors)
        check_error_copy(rel, lines, errors)
        check_shared_singletons(rel, lines, errors)
        check_haptics(rel, lines, errors)
        check_hot_effects(rel, lines, errors)
        check_tap_targets(rel, lines, errors)
        check_liquid_glass(rel, lines, errors)
        check_perf_caches(rel, lines, errors)
        seen.add(rel)
        file_length_check(rel, lines, ratchets["file-length"], errors)
        check_try_optional_writes(rel, lines, ratchets["try-optional-write"], errors)
        check_empty_catch(rel, lines, ratchets["empty-catch"], errors)
        if rel.startswith("OpenCode/"):
            check_view_singletons(rel, lines, ratchets["view-singleton"], errors)
            check_view_dependencies(rel, lines, ratchets["view-dependency"], errors)
            check_unused_property_wrappers(rel, lines, ratchets["unused-property-wrapper"], errors)
            check_write_only_private_vars(rel, lines, ratchets["write-only-private-var"], errors)
    line_counts = {rel: len(lines) for rel, lines in swift_sources.items()}
    for d in ("OpenCodeTests", "OpenCodeUITests"):
        for path in sorted((ROOT / d).rglob("*.swift")):
            rel = path.relative_to(ROOT).as_posix()
            seen.add(rel)
            lines = path.read_text(encoding="utf-8").splitlines()
            line_counts[rel] = len(lines)
            file_length_check(rel, lines, ratchets["file-length"], errors)
    check_ratchet_entries_exist(ratchets, seen, errors)
    metal_sources = {
        path.relative_to(ROOT).as_posix(): path.read_text(encoding="utf-8").splitlines()
        for path in metal_files()
    }
    check_drawer_footer_hits(swift_sources, errors)
    check_unused_tunables_and_flags(swift_sources, errors)
    check_unused_shaders(swift_sources, metal_sources, errors)
    motion_static_check.check(swift_sources, errors)
    check_motion(swift_sources, ratchets["motion-violation"], errors)
    for path in sorted((ROOT / "OpenCodeUITests").glob("*.swift")):
        rel = path.relative_to(ROOT).as_posix()
        check_tap_targets(rel, path.read_text(encoding="utf-8").splitlines(), errors)
    check_registries(errors)

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1
    print(f"correct-check: {len(files)} Swift files passed (self-tests ok)")
    slack = sum(1 for rel, n in ratchets["file-length"].items() if line_counts.get(rel, n) < n)
    if slack:
        print(f"correct-check: {slack} file-length ceilings have slack; `--record-ratchets` lowers them")
    return 0


if __name__ == "__main__":
    sys.exit(main())
