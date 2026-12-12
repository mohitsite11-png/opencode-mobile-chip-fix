// LiveCallCoordinator (VoiceCallClient.swift), for one GPT-Live session over
// the lab server's WebSocket relay. Ported: utterance grouping, the
// delegation settle and acknowledgement wait, silent-frame gating, the quiet
// gate holding every append, a delegation's answer gate, and announcements
// held until the conversation is idle. Not ported: standby rotation and
// reconnects (a dropped socket ends the call).
import { fromBase64, summarize, toBase64, type AppendKind, type AppendRecord, type AudioSink, type CoordinatorHooks, type SocketFactory } from "./call-types.ts"
import { QuietGate } from "./gates.ts"
import type { Policy } from "./replyWatch.ts"
import type { VoiceSpec } from "./spec.ts"
import { chunks, claimsUnstartedWork, commentaryChunks, excerpt, hasSpeechEnergy, hasWords, MicSpeechDetector } from "./text.ts"

export type LiveConfig = { model: string; voice: string; instructions: string }

type Utterance = { id: string; raw: string; start?: number; end?: number; startedAt: number; delegated: boolean }
type Pending = {
  record: AppendRecord
  answer?: { readyAt: number; delegatedAt?: number }
  promptIDs?: string[]
  origin?: string
}

const SPEECH_HANGOVER_MS = 300
const ANNOUNCEMENT_MAX_HOLD = 120_000

export class LiveCoordinator {
  private socket?: WebSocket
  private ready = false
  private finished = false
  private muted = false
  private seq = 0
  private userNumber = 1
  private assistantNumber = 1
  private currentUser?: Utterance
  private currentAssistant?: Utterance
  private assistantSettle?: ReturnType<typeof setTimeout>
  private pendingDelegations = new Map<string, ReturnType<typeof setTimeout>>()
  private offsets = new Map<string, number | undefined>()
  private acknowledgements = new Map<string, { offset?: number; utteranceID?: string; deadline?: ReturnType<typeof setTimeout> }>()
  private seen = new Set<string>()
  private open = new Set<string>()
  private synthetic = new Set<string>()
  private delegatedAt = new Map<string, number>()
  private lastDelegatedAt?: number
  private lastUserWordsAt?: number
  private firstUndeliveredUserWordsAt?: number
  private firstUndeliveredUserStartMs?: number
  private lastSynthesizedDelegationAt?: number
  private lastSynthesizedOffsetMs?: number
  private lastSynthesizedUserUtteranceID?: string
  private micSpeechDetector = new MicSpeechDetector()
  private lastCommentarySentAt?: number
  /** main: when a delegation's answer last reached the voice agent. */
  private answerDeliveredAt?: number
  /** fix: the voice agent speaking a delegation's answer, which results don't cut off. */
  /** Branch (12d0612d): the voice agent's reply to the user's latest words, when they last spoke, when that speech began, and when it paused. */
  private replyToUser?: { userSpokeAt: number; startedAt: number; pausedAt?: number }
  private lastReplyUserSpokeAt?: number
  private answerSpeech?: { state: "awaiting"; since: number } | { state: "speaking"; sentAt: number } | { state: "paused"; at: number; sentAt: number }
  private audioPlaying = false
  private hangover = 0
  readonly gate: QuietGate
  private quietAppends: Pending[] = []
  private quietTimer?: ReturnType<typeof setTimeout>
  private idleAnnouncements: Pending[] = []
  private idleTimer?: ReturnType<typeof setTimeout>
  private undelivered: Pending[] = []
  /** Milliseconds of call time at GPT-Live's audio zero, for the timeline. */
  offset = 0

  constructor(
    private readonly spec: VoiceSpec,
    private readonly timing: Record<string, number>,
    private readonly hooks: CoordinatorHooks,
    private readonly audio: AudioSink,
    private readonly socketFactory: SocketFactory,
    private readonly clock: () => number = () => performance.now(),
    /** When results speak: see src/core/replyWatch.ts for the two policies. */
    readonly policy: Policy = "main",
  ) {
    this.gate = new QuietGate(
      timing.liveAppendQuiet ?? 900,
      timing.liveAppendReplyWait ?? 1500,
      timing.liveAppendMaxHold ?? 5000,
      450,
      timing.liveUserSilence ?? 1200,
      timing.liveMicTranscriptLeash ?? 2000,
      timing.liveUserSpeechMaxHold ?? 20_000,
    )
  }

  private t(name: string, fallback: number) {
    return this.timing[name] ?? fallback
  }

  start(config: LiveConfig) {
    const socket = this.socketFactory("/openai/live")
    this.socket = socket
    socket.onopen = () =>
      this.send({
        type: "session.start",
        event_id: "event_start",
        session: {
          model: config.model,
          instructions: config.instructions,
          audio: { output: { voice: config.voice }, format: { type: "audio/pcm", rate: 24000 } },
          delegation: { type: "client" },
        },
      })
    socket.onmessage = (message) => {
      let event: any
      try {
        event = JSON.parse(String(message.data))
      } catch {
        return
      }
      this.hooks.wire("in", summarize(event))
      this.handle(event)
    }
    socket.onclose = (event) => {
      if (this.finished) return
      this.finish(this.ready ? `The voice connection closed (${event.code}${event.reason ? `: ${event.reason}` : ""}).` : `Couldn’t start the call (${event.reason || event.code}).`)
    }
  }

