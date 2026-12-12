#!/usr/bin/env python3
"""Static motion & rendering checks enforced by `scripts/correct-check.py`.

Catches four classes of animation and performance bugs before simulator runs:
  1. `unpaused-timeline`: `TimelineView(.animation...)` without a `paused:` gate.
  2. `hosted-cell-scene-phase`: `@Environment(\\.scenePhase)` inside transcript cell
     views hosted via `UIHostingConfiguration` (where `scenePhase` does not track
     covering screens or scene transitions; use `transcriptTimelineGate`).
  3. `unmarked-row-resize`: SwiftUI transcript row views that mutate sizing `@State`
     from async `.task` / `onLoad` callbacks without marking the row revised
     (`AgentImageRowAnchor` / `contentRevised` / `agentImageRowGrowth`), which snaps
     rows in one frame while browsing or resting above the anchor.
  4. `blur-over-uikit-host`: `.blur(radius:)`, `.layerEffect`, `.motionBlurReveal`,
     or `MorphReveal` wrapping a view that hosts a content `UIViewRepresentable` /
     `UIViewControllerRepresentable` (`docs/architecture.md` §4).

It also owns the motion-language rules (`docs/motion.md` §3), mirrored in
`scripts/motion-check.ts` and ratcheted per folder by `correct-check.py`:
  `bare-system-curve`, `raw-spring`, `rogue-tunable-spring`, `literal-timing`,
  `sleep-visual-timer`, `retyped-reduce-motion`, `linear-on-spatial`, `ad-hoc-press`.
Everything under `OpenCode/Core/Motion/` is exempt: that is where the roles live.

Inline exception syntax (matches `correct-check.py`):
  // correct-allow: <rule> -- <reason> (expires YYYY-MM-DD, approved by <Name>)

Motion rules take a lighter escape hatch, on the offending line or within two lines
of it, with a reason:
  // motion-allow: <rule> -- <reason>
"""
from __future__ import annotations

import datetime as dt
import re

ALLOW_RE = re.compile(
    r"//\s*correct-allow:\s*(?P<rule>[a-z0-9-]+)\s*(?:--|—|-)\s*(?P<reason>\S.*?)\s*"
    r"\(\s*expires\s+(?P<expires>\d{4}-\d{2}-\d{2})\s*,\s*approved by\s+(?P<approver>[A-Za-z][A-Za-z0-9 _.-]*)\s*\)"
)

# Transient timelines that mount only while an active animation or streaming chunk runs.
UNPAUSED_TIMELINE_ALLOWLIST: set[tuple[str, str]] = {
    ("OpenCode/Transcript/TranscriptBandMotion.swift", "BandClock"),
    ("OpenCode/Transcript/ArrivingText.swift", "StreamSweepOverlay"),
}

# Pre-existing blur wrappers over hosted UIKit views:
# - `OnePickerSurface.swift`: owned by the in-flight One Picker workstream (`t785`).
# - `OnboardingPlaygroundView.swift`: sandboxed camera preview blur during pairing study.
BLUR_OVER_UIKIT_ALLOWLIST: set[tuple[str, str]] = {
    ("OpenCode/Composer/ModelPicker/OnePickerSurface.swift", "OnePickerPanelContent"),
    ("OpenCode/Settings/Onboarding/OnboardingPlaygroundView.swift", "OnboardingCameraPreview"),
}

PROBE_REPRESENTABLE_RE = re.compile(
    r"(?:Probe|Marker|Anchor|Blur|Backdrop|Effect|Exclusion|Touch|WindowSpace)",
    re.IGNORECASE,
)
UIKIT_REP_DECL_RE = re.compile(
    r"\bstruct\s+(?P<name>[A-Za-z_]\w*)\s*:[^{]*\bUIView(?:Controller)?Representable\b"
)
VIEW_STRUCT_DECL_RE = re.compile(
    r"\bstruct\s+(?P<name>[A-Za-z_]\w*)\s*:[^{]*\bView\b"
)
TIMELINE_ANIMATION_RE = re.compile(r"\bTimelineView\s*\(\s*\.animation\b")
SCENE_PHASE_ENV_RE = re.compile(r"@Environment\s*\(\s*\\\.scenePhase\s*\)")

ROW_VIEW_DIRS = ("OpenCode/Transcript/", "OpenCode/Media/Mermaid/", "OpenCode/Media/AgentFiles/")
REVISION_HOOK_RE = re.compile(
    r"\b(?:AgentImageRowAnchor|contentRevised|imageContentRevised|agentImageRowGrowth|rowGrowth)\b"
)
HEIGHT_SIZING_RE = re.compile(
    r"(?:\bLayout\b|\.frame\s*\([^)]*\b(?:height|minHeight|maxHeight)\s*:|\bplaceholderHeight\b)"
)
ASYNC_LOAD_RE = re.compile(r"(?:\.task(?:\s*\(|\s*\{)|\bonLoad\s*:)")
STATE_VAR_RE = re.compile(r"@State\s+private\s+var\s+([A-Za-z_]\w*)")
NON_SIZING_STATE_NAMES = {
    "settled",
    "isMoving",
    "hasInitialized",
    "finished",
    "visible",
    "copied",
    "isSelecting",
    "isVisible",
    "idleRevision",
}

