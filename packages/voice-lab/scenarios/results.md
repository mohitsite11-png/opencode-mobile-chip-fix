# Scenario runs

Latest round: 2026-10-13 (latest), the branch column rerun on `fix/voice-steer-result` c2e19e7c. Earlier rounds from 2026-10-13 and 2026-10-12 are kept below.

## 2026-10-13 (latest): branch at c2e19e7c

- **What changed in the branch:** c2e19e7c restores OpenAI's canonical `Delegation policy:` headings (`Backend tools:`, `Delegate to the backend when:`, `Do not delegate to the backend when:`, with explicit fire-and-forget and pre-speech delegation rules), adds a client-side synthetic delegation backstop (`claimsUnstartedWork`) when a settled assistant utterance claims work without `session.delegation.created`, and makes user-speech holding robust by feeding captured microphone speech energy (`PCM.hasUserSpeechEnergy`) into `QuietGate`, requiring 1.2 s of settled silence (`liveUserSilence`, re-armed on mute/delegation/reply), and keeping `replyToUser` aligned when a trailing `input_transcript.delta` lands right after the assistant's reply audio begins.
- **Logs:** `~/code/home/artifacts/voice-lab-scenarios-2026-10-13-branch-c2e19e7c/`.

| Scenario | branch c2e19e7c (2 full rounds, `--retries 0`) | branch 12d0612d (before) |
| --- | --- | --- |
| Quick task, waited on | ✅ ×2 (1st call each): 3.4–4.2 s, covered by the answer | ✅ 3.3 s |
| Result lands mid-story | ✅ ×2 (1st call each): 5.0 s; cuts the story by design | ✅ 5 s (2nd call) |
| Result while you talk (`user-talking`) | ✅ ×2 (1st call each): held 13.0–13.3 s across the turn and the agent's reply, then spoken | ✅ ×2 |
| Result held through the turn (`user-talking-early`) | ✅ ×4 (1st call each): held 5.8–29.4 s across mid-sentence transcript pauses and the agent's full reply (up to the 15 s reply hold), zero user cuts | ✅ ×2 |
| Noisy room (`noisy-room`, new: ~-38 dBFS music + murmur under speech & silence) | ✅ ×2 (1st call each): held 14.1–24.2 s across the user's monologue and the agent's reply, then released despite continuous background music/noise (`cutUser: 0`) | not run |
| "Is it done yet?" | ✅ ×3 (1st call each): both the initial `sleep 30` and `"Is it done yet?"` delegated natively; result spoken once | ⚠️ first request not delegated |
| Two tasks together | ✅ ×2 (1st call each): both `alpha` and `beta` delegated in one turn and spoken once each | ✅ (3rd call) |
| Interrupt mid-story | ✅ ×2 (1st call each): both the initial `sleep 12` and the interrupted Tokyo time lookup delegated natively; result spoken once | ✅ |
| Steer a running session | ✅ ×2 (1st call each): both prompts delegated natively; real result `"2 files: README.md and notes.txt"` spoken once | ✅ |
| Switch session mid-call | ✅ ×2 (1st call each): both the `sleep 15` on Alpha and `"open the Beta scratch session"` delegated natively; result named Alpha | ✅ 1st call |
| 30 s silence, result pending | ✅ ×2 (1st call each): delegated natively, 0 s hold once ready | ✅ 1st call |

Across all 20 scenario calls (plus 2 standalone `user-talking-early` calls and 20 benchmark clip calls):

- **Zero missed delegations:** 28/28 delegations across the 20 scenario calls succeeded on the first attempt (`--retries 0`), compared to 25/53 undelegated calls in the first 2026-10-13 round and 4/17 in the 12d0612d round. On the 10-clip isolation benchmark (2 rounds, 20 calls), native delegation rose from 5/10 (50%) on `main` to 19/20 (95%), and 20/20 (100%) with the client-side synthetic delegation backstop.
- **Nothing appended while the user spoke or while the agent replied to them:** mic energy + 1.2 s settled silence held results across mid-turn transcript gaps > 450 ms, and `replyToUser` stayed aligned when the final `input_transcript.delta` arrived after the reply's initial audio burst.

