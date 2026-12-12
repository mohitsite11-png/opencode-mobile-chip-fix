// One voice call in the lab: VoiceFeature's part of the app (VoiceFeature.swift):
// captions, the transcript tail, delegation (to the delegator on GPT-Live,
// straight into the session on Realtime), a simplified reply watch, and the
// call log in the app's VoiceCallLog format.
import type { AppendRecord, CallEvent, CoordinatorHooks } from "../core/call-types.ts"
import { runDelegator, requestText, Workspace, type Board, type Guard, type InputItem, type Trace } from "../core/delegator.ts"
import { buildInstructions, buildRetarget, type Engine, type InstructionsContext } from "../core/instructions.ts"
import { LiveCoordinator } from "../core/live.ts"
import { folder, newSessionID, type OpenCodeClient, type Session } from "../core/opencode.ts"
import { RealtimeCoordinator } from "../core/realtime.ts"
import { ReplyWatch, type Effect as WatchEffect, type Event as WatchEvent, type Policy } from "../core/replyWatch.ts"
import { render, type VoiceSpec } from "../core/spec.ts"
import { captureText, TranscriptTail } from "../core/tail.ts"
import { replyAfterPromptBackground } from "../core/text.ts"
import { bounded, collapseCodeBlocks, completion, excerpt, failure, formatHandoff, formatRecentMessages, framing as framingOf, recentMove, replyAfterPrompt } from "../core/text.ts"
import { AudioEngine, type AudioStats } from "./audio.ts"
import { frameBatcher, Store } from "./store.ts"

export type Settings = {
  engine: Engine
  voice: string
  liveModel: string
  realtimeModel: string
  /** GPT-Live delegates to the delegator (the app's default) or straight into the session. */
  useDelegator: boolean
  delegatorModel: string
  delegatorEffort: string
  /** Replace the Swift-read text for experiments; empty uses the spec. */
  delegatorInstructions: string
  voiceInstructions: string
  timing: Record<string, number>
  writes: "all" | "lab" | "readonly"
  /** When results speak: main (shipped), prefix (6830db79), or a work-in-progress branch (src/core/replyWatch.ts). */
  policy: Policy
  /** Experiment: each result as silent context (thinking) the moment it lands, before it's spoken. */
  silentContext: boolean
  policyVersion?: number
}

export type PolicyInfo = {
  policy: Policy
  source: string
  branch?: string
  head?: string
  timing: Record<string, number>
  replyWatch: Record<string, number>
  /** main: the commit the lab's logic was ported from, and voice logic changed since. */
  ported?: string
  changedSincePort?: string
  /** branch: commits past anomaly/main and its voice logic changes (the part to port). */
  commitsAhead?: number
  voiceChanges?: string
  uncommittedVoiceChanges?: string
  /** branch: rebased since the port, with the same voice logic (no re-port needed). */
  rebasedSincePort?: boolean
  error?: string
}
export type Policies = Record<Policy, PolicyInfo>

export type Viewing = { session?: Session; draftDirectory: string; draftSessionID?: string }

export type Host = {
  client: OpenCodeClient
  spec: () => VoiceSpec
  settings: () => Settings
  viewing: () => Viewing
  board: () => Board
  open: (session: Session) => void
  openDraft: (directory?: string) => void
  setPinned: (session: Session, pinned: boolean) => void
  /** A session changed under the call (a prompt went in). */
  touched: (sessionID: string) => void
  /** Sessions the lab created (writes allowed under the "lab" policy). */
  labSessions: Set<string>
  policies: () => Policies | undefined
}

export type Track = "user" | "voice" | "delegator" | "tool"
export type Span = { id: string; track: Track; start: number; end?: number; label: string; detail?: string; failed?: boolean }
export type Note = { id: number; t: number; kind: "marker" | "received" | "injected" | "audio"; text: string }
export type Caption = { id: string; role: "user" | "assistant"; text: string; live: boolean }
export type WireEntry = { id: number; t: number; direction: "in" | "out"; type: string; event: any }
export type DelegatorRequest = {
  callID: string
  t: number
  request: string
  received: string
  rounds: { round: number; t: number; ms?: number; label?: string; detail?: string; failed?: boolean; input: InputItem[]; usage?: any }[]
  tools: { id: string; name: string; arguments: string; result?: string; ms?: number; t: number }[]
  reply?: string
  error?: string
  ms?: number
}
export type Watch = { promptID: string; sessionID: string; title: string; topic?: string; state: "waiting" | "held" | "done"; detail?: string }

export type CallState = {
  phase: "idle" | "connecting" | "live" | "ending" | "ended"
  error?: string
  engine: Engine
  usesDelegator: boolean
  muted: boolean
  speakerMuted: boolean
  startedAt: number
  startedWall: string
  callID: string
  captions: Caption[]
  spans: Span[]
  notes: Note[]
  wire: WireEntry[]
  appends: AppendRecord[]
  requests: DelegatorRequest[]
  watches: Watch[]
  stats: AudioStats
  instructions: string
  title: string
}

