// VoiceCallCoordinator (VoiceCallClient.swift) for one Realtime session:
// server VAD with VoiceTurnTaking's floor (never a reply over the user or over
// playback), barge-in truncation, and `delegate` calls held briefly for the
// user's transcript. Not ported: standby rotation and reconnects.
import { fromBase64, summarize, toBase64, type AudioSink, type CoordinatorHooks, type SocketFactory } from "./call-types.ts"
import { TurnTaking } from "./gates.ts"
import type { FunctionTool } from "./spec.ts"

export type RealtimeConfig = {
  model: string
  voice: string
  instructions: string
  tools: FunctionTool[]
  transcriptionModel: string
  transcriptionLanguages: string[]
  turnEagerness: string
}

export class RealtimeCoordinator {
  private socket?: WebSocket
  private ready = false
  private finished = false
  private muted = false
  private config?: RealtimeConfig
  readonly floor = new TurnTaking()
  private currentResponseID?: string
  private cancelledResponseID?: string
  private cancelledItemID?: string
  private lastAssistantItemID?: string
  private serverReplyTimeout?: ReturnType<typeof setTimeout>
  private transcriptsOwed = 0
  private held: { callID: string; name: string; args: Record<string, unknown>; timer: ReturnType<typeof setTimeout> }[] = []
  private open = new Set<string>()
  private assistantText = new Map<string, string>()
  offset = 0

  constructor(
    private readonly timing: Record<string, number>,
    private readonly hooks: CoordinatorHooks,
    private readonly audio: AudioSink,
    private readonly socketFactory: SocketFactory,
  ) {}

  private session(config: RealtimeConfig) {
    return {
      type: "realtime",
      model: config.model,
      instructions: config.instructions,
      output_modalities: ["audio"],
      tool_choice: "auto",
      tools: config.tools.map((t) => ({ type: "function", name: t.name, description: t.description, parameters: t.parameters })),
      audio: {
        input: {
          format: { type: "audio/pcm", rate: 24000 },
          transcription: { model: config.transcriptionModel, languages: config.transcriptionLanguages },
          turn_detection: { type: "semantic_vad", eagerness: config.turnEagerness, create_response: true, interrupt_response: true },
        },
        output: { format: { type: "audio/pcm", rate: 24000 }, voice: config.voice },
      },
    }
  }