## 2026-10-13 (later): branch at 12d0612d

- **What changed in the branch:** 12d0612d adds that a result held since before the voice agent's reply to the user waits for that reply to finish, at most 15 s from the reply's start. The lab now ports through it (`BRANCH_PORTED_COMMIT`).
- **The branch moved mid-round:** it was rebased onto newer main as b5141a75, with the same commits under new hashes. Its voice-logic patch against main is byte-for-byte the same, so the last four runs on b5141a75 count as 12d0612d. The lab's port check now compares that patch rather than commit hashes, and it reports "rebased since the port, same voice logic".
- **New scenario,** `user-talking-early`: the result lands about 12 s into a 19 s user turn, so it's held across the end of the turn and the agent's reply. The original `user-talking` lets the result land near the turn's end.
- **Logs:** `~/code/home/artifacts/voice-lab-scenarios-2026-10-13-branch-12d0612d/`.

| Scenario | branch 12d0612d | branch 69c25205 (before) |
| --- | --- | --- |
| Quick task, waited on | ✅ 3.3 s, covered by the answer | ✅ 3.5 s |
| Result lands mid-story | ✅ 5 s (2nd call); cuts the story by design | ✅ 5 s |
| Result while you talk (`user-talking`) | ✅ ×2. Once the agent replied to the user and the result followed 0.5 s after that reply ended. Once the agent's first words after the turn were the result itself (released 1.5 s after the user stopped, before any reply started). | ⚠️ result 5 s after the user's last words **clipped the end of the reply** |
| Result held through the turn (`user-talking-early`, new) | ✅ ×2. Held 6.5–7.3 s and never sent during the turn. Once the agent replied first (36.1–39.3 s) and **the result went out 0.4 s after the reply ended**, not into it. Once the agent didn't reply, and the result went out 1.5 s after the turn. | not run |
| "Is it done yet?" | ⚠️ first request not delegated; the "is it done" delegation started it ("started, not done yet"); result spoken once | ⚠️ same |
| Two tasks together | ✅ (3rd call) both results spoken once, back to back | ✅ |
| Interrupt mid-story | ✅ the delegator ran both the sleep and the Tokyo lookup; result spoken once | ✅ |
| Steer a running session | ✅ **real result**: "2 files: README.md and notes.txt", after "moved work to the background; waiting for its result"; one announcement for both prompts | ✅ |
| Switch session mid-call | ✅ 1st call; result named "from the earlier request" | ✅ (3rd call) |
| 30 s silence, result pending | ✅ 1st call, 0 s | ❌ never delegated in 3 calls |

Across every branch run:

- **Duplicates:** none. The judge flagged "alpha/beta spoken 2×" in two-tasks, but that counted the session titles. Each result was spoken once.
- **Nothing appended while the user spoke.** No result append went out during the user's turn or within the 450 ms pause after their last words.
- **The clip is fixed.** In the two runs where the agent replied to the user before the result, the result waited for the reply to end. `test/live.test.ts` covers the rule (main releases at the 5 s limit, branch holds while the reply is spoken, up to 15 s from its start).

**For comparison, main on `user-talking-early`:**

- **What happened:** the result went out at 40.0 s while the user was still mid-sentence (their turn ran 22.7–41.0 s). Their last transcript delta was 454 ms old, just past the gate's 450 ms pause, so a gap in the transcript stream released it.
- **Policies affected:** the branch shares that gate. This is a new finding: the user's speech is judged from transcript deltas, and a pause in them over 450 ms mid-sentence lets a result through.

