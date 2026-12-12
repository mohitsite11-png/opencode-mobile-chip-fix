// Ports of the voice call's text helpers: LiveContentChunker, VoiceHandoff,
// and VoiceWorkClient's reply readers. Constants come from the spec; the
// logic is hand-ported (see the Swift named on each).
import type { TranscriptItem } from "./opencode.ts"
import type { VoiceSpec } from "./spec.ts"

// MARK: LiveContentChunker (LiveProtocol.swift)

export function collapseCodeBlocks(text: string): string {
  if (!text.includes("```")) return text
  let output = ""
  let remainder = text
  for (;;) {
    const open = remainder.indexOf("```")
    if (open < 0) break
    output += remainder.slice(0, open)
    const after = remainder.slice(open + 3)
    const close = after.indexOf("```")
    remainder = close < 0 ? "" : after.slice(close + 3)
  }
  output += remainder
  const cleaned = output.trim()
  return cleaned || "The session returned a code block in the transcript."
}

export function chunks(text: string, maxCharacters: number): string[] {
  const trimmed = text.trim()
  if (!trimmed || maxCharacters <= 0) return []
  if ([...trimmed].length <= maxCharacters) return [trimmed]
  const result: string[] = []
  let remaining = trimmed
  while (remaining) {
    remaining = remaining.replace(/^\s+/, "")
    if (!remaining) break
    if (remaining.length <= maxCharacters) {
      result.push(remaining)
      break
    }
    const window = remaining.slice(0, maxCharacters)
    const splitAt = bestBoundary(window) ?? maxCharacters
    const chunk = remaining.slice(0, splitAt).trim()
    if (chunk) result.push(chunk)
    remaining = remaining.slice(splitAt)
  }
  return result
}

function bestBoundary(window: string): number | undefined {
  const floor = Math.max(1, Math.floor(window.length / 3))
  const newline = window.lastIndexOf("\n")
  if (newline >= floor) return newline + 1
  for (let i = window.length - 1; i >= floor; i--) {
    const c = window[i]
    if (c === "." || c === "!" || c === "?") {
      const next = i + 1
      if (next === window.length || /\s/.test(window[next]!)) return next
    }
  }
  for (let i = window.length - 1; i >= floor; i--) if (/\s/.test(window[i]!)) return i
  return undefined
}

export function commentaryChunks(raw: string, spec: VoiceSpec): string[] {
  let text = raw.trim()
  if (text.startsWith("[COMPLETE]")) text = text.slice("[COMPLETE]".length).trim()
  text = collapseCodeBlocks(text)
  return chunks(text, spec.live.maxCharactersPerAppend).slice(0, spec.live.maxCommentaryChunks)
}

// MARK: VoiceHandoff (VoiceTranscript.swift)

/** Foundation's prettyPrinted + sortedKeys + withoutEscapingSlashes: `"key" : value`, two-space indent. */
export function appleJSON(value: unknown, indent = ""): string {
  if (Array.isArray(value)) {
    if (!value.length) return "[\n\n" + indent + "]"
    const inner = indent + "  "
    return "[\n" + value.map((v) => inner + appleJSON(v, inner)).join(",\n") + "\n" + indent + "]"
  }
  if (value && typeof value === "object") {
    const entries = Object.entries(value as Record<string, unknown>)
      .filter(([, v]) => v !== undefined && v !== null)
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    if (!entries.length) return "{\n\n" + indent + "}"
    const inner = indent + "  "
    return "{\n" + entries.map(([k, v]) => `${inner}${JSON.stringify(k)} : ${appleJSON(v, inner)}`).join(",\n") + "\n" + indent + "}"
  }
  return JSON.stringify(value)
}

export type HandoffFields = {
  instruction: string
  transcriptDelta: string[]
  context?: string
  framing?: string
  header?: "full" | "continued"
  callLogAttached?: boolean
  callLogURL?: string
  inlineCallLog?: string
}

export function formatHandoff(spec: VoiceSpec, f: HandoffFields): string {
  const context = f.context?.trim()
  const framing = f.framing?.trim()
  const json = appleJSON({
    call_log_attached: f.callLogAttached ? true : undefined,
    call_log_excerpt: f.inlineCallLog,
    call_log_url: f.callLogURL,
    context: context || undefined,
    instruction: f.instruction,
    transcript_delta: f.transcriptDelta,
    voice: framing || undefined,
  })
  return `${(f.header ?? "full") === "full" ? spec.handoff.header : spec.handoff.continuedHeader}\n${json}`
}