const blank = (): CallState => ({
  phase: "idle",
  engine: "gpt-live",
  usesDelegator: true,
  muted: false,
  speakerMuted: false,
  startedAt: performance.now(),
  startedWall: new Date().toISOString(),
  callID: crypto.randomUUID(),
  captions: [],
  spans: [],
  notes: [],
  wire: [],
  appends: [],
  requests: [],
  watches: [],
  stats: { micLevel: 0, outLevel: 0, preroll: 200, underruns: 0 },
  instructions: "",
  title: "",
})

export class Call {
  readonly store = new Store<CallState>(blank())
  private coordinator?: LiveCoordinator | RealtimeCoordinator
  private audio?: AudioEngine
  private tail!: TranscriptTail
  private handoffs = new Map<string, number>()
  private delegatorResponseID?: string
  private delegatorWork = new Set<string>()
  private endsAfterDelegation = false
  private endingAfterGoodbye?: { spoken: boolean; timer: ReturnType<typeof setTimeout> }
  private lastMove?: { at: number; title: string; sessionID?: string }
  private noteID = 0
  private wireID = 0
  private labCalls = 0
  audioFrames = 0
  private pendingWire: WireEntry[] = []
  private flushWire = frameBatcher(() => {
    const add = this.pendingWire
    this.pendingWire = []
    this.store.set((s) => ({ wire: [...s.wire, ...add].slice(-3000) }))
  })
  private abort = new AbortController()
  private watch!: ReplyWatch
  private cancelledWaits = new Set<string>()
  private deferralTimers = new Map<string, ReturnType<typeof setTimeout>>()

  /** Scenario runs feed clips instead of the microphone (`say`). */
  scriptedMic = false

  constructor(private readonly host: Host) {}

  /** Who is speaking now, for scenario runs (GPT-Live's quiet gate). */
  speech() {
    const gate = this.coordinator instanceof LiveCoordinator ? this.coordinator.gate : undefined
    const now = performance.now()
    return {
      assistant: gate?.assistantSpeaking ?? false,
      sinceAssistant: gate?.lastAssistantSpeechAt === undefined ? Infinity : (now - gate.lastAssistantSpeechAt) / 1000,
      sinceUser: gate?.lastUserSpeechAt === undefined ? Infinity : (now - gate.lastUserSpeechAt) / 1000,
    }
  }

  /** Speaks a clip into the scripted microphone (24 kHz mono PCM16). */
  say(pcm: Int16Array) {
    return this.audio?.say(pcm) ?? Promise.resolve()
  }

  /** Sets continuous room noise/music amplitude mixed under the scripted microphone. */
  setAmbientNoise(amplitude: number) {
    if (this.audio) this.audio.ambientNoise = amplitude
  }

  get state() {
    return this.store.state
  }

  private now() {
    return (performance.now() - this.state.startedAt) / 1000
  }

  // MARK: Log

  note(kind: Note["kind"], text: string) {
    this.store.set((s) => ({ notes: [...s.notes, { id: ++this.noteID, t: this.now(), kind, text }] }))
  }

  private span(track: Track, id: string, patch: Omit<Partial<Span>, "end"> & { end?: number | boolean }) {
    const t = this.now()
    this.store.set((s) => {
      const spans = s.spans.slice()
      const index = spans.findIndex((x) => x.id === id && x.track === track)
      const end = patch.end === true ? t : typeof patch.end === "number" ? patch.end : undefined
      if (index < 0) spans.push({ id, track, start: patch.start ?? t, label: patch.label ?? "", detail: patch.detail, failed: patch.failed, end })
      else {
        const prev = spans[index]!
        spans[index] = {
          ...prev,
          ...(patch.label !== undefined ? { label: patch.label } : {}),
          ...(patch.detail !== undefined ? { detail: patch.detail } : {}),
          ...(patch.failed !== undefined ? { failed: patch.failed } : {}),
          ...(end !== undefined ? { end } : {}),
        }
      }
      return { spans }
    })
  }

  /** The app's VoiceCallLog JSON (packages/voice-logs replays it). */
  callLog() {
    const s = this.state
    return {
      id: s.callID,
      startedAt: s.startedWall.replace(/\.\d+Z$/, "Z"),
      endedAt: s.phase === "ended" ? new Date(Date.parse(s.startedWall) + this.now() * 1000).toISOString().replace(/\.\d+Z$/, "Z") : undefined,
      title: s.title || "Voice lab call",
      engine: s.engine === "gpt-live" ? (s.usesDelegator ? "GPT-Live + delegator (lab)" : "GPT-Live (lab)") : "Realtime (lab)",
      spans: s.spans.map((x) => ({ id: x.id, track: x.track, start: x.start, end: x.end, label: x.label, detail: x.detail, failed: !!x.failed })),
      notes: s.notes.map((n) => ({ id: n.id, t: n.t, kind: n.kind, text: n.text })),
    }
  }

