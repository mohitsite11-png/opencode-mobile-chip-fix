# Motion System (`OpenCode/Core/Motion/`)

Authoritative guide for animation timing, springs, 120 Hz ProMotion display links, unmount lifecycles, and motion verification in OpenCode iOS (`OC-395`). Complemented by [tuning.md](tuning.md) for live parameter tuning and [motion-tooling.md](motion-tooling.md) for `MotionWatch` and `lab-compare.sh`.

---

## 1. Motion Roles (`OpenCode/Core/Motion/`)

Pick a moment's motion by what it is, never by a number. Every animation uses one of fourteen
roles on `Motion` (a `MotionRole`):

- **`press`**: a finger down on a custom card, row or chip; it lets go on `microIn`. System glass
  buttons keep their own press.
- **`microIn`** and **`microOut`**: a glyph, badge, pill or chip arriving and leaving.
- **`swap`**: text, a number, an icon or a state changing in place. The old one leaves on the
  frame the new one arrives.
- **`layout`** and **`collapse`**: a resize, reflow, row insert or disclosure, opening and closing.
- **`panelOpen`** and **`panelClose`**: glass growing from its control and folding back.
- **`surface`**: a full-screen change, such as a push, the media viewer or a mode change.
- **`release`**: a dragged surface let go, critically damped and carrying the finger's velocity.
- **`flight`**: an object travelling to a new home, its width leading its height.
- **`keyboard`**: the fallback for motion riding the keyboard when UIKit's own curve isn't there.
- **`dim`**: backdrops and full-bleed dims.
- **`reduced`**: what every role becomes under Reduce Motion.

Each role has an exit phase that's quicker and quieter than its entrance (`microIn` leaves on
`microOut`, `panelOpen` folds on `panelClose`, `layout` closes on `collapse`, `swap` fades out
faster than it fades in), and only something the person summoned arriving may bounce.

The same role drives every stack, with the same numbers:

- **SwiftUI:** `Motion.panelOpen.animation(reduceMotion:)`, `.animation(.exit, reduceMotion:)`,
  `.animation(initialVelocity:reduceMotion:)` to continue a gesture, and
  `.staggered(index:reduceMotion:)` for a group (one step apart, within a cap).
- **UIKit:** `Motion.layout.animate(reduceMotion:velocity:) { … }`, and
  `propertyAnimator(reduceMotion:initialVelocity:)` or `timingParameters(…)` for transitions a
  finger can catch.
- **Core Animation:** `Motion.microIn.caAnimation(keyPath:from:to:reduceMotion:)` builds a
  `CASpringAnimation(perceptualDuration:bounce:)` or an eased `CABasicAnimation` with an explicit
  timing function; `caFade` for opacity.
- **`SpringSolver`:** `SpringSolver(.release, value:velocity:target:)` and
  `retarget(to:role:preservingVelocity:)` for 120 Hz drivers.

Velocities handed to SwiftUI, UIKit and Core Animation springs are relative to the distance left
(`MotionRelease.relativeVelocity`); `SpringSolver` takes points per second.

**Reduce Motion** has one translation: with `reduceMotion` true, every role returns `Motion.reduced`
(a short ease-in-out) with no delay or velocity. What would move, scale, rotate or blur is the
caller's to drop, through `MotionReduce` (`offset`, `scale`, `blur`, `rotation`, and
`MotionReduce.isEnabled` for UIKit, which also honours the lab's `-lab-reduce-motion`). Direct
manipulation still follows the finger.

The shared pieces built on the roles:

- **Press:** `.openCodePressStyle()` (or `.motionPressEffect(_:)`) in SwiftUI and
  `MotionPress.apply(isPressed:to:reduceMotion:)` in UIKit.
- **Presence and transitions** (`PresenceGate.swift`): `MotionPresence` / `.motionPresence(isOpen:role:)`
  keeps a leaving view mounted until Core Animation reports it removed;
  `.motionMicroTransition()`, `.motionSwapTransition()`, `.motionRollTransition(_:)` and
  `MotionSwap` for things that come and go or change in place; `UIKitPresenceGate` for UIKit
  shows and hides that a later one can catch.
- **Release** (`MotionRelease.swift`): `MotionRelease.shouldCommit` (a flick commits from
  anywhere, a flick back never does, otherwise halfway), `MotionRubberBand` (with an exact
  inverse for a catch mid-return, and its slope for the release velocity) and
  `MotionFlightGeometry`.
- **Ambient clock** (`AmbientClock.swift`): one breath and one sweep for everything that loops.
  `AmbientTimelineView` draws from it at 60 Hz (30 Hz for large, slow background fields), paused
  off screen and settled under Reduce Motion; `RenderServerLoop.breath` and `.sweep` put the same
  loops on the render server, in phase.