BLUR_OR_LAYER_EFFECT_RE = re.compile(
    r"\.(?:blur\s*\(\s*radius:|layerEffect\s*\(|motionBlurReveal\s*\()"
)
MORPH_REVEAL_BLOCK_RE = re.compile(r"\bMorphReveal\s*\([^)]*\)\s*\{(?P<body>[^}]{1,800})\}", re.DOTALL)

# ---- Motion language (docs/motion.md §3, mirrored in scripts/motion-check.ts) ----
#
# Every animation names a role (`Motion.<role>`) instead of a curve, a spring, a literal or a
# wall-clock timer. `OpenCode/Core/Motion/` owns the roles, so the whole folder is exempt.
MOTION_EXEMPT_PREFIX = "OpenCode/Core/Motion/"
MOTION_SCANNED_PREFIXES = ("OpenCode/", "OpenCodeShare/")

MOTION_RULES = (
    "bare-system-curve",
    "raw-spring",
    "rogue-tunable-spring",
    "literal-timing",
    "sleep-visual-timer",
    "retyped-reduce-motion",
    "linear-on-spatial",
    "ad-hoc-press",
)
# One finding per line: the first rule in this order that matches wins.
MOTION_RULE_ORDER = (
    "ad-hoc-press",
    "rogue-tunable-spring",
    "retyped-reduce-motion",
    "raw-spring",
    "bare-system-curve",
    "linear-on-spatial",
    "sleep-visual-timer",
    "literal-timing",
)

MOTION_ALLOW_RE = re.compile(
    r"//\s*motion-allow:\s*(?P<rule>[a-z0-9-]+)\s*(?:--|—)\s*(?P<reason>\S.*)"
)

# The six signature moments (PLAN §2.9): the only places allowed to declare their own spring.
SIGNATURE_SPRING_ALLOWLIST: frozenset[str] = frozenset({
    "OpenCode/Transcript/TranscriptTunables.swift",
    "OpenCode/Composer/ComposerSendTransition.swift",
    "OpenCode/Composer/PlusMenu/PhotoFlight.swift",
    "OpenCode/Voice/FloatingCallStages.swift",
    "OpenCode/Drawer/CatchUpFinish.swift",
    "OpenCode/Transcript/TranscriptTextReveal.swift",
    "OpenCode/Transcript/AgentMessageReveal.swift",
    "OpenCode/Settings/Onboarding/WelcomeStory.swift",
    "OpenCode/Settings/Onboarding/SignalField.swift",
})

# Files whose motion is a measured mirror of a system curve or a render-server loop.
MOTION_FILE_ALLOWLIST: dict[str, tuple[tuple[str, ...], str]] = {
    "OpenCode/Transcript/TranscriptKeyboardMotion.swift": (
        ("raw-spring", "bare-system-curve", "linear-on-spatial", "literal-timing"),
        "Mirrors UIKit's private keyboard CASpringAnimation / CABasicAnimation curves.",
    ),
    "OpenCode/Transcript/AgentMessageReveal.swift": (
        ("literal-timing",),
        "Two-half-life phosphor decay envelope (peak rise and duration are Tunables).",
    ),
    "OpenCode/Voice/DotScopeView.swift": (
        ("literal-timing", "linear-on-spatial"),
        "240 Hz fixed-step audio-reactive LED simulation and MTKView loop.",
    ),
    "OpenCode/Drawer/DrawerListServerFlowCells.swift": (
        ("literal-timing", "linear-on-spatial"),
        "RenderServerLoop ghost sweep; a linear repeat is the loop itself.",
    ),
    "OpenCode/Drawer/DrawerListCellParts.swift": (
        ("literal-timing", "linear-on-spatial"),
        "RenderServerLoop spinner; a linear repeat is the loop itself.",
    ),
    "OpenCode/Drawer/CatchUpStage.swift": (
        ("literal-timing", "linear-on-spatial"),
        "Single-frame CATransaction probe (`1/60 s`) that measures when held frames land.",
    ),
    "OpenCode/Tuning/Tunable.swift": (
        ("raw-spring",),
        "The one place a `TunableSpring` becomes a SwiftUI `Spring`/`Animation`.",
    ),
}

# UI folders where a wall-clock timer can only be timed visual state.
MOTION_UI_PREFIXES = (
    "OpenCode/Session/",
    "OpenCode/Composer/",
    "OpenCode/Drawer/",
    "OpenCode/Transcript/",
    "OpenCode/Media/",
    "OpenCode/Browser/",
    "OpenCode/Settings/",
    "OpenCode/Voice/",
    "OpenCode/Tuning/",
    "OpenCode/App/",
    "OpenCodeShare/",
)

