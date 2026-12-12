// Renders the in-app Sound Effects (D-142 option 2, Soft Glass) to the bundled
// CAFs in OpenCode/Core/Sounds. Offline only: nothing plays.
//
//   bun scripts/render-sound-effects.mjs           write the CAFs
//   bun scripts/render-sound-effects.mjs --check   render and print duration, peak, loudness
//
// The synthesis is the OC-588 prototype's, sample for sample: Breath Ping's
// sine and air (the former call cues' envelope and low-pass) with a faint
// glassy partial, every cue in G major, the call cues' key, at the
// prototype's loudness (the loudest 50 ms as RMS, in dBFS).
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const SR = 24000
const TAU = 2 * Math.PI
const frames = (seconds) => Math.max(1, Math.round(seconds * SR))

function envelope(t, duration, amplitude, attack = 0.012) {
  if (t < attack) return amplitude * (0.5 - 0.5 * Math.cos(Math.PI * (t / attack)))
  const span = Math.max(1e-3, duration - attack)
  const progress = Math.min(1, Math.max(0, (t - attack) / span))
  return amplitude * Math.pow(1e-3, progress)
}

function lowPass(input, cutoff) {
  if (input.length <= 2) return input
  const w0 = (TAU * Math.min(cutoff, SR * 0.45)) / SR
  const cos = Math.cos(w0), alpha = Math.sin(w0) / (2 * 0.70710678)
  const a0 = 1 + alpha
  const b0 = (1 - cos) * 0.5 / a0, b1 = (1 - cos) / a0, b2 = b0
  const a1 = (-2 * cos) / a0, a2 = (1 - alpha) / a0
  const out = new Float32Array(input.length)
  let x1 = 0, x2 = 0, y1 = 0, y2 = 0
  for (let i = 0; i < input.length; i++) {
    const x0 = input[i]
    const y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
    out[i] = y0; x2 = x1; x1 = x0; y2 = y1; y1 = y0
  }
  return out
}

function bandPass(input, center, q) {
  const out = new Float32Array(input.length)
  let x1 = 0, x2 = 0, y1 = 0, y2 = 0
  for (let i = 0; i < input.length; i++) {
    const w0 = (TAU * Math.min(center(i / SR), SR * 0.45)) / SR
    const alpha = Math.sin(w0) / (2 * q), a0 = 1 + alpha
    const b0 = alpha / a0, b2 = -alpha / a0, a1 = (-2 * Math.cos(w0)) / a0, a2 = (1 - alpha) / a0
    const x0 = input[i]
    const y0 = b0 * x0 + b2 * x2 - a1 * y1 - a2 * y2
    out[i] = y0; x2 = x1; x1 = x0; y2 = y1; y1 = y0
  }
  return out
}

