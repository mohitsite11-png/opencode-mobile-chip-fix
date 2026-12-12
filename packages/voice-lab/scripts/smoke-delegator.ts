// Text-driven smoke test of the delegator against a real OpenCode server,
// with the prompts and tools read from the Swift sources. Writes only to a
// scratch session it creates in a scratch folder.
//
//   OPENAI_API_KEY=… bun scripts/smoke-delegator.ts [--source ref:anomaly/main] [--keep]
import { mkdirSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { runDelegator, requestText, Workspace, type Trace } from "../src/core/delegator.ts"
import { buildInstructions, buildRetarget } from "../src/core/instructions.ts"
import { OpenCodeClient } from "../src/core/opencode.ts"
import { formatRecentMessages } from "../src/core/text.ts"
import { authHeaders, serverConfig } from "../src/server/config.ts"
import { parseSource, readSpec } from "../src/server/spec.ts"

const sourceArg = process.argv.indexOf("--source")
const spec = readSpec(parseSource(sourceArg > 0 ? process.argv[sourceArg + 1] : undefined))
if (spec.problems.length) throw new Error(`Spec problems:\n${spec.problems.join("\n")}`)
const key = process.env.OPENAI_API_KEY
if (!key) throw new Error("OPENAI_API_KEY is not set")

const client = new OpenCodeClient({ base: serverConfig().url, headers: authHeaders() })
const info = await client.info()
console.log(`OpenCode ${info.version} at ${serverConfig().url}; spec ${spec.source.root}@${spec.source.commit}`)

// Instructions render from the Swift templates without drift.
const context = { sessionTitle: "Scratch", directoryName: "voice-lab-scratch", recentMessages: ["user: hi"], previousTail: [], isNewSession: false, managesSessions: true }
const live = buildInstructions(spec, context, "gpt-live")
const realtime = buildInstructions(spec, { ...context, managesSessions: false }, "realtime")
const retarget = buildRetarget(spec, { ...context, status: "idle" }, "gpt-live")
console.log(`instructions: live ${live.length} chars, realtime ${realtime.length}, retarget ${retarget.length}`)

const scratchDir = join(process.env.TMPDIR ?? tmpdir(), "opencode", "voice-lab-scratch")
mkdirSync(scratchDir, { recursive: true })
writeFileSync(join(scratchDir, "README.md"), "Scratch folder for the voice lab's smoke test. Safe to delete.\n")
const scratch = await client.createSession(scratchDir)
console.log(`scratch session ${scratch.id} in ${scratchDir}`)

const respond = async (body: Record<string, unknown>) => {
  const response = await fetch("https://api.openai.com/v1/responses", {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  })
  const json = await response.json()
  if (!response.ok) throw new Error((json as any)?.error?.message ?? `HTTP ${response.status}`)
  return json
}

let previous: string | undefined
const explained = new Set<string>()
let viewing = await client.getSession(scratch.id)
const allowed = new Set([scratch.id])

async function ask(request: string) {
  console.log(`\n▶ user: ${request}`)
  const t0 = performance.now()
  const workspace = new Workspace(
    client,
    spec,
    {
      viewing,
      draftDirectory: scratchDir,
      transcriptDelta: [`user: ${request}`],
      explained,
      board: () => undefined,
      viewingNeedsInput: false,
      watchedPromptIDs: {},
      callLogSnapshot: () => undefined,
      favoriteModelIDs: new Set(),
    },
    {
      open: (s) => {
        viewing = s
        console.log(`  ⇢ screen: ${s.title || s.id}`)
      },
      setPinned: () => {},
      openDraft: () => {},
      switchedModel: () => {},
      endCall: () => console.log("  ⇢ end call"),
      explained: (id) => explained.add(id),
      sent: (id, promptID) => console.log(`  ⇢ sent ${promptID} → ${id}`),
      answered: (id, reply) => console.log(`  ⇢ answered ${id}: ${reply?.slice(0, 80) ?? "(none)"}`),
      tracked: () => {},
      note: (text) => console.log(`  · ${text}`),
    },
    { readOnly: false, allowedSessionIDs: allowed },
  )
  const status = `The user is viewing session "${viewing.title}" (id ${viewing.id}, project voice-lab-scratch, idle).`
  const trace = (t: Trace) => {
    if (t.kind === "roundEnded") console.log(`  [round ${t.round}] ${t.label} (${Math.round(t.ms)} ms)`)
    if (t.kind === "toolStarted") console.log(`  [tool] ${t.name} ${t.arguments}`)
    if (t.kind === "toolEnded") console.log(`  [tool] → ${t.result.slice(0, 200)} (${Math.round(t.ms)} ms)`)
  }
  const outcome = await runDelegator({ spec, respond, request: requestText(status, [`user: ${request}`], request), previousResponseID: previous, tools: workspace.tools(trace) })
  previous = outcome.responseID
  console.log(`◀ spoken (${Math.round(performance.now() - t0)} ms): ${outcome.reply}`)
  return outcome
}

await ask("Which sessions are running right now? Just give me a count.")
const pong = await ask("Ask this session to reply with exactly the word PONG and nothing else, without using any tools, and tell me what it says.")
const items = await client.transcript(scratch.id, 10)
console.log("\nscratch transcript:\n" + formatRecentMessages(items, spec).join("\n"))
const ok = /pong/i.test(pong.reply)
if (!process.argv.includes("--keep")) {
  await client.request(`/api/session/${scratch.id}`, { method: "DELETE" }).catch(() => {})
  console.log(`deleted scratch session ${scratch.id}`)
}
console.log(ok ? "\nSMOKE OK" : "\nSMOKE: reply didn't mention PONG")
process.exit(ok ? 0 : 1)
