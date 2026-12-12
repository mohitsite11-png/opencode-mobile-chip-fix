// A stand-in for the OpenAI Realtime and GPT-Live WebSockets, for exercising
// the app's real call path (socket, audio engine, VoiceCallCoordinator and
// LiveCallCoordinator) in the simulator.
//
//   bun scripts/realtime-lab.ts --port 4130 --limit 24 [--engine realtime|live] [--script <file.json>]
//   bun scripts/live-lab.ts --port 4131 --limit 24 [--script <file.json>] [--jitter <ms>]
//
// `--jitter` delays each GPT-Live audio frame by up to that many milliseconds,
// in order, like the real service's real-time stream over a network.
//
// The app connects when launched with OPENCODE_LAB_REALTIME_URL=ws://127.0.0.1:4130
// or OPENCODE_LAB_LIVE_URL=ws://127.0.0.1:4131 (DEBUG builds), and rotates early
// with OPENCODE_LAB_VOICE_ROTATE_AFTER=<seconds>.

type Turn = {
  at: number
  who: "user" | "agent"
  text: string
  duration?: number
  wav?: string
  delegate?: boolean
  /** Only on this engine. */
  engine?: "realtime" | "live"
}
type Script = { turns: Turn[]; drops?: { at: number; refuse?: number }[] }

const defaultScript: Script = {
  turns: [
    { at: 1.0, who: "user", text: "Can you check why the upload test is flaky?", duration: 1.8, delegate: true },
    { at: 1.6, who: "agent", text: "It races the progress callback in the upload suite.", engine: "realtime" },
    // GPT-Live acknowledges the delegation in its own words, after it, then answers.
    { at: 3.1, who: "agent", text: "Checking the upload test.", engine: "live" },
    { at: 4.6, who: "agent", text: "It races the progress callback in the upload suite.", engine: "live" },
    { at: 14.5, who: "user", text: "Also check the retry test.", duration: 1.4 },
    { at: 16.5, who: "agent", text: "The retry test passed on the rotated session." },
    { at: 23.5, who: "user", text: "Great, open a PR when ready.", duration: 1.4 },
    { at: 25.5, who: "agent", text: "I will open a PR once the checks finish." },
  ],
  drops: [
    { at: 19.0, refuse: 1 },
    { at: 28.0, refuse: 3 },
  ],
}

const arg = (name: string, fallback?: string) => {
  const i = process.argv.indexOf(`--${name}`)
  return i >= 0 ? process.argv[i + 1] : fallback
}
const port = Number(arg("port", "4130"))
const limit = Number(arg("limit", "3600"))
const defaultEngine = (arg("engine", "auto") as "auto" | "realtime" | "live")
const jitter = Number(arg("jitter", "0"))
// Deterministic, so runs compare.
let jitterSeed = 12345
const nextJitter = () => {
  jitterSeed = (jitterSeed * 1103515245 + 12345) % 2147483648
  return (jitterSeed / 2147483648) * jitter
}
const script: Script = arg("script") ? await Bun.file(arg("script")!).json() : defaultScript

