// ReplyWatch (VoiceWorkClient.swift): results of prompts the voice side sent
// but didn't wait on, and when each is announced. Policies:
//
//   prefix  anomaly/main 6830db79, before the results fix: a result that
//           lands while any delegator request runs waits until none is.
//   main    the shipped rules, ported from 533b2bc4: it waits only for a
//           request that read its session or is waiting on it (`claimers`),
//           at most claimedResultLimit from arrival; an unclaimed one waits
//           unclaimedResultGrace. Only a running request's read counts.
//   branch  main's logic (with the branch's own timings and prompts) until a
//           work-in-progress branch's changes are ported: add them behind
//           `this.policy === "branch"`.
//
// Shared: an answer the delegator speaks covers the prompts its request read
// (no notice), a later notice of the same run says only the rest, and a
// result for an earlier request names it. Not ported: SSE settlement probes,
// wait retries, the connecting phase. To re-sync, diff `ReplyWatch.step` and
// `resolve(prompts:outcome:)` from MAIN_PORTED_COMMIT (src/server/spec.ts).
import { excerpt, collapseCodeBlocks, defersToBackgroundWork } from "./text.ts"
import { render, type VoiceSpec } from "./spec.ts"

export type Policy = "main" | "prefix" | "branch"

export type Prompt = {
  promptID: string
  sessionID: string
  title: string
  topic?: string
  turn: number
  ownReply?: string
  /** Branch: its run moved work to the background whose result isn't in; once it is, its reply is the run's answer. */
  awaitsBackground?: boolean
  afterBackground?: boolean
}

export type Outcome =
  | { kind: "replied"; reply: string }
  | { kind: "finishedWithoutText" }
  | { kind: "replyUnreadable"; reason: string }
  | { kind: "failed"; message: string }
  | { kind: "unreachable"; message: string }

type Notice = {
  promptID: string
  promptIDs: string[]
  sessionID: string
  title: string
  outcome: Outcome
  topics: string[]
  turn: number
  deferralKey?: string
  heldBy: Set<string>
}

export type Effect =
  | { type: "startWait"; prompt: Prompt }
  | { type: "cancelWatch"; promptID: string }
  | { type: "announce"; sessionID: string; promptIDs: string[]; text: string }
  /** The result as it landed (before any hold), for silent context. */
  | { type: "landed"; sessionID: string; promptIDs: string[]; title: string; outcome: Outcome }
  | { type: "cancelWireAnnouncements"; promptIDs: string[] }
  | { type: "expireDeferral"; key: string; after: number; claimed: boolean }
  | { type: "cancelDeferralExpiry"; key: string }
  | { type: "log"; text: string }

export type Event =
  | { type: "sent"; prompts: Omit<Prompt, "turn">[] }
  | { type: "waitSucceeded"; promptID: string; reply?: string }
  /** Branch: the run moved work to the background; the reply so far only says it's running. Not settled. */
  | { type: "backgroundPending"; promptID: string }
  | { type: "waitFailed"; promptID: string; outcome: Outcome }
  | { type: "delegatorStarted"; requestID: string }
  | { type: "delegatorFinished"; requestID: string; spoken?: string }
  | { type: "delegatorAnswered"; sessionID: string; reply?: string; promptIDs: string[]; requestID: string }
  | { type: "delegatorWaiting"; sessionID: string; requestID: string; isWaiting: boolean }
  | { type: "deferralExpired"; key: string; claimed: boolean }
  | { type: "ended" }

export type WatchLimits = { claimedResultLimit: number; unclaimedResultGrace: number }

export class ReplyWatch {
  watched: Prompt[] = []
  completed: { promptID: string; sessionID: string; title: string; outcome: Outcome }[] = []
  private resolved = new Set<string>()
  deferred: Notice[] = []
  delegatorReplies = new Map<string, { reply: string; promptIDs: Set<string> }>()
  delegatorsInFlight = new Set<string>()
  private pendingAnswers = new Map<string, { sessionID: string; reply?: string; promptIDs: string[] }[]>()
  private waits = new Map<string, Set<string>>()
  userTurns = 0
  live = true

