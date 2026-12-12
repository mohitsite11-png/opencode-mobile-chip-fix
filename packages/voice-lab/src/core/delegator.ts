// VoiceDelegator + VoiceDelegatorWorkspace (VoiceDelegator.swift,
// VoiceDelegatorWorkspace.swift): the invisible gpt-6.1 agent behind a
// GPT-Live call. Instructions and tool schemas come from the Swift spec; the
// tools' behavior is ported here.
import { folder, newSessionID, OpenCodeError, type ModelRef, type OpenCodeClient, type Session, type TranscriptItem } from "./opencode.ts"
import type { VoiceSpec } from "./spec.ts"
import { backgroundWorkPending, excerpt, formatHandoff, formatRecentMessages, fullReply, fullReplyBackground, newestReplyBackground, pendingBackgroundPromptIDs, replyAfterPromptBackground, messagePage, messageText, newestReply, parseHandoff, replyAfterPrompt } from "./text.ts"

export type ToolCall = { callID: string; name: string; arguments: string }
export type DelegatorResponse = { id: string; calls: ToolCall[]; text: string; raw?: unknown }
export type InputItem = { role: "user"; content: string } | { type: "function_call_output"; call_id: string; output: string }
export type SentPrompt = { sessionID: string; title: string; promptID: string; topic?: string }

export type Trace =
  | { kind: "roundStarted"; round: number; input: InputItem[] }
  | { kind: "roundEnded"; round: number; label: string; detail?: string; failed: boolean; ms: number; usage?: unknown }
  | { kind: "toolStarted"; id: string; name: string; arguments: string }
  | { kind: "toolEnded"; id: string; result: string; ms: number }

export type Outcome = { reply: string; responseID?: string; unanswered: SentPrompt[] }

/** Overrides for experiments: model, instructions, reasoning effort. */
export type DelegatorOverrides = { model?: string; instructions?: string; effort?: string }

/** Calls the Responses API through the lab server's proxy (it holds the key). */
export type Responder = (body: Record<string, unknown>) => Promise<any>

export function requestText(viewing: string, conversation: string[], request: string) {
  return `${viewing}\nRecent voice conversation:\n${conversation.length ? conversation.join("\n") : "(none)"}\n\nThe user's request: ${request || "(see conversation)"}`
}

export function requestBody(spec: VoiceSpec, input: InputItem[], previousResponseID: string | undefined, o: DelegatorOverrides = {}) {
  return {
    model: o.model || spec.delegator.model,
    instructions: o.instructions ?? spec.delegator.instructions,
    tools: spec.delegator.tools,
    reasoning: { effort: o.effort || "low" },
    input,
    ...(previousResponseID ? { previous_response_id: previousResponseID } : {}),
  }
}

export function parseResponse(json: any): DelegatorResponse {
  if (json?.error?.message) throw new Error(json.error.message)
  const output: any[] = json?.output ?? []
  return {
    id: json?.id ?? "",
    calls: output
      .filter((item) => item.type === "function_call" && item.call_id && item.name)
      .map((item) => ({ callID: item.call_id, name: item.name, arguments: item.arguments ?? "{}" })),
    text: output
      .filter((item) => item.type === "message")
      .flatMap((item) => item.content ?? [])
      .filter((c: any) => c.type === "output_text")
      .map((c: any) => c.text)
      .join(" ")
      .trim(),
    raw: json,
  }
}

export type Tools = {
  run: (call: ToolCall) => Promise<string>
  sent: () => SentPrompt[]
  trace: (trace: Trace) => void
}

