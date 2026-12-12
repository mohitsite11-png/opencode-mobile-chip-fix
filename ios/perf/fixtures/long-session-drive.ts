// Produces perf/fixtures/long-session.json: a real OpenCode V2 server
// (simulated model; real read, grep, glob and patch tools; scripted shell
// output) driven through one long session with lots of tool calls, then the
// REST pages the iOS app reads, exported and scrubbed. Synthetic and seeded.
//
//   mkdir drive && cd drive && bun add opencode-drive@2.3.0 effect@4.0.1
//   cp <repo>/perf/fixtures/long-session-drive.ts .
//   env -u OPENCODE_DB -u OPENCODE_CONFIG_DIR -u OPENCODE_PASSWORD \
//     OUT=<repo>/perf/fixtures/long-session.json bunx opencode-drive run ./long-session-drive.ts
//
// OPENCODE_CLI picks the CLI (default: the desktop app's bundled one, since
// the Studio's `opencode2` wrapper refuses to start servers). Drive gives it
// an in-memory database and its own config, so it never touches a live one.
import { Effect, Stream } from "effect"
import { Llm, OpenCodeDriver } from "opencode-drive"
import { writeFileSync } from "node:fs"

const TURNS = Number(process.env.TURNS ?? 24)
const STEPS = Number(process.env.STEPS ?? 21)
const OUT = process.env.OUT ?? "long-session.json"
const CLI = process.env.OPENCODE_CLI ?? "/Applications/OpenCode.app/Contents/Resources/opencode-cli"

// -- deterministic randomness ------------------------------------------------
let seed = 369
const rand = () => {
  seed = (seed * 1103515245 + 12345) & 0x7fffffff
  return seed / 0x7fffffff
}
const pick = <T>(items: ReadonlyArray<T>): T => items[Math.floor(rand() * items.length)]!
const between = (low: number, high: number) => low + Math.floor(rand() * (high - low + 1))

// -- fixture project ---------------------------------------------------------
const MODULES = [
  "SessionStore", "TimelineView", "ComposerModel", "SyncEngine", "EventStream", "RetryPolicy",
  "SettingsScreen", "DrawerList", "MarkdownRenderer", "AttachmentPicker", "PushRouter",
  "CacheJournal", "ModelCatalog", "ShellOutput", "VoiceBridge", "LinkPreview",
]
const NOUNS = ["session", "message", "snapshot", "cursor", "window", "row", "batch", "token", "draft", "request", "stream", "page"]
const VERBS = ["load", "merge", "apply", "reconcile", "decode", "render", "flush", "persist", "prune", "measure", "replay", "resume"]

function swiftFile(name: string, lines: number): string {
  const out = [`import Foundation`, ``, `/// ${name} keeps its state on the main actor and publishes coarse updates.`, `@MainActor`, `final class ${name} {`]
  let count = 0
  while (out.length < lines) {
    const noun = pick(NOUNS), verb = pick(VERBS)
    count += 1
    out.push(
      `  private var ${noun}s${count}: [String: Int] = [:]`,
      ``,
      `  func ${verb}${noun[0]!.toUpperCase()}${noun.slice(1)}${count}(_ id: String, limit: Int = ${between(10, 200)}) -> Int {`,
      `    guard !id.isEmpty else { return 0 }`,
      `    let current = ${noun}s${count}[id, default: 0]`,
      `    if current > limit {`,
      `      ${noun}s${count}[id] = limit`,
      `      return limit`,
      `    }`,
      `    ${noun}s${count}[id] = current + ${between(1, 9)}`,
      `    return current`,
      `  }`,
      ``,
    )
  }
  out.push(`}`, ``)
  return out.join("\n")
}

const files: Record<string, string> = {
  "README.md": "# Fixture App\n\nA synthetic iOS client used to produce a long OpenCode session for performance tests.\n\n## Layout\n\n- `Sources/App`: the app\n- `Tests/AppTests`: unit tests\n- `docs`: notes\n",
  "Package.swift": "// swift-tools-version: 6.0\nimport PackageDescription\n\nlet package = Package(\n  name: \"FixtureApp\",\n  targets: [\n    .target(name: \"App\"),\n    .testTarget(name: \"AppTests\", dependencies: [\"App\"]),\n  ]\n)\n",
  "docs/notes.md": "# Notes\n\n" + Array.from({ length: 40 }, (_, i) => `- Note ${i + 1}: keep the ${pick(NOUNS)} ${pick(VERBS)} path bounded.`).join("\n") + "\n",
}
for (const module of MODULES) {
  files[`Sources/App/${module}.swift`] = swiftFile(module, between(60, 420))
  files[`Tests/AppTests/${module}Tests.swift`] = `import Testing\n@testable import App\n\n@MainActor\nstruct ${module}Tests {\n` +
    Array.from({ length: between(3, 12) }, (_, i) => `  @Test func case${i + 1}() {\n    let subject = ${module}()\n    #expect(subject.self === subject)\n  }\n`).join("\n") + "}\n"
}
// Files the session's patches own, so updates always apply.
const owned: Record<string, Array<string>> = {}