/** `VoiceHandoff.framing`: nil when no word names the task. */
export function framing(spec: VoiceSpec, text: string | undefined): string | undefined {
  const trimmed = text?.trim()
  if (!trimmed) return undefined
  const generic = new Set(spec.handoff.genericWords)
  const words = trimmed
    .toLowerCase()
    .replace(/’/g, "'")
    .split(/[^\p{L}\p{N}']+/u)
    .filter(Boolean)
  return words.some((w) => !generic.has(w)) ? trimmed : undefined
}

export function completion(spec: VoiceSpec, reply: string): string {
  const trimmed = reply.trim()
  if (!trimmed) return "[COMPLETE] OpenCode finished without a text reply."
  return `[COMPLETE] ${[...collapseCodeBlocks(trimmed)].slice(0, spec.handoff.replyLimit).join("")}`
}

export const failure = (message: string) => `[COMPLETE] The OpenCode session could not take that request: ${message}`

export function recentMove(title: string, sessionID: string | undefined, secondsAgo: number) {
  const session = sessionID ? `session "${title}" (id ${sessionID})` : "a new session draft"
  return `The screen moved here from ${session} ${secondsAgo} s ago; if the user's words were about that session, act there.`
}

export type Delegation = { instruction: string; transcriptDelta: string[]; context?: string; framing?: string; callLogAttached: boolean }

/** `VoiceHandoff.parse`: a voice delegation prompt read back for display. */
export function parseHandoff(text: string): Delegation | undefined {
  if (!text.startsWith("Voice delegation.") && !text.startsWith("Voice delegation (continued).")) return undefined
  const newline = text.indexOf("\n")
  if (newline < 0) return undefined
  const lines = text.slice(newline + 1).split("\n")
  let attachedLog = false
  while (lines.length) {
    const last = lines[lines.length - 1]!.trim()
    if (!last) {
      lines.pop()
      continue
    }
    if (!(last.startsWith("Attached file: `") && last.endsWith("`"))) break
    if (last.includes("voice-call-")) attachedLog = true
    lines.pop()
  }
  try {
    const body = JSON.parse(lines.join("\n"))
    const instruction = String(body.instruction ?? "").trim()
    if (!instruction) return undefined
    return {
      instruction,
      transcriptDelta: body.transcript_delta ?? [],
      context: body.context?.trim(),
      framing: body.voice?.trim() || undefined,
      callLogAttached: body.call_log_attached === true || attachedLog,
    }
  } catch {
    return undefined
  }
}

// MARK: VoiceWorkClient readers (VoiceWorkClient.swift)

const truncationMarker = (left: number, id?: string) =>
  id ? `… [truncated: ${left} more characters; call read_session with message_id "${id}" to read all]` : `… (truncated, ${left} more characters)`

function cut(text: string, limit: number): { kept: string; left: number } {
  if (text.length <= limit) return { kept: text, left: 0 }
  let kept = text.slice(0, limit)
  const window = Math.min(400, Math.floor(limit / 4))
  const near = (index: number) => index > 0 && kept.length - index <= window
  const line = kept.lastIndexOf("\n")
  const word = kept.lastIndexOf(" ")
  if (line >= 0 && near(line)) kept = kept.slice(0, line)
  else if (word >= 0 && near(word)) kept = kept.slice(0, word)
  return { kept, left: text.length - kept.length }
}

export function bounded(text: string, limit: number, readMore?: string) {
  const { kept, left } = cut(text, limit)
  return left > 0 ? kept + truncationMarker(left, readMore) : text
}

export function excerpt(text: string, limit = 400, readMore?: string) {
  const collapsed = text.split(/\n+/).filter(Boolean).join(" ")
  if (collapsed.length <= limit) return collapsed
  return readMore ? collapsed.slice(0, limit) + truncationMarker(collapsed.length - limit, readMore) : collapsed.slice(0, limit) + "…"
}

const isPrompt = (item: TranscriptItem) => item.kind === "user"
const replyText = (item: TranscriptItem) => (item.kind === "text" && item.text.trim() ? item.text.trim() : undefined)
const userContent = (item: Extract<TranscriptItem, { kind: "user" }>) => parseHandoff(item.raw)?.instruction ?? item.text

function budgets(indices: number[], items: TranscriptItem[], spec: VoiceSpec): Map<number, number> {
  const out = new Map<number, number>()
  let left = spec.work.replyReadLimit
  for (const index of [...indices].sort((a, b) => b - a)) {
    const budget = Math.max(left, spec.work.excerptLimit)
    out.set(index, budget)
    left = Math.max(0, left - Math.min(replyText(items[index]!)?.length ?? 0, budget))
  }
  return out
}

function latestReplyBudgets(items: TranscriptItem[], spec: VoiceSpec, background = false) {
  let last = -1
  for (let i = items.length - 1; i >= 0; i--) if (replyText(items[i]!)) {
    last = i
    break
  }
  if (last < 0) return new Map<number, number>()
  const indices: number[] = []
  for (let i = last; i >= 0; i--) {
    // Branch: a shell's or subagent's notice starts the run it answers.
    if (isPrompt(items[i]!) || (background && items[i]!.kind === "notice" && (items[i] as any).workID)) break
    if (replyText(items[i]!)) indices.push(i)
  }
  return budgets(indices, items, spec)
}

export function formatRecentMessages(items: TranscriptItem[], spec: VoiceSpec, fullLatestReply = false, background = false): string[] {
  const b = fullLatestReply ? latestReplyBudgets(items, spec, background) : new Map<number, number>()
  const out: string[] = []
  items.forEach((item, index) => {
    if (item.kind === "user") out.push("user: " + excerpt(userContent(item), spec.work.excerptLimit, fullLatestReply ? item.id : undefined))
    else if (item.kind === "text") {
      if (!item.text) return
      const budget = b.get(index)
      out.push("assistant: " + (budget !== undefined ? bounded(item.text, budget, item.id) : excerpt(item.text, spec.work.excerptLimit, fullLatestReply ? item.id : undefined)))
    }
  })
  return out
}

function anchorIndex(items: TranscriptItem[], promptID: string) {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i]!
    if (item.kind === "user" && (item.id === promptID || item.id.startsWith(promptID + "-"))) return i
  }
  return -1
}

