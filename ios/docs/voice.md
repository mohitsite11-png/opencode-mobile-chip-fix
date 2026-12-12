# Voice calls

The call's UI and behaviour in the app. The engines (GPT-Live with the delegator,
Realtime, Grok Voice), transport, and when results are spoken are in
[voice-gpt-live.md](voice-gpt-live.md); long Realtime calls in
[voice-resume.md](voice-resume.md); network rules in
[network-resilience.md](network-resilience.md#voice).

## Engines and Settings

`VoiceRoute.resolve` owns call precedence, shared by startup, Settings, session and
Home availability, and connection warmup. Its inputs are the selected engine, whether
a server brokers the call (Server Voice) with its provider and support, and presence
of each phone key. Server Voice counts as enabled only while Voice Provider resolves
to a server, not This iPhone, and its support is that server's
(`VoiceBroker`, [Voice Provider](#voice-provider-server-voice-and-gemini-live-oc-440)):

1. Grok always uses the phone’s xAI key, even while a server brokers other calls.
2. Gemini Live on the broker wins for either OpenAI engine; confirmed unsupported
   Gemini is unavailable. A stored Gemini choice has no effect while This iPhone
   takes calls.
3. An OpenAI broker owns the remaining OpenAI calls while support is
   supported, unknown or checking. Startup probes undetermined support once and still
   tries the broker if the probe cannot determine support.
4. A broker confirmed unsupported falls back to the phone’s OpenAI key only
   while Voice Provider chooses automatically (`fallsBackToPhoneKey`); a provider the
   person picked is unavailable instead, never silently swapped. A missing required
   phone key makes the route unavailable.

The call saves its resolved route for instruction updates and delegation, including a
change after probing or a confirmed unsupported-route response. Settings changes during
a call affect the next call. Gemini has its own prompt identity and `gemini-live` call-log
label, with no stand-in OpenAI engine. Only phone-key GPT-Live warms the direct connection:
the screen in front (not covered, not a Catch Up card) warms it for a minute
(`LiveSocketWarmer.window`, every `rewarmEvery`, 10 s) after it comes up and again after
each proximity cover, and every call start warms it alongside the call's own setup.
Outside those windows nothing is sent, so an idle session lets the cellular radio sleep.
WebRTC warm-ups within `rtcWarmGap` (5 s) of the last are skipped.
`VoiceRouteTests` covers all 192 input combinations and startup cancellation.

The App Store build (`APP_STORE`, docs/releasing.md#app-store-build) has no phone keys:
`VoiceRoute.resolve` returns a server route or `.unavailable`, Grok runs as GPT-Live, a This
iPhone pick chooses automatically, and the key shared keys read items nothing writes. Before
a provider first hears a call it asks once (`VoiceAIConsent`, `VoiceAIConsentSheet` over the
session: Continue starts the call, Not Now or a swipe ends it with `.cancel`).
`AppStoreBuildTests` covers it.

- Settings › Voice (`VoiceSettingsView`, `VoiceSettingsFeature`) orders sections below the
  dot-scope preview and **Voice** toggle as: for GPT-Live and Realtime, the **Voice
  Provider** row ([below](#voice-provider-server-voice-and-gemini-live-oc-440)), then
  **Model** (`VoiceEngine`: **GPT-Live** by default via `LiveCallCoordinator`,
  **Realtime**, or **Grok Voice** via `VoiceCallCoordinator`, grouped by
  `VoiceProvider`); for Grok, **Model** and its **xAI Key** row (showing `Verified`,
  `Saved`, or `Missing` and expanding inline to edit). Then **Voice**
  (`CallVoicePicker`), **Raise to Talk**, **Call Sounds** and **Call History**. The
  phone's OpenAI key lives on Voice Provider's **Your OpenAI Account** page.
- Each engine's provider has its own key in the keychain: OpenAI for GPT-Live and
  Realtime, xAI for Grok Voice (`VoiceEngine.provider`). The key row, the preflight,
  and whether the call button shows follow the selected engine.
- Each voice row in **Settings › Voice › Voice** has a trailing preview play/stop button
  (`VoicePreviewClient`, `VoicePreviewCache`) that speaks a fixed sample
  (`“Hey, I’m ready whenever you are.”`) using the selected provider's saved TTS key
  (OpenAI `POST https://api.openai.com/v1/audio/speech` with `gpt-4o-mini-tts`; xAI
  `POST https://api.x.ai/v1/tts` with `voice_id` and `language: "en"`), routed through
  `NetworkRetry` and cached on disk under `Caches/voice-previews/<provider>-<voice>-v1.mp3`.
  Previews play one at a time, stop on page exit or when another starts, are disabled with
  an inline hint when no key is saved, show `Couldn’t play preview` on error, and stay
  haptically quiet.
- A one-time migration (`voiceEngineMigratedToGPTLive`) moves saved **Realtime** choices
  to **GPT-Live**, and moves **Grok Voice** to **GPT-Live** only when the saved OpenAI key
  is already verified for **GPT-Live**; later manual selections stick.
- Earlier builds kept an OpenCode Console sign-in in the keychain (`console-account`); the
  first launch of a newer build deletes it once (`consoleSignInRemoved`, `AppFeature+Migrations.swift`).
- GPT-Live delegations go to the invisible `gpt-6.1-sol` delegator (`VoiceDelegator`),
  which manages sessions with tools and moves the screen. With the experimental
  **OpenCode Session Delegator** (`voiceSessionDelegator`) enabled, **Settings › Voice**
  adds a **Delegator** section (`VoiceDelegatorSettings`, `VoiceDelegatorChoice`) choosing
  **Built-in** (default) or **OpenCode Session** (**Automatic** dedicated `"Voice"`
  session, **Viewed Session**, or a picked session on the connected server) across both
  phone-key and server-brokered GPT-Live calls; when a non-GPT-Live engine or Gemini Live owns
  the call route, Settings states clearly why direct delegation is used instead (see
  [voice-gpt-live.md](voice-gpt-live.md#opencode-session-delegator-experimental-voicesessiondelegator)).
  Realtime and Grok Voice delegate straight into the session on screen with the `delegate`
  tool, so Grok Voice needs no OpenAI key. Every delegation steers.
- GPT-Live appends wait for a quiet moment (any append cuts it off), but results speak
  promptly: see voice-gpt-live.md, When results are spoken. Nothing goes out while the user
  is talking: they must be quiet (no words transcribed, no voice on the microphone) for
  `call.turns.userQuietGap` (2 s), with no cap, and talking over the voice agent for
  `call.turns.bargeIn` (0.6 s) stops its audio (voice-gpt-live.md, Turn-taking).
- A GPT-Live delegation still out after `call.progress.firstAfter` (5 s) with nobody
  speaking for `call.progress.quiet` (3 s) gets one spoken status line naming the ask and
  what's running (“a subagent on “Buy Blood domains””), and one more after
  `call.progress.again` (20 s); never while the user talks, never a result
  (voice-gpt-live.md, Progress line).
- Every engine's instructions carry **What You Hear** (`VoiceInstructions.whatYouHearSection`):
  the user's speech is always their own words, never "a note" or part of a result; no
  claimed notes or guesses at their meaning; speech not meant for the agent (side talk to a
  child, pet or person, greetings and pet names mid-call, asides, background talk) and
  incoherent speech get no reply at all, and when it can't tell, it stays silent; only an
  unclear request clearly made to it gets “Sorry, I didn't catch that”; a correction replaces the earlier
  take; a recap lists only delegated requests and their results; results stay plain, with
  no embellishment or emotional probing. The delegator's instructions say the same for its
  spoken answers. Kit's Oct 19 call (a phantom gym “note”, a reply to his son's “Bye,
  Keanu”, then the same lines replayed after his correction) is pinned by
  `VoiceLiveTests` replay tests. In Kit's Oct 25 call “Hi, baby” to his son got “Hey! Still
  going?” and “Hi, you, boy” a laugh: the old rule allowed “a word at most”, and the
  greeting, commentary and fragment rules ranked above it all invited a reply. GPT-Live has
  no setting to skip a turn (its session config has no turn detection or `create_response`),
  so the fix is the prompt: GPT-Live gets OpenAI's documented “Selected requests only”
  control as an **Attention policy** next to its turn policies (“Otherwise, keep listening
  and say nothing”), no backchannels, a **Turn-taking policy** that a pause or a trailing
  sentence isn't the end of the user's turn (Kit's Oct 30 call: “Okay, getting that
  together now” in the pauses of his dictation), and those rules scoped
  to speech meant for it; Realtime and Grok, whose VAD starts a response every turn, get the
  same scoping, and a goodbye to someone else doesn't end the call (`VoiceLayLowTests`).
- Play GPT-Live audio through `PlaybackScheduler`'s growing pre-roll; never schedule it
  straight on arrival.
- Try voice changes in `packages/voice-lab` (a browser call against a real V2 server,
  reading prompts, tools, and timings from the Swift sources) before a phone build.

## Living Orb (OC-489)

Every call floats in the Living Orb; it has no switch. It replaced the old Floating Call,
Call Tray and the standard call bar with its scrolling captions, all removed, and the
call-style migration with them. The old `experimental-living-orb`,
`experimental-floating-call` and `experimental-call-tray` keys and the migration's
`call-style-migrated-*` flags are cleared at launch (`ExperimentalFeature.retiredKeys`).

**Its own window.** The orb lives in `FloatingCallWindow` (`FloatingCallWindow.swift`), a
passthrough window at `.normal + 0.5`, so it stays above Settings, sheets, alerts and
every other in-app presentation, with one position and drag across them all
(`FloatingCallCenter.place`). `FloatingCallWindowAnchor` sits in `HomeView` and hands it
the call while `callPresentation == .floating` and the phase doesn't show the card. Each
scene gets its window only while it has a call, taken down 0.5 s after the call goes (once
the orb has faded). A hung-up call's shape keeps its window until it has landed in the call
button (`FloatingCallCenter.isLanding`), and the composer keeps the call's controls until
then, so the real button only comes back under an identical landed one. Each call gets
its own surface (`.id` per store): a call redialled while the last shape still lands or
fades breaks out fresh rather than inheriting its landed state. The window takes touches only on the shape (at least 44 pt) or, while
the full sheet is up, everywhere so a tap on the dimmed session steps it back; each window
keeps its own (`FloatingCallWindowContent.touchArea`), so another scene closing never
leaves this one's orb untappable. It never becomes
key, so the keyboard stays with the app, and it leaves the status bar to the app's
window. It follows the app window's appearance and theme. Above it: the keyboard's
window, system prompts the app doesn't own (permission alerts, Siri, notifications), the
tuning panel (`.normal + 1`), and other apps. Share sheets, photo pickers and in-app
alerts present in the app's window, so the orb floats over them too; an action sheet's
right edge can sit under it.

**Floaty (D-147 option 3).** At rest it's only the circular orb in its glass: no pill and
no edge dock. It starts bottom trailing, `call.float.composerGap` (12) above the composer.
While it rests there the session makes room for it (`orbClearance`, gliding on
`Motion.layout`), so the transcript ends above the orb and it never covers the last
line. The room runs from where the orb rests (or comes back to from the card) down to the
composer's top (`FloatingCallRestArea.clearance`): its size plus the gap at its rest, more
when nudged up. The session works that rest out from its own composer in the same pass
(`FloatingCallCenter.restingOrb(composerTop:)`, from the window's `orbLayout` and `place`),
so a keyboard rising or the composer growing never swings the room through zero. It's none
when the orb stands beside the composer's readable column (an iPad's wide pane) or is
dragged well up over the transcript, and only the screen showing makes it. Jump to Latest and a draft's project list stand above that room.
From touch-down it sits under the finger 1:1, and a touch on a drifting orb catches it.
What the touch was is judged only on lift (`FloatingCallTouch`): under `call.float.tap.slop`
(10 pt) and within `call.float.tap.time` (0.3 s) it's a tap and expands, unless the orb was
drifting faster than `call.float.tap.catchSpeed` (120 pt/s), in which case it only stops.
Anything else is a drag, so a drag never expands. A drag lets go with the release
velocity (capped at `call.float.maxSpeed`). The orb then drifts with `call.float.friction`
(3.2/s), stepped at 1/480 s by `FloatingCallDrift` in `FloatingCallFloatMotion` on a
display link, and rests where it slows. Where its centre may rest is kept clear of the
sides (`call.float.sideInset` 16 and the safe areas), the header (`call.float.topLimit`
124) and the composer, which the keyboard can raise, or a keyboard the composer doesn't
ride (the drawer's search, a sheet's field; `FloatingCallRestArea.keyboardTop`), until it
goes. Past that space a soft spring
(`Motion.layout`) eases it back in on that axis. A hard throw runs at
most `call.float.overshoot` (40 pt) past it and never off screen. Resting at the bottom of
its space, it follows the composer again (`FloatingCallPlace.y == nil`). The drift and the
lift read that space every frame from the surface's latest layout (`FloatingCallLayout`,
`FloatingCallRestArea`), never from the surface itself, so a rotation or resize mid-flight
moves it along (a drifting orb is clamped onto the new screen at once), and a finished
call's surface is freed. Reduce Motion rests it where it's let go. The card and sheet grow from wherever it rests, on its half
of the screen.

**One Shape (D-138 option 2, OC-577).** The orb, the card and the full sheet are one
shape on one vertical drag. A tap grows the orb into the card (416 × 560, on the orb's
side), which takes over the screen's foot: its bottom sits `call.stage.coverInset` (12) above
the screen's edge, the same margin as its sides, over the composer and its pills, which fade
out under it (`SessionView.floatingCallCovers`: the pills through `composerPanelCovers`, the
composer itself through `hiddenUnderFloatingCall`, so nothing shows through its glass or takes
a tap there, nor VoiceOver or focus reach it) and come back as it shrinks to the orb or the
call ends. Covered, the composer gives up the keyboard, the + menu, recent photos and the
photo sheet (reset, not folded back to it), the model panels and autocomplete. On a wide
screen the card covers the composer only where it overlaps the composer's readable column,
wherever that sits (`FloatingCallCenter.composerColumn`, beside an iPad's sidebar too;
`FloatingCallStage.covers`; the sheet always does, and so does the card until the column is
first measured). Since the
covered composer can't take the keyboard, a keyboard rising anyway in the call's scene (a
field beside the card, a sheet's search) shrinks the card or sheet to the orb
(`FloatingCallStageFeature.keyboardRose`). `call.stage.covers`
off puts it back above the composer (416 × `cardHeight` 440, 12 pt above). A drag up from the
card grows it into a
full-height sheet 70 pt from the top, with the orb at the top, the call's details and
status below it, the live transcript (`FloatingCallTranscript`, you and the agent, words
arriving as they stream) and the controls. A drag down steps back one stage; past the
top it rubber-bands (0.55). The finger holds the top edge; on release the stage comes
from where the top would be 0.18 s on, a flick past 450 pt/s moves one stage, and the
release velocity carries into `Motion.release` (`FloatingCallStageGeometry.settle`). The dot
field is the same shape at every stage: a second `LivingOrbView` with a bloom
(`LivingOrbBloom`) takes over from the small face as the shape grows, its light running
past the disc in the card and fading out above the transcript in the sheet. End, from
any stage, with the drawer open, flies the shape into the drawer's Call button
(`FloatingCallStageMotion.land`) with the speed it has, fading as it lands since the
button is glass. The button's place is read every frame (`FloatingCallCenter.drawerCallButton`,
a circle on its glyph); the spring (`Motion.flight`) has no bounce, incoming speed is
clamped so it can't pass the button, and it settles on it exactly. With the drawer shut
there's no call button on screen (the session screen has none): the shape shrinks away
where it rests (`landingButton` is nil).
The chevron minimizes to the orb; a tap on the dimmed session or VoiceOver's escape
steps back. Growing past the orb puts the scene's keyboard away, as a sheet coming up does, so
Mute and End are never under it (`testOneShapeControlsClearTheKeyboard`). The drag moves
the shape by the finger's travel, each stage at least 120 pt apart (`spans`), so an orb
carried up above the card's top still grows smoothly instead of jumping.
- State: `FloatingCallStageFeature` (a `VoiceFeature` child, `floatingStage`) owns the
  stage and its haptics: `.tap` when a tap grows the orb, `.threshold` when a drag crosses
  a stage, `.snap` when a drag commits to a new one; End keeps its `.cancel`.
- Motion: `FloatingCallStageMotion` springs one progress (0 orb, 1 card, 2 sheet) and,
  for the hang-up, four offsets, on a `MotionDisplayLink`; interruptible at any point. It
  grows on `Motion.surface`, shrinks on `Motion.panelClose` and flies home on `Motion.flight`.
  Reduce Motion fades out and back in at the new stage (`Motion.reduced`), and End fades out
  where it is.
- Tunables: `call.stage.*` (covers, covering height and bottom margin, card size, sheet top, margin, radii, fills,
  flick, projection, rubber band, dim). The springs are the Motion group's roles.
- Look: one `.regular` glass at every stage (no variant switch as it starts to grow).
  The sheet's foot runs 48 pt past the screen's bottom edge (`foot`), so no glass rim or
  shadow lines the screen's foot; its content lays out in the part on screen
  (`visible`). The sheet's backing stops at 0.55 so it stays glass, not an opaque
  sheet. The resting orb's face is placed with a bloom the size of the glass, so its
  dots run to the glass's edge and the glass clips them.

**The orb is Wisp's (p20).** The call's dots are a one-for-one port of Wisp's orb
(`wisp/crates/wisp-orb` at `b55d486`): a refractive glass lens over a 40 × 40 LED lattice,
lit by both voices' wave traces with a fast and slow phosphor per dot. It's the only
style: Polar Bloom, Living Clouds, Silk Ribbons and the rest, the Fancy setup, Settings ›
Advanced › Orb and its presets were deleted, and a saved `living-orb-style` or
`living-orb-presets.json` is removed once at launch (`removeRetiredOrbStyles`). The resting
orb, the card's and sheet's bigger field and the full call all draw it.

- Sim: `WispOrbSim` (`WispOrbSim.swift`, with `WispOrbParts` and `WispOrbPersonality`) is
  a plain Swift object the renderer steps at display rate (`AnimationTimeScale` seconds):
  meter followers, wave traces, the state mix with Harmonic Twist coupling (Voice Carry
  is the other choice), power, rim, tool choreography, the attentive, fidget and
  breathing-ember idle motions. It hands the GPU one `WispOrbUniforms` per frame (every
  field a `float4`, mirrored in `WispOrb.metal`) plus the newest 64 trace steps.
- GPU: `wispOrbCells` lights each LED (lens refraction, gaze, phosphor), then
  `wispOrbFragment` rasterises the round dots, glow, rim and shadow in the same command
  buffer, through `DotScopeMetalShared`. No per-pixel CPU work and no per-frame actions.
- States (`LivingOrbConfig.wispState`): connecting → Connecting, an open call →
  Listening, the agent speaking → Speaking (with you talking, Both Speaking unless
  muted), working → Thinking, a pending request → Confirming, ended → Sleeping. The tool
  the agent runs (`sessionDelegator.runningTools.last`) picks Thinking's look: reading
  and searching scan, editing and shells spark, the rest reason.
- Not ported (Mac-only or no phone equivalent): the host-window gaze (`wisp.look`), the
  outer limb, shutter and squeeze, cursor proximity, Spherical Ripple coupling, the
  bubble's inner glow and halo, deform, idle variants besides Breathing Ember, and
  Pulsing and Error, with their beacon rings and red wash (a call has no unread-reply
  moment and no error state to show).
- Size: `call.wispOrb.size` (87 pt). Everything else defaults to Wisp's `OrbTuning`:
  `call.wispOrb.*` (lattice size, rest scale, dot pitch and size, glow, brightness,
  contrast, voice response, interference, phosphor trail, coupling, eye blend and reach,
  pupil size and well, iris width, rim glow), under Tuning only.
- Reduce Motion holds a still pose per state with no phosphor trail. The glass looks the
  same in light and dark, as in Wisp.

**Lift and Spin Up (D-144).** The drawer's Call button is where the orb starts, a
composer-control-sized circle on its glyph (`breakoutFrom`), however the call was started
with the drawer open (with it shut, the orb appears where it rests) (`FloatingCallConnectMotion`, ported from the Rune prototype's
`connect.rs`). Pressed, it dips (`pressScale` 0.88) and its phone glyph starts turning
(`spinStart` 0.55 rev/s); after `pressTime` (0.07 s) it lifts on a spring released moving up
(`liftKick` 380 pt/s, `lift` 0.52 s / 0.24 bounce, sideways trailing by `arc`), past its rest
and back, and after `growDelay` (0.12 s) grows into the orb (`grow`); the white button gives
way to the dark spinner (`reveal`, 0.22 s). The spin speeds up toward `spinPeak` (2.1 rev/s,
over `spinRamp` 0.9 s) and is one closed-form spin (`LivingOrbSpin`) that the glyph
reads, so it never restarts. On connect the orb swells (`pop`, 0.07)
on the spring it's on, and the spin dies away into the live orb's swirl. Hanging up from any
point (mid-lift included) hands the shape's frame and velocity to the landing, and the spin
winds down onto the next upright glyph (`spinSettle` 0.5 s; a still orb turns at least
`returnTurn` 0.5 turn), pulled on by no more than 600 rad/s² so it never whips; the button's
look and glyph cross back in as the shape arrives. Tunables `call.connect.*`. Proof:
`FloatingCallConnectTests` and `testLiftAndSpinUp` (per-frame `-lab-stage-trace`).

**Connecting.** While a call first connects (`LivingOrbConfig.isConnecting`,
`store.phase == .connecting`) the orb shows Wisp's Connecting state, and on connect it
moves to Listening on Wisp's own transition. Mute suppresses your voice. Offscreen and
background views stop drawing, and so does every dot scope while the proximity sensor has
the screen off at the ear (`DotScopeMTKView.isScreenBlanked`, woken by the proximity
notification; `isAtEar` lags the screen by the lower debounce, so it isn't used). It keeps
60 fps through quiet stretches: Wisp's idle gaze, blinks and fidgets move faster than the
scope's carrier, so half rate would show. No audio I/O is added. `WispOrbTests` checks the state
map, the uniform layout against the shader's, and one frame of `wispOrbCells` on the GPU.

**Echo.** Your level is measured after voice processing (echo cancellation), from the
same chunks that are sent; the agent's from a tap on the player. Each call log's 5 s
window now adds `mic level while agent plays p50/p90 … · agent quiet p50/p90 …`
(`VoiceEchoWindow`, levels only) to show whether playback leaks into your level. Until a
log shows a leak, Echo Duck (`.echoDuck`, which subtracts the agent's level from yours
before the orb sees it) stays 0.

`LivingOrbVoiceSignal` (phrases, stressed syllables, pauses; levels only) drives the lab's
scenes. `LivingOrbLabTests/testStateColourTour` records the orb through Idle, Listening,
Working, Speaking, Both Speaking and Needs Your Input, silently.

## The call composer

- Calls start from the drawer's Call button (the footer capsule's half beside
  Settings, the app's one call button: the session behind the drawer, else Last
  Viewed; [drawer-and-settings.md](drawer-and-settings.md)), from Raise to Talk, or from
  Siri, controls and quick actions ([system-integrations.md](system-integrations.md)).
  All go through the same `voiceTapped` path, so the Delegator setting applies to each.
  The session screen offers no call: not in the composer (dictation is its voice
  action; composer.md, Trailing control), not on Stop, not in the header.
- A grip never starts a call: nothing at the composer's corner is a call button. Stop
  (`ComposerStopButton`) stops only on a tap released within
  `ComposerCallPress.tapWindow` (0.35 s); a longer press, or one slid off the button,
  does nothing on release. Raise to Talk needs the sensor covered for
  `RaiseToEarDetector.dwell` (0.6 s) with the screen within about 30° of vertical
  (`isAtEarPosture`) to start a call, so a hand over the sensor while reading doesn't
  count. A live call moves to the receiver on the looser `isHeldUp`. Proximity is the
  trigger; device motion runs only from the sensor covered until the raise is decided,
  and at the ear, so an idle session reads none. The posture as it's covered comes from
  motion's first samples (`motionPoll`, 0.1 s, in; covered in a pocket is no raise), and
  is checked again as the dwell ends. Only the screen in front listens (not one under a
  subagent, nor a Catch Up card, and `.raisedToEar` ignores a covered screen), except
  that the call's own screen keeps listening under a subagent so the ear still moves its
  audio. `ProximityMonitoring` counts who holds the sensor, so a popped screen never
  turns it off under its parent.
- Every start logs what asked for it, once, only when the start goes ahead
  (`CallTrigger`, voice category): `Call trigger: Raise to
  Talk`, `drawer call button`, `What’s New Try It`, `rejoin`, `try again`, or a system
  action's origin (`SystemAction.Origin`: the Start Voice Call intent, which Siri,
  Shortcuts, the Action button and Back Tap share; its background variant; a control; a
  quick action), logged by `startSystemCall` after its guards.
- A live call leaves the composer a composer: the call floats in the orb above it.
- A pending request in the call's session shows as “Needs your input” (status, hand
  glyph, orb). The composer stays, so the request also docks in it and can be answered by tap (a floating call's card or sheet, which cover the
  composer, shrink back to the orb, `FloatingCallStageFeature.requestDocked`, whenever a
  request docks on the screen showing: `RequestDockCall` keys it on the screen, the request
  and whether the screen is covered). The voice agent answers it through
  `answer_question` or `reply_permission`, never a steered message (voice-gpt-live.md).
- The call's cue clock is a scanner at both ends (`DotScopeSimulation.Stage`): from the
  tap its beam launches from the call button and turns where Mute and End were, ticking
  (haptics) at each turnaround, on the tap's timeline rather than the audio engine's, so
  startup turnarounds don't tick. The call's audio starts at the tap (`VoiceAudioClient.prepare`,
  `VoiceAudioPrestart`), alongside the probe, preflight, and context, and the call adopts
  it, so the call start cue and connecting loop are heard about 0.2 s in. Each call log
  notes `Call cue: first call_start heard <n> ms after the tap`. Until the call first connects (`noteConnected`, on every engine) the
  microphone's `CaptureGate` is shut: its frames are dropped at the tap and nothing said
  before the connect is buffered or sent (there is no capture pre-roll; the 200 ms
  pre-roll is playback's). Calls and dictation activate and deactivate the shared
  session through `AudioSessionOwner`, as does file-viewer playback. Each holds an
  idempotent reference; only the last release deactivates the session. Another holder
  cannot revoke a running call's interruption recovery. Failed interruption
  reactivation keeps its holder live and retryable on the next interruption end,
  route change, or engine configuration change. Every
  engine start requires successful activation on a live holder, serialized with
  release; configuration changes during an interruption cannot restart audio. Failed
  activation retains teardown responsibility until explicit release. Cancelled starts
  check before activation, and cancellation permanently closes their holder. Failed starts release
  immediately. End releases in order (`CallAudioTeardown`): the cue tail plays out, the
  engine stops, the haptic engine finishes, and only then the session, since iOS refuses
  to deactivate under a running player or haptic engine; a 3 s backstop releases even if
  engine teardown wedges. A refused deactivation is logged and retried after 0.5, 1.5 and
  4 s unless anything activates meanwhile (`AudioSessionOwner.retryDelays`): a session
  left in play-and-record muted the app's haptics and slowed dictation until a reboot.
  Every call start bumps `AudioSessionGeneration`, ending an earlier hang-up tail and any
  dictation hold. The haptic engine's start logs its time from the tap. A new call never
  waits for an old stop. Discard cleanup retains only
  the stop operation, not the completed start task or its whole audio session.
  Connect moves the call clock to live and End to its exit, which the ended call stays
  for (`exitDuration`); a dismissed failure leaves at once.
- The dictation bar's `DotScopeView` (LED dot-matrix oscilloscope, warm pearl for you,
  cool pearl for the agent) fills the capsule, and Settings › Voice previews it. Drive it
  through followers, springs, and a delayed history (240 Hz steps); never map
  instantaneous loudness to the picture. Meter the agent from a tap on the player
  (playback time). Reduce Motion: a still quiet state; stop drawing when the scene isn't
  active. Session coverage is passed through `dotScopeCovered` to the common Metal
  boundary, which explicitly pauses the display link. The Metal view also observes
  ancestor layer visibility (browser pages and Catch Up), and pauses on removal from a
  window. Unhiding resumes the retained simulation with a reset clock, or requests a new
  still frame under Reduce Motion. Each mounted surface owns its renderer configuration,
  and the drawing surface reapplies it on every draw, including a UIKit-only wake after
  session switching. This only controls rendering. When SwiftUI hands a covered surface
  back, its representable can update before the ancestor opacity layers become visible:
  a wanted-but-paused scope reconciles visibility once on the next main-queue turn and
  rebinds its ancestor observers, so the now-visible scope can't stay in on-demand mode.
  Explicitly covered/background scopes stay paused, with no polling display link.
- The scope's CPU only builds the two traces (a few hundred points each) at the beam's
  120 Hz; `dotScopeBeam` (`DotScopeBeamField`) lights every dot from each queued beam
  sample on the GPU, phosphor kept in GPU buffers, the same arithmetic
  `DotScopeSimulation.render` does on the CPU (`DotScopeSimulationTests` compares them
  frame for frame). After 1.5 s with every level under 0.02 (the last syllable's trails
  gone, only the slow carrier moving) it draws at half rate, back to full on the next
  frame a voice rises. A sheet or full-screen presentation that covers all of it drops
  its frames to a 10 Hz check that does no work until it's uncovered. The pipelines are
  compiled ahead of a session (`DotScopeRenderer.prepare()`) only once a scope has been
  shown on the install, and at most once a launch.
- The call's sound cues and haptics keep the retired call bar's sweep geometry: the
  connecting tick lands where its beam would turn, and the connect and hang-up haptics
  travel with its braid (`VoiceCallSounds`, `VoiceHapticDesign`, `DotScopeSimulation.Scan`).
  Nothing draws it.
- The call starts only once (`startIfNeeded`); only Try Again and the status pill’s Retry (`rejoinTapped`)
  start it again.
- The screen stays awake while connecting or connected in the foreground
  (`keepsScreenAwake` → `ScreenAwakeClient`, which re-enables only what it disabled).
- The call follows the screen: the drawer retargets it, New Session moves it to the
  draft, and every move sends the voice model new instructions. A call on a draft is
  covered in [composer.md](composer.md#new-session-draft).
- Switches the user makes (orb, drawer, a tap) stay quiet: no “Now talking in …” tag on
  the floating call, and the model is told not to mention them, whether or not the user
  said they're looking (they picked the session). Only a move they didn't make
  (`unpromptedMove`: the voice agent switched, or the session went away) shows the tag and
  may be mentioned (voice-gpt-live.md). Simon (Nov 25): after #357 GPT-Live named the
  session aloud on every switch he made.
- A call's audio owns the composer: dictation can't start while it holds it.

## Call captions

- The orb's card and sheet show the call so far (`FloatingCallTranscript`), newest at the
  bottom, older lines rising out under a fade; it never scrolls.
- Words fade in out of a light blur, no rise (`CaptionWordRenderer`),
  paced at least 45 ms apart (`CaptionReveal`). Both speakers start at the leading edge,
  yours secondary, the agent's primary, no visible labels (VoiceOver: “You: …”).
- Lay lines out word by word (`CaptionWordFlow`) so an appended word never moves an
  earlier one (`appendingWordsNeverMovesEarlierWords`). A live reply holds back its
  unfinished last word.
- Every line re-lays out on each update, so the column keeps only the newest lines:
  past 50 it drops back to 30, and only while settled at the bottom, out of sight
  (`CaptionReveal.trim`, `aLongCallKeepsOnlyTheNewestLines`). Unbounded, a 48-minute
  call took over 100 ms per streamed word.
- The pacer is one long-lived task; never key a `.task(id:)` on a flag that toggles
  within one update (it froze captions). Pause the timeline when inactive or settled.
- A call keeps its newest 400 captions (`VoiceTranscriptRecord.maxLogLines`, all a session's
  log keeps at hang-up) and hands the column only the newest 100 (`captionTargets`).
  `CaptionReveal.sync` keeps an unchanged line as it was (`Line.source`), so a streamed
  delta splits only the line that changed into words.
- Each session's voice transcript (`@Shared(.voiceTranscripts)`, its continuity tail and
  log) is written off the main actor (`BackgroundFileStorageKey`) on every move and hang-up,
  and only the 64 sessions called most recently are kept (`VoiceTranscriptRecord.maxSessions`).
- `OPENCODE_LAB_VOICE_DEMO` runs a scripted call (`VoiceCallTests`);
  `OPENCODE_LAB_VOICE_FAIL=<message>` fails one.

## Voice messages in the transcript

- A delegation renders as a **Voice** message (`TranscriptVoiceMessageView`): the voice
  agent's framing (Realtime's `delegate` text or GPT-Live's spoken acknowledgement, else
  the user's words) in the user's own bubble with a 20 pt waveform badge on its top
  leading corner (`VoiceMessageBadge`), and nothing else different. VoiceOver reads
  “Voice message”, pending state in the value.
- The fallback indicator, a label row (“↗ Steering  〰 Voice”), is one line away
  (`TranscriptVoiceMessageView.indicator = .labelRow`); there's no setting.
- A waiting Voice message's only label is Steering or Queued. A delegation carrying the
  call log says “Call log attached” under the bubble, never in the label row.
- Only the first delegation of a call into a session (and the first after compaction or
  a 30-minute gap) carries the long header; later ones use `Voice delegation
  (continued).` The user's exact words and the call transcript go to the session but
  aren't shown; the full prompt is a long press away.
- Voice messages glow on arrival like other agent-sent messages
  ([transcript.md](transcript.md#row-types)).

## Call log survives an interrupted call

- `VoiceCallLogRecorder` also keeps the open call's log in `VoiceCallLogs/InProgress/<id>.json`,
  written on one serial utility queue at most every 10 s (a change inside the window schedules
  one trailing write). Going to the background writes it at once under a short background
  task (`VoiceCallLogClient.persistOpenCalls`, `@Dependency(\.backgroundTask)`). Hang-up
  only closes the log on the main actor; on that queue it saves the normal log and then
  deletes the in-progress copy (a save that fails keeps the copy for the next launch). Until
  it's saved `list()` and `snapshot` read it from memory (`finished`). A write queued after
  hang-up finds no open call and does nothing. Past 40 saved logs the oldest by start go,
  decoding only each file's `startedAt`; Delete All removes files by name, reading none.
  Call History reads its list off the main actor (`savedLogs()`). Spans and notes are
  edited in place in `open`, never copied out and back, so a caption delta doesn't copy
  the whole log. Files use
  `.completeFileProtectionUntilFirstUserAuthentication`, saved logs included, so a locked
  phone can still write them.
- A call torn down without a terminal phase is still finished: AppFeature finishes the
  `callLogID` that leaves `home.sessionDetail.voice` (leaving Home, a server switch,
  pairing), and `begin` finishes any other call still open (a closed iPad window).
- At launch `recoverInterrupted()` runs once. On the serial queue it lists only `.json`
  files (none: it returns at once), skips any call begun in this process, deletes unread a
  leftover whose saved log exists (`fileExists`), and turns the rest into saved logs: open
  spans closed at the last activity, `endedAt` set, and a final marker “Call interrupted:
  the app quit before hang-up”. A leftover it can't read for data protection, or can't save,
  stays for the next launch. Each recovered log uploads once through `DeveloperMode.upload`
  only when Developer Mode is on (same endpoint and rules as hang-up); with it off it's saved
  locally and nothing is sent. `AppLog.voice` logs counts and error descriptions only.

## Developer Mode screenshots

- On a GPT-Live delegator call, “look at this” or “take a screenshot” sends the app's
  own screen to a session with the user's feedback (`capture_app_screenshot`,
  [voice-gpt-live.md](voice-gpt-live.md#delegator-gpt-live-default)), so the session can
  see what they mean while debugging the app.
- **Dev-mode policy:** the tool exists only while Developer Mode is on: outside it, it's
  absent from the delegator's tool schema and its instructions' line doesn't apply, and a
  stray call is refused before anything is captured. Developer Mode is read when a request
  starts (a Server Voice call fixes its tools when it connects).
- It draws only the app's own window (sheets included), never the device screen or other
  apps; the floating call has a window of its own, so the orb and call card aren't in it.
  With several iPad windows it draws the one floating the call, else the one touched
  last, and refuses rather than guess (`VoiceScreenshot.pickScene`).
- It refuses in the background, while a credential view is up (`hidesFromScreenshots`:
  the New/Edit Server sheet, the pairing scanners, the voice API key editor, and Server
  Details' OAuth "Paste the Code" alert), and while a password field shows on screen,
  marked or not (`UIWindow.showsCredentialField`: secure entry, or a password or
  one-time-code content type, which the server form's revealed password and the voice API
  key keep). A field that's hidden, transparent, zero-sized or off the window doesn't
  count, read from both the model and presentation layers; one with an animation in
  flight always counts. Settings and What’s New are marked only for problem reports
  (`hidesFromProblemReports`), so the orb's page can be captured (`ScreenshotPolicy.voice`).
  Problem report screenshots, which leave the phone, keep the stricter policy: every marked
  screen, and any password field anywhere in the window (`ScreenshotPolicy.problemReport`).
- **Shutter feedback** (`ScreenCaptureFeedback`, `Core/ScreenCaptureFeedback.swift`): every
  capture of the app's own screen (this tool, problem report screenshots) runs through
  `ScreenCaptureFeedback.capture(in:)`, which captures first and then, only when it
  captured, flashes and plays the shutter, so neither is in the picture. The caller names
  the scene it draws (`VoiceScreenshot.scene()`, `WindowSnapshot.keyWindow`, both the
  window in use on iPad), and that scene flashes; only without one does it guess (the
  call's scene, else the one last touched, else the only one). The flash is a white,
  full-window wash in its own pass-through window above everything (sheets, the floating
  call, the keyboard) that appears at once and eases out (`motion.screenshotFlash.*`:
  0.32 s from 0.85). The window never becomes key and leaves its scene when the flash
  ends. With Reduce Motion it's a shorter, softer dim (0.2 s from 0.18 black); with Dim
  Flashing Lights (`MADimFlashingLightsEnabled`) there's none. Outside a call the shutter
  is the app's own (`ShutterSystemSound`): the call shutter's two clicks at a 0.4 peak,
  written once as a WAV and registered with `AudioServicesCreateSystemSoundID` as a UI
  sound, so it follows the Ring/Silent switch on every device (the system camera shutter
  is undocumented and forced on in some regions) and never touches the audio session. It
  stays quiet while dictation or media holds the session, and in simulators, which play
  through the Mac, unless `OPENCODE_SIMULATOR_SOUNDS=1`. From a call's tap until it ends the system
  never plays it: once live it's a tool cue on the call's own engine (see Sounds), so echo
  cancellation keeps it out of the microphone and the route never changes. No haptic: no
  finger asked for it, and a call's haptics are its own.
- The image and app state go only to the user's own server, inside the message. The
  app state is names, flags and counts: the server's name but never its address,
  credentials or pairing codes, and the draft's length, never its text. The image and
  its text are never logged; the log notes only a refusal's reason.

## Opening sessions from a call

- During a live session-delegator call the phone offers `ios_voice_open_session`
  (`session_id`, optional `tool_call_id`) over the existing client-MCP sockets, independently of the
  Share Screen experiment. The server plugin wraps that tool and waits up to
  eight seconds for its reply. Without an acknowledgement connection it returns
  `requested_unconfirmed` immediately, never success or a fabricated timeout.
- The phone looks up the session through the unscoped session route, then uses
  Home's normal navigation. It closes the drawer, leaves Catch Up and pops a
  pushed subagent as needed, keeping the root's navigation identity and call.
  It dismisses Settings, What’s New, deletion confirmation and every mounted
  session's browser, picker, folder browser and shell output, including a parent
  whose sheet covers a pushed child. Acknowledgement checks the stack's sheets.
  Voice moves retain the agent-switch reason across root/subagent navigation.
- `opened` means the requested session is on top, the drawer has settled closed,
  no covering screen remains and the call is still live. A pending question or
  permission dock belongs to the destination and does not block acknowledgement.
  The phone replies
  `not_found` for a 404, `failed` for another lookup error, `call_ended` if the
  call ends, or `timed_out` after six seconds. Background requests are refused.
  Moving to another screen while lookup is pending cancels the request; a late
  result cannot navigate. The plugin preserves this `cancelled` outcome.
- App's `VoiceOpenSessionFeature` owns one record per server tool-call ID. When
  the call's client-MCP path is attached, SSE reserves the ID for MCP and never
  performs its own lookup. Otherwise SSE may own the operation. A later MCP
  request joins that operation as an acknowledgement waiter, never a second
  navigation. Both paths share the six-second deadline and generation guard.
  Opened, refused, busy, failed, cancelled and timed-out IDs are terminal:
  replays cannot reopen them. A running plugin snapshot reads the latest MCP
  implementation and forwards the original tool-call ID.
- Both sockets stay at their old locations while either path is in flight and
  until every MCP reply is sent, including when MCP joins an SSE-owned open.
- New phone + old plugin: SSE can open only while MCP is unattached. With MCP
  attached, the phone waits for an actual MCP invocation and times out rather
  than running a competing fallback; the old plugin's receipt confirms nothing.
  New plugin + old phone: legacy SSE may navigate, but the plugin reports
  `requested_unconfirmed` because the old phone offers no acknowledgement tool.
  Both updated: only the confirmed visible destination yields `opened`.

## Screen requests (Experimental `shareScreenWithAgents`)

- An agent in the call's directory, or in the directory of the session the call's
  delegator steers, can call `ios_voice_request_screen` (optional `reason`), hosted by the phone over client MCP
  ([system-integrations.md](system-integrations.md#client-tools-and-share-screen-with-agents-experimental)).
  It works only while a call is live and its composer can be seen; otherwise it's refused
  at once (the reasons are in system-integrations.md).
- **Call status pill** (Ryan and Kit, 2026-11-26: not on the orb; “one capsule and you
  click it”). While a call is reconnecting (`isReconnecting`, after its one-second
  grace) or was lost (`.dropped`), a composer pill (`VoiceCallStatusCapsule`, mapped by
  `VoiceFeature.State.composerStatus`) stands on the trailing side of the pill row above
  the composer (Kit, 2026-11-26: right-aligned), its trailing edge on the composer
  glass's, before any queued pill and Jump to latest (whose slot beside it opens only
  while it shows). The background-work pill keeps the leading side; when the two don't
  fit side by side the row stacks them, the call's still trailing.
  It's laid out as the background-work pill: 34 pt glass in a 44 pt target
  (`BackgroundWorkMotion.capsuleInset` 5 pt above and below), an 18 pt glyph slot at
  `composer.backgroundWork.glyphLeading` (8.25 pt), `composer.spacing.pillGlyphGap`
  (5 pt) to the label, subheadline medium, and every composer pill's trailing inset,
  `composer.spacing.pillTrailing` (14 pt, shared with the queued and background-work
  pills). `call.status.glyphNudge` (−⅙ pt) puts the glyph's blurred ink on the end-cap's
  centre (`OpticalInsetLabTests.testCallStatusPillGlyphSitsInItsEndCap`, which also
  checks the pill's trailing edge sits on the composer's). The label never shortens. **Reconnecting…** (a small spinner, secondary) isn't interactive.
  **Call failed** (`phone.down.circle.fill` in `systemRed`, which deepens under Increase
  Contrast; the label stays primary. A round glyph, since the bare handset is too wide
  and flat for the end-cap) is one 44 pt target that opens a native menu (`Menu`,
  borderless, fixed order; its slim glass stands behind it, as a `.button` menu style
  drew a 44 pt platter): **Retry** (`arrow.clockwise`, `rejoinTapped`: a new call that
  remembers this one, whose start is the haptic, `.confirm`) and **Dismiss** (`xmark`,
  `endPressed`, `.cancel`), `VoiceCallStatusChoice`. VoiceOver reads “Call failed” with
  Retry and Dismiss as actions. The pill comes and goes with the row on
  `layout`/`collapse` (`motionMicroTransition`; a fade under Reduce Motion), and
  Reconnecting turning into Call failed swaps in place (`MotionSwap`). Connecting, a
  live call and a hang-up have no pill: the orb shows them. A call that couldn't start
  keeps its failure card above the composer, which names the provider and its fix.
  `VoiceCallStatusTests` cover the mapping and the menu; `OPENCODE_LAB_VOICE_RECONNECT_AT`
  / `…_UNTIL` force a reconnect in the voice demo, `OPENCODE_LAB_VOICE_DROP_AT` a lost call.
- The call shows a pending request as a row in the composer's own glass, which grows up
  around it (`VoiceScreenRequestCard`): “Share Screen?”, the reason under it, then ✕ (Not
  Now) and **Share** inline. The session's content moves up with the glass. Call rows share one
  layout (`VoiceCallRowContent` in `VoiceCallRows.swift`, every value from
  `ComposerTunables`): the glyph centred on the composer's +, the title on its text
  column, ✕ the size and fill of the composer's discs, **Share** a pill of Send's fill at
  that height, the last control where Send sits, 44 pt targets. `VoiceCallRowsPanel`
  springs the glass open with a touch of give, folds it without bounce, and keeps a
  leaving row drawn (blurring out) until the glass has covered it; Reduce Motion fades.
  Nothing stands over it while it's up: the
  floating call steps down to the orb and stays one (`FloatingCallStageFeature.isHeld`:
  no tap, drag or Expand grows it), the keyboard, composer panels, the jump button and a
  draft's project list go, and the orb shows Needs your input. VoiceOver reads it as
  “Needs your input. Voice wants to see your screen. <reason>”.
- **Share** (`.confirm`) clears the row, waits 0.35 s so it's out of the picture, then
  captures through `ScreenCaptureFeedback` (flash and shutter) with
  `VoiceScreenshotClient.captureShared`. It uses problem reports' rule
  (`ScreenshotPolicy.problemReport`): credential sheets, Settings, What’s New and any
  password field in the window refuse it, and the agent hears why. The JPEG (at most 2×,
  900 KB) and a line naming the screen go back as the tool's result.
- **Not Now** (`.cancel`), no answer within 60 s, or the call ending return a refusal
  saying which. Ending the call refuses in the same pass (`endCall`), before the app's
  socket can close. A second request while one is up is refused. The settle, capture and
  reply are one effect: torn down during the settle it refuses without capturing; once
  captured, the picture still goes. The socket the request came on closing takes the
  card away without a reply (the client refused it).
- GPT-Live takes no images, so the picture goes only to the agent that asked.
- `VoiceScreenRequestFeature` (a child of `VoiceFeature`) owns it;
  `VoiceScreenRequestTests` cover share, refuse, timeout, the call ending, the
  socket closing and teardown during the settle.

## Audio in Calls

- An agent in the call's directory, or the session the call's delegator steers (on its
  own socket when it lives elsewhere), can call `ios_voice_play_audio` (`url`, optional
  `title`) and `ios_voice_audio_control` (`action`: `pause`, `resume`, `stop`), hosted
  over client MCP like screen requests
  ([system-integrations.md](system-integrations.md#audio-in-calls)). Only
  while a call is live; otherwise refused at once. Unlike a screen request they work in
  the background and under a sheet: nothing waits on the person, and music on a call
  with the phone locked is normal.
- Each call gets exactly one reply. A play's download, start and reply run as one
  effect: a newer play refuses the one still downloading, and the call ending refuses
  it, both in the same pass; the cancelled effect's own refusal then finds it answered,
  and is the backstop if nothing answered. A play whose reply finds its call gone (the
  socket closed and refused it) stops its own track (`stopTrack`, never a newer one),
  so nothing plays that the agent was told didn't. A download that finishes after it
  was cancelled never starts: the player checks under its lock.
- The phone downloads the https URL (30 s timeout, at most 200 MB; MP3, M4A/AAC, WAV,
  AIFF, CAF) to a temporary file and answers once it's playing, with its title and
  length. A plain http URL, a failed download or an unreadable file is refused with the
  reason; what was already playing carries on. A second play replaces the first; a
  second request while the first still downloads refuses the first.
- It plays on the call's own engine (`CallAudioPlayer`, `Voice/VoiceCallAudio.swift`): a
  player node into its own mixer into the main mixer, attached before voice processing
  is enabled, on every call. So it takes the call's route (earpiece,
  speaker, Bluetooth) and is part of voice processing's echo reference, like the cues.
  In `.voiceChat` it's processed as call audio: on Bluetooth HFP it sounds like a phone
  call (narrowband), not like Music.
- Ducking: a plain-object ticker (40 Hz, never reducer actions) reads both voices'
  levels (`VoiceAudioLevels`) and moves the mixer's gain toward
  `call.audio.duckLevel` (0.2) while the user is at or above `call.turns.micVoiceLevel`
  or the agent at `call.audio.agentLevel`, holding `call.audio.hold` (0.6 s) after the
  last speech. Down over `call.audio.attack` (0.15 s), back over `call.audio.release`
  (0.8 s), each an exponential approach reaching 95% in that time
  (`CallAudioDucker`). `call.audio.volume` (0.8) is the level when nobody speaks.
- Echo: the mic level is measured after voice processing, so the ducker and GPT-Live's
  VAD hear only what echo cancellation leaves. Whether that is enough for music at
  speaker volume needs a phone (`~/code/home/artifacts/2026-11-01-call-audio/echo-spike.md`).
  Every 5 s the call log notes “Music: ducked N% of window · mic while agent quiet
  p50/p90”; a high p50 there means music leaks into the mic. The fallback is the
  `duckLevel` Tunable at 0, which silences the music while anyone speaks.
- The player row (`VoiceCallAudioRow`) is a row in the composer's glass like the screen
  request (`VoiceCallRowContent`, `VoiceCallRows.swift`), on the bar under any request's
  row, the glass growing for both. It shows the title, “Playing on the call” or “Paused”,
  and Pause/Play (`.tap`) and Stop (`.cancel`) as the composer's discs.
  The agent's controls play no haptic.
- An interruption or route change resumes a playing track when
  the engine restarts. The call ending stops it and deletes the file. No Lock Screen Now
  Playing: the call's mixable `.playAndRecord` session doesn't own Now Playing.
- `VoiceCallAudioFeature` (a child of `VoiceFeature`) owns the row and the tools'
  replies; `VoiceCallAudioTests` cover play, duck, pause, resume, stop, the call ending,
  bad URLs, failed downloads and replacement, and the ducking curve.

## Open link requests

- An agent in the call's directory, or the delegator's session's, can call
  `ios_voice_open_url` (`url`, optional `title`) over the same client MCP server
  ([system-integrations.md](system-integrations.md#client-tools-and-share-screen-with-agents-experimental)),
  to put an Uber ride, a boarding pass or a lounge pass on the phone.
- Only https links with a host and app links: `http`, `javascript`, `file`, `data`,
  `tel`, `sms`, `facetime`, `mailto`, `shortcuts`, OpenCode’s own and the rest of
  `VoiceOpenLinkFeature.refusedSchemes` are refused at once, without a card, and so is every
  store or install link (`itms…`, `BrowserLinkPolicy.isInstallLink`), which no path in the
  app opens (App Review 2.5.2 rejected 1.0 (718) for the scheme’s name in the binary).
- With the app in the background or the phone locked it's refused at once with “The
  phone isn’t showing OpenCode, so I couldn’t open it. Text the link instead.”: iOS opens
  nothing from the background. No live call, a covered composer or another card up are
  refused at once too.
- The row (`VoiceOpenLinkCard`) takes the screen request's place in the composer's glass,
  laid out the same way (`VoiceCallRowContent`), and holds the call the same way
  (`VoiceFeature.State.holdsClientToolCard`): “Open Uber?” (“Open Link?” untitled), the host
  (or an app link's scheme) under it, then ✕ (Not Now) and **Open**. VoiceOver
  reads “Needs your input. Open Uber? m.uber.com”.
- **Open** (`.tap`) hands the link to TCA's `openURL`, which opens a universal link in its
  app when installed (else Safari) and an app link in its app. The agent hears “Opened
  Uber (m.uber.com) on the user's phone.”, never the whole link, or that nothing could
  open it. The open isn't cancelled with the call: the person said yes.
- **Not Now** (`.cancel`), 60 s without an answer, or the call ending refuse it, saying
  which; the socket closing takes the card without a reply. `VoiceOpenLinkTests` cover
  open, decline, timeout, the call ending, the socket closing, schemes, the background
  refusal and both sockets.

## Live Activity (`OpenCodeWidgets`)

- Minimal: OpenCode's mark, the timer, Mute (`mic.fill`/`mic.slash.fill`, the only mute
  cue) and red End as 44 pt circles (`LiveActivityIntent`s reaching the call through
  `VoiceCallCommands`). Compact: mark and timer; minimal: the mark. No title, activity,
  or transcript text.
- “Connecting…”/“Reconnecting…” replace the timer (Reconnecting only when the bar shows
  it); an ended call reads “Call ended” without buttons.
- Push only when `VoiceLiveActivity.content` changes, never per second; a 5-minute
  heartbeat moves the 15-minute stale date.
- Hang-up dismisses it at once; buttons never act on an ended call; a tap no call
  receives ends it; leaving Home mid-call ends it; a drop shows “Call ended” for 3 s.
  Launch ends leftovers.

## Sounds

- The call's cues are Wisp's (`VoiceCallCues.swift`, ported from wisp `b55d486`'s
  `wisp-audio` cues), bundled per pack as 24 kHz mono IMA4 CAFs in `Voice/Sounds`
  (`call_<pack>_<cue>.caf`, about 100 KB a pack). They're rendered offline from Wisp's own
  `synthesize_pack_cue` (Crystal Glass and Warm Analog from its recorded stems), with
  Wisp's levels baked in: connect peaks at 0.2, call start and hang-up 0.16, the loop
  0.045, tool cues 0.035–0.06. `CallSoundTunables.level` (`callSound.level`, dB) trims
  them all; at 0 they play at Wisp's gain. Re-render from Wisp rather than editing them.
- **Settings › Voice › Call Sounds** (`callSoundPack`, `VoiceCallSoundPack`) picks Breath
  Ping (Wisp's default), Crystal Glass, Warm Analog, Aurora Pulse, Velvet Bell or Silent.
- When each plays (as in Wisp):

  | Cue | When |
  | --- | --- |
  | Call start | the call's audio is up (`startCallClock`), over the loop |
  | Connecting loop | from then until connect or End: exactly 1.5 s, zero at both ends, looped on its own player |
  | Connect | first connect (`noteConnected`), after the loop lets go over 30 ms (`loopRelease`), so they never overlap |
  | Hang up | a connected call ends (the tail after the engine stops) |
  | Look | the agent reads a session or the web |
  | Shutter | the app captured its own screen (`VoiceShutterSound`: two soft clicks, synthesized at a tool cue's 0.05 peak, a tool cue's rules; silent with the Silent pack) |
  | Open | the agent opens or creates a session, or a script drives the Mac or browser |
  | Steer | the agent messages, steers, waits on or pins a session |
  | Step | a shell, read or edit |

- Tool cues (`VoiceCallCue.tool(named:code:)`, from the delegator's `toolStarted` trace and
  the session delegator's `toolCalled`) play only while live and unmuted, never while the
  agent's speech is queued (dropped, not delayed), and are spaced as Wisp spaces them
  (`VoiceToolCueThrottle`: 450 ms, 1.2 s for a step). Wisp's Pulse has no runtime trigger
  there, so it isn't bundled.
- Cue commands reach the engine through one ordered stream, so the loop always lets go
  before the connect cue. Cues alternate between two players so one never waits for or
  cuts off another; an interruption resumes the loop if the call is still connecting.
- The hang-up tail plays for the cue plus 80 ms (`endTailWait(for:)`); the haptics end
  250 ms after it, once their glide has followed the cue down. `VoiceCallCueTests` pins
  Wisp's lengths and peaks, the loop seam and the tool mapping.

## Haptics

- The call's own cues (`VoiceHapticDesign`, Core Haptics synced to its sounds) are
  separate from the app vocabulary. `VoiceCallHaptic.fallback` gives the UIKit stand-ins
  (start `.confirm`, connect `.success`, end `.cancel`).
- End plays `.cancel` at the press (`VoiceFeature.Action.endPressed`); the agent's
  goodbye and the Live Activity send `endTapped`, which plays only the call's cue. The
  landing cue skips when within `VoiceHapticDesign.minimumGap` of the press or when it
  would repeat the same stand-in. `VoiceFeatureTests`.

## Browser pages

- With the in-app browser open, the call hears the page via
  `VoiceFeature.Action.viewingChanged`, debounced 0.6 s, never on scroll;
  `VoiceInstructions` names it and GPT-Live gets a short update.

## When the user can't see the screen

A call assumes the user is **not** looking at the screen: they may be walking, driving, or
juggling several things at once (Ryan, Nov 19). Only when they've said this call that
they're looking, with the app in front, does anything treat the screen as seen
(`VoiceScreenVisibility`, `VoiceFeature.State.screenVisibility`: `.visible`, `.notLooking`,
the default, and `.appHidden`). Ryan's call (Nov 17): every request said “The user is
viewing session …” with the phone locked, and again after he said he wasn't looking, so
answers pointed at a screen nobody saw instead of describing what changed.

- **The app isn't in front.** `AppFeature` sends the call `appVisibilityChanged` when the app
  goes to the background (the phone locks, another app comes up) and when it's back
  (`isInForeground`, scene phase not `.background`), only on a change, and for a call that
  starts in the background too (`callIsOutOfSight`). A glance at Control Center doesn't count.
  In the background the user never sees the screen, whatever they said.
- **The user says they're looking.** The built-in delegator has `set_user_looking`
  (`looking: true` when they say they're looking, `false` when they say they've stopped). It
  sets `userLooking`, reducer-owned, for the rest of the call; a new call (`startCall`, Rejoin
  included) starts not looking and an ended call ignores it. GPT-Live's instructions tell it to
  delegate “I'm looking now” (and “I've stopped”) so the delegator hears it.
- **The voice model.** Every engine's prompt (`VoiceInstructions.buildLive`, `build`) has a
  **Screen policy**: by default assume the user isn't looking, speak so they never need to
  look (name the session a result comes from, results in words, short and clear, never “as
  you can see”), and refer to the screen only once told they're looking (`screenAwayPolicy`;
  `screenLookingPolicy` while `Context.userSeesScreen`). A line says the user may run several
  things at once: keep track of which session each request and result belongs to and name
  it, and a switch the user makes themselves needs no mention (`multitaskPolicy`).
  When whether they see the screen changes on a live call, GPT-Live (and Gemini Live) gets a
  short `Screen update: …` delta (`VoiceInstructions.screenUpdate`) and Realtime and Grok
  new instructions, on their own cancel ID so they never drop a move's update; the app going
  to the background or front while the user never said they're looking sends nothing. A move
  the user made is never mentioned, looking or not: they picked the session, though it doesn't
  mark them as looking (`buildRetarget`).
- **The delegators.** Unless the user sees the screen, the request header
  (`ReplyWatch.statusSummary`) says “The call is attached to session …” instead of “The user
  is viewing session …”, adds why (“Assume the user isn't looking at the screen (they haven't
  said they are)” or “can't see the screen right now (the phone is locked …)”), and asks for
  sessions by name and results in words (what changed, the key lines, counts). The OpenCode
  Session Delegator's `[iPhone context]` line says “Call on session …” with the same note
  (“Viewing session …” only while seen), so it goes out again when that changes; its
  `[Voice call active]` block says to assume the user isn't looking unless the line says
  “Viewing” or they say so (it has no `set_user_looking`: its phone tools come from the
  server's plugin). On Server Voice, where the delegator reads what the app shows from its
  instructions, each change sends `session.update` with new delegator instructions; a
  phone-key call's delegator reads it with each request. `VoiceFeatureTests+Visibility`,
  `VoiceSessionMoveTests`.

## Voice Provider, Server Voice and Gemini Live (OC-440)

Calls can run on a server's API keys (Server Voice): the server brokers the session
through `POST /api/experimental/voice/session` (in opencode since v2.0.32), so the phone
needs no key, and Gemini Live is a provider beside OpenAI. This shipped for everyone on
2026-11-07; the old `serverVoice` experiment's switch and its phone-key-only off path are
gone, and a saved `experimental-server-voice` key is cleared at launch
(`ExperimentalFeature.retiredKeys`). A server without the route reads **Update OpenCode**,
and Automatic falls back to the phone's key.

- **Settings › Voice › Voice Provider** (t381, `VoiceProviderPage.swift`) is one row, **Voice Provider · <provider> on <place> · <state>** (“OpenAI on My Mac · Ready”), above Model and hidden for Grok, which keeps its xAI key row. It opens the provider's page: its tile, name, place and state; **Choose Automatically**; **Other Providers** (each ready one with **Use**, then **Your OpenAI Account** with **Set Up** until this iPhone has a key, then “N Not Available” with each server's state). The phone's key appears only on **Your OpenAI Account** (`VoiceKeyEditor`), which adds **Use for Calls**; while the phone takes calls, the provider page links to it as **API Key**. The Model row drops the vendor name the provider already shows.
- The choice is `VoiceServerChoice`, stored in `voice-server`: **Automatic** (`""`, the default, so older stored values read as Automatic), a server picked by its address-free `server_id` (`VoiceDelegatorWorkspace.serverID`), or This iPhone (`phone`). Picking the connected server stores that server's own ID, so the pick stays with it after switching servers; a `connected` pin from an earlier build becomes the connected server's ID the first time it's read (`pinningConnected`). Picking the connected server's OpenAI or Gemini Live provider is a pick too.
- **States** (`VoiceProviderState`), read only from what servers already report: **Ready** (the models list has an `available` model for the call), **No key** (listed, none available), **Update OpenCode** (no `POST /api/experimental/voice/session`, or no models list: a 404), **Offline** (the models request got no answer). A server that brokers calls but returns an empty list can't say: no state shows, and it isn't listed under Not Available. This iPhone is Ready with a key, else No key. Settings asks the connected server each time Voice opens, and the other saved servers each time the Voice Provider page opens (`checkVoiceServers`, `providerPageAppeared`), so a sleeping server isn't asked unless the page that lists it is open; Home asks the connected server whenever it checks support while Automatic (`HomeSettingsFeature.checkServerVoiceSupport`). Answers live in memory (`voiceModelsByServer`, `VoiceModelsCache`). A reconnect forgets the connected server's answer, whatever it was (it may have been set up or updated since), and an answer asked before the reconnect is dropped when it lands (`voiceModelsEpochs`).
- **Automatic** (`VoicePick.resolve`) takes the first that can place the call: the connected server while it's ready or not known otherwise, then this iPhone's key, then another saved server that's ready (known once the Voice Provider page has asked it), else the connected server (whose failure says why). A call that finds its automatic server too old as it starts moves on (`moveOn`): the next ready server, else the phone's key. A pick never moves; a pick no longer saved reads as Automatic. `VoiceProviderTests`, `VoiceServerPickerTests`.
- **Asking before a call** (`VoiceFeature.startCall`, `callModelsLoaded`): a call whose broker hasn't said what it holds yet (no models answer since launch or its last reconnect, or the last ask got no answer) asks `GET /api/experimental/voice/models` once first, alongside the support probe, with a 5 s request timeout (`ServerVoiceModels.timeout`, one try, no retries), and records the answer like Settings does. It never reads “not known yet” as “no key”: listed with the call's model available, the call starts (its tile now says who runs it, OpenAI or OpenCode); listed without it, Automatic moves on as above and a pick fails with “<server> doesn’t have a key for voice calls.” (`ServerVoiceError.missingKeyNotice`) without a session. Only that counts as no key. A 404 or an empty list (a server that predates the list) and no answer (past the timeout, another status, a body it can't read) can't say, so the call tries the session as it did before calls asked, and the session's own failure, if any, says why (Dan, v0.523.1: calls stopped where the models list didn't answer). A call whose broker's answer is already known asks nothing. Jay, v0.520.0: a call right after launch said AirMini had no key, then worked after a reopen. `VoiceColdStartTests`.
- Since Server Voice shipped for everyone, someone with an OpenAI key on the phone and a server with its own key calls through the server by default (Automatic tries the connected server first) unless they pick **Your OpenAI Account** › **Use for Calls** (This iPhone). Before, with the experiment off, that phone always used its own key. Automatic's order was kept on purpose (Adam, 2026-11-07).
- **Calls:** nothing sits above the call bar while a call connects (Kit, 2026-11-12 and 2026-11-26: the “Connecting via <place>…” capsule is gone for good); the orb's motion shows it, and the bar's accessibility value reads “Connecting…”. `callPlace` still names the server for the failure card. A failed call shows **Couldn’t Start Call**, the provider's tile, one sentence and one fix (`VoiceCallDiagnosis`): **Set Up on iPhone** (Your OpenAI Account), **Choose Provider** (the provider page) or **Update OpenCode** (opencode.ai/download). A server's failure never offers the phone's key. Grok calls, which only run on the phone's xAI key, keep the plain card: **Couldn’t Connect Voice** with the error as it came, **Check API Key** (Settings › Voice, where the xAI key row is) and **Try Again**.
- `VoiceBroker` resolves the choice for Settings, Home, the session and a call's start. Only the broker moves: the support probe and cache, and the session config's `serverVoice`. The call's target, transcript context, delegator tools and phone-key path stay on the call's own server.
- `ServerVoiceClient` checks whether the broker offers `POST /api/experimental/voice/session` (via `/openapi.json` or a 404 on the route). Transport errors leave support `.unknown`, event-stream reconnects (`HomeFeature` / `SessionFeature`) clear cached support, and starting a call probes once whenever support is not `.supported`. Support is kept per server, so a call's knowledge of one broker never stands in for another's.
- When the broker does not support the route yet, the Voice Provider row reads **Update OpenCode** and a call's card says “<server> needs a newer OpenCode for voice calls.” (`ServerVoiceError.unsupportedServerNotice` reads “This server needs a newer OpenCode for voice calls”). Automatic OpenAI falls back to the phone key; Grok calls show no unrelated server error.
- When the server supports `POST /api/experimental/voice/session`, voice calls negotiate their WebRTC SDP answer or ephemeral WebSocket token through the server (`{ model, session, transport }` → `{ data: { transport } }`) without needing an API key on the phone. Server errors map onto `"Couldn’t start voice: <server message>"` (for example, `"Couldn’t start voice: Voice needs an OpenAI API key on the server…"`).
- A GPT-Live call through the server runs **Built-in** delegation on the server's key by default: its `session` asks for Responses delegation (`delegation: { type: "responses", responses: { model, instructions, tools, reasoning } }`), the server passes it through, and the phone runs the delegator's tool calls. When **OpenCode Session Delegator** (experimental `voiceSessionDelegator`) chooses an OpenCode session instead, the call sends `delegation: { type: "client" }` and steers that OpenCode session from the phone without needing a phone OpenAI key (falling back to **Built-in** for that call if a broker rejects client delegation at session start). Calls on the phone's own key keep client delegation for both modes. See voice-gpt-live.md, Delegator.
- Gemini Live (`ServerVoiceProvider`) is a provider on the page beside OpenAI; Model hides for it. While the server holds the key the footer says calls use the server's key (`VoiceKeySource.server`). A broker whose models list the call's model with provider `opencode` starts it through its OpenCode Console connection (anomalyco/opencode#58567): the provider reads **OpenCode on <place>** and the footer says calls are billed to the server's OpenCode Console workspace (`VoiceKeySource.openCode`). No Google API key is stored on the phone; Gemini Live credentials come exclusively from the server's single-use ephemeral token (`BidiGenerateContentConstrained`).
- `GeminiLiveClient` and `GeminiCallCoordinator` speak Google's Live WebSocket protocol (`setup` with system instructions, voice config, audio transcription, and `delegate` / `end_voice_session` function declarations using `parametersJsonSchema`; 24 kHz → 16 kHz PCM16 mic downsampling via `GeminiPCMResampler`; 24 kHz PCM16 output audio; `interrupted` barge-in; input/output transcriptions; and `toolCall` / `toolResponse`), reusing `VoiceSessionCoordinator` and `VoiceAudioClient`.
