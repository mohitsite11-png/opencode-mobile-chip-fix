// OpenCode V2 client: the routes and bodies the iOS app uses
// (OpenCode/Server/OpenCodeClient.swift). In the browser it talks to the lab
// server's /oc proxy, which adds the server's credentials; scripts can point
// it at the server directly with an Authorization header.

export type ModelRef = { id: string; providerID: string; variant?: string | null }

export type Session = {
  id: string
  title: string
  directory: string
  parentID?: string | null
  updatedAt: number
  model?: ModelRef
  /** time.idle / time.viewed (ms), for unread. */
  idle?: number
  viewed?: number
}

export type Project = { id: string; name: string; directory: string }

export type ToolCall = {
  name: string
  status: string
  input: unknown
  output: string[]
  error?: string
  /** A shell that moved to the background mid-run, keyed like its notice's `workID`. */
  movedToBackgroundKey?: string
}

/** One row of a transcript, IDs as the iOS client makes them. */
export type TranscriptItem =
  | { kind: "user"; id: string; text: string; raw: string; metadata?: Record<string, unknown> }
  | { kind: "text"; id: string; messageID: string; text: string }
  | { kind: "tool"; id: string; messageID: string; call: ToolCall }
  | { kind: "error"; id: string; messageID: string; text: string }
  /** A shell or subagent finishing (a synthetic message), with the work it reports on. */
  | { kind: "notice"; id: string; text: string; workID?: string }

export type PendingInput = { id: string; text: string; delivery: "steer" | "queue"; isCompaction: boolean; notice?: string }

export type Model = {
  /** provider/key, what list_models hands out. */
  id: string
  key: string
  modelID: string
  providerID: string
  name: string
  variants: string[]
}

export type PermissionRequest = { id: string; sessionID: string; action: string; resources: string[] }
export type FormField = {
  key: string
  type: string
  title?: string
  description?: string
  options?: { value: string; label: string }[]
  required?: boolean
}
export type FormRequest = { id: string; sessionID: string; title: string; fields: FormField[] }

export class OpenCodeError extends Error {
  constructor(
    message: string,
    readonly status?: number,
    /** The request may have reached the server (a timeout or dropped connection). */
    readonly mayHaveReachedServer = false,
  ) {
    super(message)
  }
}

export type Transport = { base: string; headers?: Record<string, string>; fetch?: typeof fetch }

export const newMessageID = () => "msg_" + crypto.randomUUID().replace(/-/g, "")

/**
 * The app's client-made session IDs (`PromptOutbox.newSessionID`): `ses_`,
 * then a sortable time part, then random characters, like the server's own.
 */
export function newSessionID(now = Date.now()): string {
  // Descending, like the server's own session IDs: ~(ms * 0x1000 + 1), its low 48 bits.
  const value = ~(BigInt(now) * 0x1000n + 1n) & 0xffffffffffffn
  const time = value.toString(16).padStart(12, "0")
  const random = crypto.randomUUID().replace(/-/g, "").toUpperCase().slice(0, 14)
  return `ses_${time}${random}`
}

export const folder = (directory: string) => directory.split("/").filter(Boolean).pop() ?? directory

export class OpenCodeClient {
  constructor(private readonly transport: Transport) {}

