// Reads the voice call's prompts, tools, limits and timings straight from the
// iOS app's Swift sources, so the lab runs whatever the app would run. A
// source is a worktree (its files as they are, uncommitted edits included) or
// a git ref (`git show <ref>:<path>`).
import { existsSync, readFileSync } from "node:fs"
import { join, resolve } from "node:path"
import type { FunctionTool, Template, VoiceSpec } from "../core/spec.ts"
import {
  bodyOf,
  callsIn,
  constantNumber,
  constantTemplate,
  durationMs,
  literalsIn,
  parseArguments,
  plain,
  type Argument,
  type SwiftValue,
} from "./swift.ts"

const FILES = {
  delegator: "OpenCode/Voice/VoiceDelegator.swift",
  transcript: "OpenCode/Voice/VoiceTranscript.swift",
  live: "OpenCode/Voice/LiveProtocol.swift",
  realtime: "OpenCode/Voice/RealtimeProtocol.swift",
  voices: "OpenCode/Voice/CallVoice.swift",
  call: "OpenCode/Voice/VoiceCallClient.swift",
  work: "OpenCode/Voice/VoiceWorkClient.swift",
} as const

/** The repository this lab lives in. */
export const labRepo = resolve(import.meta.dir, "../../../..")

export type SpecSource = { kind: "worktree"; path: string } | { kind: "ref"; ref: string; repo: string }

export function describeSource(source: SpecSource) {
  return source.kind === "worktree" ? `worktree:${source.path}` : `ref:${source.ref}`
}

export function parseSource(id: string | null | undefined): SpecSource {
  if (!id || id === "default") return { kind: "worktree", path: labRepo }
  if (id.startsWith("policy:")) return policySource(id.slice(7) as PolicyID)
  if (id.startsWith("worktree:")) return { kind: "worktree", path: id.slice("worktree:".length) }
  if (id.startsWith("ref:")) return { kind: "ref", ref: id.slice(4), repo: labRepo }
  throw new Error(`Unknown spec source ${id}`)
}

function git(cwd: string, ...args: string[]) {
  const result = Bun.spawnSync(["git", "-C", cwd, ...args], { stdout: "pipe", stderr: "pipe" })
  return result.exitCode === 0 ? result.stdout.toString().trim() : undefined
}

function readFile(source: SpecSource, path: string): string {
  if (source.kind === "worktree") return readFileSync(join(source.path, path), "utf8")
  const text = git(source.repo, "show", `${source.ref}:${path}`)
  if (text === undefined) throw new Error(`git show ${source.ref}:${path} failed`)
  return text
}

/** Worktrees and branches with voice work, for the lab's source picker. */
export function listSources(): { id: string; label: string }[] {
  const out: { id: string; label: string }[] = [{ id: "default", label: `This worktree (${git(labRepo, "branch", "--show-current") || "detached"})` }]
  const porcelain = git(labRepo, "worktree", "list", "--porcelain") ?? ""
  for (const block of porcelain.split("\n\n")) {
    const path = /^worktree (.+)$/m.exec(block)?.[1]
    const branch = /^branch refs\/heads\/(.+)$/m.exec(block)?.[1]
    if (!path || path === labRepo || path.includes("/T/opencode/")) continue
    if (!existsSync(join(path, FILES.delegator))) continue
    const isMain = branch === "main"
    if (!isMain && !/voice|live|call|delegat/i.test(`${path} ${branch ?? ""}`)) continue
    out.push({ id: `worktree:${path}`, label: `${path.split("/").pop()} (${branch ?? "detached"})` })
  }
  for (const ref of ["anomaly/main", "origin/main"]) {
    if (git(labRepo, "rev-parse", "--verify", "--quiet", ref)) out.push({ id: `ref:${ref}`, label: `${ref} (committed)` })
  }
  return out
}