// -- content -----------------------------------------------------------------
const ASKS = [
  "The timeline jumps when a long reply finishes streaming. Can you find out why and fix it?",
  "Session switching feels slow on cellular. Profile where the time goes before the first frame.",
  "Add a retry with backoff to the snapshot loader, but only for idempotent reads.",
  "The drawer list stutters when 40 sessions update at once. Batch the updates.",
  "Write tests for the cursor-paged history loader, including the empty last page.",
  "Markdown tables overflow on narrow screens. Make them scroll horizontally.",
  "Can you audit the event stream reconnect path? It sometimes misses the first event after a drop.",
  "The cache journal grows without bound. Cap it and prune the oldest entries.",
  "Shell output with thousands of lines freezes the row. Virtualize it.",
  "Move the model catalog fetch off the launch path and cache it for a day.",
  "Attachments over 10 MB should be downscaled before upload. Implement that.",
  "The settings screen flickers when toggling dark mode. Track it down.",
  "Link previews load twice for the same URL. Deduplicate the requests.",
  "Document the sync engine's ordering guarantees in docs/notes.md.",
  "Push notifications open the wrong session after a cold start. Fix the routing.",
  "The composer loses its draft when the app is backgrounded mid-edit. Persist it.",
  "Measure decode time for a 500-message snapshot and see if we can halve it.",
  "Add a guard so the voice bridge never starts two sessions at once.",
  "Clean up warnings in the test target and make the build warning-free.",
  "Rename the RetryPolicy cases to match the network doc and update callers.",
  "Run the full test suite and fix anything flaky.",
  "The reconnect banner stays up after the server is back. Find the stale state.",
  "Summarize what changed today and what's left, with file references.",
  "One more pass: look for any O(n²) loops in the timeline diffing.",
]

function prose(sentences: number): string {
  const parts = []
  for (let i = 0; i < sentences; i++) {
    parts.push(pick([
      `The ${pick(NOUNS)} ${pick(VERBS)} step runs on every ${pick(NOUNS)}, which is more often than it needs to.`,
      `\`${pick(MODULES)}.swift\` holds the ${pick(NOUNS)} map, so that's where the fix belongs.`,
      `I checked the ${pick(NOUNS)} path and it already bounds the ${pick(NOUNS)} count.`,
      `That leaves the ${pick(NOUNS)} ${pick(VERBS)} in \`${pick(MODULES)}\` as the likely culprit.`,
      `Nothing else touches the ${pick(NOUNS)} cache outside the main actor.`,
      `The tests cover the happy path but not an empty ${pick(NOUNS)}.`,
      `A ${between(2, 40)} ms gap shows up between the ${pick(NOUNS)} arriving and the first frame.`,
    ]))
  }
  return parts.join(" ")
}

function reasoning(): string {
  return Array.from({ length: between(1, 4) }, () => prose(between(2, 5))).join("\n\n")
}

function buildLog(lines: number, failing: boolean): string {
  const out = ["Building for debugging...", "Write auxiliary files"]
  for (let i = 0; i < lines; i++) {
    const module = pick(MODULES)
    out.push(pick([
      `[${i + 1}/${lines}] Compiling App ${module}.swift`,
      `[${i + 1}/${lines}] Emitting module App`,
      `Sources/App/${module}.swift:${between(5, 300)}:${between(3, 40)}: warning: variable '${pick(NOUNS)}' was never mutated; consider changing to 'let' constant`,
      `[${i + 1}/${lines}] Compiling AppTests ${module}Tests.swift`,
    ]))
  }
  if (failing) out.push(`Sources/App/${pick(MODULES)}.swift:${between(5, 300)}:9: error: cannot find '${pick(NOUNS)}Count' in scope`, "error: fatalError")
  else out.push(`Build complete! (${(rand() * 30 + 2).toFixed(2)}s)`)
  return out.join("\n") + "\n"
}