/** `VoiceDelegatorClient.run`: model rounds until a spoken answer, running tools between. */
export async function runDelegator(args: {
  spec: VoiceSpec
  respond: Responder
  request: string
  previousResponseID?: string
  tools: Tools
  overrides?: DelegatorOverrides
  signal?: AbortSignal
}): Promise<Outcome> {
  const { spec, respond, tools } = args
  let previous = args.previousResponseID
  let input: InputItem[] = [{ role: "user", content: args.request }]
  const maxRounds = spec.delegator.maxRounds
  for (let round = 0; round < maxRounds; round++) {
    if (args.signal?.aborted) throw new Error("Cancelled")
    tools.trace({ kind: "roundStarted", round, input })
    const started = performance.now()
    let response: DelegatorResponse
    try {
      response = parseResponse(await respond(requestBody(spec, input, previous, args.overrides)))
    } catch (error) {
      tools.trace({ kind: "roundEnded", round, label: "Failed", detail: String(error instanceof Error ? error.message : error), failed: true, ms: performance.now() - started })
      throw error
    }
    tools.trace({
      kind: "roundEnded",
      round,
      label: response.calls.length ? "Plan: " + response.calls.map((c) => c.name).join(", ") : "Answer",
      detail: response.text || undefined,
      failed: false,
      ms: performance.now() - started,
      usage: (response.raw as any)?.usage,
    })
    previous = response.id || previous
    if (!response.calls.length) return { reply: response.text || "Done.", responseID: previous, unanswered: tools.sent() }
    const outputs: InputItem[] = []
    for (const call of response.calls) {
      tools.trace({ kind: "toolStarted", id: call.callID, name: call.name, arguments: call.arguments })
      const t = performance.now()
      const output = await tools.run(call)
      tools.trace({ kind: "toolEnded", id: call.callID, result: output, ms: performance.now() - t })
      outputs.push({ type: "function_call_output", call_id: call.callID, output })
    }
    if (round === maxRounds - 2) outputs.push({ role: "user", content: spec.delegator.lastRoundNote })
    input = outputs
  }
  return { reply: spec.delegator.outOfRoundsReply, responseID: previous, unanswered: tools.sent() }
}

// MARK: Workspace

export type Board = {
  sessions: Session[]
  busyIDs: Set<string>
  pinnedIDs: string[]
  isLive: boolean
}

export type WorkspaceStart = {
  viewing?: Session
  draftDirectory: string
  draftModel?: ModelRef
  draftSessionID?: string
  transcriptDelta: string[]
  /** Sessions that already have the long header this call. */
  explained: Set<string>
  board: () => Board | undefined
  viewingNeedsInput: boolean
  watchedPromptIDs: Record<string, string[]>
  callLogSnapshot: () => unknown
  favoriteModelIDs: Set<string>
}

export type WorkspaceEffects = {
  open: (session: Session) => void
  setPinned: (session: Session, pinned: boolean) => void
  openDraft: (directory?: string) => void
  switchedModel: (sessionID: string | undefined, model: ModelRef) => void
  endCall: () => void
  explained: (sessionID: string) => void
  sent: (sessionID: string, promptID: string, text: string) => void
  answered: (sessionID: string, reply: string | undefined, promptIDs: string[]) => void
  tracked: (prompt: SentPrompt) => void
  /** A wait on a session began or ended (the fix policy holds its result for this request). */
  waiting?: (sessionID: string, isWaiting: boolean) => void
  /** The call log only (the app never appends these to GPT-Live). */
  note: (text: string) => void
}

/** What the lab may not do to a real server, for safe experiments. */
export type Guard = { readOnly: boolean; allowedSessionIDs?: Set<string> }

const SORTED_VARIANTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
const sortVariants = (ids: string[]) =>
  ids
    .map((v, i) => [v, SORTED_VARIANTS.indexOf(v) < 0 ? SORTED_VARIANTS.length + i : SORTED_VARIANTS.indexOf(v)] as const)
    .sort((a, b) => a[1] - b[1])
    .map(([v]) => v)
const variantLabel = (id: string) => ({ none: "Off", xhigh: "Extra High", max: "Max" })[id] ?? id[0]!.toUpperCase() + id.slice(1)

export class Workspace {
  private viewing?: Session
  private draftModel?: ModelRef
  private usedDraftSessionID = false
  private explained: Set<string>
  private pinChanges = new Map<string, boolean>()
  private prompts: SentPrompt[] = []
  private answered = new Set<string>()

  constructor(
    private readonly client: OpenCodeClient,
    private readonly spec: VoiceSpec,
    private readonly start: WorkspaceStart,
    private readonly effects: WorkspaceEffects,
    private readonly guard: Guard = { readOnly: false },
    /** Branch policy (fix/voice-steer-result): reads know about work a steer moved to the background. */
    private readonly background = false,
  ) {
    this.viewing = start.viewing
    this.draftModel = start.draftModel
    this.explained = new Set(start.explained)
  }

