// What the lab reads from the iOS app's Swift sources (see src/server/spec.ts):
// prompts, tool schemas, limits and timings. Templates keep Swift's
// interpolations as expressions; `render` evaluates them against a scope.

export type Segment = string | { expr: string }
export type Template = Segment[]

export type FunctionTool = {
  type: "function"
  name: string
  description: string
  parameters: Record<string, unknown>
  strict?: boolean
}

export type VoiceSpec = {
  /** Where it was read from, and when. */
  source: { root: string; branch?: string; commit?: string; readAt: string; files: Record<string, string> }
  /** Anything that couldn't be read: the lab falls back to nothing silently, so show these. */
  problems: string[]
  delegator: {
    model: string
    maxRounds: number
    lastRoundNote: string
    outOfRoundsReply: string
    instructions: string
    tools: FunctionTool[]
  }
  handoff: {
    header: string
    continuedHeader: string
    headerLapseSeconds: number
    genericWords: string[]
    replyLimit: number
    earlierRequestLead: string
    earlierTopicLead: string
    nothingNewToSend: string
    recentMoveWindowSeconds: number
  }
  instructions: {
    /** VoiceInstructions.buildLive's opening section. */
    live: Template
    /** VoiceInstructions.build (Realtime). */
    realtime: Template
    attachedTools: string
    managedTools: string
    personalMessagesSection: string
    whatYouHearSection: string
    screenAwayPolicy: string
    screenLookingPolicy: string
    multitaskPolicy: string
    lookingDelegation: string
    retargetPrefix: string
    /** attachment(): [new session, attached session]. */
    attachment: Template[]
    /** buildRetarget's GPT-Live sections: [lead, recent, tail, a switch the user made]. */
    retarget: Template[]
    /** appendContextSections: [Session So Far, Previous Voice Call]. */
    contextSections: Template[]
    realtimeTools: FunctionTool[]
  }
  tail: { maxLines: number; maxCharacters: number; omittedNote: string }
  live: {
    model: string
    maxCharactersPerAppend: number
    maxCommentaryChunks: number
    voices: string[]
    defaultVoice: string
  }
  realtime: {
    model: string
    transcriptionModel: string
    transcriptionLanguages: string[]
    turnEagerness: string
    voices: string[]
  }
  /** VoiceCallTiming.live, in milliseconds. */
  timing: Record<string, number>
  work: { replyReadLimit: number; messageReadLimit: number; excerptLimit: number }
  /** ReplyWatch.Outcome.notice(for:) by case. */
  notices: Record<"replied" | "finishedWithoutText" | "replyUnreadable" | "failed" | "unreachable", Template>
}

export class TemplateError extends Error {}

export type Scope = Record<string, unknown>

/**
 * Renders a template. Expressions are a tiny subset of Swift: identifiers and
 * member paths (`context.managesSessions`), string literals, calls of scope
 * functions with identifier arguments, and `cond ? a : b`. Anything else is
 * a drift between the Swift and this lab, and throws with the expression.
 */
export function render(template: Template, scope: Scope): string {
  return template.map((segment) => (typeof segment === "string" ? segment : String(evaluate(segment.expr, scope)))).join("")
}

export function evaluate(expr: string, scope: Scope): unknown {
  const e = expr.trim()
  // Expressions too Swift-specific to evaluate are supplied verbatim by the caller.
  if (`@${e}` in scope) return scope[`@${e}`]
  const ternary = splitTernary(e)
  if (ternary) return evaluate(ternary[0], scope) ? evaluate(ternary[1], scope) : evaluate(ternary[2], scope)
  if (e.startsWith('"') && e.endsWith('"')) return unescape(e.slice(1, -1))
  const call = /^([A-Za-z_][A-Za-z0-9_]*)\((.*)\)$/s.exec(e)
  if (call) {
    const fn = scope[call[1]!]
    if (typeof fn !== "function") throw new TemplateError(`Unknown function in template: ${expr}`)
    const args = call[2]!.trim() ? call[2]!.split(",").map((a) => evaluate(a, scope)) : []
    return fn(...args)
  }
  if (/^[A-Za-z_][A-Za-z0-9_.]*$/.test(e)) {
    let value: unknown = scope
    for (const key of e.split(".")) {
      if (value == null || typeof value !== "object" || !(key in (value as object))) {
        throw new TemplateError(`Unknown name in template: ${expr}`)
      }
      value = (value as Record<string, unknown>)[key]
    }
    return value
  }
  throw new TemplateError(`Unsupported Swift expression in template: ${expr}`)
}

/** `a ? b : c` at the top level, outside string literals and parentheses. */
function splitTernary(e: string): [string, string, string] | undefined {
  let depth = 0
  let inString = false
  let q = -1
  for (let i = 0; i < e.length; i++) {
    const c = e[i]
    if (inString) {
      if (c === "\\") i++
      else if (c === '"') inString = false
      continue
    }
    if (c === '"') inString = true
    else if (c === "(") depth++
    else if (c === ")") depth--
    else if (depth === 0 && c === "?" && q < 0 && e[i - 1] === " ") q = i
    else if (depth === 0 && c === ":" && q >= 0) return [e.slice(0, q), e.slice(q + 1, i), e.slice(i + 1)]
  }
  return undefined
}

function unescape(s: string) {
  return s.replace(/\\(["\\nt])/g, (_, c) => ({ n: "\n", t: "\t" })[c as "n" | "t"] ?? c)
}

/** Expressions a template uses, for drift checks. */
export function expressions(template: Template): string[] {
  return template.flatMap((s) => (typeof s === "string" ? [] : [s.expr]))
}
