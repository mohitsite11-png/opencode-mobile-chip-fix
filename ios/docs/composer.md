# Composer

Dictation's recording and adaptive hold share one `AudioSessionOwner` holder.
Press generations still guard dictation state and preferences, but do not revoke
a live call's activation. Releasing dictation cannot deactivate a call or player.

The composer and everything that grows out of it: attachments, camera, dictation,
the model picker, pending requests, drafts, sending, Stop, pasted text, and
background work. Read before touching `SessionView`'s composer, `ComposerLayout`,
`OpenCode/Composer/ModelPicker/`, `RequestAnswer.swift`, `PromptOutbox`, or `PastedText`.

## Shape

The Plus menu's external host releases touch ownership as soon as it closes,
before checking layout geometry. A detached anchor or photo-sheet handoff retires
the host even without a source scene; a closed menu with zero-width geometry
retires too. These paths log content-free `transcript_touch_recovered` reasons.
`PlusMenuTouchLifetimeTests` guards against leaving a full-screen interceptor
after these lifecycle changes.

The safe-area composer's observation scope is separate from `SessionView.body`:
attachment reservations and photo-flight visibility invalidate the composer, not
the whole session. Photo-sheet geometry/focus bookkeeping lives in an observable
presentation object read inside those scopes, rather than root `@State`; the menu
dismiss overlay has its own scope too. A flight batch publishes its hidden IDs once. Morph generations
are cancellation tokens, not observed layout state. The drawn-photo lab fixture
renders and encodes on the concurrent executor, like the real PhotoKit client.
Add from the photo sheet reserves the attachment slots and flies each selected
tile into its thumbnail as the sheet folds (`PhotoFlight.swift`, sources reported
by `PlusPhotoTile`), the same immediate flight path as the recent-photo peek.
Full-image loading and encoding run concurrently with the flight, once per pick:
picking a tile loads nothing beyond its thumbnail. (A batch that
waited for the fold to land, with no flights, removed the flight Kit asked for.)
`ComposerGlassHandoff.swift` owns the composer's glass/opacity handoff.

Delivery diagnostics share one random operation identity across the outbox's
manual retries, including a held send's Retry, without changing delivery state,
message IDs, ordering or timing. Each real HTTP task keeps a separate request
ID. Session creation/model/POST/reconciliation within one try do not invent
extra attempts; the identity is observational only (network-resilience.md).

- The composer capsule is one 28 pt glass shape (`composerCapsule`, glassed by
  `composerSurface(…)`). The request dock, a call's rows, and the model list all
  happen inside it.
- Anything that transforms the composer takes its glass and never drops it. To grow
  it, pass a `ComposerExpansion`: the same shape grows up from the bar, drawn above
  the capsule's frame so the session's insets never move; content is laid out once at
  the open height and revealed from the bar up. Never fade the capsule out for a
  second glass, swap shapes, or let coverage hit zero mid-transition.
- A panel floating over the composer (the level panel, the attachment menu) is a
  second glass over a `ProgressiveBlur`, never glass laid straight on the composer's.
- Accessories are one family: 34 pt glass pills in 44 pt targets above the composer
  (glyph and title, no chevron). Background work leads; a call's status pill
  (`VoiceCallStatusCapsule`, docs/voice.md), pending messages, then Jump to latest trail
  on one row, the last ending on the composer glass's trailing edge; they stack only when
  the pills at full width overflow the row (p551). Jump to latest never decides that: it joins the row when there's
  room for its slot too (open only while it shows), and otherwise floats above the
  rows' trailing end, clear of every pill. Stacked, the same holds for the queued
  pill's row: the label stays whole (`ComposerPillRows`, `ComposerPillRowsFitTests`).
  The pill rows are part of the transcript's bottom inset; a lone
  jump button floats in that row's place and never changes insets. Full-width
  `ComposerBanner`s and the request dock take the composer's place on its glass.
- The resting composer sits 20 pt off the screen's edge on a home-indicator phone
  (`bottomGap` −14 on the 34 pt safe area, the same as its side margin), its pills
  6 pt above it (`pillGap`, 11 pt glass to glass), and stacked pill rows the same
  apart. Read the gap through `ComposerTunables.restingBottomGap(windowBottom:)`:
  where there's no home indicator it stops at the screen's edge, and in Catch Up's
  card, which ignores the window's safe area and keeps 12 pt below the composer, it
  stays at 0 (`SessionView.composerSafeBottom`); opening the card lands the composer
  at the session's resting gap (`CatchUpMetrics.composerLandingTop`). Bottom Spacing
  presets: Today, Previous (34 pt, 10), Tight (16 pt, 4).
- Expanded composer top padding and programmatic draft text (`store.draft` from Quote, Share,
  dictation, or restored drafts) are synchronized in `ComposerTextInput.sizeThatFits` before
  measuring (`syncMeasuredState`) so the first layout pass of expand, collapse, or programmatic
  focus already measures the current text and top inset instead of jumping a frame later.
  `ComposerTextInput.currentText` reads the live reducer draft for this sync: a
  SwiftUI binding/layout snapshot can still contain the text from before the last
  keystroke. During the delegate's edit publication, measurement leaves UIKit's
  text alone. Autocomplete observations style and position chips but never assign
  draft text; `syncMeasuredState` is the single write-back path and skips equal
   text. A genuine replacement follows the enabled autocomplete bridge's caret
   (`nil` explicitly means the end); dictated words clear its old caret so typing
   resumes after the insertion. Without a bridge, it preserves the focused selection,
   clamped in UTF-16, unless `composerFocusRequest` requests the end (Quote/restore);
   an unfocused field follows the end as before. Regression:
  `ComposerTextSyncTests.replacingAMiddleWordSurvivesALaggingLayoutSnapshot` (#207).
  The expanded top inset (`ComposerTextInput.expandedTopInset`, scaled by the row's expansion
  through `KeyboardDrivenTextInset`) sits inside the text view's `textContainerInset`, and
  `ComposerLayout.linesHeight` takes the same share back out, so an overflowing draft scrolls up
  to the glass's edge rather than clipping 16 pt below it.
  `ImagePasteTextView.applyScrollConfiguration(overflows:)` enables `isScrollEnabled`, `bounces`,
  and `showsVerticalScrollIndicator` (with `alwaysBounceVertical = false`) only when the measured
  text exceeds the ceiling-rounded line cap (`overflows`), so an empty or short draft never rubber-bands
  or flashes a vertical scroll indicator on a swipe; once text crosses the cap, `followsCaret`
  keeps the caret in view as scrolling turns on.
- A typed or deleted line grows or shrinks the field on a short spring
  (`composer.lines.grow`, 0.28 s, no bounce): `ComposerTextInput.Coordinator.textViewDidChange`
  sets the text inside `withAnimation` when the fitted height changes, so the next keystroke
  retargets it with its velocity, and the list rides the composer's drawn top
  (docs/transcript.md, "Bottom chrome moves as one"). While the field is shorter or taller
  than its text, `ImagePasteTextView` holds the text to its bottom (`holdLineGrowth`), so the
  caret's line stays put and no line is clipped at the bottom, except that growing never
  lifts the caret's own line under the top edge (a word wrapping off an earlier line): the
  lines below pass under the bottom edge instead. Reduce Motion, a Return that sends, and a
  field with no window change it in one frame.
- Programmatic text takes the same path: an update that arrives inside an animation
  (`configure(animatesHeight:)`) holds the text the same way (`beginLineGrowth`). A send
  clears a multiline draft inside a critical spring quicker than the list's arrival glide
  (`ImagePasteTextView.sendShrinkAnimation`, ω = `composer.lines.sendShrinkSpeed`, default 1.25,
  × `BottomSpring.arrivalOmega`).
  Both start in the send's update and the glide aims at the bottom the composer leaves, so
  the composer lands first and the bubble lands once: a slower shrink let the glide land and
  then pulled the bubble back down 1.7–2 pt (`SessionLabTests/testSendFliesIntoItsBubbleInOneMotion`,
  `MotionAuditTests/testSendingAMultilineDraft`). Reduce Motion clears it at once.
- **Keystrokes and keyboard frames stay cheap** (`SessionViewInvalidationTests`):
  - A keystroke is one action, `.autocomplete(.textEdited(text, caret:))`, carrying the caret
    only when the edit left it somewhere the draft's change doesn't account for
    (`ComposerAutocompleteTextBridge.caretUpdateAfterEdit`); `SessionFeature+Bindings`
    runs the binding's work (`draftEdited`) and then `caretChanged`'s in that one pass.
  - Nothing around the field observes `draft`: the composer reads `draftShape` (empty,
    blank), which changes only as the first character comes or the last goes, and
    `hasPromptContent` uses it too. `ComposerTextInput` reads the draft in its own update,
    the return-key watch is a modifier of its own (`ComposerDraftWatch`), and `requestBar`
    reads the draft only while answering. Typing characters 2 to 50 runs neither
    `SessionView`'s body nor the composer's.
  - The keystroke's pass only writes `autocomplete`, `dictation` and `requestDock` when
    something in them changes. TCA's `_modify` accessor notifies observers of an
    `@ObservableState` property on any in-place mutation, equal or not (its setter
    checks `Equatable`; `_modify` doesn't): a no-op `closePopover()` or `&state.dictation`
    redrew the composer every key. Test this path with the real reducer, not a stub.
  - The bridge leaves the text storage alone while nothing is styled (no open trigger, no
    chips) and nothing changed since the last pass (font, appearance, text set in code);
    typed text takes the typing attributes. A trigger or chip, or the pass after one, still
    rewrites the whole draft once.
  - `ImagePasteTextView.sizeThatFits` keeps its answer for the text, width, insets, font and
    styling generation, so a keystroke runs TextKit once however many callers ask (line
    growth, the layout, the tail). `configure` invalidates the field's size only when its
    fitted height or overflow changed.
  - The composer's frame and readable column for the resting orb's room live in
    `OrbClearanceGeometry`, read only by the `OrbClearancePadding` and `OrbClearanceLift`
    leaves (and only during a call), never by `SessionView`, so the composer riding the
    keyboard doesn't redraw the screen.
  - The + menu's Paste row follows `AttachmentMenuPress.pasteboardHasImages`, read as +
    is touched or the menu opens and as the pasteboard changes or the app comes back
    (`PasteboardClient.imageAvailability`), never while the session draws; the Camera row
    asks once per launch (`AttachmentMenuItem.cameraAvailable`). The session screen's
    Tunables register in a leaf (`SessionTunablesRegistration`), not on every body.
- Focusing or unfocusing—whether by tapping the field, swiping up on the unfocused composer
  (`ComposerSwipeDown.shouldFocusKeyboard`, `ComposerTunables.swipeUpDistance`/`swipeUpVelocity` →
  `SessionFeature.Action.composerSwipedUp`, which plays `.tap` and bumps `composerFocusRequest`), or
  programmatically via `composerFocusRequest`/`focusComposer()`—grows and collapses the composer capsule continuously
  (`ComposerKeyboardProgress`). The public keyboard layout guide lands on its end frame at
  once while UIKit animates the keys out of process, so an animated keyboard change
  (`keyboardWillChangeFrame` with a duration) moves progress to its end on the keyboard's own
  curve (`DockedKeyboard.animation`); sampling the guide frame by frame follows a finger-driven
  keyboard. With the row at rest, the field not asking for the keys and no keyboard on screen
  (a launch, a session appearing, the app coming back), sampling stops on its first frame instead
  of waiting 30 frames; any move of the guide wakes it again. A docked keyboard's unanimated height change (the Steer/Queue menu hiding the
  predictive bar, and showing it again: `keyboardWillChangeFrame` with no duration) snaps the
  keys, so the composer keeps its drawn top that frame and glides after them on
  `composer.lines.grow`, carrying its speed into another step (`ComposerKeyboardStep`). UIKit
  posts that change again each time its keyboard-tracking window lays out, which the glide
  causes every frame, so a notification whose end frame the keys already reached never seeds
  the hold, and the hold stays within one step's 80 pt (`ComposerKeyboardStepSeeds`); the
  list rides the composer's height (`DockedKeyboard.unanimatedStep`,
  `SessionLabTests/testSteeringIsSmooth` queued). The row starts opening on the frame focus lands (`ComposerKeyboardMorph.focusProgress`
  on `DockedKeyboard.focusAnimation`), not after the keys report their first frame. A draft, panel or attachment holding the row open (`pinned`) opens and lets go on the
  same curve, or at once when the keyboard is already up (OC-520). `KeyboardDrivenComposerLayout`
  interpolates height and control placement from that one progress value. On the keyboard's own
  progress, like the gap above the keys, `ComposerKeyboardSpacing` narrows the composer area's side
  margins from `composer.spacing.horizontalMargin` (20 pt) to `keyboardHorizontalMargin` (8 pt, the
  keyboard gap), so the focused composer is wider with a small, even margin around it. Catch Up's card
  keeps its concentric clearance, and a hardware keyboard (no keys on screen) leaves the margins at rest.
  The placeholder retains its leading anchor; +, mic and Send/Stop
  keep their view identities. The placeholder
  hides without animation when `store.draft` becomes non-empty so programmatic text inserts never
  cross-fade `"Message"` over the new text. The bottom accessory row (model chip, thinking-level
  control) stays mounted at full row width and follows `ComposerKeyboardReveal`: opacity,
  6 pt travel and 3 pt blur come from the same progress, reversing immediately with the keyboard.
  The mic stays beside Send/Stop in both layouts. Hidden model controls leave hit testing and
  accessibility, and once collapsed and settled they unmount, so VoiceOver and UI tests can't
  find them. Only small layout/effect nodes observe display frames, not the session body.
  The reveal interpolates its opacity, travel and blur frame by frame (an `Animatable`
  effect), so controls mounted by an animated change (Quote's focus request, a draft holding
  the row) rise their 6 pt as they fade in. While the card leaves the keyboard out
  (`DrawerKeyboardHold.excludesKeyboard`: drawer search's keys, or keys leaving for another
  session) progress holds at 0 and drops there in the same frame as the card. In the
  background progress holds where it was, so keys that leave and come back with the app don't
  collapse and reopen the row under the transcript; `didBecomeActive` resyncs it. A transcript
  drag takes the keys down from the composer's top edge (`ComposerKeyboardDismissal` sets the
  layout guide's `keyboardDismissPadding` to the composer's height) and the row follows it
  frame by frame. A swipe down on the composer itself uses the threshold gesture
  (`ComposerSwipeDown`), so the keyboard falls on its own curve and the transcript rides it in
  lock-step; an overflowing draft scrolls first and dismisses from its first line. Neither
  swipe acts while the person is selecting text (`ComposerSwipeDown.textOwnsDrag`, decided once
  at `BackSwipeRules.decisionDistance` and sticky): a drag that starts on or within
  `selectionHandleReach` of the selection or its handles, one that rested first
  (`yieldsToHold`, the loupe), or one the text view's own gestures began on belongs to the
  text. The UIKit pan (`ComposerSwipePanRecognizer`) and both SwiftUI swipes
  (`ComposerSwipeOwnership.yields(textClaims:)`, `composerSelectionClaims`) read the same claim;
  a quick swipe with nothing selected keeps its thresholds and haptics
  (`ComposerTextSelectionLabTests`, `ComposerTextSelectionSwipeTests`). Expanded, the space
  between the text and the control row is the text's: the model and agent chips lower their
  44 pt targets by `innerVertical` to the glass's bottom edge (`ComposerLayout.pickerTargetDrop`,
  `openCodeTapTarget(lowered:)`; the agent chip, a `Menu`, offsets the whole menu down and its
  ink back up, since a menu takes touches across its label's frame), and the field reaches down
  across the row gap and the band the chips left with a clear view that takes the tap itself
  (`composerTextReach`) and runs the composer's tap (`composerTapped`), so a tap there focuses
  it. A bare shape there still lost the touch to the chip: SwiftUI gives a touch near a button
  to it unless the view under the finger has a gesture of its own. It isn't a `Button`, so
  VoiceOver and XCTest see no extra control.
  The gap belonged only to the composer's background tap, which loses to any nearby control:
  SwiftUI hit-tests a cloud of points around a touch, and taps aimed at the text opened the
  model picker (`ComposerTapZoneLabTests`). Only the chips move their targets: they're bare
  text with no visible edge, while +, the mic, Send and Stop are faces whose targets stay on
  what you see. A double tap on the text selects a word even when its second tap drifts into
  the row gap or the model chip's target under the last line. A chip tap, or the composer's
  own tap in the gap, selects the word under the first tap instead of opening the picker or
  only focusing (`ImagePasteTextView.takesDoubleTap`, `ComposerDoubleTapLabTests`) only when both
  are finger taps (never a pointer click or accessibility activation), the first was a quick
  tap on the last visible line (`ComposerTapObserver`; taps on inline autocomplete chips don't
  count), the second began within 0.4 s, within 30 pt across and up to 34 pt below the text
  (`ComposerWindowTouchObserver`), and the text and caret are still what that tap left. Typing,
  model panels and attachments retain the expanded row. Under Reduce Motion the layout switches
  once, a run-loop turn after focus so UIKit's keyboard animation doesn't carry it, and model
  controls cross-fade on `Motion.reduced` without travel/blur, staying mounted until that
  fade is removed. Travel and blur are tunable under `composer.keyboard.*`. `PlusMenuLabTests/testKeyboardMorphTracksInteractiveDrag` records slow
  partial/full drags, rapid swipes, 120 ms responder reversals and an attached photo; set
  `KEYBOARD_MORPH_REDUCED=1` for Reduce Motion. `-lab-keyboard-morph` adds explicit MotionXRay
  capture boundaries and per-frame keyboard/control geometry (no message contents).
  `ComposerFocusLabTests` (`-lab-focus-trace`, `ComposerFocusTrace`, `scripts/focus-trace.py`)
  counts each control's one-frame jumps per moment: focus, swipe down and up, a transcript drag,
  quick toggles, the drawer, an attachment, Add Photos' keyboard return and Reduce Motion.