  private send(event: Record<string, unknown>) {
    if (this.socket?.readyState !== WebSocket.OPEN) return false
    this.socket.send(JSON.stringify(event))
    if (event.type !== "session.input_audio.append") this.hooks.wire("out", event)
    return true
  }

  sendAudio(pcm: Int16Array) {
    if (!this.ready) return
    if (this.policy === "branch" && !this.muted && !this.audioPlaying && !this.gate.assistantSpeaking) {
      const now = this.clock()
      const withinReplyStart = this.replyToUser !== undefined && now - this.replyToUser.startedAt < this.t("liveAppendReplyWait", 1500)
      const adaptsUpward = !this.gate.hasActiveCorroboratedUserTurn(now, withinReplyStart)
      if (this.micSpeechDetector.observe(pcm, adaptsUpward) && this.gate.noteUserMicEnergy(now, withinReplyStart)) {
        this.alignReplyToUser(now)
      }
    }
    // Muted, zeroed frames keep GPT-Live's timeline advancing so results can still be spoken.
    this.send({ type: "session.input_audio.append", audio: toBase64(this.muted ? new Int16Array(pcm.length) : pcm) })
  }

  setMuted(muted: boolean) {
    this.muted = muted
    if (this.policy === "branch" && muted) {
      this.gate.noteUserTurnEnded()
      this.rescheduleHeldFlushes()
    }
    if (this.ready) this.send({ type: muted ? "session.input_audio.mute" : "session.input_audio.unmute", event_id: this.nextID(muted ? "mute" : "unmute") })
  }

  /** New instructions mid-call: GPT-Live gets the delta as an append. */
  updateInstructions(text: string, role: AppendRecord["role"] = "retarget") {
    for (const chunk of chunks(text, this.spec.live.maxCharactersPerAppend)) this.sendAppend(this.pending("instructions", null, chunk, role))
  }

  noteProgress(callID: string, text: string) {
    const delegationID = callID === "" ? null : this.open.has(callID) ? callID : null
    if (callID && !this.open.has(callID) && !this.synthetic.has(callID)) return
    for (const chunk of chunks(text, this.spec.live.maxCharactersPerAppend)) {
      const p = this.pending("thinking", delegationID, chunk, "progress")
      p.origin = callID || undefined
      this.sendAppend(p)
    }
  }

  /** A result nobody waits on in this turn: spoken once the conversation is idle. */
  announce(text: string, promptIDs: string[] = []) {
    const now = this.clock()
    for (const chunk of chunks(text, this.spec.live.maxCharactersPerAppend)) {
      const p = this.pending("commentary", null, chunk, "announcement")
      p.promptIDs = promptIDs
      p.record.queuedAt = now
      this.idleAnnouncements.push(p)
      this.hooks.append(p.record)
    }
    const delay = this.idleDelay(now)
    if (delay !== undefined) {
      this.hooks.marker(
        this.policy === "prefix"
          ? `Held notice until the conversation is idle (${Math.round(delay)}ms): ${excerpt(text, 120)}`
          : `Held notice so it doesn't cut off speech (${Math.round(delay)}ms, ${this.gate.holdReason(now)}): ${excerpt(text, 120)}`,
      )
      this.scheduleIdleFlush()
    } else this.flushIdle()
  }

  /**
   * Experiment, not in the app: a result as silent context the moment it
   * lands (`session.thinking.append`, no delegation), ahead of its spoken
   * announcement. Sent at once, not held for quiet: that's what's tested.
   */
  silentContext(text: string) {
    for (const chunk of chunks(text, this.spec.live.maxCharactersPerAppend)) this.deliver(this.pending("thinking", null, chunk, "silent"))
  }

  cancelPendingAnnouncements(promptIDs: string[]) {
    const answered = new Set(promptIDs)
    const remove = (p: Pending) => p.record.kind === "commentary" && p.record.delegationID === null && !!p.promptIDs?.length && p.promptIDs.every((id) => answered.has(id))
    let removed = 0
    for (const list of [this.quietAppends, this.idleAnnouncements, this.undelivered]) {
      for (let i = list.length - 1; i >= 0; i--) {
        if (remove(list[i]!)) {
          list[i]!.record.status = "dropped"
          list[i]!.record.note = "answered by delegator"
          this.hooks.append(list[i]!.record)
          list.splice(i, 1)
          removed++
        }
      }
    }
    if (removed) this.hooks.marker(`Suppressed held notice for ${promptIDs.join(", ")} (answered by delegator)`)
    if (!this.quietAppends.length) this.clearQuietHold()
  }