  // MARK: Lifecycle

  private context(viewing: Viewing, recent: string[], managesSessions: boolean): InstructionsContext {
    return {
      sessionTitle: viewing.session?.title || "New Session",
      directoryName: folder(viewing.session?.directory ?? viewing.draftDirectory),
      recentMessages: recent,
      previousTail: [],
      isNewSession: !viewing.session,
      managesSessions,
    }
  }

  private async recentMessages(sessionID?: string) {
    if (!sessionID) return []
    // The app waits at most 0.6 s for these rather than hold the call back.
    const read = this.host.client.transcript(sessionID, 12).then((items) => formatRecentMessages(items, this.host.spec()))
    return Promise.race([read, new Promise<string[]>((r) => setTimeout(() => r([]), 600))]).catch(() => [])
  }

  private resetWatch(policy: Policy) {
    for (const t of this.deferralTimers.values()) clearTimeout(t)
    this.deferralTimers.clear()
    this.cancelledWaits.clear()
    const limits = this.host.policies()?.[policy]?.replyWatch
    this.watch = new ReplyWatch(policy, this.host.spec(), {
      claimedResultLimit: limits?.claimedResultLimit ?? 20_000,
      unclaimedResultGrace: limits?.unclaimedResultGrace ?? 2_000,
    })
    this.store.set({ watches: [] })
  }

  async start() {
    const settings = this.host.settings()
    const spec = this.host.spec()
    const engine = settings.engine
    const usesDelegator = engine === "gpt-live" && settings.useDelegator
    this.tail = new TranscriptTail(spec.tail)
    this.handoffs.clear()
    this.delegatorResponseID = undefined
    this.abort = new AbortController()
    this.resetWatch(settings.policy)
    const viewing = this.host.viewing()
    this.store.state = { ...blank(), phase: "connecting", engine, usesDelegator, title: viewing.session?.title || "New Session", speakerMuted: this.state.speakerMuted }
    this.store.set({})
    const context = this.context(viewing, await this.recentMessages(viewing.session?.id), usesDelegator)
    const instructions = settings.voiceInstructions.trim() || buildInstructions(spec, context, engine)
    this.store.set({ instructions })
    this.note("marker", `Call started: ${engine === "gpt-live" ? settings.liveModel : settings.realtimeModel}, voice ${settings.voice}${usesDelegator ? `, delegator ${settings.delegatorModel}` : ""} · spec ${spec.source.root}@${spec.source.commit}`)

    const audio = new AudioEngine()
    audio.scripted = this.scriptedMic
    audio.setSpeakerMuted(this.state.speakerMuted)
    this.audio = audio
    const hooks: CoordinatorHooks = {
      event: (e) => this.onEvent(e),
      wire: (direction, event) => {
        // Audio frames would push everything else out of the log: count them only.
        if (/output_audio\.delta$/.test(String(event?.type))) {
          this.audioFrames++
          return
        }
        this.pendingWire.push({ id: ++this.wireID, t: this.now(), direction, type: String(event?.type ?? "?"), event })
        this.flushWire()
      },
      append: (record) => this.store.set((s) => {
        const appends = s.appends.slice()
        const index = appends.findIndex((a) => a.id === record.id)
        if (index < 0) appends.push({ ...record })
        else appends[index] = { ...record }
        return { appends }
      }),
      marker: (text) => this.note("marker", text),
    }
    const origin = location.origin.replace(/^http/, "ws")
    const socketFactory = (path: string) => new WebSocket(origin + path)
    const policy = this.host.policies()?.[settings.policy]
    // The policy's own VoiceCallTiming, read from its Swift source; the lab's overrides on top.
    const timing = { ...spec.timing, ...policy?.timing, ...settings.timing }
    this.note("marker", `Speech policy: ${settings.policy} (${policy?.source ?? "?"} @ ${policy?.head ?? "?"}${policy?.ported ? `, logic ported from ${policy.ported}` : ""})${settings.silentContext ? " · silent context on arrival" : ""}`)
    if (engine === "gpt-live") {
      const c = new LiveCoordinator(spec, timing, hooks, audio, socketFactory, undefined, settings.policy)
      this.coordinator = c
      audio.onDrained = () => c.playbackDrained()
      c.start({ model: settings.liveModel, voice: settings.voice, instructions })
    } else {
      const c = new RealtimeCoordinator(timing, hooks, audio, socketFactory)
      this.coordinator = c
      audio.onDrained = () => c.playbackDrained()
      c.start({
        model: settings.realtimeModel,
        voice: spec.realtime.voices.includes(settings.voice) ? settings.voice : spec.live.defaultVoice,
        instructions,
        tools: spec.instructions.realtimeTools,
        transcriptionModel: spec.realtime.transcriptionModel,
        transcriptionLanguages: spec.realtime.transcriptionLanguages,
        turnEagerness: spec.realtime.turnEagerness,
      })
    }
    audio.onCapture = (pcm) => this.coordinator?.sendAudio(pcm)
    audio.onStats = frameBatcherStats(this.store)
    audio.onUnderrun = (ms, preroll) => this.note("audio", `Player ran dry mid-speech for ${Math.round(ms)} ms; pre-roll now ${Math.round(preroll)} ms`)
    try {
      await audio.start()
    } catch (error) {
      this.note("marker", `Microphone unavailable: ${String(error)}`)
      this.store.set({ error: `Microphone unavailable: ${error instanceof Error ? error.message : String(error)}` })
    }
  }

