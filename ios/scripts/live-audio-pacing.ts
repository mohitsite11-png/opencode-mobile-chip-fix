// Measures, against the real GPT-Live service, how `session.output_audio.delta`
// frames arrive compared with how fast they play, and replays the arrivals
// through the app's playback policy (schedule on arrival, no pre-roll, the
// speech-energy gate) to count the gaps a listener would hear.
//
//   OPENAI_API_KEY=… bun scripts/live-audio-pacing.ts [--out pacing.json] [--wav reply.wav]
//
// `--append thinking|commentary|instructions` also sends one context append
// 1.5 s into the first reply and reports how much speech follows it.
//
// Speaks a few requests with macOS `say` and streams them in real time.
// Costs a few cents of GPT-Live time. Nothing is played aloud.

import { mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const requests = [
  "Tell me, in four or five sentences, how a bicycle's gears work.",
  "Now explain in a few sentences why the sky is blue.",
]

const arg = (name: string) => {
  const i = process.argv.indexOf(`--${name}`)
  return i >= 0 ? process.argv[i + 1] : undefined
}
const key = process.env.OPENAI_API_KEY
if (!key) throw new Error("OPENAI_API_KEY is required")

const dir = mkdtempSync(join(tmpdir(), "live-pacing-"))
function speech(text: string, index: number): Buffer {
  const path = join(dir, `r${index}.wav`)
  Bun.spawnSync(["say", "-v", "Samantha", "-o", path, "--file-format=WAVE", "--data-format=LEI16@24000", text])
  const data = readFileSync(path)
  return data.subarray(data.indexOf("data") + 8)
}

const FRAME = 4800 // 100 ms of 24 kHz PCM16
const t0 = performance.now()
const now = () => performance.now() - t0

/** `LiveCallCoordinator.hasSpeechEnergy`, as shipped. */
function hasSpeechEnergy(pcm: Buffer): boolean {
  if (pcm.length < 2) return false
  if (pcm.length < 64) return true
  const count = pcm.length >> 1
  const step = Math.max(1, Math.floor(count / 128))
  for (let i = 0; i < count; i += step) if (Math.abs(pcm.readInt16LE(i * 2)) > 24) return true
  return false
}

function peak(pcm: Buffer): number {
  let max = 0
  for (let i = 0; i + 1 < pcm.length; i += 2) max = Math.max(max, Math.abs(pcm.readInt16LE(i)))
  return max
}

type Frame = { t: number; bytes: number; speech: boolean; peak: number }
const frames: Frame[] = []
const audio: Buffer[] = []
const transcript: { t: number; delta: string }[] = []
let started = false
const appendKind = arg("append")
let appendAt: number | undefined

const ws = new WebSocket("wss://api.openai.com/v1/live/sessions", {
  headers: { Authorization: `Bearer ${key}` },
} as any)
ws.onmessage = (message) => {
  const event = JSON.parse(String(message.data))
  if (event.type === "session.started") started = true
  if (event.type === "session.output_transcript.delta") transcript.push({ t: now(), delta: event.delta })
  if (appendKind && appendAt === undefined && event.type === "session.output_transcript.delta") {
    appendAt = -1
    setTimeout(() => {
      appendAt = now()
      ws.send(JSON.stringify({
        type: `session.${appendKind}.append`,
        event_id: `evt_${appendKind}`,
        delegation_id: null,
        content: appendKind === "instructions" ? "The user is looking at the session \"Upload fixes\"." : "Background note: the build finished; nothing to report.",
      }))
    }, 1_500)
  }
  if (event.type === "error" || event.type?.endsWith(".error")) console.error(JSON.stringify(event).slice(0, 300))
  if (event.type !== "session.output_audio.delta") return
  const pcm = Buffer.from(event.delta ?? event.audio ?? "", "base64")
  const frame = { t: now(), bytes: pcm.length, speech: hasSpeechEnergy(pcm), peak: peak(pcm) }
  frames.push(frame)
  audio.push(pcm)
}
ws.onopen = () => {
  ws.send(JSON.stringify({
    type: "session.start",
    event_id: "event_start",
    session: {
      model: "gpt-live-1.1",
      instructions: "You are a friendly voice assistant. Answer fully, in complete sentences.",
      audio: { format: { type: "audio/pcm", rate: 24000 }, output: { voice: "marin" } },
      delegation: { type: "client" },
    },
  }))
}

const silence = Buffer.alloc(FRAME)
const schedule: Buffer[] = []
const push = (pcm: Buffer) => { for (let i = 0; i < pcm.length; i += FRAME) { const f = Buffer.alloc(FRAME); pcm.copy(f, 0, i, Math.min(i + FRAME, pcm.length)); schedule.push(f) } }
for (let i = 0; i < 10; i++) schedule.push(silence)
for (const [i, text] of requests.entries()) {
  push(speech(text, i))
  for (let j = 0; j < 220; j++) schedule.push(silence)
}

while (!started) await Bun.sleep(20)
const begin = performance.now()
for (let i = 0; i < schedule.length; i++) {
  ws.send(JSON.stringify({ type: "session.input_audio.append", audio: schedule[i].toString("base64") }))
  const wait = begin + (i + 1) * 100 - performance.now()
  if (wait > 0) await Bun.sleep(wait)
}
ws.send(JSON.stringify({ type: "session.close", event_id: "event_close" }))
await Bun.sleep(800)

// Arrival pacing: how far ahead of real time the stream runs.
const durations = frames.map((f) => f.bytes / 48) // ms of audio
const intervals = frames.slice(1).map((f, i) => f.t - frames[i].t)
const sorted = [...intervals].sort((a, b) => a - b)
const pct = (p: number) => sorted[Math.min(sorted.length - 1, Math.floor(p * sorted.length))]
const totalAudio = durations.reduce((a, b) => a + b, 0)
const span = frames.length ? frames[frames.length - 1].t - frames[0].t : 0

/** Replays arrivals through a player that schedules each frame on arrival. */
function replay(policy: { gate: boolean; preroll: number }) {
  let playhead = 0 // when the queued audio runs out
  let hangover = 0
  let queuedSince = -1
  let gaps = 0, gapMs = 0, drops = 0, droppedInsideSpeech = 0
  const gapList: number[] = []
  let lastSpeech = -Infinity
  frames.forEach((f, i) => {
    let enqueue = true
    if (policy.gate) {
      if (f.speech) hangover = 3
      else if (hangover > 0) hangover--
      else enqueue = false
    }
    if (f.speech) lastSpeech = i
    if (!enqueue) {
      drops++
      // A quiet frame inside a reply: speech on both sides within 1 s.
      const next = frames.findIndex((g, j) => j > i && g.speech)
      if (i - lastSpeech <= 10 && next > 0 && next - i <= 10) droppedInsideSpeech++
      return
    }
    const d = f.bytes / 48
    if (f.t >= playhead) {
      // Starved: the player is idle and this frame starts a new run.
      if (queuedSince >= 0 && f.speech && f.t - playhead < 1_000) {
        gaps++
        gapMs += f.t - playhead
        gapList.push(Math.round(f.t - playhead))
      }
      playhead = f.t + policy.preroll + d
      queuedSince = f.t
    } else {
      playhead += d
    }
  })
  return { gaps, gapMs: Math.round(gapMs), drops, droppedInsideSpeech, gapList: gapList.slice(0, 40) }
}

const summary = {
  frames: frames.length,
  speechFrames: frames.filter((f) => f.speech).length,
  frameBytes: [...new Set(frames.map((f) => f.bytes))],
  audioSeconds: +(totalAudio / 1000).toFixed(2),
  arrivalSpanSeconds: +(span / 1000).toFixed(2),
  intervalMs: { p5: pct(0.05), p50: pct(0.5), p95: pct(0.95), p99: pct(0.99), max: sorted[sorted.length - 1] },
  shipped: replay({ gate: true, preroll: 0 }),
  noGate: replay({ gate: false, preroll: 0 }),
  preroll150: replay({ gate: false, preroll: 150 }),
  append: appendAt === undefined ? undefined : (() => {
    const after = frames.filter((f) => f.t > appendAt! && f.t < appendAt! + 4_000)
    const lastSpeech = after.filter((f) => f.speech).pop()
    return {
      kind: appendKind,
      atMs: Math.round(appendAt!),
      speechAfterMs: lastSpeech ? Math.round(lastSpeech.t - appendAt!) : 0,
      transcriptBefore: transcript.filter((d) => d.t <= appendAt!).map((d) => d.delta).join(""),
      transcriptAfter: transcript.filter((d) => d.t > appendAt! && d.t < appendAt! + 6_000).map((d) => d.delta).join(""),
    }
  })(),
}
console.log(JSON.stringify(summary, null, 2))
const out = arg("out")
if (out) writeFileSync(out, JSON.stringify({ summary, frames }, null, 2))
const wav = arg("wav")
if (wav) {
  const pcm = Buffer.concat(audio)
  const header = Buffer.alloc(44)
  header.write("RIFF", 0); header.writeUInt32LE(36 + pcm.length, 4); header.write("WAVE", 8)
  header.write("fmt ", 12); header.writeUInt32LE(16, 16); header.writeUInt16LE(1, 20); header.writeUInt16LE(1, 22)
  header.writeUInt32LE(24000, 24); header.writeUInt32LE(48000, 28); header.writeUInt16LE(2, 32); header.writeUInt16LE(16, 34)
  header.write("data", 36); header.writeUInt32LE(pcm.length, 40)
  writeFileSync(wav, Buffer.concat([header, pcm]))
}
process.exit(0)