**Still open:** GPT-Live acknowledges without delegating. It happened in 4 of 17 branch calls this round, plus a first request in 2 more ("is it done yet", and one `user-talking` call where GPT-Live said "Pelican." itself and the sleep request was never sent).

## 2026-10-13: main (shipped) vs pre-fix vs branch

- **Setup:** GPT-Live (`gpt-live-1`, marin) with the delegator (`gpt-6.1-sol`), against the local V2 server (2.0.27). Kit's voice came from his ElevenLabs Professional Voice Clone, fed into the call's scripted microphone, on scratch sessions only.
- **Policies:** each ran its own Swift for prompts, tools and timings.
  - **main:** `ref:anomaly/main` @ c96ca091. The lab's logic was ported from 533b2bc4: answer protection on its own clock, the user's speech holding after the cap, 20 s from arrival, call-scoped cleanup.
  - **pre-fix:** `ref:6830db79`.
  - **branch:** `fix/voice-steer-result` @ 69c25205 (OC-268), read from its worktree. The lab ports its logic: a steer's backgrounded work reports its real result, and the 5 s limit counts from the user's last words. Its prompt changes (only delegating starts work; a folded request is done whole) come from its Swift directly.
- **Logs:** call logs are in `~/code/home/artifacts/voice-lab-scenarios-2026-10-13-resync/`.

| Scenario | main (shipped) | pre-fix (6830db79) | branch (69c25205) |
| --- | --- | --- | --- |
| Quick task, waited on | ✅ answer after 3.1 s; notice covered by the answer | ✅ 3.3 s | ✅ 3.5 s |
| Result lands mid-story | ✅ **5 s**; cuts the story by design | ⚠️ **93.5 s**, after the story ended | ✅ 5 s |
| Result while the user talks (19 s) | ✅ landed as the user stopped; agent replied first, result **4 s** later | ✅ 6.8 s | ✅ agent replied first; result 5 s after the user's last words (9.5 s after landing), cutting the end of that reply |
| "Is it done yet?" | ⚠️ first request not delegated; the "is it done" delegation started it, and the result was spoken once | ❌ ×2: first request not delegated; the delegator said "it's idle, no reply" and never ran it | ⚠️ first request not delegated; the delegator started it, then said "running, not done", and the result was spoken once |
| Two tasks together | ✅ (3rd call) 0 s and 1.9 s; the second waited for the first to be said | ✅ (4th call) 0 s and 3.7 s | ✅ (1st call) 0 s and 2.2 s |
| Interrupt mid-story | ✅ result landed during the Tokyo request: **2 s unclaimed grace**, then spoken | ❌ first request not delegated; the delegator ran only the lookup | ✅ first request not delegated, but **the delegator ran both** (sleep, plus Tokyo time); result spoken once |
| Steer a running session | ❌ placeholder only ("it's in progress") | ❌ same | ✅ **real result**: "2 files: README.md and notes.txt"; both prompts answered by one announcement |
| Switch session mid-call | ⚠️ first request carried by the "open Beta" delegation; result spoken once, naming Alpha | ✅ | ✅ (3rd call) |
| 30 s silence, result pending | ✅ 0 s (3rd call) | ✅ 0 s, but GPT-Live said "Lantern." twice from one append | ❌ never delegated in 3 calls (not rerun) |

Notes on the table:

- No run sent a result over the user, and no announcement was sent twice.
- main's only cut-off is the intended 5 s cap mid-story.
- The unclaimed 2 s grace was exercised for the first time (interrupt, main), and behaved as specified.
- Bug 5 of the first round (the cap counting user speech) didn't recur. The result landed as the user stopped, and the agent replied to them before saying it. A result landing early in a long turn wasn't tested this round.

**What the branch fixes** (both seen working here):

- **Steering a running shell:** the real result is spoken, not the placeholder. The lab logged "moved work to the background; waiting for its result" and announced once, 15 s later.
- **A folded request:** it's done whole instead of dropped.

**Still open, every policy:**

