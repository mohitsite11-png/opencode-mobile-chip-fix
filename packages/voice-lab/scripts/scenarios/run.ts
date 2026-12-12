// Runs scenario scripts through the running lab in a headless Chrome: Kit's
// voice clips go into the call's scripted microphone, waits react to the call,
// and each run's call log and a judgement land in .scenario-runs/<stamp>/.
// Scratch sessions only, writes limited to them, deleted afterwards.
//
//   bun scripts/scenarios/run.ts [--policy main,prefix,branch] [--only quick,steer] [--silent] [--url …]
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { chromium, type Page } from "playwright-core"
import { clipPath } from "./clips.ts"
import { SCENARIOS, type Scenario, type Step } from "./scenarios.ts"

const arg = (name: string) => {
  const i = process.argv.indexOf(name)
  return i > 0 ? process.argv[i + 1] : undefined
}
const url = arg("--url") ?? "http://voice-lab.localhost:1355"
const policies = (arg("--policy") ?? "main,prefix").split(",") as ("main" | "prefix" | "branch")[]
const only = arg("--only")?.split(",")
const silent = process.argv.includes("--silent")
const keep = process.argv.includes("--keep")
/** GPT-Live sometimes says it started work without delegating; such a run tests nothing about results, so it's retried. */
const retries = Number(arg("--retries") ?? 2)
const scenarios = SCENARIOS.filter((s) => !only || only.includes(s.id))
const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19)
const out = join(import.meta.dir, "../../.scenario-runs", stamp)
mkdirSync(out, { recursive: true })
const scratch = join(process.env.TMPDIR ?? tmpdir(), "opencode", "voice-lab-scratch")
mkdirSync(scratch, { recursive: true })
writeFileSync(join(scratch, "README.md"), "Scratch folder for the voice lab's scenario runs. Safe to delete.\n")
writeFileSync(join(scratch, "notes.txt"), "a\nb\nc\n")

function chromePath() {
  if (process.env.CHROME_PATH) return process.env.CHROME_PATH
  const cache = join(process.env.HOME!, "Library/Caches/ms-playwright")
  for (const dir of existsSync(cache) ? readdirSync(cache).filter((d) => /^chromium-\d+$/.test(d)).sort().reverse() : []) {
    const path = join(cache, dir, "chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing")
    if (existsSync(path)) return path
  }
  throw new Error("No Chrome: set CHROME_PATH")
}

/** PCM16 samples from a WAV's data chunk, as base64. */
function clip(text: string) {
  const wav = readFileSync(clipPath(text))
  let offset = 12
  while (offset < wav.length) {
    const id = wav.toString("ascii", offset, offset + 4)
    const size = wav.readUInt32LE(offset + 4)
    if (id === "data") return wav.subarray(offset + 8, offset + 8 + size).toString("base64")
    offset += 8 + size
  }
  throw new Error(`No data chunk in clip for “${text}”`)
}

const state = (page: Page) =>
  page.evaluate(() => {
    const lab = (window as any).lab
    const c = lab.call.store.state
    return {
      phase: c.phase as string,
      done: c.requests.filter((r: any) => r.reply || r.error).length as number,
      requests: c.requests.length as number,
      landed: c.notes.filter((n: any) => n.text.startsWith("Result landed")).length as number,
      announced: c.appends.filter((a: any) => a.role === "announcement" && a.status !== "held").length as number,
      speech: lab.call.speech() as { assistant: boolean; sinceAssistant: number; sinceUser: number },
    }
  })

async function until(page: Page, test: (s: Awaited<ReturnType<typeof state>>) => boolean, timeout: number) {
  const deadline = Date.now() + timeout * 1000
  while (Date.now() < deadline) {
    const s = await state(page)
    if (s.phase === "ended") return "ended"
    if (test(s)) return "ok"
    await page.waitForTimeout(250)
  }
  return "timeout"
}

async function step(page: Page, s: Step, saying: { busy?: Promise<void> }): Promise<string> {
  if ("say" in s) {
    await saying.busy
    const data = clip(s.say)
    saying.busy = page.evaluate(async (b64) => {
      const bin = atob(b64)
      const bytes = new Uint8Array(bin.length)
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i)
      await (window as any).lab.call.say(new Int16Array(bytes.buffer))
    }, data)
    // Speech is real time: the next step starts once the clip has been said.
    await saying.busy
    return "ok"
  }
  if ("noise" in s) {
    await page.evaluate((amp) => (window as any).lab.call.setAmbientNoise(amp), s.noise)
    return "ok"
  }
  if ("wait" in s) return page.waitForTimeout(s.wait * 1000).then(() => "ok")
  if ("delegatorDone" in s) return until(page, (x) => x.done >= s.delegatorDone, s.timeout ?? 45)
  if ("landed" in s) return until(page, (x) => x.landed >= s.landed, s.timeout ?? 90)
  if ("announced" in s) return until(page, (x) => x.announced >= s.announced, s.timeout ?? 60)
  if ("assistantSpeaking" in s) return until(page, (x) => x.speech.assistant, s.timeout ?? 20)
  if ("quiet" in s) return until(page, (x) => !x.speech.assistant && x.speech.sinceAssistant >= s.quiet && x.speech.sinceUser >= s.quiet, s.timeout ?? 60)
  return "ok"
}

