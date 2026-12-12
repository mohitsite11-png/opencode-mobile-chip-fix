import { defineScript, Llm } from "opencode-drive"
import { Effect, Schedule, Stream } from "effect"

// A real isolated V2 server for prompts sent from outside the composer (as the
// voice delegator sends them). Two sessions: "Blog game" and "Slack bot".
// A prompt containing `slow` holds its turn for a while before replying, so a
// run stays busy (a later prompt steers into it); others reply at once.
export default defineScript({
  launch: "manual",
  project: { git: true, files: { "README.md": "# Working order demo\n" } },
  config: { autoupdate: false },
  run: ({ server, llm, fs, artifacts }) => Effect.gen(function* () {
    yield* server.launch()
    yield* llm.serve((request) => {
      const body = JSON.stringify(request.body)
      if (body.includes("title generator")) return Stream.make(Llm.text("Demo chat"))
      const slow = [...body.matchAll(/slow ([0-9]+)/g)].at(-1)?.[1]
      if (slow) {
        return Stream.make(
          Llm.reasoning("Looking into it.", { delay: 40, chunkSize: 12 }),
          Llm.pause(Number(slow)),
          Llm.text("Done looking. The lockbox now has an opaque lid and brass corners.", { delay: 60, chunkSize: 10 }),
        )
      }
      return Stream.make(Llm.text("Ready.", { delay: 40 }))
    })
    const registration = yield* Effect.promise(() => Bun.file(`${artifacts}/home/.local/state/opencode/service-local.json`).json())
    const call = (path: string, init: RequestInit = {}) => Effect.promise(async () => {
      const response = await fetch(`${registration.url}${path}`, {
        ...init,
        headers: {
          authorization: `Basic ${btoa(`opencode:${registration.password}`)}`,
          "content-type": "application/json",
        },
      })
      if (!response.ok) throw new Error(`${path} failed: ${response.status} ${await response.text()}`)
      return response.json() as Promise<any>
    })
    const chats: Record<string, string> = {}
    for (const title of ["Slack bot", "Blog game"]) {
      const session = yield* call("/api/session", {
        method: "POST",
        body: JSON.stringify({ title, location: { directory: `${artifacts}/files` } }),
      })
      chats[title] = (session.data ?? session).id
    }
    yield* fs.writeFile("home-demo.json", JSON.stringify({ chats }))
    console.log("Working order demo is ready.")
    yield* Effect.promise(() => Bun.file(`${artifacts}/files/home-demo.stop`).exists()).pipe(
      Effect.repeat({ schedule: Schedule.spaced("250 millis"), until: (stopped) => stopped }),
    )
  }),
})
