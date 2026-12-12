// Speech clips for scenario runs, in Kit's voice: ElevenLabs (his Professional
// Voice Clone) when ELEVENLABS_API_KEY is set, else Fish Audio (his clone)
// with FISH_AUDIO_API_KEY. Cached as 24 kHz mono PCM16 WAV in .clips/.
//   bun --env-file=/Users/kit/code/open-source/psychopomp/.env scripts/scenarios/clips.ts
import { existsSync, mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { SCENARIOS } from "./scenarios.ts"

export const CLIPS_DIR = join(import.meta.dir, "../../.clips")
const ELEVEN_VOICE = process.env.ELEVEN_VOICE_ID ?? "8olojUk4IXpvKgaOCHXj" // Kit Langton (PVC)
const FISH_VOICE = process.env.FISH_AUDIO_VOICE_ID ?? "ebda56b7ebe44911bc1d1eabe41d53e3" // Kit Langton

export function clipPath(text: string) {
  const hash = new Bun.CryptoHasher("sha1").update(text).digest("hex").slice(0, 12)
  return join(CLIPS_DIR, `${hash}.wav`)
}

async function synthesize(text: string): Promise<{ bytes: ArrayBuffer; provider: string }> {
  if (process.env.ELEVENLABS_API_KEY) {
    const response = await fetch("https://api.elevenlabs.io/v1/text-to-dialogue?output_format=mp3_44100_128", {
      method: "POST",
      headers: { "xi-api-key": process.env.ELEVENLABS_API_KEY, "content-type": "application/json" },
      body: JSON.stringify({ model_id: "eleven_v4", inputs: [{ voice_id: ELEVEN_VOICE, text }], settings: { stability: 0.5, similarity: 0.75 }, use_pvc_as_ivc: false }),
    })
    if (!response.ok) throw new Error(`ElevenLabs ${response.status}: ${(await response.text()).slice(0, 200)}`)
    return { bytes: await response.arrayBuffer(), provider: "elevenlabs" }
  }
  if (process.env.FISH_AUDIO_API_KEY) {
    const response = await fetch("https://api.fish.audio/v1/tts", {
      method: "POST",
      headers: { authorization: `Bearer ${process.env.FISH_AUDIO_API_KEY}`, "content-type": "application/json", model: "s2.1-pro-free" },
      body: JSON.stringify({ text, reference_id: FISH_VOICE, format: "mp3" }),
    })
    if (!response.ok) throw new Error(`Fish Audio ${response.status}: ${(await response.text()).slice(0, 200)}`)
    return { bytes: await response.arrayBuffer(), provider: "fish" }
  }
  throw new Error("Set ELEVENLABS_API_KEY or FISH_AUDIO_API_KEY")
}

if (import.meta.main) {
  mkdirSync(CLIPS_DIR, { recursive: true })
  const texts = [...new Set(SCENARIOS.flatMap((s) => s.steps.flatMap((step) => ("say" in step ? [step.say] : []))))]
  for (const text of texts) {
    const out = clipPath(text)
    if (existsSync(out)) continue
    const { bytes, provider } = await synthesize(text)
    const mp3 = out.replace(/\.wav$/, ".mp3")
    writeFileSync(mp3, Buffer.from(bytes))
    const ff = Bun.spawnSync(["ffmpeg", "-y", "-loglevel", "error", "-i", mp3, "-ar", "24000", "-ac", "1", "-c:a", "pcm_s16le", out])
    if (ff.exitCode !== 0) throw new Error(`ffmpeg failed for ${mp3}`)
    console.log(`${provider} ${out.split("/").pop()} “${text}”`)
  }
  console.log(`${texts.length} clips in ${CLIPS_DIR}`)
}