type Judged = Record<string, unknown> & { scenario: string; policy: string; problems: string[] }

function judge(scenario: Scenario, policy: string, run: any): Judged {
  const { log, appends, captions, requests } = run
  const problems: string[] = []
  const spans: any[] = log.spans
  const userSpans = spans.filter((x) => x.track === "user")
  const voiceSpans = spans.filter((x) => x.track === "voice")
  const t = (perf: number) => (perf - run.startedAt) / 1000
  const during = (list: any[], at: number) => list.some((x) => at >= x.start - 0.1 && at <= (x.end ?? Infinity) + 0.1)
  const landed = log.notes.filter((n: any) => n.text.startsWith("Result landed")).map((n: any) => n.t)
  const announcements = appends.filter((a: any) => a.role === "announcement")
  const sent = announcements.filter((a: any) => a.status === "sent")
  const dropped = announcements.filter((a: any) => a.status === "dropped")
  const held = announcements.filter((a: any) => a.status === "held" || a.status === "undelivered")
  const silentSent = appends.filter((a: any) => a.role === "silent" && a.status === "sent")
  const answers = appends.filter((a: any) => a.role === "answer" && a.status === "sent")
  const resultAppends = [...sent, ...answers]
  // An append the user was still speaking over (within the gate's 450 ms pause).
  const cutUser = resultAppends.filter((a: any) => (a.userSpokeAgoMs ?? Infinity) < 450 || during(userSpans, t(a.sentAt)))
  const cutAssistant = [...resultAppends, ...silentSent].filter((a: any) => a.assistantSpeakingAtSend)
  const assistantText = captions.filter((c: any) => c.role === "assistant").map((c: any) => c.text.toLowerCase())
  const mentions = Object.fromEntries(scenario.keywords.map((k) => [k, assistantText.filter((x: string) => x.includes(k)).length]))
  for (const [k, n] of Object.entries(mentions)) {
    if (n === 0) problems.push(`result “${k}” never spoken`)
    if (n > 1) problems.push(`“${k}” spoken ${n}×`)
  }
  if (held.length) problems.push(`${held.length} announcement(s) never sent`)
  if (cutUser.length) problems.push(`${cutUser.length} result append(s) sent while the user was speaking`)
  if (requests.some((r: any) => r.error)) problems.push(`delegator error: ${requests.find((r: any) => r.error).error}`)
  if (run.timeouts.length) problems.push(`waits timed out: ${run.timeouts.join(", ")}`)
  // How long from a result landing until something carrying it went to the voice agent.
  const delays = landed.map((at: number) => {
    const next = [...sent, ...answers, ...dropped].map((a: any) => t(a.sentAt ?? a.queuedAt)).filter((x: number) => x >= at - 0.05).sort((a: number, b: number) => a - b)[0]
    return next === undefined ? null : +(next - at).toFixed(1)
  })
  const landedWhile = landed.map((at: number) => (during(userSpans, at) ? "user speaking" : during(voiceSpans, at) ? "agent speaking" : "quiet"))
  return {
    scenario: scenario.id,
    policy: policy + (silent ? "+silent" : ""),
    landed: landed.length,
    landedWhile,
    announcementsSent: sent.length,
    droppedAsAnswered: dropped.length,
    holds: sent.map((a: any) => +((a.sentAt - a.queuedAt) / 1000).toFixed(1)),
    landedToSent: delays,
    cutAssistant: cutAssistant.length,
    cutUser: cutUser.length,
    silentContext: silentSent.length,
    mentions,
    delegatorRequests: requests.length,
    delegations: run.wire.filter((w: any) => w.type === "session.delegation.created").length,
    synthesizedDelegations: log.notes.filter((n: any) => n.text.startsWith("Synthesized delegation")).length,
    problems,
  }
}

