import { defineScript, Llm } from "opencode-drive"
import { Effect, Schedule, Stream } from "effect"

// A real isolated V2 server streams reasoning, then a bold-heavy Markdown table
// in small chunks, a paragraph while the turn is still running, then holds the
// turn before a closing line. Prompts are `Stream a table <token>`; the token is
// echoed into the reply so a native test can target exactly one turn.
const reply = (token: string) => [
  "Here is the comparison:\n\n",
  "| Option | **Strength** | **Risk** | Next step |\n",
  "|---|---|---|---|\n",
  `| **Alpha-${token}** | Streams markdown through live deltas | **Medium** — wide cells wrap | Keep the newest row visible |\n`,
  "| **Beta** | Horizontal scrolling native table | **High** — long bold labels | Measure after each structural update |\n",
  "| **Gamma** | Durable REST snapshot at the end | **Low** — arrives after text.ended | Never wait for settlement |\n",
  `| **Delta-${token}** | Final row lands mid-turn | **Medium** — still running | Show it above the composer |\n`,
  `\nMid-turn note ${token}: the table is complete but the turn is still running.`,
].join("")

export default defineScript({
  launch: "manual",
  project: { git: true, files: { "README.md": "# Streaming table demo\n" } },
  config: { autoupdate: false },
  run: ({ server, llm, fs, artifacts }) => Effect.gen(function* () {
    yield* server.launch()
    yield* llm.serve((request) => {
      const body = JSON.stringify(request.body)
      if (body.includes("title generator")) return Stream.make(Llm.text("Streaming table"))
      const token = [...body.matchAll(/Stream a table ([A-Za-z0-9]+)/g)].at(-1)?.[1]
      if (token) {
        return Stream.make(
          Llm.reasoning("Comparing the options before writing a table.", { delay: 40, chunkSize: 12 }),
          Llm.text(reply(token), { delay: 120, chunkSize: 12 }),
          Llm.pause(8000),
          Llm.text(`\n\nClosing line ${token}: the stream has finished.`),
        )
      }
      return Stream.make(Llm.text("Ready."))
    })
    // Plain HTTP instead of Drive's bundled SDK, which can lag the V2 wire shape.
    const session = yield* Effect.promise(async () => {
      const registration = await Bun.file(`${artifacts}/home/.local/state/opencode/service-local.json`).json()
      const response = await fetch(`${registration.url}/api/session`, {
        method: "POST",
        headers: {
          authorization: `Basic ${btoa(`opencode:${registration.password}`)}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({ title: "Streaming table", location: { directory: `${artifacts}/files` } }),
      })
      if (!response.ok) throw new Error(`session create failed: ${response.status} ${await response.text()}`)
      return (await response.json()) as { id: string }
    })
    yield* fs.writeFile("home-demo.json", JSON.stringify({ chats: { "Streaming table": session.id } }))
    console.log("Streaming table demo is ready.")
    yield* Effect.promise(() => Bun.file(`${artifacts}/files/home-demo.stop`).exists()).pipe(
      Effect.repeat({ schedule: Schedule.spaced("250 millis"), until: (stopped) => stopped }),
    )
  }),
})