BARE_SYSTEM_CURVE_RE = re.compile(
    r"\.animation\s*\(\s*\.(?:smooth|snappy|bouncy|default|interactiveSpring)\b"
    r"|\.(?:smooth|snappy|bouncy|interactiveSpring)\s*\(\s*duration\s*:"
    r"|(?:Animation\.|(?<![\w])\.)(?:easeIn|easeInOut|easeOut)\s*\("
    r"|withAnimation\s*\{"
    r"|withAnimation\s*\(\s*(?:nil|completionCriteria)\b"
)
RAW_SPRING_RE = re.compile(
    r"(?<!self)(?<!Self)\.spring\s*\("
    r"|\bSpring\s*\(\s*(?:duration|response|mass|stiffness|damping|bounce|spring|settlingDuration"
    r"|epsilon|initialVelocity)\s*:"
    r"|\.interpolatingSpring\s*\("
    r"|UIView\.animate\s*\(\s*springDuration\s*:"
    r"|usingSpringWithDamping\s*:"
    r"|UISpringTimingParameters\s*\("
    r"|CASpringAnimation\s*\("
    r"|UIViewPropertyAnimator\s*\([^)]*\bdampingRatio\s*:"
    r"|SpringSolver\s*\(\s*(?:duration|omega)\s*:"
)
ROGUE_TUNABLE_SPRING_RE = re.compile(r"=\s*TunableSpring\s*\(")
LITERAL_TIMING_RE = re.compile(
    r"\.(?:spring|smooth|snappy|easeInOut|easeOut|easeIn|linear)\s*\(\s*duration\s*:\s*\d"
    r"|\.\s*delay\s*\(\s*\d"
    r"|UIView\.animate\s*\(\s*(?:withDuration|springDuration)\s*:\s*\d"
    r"|UIViewPropertyAnimator\s*\(\s*duration\s*:\s*\d"
    r"|\.duration\s*=\s*\d"
)
# `.speed(2)` on a symbol effect is not animation timing; only speed on an animation counts.
SPEED_LITERAL_RE = re.compile(r"\.speed\s*(?:\(\s*\d|=\s*\d)")
LINEAR_ON_SPATIAL_RE = re.compile(
    r"\.linear\s*\("
    r"|\.animation\s*\(\s*\.linear\b"
    r"|\.curveLinear\b"
    r"|kCAMediaTimingFunctionLinear\b"
    r"|CAMediaTimingFunction\s*\(\s*name\s*:\s*\.linear\b"
)
AD_HOC_PRESS_RE = re.compile(r"\.scaleEffect\s*\([^)]*\?\s*0\.9\d*\s*:\s*1(?:\.0)?\s*\)")
SLEEP_VISUAL_TIMER_RE = re.compile(r"\bTask\.sleep\s*\(|\bDispatchQueue\.main\.asyncAfter\s*\(")
# `sleep-unmount` already reports the 200–1200 ms `Task.sleep` in view-shaped files.
SLEEP_UNMOUNT_FILE_RE = re.compile(r"(?:View|Overlay|Morph|Menu|Panel)\.swift$")
SLEEP_UNMOUNT_RE = re.compile(
    r"Task\.sleep\s*\(\s*for:\s*\.milliseconds\s*\(\s*(?:[2-9]\d\d|1_?[01]\d\d|1_?200)\s*\)"
)
VISUAL_STATE_RE = re.compile(
    r"\bwithAnimation\b|\.opacity\b|isMounted|PresenceGate|\.transition\s*\(|\.animation\s*\("
    r"|\bisVisible\b|\bisShowing\b|\bisPresented\b|\bisExpanded\b|\bisCollapsed\b|\bisOpen\b|\bunmount"
    r"|\.removeFromSuperview\b"
)
# The flag is the ternary's condition (`reducedMotion || !animates ? …`), not a `Bool?` default.
REDUCE_MOTION_TERNARY_RE = re.compile(
    r"\b(?:reduceMotion|reducedMotion|isReduceMotionEnabled)\b[^?:;\n]{0,60}\?\s"
)
AD_HOC_REDUCED_RE = re.compile(
    r"\.(?:easeIn|easeInOut|easeOut)\s*\("
    r"|\bnil\b"
    r"|UIView\.animate\s*\("
    r"|withAnimation\s*\(\s*\w+\s*\?"
)
# A bare `nil` only matters where an animation is being chosen.
ANIMATION_CONTEXT_RE = re.compile(
    r"withAnimation\s*\(|\.animation\s*\(|\bAnimation\b|\banimation\b|\.transition\s*\("
    r"|insertion\s*:|removal\s*:|transaction\.animation|[Ff]ade"
)
TERNARY_CONTINUATION_RE = re.compile(r"(?:[?:,(\[]|\|\||&&|\+|=|-|\*|/)$")
PRESS_STYLE_RE = re.compile(r"\.openCodePressStyle\s*\(")
INTERACTIVE_GLASS_RE = re.compile(r"\.openCodeGlass\w*\s*\([^)]*\binteractive\s*:\s*true")


