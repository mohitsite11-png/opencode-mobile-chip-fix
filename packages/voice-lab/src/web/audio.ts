// Mic capture at 24 kHz PCM16 and playback through PlaybackScheduler
// (VoiceAudioClient.swift): each run of audio starts behind a pre-roll that
// grows when the player starves mid-speech.
import type { AudioSink } from "../core/call-types.ts"
import { hasSpeechEnergy } from "../core/text.ts"

const RATE = 24_000
const CHUNK = 2_400 // 100 ms, like the app's capture

const WORKLET = `
class Capture extends AudioWorkletProcessor {
  constructor() { super(); this.buffer = new Float32Array(${CHUNK}); this.length = 0 }
  process(inputs) {
    const channel = inputs[0] && inputs[0][0]
    if (!channel) return true
    let offset = 0
    while (offset < channel.length) {
      const n = Math.min(channel.length - offset, this.buffer.length - this.length)
      this.buffer.set(channel.subarray(offset, offset + n), this.length)
      this.length += n
      offset += n
      if (this.length === this.buffer.length) {
        this.port.postMessage(this.buffer.slice(0))
        this.length = 0
      }
    }
    return true
  }
}
registerProcessor("lab-capture", Capture)
`

function roomTone() {
  const chunk = new Int16Array(CHUNK)
  for (let i = 0; i < chunk.length; i++) chunk[i] = Math.round((Math.random() - 0.5) * 24)
  return chunk
}

function mixAmbient(base: Int16Array, amplitude: number, chunkIndex: number): Int16Array {
  if (amplitude <= 0) return base
  const out = new Int16Array(base.length)
  const offset = chunkIndex * base.length
  for (let i = 0; i < base.length; i++) {
    const t = (offset + i) / RATE
    const music = 0.55 * Math.sin(2 * Math.PI * 220 * t) + 0.3 * Math.sin(2 * Math.PI * 277.18 * t) + 0.25 * Math.sin(2 * Math.PI * 329.63 * t)
    const murmur = (Math.random() - 0.5) * 0.9
    const sample = base[i]! + Math.round((music + murmur) * amplitude)
    out[i] = Math.max(-32768, Math.min(32767, sample))
  }
  return out
}

/** PlaybackScheduler (VoiceAudioClient.swift), in frames at 24 kHz. */
export class PlaybackScheduler {
  static initialPreroll = 4_800
  static prerollStep = 2_400
  static maximumPreroll = 12_000
  static maximumGap = 24_000
  preroll = PlaybackScheduler.initialPreroll
  private endFrame?: number
  private lastFrame = 0
  private lastItemID?: string
  private lastHadSpeech = false

  schedule(frames: number, itemID: string | undefined, hasSpeech: boolean, now: number) {
    if (now < this.lastFrame) this.endFrame = undefined
    this.lastFrame = now
    const finish = () => {
      this.lastItemID = itemID
      this.lastHadSpeech = hasSpeech
    }
    if (this.endFrame !== undefined && now < this.endFrame) {
      const ahead = this.endFrame - now
      if (!(hasSpeech && !this.lastHadSpeech && ahead < this.preroll / 2)) {
        const start = this.endFrame
        this.endFrame += frames
        finish()
        return { start, ahead, underrun: undefined as number | undefined }
      }
      const start = now + this.preroll
      this.endFrame = start + frames
      finish()
      return { start, ahead, underrun: undefined }
    }
    let underrun: number | undefined
    if (this.endFrame !== undefined && hasSpeech && this.lastHadSpeech && itemID === this.lastItemID && now - this.endFrame < PlaybackScheduler.maximumGap) {
      underrun = now - this.endFrame
      if (this.preroll > 0) this.preroll = Math.min(PlaybackScheduler.maximumPreroll, this.preroll + PlaybackScheduler.prerollStep)
    }
    const start = now + this.preroll
    this.endFrame = start + frames
    finish()
    return { start, ahead: 0, underrun }
  }

  get end() {
    return this.endFrame
  }