export function readSpec(source: SpecSource = { kind: "worktree", path: labRepo }): VoiceSpec {
  const problems: string[] = []
  const files: Record<string, string> = {}
  const src = (key: keyof typeof FILES) => {
    if (!(key in files)) files[key] = readFile(source, FILES[key])
    return files[key]!
  }
  /** Reads one value; a failure is recorded and the fallback used. */
  function read<T>(what: string, fallback: T, fn: () => T): T {
    try {
      return fn()
    } catch (error) {
      problems.push(`${what}: ${error instanceof Error ? error.message : String(error)}`)
      return fallback
    }
  }
  const text = (key: keyof typeof FILES, name: string, from?: string) =>
    read(`${FILES[key]} ${name}`, "", () => plain(constantTemplate(src(key), name, from ? src(key).indexOf(from) : 0), name))
  const number = (key: keyof typeof FILES, name: string, fallback: number, from?: string) =>
    read(`${FILES[key]} ${name}`, fallback, () => constantNumber(src(key), name, from ? src(key).indexOf(from) : 0))

  const root = source.kind === "worktree" ? source.path : source.repo
  const spec: VoiceSpec = {
    source: {
      root: describeSource(source),
      branch: source.kind === "worktree" ? git(root, "branch", "--show-current") || undefined : source.ref,
      commit: git(root, "rev-parse", "--short", source.kind === "worktree" ? "HEAD" : source.ref),
      readAt: new Date().toISOString(),
      files: FILES,
    },
    problems,
    delegator: {
      model: text("delegator", "model"),
      maxRounds: number("delegator", "maxRounds", 50),
      lastRoundNote: text("delegator", "lastRoundNote"),
      outOfRoundsReply: text("delegator", "outOfRoundsReply"),
      instructions: text("delegator", "instructions"),
      tools: read("VoiceDelegator.tools", [], () => delegatorTools(src("delegator"))),
    },
    handoff: {
      header: text("transcript", "header", "enum VoiceHandoff"),
      continuedHeader: text("transcript", "continuedHeader"),
      headerLapseSeconds: number("transcript", "headerLapse", 1800),
      genericWords: read("VoiceHandoff.genericWords", [], () => stringSet(src("transcript"), "genericWords")),
      replyLimit: number("transcript", "replyLimit", 1600),
      earlierRequestLead: text("transcript", "earlierRequestLead"),
      earlierTopicLead: text("transcript", "earlierTopicLead"),
      nothingNewToSend: text("transcript", "nothingNewToSend"),
      recentMoveWindowSeconds: number("transcript", "recentMoveWindow", 30),
    },
    instructions: {
      live: read("VoiceInstructions.buildLive", [], () => firstMultiline(src("transcript"), "static func buildLive(")),
      realtime: read("VoiceInstructions.build", [], () => firstMultiline(src("transcript"), "static func build(_ context: Context) -> String")),
      attachedTools: text("transcript", "attachedTools", "enum VoiceInstructions"),
      managedTools: text("transcript", "managedTools", "enum VoiceInstructions"),
      personalMessagesSection: text("transcript", "personalMessagesSection", "enum VoiceInstructions"),
      whatYouHearSection: text("transcript", "whatYouHearSection", "enum VoiceInstructions"),
      screenAwayPolicy: text("transcript", "screenAwayPolicy", "enum VoiceInstructions"),
      screenLookingPolicy: text("transcript", "screenLookingPolicy", "enum VoiceInstructions"),
      multitaskPolicy: text("transcript", "multitaskPolicy", "enum VoiceInstructions"),
      lookingDelegation: text("transcript", "lookingDelegation", "enum VoiceInstructions"),
      retargetPrefix: text("transcript", "retargetPrefix", "enum VoiceInstructions"),
      attachment: read("VoiceInstructions.attachment", [], () => {
        const [start, end] = bodyOf(src("transcript"), "static func attachment(")
        const literals = literalsIn(src("transcript"), start, end)
        return [find(literals, "has not started yet"), find(literals, "You are attached to the coding session")]
      }),
      retarget: read("VoiceInstructions.buildRetarget", [], () => {
        const [start, end] = bodyOf(src("transcript"), "static func buildRetarget(_ context: Context, engine: VoiceEngine)")
        const literals = literalsIn(src("transcript"), start, end)
        return [find(literals, "Otherwise nothing changes"), find(literals, "Recent messages from this session"), find(literals, "Previous voice call tail"), find(literals, "The user switched screens")]
      }),
      contextSections: read("VoiceInstructions.appendContextSections", [], () => {
        const [start, end] = bodyOf(src("transcript"), "private static func appendContextSections(")
        const literals = literalsIn(src("transcript"), start, end)
        return [find(literals, "# Session So Far"), find(literals, "# Previous Voice Call")]
      }),
      realtimeTools: read("VoiceInstructions.tools", [], () => [
        realtimeTool(src("transcript"), "delegateTool"),
        realtimeTool(src("transcript"), "endCallTool"),
      ]),
    },
    tail: {
      maxLines: number("transcript", "maxLines", 12, "struct VoiceTranscriptTail"),
      maxCharacters: number("transcript", "maxCharacters", 2000, "struct VoiceTranscriptTail"),
      omittedNote: text("transcript", "omittedNote", "struct VoiceTranscriptTail"),
    },
    live: {
      model: text("live", "defaultModel", "struct LiveSessionConfig"),
      maxCharactersPerAppend: number("live", "maxCharactersPerAppend", 1400),
      maxCommentaryChunks: number("live", "maxCommentaryChunks", 2),
      voices: read("CallVoice cases", ["marin"], () => voiceCases(src("voices"))),
      defaultVoice: read("CallVoice.default", "marin", () => /static let `default` = Self\.(\w+)/.exec(src("voices"))![1]!),
    },
    realtime: {
      model: text("realtime", "defaultModel", "struct RealtimeSessionConfig"),
      transcriptionModel: text("realtime", "transcriptionModel"),
      transcriptionLanguages: read("RealtimeSessionConfig.transcriptionLanguages", ["en"], () =>
        [.../var transcriptionLanguages = \[([^\]]*)\]/.exec(src("realtime"))![1]!.matchAll(/"([^"]+)"/g)].map((m) => m[1]!),
      ),
      turnEagerness: text("realtime", "turnEagerness"),
      voices: read("CallVoice.realtime", ["marin"], () =>
        [.../private static let realtime: Set<Self> = \[([^\]]*)\]/.exec(src("voices"))![1]!.matchAll(/\.(\w+)/g)].map((m) => m[1]!),
      ),
    },
    timing: read("VoiceCallTiming", {}, () => timing(src("call"))),
    work: {
      replyReadLimit: number("work", "replyReadLimit", 6000),
      messageReadLimit: number("work", "messageReadLimit", 12000),
      excerptLimit: number("work", "excerptLimit", 400),
    },
    notices: read("ReplyWatch.Outcome.notice", {} as VoiceSpec["notices"], () => {
      const [start, end] = bodyOf(src("work"), "func notice(for title: String) -> String")
      const literals = literalsIn(src("work"), start, end)
      return {
        replied: find(literals, "Tell the user only what's new"),
        finishedWithoutText: find(literals, "without a text reply"),
        replyUnreadable: find(literals, "couldn’t be read"),
        failed: find(literals, "stopped with an error"),
        unreachable: find(literals, "reach the OpenCode server"),
      }
    }),
  }
  return spec
}