const launch = () => chromium.launch({ executablePath: chromePath(), headless: true, args: ["--autoplay-policy=no-user-gesture-required"] })
let browser = await launch()
const results: Judged[] = []
for (const policy of policies) {
  for (const scenario of scenarios) {
   for (let attempt = 1; attempt <= retries + 1; attempt++) {
    if (!browser.isConnected()) browser = await launch()
    let undelegated = false
    try {
    const page = await browser.newPage({ viewport: { width: 1600, height: 950 } })
    page.on("pageerror", (e) => console.log("  pageerror", e.message))
    await page.goto(url)
    await page.waitForFunction(() => (window as any).lab?.store.state.spec && (window as any).lab.store.state.policies && (window as any).lab.store.state.sessions.length > 0, null, { timeout: 30_000 })
    const ids: string[] = await page.evaluate(
      async ({ scratch, beta, policy, silent }) => {
        const lab = (window as any).lab
        const make = async (title: string) => {
          const s = await lab.client.createSession(scratch)
          await lab.client.request(`/api/session/${s.id}`, { method: "PATCH", body: { title } })
          lab.labSessions.add(s.id)
          return { ...s, title }
        }
        const alpha = await make("Alpha scratch")
        const others = beta ? [await make("Beta scratch")] : []
        lab.setSettings({ writes: "lab", engine: "gpt-live", useDelegator: true, policy, silentContext: silent, voice: "marin" })
        // Prompts and timings from the policy's own Swift.
        await lab.loadSpec("policy")
        await lab.loadSessions()
        lab.open(alpha)
        lab.call.scriptedMic = true
        return [alpha.id, ...others.map((o: any) => o.id)]
      },
      { scratch, beta: !!scenario.beta, policy, silent },
    )
    console.log(`\n▶ ${scenario.id} · ${policy}${silent ? "+silent" : ""} (${ids.join(", ")})`)
    await page.waitForTimeout(1200)
    await page.evaluate(() => (window as any).lab.call.start())
    const timeouts: string[] = []
    if ((await until(page, (x) => x.phase === "live", 20)) !== "ok") timeouts.push("connect")
    const saying: { busy?: Promise<void> } = {}
    for (const s of scenario.steps) {
      const result = await step(page, s, saying)
      if (result !== "ok") {
        timeouts.push(Object.keys(s)[0]!)
        console.log(`  ${JSON.stringify(s).slice(0, 80)} → ${result}`)
        if (result === "ended") break
      }
    }
    // Don't end on a delegator request still working (its answer would be lost to the record).
    if ((await until(page, (x) => x.done >= x.requests, 60)) === "ok") await until(page, (x) => !x.speech.assistant && x.speech.sinceAssistant >= 3, 30)
    const run = await page.evaluate(() => {
      const lab = (window as any).lab
      const c = lab.call.store.state
      return {
        startedAt: c.startedAt,
        log: lab.call.callLog(),
        appends: c.appends,
        captions: c.captions.map((x: any) => ({ role: x.role, text: x.text })),
        requests: c.requests.map((r: any) => ({ request: r.request, reply: r.reply, error: r.error, tools: r.tools.map((t: any) => `${t.name} ${t.arguments}`) })),
        watches: c.watches,
        specSource: `${lab.store.state.spec?.source.root}@${lab.store.state.spec?.source.commit}`,
        policyInfo: lab.store.state.policies?.[lab.store.state.settings.policy],
        wire: c.wire.filter((w: any) => !/audio\.delta|transcript\.delta/.test(w.type)).map((w: any) => ({ t: w.t, direction: w.direction, type: w.type, event: w.event })),
      }
    })
    const judged = judge(scenario, policy, { ...run, timeouts })
    judged.attempt = attempt
    judged.spec = run.specSource
    judged.policyHead = run.policyInfo?.head
    undelegated = judged.delegations === 0 && judged.delegatorRequests === 0
    if (undelegated) judged.problems.unshift("GPT-Live acknowledged the request but never delegated (no session.delegation.created)")
    results.push(judged)
    const name = `${scenario.id}-${policy}${silent ? "-silent" : ""}${attempt > 1 ? `-attempt${attempt}` : ""}`
    writeFileSync(join(out, `${name}.call-log.json`), JSON.stringify(run.log, null, 2))
    writeFileSync(join(out, `${name}.run.json`), JSON.stringify({ judged, captions: run.captions, requests: run.requests, appends: run.appends, watches: run.watches, wire: run.wire }, null, 2))
    for (const c of run.captions) console.log(`  ${c.role === "user" ? "you" : "agent"}: ${c.text}`)
    console.log(`  → ${JSON.stringify({ ...judged, scenario: undefined, policy: undefined })}`)
    await page.screenshot({ path: join(out, `${name}.png`) })
    await page.evaluate(() => (window as any).lab.call.end())
    await page.waitForTimeout(800)
    if (!keep) {
      await page.evaluate(async (ids) => {
        const lab = (window as any).lab
        for (const id of ids) await lab.client.request(`/api/session/${id}`, { method: "DELETE" }).catch(() => {})
      }, ids)
    }
    await page.close()
    writeFileSync(join(out, "results.json"), JSON.stringify(results, null, 2))
    } catch (error) {
      console.log(`  run failed: ${error instanceof Error ? error.message.split("\n")[0] : error}`)
      results.push({ scenario: scenario.id, policy, attempt, problems: [`run failed: ${String(error).slice(0, 120)}`] } as any)
      undelegated = true
    }
    if (!undelegated) break
   }
  }
}
await browser.close()
writeFileSync(join(out, "results.json"), JSON.stringify(results, null, 2))
console.log(`\n${out}`)
console.log(results.map((r) => `${r.scenario.padEnd(13)} ${String(r.policy).padEnd(11)} #${r.attempt} deleg ${r.delegations} sent ${r.announcementsSent} dropped ${r.droppedAsAnswered} landed→sent ${JSON.stringify(r.landedToSent)} cutA ${r.cutAssistant} cutU ${r.cutUser} ${r.problems.join("; ")}`).join("\n"))