function noise(count, seed = 1) {
  let a = seed >>> 0
  const out = new Float32Array(count)
  for (let i = 0; i < count; i++) {
    a = (a + 0x6d2b79f5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    out[i] = (((t ^ (t >>> 14)) >>> 0) / 4294967296) * 2 - 1
  }
  return out
}

function mixAt(mix, part, at) {
  const offset = Math.round(at * SR)
  const out = mix.length >= offset + part.length ? mix : (() => { const m = new Float32Array(offset + part.length); m.set(mix); return m })()
  for (let i = 0; i < part.length; i++) out[offset + i] += part[i]
  return out
}

/** The loudest 50 ms, as RMS. */
function loudness(buf) {
  const w = Math.round(0.05 * SR)
  let best = 0, sum = 0
  for (let i = 0; i < buf.length; i++) {
    sum += buf[i] * buf[i]
    if (i >= w) sum -= buf[i - w] * buf[i - w]
    if (i >= w - 1 || i === buf.length - 1) best = Math.max(best, sum / Math.min(w, i + 1))
  }
  return Math.sqrt(best)
}

const peakOf = (buf) => buf.reduce((m, v) => Math.max(m, Math.abs(v)), 0)

function glass(f, dur, { attack = 0.008, cutoff = 2600 } = {}) {
  const out = new Float32Array(frames(dur))
  const hush = lowPass(noise(out.length, 5), 1200)
  for (let i = 0; i < out.length; i++) {
    const t = i / SR
    let s = Math.sin(TAU * f * t)
    if (2.76 * f < SR * 0.45) s += 0.2 * Math.exp(-t / 0.08) * Math.sin(TAU * 2.76 * f * t)
    s += 0.1 * Math.exp(-t / 0.22) * Math.sin(TAU * 2 * f * t)
    s += 0.05 * hush[i] * Math.exp(-t / 0.05)
    out[i] = envelope(t, dur, 1, attack) * s
  }
  return lowPass(out, cutoff)
}

function lift(dur) {
  const shaped = bandPass(noise(frames(dur), 9), (t) => 700 * Math.pow(4, Math.min(1, t / dur)), 1.4)
  for (let i = 0; i < shaped.length; i++) shaped[i] *= envelope(i / SR, dur, 0.6, Math.min(0.02, dur * 0.3))
  return shaped
}

const N = { G4: 392, Bb4: 466.16, B4: 493.88, D5: 587.33, G5: 783.99, A5: 880, G6: 1567.98 }
const BASE = 0.55

// [time, note, length ×, gain]
const SCORES = {
  replyDone: [[0, N.B4, 0.9, 0.75], [0.045, N.G5, 1.15, 1]],
  needsInput: [[0, N.D5, 0.6, 0.85], [0.12, N.A5, 1, 1]],
  catchUpDone: [[0, N.G4, 0.8, 0.7], [0.075, N.B4, 0.8, 0.75], [0.15, N.D5, 0.9, 0.85], [0.225, N.G5, 1.5, 1], [0.3, N.G6, 1.2, 0.18]],
  error: [[0, N.Bb4, 0.5, 1], [0.13, N.G4, 0.75, 0.9]],
}

/** The call's connect and hang-up measure about −29 dBFS. */
const LEVEL = { replyDone: -30, needsInput: -27, catchUpDone: -29, error: -30, send: -38 }

function render(event) {
  let buf
  if (event === 'send') {
    buf = mixAt(lift(0.16), glass(N.G6, 0.1, { attack: 0.004 }).map((v) => v * 0.25), 0.07)
  } else {
    buf = new Float32Array(1)
    for (const [at, f, len, g] of SCORES[event]) {
      const note = glass(f, BASE * len, { cutoff: event === 'error' ? 1600 : 2600 })
      buf = mixAt(buf, note.map((v) => v * g), at)
    }
  }
  const target = Math.pow(10, LEVEL[event] / 20)
  let scale = target / Math.max(1e-6, loudness(buf))
  scale = Math.min(scale, 0.6 / Math.max(1e-6, peakOf(buf)))
  return buf.map((v) => Math.max(-0.98, Math.min(0.98, v * scale)))
}

function wav(samples) {
  const data = new Int16Array(samples.length)
  samples.forEach((v, i) => { data[i] = Math.round(Math.max(-1, Math.min(1, v)) * 32767) })
  const buf = Buffer.alloc(44 + data.byteLength)
  buf.write('RIFF', 0); buf.writeUInt32LE(36 + data.byteLength, 4); buf.write('WAVE', 8)
  buf.write('fmt ', 12); buf.writeUInt32LE(16, 16); buf.writeUInt16LE(1, 20); buf.writeUInt16LE(1, 22)
  buf.writeUInt32LE(SR, 24); buf.writeUInt32LE(SR * 2, 28); buf.writeUInt16LE(2, 32); buf.writeUInt16LE(16, 34)
  buf.write('data', 36); buf.writeUInt32LE(data.byteLength, 40)
  Buffer.from(data.buffer).copy(buf, 44)
  return buf
}

const db = (x) => (20 * Math.log10(Math.max(1e-9, x))).toFixed(1)
const check = process.argv.includes('--check')
const out = new URL('../OpenCode/Core/Sounds/', import.meta.url).pathname
const scratch = mkdtempSync(join(tmpdir(), 'sound-effects-'))
try {
  for (const event of Object.keys(LEVEL)) {
    const samples = render(event)
    const onset = samples.findIndex((v) => Math.abs(v) > peakOf(samples) * 0.1) / SR
    console.log(`${event.padEnd(12)} ${String(Math.round((samples.length / SR) * 1000)).padStart(4)} ms  peak ${db(peakOf(samples))} dBFS  loud ${db(loudness(samples))} dBFS  onset ${(onset * 1000).toFixed(1)} ms`)
    if (check) continue
    const source = join(scratch, `${event}.wav`)
    writeFileSync(source, wav(samples))
    // 16-bit PCM: no encoder priming, so the attack lands on the first frame.
    execFileSync('afconvert', ['-f', 'caff', '-d', 'LEI16', source, join(out, `${event}.caf`)])
  }
} finally {
  rmSync(scratch, { recursive: true, force: true })
}