- **GPT-Live acknowledges without delegating.**
  - 25 of 53 calls never delegated: 12 of 22 on main, 6 of 16 on pre-fix, 7 of 15 on branch.
  - In 6 more, the first request wasn't delegated.
  - The branch's new instruction ("only delegating starts work; never say started without it") didn't visibly reduce it.

The runner now waits for any delegator request still working before it ends a run. In one interrupt run the Tokyo answer was still out when the run stopped.


## 2026-10-12: pre-fix vs the fix at f465d5fd

GPT-Live (`gpt-live-1`, marin) with the delegator (`gpt-6.1-sol`) against the local V2 server (2.0.26). Kit's voice came from his ElevenLabs Professional Voice Clone (`eleven_v4`), fed into the call's scripted microphone in real time with room tone between clips. Each run used a fresh scratch session ("Alpha scratch", plus "Beta scratch" where needed) in a scratch folder. Writes were limited to those sessions, which were deleted afterwards.

- **Policies (this round's names):** `main` meant the rules at 6830db79 (now called pre-fix). `fix` was ported from `voice/speak-results-promptly` f465d5fd. The fix has since merged into `anomaly/main` with seven more voice commits (answer clock from its own audio, one batch at a time, 20 s counted from arrival, and more), so these runs predate those.
- **Retries:** a call where GPT-Live never delegated was retried, up to twice. The first attempt's log is kept.
- **Logs:** call logs and run records are in `~/code/home/artifacts/voice-lab-scenarios-2026-10-12/` (`<scenario>-<policy>.call-log.json` in the app's VoiceCallLog format, `.run.json` with appends, transcripts and the wire log; `raw-runs/` has everything).
- **Re-run:** today this is `--policy prefix`; the fix as of f465d5fd is no longer a lab option.

### Results

Column key:

- **Landed while:** what was happening when the result came back.
- **Held:** how long until something carrying the result went to the voice agent.
- **Cut:** whether a result append went out while the voice agent was speaking (agent) or the user was (user).

In this round `main` meant pre-fix and `fix` meant f465d5fd.

| Scenario | Policy | Delegated | Landed while | Held | Spoken | Cut | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Quick task, waited on | main | yes | quiet (delegator waiting) | 2.9 s → answer | once (answer; held notice dropped) | none | ✅ |
| | fix | yes | quiet (claimed by `wait_for_session`) | 3.0 s → answer | once | none | ✅ |
| Long task, story running | main | yes | agent speaking | **120.9 s** (2-minute max hold) | once | agent, at 120 s | ❌ late |
| | fix | yes | agent speaking | 5.0 s | once, woven in ("…marigold…"), story resumed | agent (by design) | ✅ |
| | fix + silent | yes | agent speaking | thinking at 0 s, spoken at 5 s | once; finished its sentence, then said it, story ended | agent | ✅ |
| User talking (19 s monologue) | main | 2nd try | user speaking | 14 s | once, after replying to the user | none | ✅ slow |
| | fix | 3rd try | user speaking | 5 s (0.8 s after the user stopped) | once ("Gotcha. I have a reply…: pelican.") | none | ⚠️ preempts the reply |
| | fix + silent | yes | user speaking | 5.6 s | once | none | ⚠️ same |
| "Is it done yet?" | main | yes | quiet | 0 s | once | none | ✅ |
| | fix | yes | quiet | 0 s | once | none | ✅ |
| | fix + silent | first request **not delegated**; the "is it done" delegation started it | quiet | 0 s | "Done.", without the word | none | ⚠️ (GPT-Live) |
| Two tasks together | main | 3 calls: none, none, then **only the first half** | quiet | 0 s | Alpha once; **Beta never sent** | answer 0.5 s after a mid-sentence pause | ❌ lost task |
| | fix | 2nd try, both sent | quiet ×2 | 0 s, 0 s | each once | none | ✅ |
| Interrupt mid-story | main | first request **not delegated** | quiet | 2.4 s → answer | Tokyo answered; **tangerine task dropped** | none | ❌ lost task |
| | fix | first request **not delegated** | quiet (claimed) | 2.2 s → answer | same | none | ❌ lost task |
| Steer a running session | main | yes ×2 | quiet | 0 s | placeholder only ("it's in progress") | none | ❌ lost result |
| | fix | yes ×2 | quiet | 0 s | placeholder only | none | ❌ lost result |
| Switch session mid-call | main | yes | quiet | 0 s | once, named Alpha | none | ✅ |
| | fix | 2nd try | quiet | 0 s | once | none | ✅ |
| 30 s silence, result pending | main | 2nd try | quiet | 0 s | once | none | ✅ |
| | fix | 2nd try | quiet | 0 s | once | none | ✅ |
| | fix + silent | yes | quiet | 0 s | once | none | ✅ |

Across all runs there were no duplicate announcements, and no announcement went out while the user was speaking. Where they differ, `fix` speaks results within 5 s, and `main` waited 14 s to 2 minutes.

### Bugs

1. **GPT-Live says it started work without delegating (both policies, about 4 in 10 calls).** It acknowledged ("Sure, starting that now", then "It's started") but never sent `session.delegation.created`. This happened in 12 of 34 calls, plus the first request in 3 more (interrupt ×2, "is it done" + silent). It hit requests ending in "Don't wait for it, just tell me when it's started" hardest, and the two-task request every time on `main`. Nothing is sent, so nothing ever comes back.
   - The delegator only caught it when a later request carried the old words: "It hadn't actually started, sorry".
   - Seen in the lab over WebSocket, with the app's instructions read from Swift. Confirm on a phone call log before treating it as app behaviour.
   - Candidate fix: a client-side check after an assistant turn that claims work ("started", "on it", "kicking that off") with no delegation within a few seconds, which then delegates the user's words or tells the voice agent nothing was sent.
2. **A follow-on request after a mid-sentence delegation is lost (both policies).** In "two tasks", GPT-Live delegated at the pause after "reply alpha." The rest ("Also ask the beta scratch session…") was never delegated. Instructions say words after a delegation travel with the next one, but no next one came.
3. **Steering a running shell loses the real result (both policies; app logic).**
   - `moveToBackgroundBeforeSteer` moves `sleep 25` to the background. The run ends at once with "I'll report when it finishes".
   - ReplyWatch resolves on that idle and announces the placeholder.
   - The real answer ("2 files: README.md and notes.txt") arrives in a later run, started by the shell-finished notice, which nothing watches.

   Verified on the session itself, from its messages. The run ended with `idle` at +3 s and the answer landed at +18 s.
4. **The delegator can drop a task folded into a later request (both policies).** In "interrupt", the unsent first request ("run sleep 12 … tangerine") travelled with "what time is it in Tokyo". The delegator sent only the lookup, explicitly "Do not run the sleep", and never said so.
5. **`fix`: the 5 s cap counts time spent under user speech.** A result that lands during a long user turn goes out 0.8 s after the user stops. It replaces the voice agent's reply to what they said: it answered a monologue about the week with only the result. The user wasn't cut off, but their turn went unanswered. Consider starting the cap when the user stops.
6. **Silent context (experiment) is inconclusive.** Four runs, no duplicates or losses. In one, the voice agent finished its sentence before speaking the result rather than mentioning it mid-sentence. In another ("is it done yet") it said only "Done." It needs more runs before it's judged.

Lab issues found and fixed during the runs:

- The lab server cut `/wait` long polls and the event stream at Bun's 10 s idle timeout.
- Audio frames pushed earlier events out of the wire log.
- Digital silence between clips stalled GPT-Live's transcription; room tone fixed it.

Not exercised: the `fix` policy's unclaimed 2 s grace. No result landed while an unrelated delegator request ran.
