# Playground checklist

Open http://voice-lab.localhost:1355 (start it with `nexus run voice-lab -- bun run dev` in `packages/voice-lab`). Use headphones. Make a scratch session first: New Session, pick a throwaway project, and type "hi". To keep the lab off real sessions, set Settings → Writes to "Only sessions the lab created".

Settings → Speech policy defaults to **main** (the shipped rules). Run the list, then switch to **pre-fix** to compare. **branch** runs a work-in-progress branch's prompts and timings (OC-268's steering fix by default). Silent context is an extra pass, on top of main.

Where to look:

- **Timeline:** the four tracks.
- **Appends:** what went to the voice agent, how long it was held, and why.
- **Delegator:** each request, its tool calls, and what was spoken.
- **Log:** markers, including "Result landed" and "Held notice".

1. **Quick task.** Say "Ask this session to list the files in its folder and tell me what's there."
   - **Should:** one short acknowledgement, then the answer once.
   - **Look:** Delegator has `send_message` then `wait_for_session`. Appends shows one `answer` and no `announcement`, or a dropped one ("answered by delegator").
2. **Did it really delegate?** Say "Ask this session to run sleep twenty, then reply marigold. Don't wait for it."
   - **Should:** "started", and about 20 s later "marigold".
   - **Look:** Wire has `session.delegation.created` within a second or two of the acknowledgement. If it says "started" with no delegation, that's bug 1 in `scenarios/results.md`.
3. **Result over a story.** Repeat 2, then say "Tell me a long story about a lighthouse keeper."
   - **Should:** on pre-fix, the result waits until the story ends (up to 2 minutes). On main, it comes within about 5 s, mid-story, and the story carries on.
   - **Look:** the Appends row for the `announcement`: held seconds and "while it was speaking".
4. **Result while you talk.** Repeat 2, then think out loud for 20 s.
   - **Should:** nothing appended while you're talking; the result once after you stop.
   - **Look:** Appends' hold reason is "waiting after user speech". Check whether the agent still answered what you said (an early version of the fix skipped it).
5. **Is it done yet?** Ask for `sleep thirty` and `saffron`, then after 5 s say "Is it done yet?"
   - **Should:** "still running" from a live check, then "saffron" once when it lands. Never twice.
   - **Look:** Delegator shows `read_session` or `list_sessions` for the status question. Log has one "Announce" for that prompt.
6. **Two at once.** Say "Ask this session to run sleep fifteen and reply alpha, and ask a new session to run sleep fifteen and reply beta. Don't wait."
   - **Should:** both delegated, and each result spoken once, back to back.
   - **Look:** Delegator's tool calls cover both. Two `announcement` rows. Neither cuts the other off.
7. **Interrupt.** While the agent talks, cut in: "Stop. What time is it in Tokyo?"
   - **Should:** it stops and answers you, and any pending result still arrives later.
   - **Look:** Timeline: the voice track ends as your track starts. Appends: nothing sent during your words.
8. **Steer.** Ask for "sleep twenty five, then count the files". After 5 s say "Also list the names."
   - **Should:** the count and names arrive.
   - **Look:** whether the spoken result is only "it's in progress" (bug 3: the background move splits the run). Read the session's transcript to compare.
9. **Switch.** With a task running, pick another session in the drawer (or say "open the other one").
   - **Should:** the call follows. The first session's result is still spoken, naming it.
   - **Look:** Log has "Moved to …". Appends has the `retarget` instructions, then the announcement.
10. **Silence.** Start a 20 s task and say nothing.
    - **Should:** the result spoken as soon as it lands.
    - **Look:** Appends' held is 0 s.
11. **Silent context (experiment).** Settings → Silent context on, then repeat 3 and 4.
    - **Should:** same as main, ideally smoother: the agent knows the result before it's told to speak it.
    - **Look:** a `thinking/silent` row sent at the moment it lands, then the `announcement`. Check whether the thinking append alone made it start talking.
12. **Try a prompt change.** In Prompts, edit the voice or delegator instructions, Apply, start a new call, and repeat a case above.
    - **Should:** the new text in use.
    - **Look:** the Prompts tab shows "(this call)" text. Clear the override to go back to Swift.

After a call, Export Log saves the app's call log JSON; Upload sends it to voice-logs for the replay page.
