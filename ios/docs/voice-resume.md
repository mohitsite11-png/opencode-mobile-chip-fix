# Voice session rotation and reconnect

Both `LiveCallCoordinator` (GPT-Live, default; see [voice-gpt-live.md](voice-gpt-live.md)) and `VoiceCallCoordinator` (Realtime) share this standby-rotation and reconnect model across 60-minute session limits and socket drops.

## Design

```ts
VoiceCallCoordinator / LiveCallCoordinator // one call; the reducer sees only Reconnecting / Call failed
├─ active: Socket               // carries mic audio, playback, tools
├─ standby: Socket?             // a seeded replacement, waiting for a quiet moment
├─ turns: [Turn]                // what was said (user transcripts, agent replies), last 40
├─ floor: VoiceTurnTaking       // who may speak
├─ openCalls / orphanCalls      // tool calls on the active socket vs. retired ones
└─ undelivered: [String]        // context waiting for the next confirmed session
```

- **Rotation before the limit.** At 55 min (or `expires_at` − 5 min, from `session.created`), open a second socket
  with the same config and seed it with one **system message**: the last 10 turns and any delegated work still
  running. Swap when the floor is free (nobody speaking, nothing generating, playback drained), then send what was said
  between seeding and the swap ("Since then: …") and close the old socket. If no quiet moment comes by 58 min, swap
  anyway. Rotation is silent: no Reconnecting state.
- **Unexpected close.** A `session_expired` error, a 1001 close, or any socket failure: use the standby if it's
  ready, otherwise reconnect with backoff (0.5 s, 2.5 s, 6 s), seeded the same way. A reply cut off mid-generation, or
  a user turn left unanswered, is asked for again once the new session confirms. The bar shows Reconnecting only if
  the gap passes 1 s.
- **Tool results across sessions.** `call_id`s belong to their socket. A result for a retired socket's call goes in
  as a system message ("Result of an earlier request, made before the call moved to this connection: …") followed by
  a reply when the floor is free.
- **Final failure.** After the last retry the call ends (`.dropped`) with a “Call failed” pill above the composer
  (its menu: **Retry**, **Dismiss**; see voice.md). Retry rejoins: it starts a new call whose instructions carry this call's tail as the previous call.
- **Copy.** No "recovered" notices. Harmless Realtime races are logged only; one clear "Call ended" for a real end.
- **Choices.** Seeded context uses a single `input_text` system message rather than user/assistant items, and turn-boundary swaps reuse `VoiceTurnTaking` so rotation never cuts off the agent or user.

## Call Memory (experimental)

`voiceCallMemory`, Settings › Experimental › Calls › Call Memory. An experiment to find out whether calls that remember
earlier ones feel better, kept on the phone and small enough to change quickly (`VoiceCallMemory.swift`). Off, calls
start exactly as above. GPT-Live can't reopen a closed session, so every call is still a new one; this changes only
what it starts knowing.

- **Source.** Only what the phone already keeps: each session's `VoiceTranscriptRecord` (its `log` of up to 400
  caption lines, both sides, and the user-only `tail`), for the 64 sessions called most recently. With the experiment
  on, records also keep the session's `title` so results can name it. Nothing is summarized and nothing new is uploaded.
- **Call start.** `VoiceCallMemory.recall` runs once when the call starts and replaces the "Previous Voice Call"
  section with "Call Memory", which drops the "never repeat or recap" rule: the model may bring up earlier calls when
  they help, never as unrequested recaps, and nothing from them is a request now.
  - **Call back within 30 minutes** (`resumeWindow`): the last 10 caption lines, both sides (`resumeTurns`), and on
    GPT-Live the call opens by itself with one line naming where it left off and asking whether to carry on
    (`openingNotice`, sent as an announcement on the first connect only, never on a reconnect or rotation). This is
    deliberately on every call back, to judge how irritating it is.
  - **Later:** when the last call on this session ended, and what the user said last.
  - **Other sessions:** up to 5 other sessions on this server, newest first, each with its title, how long ago, and
    the user's last line there.
  - A mid-call move drops the last-call part (it was the old session's) and keeps the rest.
- **`recall_calls(query, limit)`.** A delegator tool, in the schema only with the experiment on
  (`VoiceDelegator.callMemoryTools`, outside `tools` so the voice lab's parser is unchanged). Plain keyword search over
  every saved call log on this server: filler words dropped, lines scored by shared words (a title match counts too),
  newest first on a tie, each line once, with the lines around it. The Built-in delegator (phone key and Server Voice)
  has it; the OpenCode Session delegator doesn't yet.
- `VoiceCallMemoryTests` pins the start context, the section's swap, the search and the tool's gating.