  async request<T = any>(
    path: string,
    init: { method?: string; body?: unknown; query?: Record<string, string | undefined>; timeoutMs?: number } = {},
  ): Promise<T> {
    const url = new URL(this.transport.base.replace(/\/$/, "") + path, globalThis.location?.href ?? "http://localhost")
    for (const [k, v] of Object.entries(init.query ?? {})) if (v !== undefined) url.searchParams.set(k, v)
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), init.timeoutMs ?? 15_000)
    let response: Response
    try {
      response = await (this.transport.fetch ?? fetch)(url, {
        method: init.method ?? "GET",
        headers: { ...this.transport.headers, ...(init.body !== undefined ? { "content-type": "application/json" } : {}) },
        body: init.body !== undefined ? JSON.stringify(init.body) : undefined,
        signal: controller.signal,
      })
    } catch (error) {
      const timedOut = controller.signal.aborted
      throw new OpenCodeError(timedOut ? `OpenCode ${path} timed out` : `Couldn’t reach OpenCode (${String(error)})`, undefined, true)
    } finally {
      clearTimeout(timer)
    }
    const text = await response.text()
    if (!response.ok) {
      let message = text.slice(0, 300)
      try {
        const json = JSON.parse(text)
        message = json?.message ?? json?.error?.message ?? json?.data?.message ?? message
      } catch {}
      throw new OpenCodeError(`OpenCode ${init.method ?? "GET"} ${path} → ${response.status}: ${message}`, response.status, response.status >= 500)
    }
    return (text ? JSON.parse(text) : {}) as T
  }

  static session(d: any): Session {
    return {
      id: d.id,
      // As the app reads it: an empty title is "Untitled session".
      title: String(d.title ?? "").trim() || "Untitled session",
      directory: d.location?.directory ?? d.directory ?? "",
      parentID: d.parentID ?? null,
      updatedAt: d.time?.updated ?? d.time?.created ?? 0,
      model: d.model ? { id: d.model.id, providerID: d.model.providerID, variant: d.model.variant ?? null } : undefined,
      idle: d.time?.idle ?? undefined,
      viewed: d.time?.viewed ?? undefined,
    }
  }

  async info() {
    return this.request<{ version: string; urls?: string[] }>("/api/info", { timeoutMs: 5000 })
  }

  /** Projects, root sessions (newest 50) and the running set, as Home reads them. */
  async homeSnapshot(): Promise<{ projects: Project[]; sessions: Session[]; active: Set<string> }> {
    const [projects, sessions, active] = await Promise.all([
      this.request<any[]>("/api/project"),
      this.request<{ data: any[] }>("/api/session", { query: { parentID: "null", order: "desc", limit: "50" } }),
      this.activeIDs(),
    ])
    return {
      projects: projects
        .slice()
        .sort((a, b) => (b.time?.active ?? 0) - (a.time?.active ?? 0))
        .map((p) => ({ id: p.id, name: p.name ?? folder(p.canonical ?? ""), directory: p.canonical ?? "" }))
        .filter((p) => p.directory),
      sessions: sessions.data.map(OpenCodeClient.session),
      active,
    }
  }

  async activeIDs(): Promise<Set<string>> {
    const result = await this.request<{ data: Record<string, unknown> }>("/api/session/active")
    return new Set(Object.keys(result.data ?? {}))
  }

  async isSessionActive(id: string) {
    return (await this.activeIDs()).has(id)
  }

  async searchSessions(query: string, limit = 20): Promise<Session[]> {
    const result = await this.request<{ data: any[] }>("/api/session", {
      query: { search: query, parentID: "null", order: "desc", limit: String(limit) },
    })
    return result.data.map(OpenCodeClient.session)
  }

  async getSession(id: string): Promise<Session> {
    return OpenCodeClient.session((await this.request<{ data: any }>(`/api/session/${id}`)).data)
  }

  /** Oldest first, like `requestTranscript` (newest `limit` messages). */
  async transcript(id: string, limit = 40): Promise<TranscriptItem[]> {
    const result = await this.request<{ data: any[] }>(`/api/session/${id}/message`, { query: { order: "desc", limit: String(limit) } })
    return result.data.slice().reverse().flatMap(transcriptItems)
  }

  async message(sessionID: string, messageID: string): Promise<TranscriptItem[]> {
    return transcriptItems((await this.request<{ data: any }>(`/api/session/${sessionID}/message/${messageID}`)).data)
  }

  /** POST /prompt (V2 admits an ID once, so a retry can't duplicate). Returns the message ID. */
  async sendPrompt(sessionID: string, text: string, delivery: "steer" | "queue" | undefined, id = newMessageID()): Promise<string> {
    await this.request(`/api/session/${sessionID}/prompt`, { method: "POST", body: { id, text, ...(delivery ? { delivery } : {}) }, timeoutMs: 30_000 })
    return id
  }

  /** Whether the session holds this prompt, delivered or still in its inbox. */
  async holdsPrompt(sessionID: string, messageID: string) {
    try {
      await this.request(`/api/session/${sessionID}/message/${messageID}`)
      return true
    } catch {}
    return (await this.pendingInputs(sessionID)).some((p) => p.id === messageID)
  }

  /** `sendPromptConfirming`: one ID for every attempt, read back when the send ends in doubt. */
  async sendPromptConfirming(sessionID: string, text: string, delivery: "steer" | "queue"): Promise<string> {
    const id = newMessageID()
    try {
      return await this.sendPrompt(sessionID, text, delivery, id)
    } catch (error) {
      if (!(error instanceof OpenCodeError) || !error.mayHaveReachedServer) throw error
      if (await this.holdsPrompt(sessionID, id).catch(() => false)) return id
      const doubt = new OpenCodeError("The connection dropped after the message was sent, so it may have arrived.", error.status, true)
      ;(doubt as any).unconfirmedPromptID = id
      throw doubt
    }
  }

  async createSession(directory: string, id: string = newSessionID()): Promise<Session> {
    const result = await this.request<{ data: any }>("/api/session", { method: "POST", body: { id, location: { directory } } })
    return OpenCodeClient.session(result.data)
  }

  async switchModel(sessionID: string, model: ModelRef) {
    await this.request(`/api/session/${sessionID}/model`, {
      method: "POST",
      body: { model: { id: model.id, providerID: model.providerID, ...(model.variant ? { variant: model.variant } : {}) } },
    })
  }

  async interrupt(sessionID: string): Promise<boolean> {
    const result = await this.request<{ interrupted: boolean }>(`/api/session/${sessionID}/interrupt`, { method: "POST", query: { resume: "true" } })
    return !!result.interrupted
  }

  async moveToBackground(sessionID: string) {
    await this.request(`/api/session/${sessionID}/background`, { method: "POST", timeoutMs: 5000 })
  }

  /** `moveToBackgroundBeforeSteer`: once, silent. */
  async moveToBackgroundBeforeSteer(sessionID: string) {
    await this.moveToBackground(sessionID).catch(() => {})
  }

  /**
   * `requestWaitForIdle`: the server's long poll, re-armed while the run is
   * live. Resolves when idle; rejects past `limitMs` or on errors.
   */
  async waitForIdle(sessionID: string, limitMs = 90_000): Promise<boolean> {
    const deadline = Date.now() + limitMs
    while (Date.now() < deadline) {
      try {
        await this.request(`/api/experimental/session/${sessionID}/wait`, { method: "POST", timeoutMs: Math.min(60_000, deadline - Date.now()) })
        return true
      } catch {
        if (!(await this.isSessionActive(sessionID).catch(() => true))) return true
        if (Date.now() >= deadline) return false
        await new Promise((r) => setTimeout(r, 1000))
      }
    }
    return false
  }

  async pendingInputs(sessionID: string): Promise<PendingInput[]> {
    const result = await this.request<{ data: any[] }>(`/api/session/${sessionID}/inbox`)
    return result.data
      .filter((item) => item.type !== "move")
      .map((item) => ({
        id: item.id,
        text: String(item.payload?.metadata?.displayText ?? item.payload?.text ?? "").trim(),
        delivery: item.delivery === "queue" ? "queue" : "steer",
        isCompaction: item.type === "compaction",
        notice: item.type === "synthetic" ? String(item.payload?.description ?? "notice") : undefined,
      }))
  }

  async setPendingInputDelivery(sessionID: string, inputID: string, delivery: "steer" | "queue") {
    await this.request(`/api/session/${sessionID}/inbox/${inputID}`, { method: "PATCH", body: { delivery } })
  }

  async cancelPendingInput(sessionID: string, inputID: string) {
    await this.request(`/api/session/${sessionID}/inbox/${inputID}`, { method: "DELETE" })
  }

  /** Location-scoped: boots that location's services. Only on request, never fanned out. */
  async pendingRequests(sessionIDs: string[], directory: string): Promise<{ permissions: PermissionRequest[]; forms: FormRequest[] }> {
    const query = { "location[directory]": directory }
    const [permissions, forms] = await Promise.all([
      this.request<{ data: PermissionRequest[] }>("/api/permission/request", { query, timeoutMs: 60_000 }),
      this.request<{ data: FormRequest[] }>("/api/form", { query, timeoutMs: 60_000 }),
    ])
    const family = new Set(sessionIDs)
    return {
      permissions: permissions.data.filter((p) => family.has(p.sessionID)),
      forms: forms.data.filter((f) => f.sessionID === "global" || family.has(f.sessionID)),
    }
  }

  async replyPermission(sessionID: string, requestID: string, decision: "once" | "always" | "reject") {
    await this.request(`/api/session/${sessionID}/permission/${requestID}/reply`, { method: "POST", body: { decision } })
  }

  async replyForm(sessionID: string, formID: string, answer: Record<string, unknown>) {
    await this.request(`/api/session/${sessionID}/form/${formID}/reply`, { method: "POST", body: { answer } })
  }

  async cancelForm(sessionID: string, formID: string) {
    await this.request(`/api/session/${sessionID}/form/${formID}`, { method: "DELETE" })
  }

  async modelCatalog(directory?: string): Promise<{ models: Model[]; defaultModel?: Model }> {
    const query = directory ? { "location[directory]": directory } : {}
    const result = await this.request<{ data: any[] }>("/api/model", { query, timeoutMs: 20_000 })
    const model = (m: any): Model => {
      const key = m.id && m.id !== m.modelID ? m.id : m.modelID
      return {
        id: `${m.providerID}/${key}`,
        key,
        modelID: m.modelID,
        providerID: m.providerID,
        name: m.name,
        variants: (m.variants ?? []).map((v: any) => v.id).filter((v: string) => v !== "default"),
      }
    }
    const models = result.data.filter((m) => m.enabled && m.status === "active").map(model)
    const fallback = await this.request<{ data: any }>("/api/model/default", { query, timeoutMs: 20_000 }).catch(() => undefined)
    return { models, defaultModel: fallback?.data ? model(fallback.data) : undefined }
  }
}