  end() {
    this.coordinator?.end()
  }

  setMuted(muted: boolean) {
    this.store.set({ muted })
    this.coordinator?.setMuted(muted)
  }

  setSpeakerMuted(speakerMuted: boolean) {
    this.store.set({ speakerMuted })
    this.audio?.setSpeakerMuted(speakerMuted)
  }

  /** The screen moved (drawer, New Session, or the delegator): the call follows. */
  async retarget(previous: Viewing) {
    if (this.state.phase !== "live" && this.state.phase !== "connecting") return
    const prevSession = previous.session
    this.lastMove = { at: performance.now(), title: prevSession?.title ?? "New Session", sessionID: prevSession?.id }
    const viewing = this.host.viewing()
    this.store.set({ title: viewing.session?.title || "New Session" })
    this.note("marker", `Moved to ${viewing.session ? `“${viewing.session.title}”` : "a new session draft"}`)
    const spec = this.host.spec()
    const context = this.context(viewing, [], this.state.usesDelegator)
    if (viewing.session) {
      context.status = (await this.host.client.isSessionActive(viewing.session.id).catch(() => false)) ? "working" : "idle"
      context.recentMessages = await this.recentMessages(viewing.session.id)
    }
    if (this.host.viewing().session?.id !== viewing.session?.id) return
    const full = buildInstructions(spec, context, this.state.engine)
    if (this.coordinator instanceof LiveCoordinator) {
      const delta = buildRetarget(spec, context, "gpt-live")
      this.note("injected", delta)
      this.coordinator.updateInstructions(delta, "retarget")
    } else this.coordinator?.updateInstructions(full)
    this.store.set({ instructions: full })
  }

  /** An experiment: new instructions mid-call (GPT-Live: an append through the quiet gate; Realtime: replaced). */
  inject(text: string) {
    if (this.state.phase !== "live" || !text.trim()) return
    this.note("injected", text)
    if (this.coordinator instanceof LiveCoordinator) this.coordinator.updateInstructions(text, "context")
    else {
      this.coordinator?.updateInstructions(text)
      this.store.set({ instructions: text })
    }
  }

  /** Types a request as if the user had said it (GPT-Live: straight to the delegation path). */
  async simulate(text: string) {
    const id = `lab-u-${++this.labCalls}`
    if (!this.tail) this.tail = new TranscriptTail(this.host.spec().tail)
    if (this.coordinator instanceof RealtimeCoordinator && this.state.phase === "live") {
      this.onEvent({ type: "userTranscript", id, text, final: true })
      this.coordinator.sendText(text)
      return
    }
    if (this.state.phase === "idle" || this.state.phase === "ended") {
      // No call: run the delegation path alone so the delegator can be tried without audio.
      const settings = this.host.settings()
      if (this.abort.signal.aborted) this.abort = new AbortController()
      if (!this.watch || !this.watch.live || this.watch.policy !== settings.policy) this.resetWatch(settings.policy)
      this.store.set({ engine: settings.engine, usesDelegator: settings.engine === "gpt-live" && settings.useDelegator })
    }
    this.onEvent({ type: "userTranscript", id, text, final: true })
    this.onEvent({ type: "functionCall", callID: `lab-call-${this.labCalls}`, name: "delegate", args: {} })
  }

  // MARK: Events

  private upsertCaption(id: string, role: Caption["role"], text: string, live: boolean) {
    this.store.set((s) => {
      const captions = s.captions.slice()
      const index = captions.findIndex((c) => c.id === id)
      if (index < 0) captions.push({ id, role, text, live })
      else captions[index] = { id, role, text, live }
      return { captions: captions.slice(-200) }
    })
  }

