# Voice lab

The iOS app's voice call in a browser on the Mac, against a real OpenCode V2 server, with a debug panel. Prompts, tool schemas, limits and timings are read live from the Swift sources, so the lab runs what the app would run.

```sh
cd packages/voice-lab && bun install
nexus run voice-lab -- bun run dev      # http://voice-lab.localhost:1355
# or: bun run dev                       # http://127.0.0.1:4311
```

`OPENAI_API_KEY` must be in the environment that starts it (`2password run --env "OPENAI_API_KEY=op://…" -- nexus run voice-lab -- bun run dev` works too). The key stays in the lab server; the browser never sees it or the OpenCode password.

## What's in it

- **App skeleton:** the drawer (Pinned, Recents with running dots, search, New Session with a project), the session's transcript (Voice messages, Used N tools, steering and queued messages), live updates over `/api/event`, and a composer (Send, Steer, Queue, Stop). Right-click a session to pin it.
- **Voice call:** GPT-Live (default) or Realtime, any voice, captions of both sides, Mute, a speaker-only mute, and level meters. The call follows the screen: moving sessions sends GPT-Live the retarget delta (Realtime gets new instructions).
- **Typed requests:** the dashed box under the call bar sends text down the delegation path as if spoken, with or without a call, so the delegator can be tested without audio. On a live Realtime call it's a typed user turn instead.
- **Debug panel:** a four-track Timeline (you, voice agent, delegator, tools) with markers; Delegator (what it received, each round's plan, timing and tokens, every tool call with arguments and result, what was spoken, watched replies); Appends (every instructions, thinking and commentary append, how long the quiet gate held it and why, and what was dropped); Log; Wire (every JSON event both ways); Prompts; Settings.
- **Experiments:** pick the Swift source (this worktree, other voice worktrees, or `anomaly/main`) and reload; override the voice or delegator instructions for the next call, or append instructions to a live call; change models, voice, reasoning effort, and `VoiceCallTiming` values; limit writes to sessions the lab created, or make it read-only.
- **Speech policy:** Settings → Speech policy picks:
  - **main** (default): the shipped rules, with prompts, tools and timings read from `anomaly/main`, fetched. A result waits only so it doesn't cut off speech: at most 5 s of the voice agent's speech, and the user's speech always holds it. A delegation's answer is protected on its own clock (1.2 s to start, then while it's spoken, up to 15 s after it was sent). A result waits up to 20 s from arrival for a request that read its session, 2 s otherwise.
  - **pre-fix**: the rules at 6830db79, for comparison. A result waits until the conversation is idle and no delegator request runs.
  - **branch**: a work-in-progress branch or worktree. Set `VOICE_LAB_BRANCH_SOURCE` (`worktree:/path` or `ref:<branch>`), or use the field under the policy in Settings. It defaults to `../opencode-ios-voice-steer` (`fix/voice-steer-result`, OC-268). It reads the branch's own prompts and timings. Its logic changes are ported behind `policy === "branch"` in `src/core/live.ts`, `replyWatch.ts`, `text.ts` and `delegator.ts`, currently through 12d0612d (`BRANCH_PORTED_COMMIT`): a steer's backgrounded work reports its real result, the 5 s limit counts from the user's last words, and a result held since before the reply to the user waits for that reply to finish (at most 15 s from its start). Settings shows the voice logic the branch changes relative to main, and warns when it moves past the port.

  The Swift source picker in Prompts defaults to "the speech policy's own". main's logic is ported from `MAIN_PORTED_COMMIT` (533b2bc4, in `src/server/spec.ts`), and Settings warns when the shipped voice logic moves past it. To re-sync, diff `VoiceCallClient.swift`, `VoiceWorkClient.swift` and `VoiceFeature.swift` from that commit, mirror the change, then bump the constant. The app's FIFO send slot needs no port: browser WebSocket sends never suspend, and the lab never swaps sessions mid-call.
- **Silent context (experiment):** sends each result as `session.thinking.append` the moment it lands, ahead of its spoken announcement (the Gemini SILENT / LiveKit insert-then-announce pattern). Not in the app.
- **Call log:** Export Log saves the app's `VoiceCallLog` JSON; Upload sends it to `packages/voice-logs` (asks first) and opens the replay.
- **Server:** the app's auth model. By default the local service (`~/.local/state/opencode/service.json`); Settings takes an address, username, password and custom headers, or a pairing code from `opencode pair`. Saved to `.voice-lab.local.json` (mode 600, ignored by git). `OPENCODE_URL`, `OPENCODE_USERNAME`, `OPENCODE_PASSWORD` and `OPENCODE_HEADERS` (JSON) override it.

## Faithful to the app

Read from Swift on every load (`src/server/spec.ts`, `bun run spec` prints it and any problems): the delegator's model, instructions, 23 tool schemas, round limit and last-round note; `VoiceInstructions` for GPT-Live and Realtime (rendered from the Swift templates, interpolations included), the retarget delta, the context sections and Realtime's tools; `VoiceHandoff`'s headers, framing words and limits; `VoiceTranscriptTail` limits; the reply notices; `VoiceCallTiming.live`; models, voices and transcription settings. If the Swift changes shape, the Prompts tab lists what couldn't be read rather than guessing.

Ported by hand (`src/core/`): the delegator loop and every tool's behavior (`VoiceDelegatorWorkspace`), `VoiceHandoff.format/parse/framing`, `VoiceTranscriptTail`, the reply readers (`formatRecentMessages`, `fullReply`, `newestReply`, truncation markers), `LiveContentChunker`, `QuietGate`, `VoiceTurnTaking`, `PlaybackScheduler`, and `LiveCallCoordinator`'s delegation settle, acknowledgement wait, silent-frame gating, append holding, answer gate and idle announcements. The OpenCode client uses the app's routes and bodies (client-made session and message IDs, steer/queue delivery, `moveToBackground` before a steer, the `/wait` long poll).

## Not yet the same

- **Transport:** WebSocket through the lab server. The app prefers WebRTC for both engines; audio timing and jitter differ.
- **Audio:** the browser's echo cancellation and resampling, not the app's voice processing. Use headphones for barge-in tests. Levels are bars, not the dot scope.
- **No long-call recovery:** standby rotation and reconnects aren't ported; a dropped socket ends the call.
- **Reply watch:** `ReplyWatch`'s holding, claiming, covering and "already told" wording are ported; its SSE settlement probes, wait retries and connecting phase aren't (each prompt waits on `/wait`).
- **Board:** `unread`/`needs_input` come from the server's idle/viewed times only; the lab has no attention reads, mutes, or favorites. Model picks waiting on a screen aren't modelled.
- **Call log attachments** go inline in the prompt (no upload).

## Scenario runs

`scripts/scenarios/` scripts calls in Kit's own voice (his ElevenLabs Professional Voice Clone, or Fish Audio's clone without an ElevenLabs key) through the call's scripted microphone, on scratch sessions only, and judges each run: results lost or spoken twice, appends sent over the user or the agent, and how long each result was held.

```sh
bun --env-file=/Users/kit/code/open-source/psychopomp/.env scripts/scenarios/clips.ts   # once; cached in .clips/
bun scripts/scenarios/run.ts --policy main,prefix[,branch] [--only long-chat,steer] [--silent] [--keep]
```

Results land in `.scenario-runs/<time>/` (call logs, transcripts, appends, the wire log, a screenshot). Rounds are written up in `scenarios/results.md`. Kit's own checklist is `CHECKLIST.md`.

## Verifying

```sh
bun run test       # spec extraction, templates, handoff, tail, chunking, quiet gate
bun run smoke      # the delegator against the real server, on a scratch session it deletes after
```
