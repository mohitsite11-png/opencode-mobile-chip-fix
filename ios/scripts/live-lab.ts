// Stand-in OpenAI GPT-Live WebSocket server for the simulator lab.
//
//   bun scripts/live-lab.ts --port 4131 --limit 24 [--script <file.json>]
//
// Launch the app with OPENCODE_LAB_LIVE_URL=ws://127.0.0.1:4131 and
// OPENCODE_LAB_VOICE_ROTATE_AFTER=12.

if (!process.argv.includes("--engine")) {
  process.argv.push("--engine", "live")
}
if (!process.argv.includes("--port")) {
  process.argv.push("--port", "4131")
}
await import("./realtime-lab.ts")
