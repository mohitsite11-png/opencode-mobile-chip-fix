#!/usr/bin/env bun
/**
 * Static motion audit & surface coverage reporter for OpenCode iOS (`OC-395`, `docs/motion.md`).
 *
 * Usage:
 *   bun scripts/motion-check.ts                    # Report-only summary (exits 0)
 *   bun scripts/motion-check.ts --changed [base]   # Scan only lines changed since <base> (default: anomaly/main or HEAD)
 *   bun scripts/motion-check.ts --report           # Print full surface coverage + findings markdown
 *   bun scripts/motion-check.ts --json             # Print structured JSON report
 *   bun scripts/motion-check.ts --strict           # Exit 1 when non-allowlisted findings remain
 *   bun scripts/motion-check.ts --self-test        # Check every rule against positive and negative fixtures
 *
 * `scripts/motion_static_check.py` mirrors these rules for `scripts/correct-check.py`, which ratchets
 * them per folder (`motion-violation` in `scripts/ratchets.d/`). Keep the two in step.
 */

import { spawnSync } from "node:child_process"
import { readdirSync, readFileSync, statSync } from "node:fs"
import { join, relative } from "node:path"

const ROOT = join(import.meta.dir, "..")
const SCAN_DIRS = ["OpenCode", "OpenCodeShare"]

type RuleId =
  | "literal-timing"
  | "legacy-spring"
  | "raw-display-link"
  | "unbounded-timeline"
  | "sleep-unmount"
  | "bare-system-curve"
  | "raw-spring"
  | "rogue-tunable-spring"
  | "sleep-visual-timer"
  | "retyped-reduce-motion"
  | "linear-on-spatial"
  | "ad-hoc-press"

interface Finding {
  rule: RuleId
  file: string
  line: number
  snippet: string
  note: string
}

interface AllowlistEntry {
  filePattern: RegExp
  linePattern?: RegExp
  contextPattern?: RegExp
  rules: RuleId[]
  reason: string
}

/** What each motion rule flags, and where it is exempt (`docs/motion.md` §3). */
const RULES: { rule: RuleId; flags: string; allow: string }[] = [
  {
    rule: "bare-system-curve",
    flags:
      "`.smooth`, `.snappy`, `.bouncy`, `.default`, `.interactiveSpring`, bare `.easeIn`/`.easeOut`/`.easeInOut`, and `withAnimation {` with no animation",
    allow: "`OpenCode/Core/Motion/*`",
  },
  {
    rule: "raw-spring",
    flags:
      "`.spring(`, `Spring(`, `.interpolatingSpring(`, `UIView.animate(springDuration:)`, `usingSpringWithDamping:`, `UISpringTimingParameters(`, `CASpringAnimation(`, `UIViewPropertyAnimator(dampingRatio:)`, `SpringSolver(duration:|omega:)`",
    allow: "`OpenCode/Core/Motion/*`, the keyboard-curve mirror, the `Tunable` bridge",
  },
  {
    rule: "rogue-tunable-spring",
    flags: "A `TunableSpring(` declaration outside the shared vocabulary",
    allow: "`OpenCode/Core/Motion/MotionConstants.swift`, the six signature moments",
  },
  {
    rule: "literal-timing",
    flags:
      "Numeric duration/delay/speed literals in `.spring`/`.smooth`/`.snappy`/ease calls, `.delay(`, `.speed(`, `UIView.animate(withDuration:)`, `UIViewPropertyAnimator(duration:)`, `CAAnimation.duration =`",
    allow: "`Tunable` / `TunableSpring` declarations, `OpenCode/Core/Motion/*`",
  },
  {
    rule: "sleep-visual-timer",
    flags:
      "`Task.sleep` / `DispatchQueue.main.asyncAfter` in a UI folder within 12 lines of animation or visibility state",
    allow: "`// motion-allow: sleep-visual-timer -- <reason>` for a real dwell",
  },
  {
    rule: "retyped-reduce-motion",
    flags: "A `reduceMotion` / `reducedMotion` ternary that builds an ad-hoc fade, `UIView.animate`, or `nil`",
    allow: "`Motion.<role>` with `reduceMotion:`; `// motion-allow: retyped-reduce-motion -- <reason>`",
  },
  {
    rule: "linear-on-spatial",
    flags:
      "`.linear`, `.curveLinear`, `kCAMediaTimingFunctionLinear`, and `CABasicAnimation(` with no `timingFunction` within 14 lines",
    allow: "`RenderServerLoop` sweeps and spinners, determinate progress bars, the Catch Up probe",
  },
  {
    rule: "ad-hoc-press",
    flags: "`.scaleEffect(<cond> ? 0.9x : 1)` press scales, and `.openCodePressStyle()` on interactive glass",
    allow: "`OpenCode/Core/Motion/MotionPress.swift`",
  },
  {
    rule: "legacy-spring",
    flags: "`.spring(response:dampingFraction:)` and `.interpolatingSpring(mass:stiffness:damping:)`",
    allow: "the keyboard-curve mirror",
  },
  {
    rule: "raw-display-link",
    flags: "A raw `CADisplayLink(target:)` outside `MotionDisplayLink`",
    allow: "`OpenCode/Core/Motion/MotionDisplayLink.swift`, `DotScopeView`",
  },
  {
    rule: "unbounded-timeline",
    flags: "`TimelineView(.animation…)` with no `paused:` gate",
    allow: "a clock that only mounts while a motion is unsettled",
  },
  {
    rule: "sleep-unmount",
    flags: "A 200–1200 ms `Task.sleep` unmount timer in a view/overlay/morph/menu/panel file",
    allow: "a documented dwell, as a non-view file or an allowlist entry",
  },
]

