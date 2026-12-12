# Transcript touch audit

## Finding

**November 5 recurrence:** the indefinite phone freeze remains unexplained.
The two available crash submissions for builds 711 and 712 both terminate with
`CODESIGNING 2 Invalid Page`; neither establishes a scrolling hang. Searches of
recent team-channel reports and shared local exports found no captured
`transcript_touch_blocked` record for this incident.

A separate Plus-menu lifetime bug now reproduces in its real UIKit coordinator:
closing with a zero-width anchor leaves the full-screen window touch-enabled;
closing or handing off to Photos after detachment skips cleanup too. The source
scene and geometry guards used to run before touch release and handoff retirement.
The fix releases touches first and retires detached or closed, unlayoutable hosts,
logging `transcript_touch_recovered owner=plus_menu` with a fixed reason. This is
immediate owner-specific cleanup, not a timed reset of unknown blockers. The tests
drive these boundary states directly; they do not establish that the phone incident
entered them or that SwiftUI would never later dismantle the bridge.

`PlusMenuTouchLifetimeTests` failed before the fix (two test methods, including
both close variants). Afterward, 25 targeted tests passed across that suite,
`MarkLoadingTests`, and `TranscriptTouchSafetyTests`; simulator and unsigned device
Debug builds passed. An initial test compile failed because it tried to assign a
private keyboard setter; the fixture now requires a keyboard-free starting state
without mutating global keyboard state.

Reproduction command (before and after):

```sh
MAC_SIM_RUNTIME=27 ~/bin/mac-sim-lease -- xcodebuild test -quiet \
  -project OpenCode.xcodeproj -scheme OpenCode -testPlan Unit \
  -only-testing:OpenCodeTests/PlusMenuTouchLifetimeTests \
  -parallel-testing-enabled NO
```

Before: `Expectation failed: overlay.isHidden || !overlay.isUserInteractionEnabled`
and `Expectation failed: overlay.isHidden`. After: zero failures, including
assertions that the closed window no longer hit-tests, a still-open menu keeps
touches through a transient zero-width layout, and reopening works.

### November 5 safety net (`TouchRecovery`)

Every build now runs a last-resort net (`OpenCode/Core/TouchRecovery.swift`).
Each owner of something that can sit over or disable the transcript keeps one
watch that inspects only what it controls; a fault held for more than one second
of animation time (`AnimationTimeScale`, so lab slow motion stretches it, but
never past four real seconds) is released by that owner and logged as
`transcript_touch_recovered owner=… reason=… holder=<type> held=<real s> streak=<n> trigger=grace|dead_drag`,
with no text. A fault can carry a hard real-time deadline instead
(`Fault.Grace.wall`), timed from its holder's own start when it knows one
(`Fault.startedAt`). A fault that comes straight back is released again only
after a per-owner back-off (2 s, doubling to a minute; five quiet minutes forgive
it), measured in real time, and logs once per streak. The drawer and Catch Up release touches without
giving the keyboard back, and a recovered SwiftUI sheet clears its own binding,
so it opens again.

| Owner | Faults it releases | Never releases |
| --- | --- | --- |
| `transcript` | list interaction, scroll or pan off on the settled top page; a loading hand-off still unfinished `handoffDeadline` (longest hold + fade + 1 s, 2.5 s) real seconds after it began (`TranscriptMarkHandoff.startedAt`), cancelled; a disabled view between the list and its settled page; a recognizer on the list or a view between it and its page left in began/changed with no touches (`stranded`, toggled off and on) | a hand-off inside its deadline; the page and anything above it (drawer, Catch Up); hover and trackpad-scroll recognizers |
| `drawer` | page touches suspended, the dimming view taking touches, or a card still marked moving, at the closed pose; a card at rest, with no spring or morph, drawn ajar while shut or drawn shut while open (released shut, telling Home); the drawer's pan left in began/changed with no touches (`stranded`, toggled off and on: scroll views wait for it to fail) | an open, dragged or moving drawer |
| `catch_up` | a mode transition, disabled card or shown chrome left behind after Catch Up closed | an open Catch Up |
| `call_orb` | a touch area left on the orb window after the call ended or its anchor detached | a live call's orb or sheet |
| `sheet` | a presentation nobody can see (no window or zero opacity) | media (own watch), alerts, interactive dismissals, nested sheets |
| `zoom` | a leaving viewer still presented after its backdrop faded out | a visible viewer or flight |
| `browser` | a pop whose page already left (off the edge or faded) but never landed; the card's back pan left in began/changed with no touches (`stranded`, toggled off and on: scroll views wait for it to fail) | a page at rest or still on screen |
| `keyboard_composer` | the keyboard-hosted composer host when closed, folding, detached, or left on an old keyboard window | the open sheet on the current keys |
| `plus_menu` | the Plus menu window when closed, handed off, detached, migrated or invisible | an open menu |

