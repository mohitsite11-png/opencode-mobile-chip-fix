// A real call with a synthetic voice: `say` speaks the request into a fake
// microphone in a headless Chrome, which calls through the running lab. It
// opens a scratch session the lab may write to (writes limited to it), waits
// for the spoken answer, prints what happened, saves the call log, and
// deletes the session.
//
//   bun scripts/call-e2e.ts [--engine gpt-live|realtime] [--url http://voice-lab.localhost:1355] "request to say"
//
// Chrome: CHROME_PATH, else Playwright's cached Chrome for Testing.
import { existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { chromium } from "playwright-core"

const arg = (name: string, fallback: string) => {
  const i = process.argv.indexOf(name)
  return i > 0 ? process.argv[i + 1]! : fallback
}
const engine = arg("--engine", "gpt-live")
const url = arg("--url", "http://voice-lab.localhost:1355")
const request = process.argv.slice(2).filter((a, i, all) => !a.startsWith("--") && !all[i - 1]?.startsWith("--")).join(" ") || "Ask this session to reply with just the word pong, and tell me what it says."
const work = join(process.env.TMPDIR ?? tmpdir(), "opencode", "voice-lab-e2e")
const scratch = join(process.env.TMPDIR ?? tmpdir(), "opencode", "voice-lab-scratch")
mkdirSync(work, { recursive: true })
mkdirSync(scratch, { recursive: true })

function chromePath() {
  if (process.env.CHROME_PATH) return process.env.CHROME_PATH
  const cache = join(process.env.HOME!, "Library/Caches/ms-playwright")
  for (const dir of existsSync(cache) ? readdirSync(cache).filter((d) => /^chromium-\d+$/.test(d)).sort().reverse() : []) {
    const path = join(cache, dir, "chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing")
    if (existsSync(path)) return path
  }
  throw new Error("No Chrome found: set CHROME_PATH or run `bunx playwright install chromium`")
}

// The request after 5 s of silence (the call connects), then a minute of silence.
const aiff = join(work, "request.aiff")
const wav = join(work, "request.wav")
Bun.spawnSync(["say", "-o", aiff, request])
Bun.spawnSync(["ffmpeg", "-y", "-loglevel", "error", "-i", aiff, "-af", "adelay=5000:all=1,apad=pad_dur=60", "-ar", "48000", "-ac", "1", "-c:a", "pcm_s16le", wav])

const browser = await chromium.launch({
  executablePath: chromePath(),
  headless: true,
  args: ["--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream", `--use-file-for-fake-audio-capture=${wav}%noloop`, "--autoplay-policy=no-user-gesture-required"],
})
const page = await browser.newPage({ viewport: { width: 1600, height: 950 } })
page.on("pageerror", (e) => console.log("pageerror", e.message))
await page.goto(url)
await page.waitForFunction(() => (window as any).lab?.store.state.spec && (window as any).lab.store.state.sessions.length > 0, null, { timeout: 20_000 })
const sessionID: string = await page.evaluate(
  async ({ scratch, engine }) => {
    const lab = (window as any).lab
    const session = await lab.client.createSession(scratch)
    lab.labSessions.add(session.id)
    lab.setSettings({ writes: "lab", engine })
    await lab.loadSessions()
    lab.open(session)
    return session.id
  },
  { scratch, engine },
)
console.log(`scratch session ${sessionID}; saying: “${request}”`)
await page.waitForTimeout(1500)
const t0 = Date.now()
await page.getByRole("button", { name: "Start Call" }).click()
let answeredAt = 0
const printed = new Set<string>()
while (Date.now() - t0 < 90_000) {
  await page.waitForTimeout(1000)
  const s = await page.evaluate(() => {
    const c = (window as any).lab.call.store.state
    return { phase: c.phase, error: c.error, captions: c.captions.map((x: any) => ({ id: x.id, role: x.role, text: x.text, live: x.live })), requests: c.requests.filter((r: any) => r.reply || r.error).length }
  })
  for (const c of s.captions.filter((c: any) => !c.live && !printed.has(c.id))) {
    printed.add(c.id)
    console.log(`${((Date.now() - t0) / 1000).toFixed(1)}s ${c.role}: ${c.text}`)
  }
  if (s.phase === "ended") {
    console.log(`call ended${s.error ? `: ${s.error}` : ""}`)
    break
  }
  // Done once the work's answer was handed back and the voice agent has spoken after it.
  const finished = engine === "realtime" ? s.captions.filter((c: any) => c.role === "assistant" && !c.live).length >= 2 : s.requests > 0
  if (finished && !answeredAt) answeredAt = Date.now()
  if (answeredAt && Date.now() - answeredAt > 8000) break
}
const result = await page.evaluate(() => {
  const lab = (window as any).lab
  const c = lab.call.store.state
  return {
    log: lab.call.callLog(),
    requests: c.requests.map((r: any) => ({ request: r.request, reply: r.reply, error: r.error, seconds: (r.ms / 1000).toFixed(1), tools: r.tools.map((t: any) => `${t.name} ${t.arguments}`) })),
    appends: c.appends.map((a: any) => `${a.kind}${a.role ? `/${a.role}` : ""} ${a.status}${a.sentAt ? ` after ${((a.sentAt - a.queuedAt) / 1000).toFixed(1)} s` : ""}${a.reason ? ` (${a.reason})` : ""}: ${a.content.slice(0, 90)}`),
  }
})
const logPath = join(work, `voice-call-${result.log.id.toLowerCase()}.json`)
writeFileSync(logPath, JSON.stringify(result.log, null, 2))
await page.screenshot({ path: join(work, "lab.png") })
console.log(JSON.stringify({ requests: result.requests, appends: result.appends }, null, 2))
console.log(`call log ${logPath}`)
await page.evaluate(() => (window as any).lab.call.end())
await page.waitForTimeout(500)
await page.evaluate((id) => (window as any).lab.client.request(`/api/session/${id}`, { method: "DELETE" }), sessionID).catch(() => {})
await browser.close()
