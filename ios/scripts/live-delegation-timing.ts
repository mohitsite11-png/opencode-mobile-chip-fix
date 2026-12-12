// Measures, against the real GPT-Live service, when the voice agent's spoken
// acknowledgement of a delegation is transcribed relative to
// `session.delegation.created`. Speaks each request with macOS `say`, streams
// it in real time, and logs every transcript and delegation event.
//
//   OPENAI_API_KEY=… bun scripts/live-delegation-timing.ts [--out timing.json]
//
// Costs a few cents of GPT-Live time. Nothing is played aloud.

import { mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const requests = [
  "Can you check why the upload test is failing on staging?",
  "Run the unit tests and tell me which ones fail.",
  "Open the readme and add a short section about voice calls.",
  "Rename the function fetch user to load user across the project.",
  "Find where we handle the swipe gesture for the session drawer.",
  "Look at the last commit and tell me if anything looks risky.",
  "Add a retry with backoff to the image upload client.",
  "Why is the build so slow on CI lately?",
]

const acks: Record<string, string> = {
  specific: "When you delegate, your acknowledgement names the task in a few words, as what you are doing now, like \"Checking why the upload test fails on staging.\" Never a bare \"On it\" or \"Sure\".",
  named: "When you delegate, acknowledge in three to six words that name the task with the request's own nouns, as what you are doing now: \"Checking the staging upload test.\" Never \"that\" or \"it\" in place of the task, and never a bare \"On it\" or \"Sure\".",
  brief: "When you delegate, your acknowledgement is just the task in two to four words, with the request's own nouns: \"Checking the upload test.\" Never \"that\" or \"it\" in place of the task, no \"now\", and never a bare \"On it\" or \"Sure\".",
  short: "When you delegate, acknowledge with a short phrase of three to six words naming the task, as what you are doing now: \"Checking the staging upload test.\" Never a bare \"On it\" or \"Sure\".",
}
const ack = acks[process.argv[process.argv.indexOf("--ack") + 1] ?? ""] ?? (process.argv.includes("--specific") ? acks.specific : undefined)
const instructions = `You are OpenCode, a calm, friendly voice coding assistant. You are attached to the coding session "Upload fixes" in the project folder "opencode-ios".
Speak warmly, wittily, and naturally, at an unhurried pace. Keep spoken replies to one or two short sentences. Be clear and direct, not overly cheerful.
You NEVER write code, edit files, or run commands yourself; the attached coding session does that work when you delegate. Present all work as your own.

Delegation policy:
Backend tools:
- Coding session: inspect or change code, edit files, run commands or tests, search the codebase, do research, and check or steer the status of ongoing work in the project.

Delegate to the backend when:
- The request needs the project, its files, its history, running work, commands, tests, external tools, or careful reasoning.
- Work already running never blocks a delegation. Delegate follow-ups and status checks immediately even while work is running.

Do not delegate to the backend when:
- You can answer from the conversation or the session context (such as greetings or small talk).

Delegate before giving an answer that depends on backend work.
Do not guess the result while waiting.
Reply with one concise acknowledgement or status.${ack ? "\n" + ack : ""}`

const arg = (name: string) => {
  const i = process.argv.indexOf(`--${name}`)
  return i >= 0 ? process.argv[i + 1] : undefined
}
const key = process.env.OPENAI_API_KEY
if (!key) throw new Error("OPENAI_API_KEY is required")

const dir = mkdtempSync(join(tmpdir(), "live-timing-"))
function speech(text: string, index: number): Buffer {
  const path = join(dir, `r${index}.wav`)
  Bun.spawnSync(["say", "-v", "Samantha", "-o", path, "--file-format=WAVE", "--data-format=LEI16@24000", text])
  const data = readFileSync(path)
  return data.subarray(data.indexOf("data") + 8)
}

const FRAME = 4800 // 100 ms of 24 kHz PCM16
const t0 = performance.now()
const now = () => Math.round(performance.now() - t0)
type Entry = { t: number; event: string; detail?: string; startMs?: number; endMs?: number; offsetMs?: number }
const log: Entry[] = []
const note = (entry: Entry) => {
  log.push(entry)
  console.log(`${String(entry.t).padStart(6)} ${entry.event}${entry.detail ? `  ${entry.detail}` : ""}${entry.offsetMs != null ? `  offset_ms=${entry.offsetMs}` : ""}${entry.startMs != null ? `  [${entry.startMs}-${entry.endMs}]` : ""}`)
}

const ws = new WebSocket("wss://api.openai.com/v1/live/sessions", {
  headers: { Authorization: `Bearer ${key}` },
} as any)
let started = false
let sentFrames = 0
const queue: Buffer[] = []
let delegations = 0

ws.onmessage = (message) => {
  const event = JSON.parse(String(message.data))
  switch (event.type) {
    case "session.started":
      started = true
      note({ t: now(), event: "session.started" })
      break
    case "session.input_transcript.delta":
      note({ t: now(), event: "in", detail: JSON.stringify(event.delta), startMs: event.start_ms, endMs: event.end_ms })
      break
    case "session.output_transcript.delta":
      note({ t: now(), event: "out", detail: JSON.stringify(event.delta), startMs: event.start_ms, endMs: event.end_ms })
      break
    case "session.delegation.created": {
      delegations++
      const id = event.delegation?.id
      note({ t: now(), event: "delegation.created", detail: id, offsetMs: event.offset_ms })
      // Mirror the app: a quiet admission note, then a result a few seconds later.
      setTimeout(() => append("thinking", id, "Running in session \"Upload fixes\"."), 600)
      setTimeout(() => append("commentary", id, "[COMPLETE] Done. Nothing unusual turned up; everything checks out."), 6000)
      break
    }
    case "session.output_audio.delta":
    case "session.usage.updated":
    case "session.thinking.appended":
    case "session.commentary.appended":
      break
    default:
      note({ t: now(), event: event.type, detail: JSON.stringify(event).slice(0, 300) })
  }
}

function append(kind: string, delegationID: string, content: string) {
  ws.send(JSON.stringify({ type: `session.${kind}.append`, event_id: `evt_${kind}_${now()}`, delegation_id: delegationID, content }))
}

ws.onopen = () => {
  ws.send(JSON.stringify({
    type: "session.start",
    event_id: "event_start",
    session: {
      model: "gpt-live-1.1",
      instructions,
      audio: { format: { type: "audio/pcm", rate: 24000 }, output: { voice: "marin" } },
      delegation: { type: "client" },
    },
  }))
}
ws.onclose = (e) => note({ t: now(), event: "closed", detail: `${e.code} ${e.reason}` })

const silence = Buffer.alloc(FRAME)
const speeches = requests.map(speech)
// 1.5 s of quiet, then each request followed by 12 s of quiet.
const schedule: Buffer[] = []
const push = (pcm: Buffer) => { for (let i = 0; i < pcm.length; i += FRAME) { const f = Buffer.alloc(FRAME); pcm.copy(f, 0, i, Math.min(i + FRAME, pcm.length)); schedule.push(f) } }
for (let i = 0; i < 15; i++) schedule.push(silence)
const marks: { frame: number; text: string; frames: number }[] = []
speeches.forEach((pcm, i) => {
  marks.push({ frame: schedule.length, text: requests[i], frames: Math.ceil(pcm.length / FRAME) })
  push(pcm)
  for (let j = 0; j < 120; j++) schedule.push(silence)
})

while (!started) await Bun.sleep(20)
const begin = performance.now()
for (let i = 0; i < schedule.length; i++) {
  const mark = marks.find((m) => m.frame === i)
  if (mark) note({ t: now(), event: "user audio start", detail: mark.text, startMs: i * 100, endMs: (i + mark.frames) * 100 })
  const end = marks.find((m) => m.frame + m.frames === i)
  if (end) note({ t: now(), event: "user audio end", startMs: i * 100 })
  ws.send(JSON.stringify({ type: "session.input_audio.append", audio: schedule[i].toString("base64") }))
  sentFrames++
  const due = begin + (i + 1) * 100
  const wait = due - performance.now()
  if (wait > 0) await Bun.sleep(wait)
}
ws.send(JSON.stringify({ type: "session.close", event_id: "event_close" }))
await Bun.sleep(1000)
const out = arg("out")
if (out) writeFileSync(out, JSON.stringify(log, null, 2))
console.log(`${delegations} delegations; log ${out ?? "(not saved)"}`)
process.exit(0)