  constructor(
    readonly policy: Policy,
    private readonly spec: VoiceSpec,
    private readonly limits: WatchLimits = { claimedResultLimit: 20_000, unclaimedResultGrace: 2_000 },
  ) {}

  noteUserActed() {
    this.userTurns++
  }

  step(event: Event): Effect[] {
    switch (event.type) {
      case "sent": {
        const effects: Effect[] = []
        for (const p of event.prompts) {
          if (this.watched.some((w) => w.promptID === p.promptID) || this.resolved.has(p.promptID)) continue
          const prompt = { ...p, turn: this.userTurns }
          this.watched.push(prompt)
          effects.push({ type: "log", text: `Watching “${p.title}” (${p.promptID})` }, { type: "startWait", prompt })
        }
        return effects
      }
      case "waitSucceeded": {
        const prompt = this.watched.find((w) => w.promptID === event.promptID)
        if (!prompt) return []
        prompt.ownReply = event.reply?.trim() ?? ""
        if (prompt.awaitsBackground) {
          prompt.awaitsBackground = false
          prompt.afterBackground = true
        }
        return this.resolveAnsweredRest(prompt.sessionID)
      }
      case "backgroundPending": {
        const prompt = this.watched.find((w) => w.promptID === event.promptID)
        if (!prompt) return []
        const first = !prompt.awaitsBackground
        prompt.awaitsBackground = true
        prompt.ownReply = undefined
        return [
          ...(first ? [{ type: "log", text: `“${prompt.title}” moved work to the background; waiting for its result (${prompt.promptID})` } as Effect] : []),
          ...this.resolveAnsweredRest(prompt.sessionID),
        ]
      }
      case "waitFailed": {
        const index = this.watched.findIndex((w) => w.promptID === event.promptID)
        if (index < 0) return []
        const [prompt] = this.watched.splice(index, 1)
        return [...this.resolve([prompt!], event.outcome), ...this.resolveAnsweredRest(prompt!.sessionID)]
      }
      case "delegatorStarted":
        this.delegatorsInFlight.add(event.requestID)
        return []
      case "delegatorFinished": {
        this.delegatorsInFlight.delete(event.requestID)
        this.waits.delete(event.requestID)
        const answers = this.pendingAnswers.get(event.requestID) ?? []
        this.pendingAnswers.delete(event.requestID)
        const effects: Effect[] = []
        if (event.spoken !== undefined) for (const a of answers) effects.push(...this.apply(a, event.spoken))
        if (this.policy === "prefix") {
          if (this.delegatorsInFlight.size) return effects
          const deferred = this.deferred
          this.deferred = []
          for (const n of deferred) effects.push(this.announcement(n))
          this.prune()
          return effects
        }
        const noneRunning = this.delegatorsInFlight.size === 0
        return [...effects, ...this.release((n) => n.heldBy.delete(event.requestID) || noneRunning)]
      }
      case "delegatorAnswered": {
        // Only a running request's read counts; a finished one's would never be applied.
        if (this.policy !== "prefix" && !this.delegatorsInFlight.has(event.requestID)) return []
        const list = this.pendingAnswers.get(event.requestID) ?? []
        list.push({ sessionID: event.sessionID, reply: event.reply, promptIDs: event.promptIDs })
        this.pendingAnswers.set(event.requestID, list)
        return this.policy !== "prefix" ? this.claim(event.sessionID, event.requestID) : []
      }
      case "delegatorWaiting": {
        if (this.policy === "prefix" || !this.delegatorsInFlight.has(event.requestID)) return []
        if (event.isWaiting) {
          const set = this.waits.get(event.requestID) ?? new Set()
          set.add(event.sessionID)
          this.waits.set(event.requestID, set)
          return this.claim(event.sessionID, event.requestID)
        }
        this.waits.get(event.requestID)?.delete(event.sessionID)
        if (this.pendingAnswers.get(event.requestID)?.some((a) => a.sessionID === event.sessionID)) return []
        return this.release((n) => n.sessionID === event.sessionID && n.heldBy.delete(event.requestID))
      }
      case "deferralExpired": {
        const index = this.deferred.findIndex((n) => n.deferralKey === event.key)
        if (index < 0 || !(event.claimed || this.deferred[index]!.heldBy.size === 0)) return []
        const [notice] = this.deferred.splice(index, 1)
        const effect = this.announcement(notice!)
        this.prune()
        return [{ type: "log", text: `${event.claimed ? "Claimed result limit" : "Unclaimed grace"} ran out for “${notice!.title}”` }, effect]
      }
      case "ended": {
        const effects: Effect[] = this.watched.map((w) => ({ type: "cancelWatch", promptID: w.promptID }) as Effect)
        for (const n of this.deferred) if (n.deferralKey) effects.push({ type: "cancelDeferralExpiry", key: n.deferralKey })
        this.live = false
        this.watched = []
        this.deferred = []
        this.delegatorReplies.clear()
        this.delegatorsInFlight.clear()
        this.pendingAnswers.clear()
        this.waits.clear()
        return effects
      }
    }
  }