  completeFunction(callID: string, output: string) {
    const isSynthetic = this.synthetic.delete(callID)
    const known = this.open.delete(callID) || isSynthetic
    const answer = { readyAt: this.clock(), delegatedAt: this.delegatedAt.get(callID) }
    this.delegatedAt.delete(callID)
    // Its progress notes still held would now say less than the answer.
    for (const list of [this.quietAppends, this.undelivered]) {
      for (let i = list.length - 1; i >= 0; i--) {
        const p = list[i]!
        if (p.record.kind === "thinking" && p.origin === callID) {
          p.record.status = "dropped"
          p.record.note = "superseded by its answer"
          this.hooks.append(p.record)
          list.splice(i, 1)
        }
      }
    }
    if (!this.quietAppends.length) this.clearQuietHold()
    const parts = commentaryChunks(output, this.spec)
    if (!parts.length) return
    if (!known || !this.ready) {
      parts.forEach((chunk, i) => {
        const p = this.pending("commentary", null, i === 0 ? `Result of an earlier request, made before the call moved to this connection: ${chunk}` : chunk, "answer")
        p.answer = answer
        this.sendAppend(p)
      })
      return
    }
    const wireID = isSynthetic ? null : callID
    for (const chunk of parts) {
      const p = this.pending("commentary", wireID, chunk, "answer")
      p.answer = answer
      this.sendAppend(p)
    }
  }

  end() {
    if (this.socket?.readyState === WebSocket.OPEN) this.send({ type: "session.close", event_id: "event_close" })
    this.finish()
  }

  // MARK: Appends

  private nextID(prefix: string) {
    return `${prefix}_${++this.seq}`
  }

  private pending(kind: AppendKind, delegationID: string | null, content: string, role?: AppendRecord["role"]): Pending {
    return { record: { id: this.nextID(kind), kind, delegationID, content, queuedAt: this.clock(), status: "held", role } }
  }

  private sendAppend(p: Pending) {
    if (this.quietAppends.length || this.quietDelay(p.answer) !== undefined) {
      const now = this.clock()
      this.gate.noteHeld(now)
      p.record.queuedAt = now
      p.record.status = "held"
      p.record.reason = this.gate.holdReason(now)
      this.quietAppends.push(p)
      this.hooks.append(p.record)
      if (p.record.kind === "commentary") {
        const delay = this.quietDelay()
        if (delay !== undefined) this.hooks.marker(`Held notice (${Math.round(delay)}ms quiet gate, ${p.record.reason}): ${excerpt(p.record.content, 120)}`)
      }
      this.scheduleQuietFlush(true)
      return
    }
    this.deliver(p)
  }

  private quietDelay(answer?: Pending["answer"]): number | undefined {
    if ((this.timing.liveAppendQuiet ?? 900) <= 0 || this.finished) return undefined
    const now = this.clock()
    const a = this.quietAppends.find((p) => p.answer)?.answer ?? answer
    if (!a) return this.gate.delay(now)
    const wait = this.gate.answerDelay(now, a.readyAt, this.isPressed(a), this.t("liveAnswerPressedHold", 2500))
    // Like any result, it never waits on the voice agent's speech without end.
    if (this.policy === "prefix" || wait === undefined) return wait
    return this.limited(wait, now - a.readyAt, now, true, a.readyAt)
  }

  // MARK: Shipped rules: results speak promptly (VoiceCallClient.swift, ported from 533b2bc4)
  //
  // The app's FIFO send slot (`acquireSendSlot`, `sendBatch`) needs no port:
  // a browser WebSocket send never suspends, so every batch here (an
  // answer's chunks, held appends, results) already goes out whole and in
  // order. Sessions are never replaced mid-call in the lab (no rotation), so
  // the slot's session-change handoff has nothing to do either.

  /**
   * `wait`, no further than `liveResultMaxHold` from when the hold began,
   * except for what always holds whatever that began: the user's own speech,
   * and a delegation's answer about to be or being spoken, on its own clock
   * from when it was sent (`answerProtection`).
   */
  private limited(wait: number, heldFor: number, now: number, isAnswer = false, heldSince?: number): number | undefined {
    let result = wait
    const limit = this.t("liveResultMaxHold", 5000)
    if (limit > 0) result = Math.min(result, Math.max(0, limit - heldFor))
    if (this.policy === "branch" && this.gate.isUserSpeechHoldCapped(now, heldSince)) {
      result = 0
    } else {
      const userHold = this.gate.userSpeechHold(now, !isAnswer && this.policy === "branch", heldSince)
      if (userHold !== undefined) result = Math.max(result, userHold)
    }
    const protection = this.answerProtection(now)
    if (protection !== undefined) result = Math.max(result, protection)
    return result > 0 ? result : undefined
  }

