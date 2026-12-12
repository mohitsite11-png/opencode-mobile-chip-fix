import { defineScript, Llm } from "opencode-drive"
import { DateTime, Effect, Schedule, Stream } from "effect"

// A real isolated V2 server with simulated model output. No production sessions
// or model providers are used. The native app connects through drive-home.py.
export default defineScript({
  launch: "manual",
  project: { git: true, files: { "README.md": "# Mobile workspace demo\n" } },
  config: { autoupdate: false },
  run: ({ server, llm, fs, artifacts }) => Effect.gen(function* () {
    const opencode = yield* server.launch()
    const asked = new Set<string>()
    yield* llm.serve((request) => {
      const body = JSON.stringify(request.body)
      if (body.includes("title generator")) return Stream.make(Llm.text("Demo chat"))
      const startup = body.lastIndexOf("Check startup performance")
      const release = body.lastIndexOf("Choose the release approach")
      const marker = startup > release ? "startup" : release >= 0 ? "release" : undefined
      if (marker && !asked.has(marker)) {
        asked.add(marker)
        return Stream.make(
          Llm.toolCall({ index: 0, id: `call_${marker}`, name: "question", input: { questions: [{
            header: marker === "startup" ? "Profiler" : "Release",
            question: marker === "startup" ? "Can I run the startup profiler?" : "Which release approach should we use?",
            options: [
              { label: "Go ahead", description: "Continue with the proposed approach." },
              { label: "Review first", description: "Show the plan before proceeding." },
            ],
            multiple: false,
          }] } }),
          Llm.finish("tool-calls"),
        )
      }
      if (marker) return Stream.make(Llm.text("Thanks! Your choice is recorded. This demo task is complete."))
      return Stream.make(Llm.text("The review is ready. Everything here is synthetic demo content."))
    })
    const chats: Record<string, string> = {}
    for (const title of ["Update screenshots", "Review database changes", "Investigate slow startup", "Plan the release"]) {
      const session = yield* opencode.session.create({ title })
      yield* opencode.project.update({ projectID: session.projectID, name: "Mobile workspace" })
      chats[title] = session.id
      yield* opencode.session.prompt({ sessionID: session.id, text: "Prepare a short review for this demo." })
      yield* opencode.session.wait({ sessionID: session.id })
      yield* opencode.session.rename({ sessionID: session.id, title })
      const observed = yield* opencode.session.get({ sessionID: session.id })
      if (observed.time.idle !== undefined && title !== "Review database changes") {
        yield* opencode.session.view({ sessionID: session.id, idle: DateTime.toEpochMillis(observed.time.idle) })
      }
      if (title === "Plan the release") yield* opencode.session.prompt({ sessionID: session.id, text: "Choose the release approach" })
    }
    yield* fs.writeFile("home-demo.json", JSON.stringify({ chats }))
    console.log("Native home demo sessions are ready.")
    // The bridge writes this marker on shutdown. Completing the script lets
    // Drive clean up its own server; CLI signals do not reach the script worker.
    yield* Effect.promise(() => Bun.file(`${artifacts}/files/home-demo.stop`).exists()).pipe(
      Effect.repeat({ schedule: Schedule.spaced("250 millis"), until: (stopped) => stopped }),
    )
  }),
})