  /** Running requests that read this session or are waiting on it (fix). */
  claimers(sessionID: string) {
    return new Set(
      [...this.delegatorsInFlight].filter((r) => this.waits.get(r)?.has(sessionID) || this.pendingAnswers.get(r)?.some((a) => a.sessionID === sessionID)),
    )
  }

  private claim(sessionID: string, requestID: string): Effect[] {
    if (!this.delegatorsInFlight.has(requestID)) return []
    const effects: Effect[] = []
    for (const n of this.deferred) {
      if (n.sessionID !== sessionID) continue
      const wasClaimed = n.heldBy.size > 0
      n.heldBy.add(requestID)
      // Claimed within its grace: spoken at most claimedResultLimit after it arrived.
      if (!wasClaimed && n.deferralKey) effects.push({ type: "expireDeferral", key: n.deferralKey, after: this.limits.claimedResultLimit - this.limits.unclaimedResultGrace, claimed: true })
    }
    return effects
  }

  private release(releases: (n: Notice) => boolean): Effect[] {
    const effects: Effect[] = []
    const kept: Notice[] = []
    for (const n of this.deferred) {
      const go = releases(n) && [...n.heldBy].every((r) => !this.delegatorsInFlight.has(r))
      if (!go) {
        kept.push(n)
        continue
      }
      if (n.deferralKey) effects.push({ type: "cancelDeferralExpiry", key: n.deferralKey })
      effects.push(this.announcement(n))
    }
    this.deferred = kept
    this.prune()
    return effects
  }

  private apply(answer: { sessionID: string; reply?: string; promptIDs: string[] }, spoken: string): Effect[] {
    const effects: Effect[] = []
    const trimmed = answer.reply?.trim() ?? ""
    const outcome: Outcome = trimmed ? { kind: "replied", reply: trimmed } : { kind: "finishedWithoutText" }
    const answered = new Set(answer.promptIDs)
    const matching = this.watched.filter((w) => answered.has(w.promptID))
    this.watched = this.watched.filter((w) => !answered.has(w.promptID))
    const unspoken = new Set([
      ...this.watched.filter((w) => w.sessionID === answer.sessionID).map((w) => w.promptID),
      ...this.deferred.filter((n) => n.sessionID === answer.sessionID).flatMap((n) => n.promptIDs),
    ])
    for (const id of answered) unspoken.delete(id)
    const told = spoken.trim()
    if (told && unspoken.size) this.delegatorReplies.set(answer.sessionID, { reply: excerpt(told, 300), promptIDs: unspoken })
    for (const p of matching) {
      this.resolved.add(p.promptID)
      this.completed.push({ promptID: p.promptID, sessionID: p.sessionID, title: p.title, outcome })
      effects.push({ type: "cancelWatch", promptID: p.promptID }, { type: "log", text: `Notice suppressed for “${p.title}” (the delegator's answer covered it)` })
    }
    const covered = (n: Notice) => n.promptIDs.every((id) => answered.has(id))
    for (const n of this.deferred.filter(covered)) {
      if (n.deferralKey) effects.push({ type: "cancelDeferralExpiry", key: n.deferralKey })
      effects.push({ type: "log", text: `Held notice suppressed for “${n.title}” (the delegator's answer covered it)` })
    }
    this.deferred = this.deferred.filter((n) => !covered(n)).map((n) => removing(n, answered))
    if (answer.promptIDs.length) effects.push({ type: "cancelWireAnnouncements", promptIDs: answer.promptIDs })
    effects.push(...this.resolveAnsweredRest(answer.sessionID))
    this.prune()
    return effects
  }