def _line_motion_allow(lines: list[str], idx: int, rule: str) -> bool:
    """`// motion-allow: <rule> -- <reason>` on the line or within two lines of it."""
    for j in range(max(0, idx - 2), min(len(lines), idx + 3)):
        if rule not in lines[j] or "motion-allow:" not in lines[j]:
            continue
        m = MOTION_ALLOW_RE.search(lines[j])
        if m and m.group("rule") == rule and len(m.group("reason").strip()) >= 4:
            return True
    return False


def _file_motion_allow(rel: str, rule: str) -> bool:
    entry = MOTION_FILE_ALLOWLIST.get(rel)
    return bool(entry and rule in entry[0])


def motion_allow_errors(rel: str, lines: list[str]) -> list[str]:
    """A `motion-allow` comment without a reason is a silent disable; refuse it."""
    errors: list[str] = []
    for idx, raw in enumerate(lines, 1):
        if "motion-allow:" not in raw:
            continue
        m = MOTION_ALLOW_RE.search(raw)
        if not m or len(m.group("reason").strip()) < 4:
            errors.append(
                f"{rel}:{idx}: [motion-allow] Malformed exception; use "
                f"`// motion-allow: <rule> -- <reason>` with a real reason."
            )
    return errors


def _ternary_tail(text: str, start: int) -> str:
    """The branch text after a `?`, cut at the end of its statement (at most three lines)."""
    out: list[str] = []
    for line in text[start:].split("\n")[:3]:
        out.append(line)
        if not TERNARY_CONTINUATION_RE.search(line.rstrip()):
            break
    return "\n".join(out)


def _reduced_motion_ternary_lines(code: list[str]) -> set[int]:
    """1-based lines whose ternary condition is the Reduce Motion flag.

    The flag and its `?` sit on one line; the ad-hoc branch may follow over the next
    couple of lines, so the whole file is searched to attribute each ternary to one line.
    """
    text = "\n".join(code)
    lines: set[int] = set()
    for m in REDUCE_MOTION_TERNARY_RE.finditer(text):
        q = m.start() + m.group().rindex("?")
        tail = _ternary_tail(text, q + 1)
        if not AD_HOC_REDUCED_RE.search(tail):
            continue
        condition = text[text.rfind("\n", 0, q) + 1 : q]
        if re.search(r"\bnil\b", tail) and not ANIMATION_CONTEXT_RE.search(condition + " " + tail):
            continue
        lines.add(text.count("\n", 0, q) + 1)
    return lines


def motion_findings(rel: str, lines: list[str]) -> list[tuple[int, str]]:
    """Return `(line, rule)` for each motion-language violation in one file."""
    if not rel.startswith(MOTION_SCANNED_PREFIXES) or rel.startswith(MOTION_EXEMPT_PREFIX):
        return []
    code = [_strip_strings(_code_part(line)) for line in lines]
    in_ui_folder = rel.startswith(MOTION_UI_PREFIXES)
    reduced_ternary_lines = _reduced_motion_ternary_lines(code)
    findings: list[tuple[int, str]] = []
    for i, text in enumerate(code):
        if not text.strip():
            continue
        matched: set[str] = set()

        if AD_HOC_PRESS_RE.search(text) or (
            PRESS_STYLE_RE.search(text)
            and any(INTERACTIVE_GLASS_RE.search(code[j]) for j in range(max(0, i - 8), min(len(code), i + 9)))
        ):
            matched.add("ad-hoc-press")
        if ROGUE_TUNABLE_SPRING_RE.search(text) and rel not in SIGNATURE_SPRING_ALLOWLIST:
            matched.add("rogue-tunable-spring")

        # Ternaries that build an ad-hoc fade or a `nil` pop on the Reduce Motion flag.
        if i + 1 in reduced_ternary_lines:
            matched.add("retyped-reduce-motion")

        if RAW_SPRING_RE.search(text):
            matched.add("raw-spring")
        if BARE_SYSTEM_CURVE_RE.search(text):
            matched.add("bare-system-curve")

        # Core Animation's implicit curve is linear, which reads wrong on anything spatial.
        if LINEAR_ON_SPATIAL_RE.search(text):
            matched.add("linear-on-spatial")
        elif "CABasicAnimation(" in text and not any(
            "timingFunction" in code[j] for j in range(i, min(len(code), i + 15))
        ):
            matched.add("linear-on-spatial")

        if (
            in_ui_folder
            and SLEEP_VISUAL_TIMER_RE.search(text)
            and not (SLEEP_UNMOUNT_FILE_RE.search(rel) and SLEEP_UNMOUNT_RE.search(text))
        ):
            window = code[max(0, i - 12) : min(len(code), i + 13)]
            if any(VISUAL_STATE_RE.search(line) for line in window):
                matched.add("sleep-visual-timer")

        if LITERAL_TIMING_RE.search(text) or (
            SPEED_LITERAL_RE.search(text) and re.search(r"[Aa]nimation", text)
        ):
            if not re.search(r"\bTunable(?:Spring|<[^>]+>)\s*\(", text):
                matched.add("literal-timing")

        for rule in MOTION_RULE_ORDER:
            if rule in matched and not _line_motion_allow(lines, i, rule) and not _file_motion_allow(rel, rule):
                findings.append((i + 1, rule))
                break
    return findings