Grace resets when the fault clears, changes reason or holder, or the scene
activates or deactivates. Sampling is a 250 ms main-run-loop timer
(`TouchRecoveryClient`, inert in tests, which call `sample(now:wall:)` and
`expedite` directly) that runs only in armed windows (November 7): anything
that arms it keeps it sampling for `TouchRecoverySampler.window` (`wallGrace`
+ 1 s, 5 s) of real time, and it stops once that has passed with no watch
holding a fault or backing off, so a screen at rest wakes the main thread 0
times a second instead of 4. It's armed by every touch (a passive
`TouchRecoveryArmRecognizer` on each window, in every build, when a finger
comes down; it fails at once, so it never sits in a gesture's arbitration), a
new watch, a window appearing or
hiding (Plus menu, call orb, keyboard), the keyboard showing or hiding, the
scene activating, and a transcript appearing, disappearing or changing
session (`TouchProbe.transcriptPageChanged`). A touch on an idle sampler
samples at once, before the dead-drag clock starts, so a fault stranded while
nothing sampled still counts as standing before the finger and a dead drag
expedites it. A fault born outside any window (a sheet presented by a server
event, a hand-off that starts long after its switch) is released one grace
after the next touch, or at once by a dead drag; a hand-off's hard deadline
still runs from its own start. `TouchRecoveryTests` drives the sampler's
clock and timer by hand to pin the quiet-window stop.

### November 6 dead drags (p282)

`TranscriptTouchSafety+DeadDrag.swift` follows every touch that begins in the
settled top transcript's viewport (Touch Probe's window recognizer stays
possible for it and forwards moves and the end). A **dead drag** is one finger,
at least 40 pt vertical and more than 1.5× its horizontal travel, not cancelled,
where the list's pan never began, its offset moved under 1 pt (the list always
bounces, so a working pan moves it), and no other recognizer on the touch
recognized. A reply selection, a text selection in the hit chain, or a visible
control hit outside the list exempts it. It logs
`transcript_touch_dead_drag part=N id=… kind=handoff|disabled|covered|recognizer holder=<type> pan=on|off travel=… recognizers=[Type:furthest state] hit=<chain> list=<chain>`
(burst of three, then one every five seconds), then `expedite`s every watch: a
fault already standing when the finger came down is released at once, outside
its back-off, except one inside a hard deadline. A UIKit leaf that caught two
dead drags in a row is told to stop taking touches only if it is in the list's
window, outside the list's ancestry, not a control, scroll view, window,
controller root or SwiftUI view, and draws nothing (drawn opacity ≤ 0.01, or a
plain `CALayer` with no contents, sublayers, background, border or shadow: shape,
gradient, Metal and player layers draw without contents); it logs
`transcript_touch_recovered owner=transcript reason=invisible … trigger=dead_drag`.
A released catcher takes touches again when any transcript appears, disappears or
changes session, or its own transcript is gone or shows another session
(`transcript_touch_catchers_restored reason=… count=…`).
SwiftUI catchers and other windows' views are only logged. The stranded check
skips drag and drop: nothing while the list has an active drag or drop, and no
recognizer whose type names `Drag` or `Drop` (their autoscroll tracks a session,
not touches).
This replaces the Debug-only `transcript_interaction_invariant` assertion: a
Debug build on a phone now recovers and logs rather than crashing. Unknown
overlays and gesture winners are still never reset because scrolling didn't
move, and a phone export is still needed to tie the incident to an owner.

Verified with 42 passing tests across `TouchRecoveryTests`,
`PlusMenuTouchLifetimeTests` (now covering the keyboard band moving to a new
keyboard window, its watchdog, and a real scene disconnect through an injected
notification center), `TranscriptTouchSafetyTests` and `MarkLoadingTests`.
These are fault injections in real test windows, not a reproduction of the
phone incident.

### November 13 stuck scrolling after a subagent (p547)