  tools(trace: (t: Trace) => void): Tools {
    return { run: (call) => this.run(call), sent: () => this.prompts.filter((p) => !this.answered.has(p.promptID)), trace }
  }

  async run(call: ToolCall): Promise<string> {
    let args: Record<string, any> = {}
    try {
      args = JSON.parse(call.arguments || "{}") ?? {}
    } catch {}
    try {
      return await this.perform(call.name, args)
    } catch (error) {
      const result: Record<string, unknown> = { error: error instanceof Error ? error.message : String(error) }
      const id = (error as any)?.unconfirmedPromptID
      if (id) {
        result.error = `${result.error} Check with read_session before sending it again.`
        result.may_have_arrived = true
        result.message_id = id
      }
      return json(result)
    }
  }

  private write(what: string, sessionID?: string) {
    if (this.guard.readOnly) throw new Error(`The lab is read-only: ${what} was not done.`)
    if (sessionID && this.guard.allowedSessionIDs && !this.guard.allowedSessionIDs.has(sessionID)) {
      throw new Error(`The lab only writes to its scratch sessions: ${what} was not done.`)
    }
  }

  private async perform(name: string, a: Record<string, any>): Promise<string> {
    const c = this.client
    switch (name) {
      case "list_sessions": {
        const board = this.start.board()
        const { sessions, running } = await this.listed(board)
        const limit = Math.min(a.limit ?? 15, 40)
        const filter = a.pinned_only ? "pinned" : a.filter
        const pins = this.pinOrder(board)
        let rows = sessions.filter((s) => !s.parentID).map((s) => this.status(s, running.has(s.id), pins))
        switch (filter) {
          case "pinned":
            rows = rows.filter((r) => r.pinned_order !== undefined).sort((x, y) => x.pinned_order! - y.pinned_order!)
            break
          case "unread":
            rows = rows.filter((r) => r.unread === true)
            break
          case "needs_input":
            rows = rows.filter((r) => r.needs_input !== false).sort((x, y) => (x.needs_input === true ? 0 : 1) - (y.needs_input === true ? 0 : 1))
            break
          case "running":
          case "working":
            rows = rows.filter((r) => r.working)
            break
          case undefined:
          case null:
          case "":
          case "all":
            break
          default:
            throw new Error(`Unknown filter ${filter}; use pinned, unread, needs_input, or running.`)
        }
        return json(rows.slice(0, limit))
      }
      case "search_sessions": {
        const query = str(a, "query")
        const limit = Math.min(a.limit ?? 8, 20)
        const board = this.start.board()
        const { sessions, running } = await this.listed(board, true)
        const search = new SessionSearch(query)
        const local = sessions.filter((s) => !s.parentID && search.score(s) !== undefined)
        let found: Session[] = []
        try {
          found = await c.searchSessions(query, 20)
          if (!found.length && search.longestTerm && search.longestTerm !== search.phrase) found = await c.searchSessions(search.longestTerm, 20)
        } catch (error) {
          if (!local.length) throw new Error("Couldn’t search sessions, and no recent session matched.")
        }
        const seen = new Set<string>()
        const matches = [...local, ...found]
          .filter((s) => !seen.has(s.id) && seen.add(s.id))
          .sort((x, y) => (search.score(y) ?? 0) - (search.score(x) ?? 0) || y.updatedAt - x.updatedAt)
        const pins = this.pinOrder(board)
        return json(matches.slice(0, limit).map((s) => this.status(s, running.has(s.id), pins)))
      }
      case "pin_session":
      case "unpin_session": {
        const session = await this.target(a)
        const pin = name === "pin_session"
        this.pinChanges.set(session.id, pin)
        this.effects.setPinned(session, pin)
        this.effects.note(`${pin ? "Pinned" : "Unpinned"} “${session.title}”.`)
        return json({ [pin ? "pinned" : "unpinned"]: session.title })
      }
      case "new_session_draft": {
        const directory: string | undefined = a.directory
        this.viewing = undefined
        this.effects.openDraft(directory)
        this.effects.note(`Opened a new session draft${directory ? ` in ${folder(directory)}` : ""} on the user’s screen.`)
        return json({ opened: "new session draft", project: directory ? folder(directory) : "most recent" })
      }
      case "list_projects": {
        const snapshot = await c.homeSnapshot()
        return json(snapshot.projects.slice(0, 20).map((p) => ({ name: p.name, directory: p.directory })))
      }
      case "open_session": {
        const session = await c.getSession(str(a, "session_id"))
        this.open(session)
        return json({ opened: session.title })
      }
      case "read_session": {
        const session = await this.target(a)
        if (a.message_id) {
          const messageID = String(a.message_id)
          const serverMessageID = messageID.split("-text-")[0]!
          const items = await c.message(session.id, serverMessageID)
          const text = messageText(items, messageID)
          if (text === undefined) throw new Error(`No text in message ${messageID} of “${session.title}”; pass a message_id from a read.`)
          const offset = Math.max(0, a.offset ?? 0)
          const isUser = items.some((i) => i.kind === "user" && i.id === messageID)
          return json({
            title: session.title,
            message_id: messageID,
            role: isUser ? "user" : "assistant",
            total_characters: text.length,
            offset,
            text: messagePage(text, messageID, offset, this.spec),
          })
        }
        const limit = a.limit ?? 8
        const running = await c.isSessionActive(session.id)
        const items = await c.transcript(session.id, 40)
        const messages = formatRecentMessages(items, this.spec, true, this.background).slice(-limit)
        const latestID = this.prompts.filter((p) => p.sessionID === session.id).at(-1)?.promptID
        const backgroundWork = this.background && backgroundWorkPending(items, latestID)
        if (!running && !backgroundWork) this.reportAnswered(session.id, items, true)
        return json({ title: session.title, working: running || backgroundWork, messages, ...(backgroundWork ? { background_work_running: true } : {}) })
      }
      case "send_message": {
        const session = await this.target(a)
        const delivery = a.delivery === "queue" ? "queue" : "steer"
        const attach = !!a.attach_call_log
        const outcome = await this.send(str(a, "text"), session, delivery, attach)
        return json({
          sent_to: session.title,
          delivery,
          message_id: outcome.promptID,
          ...(outcome.callLogAttached ? { call_log_attached: true } : {}),
        })
      }
      case "send_call_log": {
        const session = await this.target(a)
        const note = String(a.note ?? "").trim()
        const outcome = await this.send(note || "Inspect the attached voice call log from this call.", session, "steer", true)
        return json({ sent_to: session.title, message_id: outcome.promptID, call_log_attached: outcome.callLogAttached })
      }
      case "list_requests": {
        const session = await this.target(a)
        const pending = await c.pendingRequests([session.id], session.directory)
        return json({
          session: session.title,
          permissions: pending.permissions.map((p) => ({ request_id: p.id, action: p.action, resources: p.resources })),
          questions: pending.forms.map((f) => ({
            form_id: f.id,
            title: f.title,
            fields: f.fields.map((field) => ({
              key: field.key,
              type: field.type,
              ...(field.title ? { title: field.title } : {}),
              ...(field.description ? { description: field.description } : {}),
              ...(field.options ? { options: field.options.map((o) => ({ value: o.value, label: o.label })) } : {}),
              ...(field.required ? { required: true } : {}),
            })),
          })),
        })
      }
      case "reply_permission": {
        const session = await this.target(a)
        const decision = str(a, "decision")
        if (!["once", "always", "reject"].includes(decision)) throw new Error("decision must be once, always, or reject.")
        this.write("replying to a permission", session.id)
        await c.replyPermission(session.id, str(a, "request_id"), decision as "once")
        this.effects.note(decision === "reject" ? `Denied a permission in “${session.title}”.` : `Approved a permission in “${session.title}” (${decision}).`)
        return json({ replied: decision, session: session.title })
      }
      case "answer_question": {
        const session = await this.target(a)
        const formID = str(a, "form_id")
        if (!a.answers || typeof a.answers !== "object" || !Object.keys(a.answers).length) throw new Error("answers must map each field key to its value.")
        this.write("answering a question", session.id)
        await c.replyForm(session.id, formID, a.answers)
        this.effects.note(`Answered a question in “${session.title}”.`)
        return json({ answered: formID, session: session.title })
      }
      case "dismiss_question": {
        const session = await this.target(a)
        this.write("dismissing a question", session.id)
        await c.cancelForm(session.id, str(a, "form_id"))
        this.effects.note(`Dismissed a question in “${session.title}”.`)
        return json({ dismissed: true })
      }
      case "list_queued": {
        const session = await this.target(a)
        const inputs = await c.pendingInputs(session.id)
        return json(
          inputs
            .filter((i) => !i.isCompaction && !i.notice)
            .map((i) => ({ message_id: i.id, delivery: i.delivery, text: excerpt(parseHandoff(i.text)?.instruction ?? i.text, 300) })),
        )
      }
      case "steer_queued": {
        const session = await this.target(a)
        this.write("steering a queued message", session.id)
        await c.moveToBackgroundBeforeSteer(session.id)
        await c.setPendingInputDelivery(session.id, str(a, "message_id"), "steer")
        this.effects.note(`Switched a queued message in “${session.title}” to steering.`)
        return json({ delivery: "steer" })
      }
      case "cancel_queued": {
        const session = await this.target(a)
        this.write("cancelling a queued message", session.id)
        await c.cancelPendingInput(session.id, str(a, "message_id"))
        this.effects.note(`Cancelled a queued message in “${session.title}”.`)
        return json({ cancelled: true })
      }
      case "end_call":
        this.effects.endCall()
        return json({ ending: "after your reply is spoken; make it a short goodbye" })
      case "set_user_looking": {
        // The lab records it in the log only; its requests keep the app's default (not looking).
        const looking = a.looking === true
        this.effects.note(looking ? "The user is looking at the screen." : "The user isn’t looking at the screen.")
        return json(looking ? { looking: true } : { looking: false, note: "Describe results in words from now on, without pointing at the screen." })
      }
      case "create_session": {
        const directory = str(a, "directory")
        this.write("creating a session")
        let id = newSessionID()
        if (!this.usedDraftSessionID && this.start.draftSessionID && directory === this.start.draftDirectory) {
          this.usedDraftSessionID = true
          id = this.start.draftSessionID
        }
        const model = await this.newSessionModel()
        const created = await c.createSession(directory, id)
        const result: Record<string, unknown> = { created: created.id, project: folder(created.directory) }
        let session = created
        let refused = false
        if (model) {
          try {
            await c.switchModel(created.id, model.ref)
            session = { ...session, model: model.ref }
          } catch (error) {
            if (model.chosen) {
              refused = true
              result.model_error = `The session was created, but its model couldn’t be set, so nothing was sent to it: ${message(error)}`
            }
          }
        }
        session = await c.getSession(created.id).then((s) => ({ ...s, model: session.model ?? s.model })).catch(() => session)
        this.guard.allowedSessionIDs?.add(created.id)
        this.open(session)
        if (refused) return json(result)
        if (a.text) {
          try {
            await this.send(String(a.text), session, "steer", false, true)
          } catch (error) {
            result.send_error = message(error)
          }
        }
        return json(result)
      }
      case "wait_for_session": {
        const session = await this.target(a)
        this.effects.waiting?.(session.id, true)
        let items: TranscriptItem[]
        let finished: boolean
        let backgroundWork = false
        const latestID = this.prompts.filter((p) => p.sessionID === session.id).at(-1)?.promptID
        try {
          finished = await c.waitForIdle(session.id, 90_000).catch(() => false)
          items = await c.transcript(session.id, 40)
          backgroundWork = this.background && finished && backgroundWorkPending(items, latestID)
          if (finished && !backgroundWork) this.reportAnswered(session.id, items, false)
        } finally {
          this.effects.waiting?.(session.id, false)
        }
        const latest = this.background ? fullReplyBackground(items, latestID, this.spec) : fullReply(items, latestID, this.spec)
        return json({ finished: finished && !backgroundWork, latest_reply: latest ?? "", ...(backgroundWork ? { background_work_running: true } : {}) })
      }
      case "interrupt_session": {
        const session = await this.target(a)
        this.write("stopping a session", session.id)
        await c.interrupt(session.id)
        this.effects.note(`Stopped “${session.title}”.`)
        return json({ interrupted: session.title })
      }
      case "list_models": {
        const session = await this.modelTarget(a)
        const catalog = await c.modelCatalog(session?.directory ?? this.start.draftDirectory)
        const current = (session ? session.model : this.draftModel) ?? (catalog.defaultModel && { id: catalog.defaultModel.key, providerID: catalog.defaultModel.providerID })
        let models = catalog.models
        if (a.query) models = matchModels(models, String(a.query))
        const fav = this.start.favoriteModelIDs
        models = [...models.filter((m) => fav.has(m.id)), ...models.filter((m) => !fav.has(m.id))]
        const limit = Math.min(a.limit ?? 20, 50)
        return json({
          session: session?.title ?? "new session draft",
          matches: models.length,
          models: models.slice(0, limit).map((m) => {
            const isCurrent = !!current && m.providerID === current.providerID && m.key === current.id
            return {
              id: m.id,
              name: m.name,
              provider: m.providerID,
              variants: sortVariants(m.variants),
              favorite: fav.has(m.id),
              current: isCurrent,
              ...(isCurrent && current?.variant ? { current_variant: current.variant } : {}),
            }
          }),
        })
      }
      case "switch_model": {
        const session = await this.modelTarget(a)
        const catalog = await c.modelCatalog(session?.directory ?? this.start.draftDirectory)
        const wanted = str(a, "model")
        const model = catalog.models.find((m) => m.id === wanted) ?? catalog.models.find((m) => m.id.toLowerCase() === wanted.toLowerCase())
        if (!model) throw new Error(`No model ${wanted}; pass an id from list_models.`)
        const previous = session ? session.model : this.draftModel
        let variant: string | undefined
        if (a.variant) {
          if (!model.variants.includes(a.variant)) {
            const offered = sortVariants(model.variants)
            throw new Error(offered.length ? `${model.name} has no ${a.variant} variant; it offers ${offered.join(", ")}.` : `${model.name} has no variants; omit variant.`)
          }
          variant = a.variant
        } else variant = previous?.variant && model.variants.includes(previous.variant) ? previous.variant : undefined
        const ref: ModelRef = { id: model.key, providerID: model.providerID, variant: variant ?? null }
        if (session) {
          this.write("switching a session's model", session.id)
          await c.switchModel(session.id, ref)
        } else this.draftModel = ref
        this.effects.switchedModel(session?.id, ref)
        const label = model.name + (variant ? ` (${variantLabel(variant)})` : "")
        this.effects.note(session ? `Switched “${session.title}” to ${label}.` : `Set the new session draft’s model to ${label}.`)
        return json({ switched_to: model.name, variant: variant ?? "default", session: session?.title ?? "new session draft" })
      }
    }
    throw new Error(`Unknown tool ${name}`)
  }