def _code_part(line: str) -> str:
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


def _strip_strings(code: str) -> str:
    out: list[str] = []
    in_str = False
    escaped = False
    for ch in code:
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
                out.append('"')
            continue
        if ch == '"':
            in_str = True
            out.append('"')
            continue
        out.append(ch)
    return "".join(out)


def _has_valid_allow(raw: str, rule: str, rel: str, lineno: int, errors: list[str]) -> bool:
    if "correct-allow:" not in raw:
        return False
    m = ALLOW_RE.search(raw)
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
        errors.append(f"{rel}:{lineno}: [correct-allow] Exception for `{rule}` expired on {m.group('expires')}.")
        return True
    return True


def _extract_view_structs(cleaned_text: str) -> list[tuple[str, int, str]]:
    """Return `(struct_name, 1_based_line, body_text)` for each `struct X: View`."""
    results: list[tuple[str, int, str]] = []
    for m in VIEW_STRUCT_DECL_RE.finditer(cleaned_text):
        name = m.group("name")
        brace_pos = cleaned_text.find("{", m.start())
        if brace_pos == -1:
            continue
        depth = 0
        end_pos = brace_pos
        for idx in range(brace_pos, len(cleaned_text)):
            ch = cleaned_text[idx]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    end_pos = idx
                    break
        lineno = cleaned_text[: m.start()].count("\n") + 1
        results.append((name, lineno, cleaned_text[brace_pos : end_pos + 1]))
    return results


def check_unpaused_timelines_and_cell_scene_phase(
    rel: str,
    lines: list[str],
    errors: list[str],
) -> None:
    if not rel.startswith("OpenCode/"):
        return
    cleaned_lines = [_strip_strings(_code_part(l)) for l in lines]
    current_type = ""
    for idx, (raw, clean) in enumerate(zip(lines, cleaned_lines), 1):
        tm = re.search(r"\b(?:struct|class|enum|extension)\s+([A-Za-z_]\w*)", clean)
        if tm:
            current_type = tm.group(1)

        if TIMELINE_ANIMATION_RE.search(clean):
            # Look across up to 3 lines for multi-line `TimelineView(.animation(..., paused: ...))` calls.
            call_window = " ".join(cleaned_lines[idx - 1 : min(len(cleaned_lines), idx + 2)])
            if "paused:" not in call_window and (rel, current_type) not in UNPAUSED_TIMELINE_ALLOWLIST:
                if not _has_valid_allow(raw, "unpaused-timeline", rel, idx, errors):
                    errors.append(
                        f"{rel}:{idx}: [unpaused-timeline] `TimelineView(.animation...)` without `paused:` "
                        f"in `{current_type or rel}` ticks continuously even when idle, covered, or backgrounded. "
                        f"Pass `paused:` (and `minimumInterval:` where appropriate)."
                    )

        if rel.startswith("OpenCode/Transcript/") and SCENE_PHASE_ENV_RE.search(clean):
            if not _has_valid_allow(raw, "hosted-cell-scene-phase", rel, idx, errors):
                errors.append(
                    f"{rel}:{idx}: [hosted-cell-scene-phase] `@Environment(\\.scenePhase)` inside `{rel}`: "
                    f"transcript cells use `UIHostingConfiguration`, which does not track scene phase or "
                    f"covering screens (`docs/transcript.md`). Read `@Environment(\\.transcriptTimelineGate)` instead."
                )