The values live in `MotionConstants.swift` as tunables, one per line so `bun scripts/tune.ts
bake` can rewrite them, and the Tuning Panel lists them in its Motion group (Springs, Fades,
Geometry, Ambient) on every screen. Developer › Playgrounds › Motion shows one live example of
each role. Read the values there; a table copied into this doc is a second source of truth that
`bake` can't update. A few deprecated aliases (`Motion.legacyPanelOpen`, `fadeStandard`,
`fadeFast`, `reducedFade`, `reducedFadeAnimation`) keep today's numbers for screens that haven't
moved to the roles yet.

---

## 2. The 7 Golden Rules

1. **No literal timings or curves at call sites.**
   Use a role: `Motion.<role>.animation(reduceMotion: reduceMotion)` (or its UIKit, Core Animation or `SpringSolver` form, §1). Only the signature moments (Send, photo flight, call connect and hang-up, Catch Up's finish, the agent reply reveal, Welcome and onboarding) declare their own `TunableSpring`s, in their feature's `*Tunables` enum; everything else tunes the role.
2. **One analytical velocity-preserving spring solver (`SpringSolver`).**
   Custom 1D/2D drivers (`PhotoFlights`, `DrawerSpring`, transcript followers) step through `SpringSolver` (`OpenCode/Core/Motion/SpringSolver.swift`), parameterized by `(duration, bounce)` or `(omega, zeta)`. Never use fixed-step Euler loops or restart a curve with $v_0 = 0$ on mid-flight reversal (`retarget(to:preservingVelocity:)`).
3. **120 Hz `targetTimestamp` display links (`MotionDisplayLink`).**
   `OpenCode/Info.plist` sets `CADisableMinimumFrameDurationOnPhone = true`, and every high-impact production display link requests `CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)` (`DisplayLinkTarget.link` in `TranscriptListViewController.swift` stays at `main`'s rate until the transcript follower is rewritten on `SpringSolver`; §4). Advance custom frame loops via `MotionDisplayLink` (`OpenCode/Core/Motion/MotionDisplayLink.swift`) or `AnimationTimeScale.shared.sample(timestamp:targetTimestamp:previousTargetTimestamp:maxFrames:)`—never raw `CACurrentMediaTime()` or `Date()` inside a frame step.
4. **Generation-guarded unmount (`PresenceGate`), never `Task.sleep`.**
   Keep exiting surfaces mounted until their outro animation settles via `withAnimation(..., completionCriteria: .removed)` guarded by `PresenceGate` (`OpenCode/Core/Motion/PresenceGate.swift`). Core Animation owns `.removed` completion, so it scales with `AnimationTimeScale` (`window.layer.speed`) and survives rapid mid-flight reversals.
5. **Two-phase stall-free launch + equatable content host (`ComposerMorph`).**
   When opening a heavy sheet or dismissing a keyboard, arm the surface at its source rect for one turn while layout/responder work commits (`armThenOpen`), then launch the spring on the next turn; wrap interior content in an equatable host (`MorphContentHost`) so 120 Hz frames only redraw the container shell.
6. **Gated blur-fade content reveal (`.motionBlurReveal`, `0.02...0.98`).**
   Gate `.blur(radius:)` to `0.02 < progress < 0.98` (`MotionBlurReveal` in `PresenceGate.swift` and `MorphReveal` in `ComposerMorph.swift`) so resting views (`0` or `1`) and Reduce Motion pay zero offscreen GPU pass cost.
7. **Render-server animations for ambient loops.**
   Continuous ambient motion belongs on the Core Animation render server or Metal (`DotScopeView`), never an unbounded `TimelineView(.animation)` waking the main actor at 120 Hz while idle. A repeating `CAAnimation` loop (the drawer's Working ring, Server Flow's placeholder sweep) runs through `RenderServerLoop` (`OpenCode/Core/Motion/RenderServerLoop.swift`): a reused cell's `prepareForReuse` strips its layers' animations, so every `isEnabled` set (changed or not) puts a missing loop back; a suspension can drop a loop or leave it on the layer but still, so the loop also puts a fresh, phase-locked copy on whenever its view enters a window and whenever its scene comes back to the foreground or becomes active, instead of trusting `layer.animation(forKey:)`. Never hand-roll `repeatCount = .infinity` with a "skip if already attached" guard. Active canvas `TimelineView`s (`AgentActivityGlyph`, `ShellGlyph`, `ActivityRing`) cap their `minimumInterval` at `1/60 s` (60 Hz by Kit's choice, Oct 17, so they look better than 30 Hz), pause when `scenePhase != .active` or under Reduce Motion, and render an explicit settled pose under Reduce Motion.

---

## 2.1 Frame-rate decisions

Per Apple's ProMotion guidance ([Optimizing iPhone and iPad apps to support ProMotion displays](https://developer.apple.com/documentation/quartzcore/optimizing-iphone-and-ipad-apps-to-support-promotion-displays)):

| Loop / Surface | Requested Rate | Why |
| --- | --- | --- |
| High-impact interactive springs & flights (`SessionDrawerContainer`, `BackSwipe`, `CatchUpStack`, `PhotoFlights`, `DrawerKeyboardHold`, `MotionDisplayLink`) | `CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)` | Apple's recommended high-impact animation range on ProMotion displays (fast spatial translations and gesture releases). |
| Lab & diagnostics traces (`TranscriptMotionTrace`, `PerfFrameSampler`, `PerfTimeline`, `MediaTransitionTrace`, `GlassMorphTrace`) | `CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)` | Observes both 60 Hz and 120 Hz cadences without forcing minimum 80 Hz when only 60 Hz content is moving. |
| Transcript follower (`DisplayLinkTarget.link` in `TranscriptListViewController.swift`) | `main`'s default rate (no `> 60 Hz` request) | `BottomSpring.step` uses a discrete per-callback acceleration cap, so a higher callback rate would change its trajectory; it opts in only when rewritten on the continuous `SpringSolver` (§4). |
| Ambient glyphs (`ActivityRing`, `AgentActivityGlyph`, `ShellGlyph`) | `TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: ...))` | 60 Hz by Kit's choice (Oct 17): looks better than 30 Hz even though Apple's table would allow lower for small/ambient indicators; avoids doubling to 120 Hz under `CADisableMinimumFrameDurationOnPhone`. |

---

## 3. Verification & Auditing

- **Static lint (`scripts/motion-check.ts` & `scripts/motion_static_check.py`):**
  Run `bun scripts/motion-check.ts --changed --strict` (or `--report` for the full surface table,
  `--json` for machine output, `--self-test` for every rule's fixtures) to scan `OpenCode/**` and
  `OpenCodeShare/**` for motion that names a curve, a spring, a literal or a timer instead of a role:
  `bare-system-curve` (`.smooth`, `.snappy`, `.bouncy`, `.default`, `.interactiveSpring`, bare
  `.easeIn`/`.easeOut`/`.easeInOut`, `withAnimation {`), `raw-spring` (`.spring(`, `Spring(`,
  `.interpolatingSpring(`, the UIKit and Core Animation spring constructors, `SpringSolver(duration:|omega:)`),
  `rogue-tunable-spring` (a `TunableSpring` outside `MotionConstants.swift` and the six signature moments),
  `literal-timing`, `sleep-visual-timer`, `retyped-reduce-motion`, `linear-on-spatial` and `ad-hoc-press`.
  `OpenCode/Core/Motion/**` is exempt, because that is where the roles live. The fix is always the same
  shape: name a role (`Motion.microIn`, `Motion.layout`, `Motion.panelOpen`), and pass `reduceMotion:` into it
  rather than choosing `nil` or a fade yourself. A real exception sits on the offending line or within two
  lines of it, with a reason: `// motion-allow: <rule> -- <reason>`. `scripts/correct-check.py` ratchets the
  same rules per folder (`motion-violation` in `scripts/ratchets.d/OpenCode-<Area>.txt`): a new violation in
  an area fails preflight, and an area that migrates lowers its own ceiling. The preflight also enforces
  `unpaused-timeline`, `hosted-cell-scene-phase`, `unmarked-row-resize`, and `blur-over-uikit-host`.
- **120 Hz ProMotion vs. Simulator:**
  Headless iOS simulators cap `UIScreen.maximumFramesPerSecond` at `60 Hz` (`16.67 ms` period). Verify `preferredFrameRateRange = 80...120 (120)` on high-impact links, `8.33 ms` `AnimationTimeScale` stepping, and the transcript follower's `<= 60 Hz` range (`DisplayLinkTarget.link`) in `PerfFrameWindowTests`, and always judge 120 Hz smoothness and glass blur legibility on a ProMotion iPhone.
- **Visual proof (`scripts/lab-compare.sh`):**
  Record synced dark before/after comparisons with `markSyncPoint()` and upload to the board before handing back visible motion changes.

---

## 4. Known deviations

The rules above are the standard; these are the places still short of it (checked on `main`,
Nov 6). Each is a self-contained follow-up; don't add another copy in the meantime.

- **`TitleLoadingLook` defaults to `ShippedTitleBreathing`** (`Session/TitleBreathing.swift`),
  not the render-server `TitleBreathing` loop: that version changes the breathing curve and can
  restart near a trough when retargeted before it settles.
- **The transcript follower still runs at `main`'s display-link rate.**
  `BottomSpring.step` caps acceleration per callback, so a higher rate would change its
  trajectory; it opts into 120 Hz only when it is rewritten as a continuous `SpringSolver`
  (threading `link.targetTimestamp` into `RowGrowth`, `JumpGlide` and `SendFlight`).

