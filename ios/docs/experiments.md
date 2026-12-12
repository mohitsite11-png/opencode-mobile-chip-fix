# Experiments

Unfinished features ship behind **Settings › Experimental** (a row on the Settings root), off by
default, so they can be tried on a phone before Kit decides.

## Adding an experiment

- Add a case to `ExperimentalFeature` (`OpenCode/Settings/Experimental/ExperimentalFeature.swift`),
  `case hideModels = "hide-models"`, and its line in `row`: title, group, symbol, and a
  summary of at most six words only when it adds something the title doesn't say. The cases
  are the one list: Settings shows each group's experiments in case order.
  `correct-check.py` fails on a case nothing else reads.
- It's a per-phone switch in `AppStorage` (`experimental-<name>`), read with
  `@Dependency(\.experimentalFeatures)` or `@Shared(.experimental(.name))`.
- Experiments are separate from Developer Mode (which lives in **Settings ›
  Developer** and uploads diagnostics).
- DEBUG lab runs turn them on with `OPENCODE_LAB_EXPERIMENTS=name,…`.
- Off must be exactly the shipped behaviour. Every experiment starts off; tests keep them
  all off (`ExperimentalFeatures.testValue`).
- A switch can leave Experimental for another Settings page with no group (`nil` in its
  `row`; `ExperimentalGroup.features` skips it, All Experiments leaves it alone). It keeps its
  case and `experimental-<name>` key, so saved choices and test overrides carry over:
  `welcomePreview` in Settings › Developer › Playgrounds (with Show Welcome).
- An experiment that ships for everyone loses its case and switch; its key goes in
  `ExperimentalFeature.retiredKeys`, which launch clears (`removeRetiredSwitches`).

## Settings