  stop() {
    this.endFrame = undefined
    this.lastItemID = undefined
    this.lastHadSpeech = false
  }
}

export type AudioStats = { micLevel: number; outLevel: number; preroll: number; underruns: number; lastUnderrunMs?: number }

export class AudioEngine implements AudioSink {
  ctx?: AudioContext
  private stream?: MediaStream
  private node?: AudioWorkletNode
  private gain?: GainNode
  private sources = new Set<AudioBufferSourceNode>()
  readonly scheduler = new PlaybackScheduler()
  private drainTimer?: ReturnType<typeof setTimeout>
  private itemStart = new Map<string, number>()
  private currentItem?: string
  private outLevels: { at: number; level: number }[] = []
  stats: AudioStats = { micLevel: 0, outLevel: 0, preroll: PlaybackScheduler.initialPreroll / 24, underruns: 0 }
  onCapture?: (pcm: Int16Array) => void
  onDrained?: () => void
  onStats?: (stats: AudioStats) => void
  onUnderrun?: (ms: number, prerollMs: number) => void
  private statsTimer?: ReturnType<typeof setInterval>
  speakerMuted = false
  /** Scenario runs: the "microphone" is clips handed to `say`, streamed in real time, silence between. */
  scripted = false
  /** Continuous background room noise/music amplitude mixed under scripted speech and silence. */
  ambientNoise = 0
  private script: Int16Array[] = []
  private scriptDone: (() => void)[] = []
  private scriptTimer?: ReturnType<typeof setInterval>

  /** Plays a clip into the scripted microphone; resolves once it has all been sent. */
  say(pcm: Int16Array): Promise<void> {
    return new Promise((resolve) => {
      for (let i = 0; i < pcm.length; i += CHUNK) {
        const chunk = new Int16Array(CHUNK)
        chunk.set(pcm.subarray(i, i + CHUNK))
        this.script.push(chunk)
      }
      this.scriptDone.push(resolve)
    })
  }

  private startScripted() {
    let sent = 0
    const started = performance.now()
    this.scriptTimer = setInterval(() => {
      const due = Math.floor((performance.now() - started) / 100)
      while (sent < due) {
        sent++
        // Between clips, a quiet noise floor (or configured ambient room noise/music) rather than digital zeros.
        const raw = this.script.shift() ?? roomTone()
        const chunk = mixAmbient(raw, this.ambientNoise, sent)
        let sum = 0
        for (let i = 0; i < chunk.length; i += 8) sum += (chunk[i]! / 0x8000) ** 2
        this.stats.micLevel = Math.min(1, Math.sqrt(sum / (chunk.length / 8)) * 4)
        this.onCapture?.(chunk)
        if (!this.script.length) for (const done of this.scriptDone.splice(0)) done()
      }
    }, 20)
  }

  async start(deviceId?: string) {
    const ctx = new AudioContext({ sampleRate: RATE, latencyHint: "interactive" })
    this.ctx = ctx
    this.gain = ctx.createGain()
    this.gain.gain.value = this.speakerMuted ? 0 : 1
    this.gain.connect(ctx.destination)
    if (this.scripted) {
      if (ctx.state === "suspended") await ctx.resume().catch(() => {})
      this.startScripted()
      this.statsTimer = setInterval(() => this.tickStats(), 50)
      return
    }
    this.stream = await navigator.mediaDevices.getUserMedia({
      audio: { deviceId, channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true },
    })
    const url = URL.createObjectURL(new Blob([WORKLET], { type: "text/javascript" }))
    await ctx.audioWorklet.addModule(url)
    URL.revokeObjectURL(url)
    const source = ctx.createMediaStreamSource(this.stream)
    this.node = new AudioWorkletNode(ctx, "lab-capture")
    this.node.port.onmessage = (event: MessageEvent<Float32Array>) => {
      const f = event.data
      const pcm = new Int16Array(f.length)
      let sum = 0
      for (let i = 0; i < f.length; i++) {
        const s = Math.max(-1, Math.min(1, f[i]!))
        pcm[i] = s < 0 ? s * 0x8000 : s * 0x7fff
        sum += s * s
      }
      this.stats.micLevel = Math.min(1, Math.sqrt(sum / f.length) * 4)
      this.onCapture?.(pcm)
    }
    source.connect(this.node)
    // Keep the worklet pulled without hearing the mic.
    const sink = ctx.createGain()
    sink.gain.value = 0
    this.node.connect(sink).connect(ctx.destination)
    if (ctx.state === "suspended") await ctx.resume()
    this.statsTimer = setInterval(() => this.tickStats(), 50)
  }