type Conn = {
  id: number
  ws: any
  engine: "realtime" | "live"
  openedAt: number
  lastAudio: number
  closed: boolean
  timers: Timer[]
}
const conns: Conn[] = []
const log: { t: number; conn?: number; event: string; detail?: string }[] = []
let clock0 = 0
let refuse = 0
let nextID = 0
let scriptTimers: Timer[] = []
const t = () => (clock0 ? (performance.now() - clock0) / 1000 : 0)
const ms = () => Math.round(t() * 1000)
const note = (event: string, conn?: number, detail?: string) => {
  log.push({ t: +t().toFixed(2), conn, event, detail })
  console.log(`${t().toFixed(2).padStart(6)}s ${conn == null ? "  " : `#${conn}`} ${event}${detail ? `  ${detail}` : ""}`)
}
const send = (c: Conn, event: object) => {
  if (!c.closed) c.ws.send(JSON.stringify(event))
}
/** The socket the app is using: the one streaming microphone audio most recently. */
const activeConn = () =>
  conns.filter((c) => !c.closed).sort((a, b) => b.lastAudio - a.lastAudio || b.openedAt - a.openedAt)[0]

function pcm(path: string): Buffer {
  const data = require("node:fs").readFileSync(path) as Buffer
  const at = data.indexOf("data")
  return data.subarray(at + 8)
}

function synthSpeechLikePCM(durationSeconds: number): Buffer {
  const samples = Math.max(2400, Math.floor(durationSeconds * 24000))
  const buf = Buffer.alloc(samples * 2)
  for (let i = 0; i < samples; i++) {
    const env = Math.sin((Math.PI * i) / samples)
    const sample = Math.round(env * 3000 * Math.sin((2 * Math.PI * 220 * i) / 24000))
    buf.writeInt16LE(sample, i * 2)
  }
  return buf
}

function startScript() {
  for (const turn of script.turns) {
    scriptTimers.push(
      setTimeout(() => {
        if (turn.engine && turn.engine !== activeConn()?.engine) return
        if (turn.who === "user") return userTurn(turn)
        const c = activeConn()
        // Realtime cancels an agent turn if the user is mid-utterance; GPT-Live overlaps.
        if (c?.engine === "realtime" && turn.at === 1.6) {
          setTimeout(() => agentTurn(turn), 1900)
        } else {
          agentTurn(turn)
        }
      }, turn.at * 1000)
    )
  }
  for (const drop of script.drops ?? []) {
    scriptTimers.push(setTimeout(() => dropActive(drop.refuse ?? 0), drop.at * 1000))
  }
}

function userTurn(turn: Turn) {
  const c = activeConn()
  if (!c) return note("user turn skipped: no socket")
  const id = `item_u${Math.round(turn.at * 10)}`
  note("user speaks", c.id, turn.text)
  if (c.engine === "live") {
    const words = turn.text.split(" ")
    const durationMs = (turn.duration ?? 1.6) * 1000
    const stepMs = Math.max(80, Math.floor(durationMs / Math.max(1, words.length)))
    // Stamp words on the turn's own timeline, as the service does: timer
    // jitter must not make a word start before the previous one ended.
    const turnStart = ms()
    words.forEach((word, idx) => {
      setTimeout(() => {
        const current = activeConn() ?? c
        const start = turnStart + idx * stepMs
        send(current, {
          type: "session.input_transcript.delta",
          event_id: `evt_u_${id}_${idx}`,
          delta: (idx === 0 ? "" : " ") + word,
          start_ms: start,
          end_ms: start + stepMs,
        })
      }, idx * stepMs)
    })
    if (turn.delegate) {
      setTimeout(() => {
        const current = activeConn() ?? c
        const delID = `item_del_${Math.round(turn.at * 10)}`
        note("delegation.created", current.id, delID)
        send(current, {
          type: "session.delegation.created",
          event_id: `evt_del_${delID}`,
          offset_ms: ms(),
          delegation: { id: delID, type: "delegation", target: "client" },
        })
      }, durationMs + 60)
    }
    return
  }

  send(c, { type: "input_audio_buffer.speech_started", item_id: id })
  setTimeout(() => {
    const c2 = activeConn() ?? c
    send(c2, { type: "input_audio_buffer.speech_stopped", item_id: id })
    send(c2, { type: "conversation.item.input_audio_transcription.completed", item_id: id, transcript: turn.text })
  }, (turn.duration ?? 2) * 1000)
}

function agentTurn(turn: Turn) {
  const c = activeConn()
  if (!c) return note("agent turn skipped: no socket")
  const responseID = `resp_${Math.round(turn.at * 10)}`
  const itemID = `item_a${Math.round(turn.at * 10)}`
  const audio = turn.wav ? pcm(turn.wav) : synthSpeechLikePCM(turn.duration ?? Math.min(1.6, Math.max(0.6, turn.text.length * 0.03)))
  const chunk = 4800 // 100 ms of 24 kHz PCM16
  const chunks = Math.max(1, Math.ceil(audio.length / chunk))
  const words = turn.text.split(" ")
  note("agent speaks", c.id, turn.text)

  if (c.engine === "live" && jitter > 0) {
    // Real time, each frame up to `jitter` late, never out of order.
    const begin = performance.now()
    let last = 0
    for (let i = 0; i < chunks; i++) {
      const due = Math.max(last, i * 100 + (i === 0 ? 0 : nextJitter()))
      last = due
      const timer = setTimeout(() => {
        if (c.closed) return
        const start = ms()
        send(c, { type: "session.output_audio.delta", delta: audio.subarray(i * chunk, (i + 1) * chunk).toString("base64"), start_ms: start, end_ms: start + 100 })
        const w0 = Math.floor((i / chunks) * words.length)
        const w1 = Math.floor(((i + 1) / chunks) * words.length)
        if (w1 > w0) {
          send(c, { type: "session.output_transcript.delta", event_id: `evt_a_${itemID}_${i}`, delta: (w0 ? " " : "") + words.slice(w0, w1).join(" "), start_ms: start, end_ms: start + 100 })
        }
      }, due - (performance.now() - begin))
      c.timers.push(timer)
    }
    return
  }

  if (c.engine === "live") {
    let i = 0
    const timer = setInterval(() => {
      if (c.closed) {
        clearInterval(timer)
        return note("response cut off by close", c.id)
      }
      const start = ms()
      const slice = audio.subarray(i * chunk, (i + 1) * chunk)
      if (slice.length) {
        send(c, {
          type: "session.output_audio.delta",
          delta: slice.toString("base64"),
          start_ms: start,
          end_ms: start + 100,
        })
      }
      const w0 = Math.floor((i / chunks) * words.length)
      const w1 = Math.floor(((i + 1) / chunks) * words.length)
      if (w1 > w0) {
        send(c, {
          type: "session.output_transcript.delta",
          event_id: `evt_a_${itemID}_${i}`,
          delta: (w0 ? " " : "") + words.slice(w0, w1).join(" "),
          start_ms: start,
          end_ms: start + 100,
        })
      }
      i++
      if (i >= chunks) clearInterval(timer)
    }, 100)
    c.timers.push(timer)
    return
  }

  send(c, { type: "response.created", response: { id: responseID } })
  let i = 0
  const timer = setInterval(() => {
    if (c.closed) {
      clearInterval(timer)
      return note("response cut off by close", c.id)
    }
    const slice = audio.subarray(i * chunk, (i + 1) * chunk)
    if (slice.length) {
      send(c, {
        type: "response.output_audio.delta",
        response_id: responseID,
        item_id: itemID,
        delta: slice.toString("base64"),
      })
    }
    const w0 = Math.floor((i / chunks) * words.length)
    const w1 = Math.floor(((i + 1) / chunks) * words.length)
    if (w1 > w0) {
      send(c, {
        type: "response.output_audio_transcript.delta",
        item_id: itemID,
        delta: (w0 ? " " : "") + words.slice(w0, w1).join(" "),
      })
    }
    i++
    if (i >= chunks) {
      clearInterval(timer)
      send(c, { type: "response.output_audio_transcript.done", item_id: itemID, transcript: turn.text })
      send(c, { type: "response.done", response: { id: responseID, status: "completed" } })
    }
  }, 100)
  c.timers.push(timer)
}

function dropActive(n: number) {
  const c = activeConn()
  refuse = n
  if (!c) return
  note("network drop", c.id, n ? `refusing the next ${n} connection${n === 1 ? "" : "s"}` : undefined)
  c.closed = true
  c.timers.forEach(clearTimeout)
  c.ws.terminate?.() ?? c.ws.close(1011)
}

Bun.serve({
  port,
  hostname: "127.0.0.1",
  fetch(req, server) {
    const url = new URL(req.url)
    if (req.headers.get("upgrade") === "websocket") {
      if (refuse > 0) {
        refuse--
        note("connection refused")
        return new Response("Service Unavailable", { status: 503 })
      }
      const engine: "realtime" | "live" =
        defaultEngine !== "auto"
          ? defaultEngine
          : url.pathname.includes("/live") || !url.searchParams.has("model")
            ? "live"
            : "realtime"
      return server.upgrade(req, { data: { engine } }) ? undefined : new Response("upgrade failed", { status: 400 })
    }
    if (url.pathname === "/log") return Response.json(log)
    if (url.pathname === "/drop") {
      dropActive(Number(url.searchParams.get("refuse") ?? 0))
      return new Response("ok")
    }
    if (url.pathname === "/reset") {
      conns.forEach((c) => {
        c.closed = true
        c.ws.close(1000)
      })
      conns.length = 0
      log.length = 0
      clock0 = 0
      refuse = 0
      scriptTimers.forEach(clearTimeout)
      scriptTimers = []
      return new Response("ok")
    }
    return new Response("not found", { status: 404 })
  },
  websocket: {
    open(ws) {
      if (!clock0) {
        clock0 = performance.now()
        startScript()
      }
      const engine: "realtime" | "live" = (ws.data as any)?.engine ?? "realtime"
      const c: Conn = { id: nextID++, ws, engine, openedAt: performance.now(), lastAudio: 0, closed: false, timers: [] }
      ;(ws as any).conn = c
      conns.push(c)
      note(`session opened (${engine})`, c.id)
      if (engine === "realtime") {
        send(c, {
          type: "session.created",
          session: { id: `sess_${c.id}`, expires_at: Math.floor(Date.now() / 1000 + limit) },
        })
      }
      c.timers.push(
        setTimeout(() => {
          note("session expired", c.id)
          if (c.engine === "live") {
            send(c, {
              type: "session.closed",
              event_id: `evt_closed_${c.id}`,
              reason: "expired",
              usage: { seconds: limit },
            })
          } else {
            send(c, {
              type: "error",
              error: {
                type: "invalid_request_error",
                code: "session_expired",
                message: `Your session hit the maximum duration of ${limit} seconds.`,
              },
            })
          }
          c.closed = true
          ws.close(1001, "session expired")
        }, limit * 1000)
      )
    },
    message(ws, raw) {
      const c: Conn = (ws as any).conn
      const event = JSON.parse(String(raw))
      if (event.type === "input_audio_buffer.append" || event.type === "session.input_audio.append") {
        c.lastAudio = performance.now()
        return
      }
      if (event.type === "session.start") {
        c.engine = "live"
        const inputCount = event.session?.input?.length ?? 0
        note(
          "session.start",
          c.id,
          `${event.session?.instructions?.length ?? 0} chars of instructions, ${inputCount} input items`
        )
        send(c, {
          type: "session.started",
          event_id: `evt_started_${c.id}`,
          client_event_id: event.event_id,
          session: {
            id: `live_${c.id}`,
            expires_at: Math.floor(Date.now() / 1000 + limit),
            model: event.session?.model ?? "gpt-live-1.1",
            delegation: event.session?.delegation ?? { type: "client" },
          },
        })
        return
      }
      if (event.type === "session.update") {
        return note("session.update", c.id, `${event.session?.instructions?.length ?? 0} chars of instructions`)
      }
      if (
        event.type === "session.thinking.append" ||
        event.type === "session.commentary.append" ||
        event.type === "session.instructions.append"
      ) {
        const kind = event.type.split(".")[1]
        note(event.type, c.id, `delegation=${event.delegation_id ?? "null"} ${JSON.stringify(event.content).slice(0, 200)}`)
        send(c, {
          type: `session.${kind}.appended`,
          event_id: `evt_${kind}_${c.id}`,
          client_event_id: event.event_id,
          start_ms: ms(),
          end_ms: ms() + 100,
        })
        return
      }
      if (event.type === "session.input_audio.mute" || event.type === "session.input_audio.unmute") {
        const muted = event.type.endsWith(".mute")
        note(event.type, c.id)
        send(c, {
          type: muted ? "session.input_audio.muted" : "session.input_audio.unmuted",
          event_id: `evt_mute_${c.id}`,
          client_event_id: event.event_id,
        })
        return
      }
      if (event.type === "session.close") {
        note("session.close", c.id)
        send(c, {
          type: "session.closed",
          event_id: `evt_closed_${c.id}`,
          client_event_id: event.event_id,
          reason: "close_requested",
          usage: { seconds: Math.max(1, Math.round(t())) },
        })
        return
      }
      if (event.type === "conversation.item.create") {
        const item = event.item ?? {}
        const text = item.content?.map((p: any) => p.text).join("") ?? item.output ?? ""
        return note(`item ${item.role ?? item.type}`, c.id, JSON.stringify(text).slice(0, 400))
      }
      note(event.type, c.id)
    },
    close(ws, code) {
      const c: Conn = (ws as any).conn
      if (!c.closed) note("closed by app", c.id, String(code))
      c.closed = true
      c.timers.forEach(clearTimeout)
    },
  },
})
console.log(`voice-lab (${defaultEngine}) on ws://127.0.0.1:${port} (sessions last ${limit} s)`)
