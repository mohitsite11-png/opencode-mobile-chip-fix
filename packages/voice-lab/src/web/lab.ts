// The app skeleton's state: the server, the drawer's sessions, the session on
// screen (or a draft), its transcript, and the lab's experiment settings.
import type { Board } from "../core/delegator.ts"
import { newMessageID, newSessionID, OpenCodeClient, type PendingInput, type Project, type Session, type TranscriptItem } from "../core/opencode.ts"
import type { VoiceSpec } from "../core/spec.ts"
import { Call, type Policies, type Settings, type Viewing } from "./call.ts"
import { Store } from "./store.ts"

export type Status = {
  openai: boolean
  server: { url: string; username: string; hasPassword: boolean; headerNames: string[]; source: string }
  opencode: { ok: boolean; version?: string; status?: number; error?: string }
}

export type LabState = {
  status?: Status
  spec?: VoiceSpec
  specError?: string
  sources: { id: string; label: string }[]
  sourceID: string
  sessions: Session[]
  projects: Project[]
  active: Set<string>
  pins: string[]
  viewing: Viewing
  transcript: TranscriptItem[]
  inbox: PendingInput[]
  loadingTranscript: boolean
  error?: string
  settings: Settings
  live: boolean
  policies?: Policies
}

const SETTINGS_KEY = "voice-lab.settings"
const PINS_KEY = "voice-lab.pins"

export const defaultSettings = (spec?: VoiceSpec): Settings => ({
  engine: "gpt-live",
  voice: spec?.live.defaultVoice ?? "marin",
  liveModel: spec?.live.model ?? "gpt-live-1.1",
  realtimeModel: spec?.realtime.model ?? "gpt-realtime-2.1",
  useDelegator: true,
  delegatorModel: spec?.delegator.model ?? "gpt-6.1-sol",
  delegatorEffort: "low",
  delegatorInstructions: "",
  voiceInstructions: "",
  timing: {},
  writes: "all",
  policy: "main",
  silentContext: false,
  policyVersion: 2,
} as Settings)

/** Settings saved before the policies were renamed: "fix" became the shipped "main"; the old "main" is "prefix". */
function migrate(settings: Settings & { policyVersion?: number }): Settings {
  if (settings.policyVersion === 2) return settings
  const old = settings.policy as string
  return { ...settings, policy: old === "fix" || old === "main" || !old ? "main" : (old as Settings["policy"]), policyVersion: 2 } as Settings
}

export class Lab {
  readonly client = new OpenCodeClient({ base: "/oc" })
  readonly labSessions = new Set<string>()
  readonly store: Store<LabState>
  readonly call: Call
  private events?: EventSource
  private refreshTimer?: ReturnType<typeof setTimeout>
  private pollTimer?: ReturnType<typeof setInterval>

  constructor() {
    const saved = JSON.parse(localStorage.getItem(SETTINGS_KEY) ?? "null")
    this.store = new Store<LabState>({
      sources: [],
      // "policy": prompts and tools come from the speech policy's own Swift source.
      sourceID: localStorage.getItem("voice-lab.source2") ?? "policy",
      sessions: [],
      projects: [],
      active: new Set(),
      pins: JSON.parse(localStorage.getItem(PINS_KEY) ?? "[]"),
      viewing: { draftDirectory: "" },
      transcript: [],
      inbox: [],
      loadingTranscript: false,
      settings: migrate({ ...defaultSettings(), ...(saved ?? {}) }),
      live: false,
    })
    this.call = new Call({
      client: this.client,
      spec: () => this.state.spec!,
      settings: () => this.state.settings,
      viewing: () => this.state.viewing,
      board: () => this.board(),
      open: (session) => this.open(session),
      openDraft: (directory) => this.openDraft(directory),
      setPinned: (session, pinned) => this.setPinned(session.id, pinned),
      touched: (id) => {
        if (id === this.state.viewing.session?.id) this.scheduleRefresh(150)
        void this.loadSessions()
      },
      labSessions: this.labSessions,
      policies: () => this.state.policies,
    })
  }

