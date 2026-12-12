# Transcript refresh stability

Rows stay visible when REST reconciliation retains unfinished SSE parts and
promotes pending prompts atomically. Stable diffable IDs alone cannot prevent
flicker if a reducer removes the row between those two representations.

## Projection survives incomplete reads

The server can settle text while a sibling tool remains SSE-only. Replacing the
whole message with that partial REST result used to remove the tool. Reconnects
also cleared its projection before a history read could restore it.

- `HomeFeature.selectedTranscriptResponse` fills the initial transcript.
  Prefetch fills empty cache slots and never overwrites an open session.
- Invalidations, reconnect, execution boundaries, and the watchdog use one
  coordinated refresh with one coalesced follow-up. Session and request IDs
  reject obsolete responses.
- `acceptWindow` and targeted message reads preserve live projected parts absent
  from REST. Missing parts keep their position before the next surviving row,
  or after the end of their own message or predecessor’s message.
- REST remains authoritative for echoed values. Only replaced or missing parts
  replay raced events. Carried parts already contain those events, and replaying
  text deltas would duplicate words. Tool input and progress cannot regress a
  REST-settled tool to a streaming state.
- An execution-end event protects an in-flight read until its terminal
  `.runState` follow-up settles. The follow-up cannot be downgraded by a later
  invalidation. Idle reconciliation then removes unpersisted projections.
- A successful idle wait uses the same coordinated boundary. Failed waits do
  not complete the send, and duplicate idle signals share a terminal read.
- Every externally idle refresh reconciles prompt echoes and releases the
  awaiting flag when no local prompt remains. Echo and cancellation paths do
  the same, so Stop and Working cannot stick after the prompt has gone.

Text and tool parts retain their server keys, including text ordinals for empty
parts. History pagination inserts missing rows around known anchors without
replacing existing content. The identity planner preserves exact IDs, then
member overlap when grouping changes.

## Steering promotion keeps the pending row’s identity

A pending voice prompt once appeared as `msg_lab_delegation_0`, vanished for a
snapshot, then returned as `user-msg_lab_delegation_0`. The trace measured 15 ms
between removal and insertion. Typed sends had the same gap when a per-message
read arrived before the history window.

The inbox handler had retained only typed-send admissions. A missing voice
prompt was removed immediately. The typed echo handler tried to replace a
transcript item that did not exist yet, then removed the pending row. Both views
already shared the same user-message renderer; the gap occurred in reducer state.

Pending user prompts now stay in their existing order until the same reducer
update installs the echo. The identity planner transfers the prompt ID to the
delivered row and reconfigures it. The dim-to-solid animation and Steering-label
fade retain their Reduce Motion behavior.

`pendingPromptPositions` records a set of preceding prompt IDs and a lookup
epoch. It does not depend on the existence of one preceding row: a queued prompt
may be overtaken, cancelled, or preceded by temporary content. The set starts
with transcript and pending user prompt IDs. Steering and Send Now update the
still-queued prompts’ sets; authoritative inbox listings refresh them. An echo
can append when all current transcript prompt IDs belong to its preceding set.
Prompts already passed by newer user messages remain in paged history.

A newest window of assistant replies can also move past a prompt. Pending
positions retain the preceding message IDs to recognize that non-overlapping
window, so a later targeted echo stays in paged history. This comparison uses
message IDs, not part IDs, and excludes transient notices and errors.

`echoedPromptIDs` protects a confirmed per-message echo from an older window.
These are durable history rows, so a newer window that skips them keeps them
before newer messages rather than appending them below a reply.

All presentation inbox reads share one cancellable fetch, including polls,
event-driven reads, and post-send reads. A cancelled read cannot deliver an old
empty inbox. A remote message 404 retires the current observation without a
cancellation tombstone, allowing a later inbox listing to restore it. Explicit
cancellation does create a tombstone and rejects late echoes.

## A message shows once, and steering waits below Working

The server admits every prompt to the session's inbox, an idle send included,
and delivers it when the run reaches its first step. An idle send's bubble was
already in the transcript, so an inbox read in that window (the post-send read,
or one an `inbox.enqueued` event starts) listed the same message as steering:
the bubble and a dim Steering row showed together until the echo arrived. The
inbox handler treated a bubble still awaiting its echo as undelivered and
admitted the listing; the identity planner only hid a pending row its own
promotion had replaced, not one whose bubble came first. Now the inbox never
admits a message the transcript has, and the planner hides any pending row a
transcript row echoes. `/lab/idle-admission` reproduces the window.

Steering messages wait below Working. When the agent takes one, the same row
(one reconfigure, no delete and insert) moves up past Working in the list's
animated update; under Reduce Motion the swap cross-fades. Snapshot marks list
every row with Working (`order`), so the lab asserts pending rows follow it and
delivered rows precede it in every snapshot.

## Native traces distinguish promotion from replacement

DEBUG snapshot marks include prompt ID, pending/delivered phase, entry ID,
stable row ID, inserted IDs, reconfigured IDs, and reloaded IDs. They contain no
prompt text. The native test checks surviving row order and rendered ink as well
as snapshot identity.

| Case | Before: delete / insert / missing snapshots | After: delete / insert / missing snapshots |
| --- | --- | --- |
| Typed, light | 1 / 1 / 1 | 0 / 0 / 0 |
| Typed, dark | 1 / 1 / 1 | 0 / 0 / 0 |
| Voice, light | 1 / 1 / 1 | 0 / 0 / 0 |
| Voice, dark | 1 / 1 / 1 | 0 / 0 / 0 |
| Typed, Reduce Motion | Not run | 0 / 0 / 0 |
| Voice, Reduce Motion | Not run | 0 / 0 / 0 |

Each fixed promotion records one reconfigure with the same row ID. Hosted cells
still use the controller’s idle repaint, and image changes reload the affected
row to avoid a valid accessibility frame with stale pixels.

## Regression coverage

TestStore cases deliver stale reads and their follow-ups. They cover sibling
settlement, reconnect, idle-wait failure, duplicate terminal reads, typed and
voice promotion, Queue → Send Now, cancelled predecessors, temporary rows,
late empty inbox responses, and remote 404 recovery. Targeted echoes are also
tested against stale windows and newer windows that skip the prompt.

The native session lab covers steering promotion, live-tool flicker, image
painting, disclosure persistence, queued actions, keyboard behavior, repeated
sends, rapid delegations, and browsing. Queued-action tests explicitly hold and
release promotion rather than racing a wall-clock deadline. Idle-gap assertions
measure above composer-slot pills so occupied control space is not counted as a
transcript gap. Simulator evidence does not establish that every instance seen
on a phone has the same cause.

After rebasing the review fixes, the full unit suite passed (751 Swift Testing
tests reported; seven opt-in skips across both test frameworks). All 27 selected
native checks passed across the suite and a targeted rerun. The glide test’s
fixture burst was extended to keep the run alive through tap delivery; its
visibility and motion assertions are unchanged. All six promotion traces still
record zero deletions, insertions, or missing snapshots and one reconfigure.