  private onEvent(e: CallEvent) {
    switch (e.type) {
      case "connected":
        this.store.set({ phase: "live" })
        this.note("marker", "Connected")
        return
      case "userTranscript": {
        this.span("user", e.id, { label: e.text, end: true })
        if (!e.final) {
          this.upsertCaption(`user-${e.id}`, "user", (this.state.captions.find((c) => c.id === `user-${e.id}`)?.text ?? "") + e.text, true)
          return
        }
        const outcome = this.tail.record("user", e.text, e.id)
        if (outcome === "empty" || outcome === "duplicate") return
        if (outcome === "added") this.watch?.noteUserActed()
        this.upsertCaption(`user-${e.id}`, "user", e.text, false)
        return
      }
      case "userSpeechStarted":
        return
      case "assistantDelta": {
        const id = `assistant-${e.id}`
        const prev = this.state.captions.find((c) => c.id === id)?.text ?? ""
        this.upsertCaption(id, "assistant", prev + e.delta, true)
        this.span("voice", e.id, { label: (prev + e.delta).trim(), end: true })
        return
      }
      case "assistantDone": {
        if (this.endingAfterGoodbye && !this.endingAfterGoodbye.spoken) this.endingAfterGoodbye.spoken = true
        this.span("voice", e.id, { label: e.text, end: true })
        this.upsertCaption(`assistant-${e.id}`, "assistant", e.text, false)
        this.tail.record("assistant", e.text)
        return
      }
      case "playbackFinished":
        if (this.endingAfterGoodbye?.spoken) this.end()
        return
      case "functionCall":
        if (e.name === "delegate") {
          this.watch?.noteUserActed()
          void this.delegate(e.callID, typeof e.args.text === "string" ? e.args.text : undefined)
        } else if (e.name === "end_voice_session") {
          this.complete(e.callID, '{"status":"ending"}')
          this.endAfterGoodbye(6000)
        } else this.complete(e.callID, failure("Unknown tool"))
        return
      case "serviceError":
        this.store.set({ error: e.message })
        return
      case "ended":
        this.note("marker", e.error ? `Call ended: ${e.error}` : "Call ended")
        this.store.set({ phase: "ended", error: e.error ?? this.state.error })
        clearTimeout(this.endingAfterGoodbye?.timer)
        this.endingAfterGoodbye = undefined
        this.abort.abort()
        if (this.watch) this.stepWatch({ type: "ended" })
        void this.audio?.stop()
        return
    }
  }

  private endAfterGoodbye(ms: number) {
    this.endingAfterGoodbye = { spoken: false, timer: setTimeout(() => this.end(), ms) }
  }

  private complete(callID: string, output: string) {
    this.note("marker", `Result → voice agent (${callID}): ${excerpt(output, 160)}`)
    if (this.state.phase === "live") this.coordinator?.completeFunction(callID, output)
    else this.upsertCaption(`result-${callID}`, "assistant", output.replace(/^\[COMPLETE\]\s*/, ""), false)
  }

  private needsHeader(sessionID: string) {
    const last = this.handoffs.get(sessionID)
    return last === undefined || Date.now() - last > this.host.spec().handoff.headerLapseSeconds * 1000
  }

  private guard(): Guard {
    const writes = this.host.settings().writes
    return writes === "readonly" ? { readOnly: true } : writes === "lab" ? { readOnly: false, allowedSessionIDs: this.host.labSessions } : { readOnly: false }
  }

  private async delegate(callID: string, rawFraming?: string) {
    this.note("marker", `Delegated (${callID})${rawFraming ? `: “${rawFraming}”` : ""}`)
    if (this.state.usesDelegator) return this.delegateToDelegator(callID)
    return this.delegateWork(callID, rawFraming)
  }