def check_unmarked_row_resizes(
    rel: str,
    lines: list[str],
    errors: list[str],
) -> None:
    if not rel.startswith(ROW_VIEW_DIRS) or rel.endswith("Viewer.swift"):
        return
    cleaned_text = "\n".join(_strip_strings(_code_part(l)) for l in lines)
    for vname, lineno, body in _extract_view_structs(cleaned_text):
        states = STATE_VAR_RE.findall(body)
        if not states or not ASYNC_LOAD_RE.search(body) or not HEIGHT_SIZING_RE.search(body):
            continue
        mutated = [
            s
            for s in states
            if s not in NON_SIZING_STATE_NAMES
            and re.search(rf"(?<![.\w]){re.escape(s)}\s*(?:\+=|-=|=[^=])", body)
        ]
        if mutated and not REVISION_HOOK_RE.search(body):
            raw = lines[lineno - 1] if 1 <= lineno <= len(lines) else ""
            if not _has_valid_allow(raw, "unmarked-row-resize", rel, lineno, errors):
                errors.append(
                    f"{rel}:{lineno}: [unmarked-row-resize] Transcript row view `{vname}` mutates `@State` "
                    f"({', '.join(mutated)}) from an async load alongside height-changing layout without "
                    f"`AgentImageRowAnchor` / `contentRevised()` (`imageContentRevised`), which snaps rows "
                    f"in one frame (`docs/transcript.md`)."
                )


def check_blur_over_uikit_hosts(
    swift_sources: dict[str, list[str]],
    errors: list[str],
) -> None:
    uikit_reps: set[str] = set()
    view_structs: list[tuple[str, str, str]] = []

    for rel, lines in swift_sources.items():
        if not rel.startswith("OpenCode/"):
            continue
        cleaned = "\n".join(_strip_strings(_code_part(l)) for l in lines)
        for m in UIKIT_REP_DECL_RE.finditer(cleaned):
            name = m.group("name")
            if not PROBE_REPRESENTABLE_RE.search(name):
                uikit_reps.add(name)
        for vname, _, body in _extract_view_structs(cleaned):
            view_structs.append((rel, vname, body))

    if not uikit_reps:
        return

    hosts_uikit: set[str] = set(uikit_reps)
    for _ in range(2):
        changed = False
        for _, vname, body in view_structs:
            if vname in hosts_uikit:
                continue
            if any(re.search(rf"\b{re.escape(h)}\s*\(", body) for h in hosts_uikit):
                hosts_uikit.add(vname)
                changed = True
        if not changed:
            break

    host_call_re = re.compile(r"\b(" + "|".join(re.escape(h) for h in sorted(hosts_uikit)) + r")\s*\(")

    for rel, lines in swift_sources.items():
        if not rel.startswith("OpenCode/"):
            continue
        cleaned_lines = [_strip_strings(_code_part(l)) for l in lines]
        for idx, (raw, clean) in enumerate(zip(lines, cleaned_lines), 1):
            if not BLUR_OR_LAYER_EFFECT_RE.search(clean):
                continue
            chunk = "\n".join(cleaned_lines[max(0, idx - 18) : idx])
            matched = sorted(set(host_call_re.findall(chunk)))
            for target in matched:
                if (rel, target) in BLUR_OVER_UIKIT_ALLOWLIST:
                    continue
                if not _has_valid_allow(raw, "blur-over-uikit-host", rel, idx, errors):
                    errors.append(
                        f"{rel}:{idx}: [blur-over-uikit-host] Blur or `.layerEffect` applied over `{target}`, "
                        f"which hosts a UIKit view (`UIViewRepresentable` / `UIViewControllerRepresentable`). "
                        f"RenderBox flattens hosted UIKit subtrees and smears scrolling content (`docs/architecture.md` §4)."
                    )
        cleaned_text = "\n".join(cleaned_lines)
        for m in MORPH_REVEAL_BLOCK_RE.finditer(cleaned_text):
            matched = sorted(set(host_call_re.findall(m.group("body"))))
            lineno = cleaned_text[: m.start()].count("\n") + 1
            raw = lines[lineno - 1] if 1 <= lineno <= len(lines) else ""
            for target in matched:
                if (rel, target) in BLUR_OVER_UIKIT_ALLOWLIST:
                    continue
                if not _has_valid_allow(raw, "blur-over-uikit-host", rel, lineno, errors):
                    errors.append(
                        f"{rel}:{lineno}: [blur-over-uikit-host] `MorphReveal` blurs `{target}`, which hosts a "
                        f"UIKit view (`docs/architecture.md` §4)."
                    )


def check(swift_sources: dict[str, list[str]], errors: list[str]) -> None:
    for rel, lines in swift_sources.items():
        check_unpaused_timelines_and_cell_scene_phase(rel, lines, errors)
        check_unmarked_row_resizes(rel, lines, errors)
    check_blur_over_uikit_hosts(swift_sources, errors)