  private async listed(board: Board | undefined, preferBoard = false) {
    if (preferBoard && board?.isLive) return { sessions: board.sessions, running: board.busyIDs }
    try {
      const snapshot = await this.client.homeSnapshot()
      return { sessions: snapshot.sessions, running: snapshot.active }
    } catch (error) {
      if (!board?.isLive) throw error
      return { sessions: board.sessions, running: board.busyIDs }
    }
  }

  private pinOrder(board: Board | undefined) {
    const order = (board?.pinnedIDs ?? []).filter((id) => this.pinChanges.get(id) !== false)
    for (const [id, pin] of [...this.pinChanges].sort()) if (pin && !order.includes(id)) order.push(id)
    return order
  }

  private status(session: Session, running: boolean, pins: string[]) {
    let needs: boolean | "unknown" = running ? "unknown" : false
    if (this.start.viewingNeedsInput && session.id === this.start.viewing?.id) needs = true
    const unread: boolean | "unknown" = session.idle !== undefined ? session.idle > (session.viewed ?? -1) : "unknown"
    const order = pins.indexOf(session.id)
    return {
      id: session.id,
      title: session.title,
      project: folder(session.directory),
      working: running,
      unread,
      needs_input: needs,
      pinned: order >= 0,
      on_screen: session.id === this.viewing?.id,
      ...(order >= 0 ? { pinned_order: order + 1 } : {}),
    }
  }