/** `OpenCodeClient.transcriptItems(for:)`: user text, assistant text parts, tools, errors. */
export function transcriptItems(message: any): TranscriptItem[] {
  if (!message) return []
  if (message.type === "user") {
    const raw = String(message.text ?? "")
    const display = typeof message.metadata?.displayText === "string" ? message.metadata.displayText : raw
    const text = display.trim()
    return text ? [{ kind: "user", id: message.id, text, raw, metadata: message.metadata }] : []
  }
  if (message.type === "assistant") {
    let ordinal = 0
    const items: TranscriptItem[] = []
    for (const part of message.content ?? []) {
      if (part.type === "text") {
        const id = `${message.id}-text-${ordinal++}`
        const text = String(part.text ?? "").trim()
        if (text) items.push({ kind: "text", id, messageID: message.id, text })
      } else if (part.type === "tool") {
        items.push({
          kind: "tool",
          id: `${message.id}-tool-${part.id ?? "unknown"}`,
          messageID: message.id,
          call: {
            name: part.name ?? "tool",
            status: part.state?.status ?? "",
            input: part.state?.input ?? null,
            output: (part.state?.content ?? []).filter((c: any) => c.type === "text").map((c: any) => String(c.text ?? "").slice(0, 20_000)),
            error: part.state?.error?.message,
            movedToBackgroundKey: movedToBackgroundKey(part),
          },
        })
      }
    }
    if (message.error) items.push({ kind: "error", id: `${message.id}-error`, messageID: message.id, text: runErrorText(message.error) })
    return items
  }
  if (message.type === "synthetic") {
    const workID = backgroundNoticeKey(message.metadata)
    return [{ kind: "notice", id: message.id, text: String(message.description ?? message.text ?? "Session update").slice(0, 300), workID }]
  }
  if (message.type === "shell") {
    return [
      {
        kind: "tool",
        id: message.id,
        messageID: message.id,
        call: { name: "shell", status: message.status ?? "", input: { command: message.command ?? "" }, output: [message.output?.output ?? ""].filter(Boolean) },
      },
    ]
  }
  return []
}

/** `movedToBackgroundKey` (OpenCodeClient.swift @ fix/voice-steer-result). One launched in the background on purpose has none. */
function movedToBackgroundKey(part: any): string | undefined {
  const state = part.state
  if (state?.metadata?.status !== "running") return undefined
  if (state.input?.background === true) return undefined
  if (typeof state.metadata.shellID === "string") return `shell:${state.metadata.shellID}`
  return undefined
}

function backgroundNoticeKey(metadata: any): string | undefined {
  if (metadata?.source === "shell" && typeof metadata.shellID === "string") return `shell:${metadata.shellID}`
  if (metadata?.source === "subagent" && typeof metadata.childID === "string") return `subagent:${metadata.childID}`
  return undefined
}

export function runErrorText(error: any): string {
  return String(error?.message ?? error?.data?.message ?? error?.type ?? "The run failed")
}