  /** `delegateToDelegator`: the request goes to the invisible agent. */
  private async delegateToDelegator(callID: string) {
    const spec = this.host.spec()
    const settings = this.host.settings()
    const capture = this.tail.capture()
    const request = captureText(capture).trim()
    if (!request) {
      this.tail.release(capture)
      return this.complete(callID, failure(spec.handoff.nothingNewToSend))
    }
    this.tail.accept(capture)
    this.delegatorWork.add(callID)
    this.stepWatch({ type: "delegatorStarted", requestID: callID })
    const viewing = this.host.viewing()
    const running = viewing.session ? await this.host.client.isSessionActive(viewing.session.id).catch(() => false) : false
    let viewingText = this.statusSummary(viewing, running, this.delegatorWork.size - 1)
    if (this.lastMove) {
      const ago = (performance.now() - this.lastMove.at) / 1000
      if (ago >= 0 && ago <= spec.handoff.recentMoveWindowSeconds) viewingText += "\n" + recentMove(this.lastMove.title, this.lastMove.sessionID, Math.floor(ago))
    }
    const text = requestText(viewingText, this.tail.lines, request)
    this.note("received", text)
    const started = performance.now()
    const entry: DelegatorRequest = { callID, t: this.now(), request, received: text, rounds: [], tools: [] }
    this.store.set((s) => ({ requests: [...s.requests, entry] }))
    const update = (patch: (r: DelegatorRequest) => DelegatorRequest) =>
      this.store.set((s) => ({ requests: s.requests.map((r) => (r.callID === callID ? patch(r) : r)) }))
    const explained = new Set([...this.handoffs.keys()].filter((id) => !this.needsHeader(id)))
    // Resolved prompts too: their results may still be waiting to be spoken.
    const watched: Record<string, string[]> = {}
    for (const w of [...this.watch.completed, ...this.watch.watched]) {
      const list = (watched[w.sessionID] ??= [])
      if (!list.includes(w.promptID)) list.push(w.promptID)
    }
    const workspace = new Workspace(
      this.host.client,
      spec,
      {
        viewing: viewing.session,
        draftDirectory: viewing.draftDirectory,
        draftSessionID: viewing.session ? undefined : viewing.draftSessionID,
        transcriptDelta: capture.lines,
        explained,
        board: () => this.host.board(),
        viewingNeedsInput: false,
        watchedPromptIDs: watched,
        callLogSnapshot: () => this.callLog(),
        favoriteModelIDs: new Set(),
      },
      {
        open: (session) => this.host.open(session),
        setPinned: (session, pinned) => this.host.setPinned(session, pinned),
        openDraft: (directory) => this.host.openDraft(directory),
        switchedModel: () => {},
        endCall: () => (this.endsAfterDelegation = true),
        explained: (id) => this.handoffs.set(id, Date.now()),
        sent: (id) => this.host.touched(id),
        answered: (sessionID, reply, promptIDs) => {
          this.stepWatch({ type: "delegatorAnswered", sessionID, reply, promptIDs, requestID: callID })
          this.host.touched(sessionID)
        },
        tracked: (prompt) => this.stepWatch({ type: "sent", prompts: [prompt] }),
        waiting: (sessionID, isWaiting) => this.stepWatch({ type: "delegatorWaiting", sessionID, requestID: callID, isWaiting }),
        note: (t) => this.note("marker", t),
      },
      this.guard(),
      this.watch.policy === "branch",
    )
    const trace = (t: Trace) => {
      const id = `${callID}-r${"round" in t ? t.round : ""}`
      switch (t.kind) {
        case "roundStarted":
          this.span("delegator", id, { label: t.round === 0 ? "Thinking" : "Thinking (after tools)" })
          update((r) => ({ ...r, rounds: [...r.rounds, { round: t.round, t: this.now(), input: t.input }] }))
          return
        case "roundEnded":
          this.span("delegator", id, { label: t.label, detail: t.detail, end: true, failed: t.failed })
          update((r) => ({ ...r, rounds: r.rounds.map((x) => (x.round === t.round ? { ...x, ms: t.ms, label: t.label, detail: t.detail, failed: t.failed, usage: t.usage } : x)) }))
          return
        case "toolStarted":
          this.span("tool", t.id, { label: t.name, detail: t.arguments })
          update((r) => ({ ...r, tools: [...r.tools, { id: t.id, name: t.name, arguments: t.arguments, t: this.now() }] }))
          return
        case "toolEnded":
          this.span("tool", t.id, { detail: t.result, end: true, failed: t.result.startsWith('{"error"') })
          update((r) => ({ ...r, tools: r.tools.map((x) => (x.id === t.id ? { ...x, result: t.result, ms: t.ms } : x)) }))
          return
      }
    }
    try {
      const outcome = await runDelegator({
        spec,
        respond: async (body) => {
          const response = await fetch("/openai/responses", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal: this.abort.signal })
          const json = await response.json()
          if (!response.ok) throw new Error(json?.error?.message ?? `Responses API ${response.status}`)
          return json
        },
        request: text,
        previousResponseID: this.delegatorResponseID,
        tools: workspace.tools(trace),
        overrides: { model: settings.delegatorModel, effort: settings.delegatorEffort, instructions: settings.delegatorInstructions.trim() || undefined },
        signal: this.abort.signal,
      })
      this.delegatorWork.delete(callID)
      this.delegatorResponseID = outcome.responseID ?? this.delegatorResponseID
      update((r) => ({ ...r, reply: outcome.reply, ms: performance.now() - started }))
      // The answer reaches the call first; results released with it wait for it to be spoken.
      this.complete(callID, completion(spec, outcome.reply))
      this.stepWatch({ type: "sent", prompts: outcome.unanswered })
      this.stepWatch({ type: "delegatorFinished", requestID: callID, spoken: outcome.reply })
      if (this.endsAfterDelegation && this.state.phase === "live") {
        this.endsAfterDelegation = false
        this.endAfterGoodbye(8000)
      }
    } catch (error) {
      this.delegatorWork.delete(callID)
      const message = error instanceof Error ? error.message : String(error)
      update((r) => ({ ...r, error: message, ms: performance.now() - started }))
      if (!this.abort.signal.aborted) {
        this.complete(callID, failure(message))
        this.stepWatch({ type: "delegatorFinished", requestID: callID })
      }
    }
  }

  /** `ReplyWatch.statusSummary`. */
  private statusSummary(viewing: Viewing, running: boolean, others: number) {
    const lines: string[] = []
    if (viewing.session) {
      lines.push(`The call is attached to session "${viewing.session.title}" (id ${viewing.session.id}, project ${folder(viewing.session.directory)}, ${running ? "working" : "idle"}).`)
    } else lines.push(`The call is on a new, empty session draft in the project folder ${viewing.draftDirectory}.`)
    // The app assumes the user isn't looking until they say so; the lab keeps that default.
    lines.push(`Assume the user isn't looking at the screen (they haven't said they are): refer to sessions by name and describe results in words (what changed, the key lines, counts), never "as you can see" or anything on screen.`)
    const watching = this.watch.watched
    const done = this.watch.completed.slice(-4)
    if (watching.length || done.length) {
      lines.push("Tracked session work from this call:")
      for (const w of watching) lines.push(`- "${w.title}" (id ${w.sessionID}, prompt ${w.promptID}): working (live status: ${w.awaitsBackground ? "running in the background; its result isn't in yet" : "finishing / checking reply"}).`)
      for (const w of done) {
        const summary = w.outcome.kind === "replied" ? `replied: ${excerpt(collapseCodeBlocks(w.outcome.reply), 240)}` : w.outcome.kind === "finishedWithoutText" ? "finished without a text reply" : w.outcome.kind
        lines.push(`- "${w.title}" (id ${w.sessionID}, prompt ${w.promptID}): finished — ${summary}${summary.endsWith("…") ? " (excerpt; read_session of that session has the whole reply)" : ""}`)
      }
    }
    if (others > 0) lines.push(`Other voice delegator requests currently in flight: ${others}.`)
    return lines.join("\n")
  }

  /** `delegateWork`: straight into the session on screen (Realtime, or GPT-Live without the delegator). */
  private async delegateWork(callID: string, rawFraming?: string) {
    const spec = this.host.spec()
    const capture = this.tail.capture()
    let framing = framingOf(spec, rawFraming)
    let instruction = captureText(capture) || framing || ""
    if (!instruction) instruction = [...this.state.captions].reverse().find((c) => c.role === "user")?.text.trim() ?? ""
    if (!instruction) {
      this.tail.release(capture)
      return this.complete(callID, failure("No spoken request was available. Call delegate again with the exact request text."))
    }
    if (framing === instruction) framing = undefined
    const viewing = this.host.viewing()
    const isClient = this.state.engine === "gpt-live"
    const context = viewing.session ? `Session "${viewing.session.title}" in project "${folder(viewing.session.directory)}".` : `New session draft in project "${folder(viewing.draftDirectory)}".`
    const header = viewing.session && !this.needsHeader(viewing.session.id) ? "continued" : "full"
    const text = formatHandoff(spec, { instruction, transcriptDelta: capture.lines, context: isClient ? context : undefined, framing, header })
    const client = this.host.client
    try {
      const guard = this.guard()
      let session = viewing.session
      if (guard.readOnly) throw new Error("The lab is read-only: nothing was sent.")
      if (!session) {
        session = await client.createSession(viewing.draftDirectory, viewing.draftSessionID ?? newSessionID())
        this.host.labSessions.add(session.id)
        this.host.open(session)
      } else if (guard.allowedSessionIDs && !guard.allowedSessionIDs.has(session.id)) throw new Error("The lab only writes to its scratch sessions: nothing was sent.")
      await client.moveToBackgroundBeforeSteer(session.id)
      const promptID = await client.sendPromptConfirming(session.id, text, "steer")
      this.tail.accept(capture)
      this.handoffs.set(session.id, Date.now())
      this.host.touched(session.id)
      const title = session.title || "New Session"
      if (this.coordinator instanceof LiveCoordinator) this.coordinator.noteProgress(callID, `Running in session "${title}": ${(framing ?? instruction).slice(0, 240)}`)
      this.span("delegator", callID, { label: `Sent to “${title}”`, detail: text })
      await client.waitForIdle(session.id, 10 * 60_000)
      const items = await client.transcript(session.id, 40)
      const reply = replyAfterPrompt(items, promptID, spec) ?? ""
      this.span("delegator", callID, { end: true, label: `Reply from “${title}”`, detail: reply })
      this.host.touched(session.id)
      this.complete(callID, completion(spec, reply))
    } catch (error) {
      this.tail.release(capture)
      this.complete(callID, failure(error instanceof Error ? error.message : String(error)))
    }
  }

  // MARK: Reply watch (src/core/replyWatch.ts, with the call's policy)

  private runWatch(effects: WatchEffect[]) {
    for (const e of effects) {
      switch (e.type) {
        case "startWait":
          void this.awaitReply(e.prompt)
          break
        case "cancelWatch":
          this.cancelledWaits.add(e.promptID)
          break
        case "log":
          this.note("marker", e.text)
          break
        case "landed": {
          const summary = e.outcome.kind === "replied" ? `Its reply: ${excerpt(collapseCodeBlocks(e.outcome.reply), 1200)}` : e.outcome.kind
          this.note("marker", `Result landed from “${e.title}” (${e.promptIDs.join(", ")})`)
          if (this.host.settings().silentContext && this.coordinator instanceof LiveCoordinator && this.state.phase === "live") {
            this.coordinator.silentContext(`Background update for context only; don't bring it up until you're told to speak about it: the session “${e.title}” finished work started on this call. ${summary}`)
          }
          break
        }
        case "announce":
          this.note("marker", `Announce (${e.promptIDs.join(", ")}): ${excerpt(e.text, 160)}`)
          if (this.state.phase !== "live") break
          if (this.coordinator instanceof LiveCoordinator) this.coordinator.announce(e.text, e.promptIDs)
          else this.coordinator?.announce(e.text)
          break
        case "cancelWireAnnouncements":
          if (this.coordinator instanceof LiveCoordinator) this.coordinator.cancelPendingAnnouncements(e.promptIDs)
          break
        case "expireDeferral":
          clearTimeout(this.deferralTimers.get(e.key))
          this.deferralTimers.set(e.key, setTimeout(() => this.stepWatch({ type: "deferralExpired", key: e.key, claimed: e.claimed }), e.after))
          break
        case "cancelDeferralExpiry":
          clearTimeout(this.deferralTimers.get(e.key))
          this.deferralTimers.delete(e.key)
          break
      }
    }
  }

  private stepWatch(event: WatchEvent) {
    const effects = this.watch.step(event)
    this.publishWatch()
    this.runWatch(effects)
  }

  private publishWatch() {
    const w = this.watch
    const watches: Watch[] = [
      ...w.watched.map((p) => ({ promptID: p.promptID, sessionID: p.sessionID, title: p.title, topic: p.topic, state: "waiting" as const })),
      ...w.deferred.map((n) => ({ promptID: n.promptID, sessionID: n.sessionID, title: n.title, state: "held" as const, detail: n.heldBy.size ? `held for ${[...n.heldBy].join(", ")}` : w.policy === "prefix" ? "until no delegator request runs" : "grace" })),
      ...w.completed.slice(-8).map((c) => ({ promptID: c.promptID, sessionID: c.sessionID, title: c.title, state: "done" as const, detail: c.outcome.kind === "replied" ? `replied: ${excerpt(c.outcome.reply, 200)}` : c.outcome.kind })),
    ]
    this.store.set({ watches })
  }

  /** `watchPrompt`: waits for the session to go idle, then reads the reply after the prompt. */
  private async awaitReply(prompt: { sessionID: string; title: string; promptID: string }) {
    const spec = this.host.spec()
    const client = this.host.client
    const deadline = Date.now() + 15 * 60_000
    const signal = this.abort.signal
    // A prompt just sent may not have started its run yet.
    await new Promise((r) => setTimeout(r, 1500))
    let backgroundChecks = 0
    while (Date.now() < deadline && !signal.aborted && !this.cancelledWaits.has(prompt.promptID)) {
      const idle = await client.waitForIdle(prompt.sessionID, 90_000).catch(() => false)
      if (signal.aborted || this.cancelledWaits.has(prompt.promptID)) return
      if (!idle) continue
      const items = await client.transcript(prompt.sessionID, 40).catch(() => undefined)
      if (!items) continue
      if (signal.aborted || this.cancelledWaits.has(prompt.promptID)) return
      let reply: string | undefined
      if (this.watch.policy === "branch") {
        // Branch: work the run moved to the background isn't settled until its notice's run ends; check back 5, 10, 20, 30 s.
        const read = replyAfterPromptBackground(items, prompt.promptID, spec)
        if (read.pending) {
          this.stepWatch({ type: "backgroundPending", promptID: prompt.promptID })
          const delays = [5, 10, 20, 30]
          backgroundChecks++
          await new Promise((r) => setTimeout(r, delays[Math.min(backgroundChecks, delays.length) - 1]! * 1000))
          continue
        }
        reply = read.reply
      } else reply = replyAfterPrompt(items, prompt.promptID, spec)
      const anchor = items.findIndex((i) => i.kind === "user" && i.id === prompt.promptID)
      const error = anchor >= 0 ? items.slice(anchor).find((i) => i.kind === "error") : undefined
      this.host.touched(prompt.sessionID)
      if (!reply && error?.kind === "error") return this.stepWatch({ type: "waitFailed", promptID: prompt.promptID, outcome: { kind: "failed", message: error.text } })
      return this.stepWatch({ type: "waitSucceeded", promptID: prompt.promptID, reply })
    }
    if (!signal.aborted && !this.cancelledWaits.has(prompt.promptID)) {
      this.stepWatch({ type: "waitFailed", promptID: prompt.promptID, outcome: { kind: "unreachable", message: "gave up waiting after 15 minutes" } })
    }
  }
}

function frameBatcherStats(store: Store<CallState>) {
  let latest: AudioStats | undefined
  const flush = frameBatcher(() => latest && store.set({ stats: latest }))
  return (stats: AudioStats) => {
    latest = stats
    flush()
  }
}