  private open(session: Session) {
    this.viewing = session
    this.effects.open(session)
    this.effects.note(`Opened “${session.title}” on the user’s screen.`)
  }

  private reportAnswered(sessionID: string, items: TranscriptItem[], showedRecentMessages: boolean) {
    const sent = this.prompts.filter((p) => p.sessionID === sessionID).map((p) => p.promptID)
    const tracked = this.start.watchedPromptIDs[sessionID] ?? []
    const pendingBg = this.background ? pendingBackgroundPromptIDs(items, [...tracked, ...sent]) : new Set<string>()
    let reply: string | undefined
    let promptIDs: string[]
    if (!sent.length) {
      const newest = this.background ? newestReplyBackground(items, tracked, this.spec) : newestReply(items, tracked, this.spec)
      reply = newest.reply
      const candidates = showedRecentMessages ? tracked : tracked.filter((t) => newest.promptIDs.has(t))
      promptIDs = candidates.filter((t) => !pendingBg.has(t))
    } else {
      const resolvedSent = sent.filter((id) => !pendingBg.has(id))
      resolvedSent.forEach((id) => this.answered.add(id))
      if (this.background) {
        reply = replyAfterPromptBackground(items, sent.at(-1), this.spec).reply
        // The result of backgrounded work answers every tracked prompt from the run that moved it, so none speaks it again.
        const newest = newestReplyBackground(items, tracked, this.spec)
        const also =
          reply !== undefined && newest.reply === reply
            ? tracked.filter((t) => newest.backgroundPromptIDs.has(t) && !resolvedSent.includes(t) && !pendingBg.has(t))
            : []
        promptIDs = [...resolvedSent, ...also]
      } else {
        reply = replyAfterPrompt(items, sent.at(-1), this.spec)
        promptIDs = resolvedSent
      }
    }
    this.effects.answered(sessionID, reply, promptIDs)
    return reply
  }