  get state() {
    return this.store.state
  }

  board(): Board {
    return { sessions: this.state.sessions, busyIDs: this.state.active, pinnedIDs: this.state.pins, isLive: this.state.live }
  }

  async init() {
    await Promise.all([this.loadStatus(), this.loadSpec(), this.loadPolicies(), fetch("/lab/sources").then((r) => r.json()).then((sources) => this.store.set({ sources }))])
    await this.loadSessions()
    const first = this.state.projects[0]?.directory ?? ""
    this.store.set((s) => ({ viewing: { ...s.viewing, draftDirectory: s.viewing.draftDirectory || first, draftSessionID: newSessionID() } }))
    const last = localStorage.getItem("voice-lab.viewing")
    const session = this.state.sessions.find((s) => s.id === last)
    if (session) this.open(session)
    this.connectEvents()
    this.pollTimer = setInterval(() => void this.loadSessions(), 15_000)
  }

  async loadPolicies(branchSource?: string) {
    const init = branchSource ? { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ branchSource }) } : undefined
    this.store.set({ policies: await fetch("/lab/policies", init).then((r) => r.json()) })
  }

  async loadStatus() {
    const status = (await fetch("/lab/status").then((r) => r.json())) as Status
    this.store.set({ status })
  }

  async loadSpec(sourceID = this.state.sourceID) {
    try {
      const effective = sourceID === "policy" ? `policy:${this.state.settings.policy}` : sourceID
      const response = await fetch(`/lab/spec?source=${encodeURIComponent(effective)}`)
      const spec = (await response.json()) as VoiceSpec & { error?: { message: string } }
      if (!response.ok) throw new Error(spec.error?.message ?? `HTTP ${response.status}`)
      localStorage.setItem("voice-lab.source2", sourceID)
      const settings = this.state.settings
      // Models follow the spec unless the experiment changed them from the last spec's.
      const previous = this.state.spec
      const follow = (value: string, old: string | undefined, next: string) => (!old || value === old ? next : value)
      this.store.set({
        spec,
        sourceID,
        specError: undefined,
        settings: {
          ...settings,
          liveModel: follow(settings.liveModel, previous?.live.model ?? "gpt-live-1.1", spec.live.model),
          realtimeModel: follow(settings.realtimeModel, previous?.realtime.model ?? "gpt-realtime-2.1", spec.realtime.model),
          delegatorModel: follow(settings.delegatorModel, previous?.delegator.model ?? "gpt-6.1-sol", spec.delegator.model),
        },
      })
    } catch (error) {
      this.store.set({ specError: error instanceof Error ? error.message : String(error) })
    }
  }

  setSettings(patch: Partial<Settings>) {
    const settings = { ...this.state.settings, ...patch }
    localStorage.setItem(SETTINGS_KEY, JSON.stringify(settings))
    const policyChanged = patch.policy && patch.policy !== this.state.settings.policy
    this.store.set({ settings })
    if (policyChanged && this.state.sourceID === "policy") void this.loadSpec()
  }

  async loadSessions() {
    try {
      const snapshot = await this.client.homeSnapshot()
      // The session on screen takes the list's newer copy (a title written since it opened).
      const fresh = snapshot.sessions.find((s) => s.id === this.state.viewing.session?.id)
      this.store.set((s) => ({
        sessions: snapshot.sessions,
        projects: snapshot.projects,
        active: snapshot.active,
        error: undefined,
        viewing: fresh && s.viewing.session?.id === fresh.id ? { ...s.viewing, session: fresh } : s.viewing,
      }))
    } catch (error) {
      this.store.set({ error: error instanceof Error ? error.message : String(error) })
    }
  }

  private connectEvents() {
    this.events?.close()
    const events = new EventSource("/oc/api/event")
    this.events = events
    events.onopen = () => this.store.set({ live: true })
    events.onerror = () => this.store.set({ live: false })
    events.onmessage = (message) => {
      let event: any
      try {
        event = JSON.parse(message.data)
      } catch {
        return
      }
      const sessionID = event?.data?.sessionID
      if (sessionID && sessionID === this.state.viewing.session?.id) this.scheduleRefresh(/delta/.test(event.type) ? 600 : 250)
      if (/execution|session\.(created|updated|deleted|status)|step\.ended|idle/.test(String(event.type))) this.scheduleSessions()
    }
  }

  private sessionsTimer?: ReturnType<typeof setTimeout>
  private scheduleSessions() {
    clearTimeout(this.sessionsTimer)
    this.sessionsTimer = setTimeout(() => void this.loadSessions(), 400)
  }

  private scheduleRefresh(ms: number) {
    clearTimeout(this.refreshTimer)
    this.refreshTimer = setTimeout(() => void this.loadTranscript(), ms)
  }

  async loadTranscript() {
    const id = this.state.viewing.session?.id
    if (!id) return
    try {
      const [transcript, inbox] = await Promise.all([this.client.transcript(id, 60), this.client.pendingInputs(id).catch(() => [])])
      if (this.state.viewing.session?.id === id) this.store.set({ transcript, inbox, loadingTranscript: false })
    } catch (error) {
      this.store.set({ loadingTranscript: false, error: error instanceof Error ? error.message : String(error) })
    }
  }

  open(session: Session) {
    const previous = this.state.viewing
    if (previous.session?.id === session.id) return
    localStorage.setItem("voice-lab.viewing", session.id)
    this.store.set({ viewing: { session, draftDirectory: session.directory }, transcript: [], inbox: [], loadingTranscript: true })
    void this.loadTranscript()
    void this.call.retarget(previous)
  }

  openDraft(directory?: string) {
    const previous = this.state.viewing
    localStorage.removeItem("voice-lab.viewing")
    const draftDirectory = directory ?? previous.session?.directory ?? previous.draftDirectory ?? this.state.projects[0]?.directory ?? ""
    this.store.set({ viewing: { draftDirectory, draftSessionID: newSessionID() }, transcript: [], inbox: [] })
    void this.call.retarget(previous)
  }

  setDraftDirectory(directory: string) {
    this.store.set((s) => ({ viewing: { ...s.viewing, draftDirectory: directory } }))
  }

  setPinned(id: string, pinned: boolean) {
    const pins = this.state.pins.filter((p) => p !== id)
    if (pinned) pins.push(id)
    localStorage.setItem(PINS_KEY, JSON.stringify(pins))
    this.store.set({ pins })
  }

  /** A typed send from the composer: steers by default, creates the draft's session first. */
  async send(text: string, delivery: "steer" | "queue") {
    let session = this.state.viewing.session
    if (!session) {
      const viewing = this.state.viewing
      session = await this.client.createSession(viewing.draftDirectory, viewing.draftSessionID ?? newSessionID())
      this.labSessions.add(session.id)
      this.open(session)
      void this.loadSessions()
    }
    await this.client.sendPrompt(session.id, text, delivery, newMessageID())
    this.scheduleRefresh(100)
  }

  async interrupt() {
    const id = this.state.viewing.session?.id
    if (id) await this.client.interrupt(id)
    this.scheduleRefresh(200)
  }

  async saveServer(body: { url: string; username?: string; password?: string; headers?: Record<string, string> }) {
    await fetch("/lab/server", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(body) })
    await this.reconnect()
  }

  async pair(text: string) {
    const response = await fetch("/lab/server/pair", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ text }) })
    if (!response.ok) throw new Error(((await response.json()) as any)?.error?.message ?? "Pairing failed")
    await this.reconnect()
  }

  async useLocalService() {
    await fetch("/lab/server/local", { method: "POST" })
    await this.reconnect()
  }

  private async reconnect() {
    await this.loadStatus()
    this.store.set({ sessions: [], transcript: [], viewing: { draftDirectory: "" } })
    await this.loadSessions()
    this.openDraft(this.state.projects[0]?.directory)
    this.connectEvents()
  }

  dispose() {
    this.events?.close()
    clearInterval(this.pollTimer)
  }
}