/**
 * Explicit allowlist of justified domain exceptions (`docs/motion.md` §3).
 */
const ALLOWLIST: AllowlistEntry[] = [
  {
    filePattern: /^OpenCode\/Core\/Motion\/MotionConstants\.swift$/,
    rules: ["literal-timing"],
    reason: "Canonical Motion Tunable and TunableSpring definitions.",
  },
  {
    filePattern: /^OpenCode\/Core\/Motion\/MotionDisplayLink\.swift$/,
    rules: ["raw-display-link"],
    reason: "Canonical 120 Hz CADisplayLink wrapper.",
  },
  {
    filePattern: /^OpenCode\/.*\.swift$/,
    linePattern: /\bTunable(?:Spring|<[^>]+>)\s*\(/,
    rules: ["literal-timing"],
    reason: "Named Tunable / TunableSpring declaration.",
  },
  {
    filePattern: /^OpenCode\/Transcript\/TranscriptKeyboardMotion\.swift$/,
    linePattern: /interpolatingSpring\(mass:\s*1(?:\.0)?,\s*stiffness:\s*555|timingCurve\(0\.38,\s*0\.7/,
    rules: ["literal-timing", "legacy-spring"],
    reason: "Mirrors UIKit's private keyboard CASpringAnimation & CABasicAnimation curves.",
  },
  {
    filePattern: /^OpenCode\/Transcript\/AgentMessageReveal\.swift$/,
    linePattern: /halfLife|slowHalfLife|slowShare/,
    rules: ["literal-timing"],
    reason: "Two-half-life phosphor decay envelope (peak rise and duration are Tunables).",
  },
  {
    filePattern: /^OpenCode\/Voice\/DotScopeView\.swift$/,
    rules: ["literal-timing", "raw-display-link"],
    reason: "240 Hz fixed-step audio-reactive LED simulation and MTKView loop.",
  },
  {
    filePattern: /^OpenCode\/SettingsView\.swift$/,
    linePattern: /\bif\s+debounce\b.*Task\.sleep\s*\(\s*for:\s*\.milliseconds\s*\(\s*800\s*\)/,
    rules: ["sleep-unmount"],
    reason: "API key verification input debounce (SettingsView.swift:648), not a view unmount timer.",
  },
  {
    filePattern: /^OpenCode\/Composer\/RequestDockView\.swift$/,
    contextPattern: /arrivalFocused|isVoiceOverRunning/,
    rules: ["sleep-unmount"],
    reason: "VoiceOver focus handoff delay (RequestDockView's arrival), not a view unmount timer.",
  },
  {
    filePattern: /^OpenCode\/Transcript\/TranscriptBandMotion\.swift$/,
    contextPattern: /struct\s+BandClock|!motion\.isSettled/,
    rules: ["unbounded-timeline"],
    reason: "BandClock only mounts TimelineView(.animation) while a disclosure motion is unsettled.",
  },
  {
    filePattern: /^OpenCode\/Transcript\/ArrivingText\.swift$/,
    contextPattern: /StreamSweepRenderer|struct\s+StreamSweepOverlay/,
    rules: ["unbounded-timeline"],
    reason: "StreamSweepOverlay only mounts TimelineView(.animation) while active streaming chunks exist.",
  },
]

// ---- Motion language (docs/motion.md §3, mirrored in scripts/motion_static_check.py) ----
//
// Every animation names a role (`Motion.<role>`) instead of a curve, a spring, a literal or a
// wall-clock timer. `OpenCode/Core/Motion/` owns the roles, so the whole folder is exempt.
const MOTION_EXEMPT_PREFIX = "OpenCode/Core/Motion/"

/** One finding per line: the first rule in this order that matches wins. */
const MOTION_RULE_ORDER: RuleId[] = [
  "ad-hoc-press",
  "rogue-tunable-spring",
  "retyped-reduce-motion",
  "raw-spring",
  "bare-system-curve",
  "linear-on-spatial",
  "sleep-visual-timer",
  "literal-timing",
]

/** The six signature moments (PLAN §2.9): the only places allowed to declare their own spring. */
const SIGNATURE_SPRING_ALLOWLIST = new Set([
  "OpenCode/Transcript/TranscriptTunables.swift",
  "OpenCode/Composer/ComposerSendTransition.swift",
  "OpenCode/Composer/PlusMenu/PhotoFlight.swift",
  "OpenCode/Voice/FloatingCallStages.swift",
  "OpenCode/Drawer/CatchUpFinish.swift",
  "OpenCode/Transcript/TranscriptTextReveal.swift",
  "OpenCode/Transcript/AgentMessageReveal.swift",
  "OpenCode/Settings/Onboarding/WelcomeStory.swift",
  "OpenCode/Settings/Onboarding/SignalField.swift",
])

/** Files whose motion is a measured mirror of a system curve or a render-server loop. */
const MOTION_FILE_ALLOWLIST: Record<string, { rules: RuleId[]; reason: string }> = {
  "OpenCode/Transcript/TranscriptKeyboardMotion.swift": {
    rules: ["raw-spring", "bare-system-curve", "linear-on-spatial", "literal-timing"],
    reason: "Mirrors UIKit's private keyboard CASpringAnimation / CABasicAnimation curves.",
  },
  "OpenCode/Transcript/AgentMessageReveal.swift": {
    rules: ["literal-timing"],
    reason: "Two-half-life phosphor decay envelope (peak rise and duration are Tunables).",
  },
  "OpenCode/Voice/DotScopeView.swift": {
    rules: ["literal-timing", "linear-on-spatial"],
    reason: "240 Hz fixed-step audio-reactive LED simulation and MTKView loop.",
  },
  "OpenCode/Drawer/DrawerListServerFlowCells.swift": {
    rules: ["literal-timing", "linear-on-spatial"],
    reason: "RenderServerLoop ghost sweep; a linear repeat is the loop itself.",
  },
  "OpenCode/Drawer/DrawerListCellParts.swift": {
    rules: ["literal-timing", "linear-on-spatial"],
    reason: "RenderServerLoop spinner; a linear repeat is the loop itself.",
  },
  "OpenCode/Drawer/CatchUpStage.swift": {
    rules: ["literal-timing", "linear-on-spatial"],
    reason: "Single-frame CATransaction probe (`1/60 s`) that measures when held frames land.",
  },
  "OpenCode/Tuning/Tunable.swift": {
    rules: ["raw-spring"],
    reason: "The one place a `TunableSpring` becomes a SwiftUI `Spring`/`Animation`.",
  },
}

/** UI folders where a wall-clock timer can only be timed visual state. */
const MOTION_UI_PREFIXES = [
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
]

const MOTION_ALLOW_RE = /\/\/\s*motion-allow:\s*([a-z0-9-]+)\s*(?:--|—)\s*(\S.*)/
const BARE_SYSTEM_CURVE_RE =
  /\.animation\s*\(\s*\.(?:smooth|snappy|bouncy|default|interactiveSpring)\b|\.(?:smooth|snappy|bouncy|interactiveSpring)\s*\(\s*duration\s*:|(?:Animation\.|(?<![\w])\.)(?:easeIn|easeInOut|easeOut)\s*\(|withAnimation\s*\{|withAnimation\s*\(\s*(?:nil|completionCriteria)\b/
const RAW_SPRING_RE =
  /(?<!self)(?<!Self)\.spring\s*\(|\bSpring\s*\(\s*(?:duration|response|mass|stiffness|damping|bounce|spring|settlingDuration|epsilon|initialVelocity)\s*:|\.interpolatingSpring\s*\(|UIView\.animate\s*\(\s*springDuration\s*:|usingSpringWithDamping\s*:|UISpringTimingParameters\s*\(|CASpringAnimation\s*\(|UIViewPropertyAnimator\s*\([^)]*\bdampingRatio\s*:|SpringSolver\s*\(\s*(?:duration|omega)\s*:/
const ROGUE_TUNABLE_SPRING_RE = /=\s*TunableSpring\s*\(/
const LITERAL_TIMING_RE =
  /\.(?:spring|smooth|snappy|easeInOut|easeOut|easeIn|linear)\s*\(\s*duration\s*:\s*\d|\.\s*delay\s*\(\s*\d|UIView\.animate\s*\(\s*(?:withDuration|springDuration)\s*:\s*\d|UIViewPropertyAnimator\s*\(\s*duration\s*:\s*\d|\.duration\s*=\s*\d/
const SPEED_LITERAL_RE = /\.speed\s*(?:\(\s*\d|=\s*\d)/
const LINEAR_ON_SPATIAL_RE =
  /\.linear\s*\(|\.animation\s*\(\s*\.linear\b|\.curveLinear\b|kCAMediaTimingFunctionLinear\b|CAMediaTimingFunction\s*\(\s*name\s*:\s*\.linear\b/
const AD_HOC_PRESS_RE = /\.scaleEffect\s*\([^)]*\?\s*0\.9\d*\s*:\s*1(?:\.0)?\s*\)/
const PRESS_STYLE_RE = /\.openCodePressStyle\s*\(/
const INTERACTIVE_GLASS_RE = /\.openCodeGlass\w*\s*\([^)]*\binteractive\s*:\s*true/
const SLEEP_VISUAL_TIMER_RE = /\bTask\.sleep\s*\(|\bDispatchQueue\.main\.asyncAfter\s*\(/
const VISUAL_STATE_RE =
  /\bwithAnimation\b|\.opacity\b|isMounted|PresenceGate|removeFromSuperview|\.transition\s*\(|\.animation\s*\(|\bisVisible\b|\bisShowing\b|\bisPresented\b|\bisExpanded\b|\bisCollapsed\b|\bisOpen\b|\bunmount/
const REDUCE_MOTION_TERNARY_RE = /\b(?:reduceMotion|reducedMotion|isReduceMotionEnabled)\b[^?:;\n]{0,60}\?\s/g
const AD_HOC_REDUCED_RE =
  /\.(?:easeIn|easeInOut|easeOut)\s*\(|\bnil\b|UIView\.animate\s*\(|withAnimation\s*\(\s*\w+\s*\?/
const ANIMATION_CONTEXT_RE =
  /withAnimation\s*\(|\.animation\s*\(|\bAnimation\b|\banimation\b|\.transition\s*\(|insertion\s*:|removal\s*:|transaction\.animation|[Ff]ade/
const TERNARY_CONTINUATION_RE = /(?:[?:,(\[]|\|\||&&|\+|=|-|\*|\/)$/

function codePart(line: string): string {
  let inString = false
  let escaped = false
  for (let i = 0; i < line.length; i++) {
    const ch = line[i]
    if (escaped) {
      escaped = false
      continue
    }
    if (ch === "\\") {
      escaped = true
      continue
    }
    if (ch === '"') {
      inString = !inString
      continue
    }
    if (!inString && line[i] === "/" && line[i + 1] === "/") return line.slice(0, i)
  }
  return line
}

function stripStrings(code: string): string {
  let out = ""
  let inString = false
  let escaped = false
  for (const ch of code) {
    if (inString) {
      if (escaped) escaped = false
      else if (ch === "\\") escaped = true
      else if (ch === '"') {
        inString = false
        out += '"'
      }
      continue
    }
    if (ch === '"') {
      inString = true
      out += '"'
      continue
    }
    out += ch
  }
  return out
}

function motionAllow(lines: string[], idx: number, rule: RuleId): boolean {
  for (let j = Math.max(0, idx - 2); j < Math.min(lines.length, idx + 3); j++) {
    const m = MOTION_ALLOW_RE.exec(lines[j])
    if (m && m[1] === rule && m[2].trim().length >= 4) return true
  }
  return false
}

function fileMotionAllow(file: string, rule: RuleId): boolean {
  return MOTION_FILE_ALLOWLIST[file]?.rules.includes(rule) ?? false
}

/** The branch text after a `?`, cut at the end of its statement (at most three lines). */
function ternaryTail(text: string, start: number): string {
  const out: string[] = []
  for (const line of text.slice(start).split("\n").slice(0, 3)) {
    out.push(line)
    if (!TERNARY_CONTINUATION_RE.test(line.trimEnd())) break
  }
  return out.join("\n")
}

function reducedMotionTernaryLines(code: string[]): Set<number> {
  const text = code.join("\n")
  const lines = new Set<number>()
  for (const m of text.matchAll(REDUCE_MOTION_TERNARY_RE)) {
    const q = m.index! + m[0].lastIndexOf("?")
    const tail = ternaryTail(text, q + 1)
    if (!AD_HOC_REDUCED_RE.test(tail)) continue
    const condition = text.slice(text.lastIndexOf("\n", q) + 1, q)
    if (/\bnil\b/.test(tail) && !ANIMATION_CONTEXT_RE.test(condition + " " + tail)) continue
    lines.add(text.slice(0, q).split("\n").length)
  }
  return lines
}

/** `sleep-unmount` already reports the 200–1200 ms `Task.sleep` in view-shaped files. */
function isSleepUnmountLine(relFile: string, line: string): boolean {
  return (
    /(?:View|Overlay|Morph|Menu|Panel)\.swift$/.test(relFile) &&
    /Task\.sleep\s*\(\s*for:\s*\.milliseconds\s*\(\s*(?:[2-9]\d\d|1_?[01]\d\d|1_?200)\s*\)/.test(line)
  )
}

function motionFindings(relFile: string, lines: string[], findings: Finding[]): void {
  if (!relFile.startsWith("OpenCode/") && !relFile.startsWith("OpenCodeShare/")) return
  if (relFile.startsWith(MOTION_EXEMPT_PREFIX)) return
  const code = lines.map((line) => stripStrings(codePart(line)))
  const inUIFolder = MOTION_UI_PREFIXES.some((prefix) => relFile.startsWith(prefix))
  const reduced = reducedMotionTernaryLines(code)

  for (let i = 0; i < code.length; i++) {
    const text = code[i]
    if (!text.trim()) continue
    const matched = new Set<RuleId>()

    if (
      AD_HOC_PRESS_RE.test(text) ||
      (PRESS_STYLE_RE.test(text) &&
        code.slice(Math.max(0, i - 8), i + 9).some((line) => INTERACTIVE_GLASS_RE.test(line)))
    ) {
      matched.add("ad-hoc-press")
    }
    if (ROGUE_TUNABLE_SPRING_RE.test(text) && !SIGNATURE_SPRING_ALLOWLIST.has(relFile)) {
      matched.add("rogue-tunable-spring")
    }
    if (reduced.has(i + 1)) matched.add("retyped-reduce-motion")
    if (RAW_SPRING_RE.test(text)) matched.add("raw-spring")
    if (BARE_SYSTEM_CURVE_RE.test(text)) matched.add("bare-system-curve")

    // Core Animation's implicit curve is linear, which reads wrong on anything spatial.
    if (LINEAR_ON_SPATIAL_RE.test(text)) {
      matched.add("linear-on-spatial")
    } else if (
      text.includes("CABasicAnimation(") &&
      !code.slice(i, i + 15).some((line) => line.includes("timingFunction"))
    ) {
      matched.add("linear-on-spatial")
    }

    if (inUIFolder && SLEEP_VISUAL_TIMER_RE.test(text) && !isSleepUnmountLine(relFile, text)) {
      if (code.slice(Math.max(0, i - 12), i + 13).some((line) => VISUAL_STATE_RE.test(line))) {
        matched.add("sleep-visual-timer")
      }
    }

    if (
      (LITERAL_TIMING_RE.test(text) || (SPEED_LITERAL_RE.test(text) && /[Aa]nimation/.test(text))) &&
      !/\bTunable(?:Spring|<[^>]+>)\s*\(/.test(text)
    ) {
      matched.add("literal-timing")
    }

    for (const rule of MOTION_RULE_ORDER) {
      if (!matched.has(rule) || motionAllow(lines, i, rule) || fileMotionAllow(relFile, rule)) continue
      findings.push({ rule, file: relFile, line: i + 1, snippet: lines[i].trim(), note: ruleNote(rule) })
      break
    }
  }
}

function ruleNote(rule: RuleId): string {
  switch (rule) {
    case "bare-system-curve":
      return "Use a Motion.<role> (e.g. Motion.microIn, Motion.layout, Motion.swap) instead of a bare system curve (docs/motion.md)."
    case "raw-spring":
      return "Use Motion.<role> (e.g. Motion.panelOpen, Motion.release, Motion.flight) instead of a raw spring (docs/motion.md)."
    case "rogue-tunable-spring":
      return "Only the six signature moments may declare a TunableSpring; use Motion.<role> (docs/motion.md)."
    case "literal-timing":
      return "Replace the numeric timing literal with Motion.<role> or a registered Tunable (docs/motion.md)."
    case "sleep-visual-timer":
      return "Time visual state with Motion.<role> and PresenceGate, not a wall-clock timer; a real dwell takes `// motion-allow: sleep-visual-timer -- <reason>`."
    case "retyped-reduce-motion":
      return "Pass reduceMotion: to Motion.<role> instead of building an ad-hoc fade or nil for Reduce Motion (docs/motion.md)."
    case "linear-on-spatial":
      return "Linear is for loops and progress only; give space a Motion.<role> or an explicit ease, and always set CABasicAnimation.timingFunction."
    case "ad-hoc-press":
      return "Use the shared press primitive (`Motion.press` / `.openCodePressStyle()`), not a one-off press scale (docs/motion.md)."
    default:
      return "See docs/motion.md §3."
  }
}

function walkSwiftFiles(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry)
    const st = statSync(full)
    if (st.isDirectory()) {
      walkSwiftFiles(full, out)
    } else if (entry.endsWith(".swift")) {
      out.push(full)
    }
  }
  return out.sort()
}

function isAllowlisted(file: string, lineText: string, windowText: string, rule: RuleId): boolean {
  for (const entry of ALLOWLIST) {
    if (!entry.rules.includes(rule)) continue
    if (!entry.filePattern.test(file)) continue
    if (entry.linePattern && !entry.linePattern.test(lineText)) continue
    if (entry.contextPattern && !entry.contextPattern.test(windowText)) continue
    return true
  }
  return false
}

function scanSource(relFile: string, lines: string[]): Finding[] {
  const findings: Finding[] = []

  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i]
    const trimmed = raw.trim()
    if (trimmed.startsWith("//") || trimmed.startsWith("///")) continue
    const windowText = lines.slice(Math.max(0, i - 4), Math.min(lines.length, i + 5)).join("\n")

    // Rule 1: Legacy spring parameterizations (response:dampingFraction: or mass:stiffness:damping:)
    if (
      /\.(?:spring\s*\(\s*response:|interpolatingSpring\s*\(\s*(?:mass:|stiffness:))/.test(trimmed) &&
      !isAllowlisted(relFile, trimmed, windowText, "legacy-spring")
    ) {
      findings.push({
        rule: "legacy-spring",
        file: relFile,
        line: i + 1,
        snippet: trimmed,
        note: "Use (duration, bounce) via Motion.* or TunableSpring instead of response/dampingFraction or stiffness/damping.",
      })
    }

    // Rule 2: literal timings are owned by the motion engine below (`literal-timing`), so a line
    // never reports twice.

    // Rule 3: Raw CADisplayLink creation outside MotionDisplayLink.swift
    if (
      /\bCADisplayLink\s*\(\s*target:/.test(trimmed) &&
      !isAllowlisted(relFile, trimmed, windowText, "raw-display-link")
    ) {
      findings.push({
        rule: "raw-display-link",
        file: relFile,
        line: i + 1,
        snippet: trimmed,
        note: "Prefer MotionDisplayLink (120 Hz CAFrameRateRange + AnimationTimeScale.sample).",
      })
    }

    // Rule 4: TimelineView(.animation...) without paused:
    if (
      /\bTimelineView\s*\(\s*\.animation\b/.test(trimmed) &&
      !/\bpaused\s*:/.test(lines.slice(i, Math.min(lines.length, i + 3)).join(" ")) &&
      !isAllowlisted(relFile, trimmed, windowText, "unbounded-timeline")
    ) {
      findings.push({
        rule: "unbounded-timeline",
        file: relFile,
        line: i + 1,
        snippet: trimmed,
        note: "Bound TimelineView(.animation(minimumInterval:paused:)) or move ambient loops to the render server.",
      })
    }

    // Rule 5: Task.sleep unmount timers (200-1200 ms inclusive) in view/overlay/morph/menu files
    if (
      /(?:View|Overlay|Morph|Menu|Panel)\.swift$/.test(relFile) &&
      /Task\.sleep\s*\(\s*for:\s*\.milliseconds\s*\(\s*(?:[2-9]\d\d|1_?[01]\d\d|1_?200)\s*\)/.test(
        trimmed,
      ) &&
      !isAllowlisted(relFile, trimmed, windowText, "sleep-unmount")
    ) {
      findings.push({
        rule: "sleep-unmount",
        file: relFile,
        line: i + 1,
        snippet: trimmed,
        note: "Prefer PresenceGate (completionCriteria: .removed) over wall-clock Task.sleep unmount timers.",
      })
    }
  }

  motionFindings(relFile, lines, findings)
  return findings
}

function scanFile(absPath: string): Finding[] {
  const relFile = relative(ROOT, absPath).replaceAll("\\", "/")
  return scanSource(relFile, readFileSync(absPath, "utf8").split("\n"))
}

const SURFACES = [
  {
    surface: "Shared Motion Core",
    files: "OpenCode/Core/Motion/*.swift",
    constants: "Motion.* (9 springs, 4 fades, 4 delays, 6 blur/rise)",
    reduceMotion: "Yes (Motion.reducedFade)",
    clock: "MotionDisplayLink (120 Hz) + AnimationTimeScale",
    watch: "MotionSystemTests (unit)",
  },
  {
    surface: "Transcript follow & disclosures",
    files: "OpenCode/Transcript/TranscriptListViewController.swift, TranscriptEntryView.swift",
    constants: "TranscriptTunables (arrivalOmega, viewportOmega) + Motion.layout / collapse",
    reduceMotion: "Yes (glidesArrivals / 0.2 s fade)",
    clock: "CADisplayLink (60 Hz follower; a continuous solver is needed before 120 Hz) + AnimationTimeScale.sample / now()",
    watch: "TranscriptMotionTrace + ScrollTrace + MotionWatch",
  },
  {
    surface: "Photo flight (picker → composer)",
    files: "OpenCode/Composer/PlusMenu/PhotoFlight.swift",
    constants: "PhotoFlightTunables + FlightSpring",
    reduceMotion: "Yes (0.20 s fade)",
    clock: "CADisplayLink (120 Hz) + AnimationTimeScale.scaledDelta",
    watch: "PhotoFlightAudit → MotionWatch",
  },
  {
    surface: "Composer → Sheet morph",
    files: "OpenCode/Composer/ComposerMorph.swift",
    constants: "ComposerMorphTunables",
    reduceMotion: "Yes (0.20 s fade)",
    clock: "SwiftUI + window.layer.speed (settleTask sleep, AnimationTimeScale-scaled)",
    watch: "ComposerMorphTrace (lab flag)",
  },
  {
    surface: "Jump to Latest pill",
    files: "OpenCode/Session/ComposerViews.swift",
    constants: "JumpToLatestPill.intro / outro (the same values as Motion.microPop / microExit)",
    reduceMotion: "Yes (0.20 s fade)",
    clock: "withAnimation(completionCriteria: .removed) + generation counter",
    watch: "UI tests",
  },
  {
    surface: "Session drawer slide",
    files: "OpenCode/Drawer/DrawerMotion.swift, SessionDrawerContainer.swift",
    constants: "Motion.release (DrawerSpring on SpringSolver)",
    reduceMotion: "Yes (Motion.reduced cross-fade)",
    clock: "MotionDisplayLink (120 Hz) + AnimationTimeScale.sample",
    watch: "PerfFrameWindowTests (unit; not in MotionWatch)",
  },
]

/** Self-tests for every motion rule: a positive snippet and the near miss it must not flag. */
function runSelfTests(): void {
  const A = "OpenCode/Session/MotionFixture.swift"
  const rules = (rel: string, source: string[]): RuleId[] => scanSource(rel, source).map((f) => f.rule)
  const expect = (rel: string, source: string[], want: RuleId[], why = "") => {
    const got = rules(rel, source)
    if (got.join(",") !== want.join(",")) {
      throw new Error(`motion-check self-test${why ? ` (${why})` : ""}: ${JSON.stringify(source)} → ${got}, want ${want}`)
    }
  }

  expect(A, [".animation(.snappy, value: x)"], ["bare-system-curve"])
  expect(A, ["withAnimation {"], ["bare-system-curve"])
  expect(A, ["let a = .easeOut(duration: 0.2)"], ["bare-system-curve"])
  expect(A, ["let a = Motion.fadeStandard.easeOut(reduceMotion: rm)"], [], "Motion token eases are allowed")
  expect(A, ["withAnimation(Motion.layout.animation(reduceMotion: rm)) { x = 1 }"], [])

  expect(A, ["let a = .spring(duration: 0.3, bounce: 0.1)"], ["raw-spring"])
  expect(A, ["UIView.animate(springDuration: 0.3, bounce: 0) { f() }"], ["raw-spring"])
  expect(A, ["let p = UISpringTimingParameters(duration: 0.3)"], ["raw-spring"])
  expect(A, ["let s = CASpringAnimation(keyPath: k)"], ["raw-spring"])
  expect(A, ["let s = SpringSolver(duration: 0.4)"], ["raw-spring"])
  expect(A, ["let s = Spring(duration: 0.4, bounce: 0)"], ["raw-spring"])
  expect(A, ["let s = Spring(value: 0, target: 1)"], [], "the RollingNumber solver is not a spring")
  expect(A, ["let t = Self.spring(u - t, duration: d)"], [], "a local progress helper is not a spring")

  const spring = ['static let open = TunableSpring("composer.x.open", "Open", duration: 0.3, bounce: 0)']
  expect(A, spring, ["rogue-tunable-spring"])
  expect("OpenCode/Composer/PlusMenu/PhotoFlight.swift", spring, [], "signature moments may own a spring")
  expect(A, ['let s = "TunableSpring("'], [], "declarations inside strings are not code")

  expect(A, ["UIView.animate(withDuration: 0.25) { f() }"], ["literal-timing"])
  expect(A, ["fade.duration = 0.18"], ["literal-timing"])
  expect(A, ["UIViewPropertyAnimator(duration: 0.2, curve: .easeOut)"], ["literal-timing"])
  expect(A, ["UIView.animate(withDuration: duration) { f() }"], [])
  expect(A, ["let a = Motion.layout.animation.speed(2)"], ["literal-timing"])
  expect(A, ["let o = SymbolEffectOptions.speed(2)"], [], "a symbol effect speed is not a timing literal")

  const sleep = ["label.opacity = 1", "try? await Task.sleep(for: .milliseconds(300))"]
  expect(A, sleep, ["sleep-visual-timer"])
  expect("OpenCode/Core/Store.swift", sleep, [], "non-UI folders may wait")
  expect(A, ["try? await Task.sleep(for: .milliseconds(300))", "await save()"], [])
  expect(A, [sleep[0], sleep[1] + " // motion-allow: sleep-visual-timer -- copied checkmark dwell"], [])

  expect(A, [".animation(reduceMotion ? nil : .snappy, value: x)"], ["retyped-reduce-motion"])
  expect(A, ["withAnimation(reduceMotion ? nil : Motion.layout.animation) { f() }"], ["retyped-reduce-motion"])
  expect(A, [".animation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.layout.animation, value: x)"], [
    "retyped-reduce-motion",
  ])
  expect(A, ["let a: Animation? = reduceMotion ? Motion.reduced.animation : Motion.layout.animation"], [])
  expect(A, ["func f(reduceMotion: Bool? = nil) {}"], [], "an optional flag default is not a ternary")
  expect(A, ["let stamp = reduceMotion ? nil : Date()"], [], "a nil timestamp is not an animation")

  expect(A, [".animation(.linear(duration: 0.2), value: x)"], ["linear-on-spatial"])
  expect(A, ["let o: UIView.AnimationOptions = [.curveLinear]"], ["linear-on-spatial"])
  expect(A, ['let a = CABasicAnimation(keyPath: "opacity")'], ["linear-on-spatial"])
  expect(
    A,
    ['let a = CABasicAnimation(keyPath: "opacity")', "a.timingFunction = CAMediaTimingFunction(name: .easeOut)"],
    [],
  )
  expect(A, ["case .linear: return t"], [])
  expect(A, ["let l = Self.linearize(x)"], [])

  expect(A, [".scaleEffect(configuration.isPressed ? 0.96 : 1)"], ["ad-hoc-press"])
  expect(A, [".scaleEffect(isPressed ? 1 : 0.96)"], [], "only a press that shrinks is a press")
  expect(A, [".scaleEffect(reducedMotion ? 1 : 0.96)"], [])
  expect(A, [".openCodePressStyle()", ".openCodeGlass(.regular, interactive: true)"], ["ad-hoc-press"], "interactive glass keeps Apple's press")
  expect(A, [".openCodePressStyle()", ".openCodeGlass(.regular, interactive: false)"], [])
  expect(A, [".openCodeGlass(.regular, interactive: true)"], [], "native glass needs no press style")

  expect("OpenCode/Core/Motion/MotionFixture.swift", [".spring(duration: 0.3, bounce: 0)"], [], "roles are exempt")
  expect(A, ["withAnimation(.spring(duration: 0.3, bounce: 0)) { f() }"], ["raw-spring"], "one finding per line")
  expect(A, [...sleep, ...spring, ".animation(.linear(duration: 0.2), value: x)"], [
    "sleep-visual-timer",
    "rogue-tunable-spring",
    "linear-on-spatial",
  ])
  console.log("motion-check: self-tests ok")
}

function defaultBaseRef(): string {
  const check = spawnSync("git", ["rev-parse", "--verify", "--quiet", "anomaly/main"], {
    cwd: ROOT,
    encoding: "utf8",
  })
  return check.status === 0 ? "anomaly/main" : "HEAD"
}

function changedLineMap(baseRef: string): Map<string, Set<number>> {
  let diffBase = baseRef
  if (baseRef !== "HEAD") {
    const mb = spawnSync("git", ["merge-base", "HEAD", baseRef], {
      cwd: ROOT,
      encoding: "utf8",
    })
    if (mb.status === 0 && mb.stdout.trim()) diffBase = mb.stdout.trim()
  }
  const res = spawnSync("git", ["diff", "--unified=0", diffBase, "--", ...SCAN_DIRS], {
    cwd: ROOT,
    encoding: "utf8",
  })
  const map = new Map<string, Set<number>>()
  if (res.status !== 0 || !res.stdout) return map
  let currentFile = ""
  for (const line of res.stdout.split("\n")) {
    if (line.startsWith("+++ b/")) {
      currentFile = line.slice(6).trim()
      if (!map.has(currentFile)) map.set(currentFile, new Set())
    } else if (currentFile && line.startsWith("@@")) {
      const m = /\+(\d+)(?:,(\d+))?/.exec(line)
      if (!m) continue
      const start = Number(m[1])
      const count = m[2] === undefined ? 1 : Number(m[2])
      const set = map.get(currentFile)!
      for (let ln = start; ln < start + count; ln++) set.add(ln)
    }
  }
  return map
}

const rawArgs = process.argv.slice(2)
const args = new Set(rawArgs)
const changedIdx = rawArgs.indexOf("--changed")
const changedMode = changedIdx >= 0
const baseRef =
  changedMode && rawArgs[changedIdx + 1] && !rawArgs[changedIdx + 1].startsWith("--")
    ? rawArgs[changedIdx + 1]
    : defaultBaseRef()
const changedLines = changedMode ? changedLineMap(baseRef) : null

if (args.has("--self-test")) {
  runSelfTests()
  process.exit(0)
}

const files = SCAN_DIRS.flatMap((dir) => walkSwiftFiles(join(ROOT, dir))).filter((absPath) => {
  if (!changedLines) return true
  const rel = relative(ROOT, absPath).replaceAll("\\", "/")
  return (changedLines.get(rel)?.size ?? 0) > 0
})
const findings = files.flatMap(scanFile).filter((f) => {
  if (!changedLines) return true
  return changedLines.get(f.file)?.has(f.line) ?? false
})

const countsByRule = findings.reduce<Record<string, number>>((acc, f) => {
  acc[f.rule] = (acc[f.rule] ?? 0) + 1
  return acc
}, {})

if (args.has("--json")) {
  console.log(
    JSON.stringify(
      {
        scannedFiles: files.length,
        totalFindings: findings.length,
        countsByRule,
        rules: RULES,
        surfaces: SURFACES,
        findings,
      },
      null,
      2,
    ),
  )
} else if (args.has("--report")) {
  console.log("# OpenCode iOS Motion Audit Report\n")
  console.log(`Scanned **${files.length}** Swift files under ${SCAN_DIRS.map((d) => `\`${d}/\``).join(" and ")}.\n`)
  console.log("## 1. Animated Surface Coverage\n")
  console.log("| Surface | Primary Files | Constants | Reduce Motion | Clock Source | Audit / Watch |")
  console.log("| --- | --- | --- | --- | --- | --- |")
  for (const s of SURFACES) {
    console.log(
      `| ${s.surface} | \`${s.files}\` | ${s.constants} | ${s.reduceMotion} | ${s.clock} | ${s.watch} |`,
    )
  }
  console.log("\n## 2. Motion Rules\n")
  console.log("| Rule | Flags | Allowed | Count |")
  console.log("| --- | --- | --- | ---: |")
  for (const r of RULES) {
    console.log(`| \`${r.rule}\` | ${r.flags} | ${r.allow} | ${countsByRule[r.rule] ?? 0} |`)
  }
  console.log("\n## 3. Pending Findings by Rule\n")
  console.log("| Rule | Count |")
  console.log("| --- | ---: |")
  for (const [rule, count] of Object.entries(countsByRule).sort((a, b) => b[1] - a[1])) {
    console.log(`| \`${rule}\` | ${count} |`)
  }
  console.log(`| **Total** | **${findings.length}** |\n`)
} else {
  console.log(
    `[motion-check] Scanned ${files.length} Swift files — ${findings.length} pending motion call-site findings (${Object.entries(
      countsByRule,
    )
      .map(([k, v]) => `${k}: ${v}`)
      .join(", ") || "none"}).`,
  )
}

if (args.has("--strict") && findings.length > 0) {
  process.exit(1)
}
