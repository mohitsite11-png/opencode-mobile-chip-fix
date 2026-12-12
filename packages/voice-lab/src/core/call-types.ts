// The seam between a voice engine's coordinator and the call (the app's
// VoiceCallEvent), plus what the lab records for its debug panel.

export type CallEvent =
  | { type: "connected" }
  | { type: "userTranscript"; id: string; text: string; final: boolean }
  | { type: "userSpeechStarted" }
  | { type: "assistantDelta"; id: string; delta: string }
  | { type: "assistantDone"; id: string; text: string }
  | { type: "functionCall"; callID: string; name: string; args: Record<string, unknown> }
  | { type: "playbackFinished" }
  | { type: "serviceError"; message: string }
  | { type: "ended"; error?: string }

export type AudioSink = {
  enqueue(pcm: Int16Array, itemID?: string): void
  /** Stops playback; returns how much of the current item was heard (ms). */
  flush(): number
}

export type AppendKind = "instructions" | "thinking" | "commentary"

export type AppendRecord = {
  id: string
  kind: AppendKind
  delegationID: string | null
  content: string
  queuedAt: number
  sentAt?: number
  status: "held" | "sent" | "dropped" | "undelivered"
  /** Why it waited (the quiet gate's reason), and how the voice agent was when it went. */
  reason?: string
  note?: string
  /** A result nobody waited on (announce), or a delegation's own answer. */
  /** At send: whether the voice agent was speaking, and how long since the user last spoke. */
  assistantSpeakingAtSend?: boolean
  userSpokeAgoMs?: number
  role?: "announcement" | "answer" | "progress" | "retarget" | "context" | "silent"
}

export type CoordinatorHooks = {
  event(event: CallEvent): void
  /** Every JSON event on the wire, both directions (audio summarized). */
  wire(direction: "out" | "in", event: any): void
  append(record: AppendRecord): void
  marker(text: string): void
}

export type SocketFactory = (path: string) => WebSocket

export function toBase64(pcm: Int16Array): string {
  const bytes = new Uint8Array(pcm.buffer, pcm.byteOffset, pcm.byteLength)
  let binary = ""
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(binary)
}

export function fromBase64(data: string): Int16Array {
  const binary = atob(data)
  const bytes = new Uint8Array(binary.length - (binary.length % 2))
  for (let i = 0; i < bytes.length; i++) bytes[i] = binary.charCodeAt(i)
  return new Int16Array(bytes.buffer)
}

/** Summarizes audio-carrying events so the wire log stays readable. */
export function summarize(event: any) {
  if (typeof event?.audio === "string") return { ...event, audio: `<${Math.round((event.audio.length * 3) / 4)} bytes>` }
  if (typeof event?.delta === "string" && /audio/.test(event.type ?? "")) return { ...event, delta: `<${Math.round((event.delta.length * 3) / 4)} bytes>` }
  return event
}