Not reproduced in the lab (`BackSwipeTests` `testParentScrolls…`: back button,
edge swipe, a turn arriving, a finished and a working subagent, the Plus menu
open). Two gaps closed: the card's back pan and the drawer's pan, which every
scroll view on the card waits on, had no watch for being stranded (the
transcript's check stops at its page), so the page stack and drawer now each
watch theirs. And a touch on a shown list that `isTopPage` rejects was never
followed, so a stale guard hid every fault from the net; it's now followed to
log only, `kind=not_top reason=list_hidden|scene_background|scene_N|screen_covered|view_hidden|presented|unsettled|not_top_page`.
Every dead drag now carries `container=[…]` (the drawer's flags, its pan, and
the page stack's depth, pop state and back pan), and `transcript_touch_blocked`,
`transcript_touch_dead_drag` and `transcript_touch_recovered` go to the
Diagnostics journal too: the unified log keeps only minutes.

A second audit's three suspects, each tested on main first (`P547TouchWedgeTests`,
the multi-finger `BackSwipeTests`). A second finger wedging the back or drawer
pan didn't hold up: UIKit takes `.failed` from `.changed`, and the second-finger
and push-mid-drag repros scroll on main. Two blind spots did: the stranded
watch skipped recognizers on the settled page's own view (it now includes it;
`disabledHosts` still stops below it, as containers disable pages on purpose),
and a recognizer already mid-gesture at touch-down hid every dead drag (it
counted as taking it). Those are now marked `:stale`, don't hide the drag, and
name it `kind=stale holder=<type>`.

Nov 16, Kit: it also breaks after opening the background work panel. The panel
routes scroll the parent on main and on this branch (`BackSwipeTests`
`testParentScrolls…Panel…`: closed by an outside tap, by a drag down, reopened
mid-close, a drag behind it then the first drag 150 ms after closing, a row
tapped mid-morph then an edge swipe back). An invisible overlay taking the drag
would log `transcript_touch_blocked hit=…`; touches reaching a pinned list log
`transcript_touch_dead_drag kind=disabled|recognizer`. Both are error-level
AppLog lines, so Report a Problem's `app-log.txt` (the last 10 minutes) carries
them on TestFlight and Debug builds.

Found: after a fling in an overflowing panel, a close left the panel's leaving
copy on screen with its drag gesture live, so every drag over its old glass
went to the closed panel (`drag_changed stage=closed`), never the transcript.
A wrapper that stays mounted now gates the panel's whole subtree on
`stage == .panel && isPresented`, so no close path (tap outside, drag down,
opening a subagent) leaves it taking touches.
`testParentScrollsUnderAnOverflowingPanelAfterEveryCloseFollowingAFling`
failed on the original code (subagent then Back) and passes with the gate.

### November 6 composer catchers (p282)

A hosting view takes every touch in its bounds, even where its SwiftUI content
takes none (`PlusMenuTouchLifetimeTests` reproduced it). The photo sheet drawn
over the keys fills the keyboard's window, the whole screen, so its host now
takes touches only while the sheet is open (`KeyboardBandBridge.takesTouchesOverKeys`),
not while it folds away; its watchdog releases a folding host that still takes
them. The composer's 4,000 pt dismiss area mounts for autocomplete only while
its rows are drawn, never while a request panel or a call's rows hold the glass
(`ComposerDismissTarget`). `ComposerMorph.open()` and `close()` clear a pending
fold, so the morph is never left open but not `isOpening`.

### November 4 loading fix

The loading-mark hand-off disabled the collection view until Core Animation's
completion or an explicit cancellation. Session changes and disappearance canceled
it; scene background/foreground did not. A regression test reproduced disabled
interaction, hidden accessibility, an unfinished hand-off and a retained picture
after those lifecycle notifications. This establishes a cleanup gap, **not the
cause of the indefinite phone freeze**.

The fix cancels at both scene boundaries and gives the hand-off a continuous-clock
deadline (maximum supported hold + fade, scaled to wall time, plus 100 ms).
Cancellation retires its deadline before another
hand-off can own interaction.

## Ranked candidates