export function fullReply(items: TranscriptItem[], afterPromptID: string | undefined, spec: VoiceSpec): string | undefined {
  let b: Map<number, number>
  if (afterPromptID) {
    const anchor = anchorIndex(items, afterPromptID)
    if (anchor < 0) return undefined
    const indices: number[] = []
    for (let i = anchor + 1; i < items.length; i++) {
      if (isPrompt(items[i]!) && indices.length) break
      if (replyText(items[i]!)) indices.push(i)
    }
    b = budgets(indices, items, spec)
  } else {
    let last = 0
    for (let i = items.length - 1; i >= 0; i--) if (replyText(items[i]!)) {
      last = i
      break
    }
    if (items.slice(last).some(isPrompt)) return undefined
    b = latestReplyBudgets(items, spec)
  }
  if (!b.size) return undefined
  return [...b.keys()]
    .sort((x, y) => x - y)
    .map((i) => bounded(replyText(items[i]!)!, b.get(i)!, items[i]!.id))
    .join("\n\n")
}

export function messageText(items: TranscriptItem[], id: string): string | undefined {
  const parts: string[] = []
  for (const item of items) {
    if (item.kind === "user" && item.id === id) return userContent(item)
    if (item.kind === "text" && (item.id === id || item.id.startsWith(id + "-text-"))) {
      if (item.id === id) return item.text
      if (item.text) parts.push(item.text)
    }
  }
  return parts.length ? parts.join("\n\n") : undefined
}

export function messagePage(text: string, id: string, offset: number, spec: VoiceSpec) {
  if (offset >= text.length) return ""
  const rest = text.slice(Math.max(0, offset))
  const { kept, left } = cut(rest, spec.work.messageReadLimit)
  if (!left) return kept
  return `${kept}… [truncated: ${left} more characters; call read_session with message_id "${id}" and offset ${offset + kept.length} to read on]`
}