function find(literals: Template[], marker: string): Template {
  const hit = literals.find((t) => t.some((s) => typeof s === "string" && s.includes(marker)))
  if (!hit) throw new Error(`No literal containing “${marker}”`)
  return hit
}

function firstMultiline(src: string, signature: string): Template {
  const [start, end] = bodyOf(src, signature)
  const at = src.indexOf('"""', start)
  if (at < 0 || at > end) throw new Error(`No multi-line string in ${signature}`)
  return literalsIn(src, at, end)[0]!
}

function stringSet(src: string, name: string): string[] {
  const at = src.indexOf(`${name}: Set<String> = [`)
  if (at < 0) throw new Error(`No set ${name}`)
  const close = src.indexOf("]", at)
  return [...src.slice(at, close).matchAll(/"([^"]*)"/g)].map((m) => m[1]!)
}

/** GPT-Live's voices: every case but xAI's (`CallVoice.grok`), which the lab doesn't call. */
function voiceCases(src: string): string[] {
  const [start, end] = bodyOf(src, "enum CallVoice")
  const body = src.slice(start, end)
  const grok = /private static let grok: Set<Self> = \[([^\]]*)\]/.exec(body)
  const xai = new Set(grok ? [...grok[1]!.matchAll(/\.(\w+)/g)].map((m) => m[1]!) : [])
  return [...body.matchAll(/^\s*case ([a-z, ]+)$/gm)]
    .flatMap((m) => m[1]!.split(",").map((s) => s.trim()).filter(Boolean))
    .filter((voice) => !xai.has(voice))
}