function testLog(): string {
  const out = ["Test Suite 'All tests' started."]
  let passed = 0, failed = 0
  for (const module of MODULES.slice(0, between(4, MODULES.length))) {
    out.push(`Suite ${module}Tests started.`)
    for (let i = 1; i <= between(3, 12); i++) {
      const ok = rand() > 0.04
      ok ? passed++ : failed++
      out.push(`  ${ok ? "✔" : "✘"} Test case${i}() ${ok ? "passed" : "failed"} after ${(rand() * 0.2).toFixed(3)} seconds.`)
      if (!ok) out.push(`    Expectation failed: (subject.${pick(NOUNS)}Count → ${between(1, 9)}) == ${between(10, 20)}`)
    }
  }
  out.push(`Test run with ${passed + failed} tests ${failed ? "failed" : "passed"} after ${(rand() * 9 + 1).toFixed(3)} seconds with ${failed} issue${failed === 1 ? "" : "s"}.`)
  return out.join("\n") + "\n"
}

function gitLog(): string {
  return Array.from({ length: between(5, 25) }, () => {
    const hash = Math.floor(rand() * 0xfffffff).toString(16).padStart(7, "0")
    return `${hash} ${pick(["fix", "feat", "perf", "test", "refactor", "docs"])}(${pick(MODULES).toLowerCase()}): ${pick(VERBS)} the ${pick(NOUNS)} ${pick(["once", "on the main actor", "in batches", "lazily", "before the first frame"])}`
  }).join("\n") + "\n"
}

function shellCommand(): { command: string; description: string; output: () => string } {
  const module = pick(MODULES)
  return pick([
    { command: "swift build 2>&1 | tail -n 200", description: "Build the package", output: () => buildLog(between(10, 180), rand() < 0.15) },
    { command: "swift test 2>&1 | tail -n 300", description: "Run the tests", output: testLog },
    { command: "git log --oneline -n 25", description: "Recent commits", output: gitLog },
    { command: `git diff --stat`, description: "Changed files", output: () => MODULES.slice(0, between(1, 8)).map((m) => ` Sources/App/${m}.swift | ${between(2, 80)} ${"+".repeat(between(1, 20))}${"-".repeat(between(0, 10))}`).join("\n") + "\n" },
    { command: `wc -l Sources/App/*.swift`, description: "Line counts", output: () => MODULES.map((m) => `${String(between(60, 420)).padStart(6)} Sources/App/${m}.swift`).join("\n") + "\n" },
    { command: `rg -n "${pick(NOUNS)}s" Sources/App/${module}.swift`, description: `Find uses in ${module}`, output: () => Array.from({ length: between(0, 30) }, () => `${between(5, 400)}:    let current = ${pick(NOUNS)}s${between(1, 30)}[id, default: 0]`).join("\n") + "\n" },
    { command: `xcrun simctl list devices booted`, description: "Booted simulators", output: () => "== Devices ==\n-- iOS 27.0 --\n    iPhone 17 Pro Max (5D1C2A00-0000-4000-8000-000000000369) (Booted)\n" },
    { command: `cat Sources/App/${module}.swift | head -n 80`, description: `Show ${module}`, output: () => (files[`Sources/App/${module}.swift`] ?? "").split("\n").slice(0, 80).join("\n") },
  ])
}

type Planned = { outputs: Array<Llm.Output> }

let callCounter = 0
function toolStep(turn: number, step: number): Array<Llm.Output> {
  const outputs: Array<Llm.Output> = []
  if (rand() < 0.4) outputs.push(Llm.reasoning(reasoning()))
  if (rand() < 0.2) outputs.push(Llm.text(prose(between(1, 3))))
  const parallel = rand() < 0.15 ? between(2, 3) : 1
  for (let index = 0; index < parallel; index++) {
    const id = `call_t${String(turn).padStart(2, "0")}_s${String(step).padStart(2, "0")}_${index}_${++callCounter}`
    const roll = rand()
    const module = pick(MODULES)
    if (roll < 0.55) {
      const shell = shellCommand()
      shellOutputs.set(id, shell.output())
      outputs.push(Llm.toolCall({ index, id, name: "shell", input: { command: shell.command, description: shell.description } }))
    } else if (roll < 0.72) {
      outputs.push(Llm.toolCall({ index, id, name: "read", input: rand() < 0.5 ? { path: `Sources/App/${module}.swift` } : { path: `Sources/App/${module}.swift`, offset: between(1, 40), limit: between(20, 120) } }))
    } else if (roll < 0.84) {
      outputs.push(Llm.toolCall({ index, id, name: "grep", input: { pattern: `func ${pick(VERBS)}`, path: "Sources", include: "*.swift" } }))
    } else if (roll < 0.9) {
      outputs.push(Llm.toolCall({ index, id, name: "glob", input: { pattern: pick(["**/*.swift", "Tests/**/*Tests.swift", "docs/*.md", "Sources/App/*.swift"]) } }))
    } else {
      outputs.push(Llm.toolCall({ index, id, name: "patch", input: { patchText: patchText(turn, step) } }))
    }
  }
  outputs.push(Llm.finish("tool-calls"))
  return outputs
}