  /** How long a delegation's answer still holds what would cut it off: its start, then its speech and short pauses, until `liveAnswerSpeakingHold` after it was sent. */
  private answerProtection(now: number): number | undefined {
    const a = this.answerSpeech
    if (!a) return undefined
    if (a.state === "awaiting") {
      const start = this.answerStartDelay(now)
      if (start === undefined && this.policy === "branch") this.answerSpeech = undefined
      return start
    }
    const quiet = this.t("liveAppendQuiet", 900)
    const hold = this.t("liveAnswerSpeakingHold", 15_000)
    let left: number
    if (a.state === "speaking") {
      if (!this.gate.assistantSpeaking) return undefined
      left = Math.min(quiet, hold - (now - a.sentAt))
    } else left = Math.min(quiet - (now - a.at), hold - (now - a.sentAt))
    if (left <= 0 && this.policy === "branch") {
      this.answerSpeech = undefined
      return undefined
    }
    return left > 0 ? left : undefined
  }

  private answerStartDelay(now: number) {
    if (this.answerSpeech?.state !== "awaiting") return undefined
    const left = this.t("liveAnswerStartWait", 1200) - (now - this.answerSpeech.since)
    return left > 0 ? left : undefined
  }

  private noteAnswerDelivered(now: number) {
    this.answerDeliveredAt = now
    this.answerSpeech = this.t("liveAnswerStartWait", 1200) > 0 ? { state: "awaiting", since: now } : undefined
  }

  private alignReplyToUser(now: number) {
    if (this.policy !== "branch" || !this.replyToUser) return
    if (now - this.replyToUser.startedAt < this.t("liveAppendReplyWait", 1500)) {
      this.replyToUser.userSpokeAt = now
      if (this.replyToUser.pausedAt !== undefined) this.replyToUser.pausedAt = now
      this.lastReplyUserSpokeAt = now
    }
  }

  /**
   * The voice agent started or stopped speaking, or (`frame`) a frame of its
   * speech arrived. Speech arriving while an answer is awaited is that
   * answer, even right after earlier speech the append cut off; a pause
   * shorter than `liveAppendQuiet` is part of it; anything else ends it.
   */
  private noteAssistantSpeech(speaking: boolean, frame = false) {
    const now = this.clock()
    const changed = speaking !== this.gate.assistantSpeaking
    this.gate.noteAssistantSpeaking(speaking, now)
    const hold = Math.max(this.t("liveResultMaxHold", 5000), this.t("liveAnswerSpeakingHold", 15_000))
    const quiet = this.t("liveAppendQuiet", 900)
    if (this.replyToUser) {
      if (now - this.replyToUser.startedAt >= hold) {
        this.replyToUser = undefined
      } else if (this.replyToUser.pausedAt !== undefined) {
        const userSpokeAfterPause = this.gate.lastUserSpeechAt !== undefined && this.gate.lastUserSpeechAt > this.replyToUser.pausedAt
        if (now - this.replyToUser.pausedAt >= quiet || userSpokeAfterPause) {
          this.replyToUser = undefined
        }
      }
    }
    if (speaking && changed) {
      if (this.replyToUser) {
        this.replyToUser.pausedAt = undefined
      } else {
        const spoke = this.gate.lastUserSpeechAt
        if (spoke !== undefined && this.lastReplyUserSpokeAt !== spoke) {
          this.replyToUser = { userSpokeAt: spoke, startedAt: now }
          this.lastReplyUserSpokeAt = spoke
        }
      }
    } else if (!speaking && changed && this.replyToUser) {
      this.replyToUser.pausedAt = now
    }
    const a = this.answerSpeech
    if (speaking && (changed || frame) && a?.state === "awaiting") {
      this.answerSpeech = this.answerStartDelay(now) !== undefined ? { state: "speaking", sentAt: a.since } : undefined
      return
    }
    if (!changed) return
    if (a?.state === "awaiting" && this.answerStartDelay(now) === undefined) this.answerSpeech = undefined
    else if (a?.state === "speaking" && !speaking) this.answerSpeech = { state: "paused", at: now, sentAt: a.sentAt }
    else if (a?.state === "paused" && speaking) this.answerSpeech = now - a.at < quiet ? { state: "speaking", sentAt: a.sentAt } : undefined
    if (this.policy === "branch" && !speaking) this.rescheduleHeldFlushes()
  }

  private rescheduleHeldFlushes() {
    if (this.quietAppends.length) this.scheduleQuietFlush(true)
    if (this.idleAnnouncements.length) this.scheduleIdleFlush(0, true)
  }

  /** Shipped: held only so an append doesn't cut off speech; the voice agent's speech holds it at most `liveResultMaxHold` from arrival. */
  private announcementDelay(now: number): number | undefined {
    const oldest = this.idleAnnouncements[0]?.record.queuedAt
    if (this.finished || this.t("liveAppendQuiet", 900) <= 0 || oldest === undefined) return undefined
    let wait = 0
    if (this.quietAppends.length || this.pendingDelegations.size || this.acknowledgements.size) wait = 200
    const quiet = this.gate.delay(now)
    if (quiet !== undefined) wait = Math.max(wait, quiet)
    // Branch (08274808): the limit counts from the user's last words when later, so the reply to what they said comes first.
    const since = this.policy === "branch" ? Math.max(oldest, this.gate.lastUserSpeechAt ?? oldest) : oldest
    const held = this.limited(wait, now - since, now, false, oldest)
    if (this.policy !== "branch") return held
    const reply = this.replyProtection(oldest, now)
    return reply === undefined ? held : Math.max(held ?? 0, reply)
  }