- Align visible glyphs and text, not just hit frames.
- Optical insets (OC-477): a glyph in a rounded shape reads as centred where its blurred
  ink's mass sits, not where its box does (the blur test). In a capsule's end that point
  sits on the end-cap's centre (x = radius, y = height / 2), within 0.5 pt, and no ink comes
  more than 2 pt nearer the curve than the glyph sits to the top edge. At rest the + sits on
  it with no nudge (`composer.controls.plusInkOffset`, 0; the expanded text starts on its
  line, `composer.spacing.expandedTextLeading`, 11). The trailing mic is centred across as
  shipped and lifted 1 pt, since its stand and base weigh it low
  (`composer.controls.micInkRise`). The background-work capsule's glyph frame starts
  8.25 pt in (`composer.backgroundWork.glyphLeading`). Every pill's label ends 14 pt from
  its trailing edge (`composer.spacing.pillTrailing`). The shell glyph is the
  subagent orb's disc with a centred `>` and no cursor, so with both running the pill shows
  two matched discs, 4 pt apart (`pairGap`); each disc drops ⅓ pt (`orbGlyphNudgeY`). Its count drops ⅓ pt so the digits' ink centres
  (`composer.backgroundWork.countNudge`). The queued pill (`ComposerPillContent`) starts its
  glyph frame 8 pt in (`composer.spacing.pillGlyphLeading`), drops the speech bubble 1 pt
  (its tail weighs little; `composer.spacing.queuedGlyphDrop`) and caps it at Extra Large
  text so it never outgrows the 34 pt capsule's round end. Both pills put 5 pt between
  glyph and label (`composer.spacing.pillGlyphGap`).
  `OpticalInsetLabTests/testComposerAndCapsuleGlyphsSitEquallyInsetAtRest` and
  `testPillGlyphsSitEquallyInsetAtRest` measure each from screenshots in dark, light and
  Accessibility M and write crops with the centroid (dot), the end-cap centre (crosshair)
  and the ink nearest the curve; `testSurveyComposerGlyphInsets` and
  `testSurveyAppGlyphInsets` write the rest of the app (header, drawer, request bar, pills,
  chips, Session sheet) to `OPTICAL_INSETS_OUT`, else
  `.lab-output/optical-insets/`. `scripts/inset-audit.sh` runs the gate in a lease (the
  ship script runs it on the mini); pass test names to run the surveys instead.

## Trailing control