function patchText(turn: number, step: number): string {
  const existing = Object.keys(owned)
  if (existing.length === 0 || rand() < 0.4) {
    const path = `Sources/App/Generated/Turn${turn}Step${step}.swift`
    const body = swiftFile(`Turn${turn}Step${step}`, between(15, 60)).split("\n")
    owned[path] = body
    return `*** Begin Patch\n*** Add File: ${path}\n${body.map((l) => "+" + l).join("\n")}\n*** End Patch`
  }
  const path = pick(existing)
  const lines = owned[path]!
  const at = between(5, lines.length - 4)
  const old = lines[at]!
  const replacement = old.includes("return") ? old.replace("return", "return /* bounded */") : `${old} // ${pick(VERBS)} ${pick(NOUNS)}`
  lines[at] = replacement
  return `*** Begin Patch\n*** Update File: ${path}\n@@\n ${lines[at - 2]}\n ${lines[at - 1]}\n-${old}\n+${replacement}\n ${lines[at + 1]}\n*** End Patch`
}

function finalReply(turn: number): Array<Llm.Output> {
  const module = pick(MODULES)
  const blocks = [
    `### ${pick(["Found it", "Done", "What changed", "Result"])}`,
    prose(between(2, 4)),
    Array.from({ length: between(2, 5) }, () => `- \`${pick(MODULES)}.swift\`: ${pick(VERBS)} the ${pick(NOUNS)} ${pick(["once per batch", "off the main actor", "behind a guard", "with a bounded window"])}`).join("\n"),
  ]
  if (rand() < 0.6) blocks.push("```swift\n" + (files[`Sources/App/${module}.swift`] ?? "").split("\n").slice(5, 5 + between(6, 24)).join("\n") + "\n```")
  if (rand() < 0.3) blocks.push(`| Metric | Before | After |\n| --- | --- | --- |\n| ${pick(NOUNS)} p50 | ${between(80, 400)} ms | ${between(20, 120)} ms |\n| ${pick(NOUNS)} p90 | ${between(200, 900)} ms | ${between(60, 300)} ms |`)
  blocks.push(prose(between(1, 2)))
  blocks.push(`Turn ${turn} complete.`)
  return [Llm.text(blocks.join("\n\n"), { chunkSize: 400 }), Llm.finish("stop")]
}

const shellOutputs = new Map<string, string>()
let compactions = 0
function compactionSummary(index: number): string {
  return [`## Summary ${index}`, prose(4), "### Done so far", ...MODULES.slice(0, 5).map((m) => `- \`${m}.swift\`: ${pick(VERBS)} the ${pick(NOUNS)} ${pick(["once per batch", "off the main actor", "behind a guard"])}`), "### Next", prose(2)].join("\n\n")
}
const plan: Array<Planned> = []
for (let turn = 1; turn <= TURNS; turn++) {
  const steps = Math.max(1, STEPS + between(-6, 6))
  for (let step = 1; step <= steps; step++) plan.push({ outputs: toolStep(turn, step) })
  plan.push({ outputs: finalReply(turn) })
}