  start(config: RealtimeConfig) {
    this.config = config
    const socket = this.socketFactory(`/openai/realtime?model=${encodeURIComponent(config.model)}`)
    this.socket = socket
    socket.onopen = () => this.send({ type: "session.update", session: this.session(config) })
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
      if (!this.finished) this.finish(this.ready ? `The voice connection closed (${event.code}${event.reason ? `: ${event.reason}` : ""}).` : `Couldn’t start the call (${event.reason || event.code}).`)
    }
  }

  private send(event: Record<string, unknown>) {
    if (this.socket?.readyState !== WebSocket.OPEN) return false
    this.socket.send(JSON.stringify(event))
    if (event.type !== "input_audio_buffer.append") this.hooks.wire("out", event)
    return true
  }

  sendAudio(pcm: Int16Array) {
    if (!this.ready || this.muted) return
    this.send({ type: "input_audio_buffer.append", audio: toBase64(pcm) })
  }

  setMuted(muted: boolean) {
    this.muted = muted
    if (muted && this.floor.userSpeaking) {
      this.floor.owe()
      this.floor.userStoppedSpeaking()
      this.send({ type: "input_audio_buffer.commit" })
    }
  }

  /** Realtime replaces its instructions. */
  updateInstructions(instructions: string) {
    if (!this.config) return
    this.config = { ...this.config, instructions }
    this.send({ type: "session.update", session: this.session(this.config) })
  }

  /** Types a user turn (the lab's text box). */
  sendText(text: string) {
    this.send({ type: "conversation.item.create", item: { type: "message", role: "user", content: [{ type: "input_text", text }] } })
    this.requestResponse()
  }

  completeFunction(callID: string, output: string) {
    this.open.delete(callID)
    if (!this.send({ type: "conversation.item.create", item: { type: "function_call_output", call_id: callID, output } })) return
    this.requestResponse()
  }

  /** Context the model should hear (a result for a request it didn't wait on). */
  announce(text: string) {
    this.send({ type: "conversation.item.create", item: { type: "message", role: "system", content: [{ type: "input_text", text }] } })
    this.requestResponse()
  }

  end() {
    this.finish()
  }

  private requestResponse() {
    if (!this.ready) return this.floor.owe()
    if (this.floor.replyRequested()) this.send({ type: "response.create" })
  }

  private awaitServerReply() {
    clearTimeout(this.serverReplyTimeout)
    this.serverReplyTimeout = setTimeout(() => {
      if (this.floor.serverReplyTimedOut()) this.send({ type: "response.create" })
    }, TurnTaking.serverReplyGrace)
  }

  playbackDrained() {
    this.hooks.event({ type: "playbackFinished" })
    if (this.floor.playbackDrained()) this.send({ type: "response.create" })
  }

  private handle(event: any) {
    switch (event.type) {
      case "session.created":
        this.ready = true
        this.offset = performance.now()
        this.hooks.event({ type: "connected" })
        return
      case "input_audio_buffer.speech_started": {
        clearTimeout(this.serverReplyTimeout)
        const bargeIn = this.floor.userStartedSpeaking()
        if (bargeIn.cancelsResponse) {
          this.cancelledResponseID = this.currentResponseID
          this.cancelledItemID = bargeIn.truncateItemID ?? this.lastAssistantItemID
        }
        this.currentResponseID = undefined
        const played = this.audio.flush()
        this.hooks.marker(`Speech started; playing ${!!bargeIn.truncateItemID}, generating ${bargeIn.cancelsResponse}, heard ${Math.round(played)} ms`)
        if (bargeIn.truncateItemID) this.send({ type: "conversation.item.truncate", item_id: bargeIn.truncateItemID, content_index: 0, audio_end_ms: Math.round(played) })
        if (bargeIn.cancelsResponse) this.send({ type: "response.cancel" })
        this.hooks.event({ type: "userSpeechStarted" })
        return
      }
      case "input_audio_buffer.speech_stopped":
        this.transcriptsOwed++
        if (this.floor.userStoppedSpeaking()) this.awaitServerReply()
        return
      case "conversation.item.input_audio_transcription.delta":
        this.hooks.event({ type: "userTranscript", id: event.item_id, text: String(event.delta ?? ""), final: false })
        return
      case "conversation.item.input_audio_transcription.completed":
        this.transcriptsOwed = Math.max(0, this.transcriptsOwed - 1)
        this.hooks.event({ type: "userTranscript", id: event.item_id, text: String(event.transcript ?? ""), final: true })
        if (this.transcriptsOwed === 0) this.releaseHeld()
        return
      case "response.output_audio.delta": {
        if (this.cancelledResponseID && event.response_id === this.cancelledResponseID) return
        if (this.cancelledItemID && event.item_id === this.cancelledItemID) return
        if (event.item_id) this.lastAssistantItemID = event.item_id
        const pcm = fromBase64(String(event.delta ?? ""))
        if (pcm.length) this.floor.audioEnqueued(event.item_id)
        this.audio.enqueue(pcm, event.item_id)
        return
      }
      case "response.output_audio_transcript.delta": {
        const id = event.item_id ?? "rt-a"
        this.lastAssistantItemID = event.item_id ?? this.lastAssistantItemID
        this.assistantText.set(id, (this.assistantText.get(id) ?? "") + (event.delta ?? ""))
        this.hooks.event({ type: "assistantDelta", id, delta: String(event.delta ?? "") })
        return
      }
      case "response.output_audio_transcript.done": {
        const id = event.item_id ?? "rt-a"
        this.hooks.event({ type: "assistantDone", id, text: String(event.transcript ?? this.assistantText.get(id) ?? "") })
        return
      }
      case "response.function_call_arguments.done": {
        let args: Record<string, unknown> = {}
        try {
          args = JSON.parse(event.arguments || "{}")
        } catch {}
        const call = { callID: String(event.call_id), name: String(event.name), args }
        this.open.add(call.callID)
        const wait = this.timing.realtimeTranscriptWait ?? 1000
        if (call.name !== "delegate" || this.transcriptsOwed <= 0 || wait <= 0) {
          this.hooks.event({ type: "functionCall", ...call })
          return
        }
        this.held.push({ ...call, timer: setTimeout(() => ((this.transcriptsOwed = 0), this.releaseHeld()), wait) })
        return
      }
      case "response.created": {
        const id = event.response?.id
        this.currentResponseID = id
        this.lastAssistantItemID = undefined
        clearTimeout(this.serverReplyTimeout)
        if (this.floor.responseCreated()) {
          this.cancelledResponseID = id
          this.currentResponseID = undefined
          this.send({ type: "response.cancel" })
        }
        return
      }
      case "response.done": {
        const id = event.response?.id
        if (id && id === this.cancelledResponseID) {
          this.cancelledResponseID = undefined
          this.cancelledItemID = undefined
          if (this.currentResponseID && this.currentResponseID !== id) return
        }
        if (this.currentResponseID === id) this.currentResponseID = undefined
        if (this.floor.responseDone()) this.send({ type: "response.create" })
        return
      }
      case "error": {
        const e = event.error ?? {}
        if (e.code === "conversation_already_has_active_response") return this.floor.requestRejected()
        const classification = [e.type, e.code, e.message].filter(Boolean).join(" ").toLowerCase()
        if (["authentication", "invalid_api_key", "api key", "permission", "insufficient_quota", "quota", "billing", "model_not_found"].some((m) => classification.includes(m))) {
          this.hooks.event({ type: "serviceError", message: e.message ?? "Voice error" })
          return this.finish(e.message)
        }
        if (e.code === "session_expired") return this.finish("The voice session expired.")
        this.hooks.marker(`Realtime race ignored: ${e.code ?? ""} ${e.message ?? ""}`.trim())
        return
      }
      case "lab.relay_error":
        this.hooks.marker(event.message)
        return
    }
  }

  private releaseHeld() {
    const held = this.held
    this.held = []
    for (const h of held) {
      clearTimeout(h.timer)
      this.hooks.event({ type: "functionCall", callID: h.callID, name: h.name, args: h.args })
    }
  }

  private finish(error?: string) {
    if (this.finished) return
    this.finished = true
    clearTimeout(this.serverReplyTimeout)
    for (const h of this.held) clearTimeout(h.timer)
    this.audio.flush()
    try {
      this.socket?.close()
    } catch {}
    this.hooks.event({ type: "ended", error })
  }
}