Settings › Experimental (`ExperimentalSettingsView`, OC-475, D-113) leads with **All
Experiments** in its own section, then one open section per `ExperimentalGroup`, in order:
**Composer**, **Calls**, **Drawer**, and **Transcript**. There's no catch-all group: each
experiment goes in the area it changes. A group with one row has no header (today
Transcript's In-App Browser, last). Rows are a stock `Toggle` with the symbol in a tinted
rounded tile (`SettingsIcon`), the title, and the summary on one line when there is one.
Headers are the group's name alone. The Settings root row shows “N On”, or “All On” while All
Experiments is on.

The App Store build (`APP_STORE`, docs/releasing.md#app-store-build) has no Experimental
page: every experiment reads off there, and Background Call, Share Screen with Agents and
the in-app browser's routing are compiled out, as is Call Memory's `recall_calls` tool.

### All Experiments (p217)

**All Experiments** (`experimental-all`, `AllExperiments.swift`) has no summary; its footer
reads “Turns on new experiments as they arrive, but not ones that see your screen or listen
in the background.”

- **It writes the single switches.** Nothing else reads it: every `@Shared(.experimental(…))`
  and `ExperimentalFeatures.liveValue` read sees the experiment's own switch.
- **On** saves each switch (`experimental-all-saved-<name>`) and turns on every experiment
  that joins (`ExperimentalFeature.joiningAll`) and isn't skipped.
- **One switch off while it's on** is a skip (`experimental-all-skip-<name>`), kept for the
  next time it turns on; switching it back on clears the skip. Switches aren't locked.
- **Off** puts back each saved switch and forgets what was saved; skips stay.
- **New experiments:** at launch while it's on, an experiment with nothing saved arrived since,
  so it's saved and turned on unless skipped (`adoptNewExperimentsIntoAll`).
- **Left out** (`joinsAll: false` in its `row`): experiments that ask for a permission
  or share data, so nobody gets a prompt just for trying everything. Today that's Background
  Action Button Call, which starts the microphone in the background, and Share Screen with
  Agents, which sends the agent a picture of the app. Agent Selection is left out too (Ryan,
  2026-11-22): its chip sits in every composer, so the composer row shows only the model
  chip unless someone turns it on themselves. Switches outside the pane never join.
- **Agent Selection leaving All** (`removeAgentSelectionFromAllIfNeeded`, once per install,
  marker `agent-selection-left-all`): at launch with All Experiments on, a switch All
  turned on goes off; one saved on before All turned on stays, and with All off nothing
  changes (it was turned on by hand). Its saved switch and skip are cleared, since All no
  longer reads them. `AppFeatureTests` pins it.
- **Side effects:** each switch it changes is sent as `HomeSettingsFeature`'s
  `experimentalFeatureApplied`, which does what flipping it by hand does: Sound Effects
  preloads, and Home ends a Session Live Activity switched off.
- **Conflicts:** none left. The exclusive menus are gone (below).
- `AllExperimentsTests` pins on, skip, restore, new experiments, launch with it off, and the
  Live Activity ending.

There are no style menus: every experiment is one switch. Two menus were folded away (p217):

- **Model Picker** became the **One Picker** switch, and One Picker then shipped for
  everyone (below). Sheet and Grow from Composer were deleted.
- **Call Style** became the **Living Orb** switch (p217), and Living Orb then shipped for
  everyone (below). Call Tray and the standard call bar were deleted.

## Current experiments

| Case | What it does | Spec |
| --- | --- | --- |
| `inAppBrowser` | Opens public web links in a page pushed over the session | Below |
| `agentSelection` | Not part of All Experiments. An agent chip beside the model chip lists the server's primary agents (`GET /api/agent`, primary or all, not hidden); a pick is remembered per session and applied with `POST /api/session/{id}/agent` just before the next send; Settings › Sessions › Default Agent picks what new sessions start with (OC-511) | [composer.md](composer.md#agent-selection-experimental-agentselection-oc-511) |
| `hideModels` | Settings › Models chooses which of this server’s models One Picker lists, with Show All at its foot (OC-510) | [composer.md](composer.md#hide-unused-models-experimental-hidemodels-oc-510) |
| `backgroundCallIntent` | The Background Call App Shortcut (Action button) starts the call with the app left in the background, in the Dynamic Island and Lock Screen; off, it opens the app like Start Voice Call | [system-integrations.md](system-integrations.md#intents-and-quick-actions) |
| `inboxSidebar` | The drawer lists sessions as an inbox: one item per session with its project and Needs your input, Working, or the latest reply; Needs your input first, then unread, then newest; swipe to Mark as Read or Archive; Select ticks several sessions to Mark as Read or Unread, Archive, Delete, Mute or Select All at once; an Archived row under Catch Up opens the server's archived sessions to search, open, Unarchive or Delete (OC-598) | [Below](#inbox-sidebar-oc-598) |
| `sessionLiveActivity` | A send from this phone starts a Live Activity for its run: Working with the agent's step and a timer, Needs your input, then Done with the reply's opening line or Failed, ending 4 minutes after it settles; tapping opens the session (OC-576) | [system-integrations.md](system-integrations.md#session-live-activity-experimental-oc-576) |
| `soundEffects` | Soft Glass sounds (D-142, OC-588) beside the haptics: Reply Done, Needs Input, Catch Up Done, Error, and an optional Send; Volume and Send Sound beneath the switch | [Below](#sound-effects-oc-588-d-142) |
| `voiceSessionDelegator` | Settings › Voice › Delegator lets GPT-Live calls (on the phone's key or a server's) steer delegations straight into an OpenCode session on the connected server (**Automatic** `"Voice"` session, **Viewed Session**, or a picked session) instead of the stateless `/v1/responses` delegator, with live tool captions and `ios_voice_*` phone-side tool effects | [voice-gpt-live.md](voice-gpt-live.md#opencode-session-delegator-experimental-voicesessiondelegator) |
| `shareScreenWithAgents` | During a call, agents in its directory get `ios_voice_request_screen` on the phone's `ios` client MCP server: during a call it shows a Share / Not Now card, and Share returns a picture of the app's window as the tool's image | [system-integrations.md](system-integrations.md#client-tools-and-share-screen-with-agents-experimental) |
| `voiceCallMemory` | Calls start from earlier calls on this phone: a call back within 30 minutes carries on from both sides of the last one and opens by saying where it left off, an older one names what the user said last, and other recently called sessions are listed; the delegator gets `recall_calls`, a keyword search over every saved call on the server. Off, calls start as before | [voice-resume.md](voice-resume.md#call-memory-experimental) |

## Graduated features

One Picker (t785, [composer.md](composer.md#model-picker)) is the model picker for everyone
(2026-11-07): the plain Model sheet and its Thinking menu are deleted, and the switch is
gone. Its saved `experimental-one-picker` key, with the Model Picker menu's
`experimental-model-picker` and the older New Model Picker and Custom Model Picker switches,
is cleared at launch (`retiredKeys`); the launch migration that moved those into One Picker
is removed.

Logo Loading (OC-446) is replaced by the always-on delayed, still mark and crossfade
(OC-516, [transcript.md](transcript.md#row-types)). Its switch, rocking shader and wipe are removed.

Drag from Transcript (OC-407, [transcript.md](transcript.md#drag-from-transcript-oc-407)),
Edit Messages (Revert to Here, OC-438, [transcript.md](transcript.md#revert-to-here-oc-438)),
Image Previews (OC-273, R-72), Open Links in Apps, Link Icons (OC-348, D-68, [media.md](media.md#link-previews)),
Cold Launch (OC-525, replacing Launch Bloom OC-427), Match Playing Audio for Dictation (OC-447), and Keep Dictation
Audio Ready (now Smart Dictation Audio's adaptive hold, [composer.md](composer.md#dictation))
now ship for everyone. Their experimental cases, Settings switches, and off branches are removed.
OpenCode Console voice graduated too, then was removed: GPT-Live uses the phone's OpenAI key
or a server's ([voice.md](voice.md#engines-and-settings)).
Server Voice (OC-440, t381, [voice.md](voice.md#voice-provider-server-voice-and-gemini-live-oc-440))
ships for everyone: calls can run on a server's keys through
`POST /api/experimental/voice/session`, Gemini Live is a provider, and Settings › Voice
always has the Voice Provider row and page for GPT-Live and Realtime. Its case, switch and
phone-key-only off path are removed, and a saved `experimental-server-voice` key is cleared
at launch. Automatic keeps its order (the connected server, this iPhone's key, then another
ready saved server), so a phone with its own OpenAI key and a server with one now calls
through the server unless the person picks Your OpenAI Account › Use for Calls.
Media References (t570) ship for everyone: the app always sends
`X-OpenCode-Capabilities: experimental-media-uri` and the server's `experimental.media_blob`
config decides whether images arrive by hash or inline ([media.md](media.md#media-references)).
Its case, switch, and off branches are removed; a stale `experimental-media-references` key is ignored.
New Plus Menu (OC-354, [composer.md](composer.md#plus-menu-oc-354)), Composer Autocomplete
(OC-441, [composer.md](composer.md#composer-autocomplete-oc-441)), Server Flow (OC-582,
[drawer-and-settings.md](drawer-and-settings.md#server-flow-oc-582)) and Project Icons
(OC-419) ship for everyone (p217); their switches are gone and their saved keys are cleared
at launch. Server Flow's, Autocomplete's, Project Icons' and the old + menu's off paths are
removed. Welcome Preview (t485) moved to Settings › Developer ›
Playgrounds, beside Show Welcome. Call Tray (OC-401) and the Model Picker's Sheet and Grow
from Composer were deleted.
Image Link Previews (OC-501, [media.md](media.md#image-links)), Living Orb (OC-489, D-129,
[voice.md](voice.md#living-orb-oc-489)) and the New Messages Divider (OC-486,
[transcript.md](transcript.md#coming-back-to-a-session)) ship for everyone; their switches
are gone (the divider's was in Settings › Sessions) and their saved keys, with the
call-style migration's markers, are cleared at launch. Every call floats in the orb: the
standard call bar, its scrolling captions and the call-style migration are removed, and the
divider's off path is gone.
Open Links from Calls and Audio in Calls ([voice.md](voice.md#open-link-requests),
[voice.md](voice.md#audio-in-calls)) ship for everyone (p217): the phone always offers
`ios_voice_open_url`, `ios_voice_play_audio` and `ios_voice_audio_control`, and every call
attaches its audio player. A link still opens only after the person taps Open. Server Details left
Experimental for a row in Settings › Developer, with no switch. Their saved keys are cleared
at launch.
The Onboarding Playground (OC-351, D-72) now lives in **Settings › Developer ›
Playgrounds** ([tuning.md](tuning.md#playgrounds-no-server-needed)) alongside the Transcript, Session List, and Composer playgrounds.

## Inbox Sidebar (OC-598)

`inbox-sidebar`, **Inbox Sidebar**, is off by default under Drawer. It swaps the drawer's
session list (`DrawerListView`) for a plain SwiftUI `List` (`InboxSidebarList`), after the
desktop's Inbox interface mode, T3 Code's thread list and Conductor's workspaces. The header,
search, New Session and Settings stay. Each item shows an unread dot, the title (semibold
while unread), a short age (“now”, “5m”, “3h”, “2d”, then the date), the project, and a last
line: **Needs your input**, **Working**, or the latest reply's opening prose from the cached
transcript. Needs your input comes first, then unread, then newest
(`HomeFeature.State.inboxSidebarRows`); a Catch Up row leads while Catch Up holds sessions. The
ages tick each minute only while the drawer shows (`InboxSidebarClock`).

Tapping opens the session. A hold opens the drawer row's menu (`SessionRowMenu`, one
definition for both lists) without Pin, which the inbox doesn't show: Mark as Read or Unread,
Mute, Hide, Archive, Delete (and Open in New Window where windows are available). Before it
the inbox had no hold menu, so a hold only highlighted the item and then opened it (Adam,
v0.476.1 with All Experiments on). Swiping right on an unread item is **Mark as Read** (Home's
`markRead`); swiping left is **Archive**, `PATCH /api/session/{id} {archived: true}` as the
desktop does (`InboxSidebarFeature`): the item leaves the list and Catch Up at once and comes
back with “Couldn’t archive …” if the request fails. Once it succeeds the session is marked
read and stamped with `time.archived` until the next snapshot, which decides from then on: a
session restored on desktop comes back. Sessions with `time.archived` are left out of the
list and Catch Up. Off, the drawer
still lists archived sessions as before. Rows read only Home's existing state: no new
requests besides Archive and the Archived page's (below). While it's on, a sideways drag that starts on an item is the item's
swipe, not the drawer's (`DirectionalPanGestureRecognizer.decision`, `rowsOwnSwipes`): a leftward drag
on the list's gaps, the header or the card still closes the drawer, and items have no time
reveal.

### Archived page

As desktop's Archived list and Android's Archived page (opencode-android #52, #56), the
inbox can bring archived sessions back. With the experiment off the same page opens from the
drawer's **Archived** row after its last session ([drawer-and-settings.md](drawer-and-settings.md#drawer)).

- **The row.** Each time the drawer shows (not while the page is open) it reads the first
  page of the server's archived roots, `GET /api/session?parentID=null&archived=true&order=desc&limit=50`
  (`archivedSessionPage`, `InboxSidebarFeature+Archived.swift`). While that lists any, an
  **Archived** row (`archivebox`, its count, a chevron) sits under Catch Up: “12”, or “50+”
  while there are more pages (V2 offers a cursor after any non-empty page, so a page shorter
  than the limit ends the list). VoiceOver reads “Archived, 12 sessions” (“More than 50
  sessions”). A failed read never shows an empty list: the row keeps the last count, or
  stays away until a read lands.
- **The page.** The row pushes the Archived page over the whole drawer: the inbox is the
  root of a `NavigationStack` that hides its bar (`DrawerNavigation`, state in
  `ArchivedSessions.isShown`), so the page has the system bar, back button and back swipe
  (a rightward drag on a page pushed in the drawer is its back swipe, not the drawer's:
  `onDrawerPage`). Closing the drawer pops it. Rows are the inbox's (title, age, project), newest
  first; the last row's spinner reads the next page (`cursor`), and a failed page keeps the list
  with “Couldn’t load more archived sessions” and Try Again (`.tap`). Empty states: a spinner
  while the first read runs, “Couldn’t load archived sessions” with Try Again, “No Archived
  Sessions”, or no results for the search.
- **Search Archived.** The field under the title filters what's loaded at once and, after
  250 ms (cancelled by further typing or by leaving the page), asks the server
  (`archived=true&search=`) unless the loaded list is already the whole list; its matches
  page the same way. The row's count stays the list's.
- **Open.** A tap opens the session as any session (it joins Home's `sessions`, still
  archived, as an adopted search result: no list shows it, snapshots keep it).
- **Unarchive** (swipe left; the full swipe): `PATCH /api/session/{id} {archived: false}`,
  idempotent, `.tap`. The row leaves the page at once; once the server answers, the session is
  back in the inbox at the top (V2 stamps `time.updated`) without waiting for a snapshot. A
  failure brings the row back with “Couldn’t unarchive “title”. …” for 3 s and `.error`, as
  Archive's does.
- **Delete** (swipe left, beside Unarchive): the drawer's Delete, with its confirmation; the
  row leaves at once and comes back if the delete fails.
- **Live.** A session archived from the inbox or `session.archived` from another client joins
  the top of the page (once its list is read); `session.unarchived` and `session.deleted`
  take one off. A page read in flight leaves out what left meanwhile.
- **Lab.** `POST /lab/other-session {"action":"archived","count":60}` seeds archived sessions
  (scripts/SESSION_LAB.md); launch with `OPENCODE_LAB_EXPERIMENTS=inbox-sidebar`.
- Tests: `InboxSidebarArchivedTests` (with `ArchivedSessionsClientTests` and
  `ArchivedPageGestureTests` in its file), `NetworkRetryWireTests.unarchivingASessionPatchesArchivedAndRidesOutADrop`,
  `scripts/test_session_lab.py` (the lab's archived routes).

### Selecting several sessions

Android's drawer selection (opencode-android #55: hold a row, a bar with ✕, “N Selected”,
Mark as Read, Archive, Delete and ⋮), adapted to iOS for clearing out old sessions; nothing
changes with the experiment off. State and actions: `InboxSidebarFeature+Selection.swift`
(`InboxSidebarSelection`, nil while not selecting); views: `InboxSidebarSelectionBar.swift`.

- **Entering.** Holding a row stays the system's (the default drawer's hold opens its menu,
  the inbox's rows swipe), so the iOS way in is a **Select** button (`checkmark.circle`, a
  44 pt glass circle beside search, fading with the title while searching). It ends any
  search, then puts the `List` in edit mode with a selection (`editMode`, bound to the
  reducer): the system's circles slide in, a tap ticks a session (`.selection`), swipes are
  off, and Catch Up and Archived dim and stop taking taps.
- **Header and footer.** As in Mail and Files, the state sits at the top and the actions at
  the bottom, under the thumb. The title and search give way to “Select Sessions”, “1
  Selected”, “N Selected” (the count rolls, `numericText`) and **Cancel Selection** (`xmark`,
  where search sits, `.cancel`, Escape); New Session and Settings give way to one glass
  capsule: **Mark as Read** (or **Mark as Unread** when none is unread), **Archive**,
  **Delete** and **More** (**Select All** or **Deselect All**, **Mute** or **Unmute** when all are
  muted). The swap is `motionSwap` both ways, and the old controls leave the hierarchy, so
  neither touches nor VoiceOver find them (`InboxSelectionSwap`; the strip that raises New
  Session's and Settings' targets stops taking touches). Nothing ticked leaves only Select
  All. The inbox has no pins, so there's no Pin (as Android's inbox).
- **Each action ends the selection**, as Cancel Selection, Escape, VoiceOver's escape and
  closing the drawer (quietly) do. Actions take the ticked sessions the inbox still lists.
  - Mark as Read reads the unread ones locally at once and sends their receipts four at a
    time, as Catch Up's Mark All as Read does (`markReadTogether`); a refused receipt puts
    its session back. Mark as Unread marks each unread and drops receipts in flight. One
    `.selection`.
  - Mute or Unmute writes the muted list once and reconciles Catch Up. `.selection`.
  - Archive hides them at once (`archivedIDs`), `.tap`, and archives each with
    `PATCH {archived: true}`; once done the archived ones are stamped, read (receipts four
    at a time) and join the Archived page, and failures come back with “Couldn’t archive
    “title”. …” for one or “Couldn’t archive 2 sessions. …” for more, for 3 s with `.error`.
  - Delete with one ticked asks in the drawer's words (“Delete “title”?”). With several,
    “Delete N Sessions?” (“This removes them from the server for all clients.”) asks once,
    in a popover from the trash button; Cancel keeps the selection. Delete takes them out
    at once (`.confirm`), deletes four at a time, and puts back what failed where it was,
    with “Couldn’t delete 2 sessions. …” (the list shows the deletion error too).
- **Requests.** `InboxSidebarFeature.eachSession`: four at a time
  (`bulkConcurrency`), all on one 30 s `RetryBudget` (each request keeps its route's
  idempotency rules and retries within what's left), cancellable (`bulkArchive`,
  `bulkDelete`). A failed request never empties the list: only what failed comes back.
- **Lab.** `POST /lab/other-session {"action":"unread","count":8}` lists sessions the lab
  can archive and delete; launch with `OPENCODE_LAB_EXPERIMENTS=inbox-sidebar`.
- Tests: `InboxSidebarSelectionTests` (entering and leaving, ticks, Select All, each
  action with its partial failures, the delete confirmation, four at a time).

## Sound Effects (OC-588, D-142)

`sound-effects`, **Sound Effects**, is off by default under Drawer. It plays D-142's
**Soft Glass** sounds: soft sines with a breath of air, in G major like the call cues, rendered
offline by `scripts/render-sound-effects.mjs` into 24 kHz 16-bit CAFs in `OpenCode/Core/Sounds`
(about −30 dBFS, under 1.1 s each). A sound never carries meaning alone; each plays on the
reducer path, and the frame, of its haptic or notice:

| Sound | When | Beside |
| --- | --- | --- |
| Reply Done | A Done In-App Notice (another session's reply finished) | the notice, no haptic |
| Needs Input | A request docks in the open session, or a Needs your input notice | `.attention` |
| Catch Up Done | Catch Up's 0 becomes a check | `.success` |
| Error | A send fails after it left the composer | `.error` |
| Send | A send leaves the composer, only with **Send Sound** on (off by default) | `.tap` |

Beneath the switch, while it's on: **Volume** (0–100% of the rendered level; a change plays
Reply Done as a sample) and **Send Sound**.

Policy (`SoundEffectsClient.swift`, `SoundEffectsPlayback.swift`): reducers play only with the
experiment on and no call (`callOwnsAudio`, Home's live call); notices and request docks keep
their own rules (front window, no backlog on launch or reconnect, nothing for the session on
screen). A docked request plays Needs Input only when it arrived live, after the screen's first
request snapshot since it opened or reconnected (`requestArrivalsAreLive`); what was already
waiting gets its haptic but no sound. Playback then checks once, under `AudioSessionOwner.withIdleState`'s lock, right before it
activates: the app is active (tracked from its notifications) and no call, dictation or media holds
the audio session, so a play queued as the app leaves stays silent.
Preloading reads the sounds into memory and never touches the session. Right before a permitted
sound it sets `.ambient` (the silent switch mutes it; it mixes with music, never interrupting it)
and activates; as the sound ends it deactivates with `.notifyOthersOnDeactivation`. A holder
activating (`onHolderActivating`) stops the sound first and keeps the session; going to the
background or a route change stops it and gives the session back; an interruption stops it. One
sound per 1 s burst: inside it only a more urgent one plays (Needs Input › Error › Catch Up Done ›
Reply Done › Send). Simulators stay silent unless `OPENCODE_SIMULATOR_SOUNDS=1`.
`SoundEffectsTests` pins the events, the gates and the throttle; `SoundEffectsPlaybackTests` the
session handling.

## In-App Browser (D-40, Push In)

- A public `http(s)` link in a reply (`BrowserLinkPolicy`: never private-network hosts,
  credentials, signed links, or other schemes) opens `BrowserPage`, pushed onto the
  session's page stack (`SessionPageStack`) like a subagent screen. Other links open as
  before. Holding a web link offers Open in Safari, Open in App, Copy Link, Share (`LinkMenu`).
- The page is edge to edge with a glass back button where the drawer button sits and a
  Liquid Glass bar at the bottom: Back, Forward, the title over its host (tap scrolls to
  top), Share, Open in Safari, and Ask.
- Going back from the first page closes it: the back button, the stack's back swipe, or
  VoiceOver escape. While the page has history, the web view's own edge swipe goes back
  through it first (`SessionStackPage.yieldsBackSwipe`), so there's only one back gesture.
- **Ask** raises a composer over the bar. The question goes to the session with the page
  attached; a capsule above the bar shows the reply's progress (`browserPeek`) and, once
  it lands, goes back to the session to read it. A pending request is answered in the
  session.
- `BrowserFeature` (in `SessionFeature.browser`) owns the visit; the `WKWebView` lives in
  `BrowserWebViews`, keyed by `pageID`, so a rebuilt view keeps history and scroll.
  Leaving or replacing the session discards the page (`HomeFeature`'s `browser.pageID`
  change).
- Navigation (`BrowserNavigationPolicy`): only public pages load, frames included; a
  tapped link to anything else goes to the system; script or redirect navigations to
  it are cancelled; downloads go to the system.
- Privacy: one non-persistent `WKWebsiteDataStore` per app run (signed out by default,
  nothing on disk or shared with Safari). Media waits for a tap.
- The page is read only at send (`PageReaderClient`, a private `WKContentWorld`): URL,
  title, selection (never from a form field), visible text capped at 4 KB, scroll. It
  travels in the message as a `<page url title selection>` block plus
  `metadata.page` and `metadata.displayText` (`PromptPageContext`, a task-local like
  `PromptNotification`). Clients strip the block when `metadata.page` is present.
- A call hears the open page ([voice.md](voice.md#browser-pages)).
- Lab: the `browser` checkpoint links local `/lab/page/*` pages
  (`OPENCODE_LAB_BROWSER_LOOPBACK=1` allows loopback in DEBUG). `BrowserLabTests` covers
  push and back through history, Ask with the reply capsule, and the link menu.

## Cold Launch (OC-525; replaces Launch Bloom, OC-427)

The launch treatment is shipped, not experimental. Cached sessions and ready home
screens appear in the first app frame. A genuine wait starts on the same blank
`LaunchBackground` as `UILaunchScreen.UIColorName` and stays exactly that, with no
logo, until content is ready (or `launch.timeout`, 1.5 s, passes), then cuts to it (`launch.fade.duration`, at most 120 ms,
default 0). No snapshot, zoom, blur, glow or wireframe; Reduce Motion is the same cut.
Background launches, foreground returns, playgrounds and deep-link handoffs skip
it. Backgrounding or detaching a scene removes its cover immediately. The old
`LaunchBloomController` name remains for existing cancellation and replay callers.