  private resolveRun(sessionID: string): Effect[] {
    const run = this.watched.filter((w) => w.sessionID === sessionID && !w.awaitsBackground && w.ownReply !== undefined)
    if (!run.length) return []
    this.watched = this.watched.filter((w) => !(w.sessionID === sessionID && !w.awaitsBackground && w.ownReply !== undefined))
    // Branch: after backgrounded work's result, that reply is the answer and interim deferral placeholders are dropped, while independent replies are kept.
    const answer = [...run].reverse().find((p) => p.afterBackground)?.ownReply
    if (answer !== undefined) {
      const parts: string[] = []
      for (const p of run) {
        const text = p.ownReply ?? ""
        if (!text) continue
        if (!p.afterBackground && defersToBackgroundWork(text)) continue
        if (!parts.includes(text) && !(text !== answer && answer.includes(text))) parts.push(text)
      }
      if (!parts.length && answer) parts.push(answer)
      const joined = parts.join("\n\n")
      return this.resolve(run, joined ? { kind: "replied", reply: joined } : { kind: "finishedWithoutText" })
    }
    const final = run.at(-1)?.ownReply ?? ""
    const parts: string[] = []
    for (const p of run.slice(0, -1)) {
      const text = p.ownReply
      if (text && !final.includes(text) && !parts.includes(text)) parts.push(text)
    }
    const text = [...parts, final].filter(Boolean).join("\n\n")
    return this.resolve(run, text ? { kind: "replied", reply: text } : { kind: "finishedWithoutText" })
  }

  private resolveAnsweredRest(sessionID: string): Effect[] {
    const rest = this.watched.filter((w) => w.sessionID === sessionID && !w.awaitsBackground)
    if (!rest.length || !rest.every((w) => w.ownReply !== undefined)) return []
    const hasPendingBackground = this.watched.some((w) => w.sessionID === sessionID && w.awaitsBackground)
    if (hasPendingBackground && (rest.some((w) => w.afterBackground) || rest.every((w) => defersToBackgroundWork(w.ownReply ?? "")))) {
      return []
    }
    return this.resolveRun(sessionID)
  }

  private resolve(prompts: Prompt[], outcome: Outcome): Effect[] {
    const prompt = prompts.at(-1)
    if (!prompt) return []
    const effects: Effect[] = []
    for (const p of prompts) {
      this.resolved.add(p.promptID)
      this.completed.push({ promptID: p.promptID, sessionID: p.sessionID, title: p.title, outcome })
      effects.push({ type: "cancelWatch", promptID: p.promptID })
    }
    effects.push({ type: "landed", sessionID: prompt.sessionID, promptIDs: prompts.map((p) => p.promptID), title: prompt.title, outcome })
    const notice: Notice = {
      promptID: prompt.promptID,
      promptIDs: prompts.map((p) => p.promptID),
      sessionID: prompt.sessionID,
      title: prompt.title,
      outcome,
      topics: prompts.map((p) => p.topic ?? untitledTopic(p.title)),
      turn: Math.min(...prompts.map((p) => p.turn)),
      heldBy: new Set(),
    }
    if (!this.live) return [...effects, { type: "log", text: `Notice dropped for “${prompt.title}” (call ended)` }]
    if (this.delegatorsInFlight.size) {
      if (this.policy === "prefix") {
        this.deferred.push(notice)
        effects.push({ type: "log", text: `Result from “${prompt.title}” held until no delegator request is running` })
      } else {
        notice.deferralKey = notice.promptID
        notice.heldBy = this.claimers(notice.sessionID)
        this.deferred.push(notice)
        const claimed = notice.heldBy.size > 0
        effects.push(
          { type: "log", text: `Result from “${prompt.title}” held ${claimed ? `for the request that read it (≤${this.limits.claimedResultLimit / 1000} s)` : `in its grace (${this.limits.unclaimedResultGrace / 1000} s)`}` },
          { type: "expireDeferral", key: notice.promptID, after: claimed ? this.limits.claimedResultLimit : this.limits.unclaimedResultGrace, claimed },
        )
      }
      return effects
    }
    effects.push(this.announcement(notice))
    this.prune()
    return effects
  }