  /**
   * Branch (12d0612d): a result held since before the voice agent began
   * replying to the user's latest words waits while that reply is spoken,
   * through pauses shorter than `liveAppendQuiet`, up to
   * `liveAnswerSpeakingHold` after the reply began. One that lands mid-reply
   * gets only the usual limit.
   */
  private replyProtection(oldest: number, now: number): number | undefined {
    const reply = this.replyToUser
    if (!reply) return undefined
    const quiet = this.t("liveAppendQuiet", 900)
    const hold = Math.max(this.t("liveResultMaxHold", 5000), this.t("liveAnswerSpeakingHold", 15_000))
    if (now - reply.startedAt >= hold) {
      this.replyToUser = undefined
      return undefined
    }
    if (reply.pausedAt !== undefined && now - reply.pausedAt >= quiet) {
      this.replyToUser = undefined
      return undefined
    }
    if (reply.userSpokeAt !== this.gate.lastUserSpeechAt || oldest >= reply.startedAt) return undefined
    let left: number
    if (reply.pausedAt !== undefined) {
      left = Math.min(quiet - (now - reply.pausedAt), hold - (now - reply.startedAt))
    } else {
      if (!this.gate.assistantSpeaking) return undefined
      left = Math.min(quiet, hold - (now - reply.startedAt))
    }
    return left > 0 ? left : undefined
  }

  private isPressed(a: NonNullable<Pending["answer"]>) {
    if (a.delegatedAt === undefined || this.lastUserWordsAt === undefined) return false
    if (this.lastUserWordsAt - a.delegatedAt <= this.t("liveAnswerPressedAfter", 1000)) return false
    return this.lastDelegatedAt === undefined || this.lastDelegatedAt <= this.lastUserWordsAt
  }

  private scheduleQuietFlush(restart = false) {
    if (this.quietTimer && !restart) return
    clearTimeout(this.quietTimer)
    const step = () => {
      this.quietTimer = undefined
      const delay = this.quietDelay()
      if (delay !== undefined) {
        this.quietTimer = setTimeout(step, delay)
        return
      }
      this.gate.clearHold()
      const held = this.quietAppends
      this.quietAppends = []
      for (const p of held) this.deliver(p)
    }
    this.quietTimer = setTimeout(step, this.quietDelay() ?? 0)
  }

  private clearQuietHold() {
    this.gate.clearHold()
    clearTimeout(this.quietTimer)
    this.quietTimer = undefined
  }

  private deliver(p: Pending) {
    if (this.finished) return
    if (!this.ready) {
      p.record.delegationID = null
      p.record.status = "undelivered"
      this.undelivered.push(p)
      this.hooks.append(p.record)
      return
    }
    const now = this.clock()
    if (p.answer) this.noteAnswerDelivered(now)
    const r = p.record
    const sent = this.send({ type: `session.${r.kind}.append`, event_id: this.nextID(r.kind), delegation_id: r.delegationID, content: r.content })
    if (!sent) {
      r.status = "undelivered"
      r.delegationID = null
      this.undelivered.push(p)
      this.hooks.append(r)
      return
    }
    r.sentAt = now
    r.status = "sent"
    if (r.kind === "commentary") this.lastCommentarySentAt = now
    r.assistantSpeakingAtSend = this.gate.assistantSpeaking
    r.userSpokeAgoMs = this.gate.lastUserSpeechAt === undefined ? undefined : Math.round(now - this.gate.lastUserSpeechAt)
    const held = (now - r.queuedAt) / 1000
    let note = `Sent ${r.kind} to the voice agent · held ${held.toFixed(1)} s`
    if (this.gate.assistantSpeaking) note += " · while it was speaking"
    else if (this.gate.lastAssistantSpeechAt !== undefined) note += ` · it last spoke ${((now - this.gate.lastAssistantSpeechAt) / 1000).toFixed(1)} s before`
    if (this.audioPlaying) note += " · while its audio played"
    r.note = note
    this.hooks.append(r)
    this.hooks.marker(note)
  }

  // MARK: Idle announcements

  private idleDelay(now: number): number | undefined {
    if (this.policy !== "prefix") return this.announcementDelay(now)
    if (this.finished) return undefined
    const oldest = this.idleAnnouncements[0]?.record.queuedAt
    if (oldest !== undefined && now - oldest >= ANNOUNCEMENT_MAX_HOLD) return undefined
    const quiet = this.quietDelay()
    if (quiet !== undefined) return quiet
    const poll = 200
    if (this.quietAppends.length) return poll
    if (this.open.size || this.pendingDelegations.size || this.acknowledgements.size) return poll
    const assistantQuiet = this.t("liveAnnouncementAssistantQuiet", 2500)
    if (
      this.answerDeliveredAt !== undefined &&
      !this.gate.assistantSpeaking &&
      (this.gate.lastAssistantSpeechAt === undefined || this.gate.lastAssistantSpeechAt < this.answerDeliveredAt)
    ) {
      const left = assistantQuiet - (now - this.answerDeliveredAt)
      if (left > 0) return Math.min(poll, left)
    }
    let wait = 0
    if (this.gate.lastUserSpeechAt !== undefined) wait = Math.max(wait, this.t("liveAnnouncementUserQuiet", 4000) - (now - this.gate.lastUserSpeechAt))
    if (this.gate.assistantSpeaking) wait = Math.max(wait, assistantQuiet)
    else if (this.gate.lastAssistantSpeechAt !== undefined) wait = Math.max(wait, assistantQuiet - (now - this.gate.lastAssistantSpeechAt))
    return wait > 0 ? wait : undefined
  }