def run_self_tests() -> None:
    # 1. unpaused-timeline & hosted-cell-scene-phase
    errs: list[str] = []
    check_unpaused_timelines_and_cell_scene_phase(
        "OpenCode/Transcript/BadPulse.swift",
        [
            "struct BadPulse: View {",
            "  @Environment(\\.scenePhase) private var scenePhase",
            "  var body: some View {",
            "    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in Text(\"hi\") }",
            "  }",
            "}",
        ],
        errs,
    )
    assert len(errs) == 2, f"expected 2 errors (unpaused-timeline + hosted-cell-scene-phase), got {errs}"
    assert any("[unpaused-timeline]" in e for e in errs), errs
    assert any("[hosted-cell-scene-phase]" in e for e in errs), errs

    errs = []
    check_unpaused_timelines_and_cell_scene_phase(
        "OpenCode/Transcript/GoodPulse.swift",
        [
            "struct GoodPulse: View {",
            "  @Environment(\\.transcriptTimelineGate) private var gate",
            "  var body: some View {",
            "    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: gate?.isPaused == true)) { _ in Text(\"ok\") }",
            "  }",
            "}",
        ],
        errs,
    )
    assert not errs, f"expected paused timeline + timelineGate to pass, got {errs}"

    # 2. unmarked-row-resize
    errs = []
    check_unmarked_row_resizes(
        "OpenCode/Transcript/BadAsyncCard.swift",
        [
            "struct BadAsyncCard: View {",
            "  @State private var loadedImage: UIImage?",
            "  var body: some View {",
            "    Group {",
            "      if let loadedImage { Image(uiImage: loadedImage).frame(maxHeight: 320) }",
            "      else { ProgressView().frame(minHeight: 120) }",
            "    }",
            "    .task { loadedImage = await fetchImage() }",
            "  }",
            "}",
        ],
        errs,
    )
    assert len(errs) == 1 and "[unmarked-row-resize]" in errs[0], f"expected unmarked-row-resize, got {errs}"

    errs = []
    check_unmarked_row_resizes(
        "OpenCode/Transcript/GoodAsyncCard.swift",
        [
            "struct GoodAsyncCard: View {",
            "  @State private var loadedImage: UIImage?",
            "  @State private var row = AgentImageRowAnchor()",
            "  var body: some View {",
            "    Group {",
            "      if let loadedImage { Image(uiImage: loadedImage).frame(maxHeight: 320) }",
            "      else { ProgressView().frame(minHeight: 120) }",
            "    }",
            "    .background { AgentImageRowAnchor.Placement(anchor: row) }",
            "    .task { row.revised(); loadedImage = await fetchImage() }",
            "  }",
            "}",
        ],
        errs,
    )
    assert not errs, f"expected AgentImageRowAnchor card to pass, got {errs}"

    # 3. blur-over-uikit-host
    errs = []
    fixture = {
        "OpenCode/Session/ListRep.swift": [
            "struct NativeListView: UIViewRepresentable {}",
            "struct PanelBody: View {",
            "  var body: some View { NativeListView() }",
            "}",
        ],
        "OpenCode/Session/PanelSurface.swift": [
            "struct PanelSurface: View {",
            "  var body: some View {",
            "    PanelBody()",
            "      .frame(width: 300, height: 400)",
            "      .blur(radius: 6)",
            "  }",
            "}",
        ],
    }
    check_blur_over_uikit_hosts(fixture, errs)
    assert len(errs) == 1 and "[blur-over-uikit-host]" in errs[0], f"expected blur-over-uikit-host, got {errs}"

    # 4. motion language rules (`docs/motion.md` §3)
    def rules(rel: str, source: list[str]) -> list[str]:
        return [rule for _, rule in motion_findings(rel, source)]

    assert set(MOTION_RULE_ORDER) == set(MOTION_RULES), "every rule needs a precedence slot"

    A = "OpenCode/Session/MotionFixture.swift"
    assert rules(A, [".animation(.snappy, value: x)"]) == ["bare-system-curve"]
    assert rules(A, ["withAnimation {"]) == ["bare-system-curve"]
    assert rules(A, ["let a = .easeOut(duration: 0.2)"]) == ["bare-system-curve"]
    assert rules(A, ["let a = Motion.fadeStandard.easeOut(reduceMotion: rm)"]) == [], "Motion token eases are allowed"
    assert rules(A, ["withAnimation(Motion.layout.animation(reduceMotion: rm)) { x = 1 }"]) == []

    assert rules(A, ["let a = .spring(duration: 0.3, bounce: 0.1)"]) == ["raw-spring"]
    assert rules(A, ["UIView.animate(springDuration: 0.3, bounce: 0) { f() }"]) == ["raw-spring"]
    assert rules(A, ["let p = UISpringTimingParameters(duration: 0.3)"]) == ["raw-spring"]
    assert rules(A, ["let s = CASpringAnimation(keyPath: k)"]) == ["raw-spring"]
    assert rules(A, ["let s = SpringSolver(duration: 0.4)"]) == ["raw-spring"]
    assert rules(A, ["let s = Spring(duration: 0.4, bounce: 0)"]) == ["raw-spring"]
    assert rules(A, ["let s = Spring(value: 0, target: 1)"]) == [], "the RollingNumber solver is not a spring"
    assert rules(A, ["let t = Self.spring(u - t, duration: d)"]) == [], "a local progress helper is not a spring"

    spring = ['static let open = TunableSpring("composer.x.open", "Open", duration: 0.3, bounce: 0)']
    assert rules(A, spring) == ["rogue-tunable-spring"]
    assert rules("OpenCode/Composer/PlusMenu/PhotoFlight.swift", spring) == [], "signature moments may own a spring"
    assert rules(A, ['let s = "TunableSpring("']) == [], "declarations inside strings are not code"

    assert rules(A, ["UIView.animate(withDuration: 0.25) { f() }"]) == ["literal-timing"]
    assert rules(A, ["fade.duration = 0.18"]) == ["literal-timing"]
    assert rules(A, ["UIViewPropertyAnimator(duration: 0.2, curve: .easeOut)"]) == ["literal-timing"]
    assert rules(A, ["UIView.animate(withDuration: duration) { f() }"]) == []
    assert rules(A, ["let a = Motion.layout.animation.speed(2)"]) == ["literal-timing"]
    assert rules(A, ["let o = SymbolEffectOptions.speed(2)"]) == [], "a symbol effect speed is not a timing literal"

    sleep = ["label.opacity = 1", "try? await Task.sleep(for: .milliseconds(300))"]
    assert rules(A, sleep) == ["sleep-visual-timer"]
    assert rules("OpenCode/Core/Store.swift", sleep) == [], "non-UI folders may wait"
    assert rules(A, ["try? await Task.sleep(for: .milliseconds(300))", "await save()"]) == []
    assert rules("OpenCode/Session/CardView.swift", sleep) == [], "sleep-unmount already reports this one"
    allowed = [sleep[0], sleep[1] + " // motion-allow: sleep-visual-timer -- copied checkmark dwell"]
    assert rules(A, allowed) == []

    assert rules(A, [".animation(reduceMotion ? nil : .snappy, value: x)"]) == ["retyped-reduce-motion"]
    assert rules(A, ["withAnimation(reduceMotion ? nil : Motion.layout.animation) { f() }"]) == [
        "retyped-reduce-motion"
    ]
    assert rules(A, [".animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.layout.animation, value: x)"]) == [
        "retyped-reduce-motion"
    ]
    assert rules(A, ["let a: Animation? = reduceMotion ? Motion.reduced.animation : Motion.layout.animation"]) == []
    assert rules(A, ["func f(reduceMotion: Bool? = nil) {}"]) == [], "an optional flag default is not a ternary"
    assert rules(A, ["let stamp = reduceMotion ? nil : Date()"]) == [], "a nil timestamp is not an animation"

    assert rules(A, [".animation(.linear(duration: 0.2), value: x)"]) == ["linear-on-spatial"]
    assert rules(A, ["let o: UIView.AnimationOptions = [.curveLinear]"]) == ["linear-on-spatial"]
    assert rules(A, ['let a = CABasicAnimation(keyPath: "opacity")']) == ["linear-on-spatial"]
    assert rules(
        A,
        ['let a = CABasicAnimation(keyPath: "opacity")', "a.timingFunction = CAMediaTimingFunction(name: .easeOut)"],
    ) == []
    assert rules(A, ["case .linear: return t"]) == []
    assert rules(A, ["let l = Self.linearize(x)"]) == []

    assert rules(A, [".scaleEffect(configuration.isPressed ? 0.96 : 1)"]) == ["ad-hoc-press"]
    assert rules(A, [".scaleEffect(isPressed ? 1 : 0.96)"]) == [], "only a press that shrinks is a press"
    assert rules(A, [".scaleEffect(reducedMotion ? 1 : 0.96)"]) == []
    glass_press = [".openCodePressStyle()", ".openCodeGlass(.regular, interactive: true)"]
    assert rules(A, glass_press) == ["ad-hoc-press"], "interactive glass keeps Apple's press"
    assert rules(A, [".openCodePressStyle()", ".openCodeGlass(.regular, interactive: false)"]) == []
    assert rules(A, [".openCodeGlass(.regular, interactive: true)"]) == [], "native glass needs no press style"

    assert rules("OpenCode/Core/Motion/MotionFixture.swift", [".spring(duration: 0.3, bounce: 0)"]) == [], (
        "OpenCode/Core/Motion owns the roles"
    )
    # One finding per line: the most specific rule wins.
    assert rules(A, ["withAnimation(.spring(duration: 0.3, bounce: 0)) { f() }"]) == ["raw-spring"]
    malformed = motion_allow_errors(A, ["// motion-allow: raw-spring"])
    assert len(malformed) == 1 and "[motion-allow]" in malformed[0], malformed
    assert not motion_allow_errors(A, ["// motion-allow: raw-spring -- a local solver mirror"])

    # 5. The ratchet's per-folder aggregation counts every rule once per line.
    assert len(motion_findings(A, sleep + spring + [".animation(.linear(duration: 0.2), value: x)"])) == 3


if __name__ == "__main__":
    run_self_tests()
    print("motion_static_check: self-tests ok")