function argument(args: Argument[], label: string | number): SwiftValue | undefined {
  return typeof label === "number" ? args.filter((a) => !a.label)[label]?.value : args.find((a) => a.label === label)?.value
}

function delegatorTools(src: string): FunctionTool[] {
  const [start, end] = bodyOf(src, "static var tools")
  return callsIn(src, "function", start, end).map((args) => ({
    type: "function",
    name: String(argument(args, 0)),
    description: String(argument(args, 1)),
    strict: false,
    parameters: {
      type: "object",
      properties: (argument(args, 2) as Record<string, unknown>) ?? {},
      required: (argument(args, "required") as string[]) ?? [],
      additionalProperties: false,
    },
  }))
}

function realtimeTool(src: string, name: string): FunctionTool {
  const marker = `static let ${name} = RealtimeFunctionTool(`
  const at = src.indexOf(marker)
  if (at < 0) throw new Error(`No ${name}`)
  const { args } = parseArguments(src, at + marker.length)
  return {
    type: "function",
    name: String(argument(args, "name")),
    description: String(argument(args, "description")),
    parameters: argument(args, "parameters") as Record<string, unknown>,
  }
}

/**
 * The speech policies the lab can run, each with its own Swift source for
 * prompts, tools and timings:
 *
 *   main    the shipped rules, read from `anomaly/main` (fetched).
 *   prefix  the rules before the results fix, at 6830db79, for comparison.
 *   branch  a work-in-progress branch or worktree (VOICE_LAB_BRANCH_SOURCE,
 *           or the Settings field); it runs main's logic with its own
 *           prompts and timings until its logic changes are ported.
 *
 * The lab's own logic for main was ported from MAIN_PORTED_COMMIT
 * (src/core/live.ts, src/core/replyWatch.ts). When the shipped voice code
 * moves past it, the policy reports what changed so the port can be re-synced.
 */
export const MAIN_PORTED_COMMIT = "533b2bc4"
export const PREFIX_COMMIT = "6830db79"
/**
 * The branch commit whose voice logic the lab's `policy === "branch"` code
 * mirrors (fix/voice-steer-result, OC-268): backgrounded work's real result,
 * and the user's reply before a result. Bump it after porting newer commits.
 */
export const BRANCH_PORTED_COMMIT = "c2e19e7c"
export const VOICE_LOGIC_FILES = [FILES.call, FILES.work, "OpenCode/Voice/VoiceFeature.swift", "OpenCode/Voice/VoiceDelegatorWorkspace.swift"]
const DEFAULT_BRANCH_SOURCE = process.env.VOICE_LAB_BRANCH_SOURCE ?? `worktree:${join(labRepo, "../opencode-ios-voice-steer")}`
let branchSource = DEFAULT_BRANCH_SOURCE
let lastFetch = 0

export type PolicyID = "main" | "prefix" | "branch"

const BRANCH_VOICE_FILES = [
  "OpenCode/Voice",
  "OpenCode/Server/OpenCodeClient*.swift",
  "OpenCode/Server/ConnectionFailureDetail.swift",
  "OpenCode/Server/OpenCodePairingLink.swift",
  "OpenCode/Server/OpenCodePendingRequests.swift",
  "OpenCode/Server/OpenCodeReadCache.swift",
  "OpenCode/Server/OpenCodeToolCall.swift",
  "OpenCode/Server/OpenCodeTranscriptItem.swift",
  "OpenCode/Transcript/OpenCodeMarkdownBlock*.swift",
  "OpenCode/Transcript/TranscriptNoticeKind.swift",
]

/** A fingerprint of what `rev` changes in voice logic relative to its merge-base with main, ignoring hashes and line numbers. */
function voicePatch(root: string, rev: string): string | undefined {
  const base = git(root, "merge-base", rev, "anomaly/main")
  if (!base) return undefined
  const diff = git(root, "diff", "-U0", `${base}..${rev}`, "--", ...BRANCH_VOICE_FILES)
  if (diff === undefined) return undefined
  const normalized = diff.split("\n").filter((l) => !l.startsWith("index ") && !l.startsWith("@@")).join("\n")
  return new Bun.CryptoHasher("sha1").update(normalized).digest("hex")
}

export function setBranchSource(id: string) {
  parseSource(id)
  branchSource = id
}