  private scheduleIdleFlush(first = 0, restart = false) {
    if (this.idleTimer && !restart) return
    clearTimeout(this.idleTimer)
    const step = () => {
      this.idleTimer = undefined
      const delay = this.idleDelay(this.clock())
      if (delay !== undefined) {
        this.idleTimer = setTimeout(step, delay)
        return
      }
      this.flushIdle()
    }
    this.idleTimer = setTimeout(step, first)
  }

  private flushIdle() {
    if (this.policy !== "prefix") {
      // They're due, so what's held ahead goes too, unless the user or an answer is speaking: those hold everything.
      if (this.quietAppends.length) {
        const now = this.clock()
        if (this.gate.userSpeechHold(now) === undefined && this.answerProtection(now) === undefined) {
          clearTimeout(this.quietTimer)
          this.quietTimer = undefined
          this.gate.clearHold()
          for (const p of this.quietAppends.splice(0)) this.deliver(p)
        }
      }
      // Never ahead of appends still held; and an answer that just went out may hold them now.
      if (this.quietAppends.length) return this.scheduleIdleFlush(200)
      if (this.idleDelay(this.clock()) !== undefined) return this.scheduleIdleFlush()
    }
    const held = this.idleAnnouncements
    this.idleAnnouncements = []
    for (const p of held) this.deliver(p)
  }

  // MARK: Events

  private handle(event: any) {
    switch (event.type) {
      case "session.started":
        this.ready = true
        this.offset = this.clock()
        this.hooks.event({ type: "connected" })
        if (this.muted) this.setMuted(true)
        for (const p of this.undelivered.splice(0)) this.deliver(p)
        return
      case "session.input_transcript.delta":
        return this.inputDelta(String(event.delta ?? ""), event.start_ms, event.end_ms)
      case "session.output_transcript.delta":
        return this.outputDelta(String(event.delta ?? ""), event.start_ms, event.end_ms)
      case "session.output_audio.delta": {
        if (typeof event.delta !== "string") return
        const pcm = fromBase64(event.delta)
        if (pcm.length < 1) return
        if (hasSpeechEnergy(pcm)) {
          this.hangover = SPEECH_HANGOVER_MS
          this.audioPlaying = true
          this.noteAssistantSpeech(true, true)
          this.audio.enqueue(pcm, this.currentAssistant?.id)
        } else if (this.hangover > 0) {
          this.hangover -= Math.max(1, (pcm.length * 1000) / 24000)
          this.audio.enqueue(pcm, this.currentAssistant?.id)
        }
        return
      }
      case "session.delegation.created": {
        const d = event.delegation ?? {}
        const id = String(d.id ?? "")
        const target = d.target ?? "client"
        if (!id || (target !== "client" && target !== "") || this.seen.has(id)) return
        this.seen.add(id)
        const coversSynthesized =
          this.firstUndeliveredUserWordsAt === undefined ||
          (event.offset_ms !== undefined && this.lastSynthesizedOffsetMs !== undefined && event.offset_ms <= this.lastSynthesizedOffsetMs) ||
          (event.offset_ms !== undefined && this.firstUndeliveredUserStartMs !== undefined && event.offset_ms < this.firstUndeliveredUserStartMs)
        if (this.policy === "branch" && this.lastSynthesizedDelegationAt !== undefined && coversSynthesized) {
          this.hooks.marker(`Ignored late server delegation ${id} after synthetic delegation`)
          return
        }
        this.offsets.set(id, event.offset_ms ?? d.offset_ms)
        if (this.t("liveDelegationSettle", 180) > 0) this.scheduleDelegation(id)
        else this.delegationSettled(id)
        return
      }
      case "session.closed": {
        const reason = String(event.reason ?? "")
        if (reason === "close_requested") return this.finish()
        if (reason === "content") return this.finish("A safety filter ended the voice call.")
        return this.finish(`Session closed (${reason || "unknown"})`)
      }
      case "error": {
        const e = event.error ?? {}
        const classification = [e.type, e.code, e.message].filter(Boolean).join(" ").toLowerCase()
        if (e.code === "session_expired" || e.code === "expired" || classification.includes("maximum duration")) return this.finish("The voice session expired.")
        if (["authentication", "invalid_api_key", "api key", "permission", "insufficient_quota", "quota", "billing", "model_not_found"].some((m) => classification.includes(m))) {
          this.hooks.event({ type: "serviceError", message: e.message ?? "Voice error" })
          return this.finish(e.message)
        }
        const cutsOff = !e.client_event_id && (["moderation", "content_filter", "safety", "output_audio", "interrupted", "cut_off", "truncated"].some((m) => classification.includes(m)) || !e.code)
        if (cutsOff && (this.audioPlaying || this.currentAssistant)) {
          this.settleAssistant(true)
          this.audioPlaying = false
          this.noteAssistantSpeech(false)
          this.hangover = 0
          this.audio.flush()
          this.hooks.event({ type: "playbackFinished" })
        }
        this.hooks.marker(`GPT-Live error ignored: ${e.code ?? ""} ${e.message ?? ""}`.trim())
        return
      }
      case "lab.relay_error":
        this.hooks.marker(event.message)
        return
    }
  }

