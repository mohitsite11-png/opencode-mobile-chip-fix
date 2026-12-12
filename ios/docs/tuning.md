# Tuning: dialling in visuals live

For values that have to be just right (an edge's blur and fade, a spring), the app
reads them from one registry that can be changed while you watch: on the phone in a
floating panel, from the Mac on a web page, or by an agent from the terminal.

The folded panel keeps its 34 pt glass face inside a 44 pt rectangular tap and
VoiceOver target. Its placement and pass-through window measure that full target.
The tucked tab has a 22 pt glass face inside an on-screen 44 pt-wide target;
expanding its content shape past the screen edge does not count toward that minimum.

```
 code: Tunable("drawer.edge.fade", default: 19)  ──reads──▶  TuningStore (phone)
                                                              ▲   │ every change
        panel on the phone ──────────── set ──────────────────┘   ▼
        tune page / tune.ts on the Mac ── set ──▶ tune-server ◀── socket (tailnet)
```

## Declaring a tunable

Declare it once, where it's used, in a `nonisolated enum` named for the feature, and
read `.value` (in a SwiftUI body it redraws when the value changes):

```swift
nonisolated enum DrawerTunables {
  static let recedeScale = Tunable<CGFloat>("drawer.depth.recedeScale", "List recede scale", default: 0.96, in: 0.85...1, step: 0.005)
}

let scale = DrawerTunables.recedeScale.value
```

Timing isn't a feature tunable: a moment names a `Motion` role (`docs/motion.md`), and
only the signature moments declare their own `TunableSpring`.

- Types: `CGFloat`, `Double`, `Int`, `Bool`, and string enums (`enum Style: String, TunableChoice`).
  `TunableSpring` is two numbers, `<key>.duration` and `<key>.bounce`.
- The key's first segment is its group in the panel, the second its section.
- A new section in the Catch Up, Composer or Transcript group goes in its Tunables enum's
  `sectionTitles` (in registration order), beside the tunables; `TuningTests` checks each group
  shows exactly the union of its enums' titles, so the test itself doesn't change.
- `projectPicker.*` is included in the Session and Composer playground contexts.
- Reducers read through the dependency: `@Dependency(\.tuning) var tuning`, then
  `tuning.value(of: DrawerTunables.recedeScale)`. Tests get a fresh store at defaults.
- Keep each declaration on one line in this form: `tune.ts bake` rewrites its
  `default:` literal.
- A tunable appears in the panel once it's been read with tuning on. One read only
  mid-animation can be registered up front with `TuningStore.shared.register(…)`.

## Presets

The composer's **Empty Send** card (`composer.send.presets`) has four live options:
1 Today, 2 Ghost, 3 Faded White, 4 Thin Ring. They apply to the plus menu;
type/clear text with Voice off to compare the fixed-slot crossfade.

To compare whole layouts rather than one knob at a time, declare numbered
variants beside the tunables. Each names the values it sets; the first is
usually what shipped and names none:

```swift
nonisolated extension DrawerTunables {
  static let spacing = TuningPresets("drawer.spacing", "Spacing", [
    TuningPreset("Today"),
    TuningPreset("Compact", rowHeight.preset(38), rowEdge.preset(8), rowFont.preset(.callout)),
    TuningPreset("Airy", rowHeight.preset(52), rowGap.preset(4)),
  ])
}

TuningStore.shared.register(DrawerTunables.spacing)   // where the tunables are read
```

- The panel shows a set's presets as numbered chips at the top of its group
  (`1 Today`, `2 Compact`, …), the one the current values match marked.
- Applying one sets every key any preset in the set names: to its value, or
  its default where this one doesn't name it. Switching never leaves another
  preset's values behind; keys no preset names are left alone. They land in
  one change, so views redraw once.
- Registering a set lists every tunable it names, so the panel has them all
  before their views first draw.
- The plus menu registers its ordered catalogue before its presets, preserving
  descriptor order.
- A slider moved afterwards matches no preset; tap one again to return to it.
- Presets live on the phone. The Mac sees the values they set as ordinary
  changes, and `bake` writes whatever is current.

The wire keeps a preset intact: card picks send `preset`, and global feels send
`setValues` with a map of keys to values (`null` restores a default). The phone
validates the values, commits one registry revision, persists once, and replies
with one `values` map. Its hello advertises `setValues`; an older phone still
receives individual `set` commands. The existing single-key and CLI routes are
unchanged. The page consumes snapshots at most once per animation frame and only
fetches the Swift dump while Changed Values is open or Copy is pressed.
The server advertises `values` in its welcome too; a phone connected to an older
Mac still commits presets atomically but sends individual legacy value echoes.

### Measuring preset latency

`scripts/bench-tune-browser.ts` records Chrome traces and per-switch metrics at
1440 × 900, with one warmup and eight measured rounds. It switches Native →
Lively → Compact → the Arrivals card's Snappy preset, first with a frozen socket
(no peer feedback), then against a paired native playground. It checks that every
native value settles, captures both appearances, and fails on browser errors.
Install Playwright in `.lab-output/browser`, set `BENCH_URL` and `BENCH_OUT`, and
run it through `hivemind run --kind browser` against an isolated tune server.
The native DEBUG launch flag `-lab-tuning-perf YES` logs content-free apply timings
and playground observation passes through `AppLog` (`tuning_perf`). A body pass
is not a display-present timestamp. Keep baseline and candidate on the same
browser worker when comparing absolute milliseconds.

The drawer's spacing (`drawer.row.*`, `drawer.section.*`, `drawer.shortcuts.*`,
`drawer.header.*`, `drawer.footer.*`, with `drawer.edge.topGap`/`bottomGap`/`fade`)
has four: 1 Today, 2 Compact, 3 Comfortable, 4 Airy. Text sizes are Dynamic
Type styles (`DrawerTextStyle`), so they keep scaling, and the leading edge
is derived (`DrawerMetrics.leadingEdge` = `rowEdge + textInset`), so the title,
headers, shortcuts and rows stay on one edge however they're set. Drawer motion
(`DrawerTunables`) also exposes `drawer.depth.recedeScale`, `drawer.dim.dark`,
`drawer.dim.light`, and `drawer.dim.power`; its springs are the Motion roles.
Streamed text reveal (D-53, `transcript.textReveal.*`) has three presets
(`transcript.textReveal`: 1 Today · chunk fade, 2 Soft Frontier Sweep, 3 Focus
Frontier) and knobs for duration, frontier feather (×), focus blur radius,
phosphor lift, and per-chunk stagger; each chunk reads them as it arrives, so the
next chunk of **Stream Reply** shows a change. Title loading (D-54,
`session.titleLoading.*`, style `session.title.loadingStyle`) has four (`session.titleLoading`: 1 Today · Breathing,
2 Shimmer Sweep, 3 Phosphor Pulse, 4 Letter Wave) with breath min opacity (the
breath's period is the shared `motion.ambient.breathPeriod`), the shimmer / wave period, and the length of the playground's **Title
Loading** replay (`tune.ts replay title`).
The session header (`session.header.*`) has five presets (`session.headerStyle`:
1 A · Current, 2 C · Fade Only, 3 D · Heavy, 4 F · Recommended, 5 G · Codex)
alongside its blur, wash, and layout/typography knobs (`titleInset`,
`buttonSize`, `titleFont`, `projectFont`).
Cold launch (OC-525, `launch.*`, `LaunchTunables`) registers the content crossfade
(`launch.fade.duration`, 0–120 ms, default 0: a hard cut from the blank launch
background to content; a non-zero fade eases out) and `launch.timeout` (1.5 s, how long
the cover waits before showing the app's own loading or offline state). Reduce Motion
always cuts.

## Screens and groups

Session loading (`mark.loading.*`, OC-516) exposes delay (0.3 s), minimum time shown
(0.4 s from the start of the entrance), fade in (0.2 s) and hand-off fade (0.15 s). The
pulsing chat-bubbles glyph reuses `transcript.empty.breath*` and `glyphSize`. Timing is shared by the live row and its
leaving copy; minimum time also allows the entrance to finish if tuned longer.

The panel lists only what's on screen. A screen names itself with
`.tuningContext(_:)`, and a context lists its groups (a key's first segment);
by default a context's only group is its own id:

```swift
extension TuningContext {
  static let voice = TuningContext("voice", groups: ["voice", "scope"])
}

VoiceView(…)
  .tuningContext(.voice)   // the panel shows voice.* and scope.* knobs here
```

`HomeView` names the drawer (`drawer`), Catch Up (`catchUp`), Settings
(`settings`) and the session (`session`, `composer`, `transcript`). To add
knobs for something you're iterating on, key them with its screen's group,
or declare a context with a group of its own. The Motion group (`motion.*`, the
motion roles) follows every screen's own groups, since the roles move everything; it
registers as soon as tuning turns on. **All** in the panel's header
stacks every group (this screen's first) for the rare cross-screen tweak.

Each group is a collapsible section. Its header has a dice button (`die.face.5`)
that rolls every tunable in the group to a random valid value within its
declared range and step as one undoable change (**Undo Roll** puts the previous
values back), and its `…` menu has **Copy Values** (a compact `key = value`
block with the group and app build), **Copy as Swift**, **Reset**, and **Hide
Group**: once a group is settled (baked with `tune.ts bake`, or just done
with), hide it and the panel stops listing it; its values stay applied.
**Hidden Groups** in the header's `…` menu brings one back. Hidden groups,
folded sections, values, and where the panel sits are all kept across launches.

## Who gets it

Tuning is a runtime switch, not a build flavour. **Debug builds** always have
it. **TestFlight and App Store builds** have it only while **Settings ›
Diagnostics › Developer Mode** is on (`TuningAccess`), whose footer names the
gesture; turning Developer Mode off turns tuning off. Off, each `.value`
returns the default after one atomic load (and an observation access, so
views already on screen redraw when tuning turns on); there's no window, no
socket, and nothing registers. **Turn Off Tuning** in the panel's `…` menu
switches it off again (values read their defaults until the gesture brings
it back; overrides are kept).

## On the phone

A **three-finger double tap** or **four fingers held for 0.45 s**, anywhere,
turns tuning on (if it was off) and opens the panel, with a confirmation
haptic; the same gesture closes it. The recognizers sit on the windows, never
delay or cancel a touch, and recognize alongside everything else
(`TuningGestures`). In a focused text field iOS takes the three-finger double
tap for Undo, so hold four fingers there.

The panel is small and floats like picture-in-picture, in a window of its own
that takes touches only inside itself, so the page and its gestures keep
working around it:

- **Rows** are one line each: label, slider (or switch, or menu), and value,
  orange once changed. Tap a changed value to reset it. Presets show as
  numbered chips at the top of their group.
- **Drag** the header (its title) and **throw** it: it settles against the
  side the throw carries it toward, at the height it carries it to, into a
  corner near the top or bottom (`TuningPlacementLayout`), on `Motion.release`
  from the throw's speed. Folding, tucking and unfolding run on
  `Motion.panelOpen`/`panelClose`, and riding the keyboard on `Motion.keyboard`.
- **Thrown past an edge**, it tucks into a slim tab there. Tap the tab, or
  pull it inward, to bring the panel back.
- **Collapse** folds it into a pill naming the screen and how many values
  are changed; tap to unfold.
- It stays inside the safe area and above the keyboard, and keeps its side
  and relative height through rotation.

### Slow Motion on the phone

For recording an animation on the phone itself:

- **Slow Motion** at the top of the panel sets `1×`, `0.5×`, `0.25×`, or `0.1×`
  (`AnimationTimeScale`, the same clock the Mac's Slow-Mo drives; each shows the
  other's choice).
- A **two-finger triple tap** anywhere toggles `1×` ↔ the last slow speed
  (`0.25×` until another is picked) without opening the panel, turning tuning on
  if it was off. It needs exactly two fingers, so it never trips the three- or
  four-finger gestures, and like them never delays or cancels a touch.
- While slowed, a small orange speed tag (“0.25×”) sits just under the Dynamic
  Island; it takes no touches and goes at `1×`.
- The speed survives backgrounding, so start a screen recording from Control
  Centre, come back, and flip it. A relaunch, or turning tuning off, returns to `1×`.
- The system keyboard renders in its own process and does **not** slow down; the
  app's own keyboard-following motion does.

### Playgrounds (no server needed)

In Debug builds and TestFlight builds with Developer Mode on, **Settings ›
Developer › Playgrounds** (plus `-tuning-playground
transcript|session-list|composer|motion|onboarding` and `bun scripts/tune.ts playground …`) open
five in-app playgrounds. All but Motion are backed by an isolated in-memory fixture client:

- **Transcript Playground** (`transcript`, `session`, `composer` groups): every
  transcript row kind (day/time stamps, plain/foldable/attachment/pasted-text/voice/agent
  user bubbles, grouped steering + queued pill, Markdown headings/lists/quotes/code/tables/math/Mermaid/files,
   `Used N` tool groups and their bands, tool image collages, link previews,
  compaction states, model switch, `New` divider, run errors, and `Working` orb) with
   Mac-controlled arrival replays (`Stream Reply`, `Steer & Promote`, `Tool Burst`, `Send`,
  `Disclosures`, `Jump`) at adjustable event speed (`0.25×`–`2×`).
- **Session List Playground** (`drawer` group): the real drawer with preset scenarios
  (`Rich Mix`, `Busy Fleet`, `Dense (50)`, `Minimal (3)`, `Empty`, `Offline`) and quick
  toggles for `Catch Up` / `What’s New` shortcuts, `Pinned` / `Recents` sections, long
  titles, and muted rows.
- **Composer Playground** (`composer` group, organized into **Size**, **Spacing**,
  **Controls**, and **Level** sections with **1 Today** and **2 Compact** presets, and
  **Bottom Spacing**: **1 Today** (Snug, baked), **2 Previous** and **3 Tight**, how far the composer sits
  off the screen's edge and the pills off it; stills via `scripts/composer-spacing-stills.sh`):
  jump to any composer state (`Empty`, `1 Line`, `Multi-Line`, `Attachments`, `With Pills`,
  `Running (Stop)`, `Keyboard Up`), dictation state (`Hold to Talk`, `Locked (Streaming)`,
  `Cancel Armed`, `Finishing`), voice call state (`Connecting`, `Connected Idle`,
  `You Speaking`, `Agent Speaking`, `Both Speaking`, `Muted`, `Reconnecting`,
  `Streaming Captions`, `Call Needs Input`, `Call Ended`, `Call Failed`), or docked/floating
  panel (`Permission Dock`, `Question Dock`, `Model List`, `Level (Bars)`, `Level (Pill)`,
  `+ Menu`, `Photo Card`), or play the full **Play Call** / **Play Dictation** sequences.
  It always shows the Grow from Composer model picker and the Plus Menu sheet morph, whatever the
  Experimental switches say, and lists the **Launch Bloom** (`launch.*`), **Model Picker**
  (`modelPicker.*`: **Glass** springs and dim, **Rests** heights, rubber band and throw,
  **Reveal** fades and blur, the **Keyboard** handoff, the **Search** band and sticky header,
  **Rows**, and the **Level** picker's springs and stops; presets **1 Today** and **2 Snappy**),
  **Drawer** (`drawer.*`), and **Transcript** (`transcript.*`) groups alongside `composer.*`
  and `session.*`. **Open Picker** raises the keyboard, grows the list as the keyboard leaves,
  goes to the large rest and back, then folds as the keyboard returns; **Pick Level** opens
  the level picker and steps up and down; **Launch Bloom** (`launchBloom`, legacy replay name)
  holds the blank launch cover for 1 s over the live window, then cuts (or crossfades) to it;
  **+ Menu** (`plusMenu`), **+ → Photos** (`plusPhotos`), **Drawer** (`drawer`), and **Send**
  (`send`) replay those moments at the chosen render-time slow motion (`1×`, `0.5×`, `0.25×`),
  with an optional **Loop** toggle (`loop`). Pass `--sim-port <port>` to `scripts/tune-server.ts`
  to embed the live `serve-sim` simulator stream alongside the Moments cards.
- **Motion Playground** (`motion` group, `MotionPlaygroundView`): one live example of each
  motion role on one screen, built only from the motion primitives (docs/motion.md §1): a pill
  that pops in and out (**Micro**), glass growing from its button and folding back over a dim
  (**Panel**), a row that expands and collapses (**Layout**), a label and a rolling number
  (**Swap**), a press card (**Press**), a card you drag and let go (**Release**), a thumbnail
  flying to a wider slot (**Flight**), and a breathing glyph beside a sweep (**Ambient**), with a
  **Reduce Motion** switch for this screen only. The Motion group is in the panel on every
  screen, so tune a role here, then check it where it's used.
- **Onboarding Playground** (`onboarding` group, `OnboardingPlaygroundFeature`, D-72):
  sandboxed pairing flow (`Sweep`, `Relay`, `Echo` variants) across `Welcome`, `Story`,
  `Camera`, `Scan`, `Reply`, `First Session`, and `Fail` phases with tunable `SignalFieldRenderer`
  ripples, heartbeat, and page layout springs (`OnboardingPlaygroundFeatureTests`, `OnboardingPlaygroundLabTests`).
  It is a sandbox: the server is a timer, and a QR code from the real camera is only checked
  with `OpenCodePairingLink.decode`, never redeemed, stored or logged. No server, saved server,
  keychain item or setting is touched. The camera preview is real only when the app already
  has camera access (`OnboardingCameraClient`); it never asks for permission.

The phone has no playground selection or replay deck. Choose scenes, presets,
replays, event speed, slow motion and environment from the Mac page or CLI. Settings
entry points and launch arguments still open a playground. To leave on the phone,
summon the tuning panel with the three-finger double tap or four-finger hold, then
choose **… › Exit Playground**. The panel’s menu does not switch playgrounds.

## From the Mac (the main way)

The Mac's tune page is the first-class way to tune: the phone shows the app,
untouched, while the page holds the controls. Start the tune server, as a named
preview on Kit's Macs:

The page uses `knobs` (verified at `e5db5f1`, including slider/trackpad polish,
named presets, short labels, on-screen emphasis, and collapsible cards) through a
local dependency until its npm release. In a sibling
`../knobs` checkout, run `bun install` and `bun run build`, then in this checkout:

```sh
bun install --cwd scripts/tune-page
nexus run opencode-ios-tune -- bun scripts/tune-server.ts
```

`scripts/tune-page/index.ts` mounts knobs’ full-page controls with 300 px minimum
columns (four at a 1440 px viewport). Phone groups become sections; card-sized preset
sets or key prefixes become cards. Flat keys such as `numbers.blur` share one
Numbers card. Card IDs stay qualified, while their titles omit the section prefix.
The phone applies its named card presets; external state is synchronized without
echoing changes. Context and
hidden-group changes use `remote.update` to retain matching rows; value updates keep
their DOM and keyboard focus. Playground rows use `card.show`, actions are keyed by
label, and Motion Watch’s list is keyed by jump ID, so changes fold and reflow on
knobs’ own motion. Long choices use knobs’ compact menus; slow-motion and event-speed
choices remain one-tap segments. Card headers provide dice, reset and a context menu;
the Phone card offers Undo Roll for rolls made on the phone and restores hidden groups.
Motion Watch, reports and the geometry review player keep their
existing endpoints in custom cards. Click the player before using its arrow keys
or Space so they do not conflict with a focused knob’s keyboard controls.
The phone can take longer than a single slider update to acknowledge a whole feel.
The remote echo hold is five seconds; each key releases as soon as its value is
acknowledged, so partial snapshots cannot overwrite the keys still on their way.
The Title Loading replay uses the text-reveal build’s `title` command and is enabled
when the phone advertises `session.title.loadingStyle`.
Composer’s Open Picker and Pick Level actions use the model-picker build’s `picker`
and `level` replay commands. They become available with Model Picker set to Grow from Composer
and the phone’s `modelPicker` tunables registered.

It serves the page and API on loopback (nexus's URL,
`http://opencode-ios-tune.localhost:1355`) and listens for the phone on port 4791 at
this Mac's Tailscale address **and** its private network addresses (Wi-Fi, Ethernet,
a USB link), so a phone beside the Mac connects directly and one elsewhere over the
tailnet; no cable needed. `--no-lan` keeps it to Tailscale, `--lan` listens on every
interface. The phone's link names every address and the phone tries each in turn:
`opencode://tune?u=ws://<mac>.ts.net:4791/phone&a=ws://192.168.1.20:4791/phone&c=<code>`.

**Pairing.** Until a phone connects, the page shows a pairing card: its QR code, the
link, and the code. Pair once, either way:

- Scan the QR code with the iPhone's **Camera**; the `opencode://tune` link opens the
  app, turns tuning on, and pairs.
- Or copy the link and, on the phone, **Settings › Developer › Tuning › Pair With
  Mac** (Paste). The same section shows the Mac's status and **Unpair**.

The phone remembers the Mac and reconnects whenever tuning is on.

**Once paired**, the status line names the phone and build. Pair Another iPhone and
Changed Values stay folded until opened. Copy as Swift copies all changed values.
The page marks the groups on screen and dims the others; **Only On-Screen Controls**
filters to that screen. **Show Phone Panel** opens the phone’s floating panel.
Whatever the page does lands on the phone at once, and changes made on the phone
show on the page.

**Feel presets.** Every new card set starts with **Native**, the shipped defaults.
Motion cards offer **Snappy** and **Gentle**; spacing cards offer **Tight** or **Dense**
and **Airy**. Numbers adds **Lively**. The header blur offers **Soft**, **Crisp**, and
**Sheltered**; the edges offer **Clear** and **Soft**. Catch Up adds **Deliberate** and
**Easy** swipes and **Crisp** and **Soft** cards. Composer controls offer **Subtle** and
**Bold**, and Thinking Level offers **Pill** and **Track** when Model Picker is Grow from Composer.
The transcript’s **Typography** card (`transcript.typography.presets`, `transcript.typography.*`)
starts at D-52’s **Refined Standard** defaults (18 pt bold H3, 92% prose with 4.5 pt
leading, 3 pt code leading, 13 pt tabular list numbers, and 17 pt Used N / Working) with
**Before D-52**, **Crisp Technical**, and **Editorial** presets.
The session list’s **Sidebar Style** card (`drawer.list.presets`) holds every knob of the
list’s look (rows, headers, shortcuts, the title row, and `drawer.list.*`: header weight,
case and tracking, what separates Pinned from Recents, unread tone, read weight, the
selected row’s style, the search button’s size) and offers whole
styles rather than one feel: **1 Today** (D-66’s Sidebar Grey, as shipped: a larger
title and spacing, headline grey headers, a grey selection), **Quiet Hierarchy** (D-51’s
list, shipped before D-66), **Compact** (Slack and Linear), **Airy** (Things),
**Editorial** (Reader’s tracked capitals), **Mail** (taller rows set by weight, with
hairlines between sections) and **Sidebar** (Today with bold primary headers and an iPad
sidebar’s tinted selection). Try them in the Session List Playground (**Sessions**, scene
**Rich Mix**). Press **1–9** while a card has focus to choose one.

The page’s global presets combine those advertised choices across its displayed
controls: **Native** restores defaults, **Calm** uses Gentle and Soft, **Lively** uses
Snappy and Lively, **Compact** uses tighter spacing, and **Showcase** uses Airy layouts.
**[ / ]** cycles them. Hidden or filtered-out controls are left alone; older phones
keep their advertised presets. These combinations use the existing `set` command.
The Swift declarations live beside their tunables as `*.presets` sets, so copying,
the phone panel and `tune.ts preset` all see the same values.

Connecting to the Mac hides the tuning panel, pill, or tab by default. **Hide Phone
Tuning Panel** on the Mac can show it again, and the three-finger double tap or
four-finger hold still recovers it. This choice survives reconnects and relaunches.
Losing the Mac connection restores the panel’s previous visibility without changing
the saved choice. The playground deck never appears, paired or unpaired.

## How to give animation feedback

1. **Open the playground from the Mac.** On `http://opencode-ios-tune.localhost:1355`, pick **Transcript**, **Session List**, or **Composer** in the **Playground & Slow Motion** card. **Hide Phone Tuning Panel** leaves the phone clear for a recording.
2. **Slow the animation down.** Click **0.5×**, **0.25×**, or **0.1×** under **Slow-Mo**. This scales the app's window layers and the display-link/timeline animations wired to `AnimationTimeScale`, including rolling numbers and the orb's simulation. The transcript's keyboard ride uses the same continuous clock, including its landing. The system keyboard's separate rendering process is outside this clock; matching its pixels at slow speed still needs phone verification. Use **1×** to judge normal-speed performance.
3. **Run a seeded scenario or trigger transitions.** In **Seeded Scenarios & Captures**, click any scenario (`Stream Reply`, `Steer & Promote`, `Tool Burst`, `Used N Disclosure`, `Drawer Spring`, `Composer States`) to replay it deterministically from its seed and record a full frame-by-frame capture (`MotionCaptureWire`). Any pop-in, pop-out, snap, or height jump caught by `MotionWatch` also streams live into the **Motion Watch** card (and the phone's `N jumps` sheet) with the frame number, magnitude in points, running motions, and implicated row kinds/stable IDs (never message text). Click **Replay that** to restore its starting preset and replay the transition, or **Inspect** to open it in the **Review Player**.
4. **Scrub, inspect bounding boxes, and annotate in the Review Player.** Use the timeline slider or `←` / `→` arrow keys (`Space` to play/pause at `1×`–`0.1×`) to step frame by frame. Hover any element box on the viewport canvas to see its `id`, `kind`, `y`, `h`, and per-frame velocity (`Δy/frame`, `Δh/frame`). Click any offending element or region on the canvas, type a note (`"this jumps here"`), and click **Annotate** — or pick a baseline capture in **Compare with…** to scrub Before and After side by side in lockstep.
5. **Record video if helpful & Send Report.** With the phone’s tuning panel hidden, record on your iPhone (Control Center › Screen Recording) and drop the `.mov`/`.mp4` onto the drop zone for analysis by `scripts/find-jumps.py`. **Send Report** saves the received trace, selected jumps, annotations, tunables, build, and analysis locally, then posts a summary and optional media to the Problems board (default `OC-303`, **Animation feedback**) routed to `@grizzlefoot`. Check the board for delivery; a successful HTTP response alone does not verify the board tool accepted it.

The Review Player draws captured geometry boxes, not recorded video. Chrome boxes
are inferred from transcript insets. Capture storage stops at 4,800 frames, and live
jump transfer keeps at most 15 jumps with 40 frames each, so a report may contain
less than the phone's two-second trace. Scenarios script fixture actions rather
than physical taps and drags. Comparison aligns two existing captures; it does not
build or launch two app revisions. Record each revision separately with the same
scenario and seed. The player can step captured frames; the live scenario runner
does not pause and step individual gestures.

### Switching an existing Mac preview

Both the phone and Mac need this harness revision. An older tuning build can pair
but cannot supply scenario captures. Use a Debug build, or enable **Settings ›
Diagnostics › Developer Mode** on a release build containing the harness, then
turn tuning on and keep the app in the foreground. **Grow from Composer** model picker
controls follow the phone's Model Picker setting in sessions; the Composer playground always shows them.

After coordinating with the owner of the running preview, switch it deliberately:

```sh
nexus stop opencode-ios-tune
nexus run opencode-ios-tune --replace --cwd /Users/kit/code/open-source/opencode-ios-pg-remote -- bun scripts/tune-server.ts
nexus status opencode-ios-tune --json
```

Keep `~/.cache/opencode-tune/` and omit `--new-code`; the saved code and phone port
4791 preserve pairing. Refresh the Mac page, confirm the phone reconnects, then
choose **Transcript → Controls on Mac → Slow-Mo → Seeded Scenarios & Captures**.
The Nexus page is Mac-only; the phone connects through the existing private-network
listener. A new QR pairing is needed only if its saved address no longer reaches
this Mac or the code changed.

## For agents

```sh
bun scripts/tune.ts status                          # the server, the phone, the links
bun scripts/tune.ts list [drawer]                   # values (* changed), defaults, ranges
bun scripts/tune.ts set drawer.edge.fade 36         # several pairs at once is fine
bun scripts/tune.ts nudge drawer.edge.fade -4
bun scripts/tune.ts sweep drawer.edge.fade 12 48 --steps 4 --every 2   # step through while Kit watches
bun scripts/tune.ts randomize drawer                # roll random values for a group
bun scripts/tune.ts undo drawer                     # undo the last roll on a group
bun scripts/tune.ts reset drawer.edge.fade | --group drawer | --all
bun scripts/tune.ts panel show
bun scripts/tune.ts playground transcript|session-list|composer|off
bun scripts/tune.ts preset drawer.spacing 2         # apply a tunable preset (1 is first) or playground preset (streaming, busyFleet…)
bun scripts/tune.ts state callAgentSpeaking         # jump to a composer/voice/dictation/panel state or drawer/env toggle
bun scripts/tune.ts replay promote                  # trigger a playground replay (stream, promote, tools, send, disclosures, jump, new, call, dictation, picker, level)
bun scripts/tune.ts speed 0.5                       # set playground event speed (0.25, 0.5, 1, 2)
bun scripts/tune.ts slowmo 0.25                     # set real animation time scale (1, 0.5, 0.25, 0.1)
bun scripts/tune.ts controls mac|phone              # hide phone controls for clean screen recordings
bun scripts/tune.ts jumps [--clear] [--json]        # list or clear live Motion Watch jump detections
bun scripts/tune.ts report [--feature OC-303] [--note "…"] [--video <path>]
bun scripts/tune.ts values [drawer]                 # compact key = value block with build
bun scripts/tune.ts swift                           # the tuned declarations
bun scripts/tune.ts bake                            # write them into the source
bun scripts/tune.ts screen                          # what's on the phone's screen, its presets
bun scripts/tune.ts hide drawer | --show drawer     # settle a group, or bring it back
bun scripts/tune.ts watch                           # print Kit's changes and live jumps as they happen

# Seeded scenarios, frame captures, annotations, and build-to-build comparison:
bun scripts/motion.ts scenarios [--json]
bun scripts/motion.ts run steer-promote [--slowmo 0.25] [--loop] [--json]
bun scripts/motion.ts captures [--json]
bun scripts/motion.ts inspect <capture-id> [--frame 42] [--json]
bun scripts/motion.ts annotate <capture-id> --frame 42 --note "this jumps here" [--rect x,y,w,h]
bun scripts/motion.ts compare <before-capture-id> <after-capture-id> [--json]
bun scripts/motion.ts report <capture-id> [--feature OC-303] [--note "…"]
```

On-device geometry from a phone (`MotionProbe`, DEBUG or `MOTION_PROBE` Release builds;
Documents/motion-probe.jsonl; to be folded into Motion X-Ray, docs/motion-tooling.md §6):

```sh
bun scripts/motion-probe.ts serve [--port 4890]      # the Probe Player (scripts/probe-player.html)
bun scripts/motion-probe.ts pull [--device <udid>]   # copy the probe file off the phone
bun scripts/motion-probe.ts import <file> [--label kit] [--who "Kit’s iPhone"]   # one capture per run of taps
```

Each frame carries the rendered (presentation-layer) glass, tint and label boxes with
the labels' text, colour and size, real and animation time (`AnimationTimeScale`, so
slow-motion steps compare with 1×) and the phone's clock. The player redraws the pill
zoomed to fill the view, plays it at 1×, 0.5×, 0.25× or 0.1×, flashes red on a bad
frame and lists what went wrong in plain words, each occurrence a link. **Add Video…**
(or a dropped file, or `?video=<url>`) plays a screen recording beside it, synced by the
phone's clock or **Sync to This Frame**. Links take `?capture=<id>&frame=<n>`; the boxes,
Δs and raw frames sit under **Details**. No screenshots: Liquid Glass is drawn by the
render server, and a per-frame snapshot would stall the animation it measures.

`set` prints what the phone actually stored (clamped to the range). Once Kit is happy,
`bake` rewrites the declarations' defaults, and the overrides on the phone fall away
when a build with those defaults reads them.

## Security

The phone's listener is on the tailnet and the Mac's private network addresses only,
and closes any socket whose hello lacks the pairing code (`4401`); requests from anywhere but loopback need the code too. The
code is random, kept with the server's ports in `~/.cache/opencode-tune/` (mode 600)
so a restart keeps the phone paired; `--new-code` replaces it. Only tunables' names and
values (and which groups are on screen) cross the link. The phone takes
`opencode://tune` links only where tuning is available (`TuningAccess`), and only to a
Mac on the tailnet (`*.ts.net`, `100.64.0.0/10`), the local network, or
itself. On loopback the page and API trust only this Mac's own pages and tools: a
request carrying another site's `Origin` needs the code, so a browser tab can't drive it.

## In the lab

`OpenCodeUITests/TuningPanelLabTests` drives the panel against a tune server and the
gauntlet fixture. On the simulator's host:

```sh
python3 scripts/gauntlet-fixture.py --port 4187 serve
bun scripts/tune-server.ts --port 4792 --no-tailnet
```

Launch arguments `-tuning-enabled YES -tuning-link <link>` turn it on and connect,
with the server's simulator link (`bun scripts/tune.ts link --simulator`).
`-tuning-as-release YES` makes a Debug build gate tuning like a release
build (Developer Mode, `-voice-call-uploads <true/>`, opens it).
`TuningPanelPiPLabTests` covers the gate, context switching, the pill,
throwing, tucking, settling a group, and a relaunch; it needs only the
gauntlet fixture. `TuningMacLabTests` pairs with a tune server and checks the
phone takes what the page does (presets, a slider, settling a group) while the
page follows the phone between the drawer and a session; for its recording a
headless browser clicks the page (Playwright, driving `http://127.0.0.1:4792/`)
while the simulator records.