export function replyAfterPrompt(items: TranscriptItem[], afterPromptID: string | undefined, spec: VoiceSpec): string | undefined {
  let start: number
  if (afterPromptID) {
    const anchor = anchorIndex(items, afterPromptID)
    if (anchor < 0) return undefined
    start = anchor + 1
  } else {
    let lastUser = -1
    for (let i = items.length - 1; i >= 0; i--) if (isPrompt(items[i]!)) {
      lastUser = i
      break
    }
    start = lastUser + 1
  }
  let reply: string | undefined
  for (const item of items.slice(start)) {
    if (item.kind === "user") {
      if (reply !== undefined) return reply
    } else if (item.kind === "text" && item.text.trim()) reply = bounded(item.text.trim(), spec.work.replyReadLimit, item.id)
  }
  return reply
}

/** `newestReply`: the reply to an idle session's newest prompt, and which tracked prompts it answers. */
export function newestReply(items: TranscriptItem[], tracked: string[], spec: VoiceSpec): { reply?: string; promptIDs: Set<string> } {
  const prompt = (id: string) => tracked.find((t) => id === t || id.startsWith(t + "-"))
  let last = -1
  for (let i = items.length - 1; i >= 0; i--) if (replyText(items[i]!)) {
    last = i
    break
  }
  const after = items.slice(last + 1)
  if (last < 0 || after.some(isPrompt)) {
    return { promptIDs: new Set(after.filter(isPrompt).map((i) => prompt(i.id)).filter((x): x is string => !!x)) }
  }
  const ids = new Set<string>()
  let sawPrompt = false
  for (let i = last - 1; i >= 0; i--) {
    const item = items[i]!
    if (isPrompt(item)) {
      sawPrompt = true
      const id = prompt(item.id)
      if (id) ids.add(id)
    } else if (sawPrompt && replyText(item)) break
  }
  return { reply: bounded(replyText(items[last]!)!, spec.work.replyReadLimit, items[last]!.id), promptIDs: ids }
}

// MARK: LiveCallCoordinator helpers

/** Whether a transcript delta has words besides GPT-Live's tags ("[gasp"). */
export function hasWords(delta: string) {
  let inTag = false
  for (const c of delta) {
    if (c === "[") inTag = true
    else if (c === "]" || /\s/.test(c)) inTag = false
    else if (!inTag && /\p{L}/u.test(c)) return true
  }
  return false
}

/** `PCM.hasSpeechEnergy`: any sampled PCM16 value above 24. */
export function hasSpeechEnergy(pcm: Int16Array) {
  if (pcm.length < 1) return false
  if (pcm.length < 32) return true
  const step = Math.max(1, Math.floor(pcm.length / 128))
  for (let i = 0; i < pcm.length; i += step) if (Math.abs(pcm[i]!) > 24) return true
  return false
}

/** `PCM.hasUserSpeechEnergy`: captured mic audio above the room-tone floor (~-42.6 dBFS RMS). */
export function rmsLevel(pcm: Int16Array): number {
  if (pcm.length < 1) return 0
  const step = Math.max(1, Math.floor(pcm.length / 256))
  let sum = 0
  let count = 0
  for (let i = 0; i < pcm.length; i += step) {
    const n = pcm[i]! / 0x7fff
    sum += n * n
    count++
  }
  const rms = count > 0 ? Math.sqrt(sum / count) : 0
  const db = 20 * Math.log10(rms + 1e-6)
  return Math.min(1, Math.max(0, (db + 48) / 36))
}

export function hasUserSpeechEnergy(pcm: Int16Array) {
  if (pcm.length < 1) return false
  if (pcm.length < 32) return hasSpeechEnergy(pcm)
  return rmsLevel(pcm) >= 0.15
}

/** `PCM.MicSpeechDetector`: adaptive microphone VAD relative to a running room-tone estimate. */
export class MicSpeechDetector {
  noiseFloor = 0.05
  static readonly minimumLevel = 0.15
  static readonly marginAboveFloor = 0.14