  private announcement(n: Notice): Effect {
    let alreadyTold: string | undefined
    const told = this.delegatorReplies.get(n.sessionID)
    if (told && n.promptIDs.some((id) => told.promptIDs.has(id))) {
      alreadyTold = told.reply
      for (const id of n.promptIDs) told.promptIDs.delete(id)
    }
    let text = noticeText(this.spec, n.outcome, n.title, n.topics, alreadyTold)
    if (this.userTurns > n.turn && !text.startsWith(this.spec.handoff.earlierRequestLead)) {
      // Several topics are already named in the notice.
      const topic = n.topics.length === 1 && n.topics[0] !== untitledTopic(n.title) ? n.topics[0] : undefined
      text = this.spec.handoff.earlierRequestLead + (topic === undefined ? "" : `${this.spec.handoff.earlierTopicLead}${topic}”. `) + text
    }
    return { type: "announce", sessionID: n.sessionID, promptIDs: n.promptIDs, text }
  }

  private prune() {
    const pending = new Set([...this.watched.map((w) => w.promptID), ...this.deferred.flatMap((n) => n.promptIDs)])
    for (const [id, told] of this.delegatorReplies) if (![...told.promptIDs].some((p) => pending.has(p))) this.delegatorReplies.delete(id)
  }
}

function untitledTopic(title: string) {
  return `an earlier request in “${title}”`
}

function removing(n: Notice, answered: Set<string>): Notice {
  const kept = n.promptIDs.map((id, i) => [id, i] as const).filter(([id]) => !answered.has(id))
  if (!kept.length || kept.length === n.promptIDs.length) return n
  return {
    ...n,
    promptIDs: kept.map(([id]) => id),
    topics: n.topics.length === n.promptIDs.length ? kept.map(([, i]) => n.topics[i]!) : n.topics,
    promptID: kept.at(-1)![0],
  }
}

/** `Outcome.notice(for:answering:alreadyTold:)`, from the Swift templates. */
export function noticeText(spec: VoiceSpec, outcome: Outcome, title: string, topics: string[], alreadyTold?: string) {
  let bounded = ""
  if (outcome.kind === "replied") {
    const cleaned = collapseCodeBlocks(outcome.reply.trim())
    bounded = cleaned.length > spec.handoff.replyLimit ? cleaned.slice(0, spec.handoff.replyLimit) + "…" : cleaned
  }
  const base = render(spec.notices[outcome.kind], {
    title,
    bounded,
    reason: outcome.kind === "replyUnreadable" ? outcome.reason : "",
    message: outcome.kind === "failed" || outcome.kind === "unreachable" ? outcome.message : "",
  })
  if (topics.length <= 1 && alreadyTold === undefined) return base
  let lead = ""
  if (topics.length > 1) lead += `This one reply answers ${topics.length} earlier requests: ${topics.map((t) => `“${t}”`).join(", ")}. `
  if (alreadyTold !== undefined) lead += `You already told the user part of it: “${alreadyTold}”. Say only what they haven't heard yet. `
  return lead + base
}