  /** A Voice message: the delegator's instruction, as the session shows it. */
  private async send(instruction: string, session: Session, delivery: "steer" | "queue", attachCallLog: boolean, isNewSession = false) {
    this.write("sending a message", session.id)
    const fresh = !this.explained.has(session.id)
    let inlineCallLog: string | undefined
    if (attachCallLog) {
      const log = this.start.callLogSnapshot()
      if (log) inlineCallLog = JSON.stringify(log).slice(0, 16_000)
    }
    const text = formatHandoff(this.spec, {
      instruction,
      transcriptDelta: this.start.transcriptDelta,
      context: `Session "${session.title}" in project "${folder(session.directory)}".`,
      header: fresh ? "full" : "continued",
      callLogAttached: !!inlineCallLog,
      inlineCallLog,
    })
    if (delivery === "steer" && !isNewSession) await this.client.moveToBackgroundBeforeSteer(session.id)
    const promptID = await this.client.sendPromptConfirming(session.id, text, delivery)
    this.effects.sent(session.id, promptID, text)
    if (fresh) {
      this.explained.add(session.id)
      this.effects.explained(session.id)
    }
    const sent: SentPrompt = { sessionID: session.id, title: session.title, promptID, topic: excerpt(instruction, 90) }
    this.prompts.push(sent)
    this.effects.tracked(sent)
    this.effects.note(`${delivery === "queue" ? "Queued for" : "Sent to"} “${session.title}”: ${instruction}`)
    return { promptID, callLogAttached: !!inlineCallLog }
  }