/** The Swift source a policy reads its spec from. */
export function policySource(policy: PolicyID): SpecSource {
  if (policy === "prefix") return { kind: "ref", ref: PREFIX_COMMIT, repo: labRepo }
  if (policy === "branch") return parseSource(branchSource)
  return { kind: "ref", ref: "anomaly/main", repo: labRepo }
}

function fetchMain() {
  if (Date.now() - lastFetch < 60_000) return
  lastFetch = Date.now()
  git(labRepo, "fetch", "-q", "anomaly", "main")
}

export function readPolicy(policy: PolicyID) {
  if (policy === "main") fetchMain()
  const source = policySource(policy)
  const id = policy === "branch" ? branchSource : `ref:${source.kind === "ref" ? source.ref : ""}`
  try {
    const call = readFile(source, FILES.call)
    const work = readFile(source, FILES.work)
    const replyWatch: Record<string, number> = {}
    for (const m of work.matchAll(/static let (claimedResultLimit|unclaimedResultGrace): Duration = ([^\n]+)/g)) replyWatch[m[1]!] = durationMs(m[2]!)
    const root = source.kind === "worktree" ? source.path : source.repo
    const rev = source.kind === "worktree" ? "HEAD" : source.ref
    const head = git(root, "rev-parse", "--short=8", rev)
    const branch = source.kind === "worktree" ? git(root, "branch", "--show-current") : source.ref
    const info: Record<string, unknown> = { policy, source: id, branch, head, timing: timing(call), replyWatch }
    if (policy === "main") {
      info.ported = MAIN_PORTED_COMMIT
      const changed = git(root, "diff", "--stat", `${MAIN_PORTED_COMMIT}..${rev}`, "--", ...VOICE_LOGIC_FILES)
      if (changed) info.changedSincePort = changed
    }
    if (policy === "branch") {
      // What the branch changes in the voice logic relative to main: the part to port.
      const base = git(root, "merge-base", rev, "anomaly/main")
      info.commitsAhead = Number(git(root, "rev-list", "--count", `anomaly/main..${rev}`) ?? 0)
      const committed = base ? git(root, "diff", "--stat", `${base}..${rev}`, "--", ...VOICE_LOGIC_FILES) : ""
      const uncommitted = source.kind === "worktree" ? git(root, "diff", "--stat", "HEAD", "--", ...VOICE_LOGIC_FILES) : ""
      if (committed) info.voiceChanges = committed
      if (uncommitted) info.uncommittedVoiceChanges = uncommitted
      // The branch gets rebased, so compare what it changes in voice logic against main, not commit hashes.
      info.ported = BRANCH_PORTED_COMMIT
      const ported = voicePatch(root, BRANCH_PORTED_COMMIT)
      const current = voicePatch(root, rev)
      if (ported === undefined) info.changedSincePort = `can't read ${BRANCH_PORTED_COMMIT}; compare the branch's voice logic by hand`
      else if (current !== ported) info.changedSincePort = git(root, "diff", "--stat", `${base}..${rev}`, "--", ...BRANCH_VOICE_FILES) ?? "changed"
      else if (head && !head.startsWith(BRANCH_PORTED_COMMIT)) info.rebasedSincePort = true
    }
    return info
  } catch (error) {
    return { policy, source: id, error: error instanceof Error ? error.message : String(error), timing: {}, replyWatch: {} }
  }
}

/** VoiceCallTiming's defaults with `.live`'s overrides, in milliseconds. */
function timing(src: string): Record<string, number> {
  const [start, end] = bodyOf(src, "struct VoiceCallTiming")
  const body = src.slice(start, end)
  const out: Record<string, number> = {}
  for (const m of body.matchAll(/^\s*var (\w+): (Duration|TimeInterval) = ([^\n]+)$/gm)) {
    const value = m[3]!.trim()
    out[m[1]!] = m[2] === "Duration" ? durationMs(value) : Number(value.split("*").map((p) => Number(p.trim().replace(/_/g, ""))).reduce((a, b) => a * b, 1)) * 1000
  }
  const live = body.slice(body.indexOf("static var live"))
  for (const m of live.matchAll(/timing\.(\w+) = (\.[a-z]+(?:\([0-9_.]+\))?)/g)) out[m[1]!] = durationMs(m[2]!)
  return out
}