  private inputDelta(delta: string, start?: number, end?: number) {
    if (!delta) return
    const now = this.clock()
    this.gate.noteUserSpoke(now)
    this.alignReplyToUser(now)
    const u = this.currentUser
    if (u) {
      if (u.end !== undefined && start !== undefined) {
        const gap = start - u.end
        if (gap < 0 || gap > (u.delegated ? 200 : 2500)) this.currentUser = undefined
      } else if (u.delegated) this.currentUser = undefined
    }
    if (!this.currentUser) {
      // A new turn: a delegation still waiting goes first, so its request is only what came before.
      this.flushAcknowledgements()
      this.currentUser = { id: `live-u-${this.userNumber++}`, raw: "", start, end, startedAt: now, delegated: false }
    }
    this.currentUser.raw += delta
    if (end !== undefined) this.currentUser.end = end
    if (this.currentUser.delegated) {
      if (this.currentUser.id === this.lastSynthesizedUserUtteranceID && end !== undefined) {
        this.lastSynthesizedOffsetMs = Math.max(this.lastSynthesizedOffsetMs ?? 0, end)
      }
    } else if (hasWords(delta)) {
      this.lastUserWordsAt = now
      if (this.firstUndeliveredUserWordsAt === undefined) {
        this.firstUndeliveredUserWordsAt = now
        this.firstUndeliveredUserStartMs = start
      }
    }
    const trimmed = this.currentUser.raw.trim()
    if (trimmed) this.hooks.event({ type: "userTranscript", id: this.currentUser.id, text: trimmed, final: true })
    if (this.pendingDelegations.size && this.t("liveDelegationSettle", 180) > 0) {
      for (const id of [...this.pendingDelegations.keys()]) this.scheduleDelegation(id)
    }
  }

  private outputDelta(delta: string, start?: number, end?: number) {
    if (!delta) return
    const now = this.clock()
    this.noteAssistantSpeech(this.audioPlaying)
    const a = this.currentAssistant
    if (a && a.end !== undefined && start !== undefined && start - a.end >= 1200) this.settleAssistant(true)
    if (!this.currentAssistant) {
      if (this.currentUser?.delegated) this.currentUser = undefined
      this.currentAssistant = { id: `live-a-${this.assistantNumber++}`, raw: "", start, end, startedAt: now, delegated: false }
    }
    this.currentAssistant.raw += delta
    if (end !== undefined) this.currentAssistant.end = end
    this.hooks.event({ type: "assistantDelta", id: this.currentAssistant.id, delta })
    this.acknowledgementProgressed(this.currentAssistant)
    this.scheduleAssistantSettle()
  }

  /** The player ran dry. */
  playbackDrained() {
    this.audioPlaying = false
    this.noteAssistantSpeech(false)
    this.hangover = 0
    if (this.currentAssistant) this.scheduleAssistantSettle()
    else this.hooks.event({ type: "playbackFinished" })
  }

  private scheduleAssistantSettle() {
    clearTimeout(this.assistantSettle)
    this.assistantSettle = setTimeout(() => {
      if (this.audioPlaying || !this.currentAssistant) return
      this.settleAssistant(true)
      this.hooks.event({ type: "playbackFinished" })
    }, this.t("liveTranscriptSettle", 450))
  }

  private settleAssistant(canSynthesizeDelegation = false) {
    clearTimeout(this.assistantSettle)
    const u = this.currentAssistant
    if (!u) return
    this.currentAssistant = undefined
    this.acknowledgementProgressed(u, true)
    const text = u.raw.trim()
    if (!text) return
    this.hooks.event({ type: "assistantDone", id: u.id, text })
    if (canSynthesizeDelegation && this.policy === "branch") this.synthesizeMissedDelegationIfNeeded(u, text)
  }