  observe(pcm: Int16Array, adaptsUpward = true): boolean {
    if (pcm.length < 1) return false
    if (pcm.length < 32) return hasSpeechEnergy(pcm)
    const level = rmsLevel(pcm)
    const threshold = Math.max(MicSpeechDetector.minimumLevel, this.noiseFloor + MicSpeechDetector.marginAboveFloor)
    const isSpeech = level >= threshold
    if (level <= this.noiseFloor) {
      this.noiseFloor = Math.max(0.02, 0.8 * this.noiseFloor + 0.2 * level)
    } else if (!isSpeech) {
      this.noiseFloor = Math.min(0.65, 0.9 * this.noiseFloor + 0.1 * level)
    } else if (adaptsUpward) {
      this.noiseFloor = Math.min(0.65, 0.92 * this.noiseFloor + 0.08 * level)
    }
    return isSpeech
  }
}

const WORK_CLAIM_RE = new RegExp(
  [
    "(?:^|[.!?,;:—–-]\\s*|(?:okay|ok|alright|all right|sure|yeah|yep|got it|gotcha|cool)[,!.;:—–\\s]+)(?:i['’]?m\\s+)?on it\\b",
    "\\b(start|starting|started)\\s+(it|that|this|both|those|them)\\b",
    "\\b(get|getting|got)\\s+(it|that|this|both|those|them)\\s+(started|going|running)\\b",
    "\\b(set|setting)\\s+(it|that|both|those|them)\\s+(running|going|in motion|up)\\b",
    "\\b(kick|kicking|kicked)\\s+(it|that|this|both|those|them|off)\\b",
    "\\bkicks\\s+off\\b",
    "\\bit['’]?s\\s+(started|running|kicked off)\\b",
    "\\b(i['’]?ll|let me|lemme|i['’]?m\\s+going\\s+to|i['’]?m\\s+gonna)\\s+(ask(?!\\s+you\\b)|check|look|take a look|kick|start(?!\\s+(?:the\\s+story|a\\s+story|with)\\b)|get(?!\\s+back\\b)|set|send|queue|hand|pass|open|switch|run|ping|tell\\s+(?:it|that|them|the\\s+session)|have\\s+it)\\b",
    "\\b(asking|checking|sending|queuing|handing|opening|running|pinging|giving)\\s+(it|that|this|those|them|both|now|right now|over|to\\b|in\\b|for\\b|beta\\b|alpha\\b|the\\s+(?:[^\\s.!?,;]+\\s+){0,2}(?:session|folder|files|repo|branch)\\b)",
    "\\b(switching|jumping)\\s+(to\\b|over\\b)",
    "\\b(queued|sent|handed|told)\\s+(it|that|those|them|both|the\\s+session)\\b",
  ].join("|"),
  "i",
)

const NEGATED_WORK_CLAIM_RE = new RegExp(
  [
    "\\b(won['’]?t|don['’]?t|didn['’]?t|can['’]?t|cannot|not|never|haven['’]?t|hasn['’]?t|hadn['’]?t|isn['’]?t|aren['’]?t|wasn['’]?t)\\s+(?:be\\s+|been\\s+)?(start|starting|started|kick|kicking|kicked|get|getting|got|set|setting|ask|asking|check|checking|send|sending|sent|open|opening|opened|switch|switching|jump|jumping|run|running|queue|queuing|queued|hand|handing|handed|tell|told)\\b",
    "\\b(if\\s+you|when\\s+you|once\\s+you|unless\\s+you|tell\\s+me\\s+(?:which|what|where|when|how|if|whether)|let\\s+me\\s+know\\s+(?:which|what|if|when|whether))\\b",
  ].join("|"),
  "i",
)

/** `LiveCallCoordinator.claimsUnstartedWork`: whether a settled assistant reply claims to be starting, checking, or running session work. */
export function claimsUnstartedWork(text: string): boolean {
  const t = text.trim()
  if (!t || t.length > 260 || t.includes("?")) return false
  if (NEGATED_WORK_CLAIM_RE.test(t)) return false
  return WORK_CLAIM_RE.test(t)
}

// MARK: Backgrounded work (VoiceWorkClient.swift @ fix/voice-steer-result, the "branch" policy)
//
// A steer moves blocking shells to the background, and the run
// ends at once with "I'll report when it's done"; the real answer comes in
// the run the work's completion notice starts. These readers treat that
// notice as the start of the reply. Ported from 69c25205.

const startsRun = (item: TranscriptItem) => item.kind === "user" || (item.kind === "notice" && item.workID !== undefined)