// The fixture's project directory and model, and six hours of wall time
// ending where gauntlet-fixture.py lists the session.
function scrub(session: Record<string, unknown>, messages: Array<unknown>): string {
  const directory = (session.location as { directory: string }).directory
  let text = JSON.stringify({ session, messages })
  for (const path of [directory, directory.replace(/^\/private/, "")]) text = text.split(path).join("/fixture/gauntlet/app")
  text = text.split('"gpt-sim-model"').join('"gauntlet-model"').split('"providerID":"simulation"').join('"providerID":"gauntlet"')
  const value = JSON.parse(text) as { session: Record<string, unknown>; messages: Array<unknown> }
  const times: Array<number> = []
  const walk = (node: unknown, map: (t: number) => number) => {
    if (Array.isArray(node)) return node.forEach((child) => walk(child, map))
    if (node === null || typeof node !== "object") return
    for (const [key, child] of Object.entries(node as Record<string, unknown>)) {
      if (key === "time" && child && typeof child === "object") {
        for (const [field, t] of Object.entries(child)) if (typeof t === "number" && t > 1.7e12) (child as Record<string, number>)[field] = map(t)
      } else walk(child, map)
    }
  }
  walk(value, (t) => (times.push(t), t))
  const first = Math.min(...times), last = Math.max(...times), end = 1789600000000 - 120_000, span = 6 * 3600_000
  walk(value, (t) => Math.round(end - span + ((t - first) * span) / (last - first)))
  Object.assign(value.session, { id: "ses_gauntlet_long", projectID: "prj_gauntlet_app", title: "Long session" })
  return JSON.stringify({
    source: {
      producer: "perf/fixtures/long-session-drive.ts (opencode-drive 2.3.0, OpenCode v2.0.29, simulated model, real read/grep/glob/patch tools, scripted shell output)",
      order: "messages newest first, as GET /api/session/{id}/message pages them",
      seed: 369,
    },
    session: value.session,
    messages: value.messages,
  })
}

const api = (environment: Record<string, string>, path: string): unknown => {
  const result = Bun.spawnSync([CLI, "api", "get", path], { env: { ...process.env, ...environment } })
  if (result.exitCode !== 0) throw new Error(`api get ${path} failed: ${result.stderr.toString()}`)
  return JSON.parse(result.stdout.toString())
}

export default OpenCodeDriver.use(
  {
    project: { git: true, files },
    config: { autoupdate: false, permission: { "*": "allow" }, compaction: { auto: false } } as never,
    opencode: { command: [CLI] },
    tools: (registry) => {
      registry.handle("shell", ({ id }) =>
        Effect.succeed({ output: shellOutputs.get(id) ?? "ok\n", exit: (shellOutputs.get(id) ?? "").includes("error:") ? 1 : 0 }),
      )
    },
    llm: { settlementTimeout: 120_000 },
  },
  ({ ui, llm, environment }) =>
    Effect.gen(function* () {
      let next = 0
      yield* llm.serve((request) => {
        const body = request.body as { tools?: Array<unknown> }
        // Compaction asks without tools: answer it with a summary and keep the plan.
        if (!body.tools || body.tools.length === 0) {
          compactions++
          return Stream.fromIterable([Llm.text(compactionSummary(compactions), { chunkSize: 400 }), Llm.finish("stop")])
        }
        const planned = plan[next++]
        return Stream.fromIterable(planned ? planned.outputs : [Llm.text("Nothing left to do."), Llm.finish("stop")])
      })
      for (let turn = 1; turn <= TURNS; turn++) {
        yield* ui.submit(ASKS[(turn - 1) % ASKS.length]!)
        yield* ui.waitFor(`Turn ${turn} complete.`, { timeout: 120_000 }).pipe(
          Effect.catchTag("UiWaitTimeoutError", (error) =>
            Effect.gen(function* () {
              writeFileSync("stuck-frame.json", JSON.stringify(error.frame))
              const shot = yield* ui.screenshot("stuck")
              console.log(`stuck at turn ${turn}, served ${next}/${plan.length}; screenshot ${shot}`)
              return yield* Effect.fail(error)
            }),
          ),
        )
        console.log(`turn ${turn}/${TURNS} done (${next}/${plan.length} responses)`)
      }
      const sessions = api(environment, "/api/session") as { data: Array<{ id: string }> }
      const id = sessions.data[0]!.id
      const pages: Array<unknown> = []
      let cursor: string | undefined
      do {
        const page = api(environment, `/api/session/${id}/message?limit=200${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`) as { data: Array<unknown>; cursor?: { next?: string } }
        pages.push(...page.data)
        cursor = page.cursor?.next
      } while (cursor)
      const session = (api(environment, `/api/session/${id}`) as { data: Record<string, unknown> }).data
      writeFileSync(OUT, scrub(session, pages))
      console.log(`exported ${pages.length} messages from ${id} to ${OUT}`)
    }),
)
