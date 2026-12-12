# Warm session switching

Measured October 8, 2026 against the native lab, based on `anomaly/main` at
`1871b8e`. The baseline contains only lab instrumentation and fixture/test
changes. No production caching changes are present in it.

## Before and after

Two warm-return rounds across four sessions at a fixed 1,600 ms fixture RTT:
subagent plus shell, context plus queued message, a foreground shell, and a
long transcript with a pending request. A separate four-session test covers
two idle sessions, shell-only work, Catch Up, and Undo.

| Element | Before | After |
| --- | --- | --- |
| Subagent + shell capsule | Missing in first frame; fully ready at 3,960–4,030 ms | Seeded before rendering; first transcript frame at 39–43 ms |
| Shell-only capsule | Missing at first accessibility check; ready by 2,845–2,866 ms | Present in first frame in light and dark |
| Context rim + queued pill | Both absent in first-frame state; both ready at 5,549–5,602 ms | Context and one queued message in first-frame state, at 25–29 ms |
| Pending request | Missing in first frame; ready at 5,502–5,617 ms | Request in first-frame state, at 33–34 ms |
| Move to Background | Absent on both warm returns; a cached initial tool never armed its timer | Present on both returns, confirmed at the first accessibility check |
| Working | In first frame | Still in first frame, at 31 ms |
| Title and project | Present; title frame `(66, 70, width, 44)` | Same title, project, and frame for each session |
| Transcript | First frame at 28–44 ms; capsule arriving later changes its bottom inset | First frame at 25–43 ms with the capsule's bottom inset already included |
| Status orb | View-local simulation was recreated on remount | Bounded visual cache retains the simulation and phase; unit-tested identity reuse |

The millisecond figures are not all the same measurement. Transcript frames
come from the app's shared-clock `session_tap`/`session_first_frame` marks.
`session_chrome_first_frame` records state at the renderer's first-frame
callback. “Ready” times are XCTest observations and are upper bounds, including
accessibility and screenshot overhead; context and queued readiness were
observed together. Immediate existence checks and uncropped screenshots confirm
the rendered result. Capsule pixels are also checked with `inkFraction`.

These runs measure returning to the bottom, including the long transcript.
They do not establish preservation of an arbitrary browsing offset across
visits. Drawer gestures and transcript scrolling were not changed. Orb phase
retention has a model-identity proof, not a frame-by-frame pixel comparison.

## Causes and changes

- `HomeFeature.makeDetail` recreated the presented reducer on every visit,
  seeding only transcript items. The fresh identity is needed to cancel the
  outgoing effects. `rememberSession` and `seedSessionSnapshot` now retain up
  to eight recent sessions' presentation data while keeping that identity fresh.
- `SessionFeature.firstContentFrameRendered` started family, shell, and model
  discovery after the transcript had painted. Family discovery then started
  request/inbox reads. `SwitchSnapshot` now seeds those controls first. Models
  are reused, and family discovery is reused for five seconds unless relevant
  events invalidate it. Shells still re-list for the selected directory on
  every open, reconnect, and family switch.
- `CatchUpPreviewStores.store` independently built an empty detail. It now
  uses the same seed, including current active-session status, as the live card.
- Restored live shells must be removable by the next authoritative list,
  while shell events racing that list must survive. `restoredShellIDs` makes
  that distinction without misclassifying foreground shells as background.
  Offscreen shell exits and queued-input cancellations also update the cache.
- The foreground-work `onChange` could not arm a timer for work already in
  initial state. Activation now calls the same cancellable hint scheduler,
  using the server's original start time.
- `AgentActivityGlyph` had a view-local simulation with a new seed on every
  remount. A 64-entry, server/session-scoped visual cache now retains it.

Home continues owning the SSE subscription. Navigation does not resubscribe it.
REST remains authoritative, failed shell reads retain known work, and the
cache adds no speculative location-scoped reads. Cold-launch transcript
persistence keeps its existing path; the new chrome cache is process-local.

## Verification

- Devbox: 993 unit tests passed before the final cached-hint activation fix.
- Final targeted Xcode 27 run through `mac-sim-lease`: 31 tests passed in
  `SessionSwitchTests`, `BackgroundWorkTests`, and `AgentRevealAndOrbModelTests`.
- Native lab: warm capsule switching passes in light/dark, Catch Up and Undo;
  subagent navigation, pixel checks, and keyboard geometry pass in dark.
- Final native lab: both `testSessionSwitchChromeTiming` and
  `testSessionSwitchRestoresBackgroundWorkInFirstFrame` pass with the hint fix.
- Fixture self-tests: 10 passed. `git diff --check` passed.

Local evidence is under `$TMPDIR/opencode/`: `switch-before-complete`,
`switch-after-light`, `switch-after-dark`, `switch-chrome-before`, and
`switch-chrome-after` contain exported screenshots, measurements and marks.
The final Mac result is `session-switch-final.xcresult` and its adjacent log.
Before/after screenshots are attached to board feature **OC-69**.

## Review follow-up

- Moved the activity-cache environment outside the composer inset and
  background panel so their orbs share the retained simulation.
- Retained partial form answers, question pages, and the selected model.
  Restored forms without saved answers receive their defaults immediately.
- Attention refreshes clear settled cached requests while retaining global
  forms. Leaving a child updates the root's cached family and request state.
- Restoring queued inputs excludes IDs already promoted or in the transcript;
  deleting a child removes it from cached families.
- Mac lease: all 12 `SessionSwitchTests` and
  `BackgroundWorkTests.cachedBlockingWorkArmsItsHintOnActivation()` passed.
  The latter ran separately because the first selector omitted Swift Testing's
  parentheses and matched no test. Each selected test executed once.
- Tests ran before rebasing onto `anomaly/main` at `d9bd803`. The only rebase
  conflict was adjacent to main's removed notification-setup helper; its
  removal is preserved. XcodeGen regeneration and `git diff --check` passed
  after the rebase. The coordinator owns full-suite ship verification.

Review results: `$TMPDIR/opencode/session-switch-review.xcresult` and
`session-switch-review-hint.xcresult`, with adjacent logs.

## Shipped-main gauntlet follow-up

On `1e8a12e`, `testSessionSwitchChromeTiming` failed at the first timed return
to session 9. The baseline screenshot shows the drawer still closing, while
the app's first-frame mark already reports `background=true`, 230 ms after
the tap. `SessionDrawerContainer.apply` hides the session from accessibility
until the drawer closes. XCTest's tap does not wait for its display-link
spring, so the test queried a hidden session.

The test now waits for the session's drawer button to become accessible,
then performs the same immediate chrome checks. It also asserts that both
timed visits to each session have the expected chrome in their first-frame
marks, before the 1,600 ms fixture round trip. No app or fixture changes were
needed; the steering inbox filtering was not the cause.

One baseline run reproduced the failure. One final run of only this test,
using `OpenCodeApprovals` under `mac-sim-lease`, passed all eight timed visits.
Session 9's first-frame marks were at 226 and 190 ms; all eight were between
104 and 226 ms. Xcode timed out collecting simulator diagnostics after the
55-second test passed, then exited successfully with `TEST SUCCEEDED`.

Evidence: `$TMPDIR/opencode/switch-gauntlet-{baseline,fixed}.xcresult`,
adjacent logs and fixture JSON, and the exported `-attachments` directories.
Uncropped before/after screenshots are attached to **OC-69**.