function precedingRunStart(anchor: number, items: TranscriptItem[]) {
  let pastRunStart = false
  for (let i = anchor - 1; i >= 0; i--) {
    if (startsRun(items[i]!)) pastRunStart = true
    else if (pastRunStart) return i + 1
  }
  return 0
}

function movedWorkOut(items: TranscriptItem[]) {
  const out = new Set<string>()
  for (const item of items) {
    if (item.kind === "tool" && item.call.movedToBackgroundKey) out.add(item.call.movedToBackgroundKey)
    else if (item.kind === "notice" && item.workID) out.delete(item.workID)
  }
  return out
}

const BACKGROUND_DEFERRAL_RE = new RegExp(
  [
    "^(?:got\\s+it|noted|okay|ok|sure|alright|all\\s+right|understood|will\\s+do|the\\s+(?:sleep|command|shell|task|subagent|work)\\b|it['’]?s\\s+still\\s+running)[^.!?]*\\b(still\\s+running|in\\s+the\\s+background|in\\s+progress)\\b",
    "\\b(i['’]?ll|will)\\s+(?:report|let\\s+you\\s+know|tell\\s+you|list|include|share)\\b[^.!?]*\\b(?:when|once|after|as\\s+soon\\s+as)\\s+(?:it|that|the\\s+\\w+)\\s+(?:finishes|is\\s+done|completes)\\b",
    "\\b(?:when|once|after|as\\s+soon\\s+as)\\s+(?:it|that|the\\s+\\w+)\\s+(?:finishes|is\\s+done|completes)\\b[^.!?]*\\b(i['’]?ll|will)\\s+(?:report|let\\s+you\\s+know|tell\\s+you|list|include|share)\\b",
  ].join("|"),
  "i",
)

export function defersToBackgroundWork(text: string): boolean {
  const t = text.trim()
  if (!t || t.length > 160) return false
  return BACKGROUND_DEFERRAL_RE.test(t)
}

/** The reply to the prompt at `anchor`, where a completion notice for work its run (or the one before, when deferred to) moved restarts it. */
function replySpan(items: TranscriptItem[], anchor: number): { indices: number[]; pending: boolean } {
  const inherited = movedWorkOut(items.slice(precedingRunStart(anchor, items), anchor))
  const ownMoved = new Set<string>()
  const moved = new Set<string>()
  let evaluatedInherited = false
  let indices: number[] = []
  let awaitingNotice = false

  const adoptInheritedIfNeeded = () => {
    if (evaluatedInherited) return
    evaluatedInherited = true
    if (ownMoved.size > 0 || !inherited.size) return
    const text = indices.map((idx) => replyText(items[idx]!)).filter(Boolean).join("\n")
    if (!text || defersToBackgroundWork(text)) {
      for (const k of inherited) moved.add(k)
    }
  }

  for (let i = anchor + 1; i < items.length; i++) {
    const item = items[i]!
    if (item.kind === "notice" && item.workID) {
      if (!awaitingNotice) adoptInheritedIfNeeded()
      if (moved.delete(item.workID)) {
        indices = []
        if (!moved.size) awaitingNotice = false
      } else if (!awaitingNotice && indices.length > 0 && !moved.size) {
        return { indices, pending: false }
      }
    } else if (item.kind === "user") {
      if (awaitingNotice || !indices.length) continue
      adoptInheritedIfNeeded()
      if (moved.size) {
        awaitingNotice = true
        continue
      }
      return { indices, pending: false }
    } else if (item.kind === "tool") {
      if (!awaitingNotice && item.call.movedToBackgroundKey) {
        ownMoved.add(item.call.movedToBackgroundKey)
        moved.add(item.call.movedToBackgroundKey)
      }
    } else if (!awaitingNotice && replyText(item)) indices.push(i)
  }
  if (!awaitingNotice) adoptInheritedIfNeeded()
  return { indices, pending: moved.size > 0 }
}

export function backgroundWorkPending(items: TranscriptItem[], afterPromptID?: string) {
  if (afterPromptID) {
    const anchor = anchorIndex(items, afterPromptID)
    if (anchor >= 0) return replySpan(items, anchor).pending
  }
  let last = -1
  for (let i = items.length - 1; i >= 0; i--) if (isPrompt(items[i]!)) {
    last = i
    break
  }
  if (last < 0) return movedWorkOut(items.slice(precedingRunStart(items.length, items))).size > 0
  return replySpan(items, last).pending
}