  private async target(a: Record<string, any>): Promise<Session> {
    if (a.session_id) return this.client.getSession(String(a.session_id))
    if (!this.viewing) throw new Error(`The user is on a new session draft in ${folder(this.start.draftDirectory)}; use create_session or pass session_id.`)
    return this.viewing
  }

  private async newSessionModel(): Promise<{ ref: ModelRef; chosen: boolean } | undefined> {
    if (!this.viewing && this.draftModel) return { ref: this.draftModel, chosen: true }
    const board = this.start.board()
    const sessions = board?.isLive ? board.sessions : await this.client.homeSnapshot().then((s) => s.sessions).catch(() => board?.sessions ?? [])
    const model = sessions.find((s) => s.model)?.model
    return model ? { ref: model, chosen: false } : undefined
  }

  private async modelTarget(a: Record<string, any>): Promise<Session | undefined> {
    const id = a.session_id || this.viewing?.id
    return id ? this.client.getSession(String(id)) : undefined
  }
}

const json = (value: unknown) => JSON.stringify(sortKeys(value))
function sortKeys(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(sortKeys)
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value as object).sort(([a], [b]) => (a < b ? -1 : 1)).map(([k, v]) => [k, sortKeys(v)]))
  }
  return value
}
const message = (error: unknown) => (error instanceof Error ? error.message : String(error))
function str(a: Record<string, any>, key: string): string {
  const value = a[key]
  if (typeof value !== "string" || !value) throw new OpenCodeError(`Missing ${key}.`)
  return value
}