- The composer never offers a call, Voice set up or not: calling isn't a composer
  action, dictation is (Ryan, Simon and Sebastian, #mooey). Calls start from the
  drawer's Call button ([drawer-and-settings.md](drawer-and-settings.md)), Siri,
  controls and the quick action (voice.md). `ComposerControls.make` has no call
  control:
  - Empty and idle: a dimmed Send in its slot with dictation beside it (the layout
    people without Voice always had); typing lights the same Send in place.
  - During a run: mic · Stop, Stop in Send's place. Typing swaps Send in.
  - Dictating: the recording's controls.
- Stop only ever stops, on a tap (`ComposerStopButton`; a press held past
  `ComposerCallPress.tapWindow` does nothing on release, so a resting thumb can't
  stop a run). It has no hold and no second VoiceOver action.
- The Send/Stop circle scales with Dynamic Type and the tuned diameter, but the
  final size never exceeds its 44 pt slot (`ComposerControlLabel`): at accessibility
  sizes a larger circle spilled out of the composer, where taps below the bar missed
  (OC-366). The thinking-level control's target is at least 44 pt wide, its glyph on the
  leading edge beside the model.
- Send steers by default. Return inserts a new line and uses the `.default` keyboard
  key. **Return Key Sends** in Settings under **Composer** (`@Shared(.returnKeySends)`,
  off by default for everyone, independent of experiments) opts into sending with
  Return and the `.send` keyboard key. Saved choices are preserved. On a hardware keyboard, `⌘↩`
  always sends when sending is ready and dictation is idle, `⇧↩` always inserts a new line,
  and plain `↩` follows the setting);
  preserve inbox delivery modes (steering and queued share the menu's glyphs). During a
  run, Send is a native `Menu` with a primary action (tap steers; hold offers Steer and
  Queue). Never use `.contextMenu` here: it loses its press when the run redraws the
  composer. The choice is one-shot.
- The queued pill's count rolls (`RollingNumber`). A rolling title lays out at the width
  `Text` would take, rounded up to the pixel grid: a fractional width lost its last
  fraction when the row snapped the frame, and the title fell back to plain text that
  truncated (“2 queu…”, OC-355). `RollingNumberTests` pins it at default, large and
  accessibility sizes with Bold Text.

## Attachment menu

- + opens the Plus Menu below (OC-354; the older menu above the composer is gone). The
  + turns 45° into a × labelled Close. Nothing covers the composer, so the × stays
  reachable.
- Rows: Camera, Photos, Files (when the server takes uploads), Location (one at a time),
  Paste (when the pasteboard has an image). Tap opens; touch-and-hold (`composer.plusMenu.holdDuration`,
  or move) opens under the finger, slide highlights, release chooses. Releasing away
  leaves it open; back on the × closes. Paste takes taps only.
- **Paste** is a real `UIPasteControl` so it never raises the paste alert. It's only
  trusted at full opacity, unmasked, at the touched size, legible, with the target's
  `pasteConfiguration` set before assignment. So the row is the control covered by an
  opaque fill matched to the glass (`SystemPasteControl.glass`), with the cover hidden
  from accessibility. `testPasteRowPastesAnotherAppsImageWithoutTheAlert`.
- Haptics (`AttachmentMenuPress`): `.tap` on open, `.selection` per row reached, `.tap`
  on release-choose, nothing on close.
- The + and a held mic are `excludedFromDrawerPan(isEnabled:)`, so a sideways drag
  starting there never moves the session card. Starting dictation closes the menu.
- The menu's rows live in `AttachmentMenuRows`; `AttachmentMenuMeasure` draws nothing and
  publishes the anchor the glass grows from (`AttachmentMenuAnchors.seed`) and each row's
  resting frame (`AttachmentMenuAnchors.rows`), so a slide from + never depends on the
  glass mid-flight.
- **Location** (`SharedLocation.swift`, `ComposerLocationAttachment`): choosing Location
  mounts one unified `220 × (72 + compactFooterHeight)` card in `pendingAttachmentsRow`
   via `PresenceGate` (`composer.attachments.resize` for entrance and removal)
  and `ComposerFoldLayout(isFolded:attachmentRevealProgress:)`, keeping `.location` in the
  closing menu's row list while the menu shrinks. `ComposerAttachmentsFeature` prefetches
  the `220 × 72` compact map snapshot (`LocationClient.prefetchCompactSnapshot`, bounded at
  `1.2 s` so slow tiles fall back to async in-card loading without holding `"Finding
  Location…"`) before emitting `.locationResponse(.success)`, and
  `ComposerLocationAttachment` reveals the resolved `SharedLocationCard` in place over
  `"Finding Location…"` with `MotionBlurReveal` (pure opacity cross-fade under Reduce
  Motion) so the card enters once without a second pop or height snap
   (`LocationAttachmentTrace`, `SharedLocationTests`,
   `PlusMenuLabTests/testLocationAttachmentPresentsOnceSmoothlyWithoutADoublePop`).
   The gate's final retirement retains the close animation so removing the last location
   also collapses the message/control row smoothly, rather than snapping after the card fades.

### Plus Menu (OC-354)

- Outside taps are modal: the header, transcript and uncovered composer dismiss
  the panel without activating controls beneath it. The keyboard-hosted menu also
  installs an app-window scrim; Photos has an explicit clear target even with dim
  and blur set to zero. Outside dismissal does not restore composer focus.
- The menu grows out of the + on `Motion.panelOpen` and collapses back into it like
  ChatGPT's on `Motion.panelClose` (`AttachmentMenuMotion`), the glass and rows
  shrinking while the rows fade, past the + frame to `composer.plusMenu.collapseEnd`
  (a quarter of it, about 9 pt) at the glyph's centre. Once the fold has logically
  arrived (`completionCriteria: .logicallyComplete`, not a timer) the glass is removed
  with `.glassEffectTransition(.materialize)` on `Motion.microOut` and the host retires
  when that's removed. Glass ignores opacity, so removing it at the + frame's size read
  as a pop (Kit: “it still does pop out instead of fading”); at 9 pt it vanishes under
  the + as that pops back (`AttachmentPickerButton`'s `PlusPop`): hidden for the first
  `PlusMenuTunables.plusPopLead` (0.65) of the fold, then it fades in on `Motion.swap`
  and springs from `plusPop` (0.8) on `Motion.microIn`. Choosing a row closes the same way. If the
  keyboard leaves mid-collapse (Camera, Files), the host moves from the keyboard's
  window to its own window first, so the collapse isn't torn down with it. The rows sit
  above that glass's container, so it never samples them. Photo badges preview on
  press and revert if scrolling cancels the tap. Selection changes only overlays,
  never the tile's layout animation; the order badge and dim switch on the frame of
  the tap (`.animation(nil)`), never on the release's fade. Badge size, inset and dim are Plus Menu Tunables.
- Add folds toward the + above the returning keyboard, using the saved composer
  foot rather than its keyboard-down position. Moving photo/menu geometry is read
  within its own view boundary so it does not invalidate the whole session.
  Sheet Add, like the recent-photo peek, reserves slots at once and flies each
  selected tile into its thumbnail during the fold. Add plays one `.tap` on the
  press; its photos land silently (`attachmentLanded`), not one `.selection` each.
  Add and Back keep the picks on show (`closingPicks`: the pill's count and the
  order badges) until the sheet has folded away.
  An absent attachment row has reveal progress zero (one under Reduce Motion),
  giving its first reservation a real zero-to-one height transition.

- Send stays mounted in its usual slot, disabled and dimmed
  (`composer.send.emptyOpacity`, default 0.3) when the draft is empty, Voice set up or
  not. Typing brightens the same button on its existing 0.15 s fade; neither control
  changes position. During a call the orb owns mic and End; the composer's empty Send is disabled,
  so tapping it sends no action and plays no haptic. Stop still takes precedence
  while the agent works and there is nothing to send.
  VoiceOver names the button “Send” and uses the native disabled/dimmed trait.
  D-120's chosen Faded White composites the enabled disc and black arrow before
  fading it to 30%. It brightens in the same fixed slot with `composer.send.fade`
  (0.15 s), including Reduce Motion. The label owns its paint so native disabled
  styling cannot dim it a second time. The discarded style presets are removed.
- The tallest attachment sets the composer row height. Photos keep their 76 pt
  width and aspect-fill the height; image-only rows remain 76 pt squares. The
  location uses main’s unchanged card: a 220 × 72 pt MapKit snapshot and pin above
  its 64 pt, Dynamic Type-scaled name, address, and coordinates footer. Loading
  and resolved locations have the same natural size. The lab fixes coordinates
  to Apple Park but uses the same `MKMapSnapshotter` path, never a drawn map.
  `composer.attachments.resize` (0.4 s / 0 bounce) drives the location gate and
  image height together in both directions; aspect-fill is recomputed from the
  interpolated height each frame. Other attachments stay bottom-aligned without
  changing width. The earlier fixed-height Tunable is removed. Sent cards keep
  their full detail.
- Sending from the bottom captures image thumbnails
  before clearing the draft. Each flies directly to its transcript slot on the
  shared send clock (`transcript.send.imageDuration`); queued sends dissolve the
  image copies while the existing text-to-pill flight runs. Like the text flight,
  images use the bubble's exact progress toward their current slots, with no
  separate lift, spring or stagger, as the composer and scroll settle; the
  outgoing attachment inset cannot project them above the screen. The final
  frame meets the live slot before handing visibility back to the real image.
  See `docs/transcript.md`.
- The placeholder and caret share the input layout's leading edge. During the
  resting-to-focused morph that edge interpolates from `textLeading` to
  `expandedTextLeading`; an expanded field never retains the collapsed inset.
- A sent-photo removal animates the composer's contraction with the same
  zero-bounce spring as the send flight; captured copies own the leaving pixels.
  “Message” stays hidden until those copies hand off, then fades in over
  `motion.fades.reduced`. Typing still hides it immediately.

- Off is exactly the photo card above. The resting + is main’s plain glyph,
  with no glass seed. The menu owns a local `GlassEffectContainer` hosted above
  the remote keys using the drawer's guarded `PrivateAPI.remoteKeyboardWindow`
  lookup: app window levels alone cannot cover the keyboard on iOS 27. Without
  a keyboard it uses a non-key app window. If the lookup is disabled, unavailable,
  or assistive technology is active, that window keeps every action reachable
  above the keyboard instead. Its native glass grows from the actual + frame to a panel 63% of
  screen width, with a 28 pt radius, 56 pt rows and grey circular icon wells.
  The foot sits 80 pt below the composer, crossing the keyboard boundary.
  Closing collapses it into the +'s centre, removes its glass there and retires its host;
  Photos hands it to the sheet (`Motion.panelOpen`). Back folds on `Motion.panelClose`,
  started after the tap's commit, and hands it back as the fold lands: the menu window comes up (`menuTakesBack`) in the commit that removes the
  sheet, laid out at once so it draws in that commit. Kept a few frames longer, the
  sheet's glass stacked under the menu's and flashed brighter. The menu window resumes fully open there instead of growing from the + again. The text view retains keyboard ownership.
  The keys draw over the app's windows, so the part of the morph below the keyboard's top
  (the menu's Location row as it folds back) is drawn a second time on the keyboard's
  window (`KeyboardBandSurface`, trace `band-close`): the same springs, masked to the keys,
  without touches or accessibility (Kit: “the menu is cut off and then it kind of appears”).
  While the sheet is shown the composer sinks under it and rises back, and its menu anchors
  (`composer`, `button`) keep its resting frames (`AttachmentMenuAnchorHold`): followed,
  the sink rewrote them every frame and redrew the composer and the whole overlay, which
  dropped the grow's and the fold's early frames. While the sheet rests they refresh once
  when the viewport changes (a rotation, a window resized in either direction, the keys'
  new height), so Add
  and Back fold to where the composer and + are now; through the fold they hold still.
  The keys' host comes down when the scene goes to the background or the surface
  disappears, not only on keyboard notifications or dismantling (`KeyboardBandLifetime`).
  The session is not a global glass group.
  Photo-sheet content is foreground content of its own glass effect, never a
  sibling sampled as the effect’s backdrop.
  Rows arrive almost together (`MenuRowEntranceReveal`), each composited as one blurred, gently scaled,
  and lifted layer over a separate `.glassEffect` backing so text never splits into a
  separate vertical vibrancy pass, and Photos grows the menu's glass into a
  sheet (`ComposerMorphSurface`, trace `photo-sheet`). With the keyboard up it takes
  the same shape as with it down, over the keys (Kit: “It shouldn't be a different
  look”): the keyboard stays up, focused and untouched (Kit: “Why would it do that?”)
  while the sheet and its camera draw over it, on the keys' own window
  (`KeyboardBandSurface` with `drawsWhole`, Kit: “It doesn't hide the keyboard, it draws
  over the keyboard”). There it's the only copy and takes the touches, hit tests and
  VoiceOver (`accessibilityViewIsModal`) where the keys are; an app-window scrim still
  dismisses it from above. If the keyboard leaves meanwhile (Apple's picker), it moves
  back to the app's window and rests on the keys if they return; without the private
  keyboard window it rests on them from the start. Over the keys it runs to the screen's
  sides and foot, its bottom corners the display's (`DrawerCorner.displayRadius`; Kit:
  “fill to the edge of the screen following the corner radius”); with the keyboard down
  it keeps its 8 pt inset (`composer.morph.sideInset`, `bottomInset`). Drawing on the
  keys' window is the one private API here (docs/architecture.md): it goes through
  `PrivateAPI.remoteKeyboardWindow` (`KeyboardBandSurface.canDrawWhole`), so the
  `-disable-private-apis` kill switch and its `AppLog.app` `private_api` lines cover it.
  When the lookup is off or finds nothing, the public fallback is the app-window sheet
  resting on the keys' top (`PlusMenuLabTests.testPhotosWithTheKeyboardUpWithoutPrivateAPIsRestsOnTheKeys`).
  Unlike the menu, it stays on the keys under VoiceOver, because there it's the only copy
  and the modal element. It is the
  screen's width, its top where the composer stands with the keyboard down and the transcript
  above unblurred (`composer.morph.photoBackdropBlur`, `photoBackdropDim`). Dragging the
  grabber (`plus-photo-grabber`) or scrolling up expands the sheet to the header ceiling;
   pulling down at the top collapses or closes it. A compact downward drag translates
   the sheet 1:1 instead of compressing the grid; its drag stays on the fold clock
   through release, with release velocity handed to the return spring. An expanded
   drag still collapses to compact, retaining its original geometry through settlement.
- `PlusMenuGlassSurface` owns the custom menu. Its rows sit above its glass’s container
  so they are not sampled as its backdrop. Rows scale with the surface as it grows
  and collapses instead of being wiped away by its clip; on close they fade as it
  shrinks, and the glass leaves on arrival, leaving the plain +. Row blur, scale and
  reveal span remain tunables; the timing is the roles'. `AttachmentMenuMeasure` measures the
  hidden row anchors. `PlusMenuPlacement` follows the composer’s bottom plus
  the tuned drop, bounded only by the screen floor, never by the keyboard.
  Tapping **Photos** hands the menu rectangle to `ComposerMorphSurface`, where outgoing
  menu rows blur and scale out (`MorphDissolve`) and the photo grid blurs in
  on the morph's content clock (`Motion.panelOpen`, `photoContentDelay`). A closing
  `ComposerMorph` stays drawn until Core Animation reports its fold removed
  (`completionCriteria: .removed`, guarded by the morph's generation like `PresenceGate`),
  then clears `.closing` with animations disabled so nothing retires early.
- Content (`PlusPhotoSheetContent`): a `22 pt` translucent Liquid Glass grabber header
  (`plus-photo-grabber`, `36 × 5 pt` `.tertiary` capsule) sits above the 3-column photo grid,
  edge to edge in the glass (`composer.plusMenu.gridInset`, default 0), with the camera tile first and the
  newest 300 photos and videos three across from PhotoKit (`PhotoLibraryClient`,
  `PlusPhotoLibrary`). Scroll position (`savedScrollPhotoID`) is preserved across closes in
  the same session so reopening **Photos** returns to the same place in the library. Dragging
  up in compact mode or tapping the grabber expands the sheet 1:1 with the
  finger to the header ceiling (`PlusPhotoSheetDetent`) and settles on a velocity-preserving
  spring; dragging down from the expanded detent always settles at compact mode (never
  dismissing in one gesture), and dragging down from compact mode closes the sheet. While the
  sheet is open, the composer stays mounted behind it, hidden and lowered (`HandsGlassOver` in
  `OpenCode/Composer/ComposerGlassHandoff.swift`, `composer.morph.photoComposerSink`); on dismiss,
   the sheet scales back into the + seed and fades with sharp content (no exit blur), while the composer
   returns into place from behind it with no stand-in composer or delayed pop-in. The photo opening
   spring has zero bounce and no separate landing jiggle. The unused jiggle amplitude,
   duration and start controls have been removed. The photo return spring controls
   both Back and final dismissal (including the footer fade). A completed fold’s +
   destination is ignored when the next menu opens, so its rows use the full measured
    menu frame rather than appearing as a stray icon at +. Video
  tiles carry a bottom-leading duration pill (`LibraryPhoto.videoDuration`,
  `formatDuration`, `composer.plusMenu.videoBadge*`) and attach like photos through the
  same flight and inline-image pipeline: a frame of the video is sent as an image, and its
  composer thumbnail carries the same `VideoDurationBadge` (`OpenCodeOutgoingAttachment.videoDuration`,
  kept with the draft; VoiceOver says “Video attachment”). `PhotoLibraryClient` pre-caches the newest
  thumbnails off the main actor and delivers an opportunistic preview followed by the
  full thumbnail, and `PlusPhotoLibrary` keeps a bounded cache keyed by pixel size and
  modification date (using the active window scene's screen scale so background-warmed
  thumbnails hit on Frame 0). Taps pick up to 8 in order (`maxPhotoSelection(plusMenu:)`; the system picker with the flag off stays at 4); at the limit
  the unpicked tiles wash out (`composer.plusMenu.limitDim`) and a tap past it plays
  `.warning`. Denied access shows Open Settings. A sheet folding into the composer keeps
  its glass until `photoGlassOut` (0.35) of the fold; pulled down past compact, the composer
  rises back with the finger over `photoComposerRise` (160 pt). Removing a composer
  attachment plays `.lightTap`; its strip runs edge to edge and fades where it overflows. The expanded grid always rubber-bands
  at both ends; only a pull down from the top that is folding the sheet holds the grid
  still under the finger (`holdsOverscroll`).
  Access is asked once the sheet opens, never by the hold or the screen: until it's
  asked, `PlusPhotoLibrary.prime` reads the status and nothing else (registering a
  PhotoKit change observer raises the system alert). A session screen touches
  PhotoKit only once the person reaches for a photo: the composer's first focus, a
  touch on +, or the menu opening (`primeOnIntent`, once per screen; the change
  observer keeps the photos current after that). The hold's recent strip waits
  `holdDuration` (0.18 s) after the touch, time enough to read the newest photos.
- Back on the leading edge and the trailing **All Photos** / **Add N Photos** pill
  (`plus-photo-all-photos`, `plus-photo-add`, `composer.plusMenu.allPhotosPadding`)
  sit on the sheet's foot (`PlusPhotoSheetFoot`), passed as the surface's `foot`: glass
  controls inside the morph's masked content draw but can't be hit. The foot rides
  the morphing sheet's bottom edge (`MorphFootPlacement`, `stretchedRect`) and holds
   `shownPickCount` across `takePicks()` so **Add N Photos** scales and fades out with
   **Back** as the sheet folds into +. `PlusPhotoPillControl` keeps one 44 pt control and
   glass surface mounted across zero/one/multiple picks, on `Motion.layout` (the foot
   row and the pill's own width share it, so the two never drift). Its label lays out **All** / **Add N**, **Photo**
   and the plural **s** from the animated count, so the label's width, and the
   capsule's, is continuous on every frame and reverses with the spring: the prefix
   slot moves from All's width to Add N's over the first pick, both prefixes end
   where **Photo** starts, and the **s** occupies |count − 1| of its width, wiped
   and faded with it (gone at “Add 1 Photo”). **All** and **Add N** cross on the same
   frame, never one after the other: the incoming one fades and scales in from 0.96 on
   `Motion.swap`'s entrance as the outgoing one leaves on its quicker exit. The count rolls with
   `numericText` in monospaced digits, so 2→3 doesn't move the capsule. The label
   whitens on the same progress; the accent tint is set once per count change
   (`accentColor.opacity(0 or 1)`) so the glass crossfades it on the count's spring
   (a tint changed every frame lags the label). The trailing edge and Back stay fixed.
   `PlusPhotoPillControl` is the pill: one UIKit view whose glass capsule is what
   animates (`PhotoPillViewTests`; `MotionProbe`'s `photoPill.uikit` samples it).
   With nothing picked,
   **All Photos** opens the system `PhotosPicker` modally over the sheet (albums,
   collections and search), in either detent. Cancel leaves the sheet intact. Ordered
   selections import through the existing image/file attachment paths; PhotoKit IDs
   seed any existing picks, while newly selected items load their picker-provided
   representation even under limited/denied library access. Under limited access,
   a hold menu keeps **Select More Photos…** available for the custom grid’s permission.
   Once tiles are picked, the bottom-right pill morphs in place into **Add N Photos**;
   holding it offers **All Photos** with those picks preselected.
   Add and dismiss scale the sheet into +
   and fade it out as the composer rises from behind; its glass is removed with
   `.glassEffectTransition(.materialize)` as the fold starts (its `.opacity` fade
   doesn't reach system glass, which left a disc on the + until the spring settled); Back folds it onto the menu.
   The + menu derives its height from current row membership so a pending Location
    never leaves an empty menu slot after reopening.
- The menu’s row blur is 3.5 pt and its reveal span 0.65× open; rows stagger
  `Motion.staggerStep` apart within `Motion.staggerCap`. Blur, scale and span are
  Tunables; the timing is the motion roles'.
- Opening Photos (either + menu) never puts the keyboard down; the old menu's inline
  grid stands above the composer. If something else took the keyboard while the sheet
  was up, closing by drag, Add or the system picker returns it; an outside tap leaves it as it is. The previous **Keyboard after Photos** choice is removed.
  A session-identity-scoped focus return retries once the fold has finished, when the
  composer is reachable again; resetting/changing sessions discards it. Cancel in
  the system picker leaves the photo sheet and its focus-return intent intact.
- **Draw on Image** in the full-screen viewer adds the annotated image to the session that opened it, like a pasted image (`drawingAdded`, `takesPasteAttachments`): a send waiting on uploads takes it along; after a send it starts the next message; it’s dropped once that session’s screen has gone or while the composer answers a pending request. It preserves the original attachment, text and other pending items; it does not send the prompt.
- Tapping a pending photo (`pending-attachment-N`) opens it in the transcript's
  full-screen viewer (`ComposerPhotoViewer`, `presentComposerPhoto`): the same flight out
  of the tile and home into it, drag to dismiss, pinch zoom, and paging through the
  composer's photos. The tile is a `mediaZoomSource` under `composer-photo-<id>` (never the
  attachment's own ID, which a sent image keeps), hidden while it's up; it has no press
  dimming (`TileButtonStyle`), so the flight leaves from what was drawn. The flight carries
  the tile's × and a video's duration pinned to the photo's corners at their own size,
  fading out as it flies up and back in as it flies home (`ComposerPhotoViewer.flightAccessories`,
  `MediaFlightAccessory`). The flight runs under the viewer's glass controls, which
  cross-fade on the flight's spring. The
  viewer opens with its controls showing: format, pixel size and byte size under the
  title, and **Remove**, which sends `attachmentRemoved` through the viewer's delegate,
  pages to the next photo, and, for the last one, puts the viewer away without flying home.
  An open keyboard is dismissed first and focus returns once the viewer has gone.
  `ComposerPhotoViewerTests`, `ComposerPhotoViewerLabTests`.
- Removing a pending attachment changes state immediately and retains its departing
  pixels for an in-place subtle blur, 0.96 scale and fade on `Motion.microOut`
  (`AttachmentRemoval`); the row closes up on `Motion.collapse`.
  The last attachment row has the same removal transition so its parent cannot cut
  the exit short. Surviving attachments reflow on the removal transaction. Reduce
  Motion uses opacity only.
- Tapping the camera button (`plus-photo-camera`) expands the viewfinder
  (`PlusCameraSurface`) and only then mounts and activates `AVCaptureSession`
  (`PlusCameraPresentation.shouldActivateCamera(sheetIsOpen:)`). The resting
  viewfinder builds no capture session: `AttachmentCameraState` makes one the first
  time the preview draws or the camera activates, so pausing or closing it is free. Tapping its shutter
  (`Take photo`) flies the captured photo straight from the viewfinder
  (`PlusCameraPresentation.captureSourceFrame`, `composer.camera.captureInset`,
  `captureRadius`) into its reserved composer slot with no Retake / Use Photo review.
- Holding + (`RecentPhotoPeek`, `composer.plusMenu.holdDuration`) shows the five newest
  photos above the composer over a bottom-only progressive blur (`RecentPhotoPeekBackdrop`,
  `composer.plusMenu.peekBlur`, `peekFeather`, `peekDim`) when the library is already
  readable; otherwise the hold opens the menu as before. Sliding reads the finger's x and
  ticks `.selection` per photo; letting go on one adds it, back on + adds nothing.
- Reduce Motion: the sheet fades where it rests; the strip's tiles fade in place.
- Add, hold-release, and inline camera capture give each photo its attachment ID before
  import and call `PhotoFlights.reserve` on Frame 0 so the composer expands its 76×76
  attachment slots in sync with the folding sheet rather than jumping after JPEG encode.
  A row that isn't showing yet mounts collapsed (`holdsReservedRow`) and opens on the
  next display frame (`revealHeldRow`): mounting it stalls the main thread, and a spring
  started inside that stall would be drawn most of the way along in its first frame.
  `PhotoFlights` carries a visual copy from its measured tile to its attachment thumbnail
  on one velocity-preserving spring loop, scaling and fading the corner `×` remove badge
  (`PhotoFlightCanvas`, `composer.flight.closeStart`, `closeSpan`, `closeScale`) in as
  the tile shrinks so it lands at `(slot.maxX - 14, slot.minY + 14)` and hands off to
  `removableAttachment` in the landing frame without a pop (and reverses when a flight
  leaves). The sheet folds and focus returns immediately. Its focus-restoration
  flag keeps the composer expanded until the synchronous responder handoff finishes,
  so that handoff cannot lay out a collapsed composer between the two states;
  the flight overlay stays above the keyboard and aims at the composer's resting
  frame until its layout catches up. Removal retargets surviving flights; a removed
  or failed import fades out. Under Reduce Motion only the attachment fades in.
- Attachment membership retires
  removed/sent imports even before layout; a new batch retires unresolved imports.
  Leaving the screen or backgrounding resets the overlay and hidden IDs. Reopening
  Photos cancels travel, and dismissing the keyboard clears the resting target.
  Off-screen/clipped grid sources use normal arrival; clipped destination slots
  fade their flights out instead of leaving overlays beyond the composer.
- The photo flight is a signature moment with its own spring, `composer.flight`
  (0.34 s, no bounce), the one knob that times it; stagger and rise lead are tunable
  under `composer.flight` too. A photo whose attachment never arrives softens away
  on `Motion.microOut`, and the composer's row grows for it on `Motion.layout`.
  `PhotoFlightAudit` checks starts, landings, discontinuities and reversals; lost
  display frames are reported separately from solver-time acceleration.
- `PlusMenuLabTests` (`-lab-photo-fixture` draws a 48-photo library;
  `-lab-photo-limited` a limited one). Judge the blur and glass on a phone.
- Sending captures each visible thumbnail before the
  draft clears. `SentImageFlight` springs those copies into the matching sent
  images, including image-only sends, with a corner morph and slight stagger.
  The real row stays hidden until the copies settle and draw one complete landing
  frame. Keyboard dismissal retargets their springs without resetting velocity;
  Reduce Motion uses a short destination fade. Duration, stagger and lift live
  under `transcript.send.imageDuration`, `imageStagger` and `imageArc`. See the
  transcript spec for landing ownership and the isolated recording test.

### Camera (`AttachmentCameraView`)

- Full-screen AVFoundation still camera; session, zoom, focus, and capture stay on its
  session queue. Back camera is the best virtual device (triple → dual wide → dual →
  wide).
- `CameraZoomModel` (pure, unit-tested) labels lenses relative to the wide lens, adds
  native crops (2×), caps zoom at 10× (front 2×). Pinch and VoiceOver set zoom directly;
  lens buttons ramp. `CameraZoomState` accepts device zoom reports only for the current
  ramp.
- Controls are inert when the camera can't capture; stop, interruption, or switching
  ends any pinch, ramp, focus, or lock. Tap focuses; long press is AE/AF Lock; flash
  Off/Auto/On on the back camera only.
- The simulator has no camera: `AttachmentCameraControlsRenderTests`
  (`TEST_RUNNER_OPENCODE_CAMERA_RENDER=1`). Verify capture on a phone.

## Dictation

- Recording folds the composer to its control row: × · scope · ■ · ↑
  (`ComposerFoldLayout`). The field stays mounted, so draft, attachments, and focus
  return on Cancel or Stop. The × is the composer's own + (labelled “Cancel
  dictation”). Holding grows a 68 pt circle under the finger (`DictationHoldLayer`)
  with a lock target; nothing travels across the composer and nothing uses blur or
  symbol transitions. Reduce Motion: height at once, opacity only.
  `testDictationFoldsTheComposerIntoACrispBar`.
- Recording starts at touch-down, held or tapped: the mic's touch is UIKit's
  (`MicPressRecognizer`), and `micPressBegan` starts the mic from the reducer
  (`DictationClient.begin`). Tap vs hold is decided at lift.
- Every press has a token (`dictationPress`): late stops/cancels only end their own
  press; one landing before the mic started keeps it from ever starting. A press never
  claims the session once a call has, and none starts while a call holds the composer
  (`callOwnsAudio`).
- While pressed, the composer keeps its controls. Once hands-free, the hidden mic takes
  no touches and the bar swallows touches past the ×.
- A held or locked recording keeps its words for Send out of what the screen observes:
  `DictationFeature.State.hold` is its drawn `holdPose` plus `heldText`
  (`@ObservationStateIgnored`), so the 10–25 hypotheses a second while speaking redraw
  neither the session screen nor the composer (`SessionViewInvalidationTests`). Views key
  on `hold.pose`, never the whole hold.
- Controls the fold hides (Send, Stop, model, level, the mic once its finger
  lifts, a request's Deny and Send, and a request's + until it's the ×) leave once the
  fold's own animation completes (`composerHidden`, `settledRecording`; the fold is
  `Motion.collapse`, the unfold `Motion.layout`), an empty space their size holding
  their place, and mount at opacity 0 when unfolding so they fade in (`Motion.swap`
  after `Motion.contentDelay`) as the outgoing bar fades out (`Motion.microOut`, removed
  once that fade completes) instead of popping in over the leaving `■` and `↑`. An inline `RequestBar` keeps its horizontal
  text inset fixed across dictation (`hasLeading` follows only whether the bar shows its
  leading answer mark). A quick re-lock mid-fade keeps them until that fade ends too.
  Inside the composer's glass, opacity and `accessibilityHidden` never reach VoiceOver or
  Voice Control. `ComposerTouchTargetTests`, `RequestAnswerTests`.
- `DictationLatency` measures from the touch timestamp.
  `testHoldStartsCaptureAtTouchDownLikeATap`.
- **Dictation audio** (`DictationAudio`, `Composer/DictationAudio.swift`; presses in
  `LiveDictation`, `Composer/LiveDictation.swift`). Dictation listens
  alongside whatever plays and never as a call: `.playAndRecord`, mode `.default`,
  `[.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]`, never `.allowBluetoothHFP`, so
  AirPods and cars stay on stereo A2DP and a bare iPhone plays from the speaker, not the
  earpiece. The session is activated first, then the input picked (QA1799): `.headsetMic` or
  `.usbAudio` when plugged in, otherwise `.builtInMic`. While other audio plays, the preferred
  sample rate and I/O buffer match what the hardware already runs at (otherwise `0`, so a stale
  HFP rate is never pinned), and they stay matched until the session is deactivated; then they
  return to `0` after `setActive(false)`, when they move no hardware. While recording,
  `prefersNoInterruptionsFromSystemAlerts` and `allowHapticsAndSystemSoundsDuringRecording` are
  on; the first turns off when the mic stops, both when the session is deactivated. A
  deactivation iOS refuses (`isBusy`) leaves both, and the rate and buffer, as they are:
  turning haptics off on a session still recording mutes the app's haptics. The shared owner
  retries it (docs/voice.md). Category and preferences are set inside the holder's
  activation, so another holder's release can't deactivate between them.
  `BufferConverter` resamples any input format to 16 kHz mono Int16 PCM for `SpeechAnalyzer`.
- **Holding the session ready.** `AVAudioEngine` and the tap stop at once (the orange dot
  clears), but activating or deactivating play-and-record restarts the AirPods stream, a
  half-second blip in whatever plays. So the session stays active for a while after a
  recording, sized to how the press ended (`DictationHoldPolicy`, Tunables
  `composer.dictationAudio.*`):

  | How the press ended | Hold |
  | --- | --- |
  | Cancel, or under 1.5 s of recording | 10 s |
  | Insert into the draft | 15 s silent, 8 s with media playing; ends at once on Send or leaving the session |
  | Send with media playing | 0 s, or 6 s for a second press within 15 s |
  | Send while silent | 12 s |

  The reducer says how a press ends (`DictationClient.ends`: `.insert`, or `.send` on a send,
  including Send after Stop; the Live Activity's Stop turns a send back into an insert); a
  cancel or discard needs nothing. Any hold ends at once on a call starting
  (`yieldDictation`, `DictationClient.releaseHold(.call)`), backgrounding, another app starting
  to play (`silenceSecondaryAudioHintNotification` `.begin`), an interruption, or an
  `AudioSessionGeneration` change (a call claimed it). The same events while a recording runs
  or finalizes rule out a hold after it: an interruption, a media services reset
  (`mediaServicesWereResetNotification`, which also drops the hold and the holder so the next
  press sets everything up again), or engine configuration change (or a failed recognizer) releases as `.failed`, never held; a release while the app is in the
  background deactivates; Send or leaving after an insert, and a call, apply when it ends.
  Once a call or a newer press has claimed the session (the release carries the press's owner
  token), dictation clears only the sample rate and buffer it asked for, and only while they're
  still its own, and never deactivates; a call starting while a recording finalizes gets the
  same. A call never configures the session before dictation lets go: while dictation records,
  finalizes or holds (`DictationClient.holdsAudio`), `voiceTapped` and Raise to Talk discard
  the recording (a stopped one still finalizing too), await `releaseHold(.call)`, and only then
  start the call (`callAudioYielded`). Every session change runs in order on one serial queue,
  never the main thread. A new press takes a held session as it is. Nothing before a press touches `AVAudioSession`:
  composer focus does nothing and screen opens only call `dictation.prepare()` (the model). A press with record permission
  already granted starts without the async permission hop. Logs (`AppLog.voice`, content
  free): `dictation_route` (output and input port types, `other=0/1`),
  `dictation_session_held` and `dictation_session_released` with end, reason and duration,
  `dictation_session_reset`, and the milliseconds from the touch to `session_active` and
  `mic_live` (`DictationLatency`).
  `DictationAudioTests`, `DictationHoldReportingTests`.
- A recording survives backgrounding and session switches but never sends on its own:
  a pending send lands in the draft; a held touch ending while inactive locks instead.
  An audio interruption finalizes into the draft, unsent. On a switch the new detail
  adopts the recording locked (`HomeFeature.State.carryDictation`); what was typed
  beside it returns to its own session (`sharedDrafts`).
- Hands-free recording shows a Live Activity (`DictationLiveActivity`: mic, session
  title or “New session”, timer, Stop). Its Stop (`StopDictationIntent`) finishes into
  the draft and never sends.

## Model picker

- Model labels survive catalogue loading and failure. Successful reads persist
  names by server, provider and catalogue key; missing entries keep their last
  known name without becoming selectable. An absent provider can borrow an
  unambiguous name for the same model ID, never routing or capabilities. With
  no known name, the chip prettifies the ID; every picker uses the same resolved
  name before shortening it. A late catalogue updates the chip immediately.
  Reconnecting retries a failed initial catalogue read even when a transcript
  refresh is already underway; a healthy contact or foreground return also
  retries a failure that landed after SSE connected, coalescing in-flight reads.
  These use the client's existing retry policy. Fast/Ultrafast catalogue keys
  never supply a base model's name through their shared API ID. Reordering an
  unchanged catalogue does not rewrite the remembered names. One Picker's chip
  identity uses the qualified ref and resolved icon, so loading equivalent
  catalogue metadata does not roll the same label out and back in.
- The picker sits beside attachments at the composer's bottom-left. Picking only
  changes the composer; nothing is sent on a pick. Model catalog reads
  (`GET /api/model` and `GET /api/model/default` with `location[directory]`, sent
  together; a failed default leaves the list, a failed list fails the read) use
  `locationBootTimeout` (60 s) so a cold location boot can finish, opening the
  picker restarts an in-flight read cleanly (`CancelID.models`), and a failed
  read with no cached models shows **Couldn’t Load Models** with **Try Again**
  instead of **No Models**. The server's `model.updated` and `provider.updated`
  events (plugins finishing on a cold location, a config edit, a login) drop the
  server's cached catalogues and re-read the list on every open screen in that
  folder, so models a plugin adds after the first read appear without reopening;
  a burst restarts one read. `agent.updated` re-reads a listed agent menu.
- **One Picker** is the model picker (graduated from Experimental on 2026-11-07; the
  plain **Model** sheet, `plainModelPicker`, is gone, and the old `experimental-one-picker`
  and Model Picker menu switches are cleared at launch as `retiredKeys`). While a docked
  request holds the composer it can't grow from there, so it opens as a sheet
  (`OnePickerSheetHost` at `.medium`, dragging up to `.large`; dragged down from `.large`, a
  flick past `modelPicker.sheet.flickCloses`, 800 pt/s, closes it and a slower drag rests at
  `.medium`, `ModelPickerDetents`; under VoiceOver the grabber still steps between them).
- **One Picker** (t785): one Liquid Glass surface
  (`OnePickerSurface`, `OnePickerListView`, `OnePickerChip`, `OnePickerSimulation`,
  `OnePickerTunables` under `modelPicker.one.*`) reachable from every model-picker entry
  point (composer chip, Session Info sheet's Model row, What's New, and send-without-model).
  - **Composer chip** (`OnePickerChip`): one 44 pt tap area reading `[ProviderMark] <Short name> <Level>`
    (plain level word dimmed in the same font and weight with no arc or dot separator by
    default; no word at the model's default level, and the word drops (`ViewThatFits`) rather
    than truncate the model name, judged on the model's longest level word
    (`LevelWordFit`) so it stays shown or dropped across all its levels, so the name keeps the room, while VoiceOver still
    reads the level; VoiceOver adjustable action steps levels). When only the level changes, the
    provider mark and model name hold still (`blur = 0`) while only the level word rolls;
    when the model changes, the new label rolls in on the frame the old one leaves
    (`motionRoll`), the width following on `Motion.layout`. The picker grows out of the chip
    on `Motion.panelOpen`, its width leading (`OnePickerTiming.widthDuration`), and folds on
    `Motion.panelClose`; rests change on `Motion.layout`, a drag let go settles on
    `Motion.release`, and the keyboard ride falls back to `Motion.keyboard`.
  - **Layout**: no top title header or Cancel/Done chrome—only a 36 × 5 pt drag handle
    (`model-list-grabber`) at the top, a separator-free UIKit compositional `UICollectionView`
    in the middle (`Favorites`, then `Recent` frozen at open with the session's current
    model kept visible, then server providers in order), and a thumb-reach `Search Models`
    capsule at the bottom (`model-search`). All rows share 12 / 22 / 54 pt leading spines,
    bleed a continuous highlight pill on the active model with no moving checkmark and no
    blue text, lead with real monochrome provider marks (`OnePickerProviderMark`) or a
    filled knocked-out monogram fallback for unknown providers, and support both native
    trailing/leading Swipe-to-Favorite and direct long-press to toggle Favorite (`.selection`
    haptic).
  - **Inline levels**: models with adjustable variants show a native `UIButton` reading plain
    `<Level>` text on the trailing edge (`showsMenuAsPrimaryAction = true`, omitted when a
    model offers no variants) backed by a single-selection `UIMenu` with `AnimatedLevelArc`
    stops, so iOS 26 morphs its own system Liquid Glass menu directly out of and back into
    the word with no custom blur or dim halo and no row-label snapshot cross-dissolve. Picks
    update the row and session in place (`.modelLevelPicked`) while leaving the picker open,
    waiting in `pendingModel` until the next send.
  - **Motion, single-glass ownership & keyboard choreography**: `OnePickerGlassBackdrop`
    sits directly above `SessionTranscriptView` (below `composerArea` and `OnePickerSurface`),
    owning the single `.openCodeGlass` surface while `composerGlassOwnedByOnePicker` turns
    `ComposerSurface`'s own glass to `.identity` (a value change, so `ComposerTextInput` stays
    mounted). The composer's glass wraps its contents rather than sitting in a background
    beside them: a background glass view stood in front of the controls for VoiceOver's and
    XCTest's hit tests (Send, +, the agent chip reported unhittable). Under the list the
    composer leaves accessibility by fading to nothing (`OnePickerComposerFade`), not by
    `accessibilityHidden`: hiding it while its glass turned to `.identity` left Send's
    accessibility frame over the whole composer after the list closed
    (`ModelPickAppliesLabTests` checks Send's frame after a pick). `OnePickerSimulation` steps `SpringSolver` channels on one 120 Hz
    `MotionDisplayLink` with two-edge `1/64 pt` snapping, width leading height, and spatially
    disjoint `geomFrac` content handoff (`contentClipHeight` hard-clips picker headers and rows
    at least `8 pt` above the composer's top edge whenever `composerOpacity > 0`, unrolling
    downward only after `composerOpacity == 0`, so picker and composer labels never overlap in
    the same region while `max(composerOpacity, contentReveal) >= 0.45` prevents empty glass),
    enforced across all text inside the glass by `MotionXRay` and `OnePickerIntegrityMonitor`
    (`emptyGlassSurface`, `contentOutsideOrWithoutGlass`, `overlappingLabelCrossfade`). Opening over an active composer keyboard holds the
    transcript's bottom obstruction (`SessionScrollEdgeBridge.holdKeyboardPlace`) so One
    Picker takes the keyboard's place without moving the transcript while lowering the
    keyboard in step with `bottom` (locked to UIKit's `KeyboardCurve` `CASpringAnimation`);
    inside the picker the keyboard stays down until `Search Models` is tapped (riding the
    rising keyboard smoothly with the transcript still); closing raises the message-box
    keyboard back into that held space in step if it had focus when opened (or hands
    responder straight from `Search Models` to `ComposerTextInput` without dropping, or
    settles the held inset once on `KeyboardCurve` if closing without the keyboard
    returning). Closing without a keyboard, the live composer owns `bottom`
    (`pinClosingToComposer`); once it comes to rest off the destination, the destination
    moves onto it and `top` retargets there with its velocity, and once the rest of the fold
    settles `bottom` takes its edge as the target, so a composer that moved never detaches
    the glass or holds the close (and the display link) open (p143). A keyboard arriving or
    leaving mid-close retargets the fold onto where the composer is headed on the keyboard's
    curve (`retargetCloseForKeyboard`); rest only counts again once the composer moves after a
    retarget (or holds still 12 more frames), and never while the close waits on the keyboard. A reopen mid-close drops the last close's frozen rows
    and recents. The Session Info sheet's Model row carries the composer's
    focus across the sheet (`sessionSheetComposer`): the composer refuses focus while One
    Picker is open (`ComposerTextInput.refusesFocus`), so UIKit's restore as the sheet leaves
    can't raise the keyboard over it, and the close hands the keyboard back; refused while the
    sheet is still leaving, that hand-back waits for the sheet's `onDismiss`
    (`MessageFieldFocusHandback`). Under Reduce
    Motion it cross-fades at its resting frame with zero spatial travel. `OnePickerTests`,
    `OnePickerLabTests`.
  - **Performance**: the per-frame pose lives in `OnePickerMotion`, observed only by the
    glass, the panel's placement, its interior's morph leaf (`OnePickerPanelMorphReader`:
    list height, room for the composer's controls, search bar reveal) and the composer's
    fade (`OnePickerComposerFade`), never `OnePickerPanelContent`'s body; the
    controller's `simulation` and `pose` are unobserved and views read coarse mirrors
    (`isShown`, `isOpen`, `detent`, `isDragging`), so an open or close re-evaluates
    `SessionView` and the composer a handful of times, not once per frame. The catalog and
    its row snapshots are memoized (`OnePickerCatalogCache`, keyed on `modelsRevision` and
    the visibility, not the catalog itself). The cache lives on `OnePickerController`, so it
    outlives the panel: `OnePickerCatalogPrewarm` builds the next opening's catalog 0.5 s after
    its inputs settle while the list is shut, so an open finds it built, and a close freezes
    the sections already on screen (`shownSections`) without building them again, which the
    cache recognises as no change to the rows. `OnePickerListView` and
    `OnePickerPanelContent` are `.equatable()` on their data (iOS 26 otherwise re-runs the
    panel's body on every placement redraw, as its callbacks never compare equal), the
    panel is built by `OnePickerSurface` and passed into the per-frame placement (built in
    the placement, a loaded iOS 27 simulator sometimes re-ran its body every frame despite
    `.equatable()`), and row glyphs are cached (`TemplateImageCache`). A close that
    rides the keyboard lays its first pose out at once (`flushPoseLayout`, never inside a
    UIKit animation), so the keyboard's animated layout pass never animates the glass;
    keyboard notifications only retarget the springs and the next tick draws. A drag that ends without
    `onEnded` (cancelled gesture or list pan) settles at its detent (`cancelDrag`); one
    settled from outside (app inactive, `settleInteraction`) ignores the rest of its
    gesture. The list's callbacks live in `OnePickerListActions`, refreshed every body
    pass, so `.equatable()` never leaves it calling stale closures. `OnePickerPerfProbe` counts evaluations in DEBUG
    (`openAndCloseRedrawOnlyLeavesNotSessionComposerOrCatalogPerFrame`, which also holds
    an open and a close to zero catalog builds). The perf harness measures the open and the
    close as `picker_open` and `picker_close` (`PerfTransitionWindow`).
- **Hide Unused Models** experiment (`hideModels`, OC-510; testers asked to hide models
  and providers they never use). See [below](#hide-unused-models-experimental-hidemodels-oc-510).
- **Applying picks**: each send and compaction applies the waiting pick
  (`pendingModel`) with `POST …/model` just before its request, until an admitted send
  carries it (`modelApplied`). A queued mid-run send applies nothing; its pick
  (`queuedPicks`) applies when its message starts or becomes a steer. With no pick
  waiting, follow the model a session read reports (`adoptServerModel`), unless the
  read may predate a model applied meanwhile. A refused model fails the send
  (“Couldn’t switch model: …”). A call applies it inside its `RetryBudget`; a session
  it creates with a refused model gets nothing sent (`pickWaiting`).

## Agent Selection (experimental `agentSelection`, OC-511)

- Only its own switch turns it on: All Experiments leaves it out
  ([experiments.md](experiments.md#all-experiments-p217)), so the row shows only the model
  chip unless someone asks for agents.
- Off, the composer is unchanged. On, an agent chip (the agent's name and a chevron,
  `ComposerAgentChip`, `Composer/AgentPicker.swift`) sits before the model chip in the
  accessory row. It's a stock `Menu`: one Agent section of checkmark toggles, the server's
  primary agents (`GET /api/agent` for the session's directory, `mode` primary or all, not
  hidden), each with its description's first sentence. Mounting the chip (the composer
  expanding) lists them once per folder (`AgentSelectionState.listedDirectory`): later
  mounts ask again only after the folder changed (a draft moved to another project
  clears the list) or the last read failed.
- A pick (`agentPicked`, `.selection`) is remembered per session in `sessionAgents`
  (`session-agents.json`); a draft holds it in `draftAgent` and hands it to the session its
  first send creates. The chip shows that pick, else the session's `agent`, else (a draft)
  the Settings default, else the server's first primary agent.
- Like a model pick, nothing is sent when picking: a send whose session doesn't have the
  pick yet (`sendAgent`: the pick differs from the session's `agent`) applies it with
  `POST /api/session/{id}/agent` just before the prompt (`PendingPrompt.agent`). A failed
  switch is a failed attempt of the send under `RetryPolicy.send`, never a post to the old
  agent; once it fails for good the send is offered for Retry (“Couldn’t switch agent: …”).
  A delivered switch updates the session's `agent` (`agentApplied`), so later sends don't
  switch again and picking the first agent back switches back. A retry that finds its
  message already landed applies the agent once, as the model. The V2 prompt body has no
  agent field, so the switch route is the only way.
- A queued send mid-run never switches the run it waits behind: its agent waits in
  `queuedAgentPicks` and applies when its message starts, or at once on Send Now, if it's
  still the waiting pick; Move to Queue takes a waiting pick along (as `queuedPicks`).
- **Settings › Sessions › Default Agent** (`defaultAgentID`, empty is Server Default)
  lists the primary agents last seen (`knownPrimaryAgents`); new sessions start with it.

## Composer Autocomplete (OC-441)

- Always on since p217 (D-105 option 3, **Composer Grows**): typing `@` at a word
  start opens skills (`GET /api/skill`), files (`GET /api/fs/find`, debounced 100 ms and
  scoped to the session's directory, with stale searches cancelled), and subagents
  (`GET /api/agent`, non-hidden and non-primary); typing `/` at the start of the message
  opens commands (`GET /api/command`).
- The composer's own glass capsule (`composerSurface`) grows upward above the input
  (`AutocompleteMotionController.glassExtent`, `ComposerAutocompletePanel`) without moving
  `composerArea` or transcript insets. Glass height equals the visible rows (`40 pt` rows,
  `4.5` max visible rows, `12 pt` padding, `16 pt` concentric highlight corner radius).
- Rows are ordered bottom-up (`composer.autocomplete.order = bottom`) so the best match sits
  nearest the composer text; leaving rows collapse inside their own slot (`exitMode = collapse`)
  with FLIP reflow and no overlap. Top and bottom `24 pt` edge fades (`edgeFadeMask`) appear
  only when rows extend past that edge.
- Searching is near-instant (OC-474): each keystroke's results commit at once (`coalesce = 0`)
  and retarget any motion in flight, never queueing. Slots open and close and the glass height
  follows on `Motion.collapse`, rows fade in on `Motion.microIn` and out on `Motion.microOut`
  with no blur or scale, and the highlight slides on `Motion.swap`. The glass and its content
  grow on `Motion.panelOpen` and fold on `Motion.panelClose`; a chosen row flies into its
  chip on `Motion.flight` (`AutocompleteParameters`). Rows keep their identity, so a row that
  stays never re-animates.
- One recognizer owns the list (`AutocompleteTouchTracker`): a touch is a tap until it moves
  past the `10 pt` tap slop; after that it only scrolls, and lifting it picks nothing. A tap
  picks the settled, selectable row it lifts on. Pulled past either end the list rubber-bands
  (`MotionRubberBand`) and lets go on `Motion.release`; under Reduce Motion it stops at the end. Rows have no press dim, so nothing flashes
  while scrolling; VoiceOver activates rows through their accessibility action.
- Filled 24×24 kind icons (`AutocompleteKindIcon`: filled wrench for skills, file page for
  files, person for subagents, speech bubble for sessions, slash square for commands) render at `22 pt` in rows and
  `19 pt` in chips.
- Choosing a row (tap, or Return/Tab when a selectable row exists; `↑`/`↓` moves the
  highlight; Escape, tap outside, backspacing past the trigger, or a space after no match
  dismisses) flies a solid opaque chip (`AutocompleteFlightOverlay`) into a non-breaking
  inline chip (`AutocompleteChipView` in `ComposerAutocompleteTextBridge`). Trigger
  detection is caret-aware (`AutocompleteTrigger.detect(in:chips:caretUTF16Offset:)`), and a
  single backspace at or inside a chip deletes the chip whole while multi-character
  selections delete normally and prune chips in `draftChanged`.
- Sending maps `@skill`, `@agent`, and `@file` chips onto `POST /api/session/{id}/prompt`
  (`PromptAutocompleteMentions`: `skills`, `agents`, and `files` with UTF-16 `Prompt.Mention`
  spans computed against the exact trimmed, location-prefixed sent string; `@file` chips
  travel once in `PromptBody.files` without duplicating into `pendingFiles`), or executes a
  leading `/command` chip via `POST /api/session/{id}/command` (restoring the draft, chips,
  and attachments on failure). Chips and mentions persist across session switches,
  request-bar parking, failed-send retries, and relaunch (`DraftState`, `DraftRecord`,
  `PendingPromptRecord`).
- **Session mentions** (OC-564, as desktop beta's `composer/model.ts`): `@` also lists root
  sessions (`GET /api/session?parentID=null&archived=false&order=desc&limit=50`, plus
  `search=<first word>` once typed; `OpenCodeClient.mentionSessions`). The empty search goes at
  once, a typed one after `100 ms`, and a new one cancels the last
  (`CancelID.autocompleteSessions`). Rows show the title and the project (or folder) and
  match desktop's `matchesSessionTitle` (each query word starts consecutive title words): 5
  recent with an empty query, 8 matches when typed, never this session or an incomplete ID.
  They sit after skills and subagents, before files; when nothing else matches, or the query
  holds a space, only sessions list. The open mention keeps single spaces
  (`detect(openMentionKey:)`) and closes as prose once its search answers with no match.
- A session chip reads `@<title>`; the prompt's text carries `@session:<id>` in its place
  (`ComposerAutocompleteChip.sentToken`), and later mention spans shift by the length
  difference, as desktop's `serializePrompt`. No part or metadata names the session. The
  outbox keeps the sent text and chips, so retries and relaunch resend the token while Edit,
  a cancelled send, and session switches show the title again
  (`ComposerAutocompleteDraftResolution.draftText(fromSent:chips:)`). Sent user bubbles
  render `@session:<id>` as session chips with titles (`SessionLink.marked(plain:)`), seeded
  from the chip on send; tapping one opens its session through `.linkTapped`, as a reply's
  session link does (`transcriptRowActions` covers every transcript row). The session lab
  serves `MENTION_SESSIONS` for this search and `GET /api/session/<id>`.
- Shape and behaviour tunables live under `composer.autocomplete.*` (`AutocompleteTunables`);
  the timing is the motion roles'. Under Reduce Motion the glass snaps to its resting height while
  content cross-fades (`Motion.reduced`, never slower than the spring it replaces); searching snaps
  heights, slots, and the highlight. `ComposerAutocompleteTests`, `ComposerAutocompleteMotionTests`, and
  `ComposerAutocompleteLabTests` pin the reducer, payload mapping, and per-frame glass trace.

## Pending requests (request dock, D-31 B)

- A pending request grows out of the composer on its glass: `RequestDockView` above the
  bar, growing and folding with it on an unbouncy spring, the session inset moving in
  the same render. Its content rises and sharpens in on `Motion.panelOpen`, and sinks and
  blurs on `Motion.microOut` before the glass folds (`lastShown`, kept until that fade is
  removed, never on a timer). Swaps in the row trade places on the same frame
  (`RequestBarSwap`, `Motion.swap`). The room above the bar is released once the fold's own
  animation completes (`requestPanelFolded`), never on a timer. Reduce Motion keeps the
  glass and fades.
- The composer's row becomes the answer (`RequestBar`). A call floats in the orb and
  leaves the composer, so the request docks there as without a call, with no arrival haptic.
  Kit's Oct 24 call showed “Needs your input” with no way to see the form. A request
  waits for dictation into the message to finish (`wantsRequestDock`). The dock and the
  call's “Needs your input” follow REST only: the voice agent's answer re-reads every
  screen's requests and the drawer's attention (`VoiceFeature.Delegate.requestSettled`),
  and a message steered into the session never clears them (`VoiceRequestDockTests`). The session's
  draft waits in `parkedComposer` and comes back unchanged; each page keeps its words
  (`answerDrafts`). Typing answers beside the choices; dictation works as usual. The
  inline 4-line field sizes its cap from the TextKit line stride
  (`ceil(font.lineHeight + max(0, font.leading))`) and ensures document layout before
  pinning `contentOffset` to the bottom on programmatic updates so top-line ascenders
  stay unclipped and multiline dictation settles on the first layout pass. Disabled
  `Send`/`Next` uses `secondaryLabel` over `secondarySystemFill` so the circle stays
  legible in light mode.
- Permissions name the action from the tool call's `description` and fold what's asked
  to a one- or two-line summary (`PermissionSummary`: the command on one line, or the
  file and `+N −M`); tapping it (`request-summary`) shows the whole command or diff, which
  resets with each request. Allow Once (secondary) and Always Allow (primary) sit side by
  side at one regular size with 14 pt corners (`RequestTunables`), stacking when they
  don't fit. Tapping Always Allow opens a popover listing, whole and selectable, what won't
  ask again (a long list scrolls within `requests.permission.scopeMaxHeight`), with its
  own Always Allow that gives it (`request-always-confirm`, D-130); the scope is also the
  button's accessibility value. Deny (`RequestBar.decline(.deny)`) sits
  beside “Tell it what to do instead” and stays `Deny` when a reason is typed or
  dictated, sending `decision: "reject"` with the bar's text as `message` (since
  `Allow Once` and `Always Allow` sit in the panel above and the V2 permission reply
  route only accepts a `message` on `"reject"`). `RequestReviewView` handles multi-field
  or external steps (Dismiss, not Cancel). Global and MCP elicitation forms
  (`sessionID == "global"`) pass the active session's `location[directory]` when replying
  or cancelling and name their MCP server (or form title) instead of falling back to
  “Subagent”.
- Switching into a session whose snapshot was answering a request while a live standard
  call owns audio (or starting a call from a pushed subagent) ends `isAnsweringRequest` at once
  (`HomeFeature.finishDetailTransition`, `startCallOnTop`). When `SessionView` switches
  to a session with no docked request, it cancels any in-flight `requestPanelLeft` task
  and resets `requestRoomHeld`, `requestPanelLingers`, and `requestPanelHeight` (and
  `RequestDockView` clears `lastShown` / `arrivedID`), so stale panel room never inflates
  `composerArea` or the transcript's bottom inset.
- Panel: Back, caption, “1 of 3”, tray menu, ×; the question in a capped fading scroll;
  choices (`RequestOptionRow`). × and VoiceOver escape dismiss at once, carrying the
  typed words as `message`. The × is concentric with the panel's corner.
- The composer never grows past the header. The panel's maximum is a pure function of
  the room (`RequestPanelFit.panelCap`): the height between the top safe area and the
  keyboard, less the header and the composer's chrome outside the panel
  (`RequestPanelFit.chrome`: the composer area less the room, read from the capsule with
  and without it in the same frame, so it holds still while the room animates).
  `RequestPanelCap` lays the panel out at its ideal height or, taller than the cap,
  proposes it the cap, and its scrolling parts (`requestPanelPart`) give up the
  difference in priority order: the command, or the choices then the question, each down
  to a floor. Past the floors (a small phone at accessibility sizes) `RequestPanelFallback`
  makes the rest one scroll view capped at the room, with Allow Once and Always Allow
  pinned below it (capped at the first accessibility size so both fit). All in layout, so
  nothing is measured and fed back. The room the session keeps for the panel is its
  measured height clamped to the same cap in the same pass (`RequestPanelFit.room`), and a
  height change the keyboard made (the cap moving, or the parts' shorter caps with the
  keyboard up, even below the cap; `RequestPanelFit.Easing`) isn't eased, so the room and the panel
  never diverge while the keyboard moves.
  Overflowing, SwiftUI centred the composer area, so the pills covered the header and its
  container slid off its buttons, and neither the drawer button nor the title took taps
  (OC-471, `TapTargetAuditTests/testRequestBarTakesTapsAcrossItsTargets`,
  `RequestPanelFitTests`).
- A docked question or small form folds to a bar (p229, `RequestCollapse.swift`): a drag
  down on its header, or on its content scrolled to the top, folds it under the finger
  (`RequestCollapsePanRecognizer` fails otherwise, so the options still scroll). Let go,
  it settles on `Motion.release` carrying the finger's speed, folded past
  `threshold` (or on a `flick`), else back; crossing the threshold plays `.threshold`. The
  bar shows the caption, “N questions left” and ×; a tap or a drag up opens it. Permissions
  never fold (Allow would hide). The fold is per request in `collapsedRequestIDs`, kept
  across switches (`SwitchSnapshot.collapsedRequests`) and pruned with the request. The
  drag's progress stays in the view. `RequestCollapseLayout` is animatable and measures the
  open panel against the session's cap, never the folded height it's offered back (which
  shrank its scrolling parts and collapsed the travel mid-drag). Under the finger and
  through the settle the panel's height moves frame by frame, and `RequestPanelGesture`
  has the session's glass follow each height without easing: two springs drifted apart
  and clipped the header on the way open. Mid-spring the whole panel takes the drag
  (`contentShape`) and catches it either way (`isMidway`). The keyboard's swipe yields to
  any drag that starts on the docked panel or while it's held (`composerSwipeYields`).
  Its drag and settle reset when the docked request changes, the panel resets, or the
  panel goes mid-drag; a still finger keeps holding it. A subagent
  opened from its parent keeps its question's fold and page.
- At rest the fold is the reducer's (`collapsedRequestIDs`), drawn from the very pass it
  changes (`RequestDockView.fold`): the view's own `collapse` only moves under a finger
  or a settle, and is filed for its request (`collapseFor`) once drawn. A screen
  mounting on a folded question (a subagent opened from its parent), another request,
  or a session coming back never lays out a pass open over a folded question. That pass's
  height reached the glass after the fold's (geometry callbacks can land a pass late,
  and the change back is never reported), and the glass stayed at the open panel's
  height over the bar (#359). The glass takes the panel's height as last laid out
  (`RequestPanelCap` → `RequestPanelGesture.laidOut`), never a delivered one, and a
  request docking again while its panel still fades takes that height at once: a fold
  or page that changed while it wasn't docked wasn't the glass's to follow, and the
  panel's height may never change again (`RequestDockGlassTests`).
- A reply that didn't reach the server keeps the answer (`failedReplyIDs`), turns Send into
  Retry (`arrow.clockwise`), and shows one quiet secondary line, “Couldn’t send
  answer/reply”, with the server's reason only when it says more than unreachable. The
  line fades with the panel's ease, never red. Denials and dismissals read
  Denied/Dismissed in secondary, never red Failed. A failed × reads “Couldn’t dismiss
  request” (`failedDismissalIDs`) and leaves Send as it was. A folded question unfolds to
  show any failure, a validation one included.
- A form reply or dismissal that failed after it may have reached the server, or got a
  409, reads the form back (`requestFormState`): settled with the same answer (or the same
  reason) is success, still pending is sent once more, and settled otherwise or gone (404)
  is final (`requestSettled`, “Already answered elsewhere”): no Retry, Send disabled, and the
  request stays docked with its error and words (`settledRequestIDs`) until × clears it
  locally, with no DELETE (docs/network-resilience.md).
- `.attention` haptic when a request docks, only on the top screen and not during a
  call.
- `ApprovalFlowTests` (`scripts/approval-fixture.py`), `RequestAnswerTests`.

## New session (draft)

- The header capsule reads **New Session** over its project; the draft and the session
  it becomes share that view, and the draft keeps the menu's 44 pt slot
  (`holdsSessionMenuSlot`), so the first send moves nothing. The transcript and screen
  task (`taskIdentity`) continue into the session (`draftBecameSessionID`), while a new
  draft opened from another draft (or after switching servers, or during a live call or
  recording that keeps `navigationID`) gets a fresh task identity (`server.persistenceID` +
  `visit`) so its model catalog loads.
  `NewSessionLabTests.testSendingFromADraftHoldsTheHeaderAndTranscriptStill`,
  `NewSessionLabTests.testNewDraftFromADraftLoadsModelsAndEffortControl`.
- Above the composer (an overlay; insets unchanged): up to five recent projects
  (`recentProjects`) and **All Projects**, the chosen one marked beyond colour. The
  draft always shows its control row. Focus, content, dictation, or the attachment menu
  folds the list to the chosen row (`DraftProjectStack`, `DraftProjectFade`), which then
  opens the Project sheet. Reduce Motion cross-fades. The list leaves after the first
  send (`canChooseProject`). Test faded rows with `isHittable`.
- Haptics: choosing a different project, in the list (`draftProjectTapped`) or the
  Project sheet, plays `.selection`; the chosen one, opening the sheet, and a shortcut or
  the voice agent moving the draft (`projectPicked` outside the sheet) stay quiet.
  `HapticsAuditTests`.
- **Choose Folder…** (`FolderBrowserFeature`): one `GET /api/fs/list?path=` per folder,
  never with a location; resolve entries against the answer's `location.directory`.
  Errors: “Couldn’t Open Folder” with Try Again. Choosing only sets the draft's project
  (`OpenCodeProject.folder`); the first send creates the session.
- A draft picks its model as the TUI does (`OpenCodeModelCatalog.newSessionModel`):
  the `model` set in OpenCode's config (`GET /api/config`, the last document naming
  one), else the most recent model picked on this phone that the catalog still offers
  (`recentModelIDs`: picks from the picker, the session sheet and the voice agent's
  `switch_model`), else the model of the person's last root session on this server
  (Home's list, newest `updatedAt`, archived ones aside), else the server's default
  (`GET /api/model/default`, which without a configured `model` is just its newest
  model, often a new free alpha). The last session's model stands in for the TUI's
  recents (`model.json` on the computer), which the server doesn't expose: someone who
  has never picked on the phone starts where their other clients do, not on whatever
  launched last. It comes after the phone's recents so one session's one-off model
  never outranks a pick. Each starts at the level last picked for that model
  (`modelVariants`; none remembered is the default level, or the configured or last
  session's variant). An unread config (a cold location timing out) names no model:
  the server's default never counts as configured, or its newest model would beat the
  person's picks. It arrives with the draft's catalog read; until then the chip reads
  **Model** and a send leaves the model to the server. Until a pick replaces it
  (`automaticModel`), each later catalog read chooses again, since a cold server's first
  list can lack the providers that offer the usual model. `NewSessionDraftTests`,
  `SessionFeatureTests+ModelPicks`.
- A call can start on a draft: an empty session is created under a client-minted ID
  (`callSessionID`), and the call moves onto it when it lands
  (`VoiceFeature.Action.draftSessionCreated`). `NewSessionLabTests`.

## Sending, the outbox, and Stop

- Sending never waits for the server. Each send shows at once (bubble, steering row, or
  pill) and goes to `PromptOutbox`: app-lifetime, one lane per session, one post at a
  time, in order. A draft's lane goes to the session its first send creates (a
  client-minted `ses_` ID, so a retried create can't duplicate).
- Retryable failures retry silently under the same ID on `RetryPolicy.send`; the
  message reads as sent and retries go to `AppLog` only. Any other failure, or the end
  of the window, is a failed send (Retry, Edit, Delete) that holds its lane; later
  sends read “Waiting to send”. Retry resends from its own place.
- A send whose folder is gone (404 `LocationNotFoundError`, “The folder is gone”) offers
  **Move to <project>** in Retry's place when the session's project lives elsewhere
  (`missingFolderMoveTarget`, resolved from `State.projects`): `POST /api/session/{id}/move`
  (`idempotency: .unsafe`), then resend under the same ID (`movingFailedSendID` shows
  “Moving…” and holds Move and Retry; a refused move reads “Couldn’t move session”). A
  move—ours or SSE `session.moved`—updates the directory across Home, open screens, and
  any live call without retargeting it, restarts requests, missing models, and shells in
  the new folder, and keeps it over in-flight or message reads (`Refresh.directoryChanged`).
- Delete, Move to Queue, and Send Now are recorded on the outbox item (they survive
  switches), applied before posting or via `DELETE`/`PATCH …/inbox/{id}` after. If the
  server refuses, the send stays as the server has it.
- A screen opening on a session lays the outbox over its cache or Home's snapshot
  (`restoreOutbox`): in-flight sends and sends admitted in the last two minutes.
  Admissions recorded from voice retain their row and echo protection, but carry
  `ownsRun: false` through restoration. They never keep the composer's
  `isAwaitingReply` alive: the call and server track that work independently, so
  server idle can settle a typed send while a voice row still awaits its REST echo.
- Typed drafts (including a new session's chosen project, inline media, Pasted Text
  cards, and shared locations; staged non-image files remain in temporary storage and
  are kept in memory across in-process session switches), unsent outbox lanes, and
  failed sends (`UndeliveredPrompts`) persist across background termination and relaunch
  via `ComposerPersistence` (`OpenCode/Composer/ComposerPersistence.swift`, keyed by server ID
  and session ID, with an in-memory `testValue`). `HomeFeature.State.sharedDrafts` and
  `SessionFeature.State.familyDrafts` read and write through `ComposerPersistence` so a
  session's composer has a single source of truth across shares, dictation, subagent
  stacks, family switches, and Catch Up. Typing is debounced (500 ms) off the main path
  and flushed on `scenePhase` background (`Application Support/OpenCode/composer-state.json`
  and inline attachment blobs in `ComposerAttachments/`). Encryption at rest relies on
  iOS Data Protection (`FileProtectionType.completeUntilFirstUserAuthentication`, with
  `isExcludedFromBackup = true`); draft
  text is never logged. On relaunch, pending and failed prompts restore into
  `PromptOutbox` and `UndeliveredPrompts` with their original client-made `messageID`
  and `newSessionID` (`reconcileFirst: true`), so resuming or retrying never duplicates
  a session or message. Persisted state and unreferenced attachment blobs are cleaned up
  when a prompt settles, when a session or server is deleted, or when an entry goes
  stale after 30 days. An attachment's bytes never change for its ID, so each blob is
  written once (a failed write goes again on the next flush) and typing only rewrites
  `composer-state.json`; the blob directory is cleaned when the set of referenced
  attachments changes and once after launch. A flush writes new blobs, then the
  manifest, then deletes blobs it no longer names; if a blob or the manifest fails,
  the previous manifest and blobs stand and the flush stays dirty to retry. A state
  file that exists but can't be read yet (before first unlock) is never treated as
  empty: edits wait and the next call reads it again. The writer keeps in memory only the bytes
  a draft, outbox prompt or failed send still refers to, letting the rest go as each
  flush lands; `PromptOutbox` lets go of a delivered send (and its bytes) once its
  two-minute window passes. `ComposerPersistenceTests`, `ComposerAttachmentPersistenceTests`.
- A session's waiting model pick (`pendingModel`) and its pending requests' answers in
  progress (`formAnswers`, `questionPageIndices`, the bar's `answerDrafts`) persist the same
  way (`SessionStatePersistence.swift`, `sessionStates` in the same file): the pick comes
  back when the session opens, the answers when its requests arrive. Session switches keep
  the bar's drafts in `SwitchSnapshot`. Failed and uploading files are not kept.
  `SessionStatePersistenceTests`.
- **Stop** stays live while stopping (only a tap stops; a longer press does nothing,
  voice.md) and sends `POST …/interrupt?resume=true`:
  waiting steering messages start the next run; queued ones stay. Stop's effect is the interrupt's only retry layer
  (`RetryPolicy.request`, client calls `.once`); since interrupt isn't idempotent, it
  reads the session before retrying after an ambiguous failure. It runs under a
  background task, then reads `/api/session/active` (and the inbox) at 1, 2, 4, 8 s.
  Never read in the background.
- Each Stop is one generation (`runWorkGeneration`); nothing it does touches a later
  run. If it never takes: “Couldn’t stop session”. An interrupted run ends neutral
  (Interrupted), never Failed.
- Stop also stops the outbox: sends not yet posted become failed sends (“Interrupted before
  it was sent”); a send mid-post finishes that attempt only. Stop never interrupts
  again on its own.
- A message from this phone waiting in the inbox keeps Working up across a run's end;
  if nothing runs 1.5 s later (`runStateRead`), a leftover steering message offers
  **Send Now** (queue, then steer, to wake the session).
- On a draft: once the session exists, Stop is that session's Stop. Before, creation
  and unsent sends are called off and their content returns to the composer.
- A root session whose server drops
  shows a pill right above the composer that retries
  ([drawer-and-settings.md](drawer-and-settings.md#server-flow-oc-582)).
  It doesn't change sending: whether offline sends queue or are blocked is still open.

## Pasted text (`PastedText`, `PastedTextViews.swift`)

- A paste over 12 lines or 1,000 characters never enters the field: it becomes a
  **Pasted Text** card attachment (name, “N lines”, two-line mono preview). Shorter
  pastes stay inline. No undo back to text.
- Wire format: an inline `file` part, `data:text/plain;base64,…` named “Pasted Text”,
  never inlined into `text`. Read any inline `text/plain` file back as the card.
- It rides the outbox like any attachment. Never rescan a paste: read bounded prefixes
  and compute `PastedTextSummary` once.
- A sent card opens `PastedTextViewer` (Copy, Share): the code viewer, or a read-only
  `UITextView` past 2 MB or a 16 KB line.
- While answering a request, a long paste goes in as text and images are ignored
  (`takesPasteAttachments`). `PasteCardLabTests`.

## Background work

- The capsule above the composer mirrors the TUI footer: “1 subagent · 2 shells” (no
  “working”). It morphs into `BackgroundWorkPanel` and back as one piece of Liquid
  Glass: two views in one `GlassEffectContainer` sharing a `glassEffectID`, swapped in
  one `withAnimation` (`.matchedGeometry`; `.materialize` under Reduce Motion). Never a
  stand-in glass or opacity on the glass. The pill row keeps only an invisible
  stand-in (`BackgroundWorkCapsuleSpace`).
- Background jobs follow the desktop (`createSessionBackground`): one
  `GET /api/experimental/job?sessionID=…&descendants=true&status=running`
  (`refreshJobs`) when the session opens or is picked in its family, the stream
  reconnects, the app returns to the foreground, or work moves to the background, then
  `experimental.job.updated` events; never on the watchdog or any timer. Updates that
  race a read are re-applied over its list (`jobChangesDuringRefresh`). Each screen
  keeps only its tree's jobs, and Home's switch snapshots keep theirs current. A
  subagent stays listed while it runs or any running job is owned in its tree (a
  subagent job belongs to its child); its Stop interrupts it if running and cancels
  those jobs. The session's own backgrounded Code Mode scripts count as “1 script”
  with a row (the code's first line, else the job ID) whose Stop cancels the job. The
  capsule and panel read subagents · scripts · shells. With only scripts running the
  capsule shows the plain busy orb (`AgentActivityGlyph`, `.running`), as the desktop's
  chip does; each script row keeps the `</>` glyph. Stop shows progress until it
  lands; a failure plays `.error` and notes “Couldn’t stop script” (or subagent).
  Image and video jobs never show on their own. No subtitle.
- Its continuous rounded rectangle explicitly caps the glass radius at half the
  visible height (17 pt on the 34 pt capsule, easing to 28 pt on the panel).
  Interactive Liquid Glass must not rely on the resting path's corner clamping:
  an oversized radius produces pointed inner ends while pressed. Content is clipped
  before glass, leaving its press growth free; the whole label keeps its rectangular
  44 pt minimum tap target. Composer banners likewise cap their radius at 26 pt for
  their 52 pt minimum height.
- Count every running descendant, as the TUI does. The family read walks children
  from the root (capped at 100 sessions), then follows each running session's
  parents (`GET /api/session/{id}`, links cached) so one past the cap or under an
  unlisted parent still joins. Every open screen, pushed subagents included, hears
  every run start and end, listed or not; those seen while its read is in flight are
  re-applied over the read's older active status
  (`runChangesDuringAFamilyReadSurviveItsOlderActiveStatus`). A start of a session
  the screen hasn't listed, but that Home's parent links (from `session.created`)
  place in its family, reads the family again: the ancestry pass only follows what
  the read's active status reports running
  (`anUnlistedSubagentStartingRereadsEveryFamilyItJoins`). Those event-driven
  reads (a subagent created, a new stream, a new root) never restart the walk in
  flight: it finishes and at most one more follows it (`CoalescedRead`), so a burst
  of subagents walks the family twice, not once per subagent. They read the family
  only; a new stream relists shells on its own (`eventStreamConnected`).
- The panel is measured before it morphs. Orbs, shell glyphs, and timers keep moving
  through the morph; only accessibility waits for it to land.
  `testBackgroundWorkGlassStaysThroughTheMorph` (`-lab-glass-trace`).
- Dismiss on outside tap, downward drag, or VoiceOver escape; not a system `Menu`.
  Dragging down on the open panel tracks the finger (`BackgroundWorkDrag`,
  `BackgroundWorkDragController`, `BackgroundWorkTunables` under `composer.backgroundWork.*`),
  translating down and scaling down slightly toward the capsule's frame (`dragScaleSpan`,
  `dragMinScale`) with upward rubber-banding (`MotionRubberBand`, `upwardRubberBand`) and a `.threshold`
  haptic when crossing `dragCloses`. Releasing past `dragCloses` or `throwCloses`
  morphs the single Liquid Glass surface from its dragged frame back into the capsule,
  carrying release velocity into `Motion.panelClose`, unbouncy (cross-fading under Reduce Motion);
  releasing above the threshold springs back open on `Motion.release` (`SpringSolver` +
  `MotionDisplayLink`), and regrabbing mid-return catches the panel where it is while
  tapping the capsule mid-close re-opens it. A scrolled list scrolls to its top before
  handing the drag to the panel.
  `testBackgroundWorkPanelDragsDownAndMorphsBackIntoCapsule`.
  Rows keep titles on one line; subagents open their session; shells open
  `ShellOutputView`.
- Count a shell once it outlives its tool call, is a user `!` command
  (`metadata.background`), or was listed with no owning call. Re-list
  (`GET /api/shell`, open session's directory only) on open, reconnect, and family switch.
- **Shell glyph** (`ShellGlyph`, R1 Glide): a `>` on the orb's LED disc whose chevron laps with
  momentum driven by the capture's byte rate (`ShellOutputMeter` → `ShellOutputFeed`).
  Pauses when hidden or inactive, still under Reduce Motion, hidden from accessibility.
  At rest on the prompt with no output coming (an idle dev server) its timeline stops
  (`ShellGlyphModel.isResting`: nothing it would draw still changes); output growing
  wakes it, from its probe or its sheet's reads (`outputEnd`). The probe
  (`ShellGlyphPoll`) reads the capture's size every second while a shell grew in the
  last 30 s, every 3 s once all have sat unchanged, and stops with the glyph: the
  capsule's glyphs and probe hold while the session isn't drawn (`DrawnProbe`: a
  pushed subagent or web page at rest, Catch Up, Settings). `shell-glyph` checkpoint.
- **Subagent orb** (`AgentActivityGlyph`, `ActivityGyro`, `GyroPhosphor`): states morph
  with momentum and never double back; Done and Failed stop once settled; still under
  Reduce Motion (`AgentRevealAndOrbModelTests`). State is derived in the view layer
  (`SubagentActivity`) from app state and `AgentActivityLedger`.
- **Shell output** (`ShellOutputFeature`) pages `GET /api/shell/{id}/output` by byte
  cursor. Poll only from the sheet's `.task` while active: status first, then drain to
  `size`. Open on the last 256 KB, retain 1 MB while tailing, Load Earlier up to 4 MB.
  The text view edits only its ends as it tails, past 1 MB too: new bytes appended,
  trimmed ones deleted from the front, so what stays keeps its layout
  (`ShellOutputTextView.Coordinator.render`); only Load Earlier replaces it.
  Follow the bottom only until the reader scrolls up. Stop Shell confirms, reads the
  last page, then `DELETE /api/shell/{id}` (which discards the capture: keep what's
  shown).
- **Move to Background**: a steering send (or Send Now) while a foreground shell
  runs claims it once (`claimAutoBackground`) and the outbox backgrounds it
  (`POST /api/session/{id}/background`) just before posting the steer. Unused claims
  lapse. Queued sends never move work; moved work isn't moved again; a failed call is
  silent and not retried. Voice steers do the same via
  `OpenCodeClient.moveToBackgroundBeforeSteer`.
- The manual Move to Background action is hidden (`MoveToBackground.showsManualAction`
  off; no 3 s timer runs). Turned on, it sits at the Working line's trailing end after a
  foreground shell has run 3 s, with a VoiceOver action; no pill.

## Hide Unused Models (experimental `hideModels`, OC-510)

- **Settings › Models** (shown only with the experiment on, after Composer) lists the
  server's providers (`GET /api/model` with no directory) with a summary (“All”, “4 of
  12”, “Hidden”). A provider's page has **Show <Provider>** and a searchable switch per
  model. A segmented choice at the top picks **Hide** (switch off what you never use) or
  **Only Show** (switch on what you use; nothing chosen yet lists everything). Each
  choice keeps its own list; a hidden provider hides all its models in both.
  Only Show counts only chosen models the catalog still offers: with none
  left it lists everything. Once the catalog loads, **No Longer Offered** lists
  chosen models and providers the server has dropped, with **Forget Unavailable
  Models**. **Show Every Model** forgets the server's choice.
- Stored on this iPhone per server (`@Shared(.modelVisibilityByServer)`, keyed by
  persistence ID, `ModelVisibility`), written only by `ModelVisibilitySettingsFeature`.
- One Picker reads `SessionFeature.State.pickerModels` (the visible models plus the
  current one); its list's foot shows **Show All Models** with “N hidden”
  (`OnePickerShowAllCell`), which lists everything until the picker closes
  (`showsAllModels`, then **Show Fewer Models**). While any model is hidden it shows that
  row instead of **No Models** or the search empty state, even with nothing left to list.
  Voice still lists the whole catalog. Off, it reads `models` exactly as before.