  private synthesizeMissedDelegationIfNeeded(u: Utterance, text: string) {
    if (this.finished) return
    if (this.currentUser?.delegated) return
    const now = this.clock()
    const firstUserWordsAt = this.firstUndeliveredUserWordsAt
    const userWordsAt = this.lastUserWordsAt
    if (firstUserWordsAt === undefined || userWordsAt === undefined) return
    if (this.lastDelegatedAt !== undefined && userWordsAt <= this.lastDelegatedAt) return
    if (u.startedAt < firstUserWordsAt) return
    if (this.firstUndeliveredUserStartMs !== undefined) {
      if (u.end !== undefined && u.end < this.firstUndeliveredUserStartMs) return
      if (u.start !== undefined && u.start < this.firstUndeliveredUserStartMs) return
    }
    if (this.pendingDelegations.size || this.acknowledgements.size) return
    const notSpeakingCommentaryAnswer =
      this.answerProtection(now) === undefined || (this.lastCommentarySentAt !== undefined && firstUserWordsAt > this.lastCommentarySentAt)
    if (!notSpeakingCommentaryAnswer) return
    if (this.lastCommentarySentAt !== undefined && (userWordsAt <= this.lastCommentarySentAt || u.startedAt <= this.lastCommentarySentAt)) return
    if (!claimsUnstartedWork(text)) return

    const id = this.nextID("client_deleg")
    this.lastSynthesizedOffsetMs = this.currentUser?.end
    this.lastSynthesizedUserUtteranceID = this.currentUser?.id
    if (this.currentUser) this.currentUser.delegated = true
    this.delegatedAt.set(id, now)
    this.lastDelegatedAt = now
    this.firstUndeliveredUserWordsAt = undefined
    this.firstUndeliveredUserStartMs = undefined
    this.lastSynthesizedDelegationAt = now
    this.gate.noteUserTurnEnded()
    this.synthetic.add(id)
    this.hooks.marker(`Synthesized delegation (${id}) after voice claimed work without session.delegation.created`)
    this.hooks.event({ type: "functionCall", callID: id, name: "delegate", args: { text } })
  }

  // MARK: Delegations

  private scheduleDelegation(id: string) {
    clearTimeout(this.pendingDelegations.get(id))
    this.pendingDelegations.set(id, setTimeout(() => this.delegationSettled(id), this.t("liveDelegationSettle", 180)))
  }

  private delegationSettled(id: string) {
    this.pendingDelegations.delete(id)
    const offset = this.offsets.get(id)
    this.offsets.delete(id)
    if (this.finished) return
    if (this.currentUser) this.currentUser.delegated = true
    const now = this.clock()
    this.delegatedAt.set(id, now)
    this.lastDelegatedAt = now
    this.firstUndeliveredUserWordsAt = undefined
    this.firstUndeliveredUserStartMs = undefined
    this.lastSynthesizedDelegationAt = undefined
    this.lastSynthesizedOffsetMs = undefined
    this.lastSynthesizedUserUtteranceID = undefined
    if (this.policy === "branch") this.gate.noteUserTurnEnded()
    this.flushAcknowledgements()
    const wait = this.t("liveAcknowledgementWait", 1000)
    if (wait <= 0) return this.emitDelegation(id)
    this.acknowledgements.set(id, { offset, deadline: setTimeout(() => this.acknowledgements.has(id) && this.emitDelegation(id), wait) })
    if (this.currentAssistant) this.acknowledgementProgressed(this.currentAssistant)
  }

  private acknowledgementProgressed(u: Utterance, settled = false) {
    for (const [id, ack] of [...this.acknowledgements]) {
      if (ack.utteranceID === undefined) {
        if (u.start === undefined || u.start < (ack.offset ?? -Infinity)) continue
        ack.utteranceID = u.id
      } else if (ack.utteranceID !== u.id) continue
      const text = u.raw.trim()
      if (!settled && !/[.!?…]$/.test(text)) continue
      this.emitDelegation(id, text)
    }
  }

  private flushAcknowledgements() {
    for (const id of [...this.acknowledgements.keys()]) this.emitDelegation(id)
  }

  private emitDelegation(id: string, acknowledgement?: string) {
    const ack = this.acknowledgements.get(id)
    clearTimeout(ack?.deadline)
    this.acknowledgements.delete(id)
    if (this.finished) return
    this.open.add(id)
    this.hooks.event({ type: "functionCall", callID: id, name: "delegate", args: acknowledgement ? { text: acknowledgement } : {} })
    if (this.policy === "branch") this.rescheduleHeldFlushes()
  }

  private finish(error?: string) {
    if (this.finished) return
    this.finished = true
    for (const t of this.pendingDelegations.values()) clearTimeout(t)
    for (const a of this.acknowledgements.values()) clearTimeout(a.deadline)
    clearTimeout(this.assistantSettle)
    clearTimeout(this.quietTimer)
    clearTimeout(this.idleTimer)
    // Nothing is sent or queued after the call ends.
    for (const p of [...this.quietAppends, ...this.idleAnnouncements, ...this.undelivered]) {
      p.record.status = "dropped"
      p.record.note = "call ended"
      this.hooks.append(p.record)
    }
    this.quietAppends = []
    this.idleAnnouncements = []
    this.undelivered = []
    this.audio.flush()
    try {
      this.socket?.close()
    } catch {}
    this.hooks.event({ type: "ended", error })
  }
}