| Rank | Path | Evidence and remaining uncertainty |
| --- | --- | --- |
| 1 | `TranscriptMarkHandoff`, scene lifecycle in `TranscriptListViewController+DataSource` | Only transcript-wide interaction-disable assignment in the transcript subsystem. Lifecycle regression reproduced. Switching sessions already canceled it, matching the reported recovery. No phone trace yet establishes a missing animation completion. |
| 2 | Plus menu, `PlusMenuGlassSurface` | November 5: coordinator tests reproduced touch-enabled windows after close with missing geometry or scene, and after detached photo handoff. Cleanup now precedes these guards. The keyboard-hosted variant can live in a different scene and still needs phone evidence. |
| 3 | Drawer / Catch Up, `SessionDrawerContainer` and `+CatchUp` | These disable ancestor interaction intentionally. Normal, canceled and Reduce Motion settling restore it. Catch Up restores interaction at mode-transition completion. No unmatched disable found in the audited paths. A stalled transition is still possible; detailed Touch Probe identifies its recognizers. |
| 4 | Media dismiss, `MediaPresentation` | Dismiss gestures belong to the presented viewer, not the transcript. Photos dismissal waits for animation completion and two display frames before removing the controller. A delayed dismissal could look like an invisible cover; no permanent failure reproduced. |
| 5 | Floating call / orb, `FloatingCallWindow` and `FloatingCall` | The window takes `.none`, the drawn frame, or everywhere for the full sheet. Zero opacity, landing and terminal phases take no touches; disappearance clears the touch area. No stranded full-window hit region reproduced. |
| 6 | New divider, request dock, horizontal/back gestures | Divider holding retains/animates a row, without disabling the list. Departing request content stops hit testing when the live request disappears; its retained copy clears after 500 ms. Horizontal/back recognizers reject vertical intent and reset per touch. No persistent transcript-wide blocker found. |

The audit searched UIKit interaction/scroll assignments and SwiftUI `disabled` /
`allowsHitTesting` sites, then followed the owners above through cancellation and
teardown. Absence of a reproduced failure is not evidence that a path is impossible.

## Phone diagnostics

`TranscriptTouchSafety` shares Touch Probe's passive window recognizers. In Debug
and TestFlight, without opting into recording, a touch inside the settled top
transcript's viewport that hits elsewhere or finds a disabled list/ancestor/pan
logs `transcript_touch_blocked`. It
records both hit and list ancestor chains: types, frames, alpha, presentation
opacity, hidden/interaction flags, scroll and pan enablement. It reads no message
text or accessibility labels. Reports are bounded to a burst of three, then one
every five seconds, gating accessibility inspection before it runs and stopping
child enumeration when the traversal budget is exhausted. Recoveries by the
safety net above log `transcript_touch_recovered`, also in the export.

Coverage has deliberate limits: visible controls, covered/background pages,
presented modals, open/moving drawers and Catch Up are excluded. Cross-window
matching requires the same scene; a remote keyboard's separate scene is not
covered. A gesture that wins after the transcript received the initial hit needs
the optional detailed Touch Probe, not the blocker watch alone.

After a freeze, export **Settings → Developer → Troubleshooting → Share → Text**
before force-quitting. JSON works too. This includes recent interaction logs even
when recording was off; problem-report bundles include them in `app-log.txt`.
For gesture disputes, enable **Record Diagnostics** and **Touch Probe** before
reproducing, then share the same export. See [motion-tooling.md](motion-tooling.md#7-touch-probe-opencodediagnosticstouchprobeswift).

## Verification (2026-11-04)

- Before the fix: the lifecycle regression failed all four restoration assertions.
  The baseline also hit an unrelated `OnePickerTests` redraw-count failure.
- Final targeted build/run: **24 passed**, across `MarkLoadingTests`,
  `TranscriptTouchSafetyTests` and `TouchProbeTests` (job `1793817597-48747`).
  Paused-animation deadline coverage is fault injection in real test windows, not
  a reproduction of the phone incident. It was not run against the original code.
- Requested smoke ran once (job `1793816407-85616`): the runner reported 3,809
  tests passed with 24 known issues and exited zero, but the result bundle flagged
  four unassociated `ContinuousClock` errors. The new UIKit timer had used the
  dependency library's unimplemented test default. It now accepts an explicit
  clock, defaulting to `ContinuousClock()` like other UI helpers; the final targeted
  run above passed after that correction. Smoke was not repeated, so this is not
  a clean full-suite result for the final tree. The baseline OnePicker failure did
  not recur in smoke.
- `scripts/correct-check.py` and `git diff --check` passed.

### Review fixes

- The deadline now budgets the maximum supported hold and fade at the active
  animation time scale, plus 100 ms of wall-clock margin. An active hand-off
  is excluded from the Debug invariant; completed hand-offs still permit detection
  of a stranded interaction flag.
- The throttle checks capacity before accessibility inspection, preserving tokens
  for exempt controls. Exhausting the traversal budget stops child enumeration.
- Targeted build/run after these fixes: **26 passed**, zero failures (job
  `1793818540-25642`). Coverage includes all four supported animation scales,
  invariant grace-period reset, and skipped inspection until the bucket refills.
  Correctness and whitespace checks passed.