  setSpeakerMuted(muted: boolean) {
    this.speakerMuted = muted
    if (this.gain) this.gain.gain.value = muted ? 0 : 1
  }

  private nowFrame() {
    return Math.round((this.ctx?.currentTime ?? 0) * RATE)
  }

  enqueue(pcm: Int16Array, itemID?: string) {
    const ctx = this.ctx
    if (!ctx || !this.gain || !pcm.length) return
    const now = this.nowFrame()
    const speech = hasSpeechEnergy(pcm)
    const decision = this.scheduler.schedule(pcm.length, itemID, speech, now)
    if (decision.underrun !== undefined) {
      this.stats.underruns++
      this.stats.lastUnderrunMs = decision.underrun / 24
      this.onUnderrun?.(decision.underrun / 24, this.scheduler.preroll / 24)
    }
    this.stats.preroll = this.scheduler.preroll / 24
    const buffer = ctx.createBuffer(1, pcm.length, RATE)
    const channel = buffer.getChannelData(0)
    let sum = 0
    for (let i = 0; i < pcm.length; i++) {
      channel[i] = pcm[i]! / 0x8000
      sum += channel[i]! * channel[i]!
    }
    const source = ctx.createBufferSource()
    source.buffer = buffer
    source.connect(this.gain)
    const at = decision.start / RATE
    source.start(Math.max(ctx.currentTime, at))
    this.sources.add(source)
    source.onended = () => this.sources.delete(source)
    if (itemID && !this.itemStart.has(itemID)) this.itemStart.set(itemID, decision.start)
    this.currentItem = itemID ?? this.currentItem
    this.outLevels.push({ at, level: Math.min(1, Math.sqrt(sum / pcm.length) * 4) })
    this.armDrain()
  }

  private armDrain() {
    clearTimeout(this.drainTimer)
    const end = this.scheduler.end
    if (end === undefined || !this.ctx) return
    const ms = ((end - this.nowFrame()) / RATE) * 1000
    this.drainTimer = setTimeout(() => {
      const e = this.scheduler.end
      if (e !== undefined && this.nowFrame() < e) return this.armDrain()
      this.onDrained?.()
    }, Math.max(0, ms) + 20)
  }

  /** Stops playback; how much of the current item was heard, in ms. */
  flush(): number {
    clearTimeout(this.drainTimer)
    for (const s of this.sources) {
      try {
        s.stop()
      } catch {}
    }
    this.sources.clear()
    this.outLevels = []
    const start = this.currentItem ? this.itemStart.get(this.currentItem) : undefined
    const heard = start !== undefined ? Math.max(0, ((this.nowFrame() - start) / RATE) * 1000) : 0
    this.scheduler.stop()
    return heard
  }

  private tickStats() {
    const t = this.ctx?.currentTime ?? 0
    while (this.outLevels.length > 1 && this.outLevels[1]!.at <= t) this.outLevels.shift()
    const current = this.outLevels[0]
    this.stats.outLevel = current && current.at <= t && t - current.at < 0.15 ? current.level : 0
    this.stats.micLevel *= 0.9
    this.onStats?.({ ...this.stats })
  }

  async stop() {
    clearInterval(this.statsTimer)
    clearInterval(this.scriptTimer)
    for (const done of this.scriptDone.splice(0)) done()
    this.flush()
    this.stream?.getTracks().forEach((t) => t.stop())
    this.node?.disconnect()
    await this.ctx?.close().catch(() => {})
    this.ctx = undefined
  }
}
