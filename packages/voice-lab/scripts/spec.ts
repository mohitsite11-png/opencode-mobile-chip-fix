// Prints what the lab reads from the Swift sources, and any problems.
//   bun scripts/spec.ts [source]   (default | worktree:/path | ref:anomaly/main)
import { listSources, parseSource, readSpec } from "../src/server/spec.ts"

const spec = readSpec(parseSource(process.argv[2]))
const full = process.argv.includes("--json")
if (full) console.log(JSON.stringify(spec, null, 2))
else {
  console.log(`source ${spec.source.root} @ ${spec.source.commit} (${spec.source.branch})`)
  console.log(`delegator ${spec.delegator.model}, ${spec.delegator.tools.length} tools: ${spec.delegator.tools.map((t) => t.name).join(", ")}`)
  console.log(`instructions: ${spec.delegator.instructions.length} chars; live template ${spec.instructions.live.length} segments; realtime ${spec.instructions.realtime.length}`)
  console.log(`live ${spec.live.model} voices ${spec.live.voices.length}; realtime ${spec.realtime.model} (${spec.realtime.voices.length} voices)`)
  console.log(`timing`, spec.timing)
  console.log(`sources`, listSources().map((s) => s.id))
}
if (spec.problems.length) {
  console.error(`\n${spec.problems.length} problem(s):\n- ${spec.problems.join("\n- ")}`)
  process.exit(1)
}