function words(text: string) {
  return text
    .toLowerCase()
    .split(/[^\p{L}\p{N}.]+/u)
    .map((w) => w.replace(/^\.+|\.+$/g, ""))
    .filter(Boolean)
}

export function matchModels<T extends { name: string; id: string }>(models: T[], query: string): T[] {
  const terms = words(query)
  if (!terms.length) return models
  return models
    .map((model, index) => {
      const haystack = words(`${model.name} ${model.id}`)
      const hits = terms.filter((t) => haystack.some((w) => w.startsWith(t))).length
      return { model, index, hits }
    })
    .filter((m) => m.hits > 0)
    .sort((a, b) => b.hits - a.hits || a.index - b.index)
    .map((m) => m.model)
}

/** VoiceSessionSearch (VoiceSessionBoard.swift). */
export class SessionSearch {
  static filler = new Set(["a", "an", "the", "my", "our", "that", "this", "one", "ones", "session", "sessions", "about", "for", "on", "in", "of", "to", "and", "with", "chat", "conversation", "called", "named"])
  readonly phrase: string
  readonly terms: string[]
  constructor(query: string) {
    this.phrase = SessionSearch.normalize(query)
    const all = this.phrase.split(" ").filter(Boolean)
    const meaningful = all.filter((w) => !SessionSearch.filler.has(w))
    this.terms = meaningful.length ? meaningful : all
  }
  get longestTerm() {
    return this.terms.reduce<string | undefined>((best, t) => (!best || t.length > best.length ? t : best), undefined)
  }
  score(session: Session): number | undefined {
    if (!this.terms.length) return undefined
    const title = SessionSearch.normalize(session.title)
    if (title === this.phrase) return 100
    if (title.includes(this.phrase)) return 80
    const ws = (title + " " + SessionSearch.normalize(folder(session.directory))).split(" ").filter(Boolean)
    const joined = ws.join("")
    const matched = this.terms.filter(
      (t) => ws.some((w) => w.startsWith(t) || (t.length >= 5 && withinOneEdit(w, t))) || (t.length >= 4 && joined.includes(t)),
    ).length
    if (matched === this.terms.length) return 50 + matched * 5
    if (matched > 0 && matched * 2 >= this.terms.length) return 20 + matched * 5
    return undefined
  }
  static normalize(text: string) {
    return text
      .normalize("NFD")
      .replace(/\p{M}/gu, "")
      .toLowerCase()
      .replace(/[^\p{L}\p{N}]+/gu, " ")
      .trim()
  }
}

function withinOneEdit(a: string, b: string) {
  if (Math.abs(a.length - b.length) > 1) return false
  let i = 0
  let j = 0
  let edits = 0
  while (i < a.length && j < b.length) {
    if (a[i] === b[j]) {
      i++
      j++
      continue
    }
    if (++edits > 1) return false
    if (a.length > b.length) i++
    else if (a.length < b.length) j++
    else {
      i++
      j++
    }
  }
  return edits + (a.length - i) + (b.length - j) <= 1
}