export function pendingBackgroundPromptIDs(items: TranscriptItem[], tracked: string[]): Set<string> {
  const pending = new Set<string>()
  if (!tracked.length) return pending
  const prompt = (id: string) => tracked.find((t) => id === t || id.startsWith(t + "-"))
  for (let i = 0; i < items.length; i++) {
    const item = items[i]!
    if (!isPrompt(item)) continue
    const id = prompt(item.id)
    if (id && replySpan(items, i).pending) pending.add(id)
  }
  return pending
}

/** `replyAfterPrompt` on the branch: the notice's run when work was moved; `pending` when its result isn't in. */
export function replyAfterPromptBackground(items: TranscriptItem[], afterPromptID: string | undefined, spec: VoiceSpec): { reply?: string; pending: boolean } {
  let anchor = -1
  if (afterPromptID) {
    anchor = anchorIndex(items, afterPromptID)
    if (anchor < 0) return { pending: false }
  } else {
    for (let i = items.length - 1; i >= 0; i--) if (isPrompt(items[i]!)) {
      anchor = i
      break
    }
    if (anchor < 0) return { reply: replyAfterPrompt(items, undefined, spec), pending: false }
  }
  const span = replySpan(items, anchor)
  const last = span.indices.at(-1)
  return { reply: last === undefined ? undefined : bounded(replyText(items[last]!)!, spec.work.replyReadLimit, items[last]!.id), pending: span.pending }
}

export function fullReplyBackground(items: TranscriptItem[], afterPromptID: string | undefined, spec: VoiceSpec): string | undefined {
  if (!afterPromptID) return fullReply(items, undefined, spec)
  const anchor = anchorIndex(items, afterPromptID)
  if (anchor < 0) return undefined
  const b = budgets(replySpan(items, anchor).indices, items, spec)
  if (!b.size) return undefined
  return [...b.keys()].sort((x, y) => x - y).map((i) => bounded(replyText(items[i]!)!, b.get(i)!, items[i]!.id)).join("\n\n")
}

/** `newestReply` on the branch, with the tracked prompts it answers because it reports on their run's backgrounded work. */
export function newestReplyBackground(items: TranscriptItem[], tracked: string[], spec: VoiceSpec): { reply?: string; promptIDs: Set<string>; backgroundPromptIDs: Set<string> } {
  const prompt = (id: string) => tracked.find((t) => id === t || id.startsWith(t + "-"))
  let last = -1
  for (let i = items.length - 1; i >= 0; i--) if (replyText(items[i]!)) {
    last = i
    break
  }
  const after = items.slice(last + 1)
  if (last < 0 || after.some(isPrompt)) {
    return { promptIDs: new Set(after.filter(isPrompt).map((i) => prompt(i.id)).filter((x): x is string => !!x)), backgroundPromptIDs: new Set() }
  }
  const ids = new Set<string>()
  const backgroundIDs = new Set<string>()
  const movedKeys = new Set(items.flatMap((i) => (i.kind === "tool" && i.call.movedToBackgroundKey ? [i.call.movedToBackgroundKey] : [])))
  const awaitingMove = new Set<string>()
  let sawPrompt = false
  let passedNotice = false
  for (let i = last - 1; i >= 0; i--) {
    const item = items[i]!
    if (item.kind === "notice" && item.workID && movedKeys.has(item.workID)) {
      awaitingMove.add(item.workID)
      passedNotice = true
    } else if (item.kind === "tool" && item.call.movedToBackgroundKey && awaitingMove.delete(item.call.movedToBackgroundKey)) {
      if (!awaitingMove.size) sawPrompt = false
    } else if (isPrompt(item)) {
      sawPrompt = true
      const id = prompt(item.id)
      if (id) {
        const span = replySpan(items, i)
        if (span.pending) continue
        if (passedNotice && span.indices.length > 0 && !span.indices.includes(last)) continue
        ids.add(id)
        if (passedNotice) backgroundIDs.add(id)
      }
    } else if (!awaitingMove.size && sawPrompt && replyText(item)) break
  }
  return { reply: bounded(replyText(items[last]!)!, spec.work.replyReadLimit, items[last]!.id), promptIDs: ids, backgroundPromptIDs: backgroundIDs }
}
