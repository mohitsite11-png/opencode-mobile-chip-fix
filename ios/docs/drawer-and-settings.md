# Drawer, header, servers, and Settings

Read before touching `SessionDrawerContainer`, `HomeFeature`'s drawer state, the
session header, servers, Settings, What's New, or notifications.

Voice-requested session navigation increments `drawerCloseRequests` just as
other programmatic navigation does. It uses the normal `sessionTapped` path to
leave Catch Up and pop subagents while preserving a live call. It clears Settings,
What’s New, deletion confirmation and overlays on every mounted session, including
parent sheets above pushed subagents. Root and
subagent moves keep the agent-switch reason, consuming `nextMoveReason` on each
completed path. App arbitrates MCP and SSE by tool-call ID, grants Home a live
navigation authorization, and retains both sockets through completion. A finished
or refused ID can never navigate again. The phone-tool
reply waits for `sessionDrawerArrived(isOpen: false)` when the drawer was open
(see [voice.md](voice.md#opening-sessions-from-a-call)).

Voice-open environment snapshots and navigation generations update only when a
request arrives or an open/reply is in flight. Ordinary navigation leaves that
coordinator idle. Navigation passes Home's clock lazily through state helpers;
only retargeting a call reads it to timestamp the move.

## Servers

- The welcome (no saved servers) leads with the copy shared with desktop:
  “On your computer, open OpenCode and go to Settings → Pairing, or run opencode pair
  --remote in a terminal. Then scan the code with this phone.” Below it, Don’t
  have OpenCode yet? (the curl install) and Or run this in a terminal
  (`opencode pair --remote`, “It works from any network.”; no setup-time promise, it
  measured 69 s to 5 min) with Paste. The TUI's `/pair` QR is
  loopback-only until desktop fixes it (OC-81). A failed Paste never shows the error card: the
  reason replaces the prompt beside Paste (“Your clipboard is empty”, “That isn’t a
  pairing link”, or the localhost advice), and Paste stays where it was. Real pairing
  and connection failures keep the card and Copy Error Report.

- Failed connections name the server and show each failed candidate’s scheme, host,
  port, URLError code/name and best-effort DNS answers (labelled as a lookup after
  failure). Copy Error Report includes the same details. When connecting from the
  manual-entry or edit form fails, the form stays open with its values and shows the
  error inline. Tailnet names resolving
  outside Tailscale’s IPv4/IPv6 ranges show DNS-settings advice; there is no IP
  fallback. These addresses are display/share-only, never AppLog fields.

- A server's name is the user's (`OpenCodeServer.name`, phone-local, renamed without
  reconnecting), else the first label of a tailnet or Bonjour address it reported.
  Pairing fills it from the link's optional `name` (QR payload or deep link, e.g.
  “Anomaly Box” from the Console), else the response's optional `device: { name }`;
  re-pairing keeps a name the user gave.
  Wherever a server is named, show `friendlyName` (“my-mac” → “My Mac”; an unnamed IP
  reads “Server” and its last part), never an address.
- Custom headers (e.g. Cloudflare Access) live in the keychain with the password. Every
  request, the event stream, uploads, and file reads go through
  `OpenCodeServer.authorize`. Re-pairing keeps both.
- The drawer title (`DrawerTitle`) is the server in use. One server: just the name.
  Several: “My Mac ⌄” opening a native menu (alphabetical, current checked, status line
  only when not connected) and **Manage Servers…**. A name too long for the room
  truncates in the middle, chevron right after it, and never pushes past the drawer's
  edge or the search button (`ServerFlowTitle` measures the width it's offered, not its
  own).
- Servers are managed in one place: Settings › server page › Servers
  (`SettingsServersSection`): switch, Rename…, Edit… (address, password, headers),
  Remove… (confirmed, not the current one), Add Server (scan or address). While the
  current server won't connect, Edit is offered outright. Scanner and form present as
  overlays over Settings, not sheets.
- Status shows only for a confirmed outage (`.disconnected`, see Grace before it shows): the title dims to
  secondary (chevron tertiary; secondary under Increase Contrast), accessibility value
  “Offline”. Retry lives in the title menu (Try Again); nothing sits beside the title.
  Only a 401 is a credential rejection (`credentialsRejected`, never inferred from an
  error message): the value reads “Sign-in failed” and the menu offers Edit Server…
  instead of Try Again. Any other failure keeps Try Again working.
- Switching servers keeps Home up (“Connecting to …”) until the new server's Home
  replaces it in place (`HomeFeature.State` is identified by its server); a call, a
  recording, or a reconnect to the same server leaves Home first. The server picker is
  only for first launch and a failed connection. The gauntlet fixture's `outage` action
  simulates an outage.
- A server identity that stops being saved has its system entries, notification ref,
  and badge forgotten (`AppFeature.forgetIdentity`).

### Server Flow (OC-582)

Kit's picks D-139 option 2, D-140 option 3 and D-141 option 4 (Title Leads), on for
everyone since p217.

- **Swap at once.** Picking a server in the title menu keeps the old Home in the
  reducer (`home.switchingTo`) while the view shows the target straight away
  (`ServerSwapTarget`): the name rolls (`ServerFlowTitle`), and the old rows leave as
  snapshot pictures while five ghost rows (`DrawerListItem.ghost`) spring in after the
  one above, like a chain (`ServerSwapMotion`, driven per frame by
  `DrawerListController.placeSwapRows`). A shimmering underline the name's width shows
  while connecting and fills when the server answers. Every spring keeps its velocity,
  so a pick mid-swap reverses smoothly.
- **Switch back.** A switch (`ConnectionAttempt.switchesBack`) that fails its health or
  Home read, or doesn't answer in `serverFlow.timeout` (8 s,
  `AppFeature.serverSwitchTimedOut`), clears `switchingTo` and puts a note first in the
  drawer: “Switched back to <name>”, the reason (“<name> didn’t answer in 8 s”,
  “Couldn’t connect to <name>”, “Couldn’t sign in to <name>”) and Try Again, or Pair
  Again for a 401. The note is seen once: closing the drawer clears it. Re-picking the
  current server mid-switch goes back with no note; re-picking the target does nothing.
  A call, a recording or an edit still leaves Home first, as above.
- **Status in the menu.** Each server's row carries a glyph and a word
  (`ServerMenuStatus`): Connected, Connecting…, Unreachable, Sign-in failed, from
  `home.serverReachability` (cleared when that server answers).
- **The pill.** A session whose server drops shows a glass pill above the composer
  (`ServerConnectionPill`, `ServerConnectionNotice`): “Reconnecting to <name>…”, then
  “Couldn’t connect to <name>” with Try Again, or “Couldn’t sign in to <name>” with
  Pair Again. Tapping it does its action; Edit Server… is in its context menu.
- **Grace before it shows.** Most drops recover in a moment (a Wi-Fi handoff, a VPN
  waking after unlock, a cold launch racing the server's addresses), so the pill and
  the drawer title read `HomeConnectionFeature.State.displayedStatus`, which stays
  connected through `serverFlow.pill.grace` (2 s) of a reconnect: from Home's first
  status at launch (restored as reconnecting until its first snapshot, which used to
  flash the pill and step the transcript by its height), after a drop, and over again
  on a return from the background. A retry from a pill already on screen shows at once.
  The reducer owns the timer (`CancelID.connectionGrace`), so it's one clock for the
  quiet grace and for Offline. Then
  Reconnecting; Offline (`.disconnected`) once `serverFlow.offlineGrace` (12 s) has
  passed with two failed attempts, or after `serverFlow.unsatisfiedOfflineGrace` (4 s)
  with no network path at all. A 401 shows at once. Try Again skips the quiet grace
  (the person asked) and restarts the 12 s. Hearing from the server (`serverConnected`
  or a snapshot) ends the reconnect and its timer (`CancelID.connectionGrace`); a live
  stream also lifts Offline back to a (quiet) reconnect until the snapshot lands.
  Settings' connection card keeps the raw status, with its own short delay.
- **Becoming active.** `HomeView` sends `.sceneBecameActive`, which restarts the
  stream and reads Home again only after the background, without a live stream, or
  after 20 s without a stream line (`HomeConnectionFeature.foregroundSilence`, three
  missed heartbeats). Control Center, Notification Center or a system alert leave a
  healthy stream alone. Coming back to a server shown Offline starts a quiet reconnect.
  A stream that drops, or whose route changes, while the app holds it in the background
  isn't reconnected there.
  Working holds still while it shows (`WorkingActivity.isHeld`). Sending is unchanged
  (docs/composer.md).
- The swap's springs are motion roles (`ServerSwapMotion`): the name arrives on
  `Motion.panelOpen`, its width, the rows and the underline's fill on `layout`, whatever
  leaves on `collapse`, and the underline fades on `dim`; its sweep runs on the ambient
  clock (`Motion.sweepPeriod`). Its own `serverFlow.*` Tunables are the chain's lag
  (`serverFlow.chainLag`, 0.08 s), the travels and the blur. Under Reduce Motion nothing
  travels and each part cross-fades on `Motion.reduced`.
- Tests: `ServerFlowTests` (reducer), `ServerFlowLabTests` (gauntlet fixture: the swap
  and switch back, the pill), `LabCompareTests/testServerSwap` (the clip).

### Welcome Preview (`welcomePreview`, t485)

A switch in Settings › Developer › Playgrounds, beside Show Welcome. Off by default;
off, the first run shows the classic welcome above. On, with no saved
server, the first run shows `WelcomeView` (`Settings/Onboarding/Welcome*.swift`):

- **The scene.** A laptop running the desktop app and a phone running this app,
  overlapping (`WelcomeSceneLayout`: the phone is 1.45× the laptop's height and stands
  over its right side). A loop of about 14.1 s (`WelcomeStory`, a pure function of
  time): the person dictates “Add an iPhone download button and show me” (the real
  `DictationScopeBar`, the words heard so far on a line above it) and sends; the
  laptop explores, opens a browser window on `localhost:3000` showing OpenCode's own
  dark-mode website (`WelcomeBrowser.swift`), edits `Hero.tsx`, hot-reloads the page
  as a “Download for iPhone” button springs open and a screenshot flashes; the
  screenshot flies to the phone and lands in the reply as its image tile; the person
  dictates “Ship it” and the laptop runs `git push`. It runs in a `TimelineView`,
  paused on the pair step, under Reduce Motion (which draws the proof as a still) and
  when the scene isn't active.
- **Real phone views.** The phone hosts the app's own rows with scripted data:
  `TranscriptMessageRow` (user bubbles, “Used N tools”, the Markdown reply),
  `ToolImageMosaic`, `WorkingIndicator`, `DictationScopeBar` (its meter fed through
  `DictationLevels`). The header and composer, which need a session store, are built
  from their real parts and metrics. The desktop is drawn to match the desktop app
  (its colours, layout and status strings), with type a little larger so it reads at
  the scene's size.
- **What carries each message.** `WelcomeCarriers`: a pearl of light from the phone's
  ↑ to the laptop's bubble along a thrown arc, and the screenshot itself, from the
  browser page to its tile. Ends come from the devices' layout (`welcomeTarget`
  anchors), so they follow any layout change.
- **The copy.** “OpenCode / anywhere.” on two lines (`WelcomeCopy.headline`, one string to
  swap; VoiceOver reads `headlineSpoken`) over “Start tasks, answer questions and review
  changes away from your desk.” and Get Started under the thumb.
- **Pairing.** Get Started swaps to one line (“On your computer, open OpenCode and go
  to Settings → Pairing.”) and Scan Pairing Code, while the scene shows the desktop's
  Pairing dialog and the phone's scanner. Other Ways to Connect opens a sheet: Run This
  in a Terminal (`opencode pair --remote`, with Copy), Paste a Pairing Link, Enter a
  Server Address, and Don’t Have OpenCode Yet? (the curl install). `WelcomeFeature`
  pairs nothing itself; its delegate requests run `AppFeature`'s classic pairing
  (`AppFeature+Welcome.swift`). A failed Paste says why under Paste and keeps the sheet.
- **Show Welcome.** Settings › Developer › Playgrounds › Show Welcome (with the switch on)
  shows it over a paired app (`HomeFeature.welcome`, `isPreview`) as an overlay, so the
  scanner and server form still present from the root. Close returns to the app with
  the server untouched; a pairing from it replaces Home as usual.
- Timings and springs are `welcome.story.*` and `welcome.motion.*` Tunables
  (`WelcomeTunables`).
- Tests: `WelcomeFeatureTests` (the story's beats), `WelcomePreviewLabTests` (the
  loop, pairing and Other Ways; `OPENCODE_CAPTURE_DIR` saves stills).

## Drawer

- The session drawer is the only session list. Never reintroduce Home, Needs You,
  a Hidden section (hidden sessions surface only through search), project filtering, Follow, automatic pinning, or an Inbox/List selector. The
  Inbox Sidebar experiment (off by default, [experiments.md](experiments.md#inbox-sidebar-oc-598))
  replaces the list's look while on; it adds no second list or selector. Its prior art:
  the desktop's Inbox mode (`inbox-model.ts`: Needs attention, Recent and Archived, a
  Working shelf, bold unread titles, archive as `session.update({archived: true})`); T3
  Code's thread list (attention first, unseen dot, swipes gated on server capabilities);
  Conductor (one item per workspace, archive keeps the list focused, History restores).
  Its Select (Android's drawer selection, opencode-android #55) ticks several sessions to
  Mark as Read or Unread, Archive, Delete (“Delete N Sessions?” asks once), Mute or Select
  All, in edit mode rather than on a hold, which stays the row's
  ([experiments.md](experiments.md#selecting-several-sessions)). The default list has no
  selection.
- Launch into the remembered last-viewed session (its persisted transcript draws the
  first frame), else a draft; a newly connected server opens a draft. What a launch or
  a return after 60 minutes in the background (`HomeFeature.newSessionAfterAway`, timed
  from `appLeftAt`, which outlives the process) shows is **Open at Launch**'s choice
  (below). Under **New Session**, coming back or launching after the hour opens a draft
  instead (`HomeFeature+NewSessionAfterAway.swift`); Last Viewed still names the old
  session. A warm return decides on the way in (`sceneWillEnterForeground`, the scene's
  background → inactive), before the app draws its first frame and before it's
  active, and swaps in place with animations disabled, so the old session never
  shows live and then jumps (Aiden's report). Only iOS's own app-switcher snapshot,
  taken when the app left, can still show the old session for the moment before
  that first frame. `sceneBecameActive` decides only if the way in was missed.
  DEBUG lab runs shorten the hour with `OPENCODE_LAB_NEW_SESSION_AFTER_AWAY=<seconds>`
  to record a return.
  A live call or recording keeps its screen, and whatever opened on the way back (a
  notification, a link, Spotlight) wins.
- **Open at Launch** (Jay's request, then Kit's: one setting) is one value per server,
  `OpenAtLaunch` (`HomeFeature+OpenAtLaunch.swift`, `@Shared(.openAtLaunchChoices)`,
  server persistence ID → choice), set in **Settings › Sessions › Open at Launch** or
  from a session's ⋯ menu:
  - **Last Session** (the default, `OpenAtLaunch.defaultBase`, one constant to flip
    back): never switches. A launch or a return after any absence stays on, or
    restores, the last viewed session; with nothing remembered, a draft.
  - **New Session**: #349's rule above, a draft after the hour.
  - **A chosen session** (`.session(id, unchecked:)`, shown in the picker by its title,
    and only while one is chosen): opens wherever New Session would open a draft (a
    launch with nothing remembered, a launch after the hour, and a warm return after
    the hour); a launch within the hour still restores Last Viewed. `returnedToApp`
    returns it and `returnToApp` opens it through `openViewedSession`, so it becomes
    Last Viewed and its read is acknowledged. It replaces an empty draft on screen
    too, but never a draft with words in it, and it stays if it's already on screen.
  - The ⋯ menu's **Open at Launch** (a checkmarked toggle under Mute;
    `HomeFeature.Action.toggleOpenAtLaunch`) chooses its session, moving it from any
    other; unchecking it returns to the choice it replaced (`unchecked`), as does
    choosing New Session or Last Session in Settings
    (`HomeSettingsFeature.Action.openAtLaunchChanged`). The footer reads “What the app
    shows when you open it, or come back after an hour away.”
  - The same exceptions win over every choice: a live call or recording, and anything
    opened on the way in (a notification, a link, an intent, Start Call). A chosen
    session the loaded list no longer has, or one archived or deleted, is cleared
    quietly back to the choice it replaced the next time it would open.
  - #381 saved a bare session ID (`@Shared(.openAtLaunchSessionIDs)`); it reads as that
    session (unchecking returns to the default) until the server's choice is next
    written, which drops it. Where a pairing
  lands is `AppFeature.PairingArrival` (`AppFeature+Pairing.swift`), decided when the
  code is redeemed. The install's first computer ever (`InstallHistory` isn't
  `.paired`; removing every computer doesn't reset it) opens a ready session (t485): `HomeFeature.Action.firstComputerPaired` makes a new draft in
  `firstSessionProject`, the most recently used project that isn't the home folder or
  root (`OpenCodeProject.isHomeFolder`; servers file stray sessions there), with
  `SessionFeature.State.firstSessionStarters` as starter prompts. They stand above the
  draft's recent projects under “Try Asking” (`StarterPromptList`) until the person
  composes; a tap types one in, unsent (`starterPromptTapped`). Once the composer has
  anything to send, the reducer clears them for good. With no project but the
  home folder it lands as any new computer does. Every pairing that lands plays the
  handshake: `.success` (the scan itself only taps) and a VoiceOver announcement
  naming the computer; nothing else shows on screen. Any other computer paired
  for the first time (no saved server is it or shares one of its addresses) opens
  the drawer on its sessions, newest first, so the person picks one; nothing is opened
  for them. It uses the Home list read pairing already makes:
  `HomeFeature.Action.pairedComputerOpened` records `drawerOpenRequest`, and `HomeView`
  opens the drawer as the drawer button does (a hidden iPad sidebar is shown). No
  sessions, a failed read, re-pairing a known server, a session already on screen, or a
  share, notification or system action waiting for it keep the old behaviour. The
  request holds only while Home is still on that bare draft (`opensDrawerForPairing`):
  after any action, a move off the draft or anything presented over Home or the draft
  (`AppFeature.State.isPresentingAnything`: the app's servers, setup and scanner
  sheets, the pairing confirmation, its error alerts, plus `presentsOverHome` and
  `SessionFeature.State.presentsOverSession`) drops it. Media and camera are view-only and can't
  open before Home's first render, when the view takes the request.
- Follows the system appearance. Searchable **Pinned → Recents**; quiet one-line rows
  with a trailing indicator: orange attention, blue unread, or running.
- Archived sessions (`time.archived`) stay out of Pinned, Recents, search, Catch Up,
  the drawer badge and the system's lists, as on desktop. Home and search ask for
  `archived=false` and drop any a server still lists; `session.archived` /
  `session.unarchived` hide or bring one back live (unarchiving one off the page
  refreshes the list). An open session archived elsewhere stays open.
- **Archive** (Adam's ask) is in a row's hold menu after Hide and the session header's ⋯
  menu above Delete Session (`archivebox`, not destructive), and a VoiceOver custom
  action: `PATCH /api/session/{id} {archived: true}` as desktop
  (`InboxSidebarFeature.archiveTapped`). The row leaves at once
  (`InboxSidebarFeature.Status.archivedIDs` is out of `visibleSessions`) with the list's
  usual removal, as Hide's; a refused request brings it back with “Couldn’t archive
  “title”. …” in the error row above the sections for 3 s. No Undo: the Archived page is
  the way back. An archived Open at Launch session is cleared at once, as a deleted one
  is. The open session stays open.
- **Archived** sits after the last row once every page is read (not while searching;
  `DrawerListItem.archived`, `archivebox`, a chevron) and pushes the Archived page
  (search, open, Unarchive, Delete; [experiments.md](experiments.md#archived-page)) over
  the drawer, the root of a `NavigationStack` with its bar hidden (`DrawerNavigation`).
- The look is D-66's Sidebar Grey: a title-size title, more room above Pinned and
  Recents, and 10 pt highlights with text on the same 20 pt edge. Type keeps D-51's
  Quiet Hierarchy (`DrawerRowEmphasis`): Pinned and Recents in headline semibold,
  secondary; the selected row semibold; unread, waiting and
  running rows medium in full primary; read rows regular at 86% (full under Increase
  Contrast); muted rows secondary; Catch Up's count in subheadline
  (`drawer.section.font`/`.tone`, `drawer.row.unreadWeight`/`.readOpacity`,
  `drawer.shortcuts.countFont`).
- Whole sidebar styles to compare are the tuning presets of `DrawerTunables.listStyles`
  (`drawer.list.presets`, the Mac page's Sidebar Style card: 1 Today (Sidebar Grey),
  Quiet Hierarchy (D-51, shipped before D-66), Compact, Airy, Editorial, Mail, Sidebar),
  with `drawer.list.*` for header weight, case and tracking,
  the Pinned/Recents break (header, gap, hairline), unread tone, read weight, the
  selected row's style, and the search button's size. Each
  defaults to, and takes the code path of, what shipped: `DrawerStyleCompareTests`
  under `scripts/lab-compare.sh` compares the list's pixels with the base build,
  whose baseline is now Sidebar Grey.
- The drawer's controls line up with the session beside it (an iPad's sidebar, or the
  phone's drawer open over the card): search's centre sits on the session header
  buttons' centre line, and New Session and Settings on the resting composer's, level
  with its +. Their vertical room is derived from those metrics, not tuned.
- A row runs while its session or any session in its family runs (each subagent
  runs its own); shells never count. Running state comes only from
  `/api/session/active` and the event stream, never a location-scoped read. Parent
  links are cached and merged, never replaced: `homeSnapshot` publishes immediately
  with already-cached links, and `HomeFeature` resolves any unknown active parents
  afterwards (`activeSessionParents`, deduplicated in flight with concurrency capped at
  2, cancelled when foreground transcript work starts, skipped while
  `isInitialTranscriptInFlight` is true, and re-triggered once when foreground loading
  ends; voice session listings use
  `completeHomeSnapshot` so their activity arrives attributed in one step). A run's start/end outranks an older
  snapshot. Last-known state shows for 2 minutes while reconnecting or after relaunch
  (`lastKnownActivityLifetime`, `cachedHomeSnapshots`). `cachedHomeSnapshots`,
  `sessionReadDates`, `sessionSeenWatermarks`, `lastViewedSessionIDs`, the pinned,
  muted and hidden session lists, and the composer's `modelVariants`,
  `recentModelIDs` and `modelDisplayNamesByServer` are `BackgroundFileStorageKey`s:
  the same files and JSON as `.fileStorage`, but a change only records the newest
  value and `BackgroundFileWriter` encodes and writes it within 500 ms on a utility
  queue, never mid-reducer on the main actor (launch's `markReadLocally`, every
  refresh, run start and end, drawer tap and stream settlement, and One Picker
  closing). Call sites skip `withLock` when the value wouldn't change, since an
  equal write still notifies every reader and saves (`SharedKeyWriteTests`). A load
  before the write reads the value waiting, so a fresh
  reference never sees an older file, and leaving the foreground flushes them
  (`.transcriptCacheFlushRequested`, `BackgroundFileWrites.flush`): once as the scene stops
  being active and again on reaching the background, never on the way back. An unchanged
  idle list re-stamps `capturedAt` at most every 30 s (`snapshotStampInterval`), so routine
  refreshes and scene changes don't rewrite the file; a change or a running session stamps
  every time. A refresh that brings the same projects keeps Home's array, so later
  comparisons (the open screen's, the share sheet's, the saved snapshot's) stop at its
  identity instead of walking every icon. A failed snapshot with a live
  stream retries with backoff instead of marking Home disconnected.
- Above the sections: **Catch Up** (only while sessions are unread or waiting, with a
  count, or briefly as All Caught Up after finishing it; see [Catch Up](#catch-up)) and **What’s New** (while features are unseen, with a dot), styled as rows led
  by a blue symbol, never filled tiles. Both shortcuts open on `Motion.layout` and close on
  `collapse`, stepped at 120 Hz with `PresenceGate` and `MotionBlurReveal`
  (`DrawerShortcutMotion`, `drawer.shortcuts.blur`, `drawer.shortcuts.scale`,
  `drawer.shortcuts.closeDelay` in seconds):
  a departing row stays mounted with its last count while collapsing its height and
  padding so the section header and session rows below glide up on the same spring
  without an unmount jump, and mid-exit reversals preserve velocity. Reduce Motion
  omits blur and scale while height still animates.
- Holding Catch Up offers **Mark All as Read** (while anything is plainly unread): it
  reads unread sessions but leaves waiting ones alone; no confirmation.
- Search is a 44 pt glass circle that morphs into the search field while a 44 pt
  circular Liquid Glass `xmark` button (`"Cancel Search"`, `.cancel` haptic) buds off its
  trailing edge inside one `GlassEffectContainer` (`glassEffectID`, `.matchedGeometry`
  transition, `DrawerSearchPill`). Tapping `xmark` or pressing Escape merges the `xmark`
  back into the pill as it folds into the search button; closing the drawer, choosing a
  session, or switching servers ends it quietly. The glass grows on `Motion.panelOpen` and
  folds on `panelClose`; the title and the bottom controls fade on `Motion.swap`. Reduce
  Motion cross-fades. While drawer
  search is active or its keyboard is dismissing, the peeking session card excludes
  keyboard safe-area and frame changes (`DrawerKeyboardHold.setDrawerSearching`,
  `excludesKeyboard`) so its composer and transcript stay stationary; the composer's row
  and keyboard gap (`ComposerKeyboardProgress`) rest as if the keyboard were down.
  Only the field (`DrawerSearchField`) reads the query, so a keystroke updates the field
  and the list, never the drawer's chrome
  (`DrawerPerfGateTests.searchKeystrokesLeaveTheDrawerChromeAlone`).
- The list is Home's snapshot page of the newest roots plus older pages read with
  `GET /api/session?cursor=` (`HomeFeature+SessionPages.swift`, 50 a page): while the
  snapshot or the last page gave a `next` cursor, a footer row (`DrawerListFooterRow`)
  shows a spinner and reading the next page starts as it comes into view. An empty page
  ends the list. A failed page keeps the list and swaps the spinner for “Couldn’t load
  more sessions” and Try Again (`.tap`). Older pages append and survive later snapshots;
  sessions they list without an idle time start read so they never flood Catch Up.
- Search filters the loaded list at once and, after 250 ms (`cancelInFlight`), asks the
  server (`GET /api/session?search=`, title match) for the rest; its results join the
  list under the local matches and page with the same footer. When the list already holds
  every session (no `next` cursor) the search stays local. A result joins `sessions`
  when opened, pinned, muted, hidden, marked or deleted. A failed search keeps what it shows.
- Alignment: everything at a row's start sits on one 20 pt leading edge
  (`DrawerMetrics.leadingEdge`); row surfaces stand 12 pt in (`rowEdge`), content 8 pt
  inside them (`textInset`). Status sits 12 pt inside the trailing edge, under the
  search button. Spacing is tunable (`DrawerTunables`); add new spacing there and derive
  dependent values rather than adding literals.
- Titles never end in “…” (OC-527). A title that overruns its row runs to the edge and
  fades out over its last 20 pt (`DrawerListTitleView`, a mask, so it works on the selected
  fill; `drawer.row.titleFade`): to the trailing inset on a row with no status, or
  `drawer.row.statusGap` (4 pt) before a Working ring or dot, which overlays the row's end.
  A title that fits is plain text. VoiceOver reads the whole title.
- **Project Icons** (OC-419, D-88 option 9, D-92), on for everyone since p217: each session row
  in Pinned and Recents leads with a 20 × 20 pt continuous rounded `DrawerListProjectTile`
  (`drawer.projectIcon.size`, `drawer.projectIcon.cornerRadius = 5`, `drawer.projectIcon.gap = 9`)
  followed by the one-line session title and the trailing status indicator (`DrawerListActivityRing`
  when running, turned by a `RenderServerLoop` so it's still turning after its cell is reused or the
  app comes back from the background, orange dot when waiting, blue dot when unread; running never replaces the
  project tile). Display names resolve in priority order: `name`, then `repository`
  (git-remote repo name), then the folder basename (`host:path` remotes without `user@`
  have no `repository` and fall back to the folder name). Icon precedence matches desktop:
  user `icon.override`, then a chosen `icon.color` tile, then the built-in OpenCode icon
  (`ProjectMark.openCodeProjectIDs`), then `icon.url`. Current desktop beta uses
  `GET /api/project` and `project.updated`; discovery is server-side and stores a
  ≤64 KB data URL in `icon.url` (anomalyco/opencode #57655, #57671). There is no
  dedicated icon route or `discovered` field; #56698 was superseded, not merged.
  `ProjectIconLoader` (`@Dependency(\.projectIconClient)`) caches by full source and
  decoder version. Data URLs decode locally, including Icon Composer's embedded SVG
  image and solid/linear-gradient sRGB or Display P3 background. Embedded images have
  bounded size/count/depth and never fetch external resources. Versioned `?v=` URLs
  are never revalidated; unversioned `no-cache` responses revalidate with
  `If-None-Match` (`304 Not Modified`), downsamples off the main thread, and defers under
  Low Data Mode. Updates arrive in place through `project.updated` SSE events without
  polling. Projects without an icon render Desktop's Muted Monochrome surface (`#5c5c5c`,
  or the chosen `V2_AVATAR` palette colour) and a disambiguated initial (`ProjectMark.initial`:
  `opencode` → `O`, `opencode-console` → `C`, `opencode-ios` → `I`, `opencode-slack` → `S`).
  Every tile, letter or image, is lit as glass (OC-578, D-137 option 3, Lit Glass Edge;
  corner radius `drawer.projectIcon.cornerRadius = 5.5` at 20 pt): a specular highlight
  centred just above the top edge (`drawer.projectIcon.highlight = 0.3`, 60% of that on
  images), a 0.5 pt white inner edge at `drawer.projectIcon.edgeOpacity = 0.6` fading 85%
  toward the bottom, and a contact shadow (0.5 pt down, 0.5 pt blur at 30%, plus 1.5 pt down,
  1.75 pt blur at 14%, times `drawer.projectIcon.shadow = 1`, and 1.5× in dark mode). The
  highlight and edge are one bitmap (`ProjectTileLighting`) drawn once per size and look,
  shared by every tile; shadows use a `shadowPath` and the tile rasterizes, so scrolling
  never redraws it. Increase Contrast replaces the edge with a solid 1 pt palette border;
  Reduce Transparency drops the highlight.
- Header: a `safeAreaInset` with `DrawerHeaderBackdrop`. Scroll-under-header progress is
  clamped to `0...DrawerTunables.fade` and held in `DrawerHeaderScrollState`, which only
  `DrawerHeaderBackdrop` reads so scrolling never invalidates `HomeView` or the drawer
  list. Footer (New Session pill and Settings cog) uses the system scroll edge
  (`drawer.edge.bottom.mode = .system`).
  New Session's symbol reads centred on the pill's round end at every text size: its
  blurred optical centre sits on the end-cap's centre (`DrawerNewSessionLabel`: leading
  `(footerHeight − glyph) / 2` less `drawer.footer.glyphBearing`, scaled; the symbol lifted
  `drawer.footer.glyphRise`, scaled; trailing `drawer.footer.padding`; OC-477,
  `scripts/inset-audit.sh`).
- The Call button (`DrawerCallButton`, `phone.fill`, VoiceOver “Start Call”) is the app's
  one call button and the drawer's voice action: the leading half of one glass capsule
  with Settings (`DrawerFooterTrailing`, `GlassEffectContainer` and
  `glassEffectUnion(id: "footer")`, each half a `footerHeight` square), one row with
  New Session: `[ New Session ]   [ Call | Settings ]`. It replaced the session
  composer's call button (Ryan, Simon and Sebastian, #mooey: calling is a global action,
  not a composer one). A full-width bar above the row (#387) went back into the capsule;
  its live-call behaviour stayed. It shows only with Voice set up and something to call (`drawerOffersCall`), or while a
  call is live (`drawerCallIsLive`, `drawerShowsCallButton`); without it the capsule is
  Settings' circle alone, the call's half folding into it (`Motion.layout`). The raised
  tap strip (`drawerControlsRaisedTargets`) has a call slot while it shows, acting as the
  button does.
  Idle, a tap (`drawerCallTapped`) sends the top screen's own `voiceTapped` (a pushed
  subagent's, else the session's), so dictation yields first and a subagent asks the
  root, and leaves the drawer open under the orb. With nothing behind the drawer to call
  (no session, or a draft with no project) it takes Start Voice Call's Last Viewed path
  (`openSystemDestination(.lastViewed, startsCall: true)`); with no session to fall back
  on either, the drawer offers no call rather than open a project picker behind itself.
  It plays no haptic of its own: the call's start (`callStarted`) does. The Delegator
  setting applies as to any call. Disabled while disconnected, like New Session.
  During a call, and until an ended or failed call lets go of the screen (its exit, or its
  failure card closed: `drawerCallIsLive` is `sessionDetail.voice != nil`, as the
  composer's call button used to wait), it shows a green `phone.badge.waveform.fill` (VoiceOver
  “Show Call”, value “Call in progress”) and a tap grows the orb, floating above the
  open drawer, into the call's card (`floatingStage(.orbTapped)`, the orb's own `.tap`).
  It never ends the call: End is on the card, a tap away, so a tap aimed at a call that
  just ended can't hang up the next.
  A hung-up call's shape landing in it (`FloatingCallCenter.isLanding`) keeps it reading
  Show Call, and it takes no tap until the shape has landed, so a redial never starts
  under the last call's landing.
  The orb breaks out of a composer-control-sized circle centred in the call's half
  (`breakoutFrom`, and for a call Siri or Shortcuts start with the drawer open), and a call
  ending with the drawer open flies into that circle fading, since the button is glass
  (`FloatingCallCenter.drawerCallButton`, `landingButton`). With the drawer shut the
  session screen has no call button, so a call ending fades where it rests.
  At accessibility text sizes New Session becomes a circle like its neighbours when its
  words don't fit even at their 0.7 minimum scale (measured against a hidden copy of the
  label at that scale), named by the Large Content Viewer, not “New S…”. Beside the Call
  button and Settings they fit on a phone about 414 pt wide or wider; narrower phones get
  the circle (`DrawerNewSessionFitTests`).
  The footer's Spacer is its gap (`Spacer(minLength: 12)` in a zero-spacing row), so it
  doesn't take a second spacing New Session's words need.
  Rows scrolled under the footer never take a touch across its full height
  (`DrawerListCollectionView.footerBand = safeArea.bottom + footerReach`, active
  whenever search isn't focused): the list turns away touches behind both the bar and
  the raised upper half of the buttons, so a tap aimed at New Session, Call or
  Settings — or catching a margin, gap, corner or disabled button — can't open a
  session row behind it. A turned-away tap that reaches `DrawerListController.view`
  instead of the SwiftUI controls is mapped back to New Session, Call or Settings by
  `DrawerFooterHitTarget` (`DrawerListActions.footerTapped`, yielding to
  `DirectionalPanGestureRecognizer`), and margins/gaps are swallowed
  (`DrawerFooterTapTests`). `drawerControlsRaisedTargets` stays inside
  `.ignoresSafeArea()` so `DrawerNavigation` never shifts it upward by the bottom
  safe area (guarded by `scripts/correct-check.py`).
  Without a call, the footer adds half the composer/footer height difference to
  align their control centres; that correction is omitted while the tray occupies
  the slot. `DrawerAlignmentLabTests` measures the tray, Mute and End centres before
  opening, while open and after closing, within 1 pt.
- **List**: a `UICollectionView` (compositional list layout, diffable data source;
  `DrawerListController`, hosted by `DrawerListView`). Only the list is UIKit: the glass
  title, search, New Session and Settings stay SwiftUI, and Catch Up, What’s New, the
  deletion error and the empty state are SwiftUI in `UIHostingConfiguration` cells. The
  controller reads Home’s state itself with `withObservationTracking` and flushes on the
  layout pass, so a change and the reveal land in the same frame and a pin drop is laid
  out before `DrawerPinDrag` measures rows. While the drawer is hidden (shut, or behind
  Catch Up) a change only marks the list dirty: nothing is built or applied and the
  observation isn't re-armed. `SessionDrawerViewController.setDrawerAvailable` posts
  `DrawerListController.drawerWillShow` as the drawer stops being hidden (the first
  frame of a drag or an open), and the list lays out everything that changed in one
  build that frame, in place: a Catch Up or What’s New row that arrived meanwhile is
  already there, never animating in as the drawer opens. A list made inside a shut drawer builds its rows once, on the turn
  after the frame that made it, so the first open has them
  (`DrawerPerfGateTests.hiddenDrawerBuildsNothingUntilItShows`). The app makes Metal's
  device off the main thread at launch (`OpenCodeApp.init`): the Catch Up row's first
  draw otherwise pays that on a visible frame, about 15 ms on the simulator. The build reads the
  visible sessions once (`HomeFeature.State.drawerSessions`), reads hidden sessions by ID
  once (`hiddenSessionIDs`), indexes projects once (`OpenCodeProject.Lookup`) and works
  out today once (`DrawerTimestamp.Day`); a row's time is worked out with the calendar
  once per minute, locale and day, then looked up. Each project's icon request (its
  cache key a SHA-256 of an icon URL that can be a 64 KB data URI) is made once per icon
  source and server (`DrawerProjectIconRequests`), so recycled cells never hash again,
  and a tile reconfigured with the same project and look isn't laid out again, keeping
  its rasterized bitmap (`DrawerPerfGateTests.projectTilesHashEachIconOnceAndRedrawOnlyOnChange`). `DrawerListModel.build(state:)` turns state
  into `Equatable` rows; a row whose value is unchanged is never reconfigured
  (`TranscriptBenchmarkTests`, `DrawerPerfProbe.rowBodyEvaluations`). Cells get values and
  `DrawerListRowActions` closures, never a store. `DrawerListSessionCell` lays out the
  project tile, the fading title (right-to-left aware), the status (a Core Animation ring
  or a dot), the selected highlight and the revealed time by hand; a
  `DrawerListRowAccessibilityView` over each row is the Button VoiceOver and UI tests see
  (label, status value, Pin/Read/Mute/Hide/Archive/Delete and Move Up/Down custom actions). Rows grow
  with Dynamic Type up to the largest accessibility size. `DrawerListPerfProbe` marks
  `drawer_list_first_frame` and `drawer_list_footprint`
  (`PerformanceSmoothnessTests.testDrawerFling`). `HomeFeature.State.busySessionIDs` observes `observedBusyTopIDs` (roots and listed
  sessions derived via `knownParents`) so unlisted subagent churn under an already-busy
  root session does not invalidate the drawer while listed subagents and multi-hop
  ancestors still update. While Catch Up is open, `HomeFeature.State.previewRevision`
  bumps only when cached transcript, active run state, or snapshot state changes for the
  preview card (`catchUp?.queue.dropFirst().first`). One UIKit view owns each
  row's touches (`DrawerRowInteraction`): a finger that rests 80 ms
  (`Coordinator.pressDelay`) or taps starts reading the session's transcript ahead of
  the tap (`drawerRowPressed`); one landing on a moving list, or whose touch the list
  takes for a scroll, reads nothing. Tap
  selects, hold opens the context menu (Pin/Unpin · Read/Unread · Mute/Unmute · Hide/Unhide · Archive · Delete,
  and Open in New Window first where windows are available) beside the held row. The menu is
  `SessionRowMenu` (`SessionRowMenu.swift`), one definition the Inbox Sidebar's rows share. No swipe actions, trailing dots, preview of the session, or
  visible Move Up/Down items. The held row never moves or changes size: UIKit grows and
  shifts any preview it lifts (about 9% and up to 8 pt on a drawer row), so it lifts an
  empty stand-in with no background or shadow, and the drawer draws the row itself: a
  bitmap of exactly the highlight's rounded rect, over the row in the window and brought
  above the menu's dim, while the row hides in place. When the menu can't fit above or
  below the row (the largest text sizes), UIKit moves it across the row's place, so the
  row stays under the dim, behind the menu. Its surface and the dragged row's
  shadow come up on `Motion.press` (`drawer.hold.style`: `inPlace`, or `flat` for no
  surface or shadow). While the menu is open the list holds still
  (`DrawerPinDrag.holdsList`); `drawer.hold.fold` (0.14 s) after an action, once the menu
  has folded back into the row, the list applies the change and the row goes where it
  leaves it: it travels to a new place (Pin, Unpin, below), puts its surface down in place
  (`Motion.press`'s exit), or fades out if it left the list. A finger lifted before the
  menu opens settles it at once; a scroll or drawer pan that takes the touch releases it at
  once. Release the bitmap, stand-in and cover on every way a hold
  ends (`-lab-lift-trace`, which also reports the held row against the row at rest as
  `drawer-lift-scale`: `scale=1.0000 dx=0.00 dy=0.00`).
- **Pins** are explicit, ordered, phone-local, server-scoped; hold and drag any session
  up into Pinned to pin it at that index, drag within Pinned to reorder, or drag a pinned
  row down into Recents to unpin (`DrawerPinDrag`, `HomeFeature.Action.drawerRowDropped`,
  `drawerRowDropReleased`, `drawerPinZoneCrossed`, `drawerPinSlotChanged`,
  `-lab-pin-drag-trace`). When nothing is pinned yet, dragging an unpinned row upward opens
  a “Drop to Pin” row at the top of the list (`DrawerEmptyPinDropZone`) that collapses
  smoothly if cancelled. VoiceOver custom actions Pin/Unpin and Move Up/Move Down reorder.
  Reuse legacy `followed-sessions.json`.
  Every pin change is one continuous move with only one copy of the row on screen. Menu
  Pin/Unpin: once the menu has folded away, the list springs the rows to their new places
  (`Motion.layout`, the Pinned header fading with them; a cross-dissolve under Reduce
  Motion) and the held row rides the same spring there, its raised surface opaque and above
  the rows it passes so no two titles ever draw through each other, then puts its surface
  down (`Motion.press`'s exit) and hands back to the row; under Reduce Motion it fades with
  the list. The row stays hidden while its held copy or a drag's lifted row stands
  in for it. The drawer draws the dragged row itself (`DrawerLiftedRow`, OC-600): the
  system's platter is drawn out of process, trailed the finger by 8–10 pt, stopped below
  the header and shrank to a thumbnail over it, and can't be measured or carry velocity.
  So the system lifts an invisible preview, and a window-level copy of the held bitmap
  sits at finger + grab offset every display frame, above the header, footer and safe
  areas. `UIDragInteraction` still drives the drop, the menu, and iPad drag-out (off the
  list's side the system platter comes back so the row can leave for a new window).
  Held within `drawer.pin.edgeBand` of the list's top or bottom, the list scrolls under it
  (`drawer.pin.edgeSpeed`). On release the row springs from the finger's velocity
  (`Motion.release`; the lift grows it by `drawer.pin.liftScale` on `Motion.microIn`) into its slot, retargeting as rows move, then the list's row
  takes over at the same place; let go over the header or footer while still over the
  list's column, it lands where the list shows its gap instead of cancelling
  (`DrawerPinDrag.landsOnCancel`); any other cancel (Escape, a release off the window)
  springs it back to where it came from. Its shadow is `drawer.pin.liftShadow`,
  `drawer.pin.liftShadowY` and `drawer.pin.liftShadowRadius`. A long auto-scroll can
  recycle the dragged row's cell; the drag outlives it and only the list leaving its
  window ends it. The dropped
  row fades its surface (`Motion.swap`'s exit). Rows making room move on `Motion.layout`. `-lab-pin-drag-trace` publishes per frame
  the finger, the lifted row's presentation frame, clipping and whether the chrome draws
  over it, summarized by `DrawerDragAudit` (follow lag beyond a frame, clipped, underlap);
  `-lab-drag-finger` draws a dot at the finger for videos. `DrawerDragFollowLabTests`
  gates them. The lab-compare `testPinMotion` records every pin motion with window marks.
  Internal builds keep a trail of drag events since the last drag began
  (`DrawerDragDiagnostics`): a hold that shows the menu but never drags logs
  `drawer_hold_no_drag` (an error when UIKit never asked for the row's items, the row
  had no lift preview or its drag was off, UIKit asked to add to a drag already under
  way, or a session never ended); UIKit asking to add logs `drawer_drag_add`, and a drag
  the drawer isn't drawing logs `drawer_drag_unmounted`. Lines carry session IDs,
  counts, timings and the list's drag flags, and the Troubleshooting export keeps them,
  for when drags stop starting until a relaunch. The delegate methods only these use
  aren't implemented in App Store builds.
- **Muted** sessions (`muted-sessions.json`) stay listed with a dimmed title but never
  join Catch Up, show the blue dot, or light the drawer button's dot; a pending request
  still shows orange on the row. Decide mute in `HomeFeature.State` (`needsCatchUp`,
  `indicator(for:)`, `drawerBadge(excluding:)`), never in views.
- **Hidden** sessions (`hidden-sessions.json`, phone-local and server-scoped like pins)
  leave Pinned and Recents but still show in search results, where Unhide brings them
  back. Hiding is list-only: Catch Up, dots and notifications treat them as before (mute
  for that). Decide it in `HomeFeature.State.visibleSessions`, never in views.
- Deletion asks first and removes the session for every client.
- **Time reveal**: a drag toward the card slides rows to reveal last activity
  (`DrawerTimeReveal`, `DrawerTimestamp`); release springs back on `Motion.release`
  (critically damped, no bounce on the way home) on the list's own `MotionDisplayLink`.
  The container, not the recognizer, remembers a pan is a reveal, so the rows always get
  their release: when the pan ends, cancels or fails, when Catch Up or a width change cuts
  it short, when the drawer shuts under it, or when the next pan begins. A second finger
  landing mid-drag doesn't restart the pan's classification (it once turned the rest of a
  reveal into a card drag that shut the drawer and left every row slid, its time showing).
  A reveal that ended while the drawer was shut lands at rest before the drawer shows.
  Reduce Motion fades
  titles into times.
- **Card-edge fade** (`DrawerListSessionCell`, a layer mask on the cell’s `contentView`):
  while a row slides, everything in it (icon, title, status, selected fill) fades
  out at the session card instead of being cut off. One mask per row, in the row's
  unslid frame, so it stays put at the card while the row moves through it: opaque, then
  a `drawer.row.titleFade`-wide ramp to clear that ends at the row's resting trailing edge
  (the card's edge). It reaches 160 pt past the leading edge
  (`DrawerTimeReveal.fadeGutter`) so the revealed time shows. It never steps: the mask is
  on from the first point of slide until the release spring settles at zero, its ramp starts
  `titleFade` past the edge and slides onto it over the first `drawer.row.revealFadeRamp`
  (32 pt) of slide, and its strength eases in on `Motion.swap` after
  it appears (a uniform veil above the ramp fades out with a `CABasicAnimation`, so a
  fast flick's big first frame shows no pop). The slide is a plain translation, so the
  fade is on the right, where the card is, in either layout direction. On release the
  spring carries the ramp back off the edge. Per frame
  only the mask's offset and that opacity change; a row at rest has no mask. Reduce
  Motion: no slide, no mask. The time is also the row's accessibility value.
  `-lab-reveal-trace`.

### Catch Up

- Behind the stack, the drift field (`CatchUpDriftFieldView`, Metal) draws at three
  quarters of the screen's pixel density and 30 fps: its dots follow a noise with a
  105 pt period and drift over seconds, so it looks the same for under a third of the
  fragment work.
- The card's title opens that session and leaves the stack, keeping its draft. The card
  expands from its inset stack pose to full screen (`SessionDrawerViewController.setCatchingUp`)
  with a growing rounded mask and border while the composer strip glides down to its
  resting safe-area edge and the Catch Up chrome and preview card fade out, without
  reflowing, stretching, or double-exposing the session. Entering, opening a card and
  returning to the drawer are `Motion.surface`; what leaves fades on `Motion.swap`'s exit on
  the same frame what arrives fades in, all held on their first frame until it's drawn
  (`CatchUpMotionStart`). Under Reduce Motion each lands at once under a cross-fade
  (`Motion.reduced`).
- Cards settle back on `Motion.release` and fly off on `Motion.flight`, both from the
  finger's speed; the next card rises on `flight`, Undo returns the card on
  `Motion.panelOpen`, the card behind eases into the stack on `layout`, and the threshold
  circle pops on `Motion.microIn`.
- While in Catch Up, once the front card's foreground load settles, `prefetchTranscripts`
  warms up to the next `prefetchCount` (3) uncached cards in the queue after the open card
  (skipping cards already in the transcript cache).
- Back and VoiceOver escape return to the drawer exactly as it was
  (`returnToDrawer`), with no haptic; Reduce Motion cross-fades. VoiceOver lands on the
  Catch Up row (`HomeView.catchUpFocusRequests` → `DrawerListController`, a `.layoutChanged`
  on its hosted element), or on the selected row once Catch Up has emptied
  (`-lab-a11y-focus-trace`).
- **Finishing** (D-133 Count to Check, `CatchUpFinish.swift`): there is no All Caught Up
  page. The last card's commit closes the stack back to the drawer on the same frame
  (`CatchUpStage.onFinish` → `CatchUpFeature.Action.finished`), so the stage never shows
  empty: it fades under the flight, which carries on over the returning drawer. Emptied
  without a flight (another device), it closes `catchUp.finish.closeDelay` (0.1 s) later,
  counted on display frames. The session returns on the finish's own spring
  (`catchUp.finish.sessionReturn`). When
  nothing is left to catch up on, `CatchUpFeature.State.justFinished` keeps the Catch Up
  row as an **All Caught Up** row. It plays while Catch Up is still closing, never waiting
  for the exit, so the close, the check and the glow read as one motion (about 1.7 s to
  rest, the check at 0.28 s): from the row's landing (`landDelay`, 0.06 s after the close
  starts) its count rolls 1→0 (`RollingNumber`), the 0 fades as a checkmark draws itself
  in the read green (`checkDelay`, 0.22 s), the title rolls up to “All Caught Up”, and a
  shimmer sweeps across once (`glowDuration`, 1.25 s: a soft band, then a narrow glint,
  `glintOpacity`, that sets off after it and overtakes it), with one `.success` haptic as the check starts (the
  reducer plays it on the same timeline). It
  rests (`catchUp.finish.rest`, 4 s from landing), then folds away on the shortcut spring.
  The row isn't a button. Reduce Motion fades the count out, the check in and the title
  across (`motion.fades.reduced`), without travel, blur or sweep. Finishing with a card kept
  unread or a request still waiting closes Catch Up without the row; Back, a card's title,
  a notification, or any other way out never shows it, and catching up again ends it.
  Unread or waiting work arriving before it rests ends it too (`.workArrived` cancels the
  timer, so no late `.success`), and clearing that work never brings it back.
  `DrawerShortcutMotion.finishStart` clocks the row (from when the drawer first shows it),
  once per finish (`CatchUpFeature.State.finishes`): search, a hidden drawer or the row
  folding and returning resume its clock rather than restart it. Every number is a
  `catchUp.finish.*` Tunable.

### Drawer gesture

- Inside a session the navigation bar is hidden; the drawer button (`DrawerGlyph`)
  carries a dot (`DrawerBadgeDot`) when another session needs input (orange) or is unread
  (blue). It arrives on `Motion.microIn` and leaves on `microOut` (a fade under Reduce
  Motion; a border under Increase Contrast); one already showing on launch or restore is
  simply there, and a change of colour lands in place.
- One reversible horizontal drag on session or drawer, settled by velocity; works while
  the transcript loads; never activates the row under it (row taps wait for the pan to
  fail). A leftward pan anywhere on the open drawer closes it.
- The card follows the finger 1:1 (`fingerTranslation`). Once horizontal, it cancels
  other recognizers; a touch that rested first (text selection, cursor, pin lift) never
  becomes the drawer pan, and neither does a touch on a text selection's handle, even
  at the edge (`BackSwipeRules.selectionHandleClaims`; `DrawerTextSelectionLabTests`).
- A row, the drawer button or Settings opening or closing the drawer always rides the
  spring, even from an update that carries no SwiftUI animation (OC-528). A drag that catches the closing
  card reverses it from where it is (`DrawerKeyboardStuckLabTests`).
- Release hands off to `Motion.release` (`DrawerSpring`, critically damped at
  `motion.springs.releaseOmega`), about 0.25–0.3 s, never leaving the drawer's bounds;
  it commits on a flick or past halfway (`MotionRelease.shouldCommit`). Subagent pages,
  Settings and the browser settle their back swipes on the same spring and rule
  (`BackSwipeSpring`). Under Reduce Motion the card lands at once under a cross-fade
  (`Motion.reduced`). The card takes the display's corner radius
  (`DrawerCorner`) from the first frame until it rests shut. Scrim and list dim
  (`DrawerDim`) derive from the one offset every frame, Reduce Motion included. What
  only flips (touches, VoiceOver's hidden and modal flags, the keyboard veil's place
  in front) is set only when it changes, never per frame; touch recovery reads the
  card's presentation layer only while an animation is on it.
- Haptic: `.snap` when the finger commits the other side (`onCommitted`), never on
  arrival or a fall-back; navigation closing it stays quiet. Prepare at touch-down.
- **Keyboard** (`DrawerKeyboardHold`): moving the drawer never resigns the composer.
  The system keyboard window (`UIRemoteKeyboardWindow`) moves with the card every frame,
  masked to the card's outline, with a matching dim veil; the hold only runs on a
  phone's drawer and not under VoiceOver or Switch Control. Choosing another session
  lets go in the tap itself (`cardWillChange`) so the new session lays out without the
  keyboard from its first frame. `release()` undoes everything. The window moves by its
  transform alone, always from its own place filling the screen (`DrawerKeyboardHold.slide`):
  UIKit sets its frame again on return from the background, and a frame set under the
  slide shifted its center, so after closing the keys stayed aside and the composer
  floated a keyboard's height above nothing (`DrawerKeyboardResumeLabTests`). Where the window can't
  be found, the keys stay and step down once the drawer rests open. Typing never reaches
  the composer while held (`isHeld`). Catch Up, the iPad sidebar, and a pushed subagent
  dismiss the keyboard instead. Known gap: the keys can lag the card by a frame; tests
  record it as an expected failure. New Session and Settings take their bottom inset
  from the window's safe area (`onWindowBottomInset`), never the keyboard's, so the
  controls never strand mid-screen above the keys (OC-528).
  Accessibility still reports held keys at the system's frame, over New Session and
  Settings, so UI tests tap them with `tapDrawerFooter` (OC-560).
  `DrawerKeyboardLabTests`, `DrawerKeyboardTests.testTheKeysSlideWithTheCard`,
  `DrawerKeyboardTests.keysReframedUnderTheSlideComeBackToTheScreen`,
  `DrawerKeyboardStuckLabTests`, `DrawerKeyboardResumeLabTests`.

## Session header

- A draft's project subtitle blur-replaces in place (`projectPicker.motion.subtitle`,
  0.25 s / zero bounce); Reduce Motion uses a 0.18 s fade. The title and capsule keep
  their identity. Only the subtitle is replaced.
- The **Project** picker is a native medium/large sheet, presented synchronously from
  cached projects with no folder reads until **Choose Folder…** is opened. It uses
  inset-grouped action and project rows, secondary footnote paths truncated in the
  middle, and a reserved checkmark column (`projectPicker.rows.*`).
- New Session's visible recent folders keep their slots for the current draft visit,
  including recency refreshes. A new draft identity or server resets every slot to
  that draft's current recency order, even when the list stays on screen.
  A choice outside those five replaces the last slot;
  selecting another visible folder keeps that choice available. Directory identity
  survives project-ID changes. The highlight moves between the stationary rows
  (`projectPicker.motion.selection`, 0.25 s / zero bounce; Reduce Motion fades).

- Legibility comes from our own background-coloured wash (`SessionHeaderStyle`,
  `SessionHeaderBackdrop`), the same on every OS, over a pocket sized to the header's
  measured height. iOS 27 uses UIKit's soft top edge; iOS 26 (or Developer Mode's
  **Force App Blur**, or tuning) uses the app's own `variableBlur` (`SessionHeaderAppBlur`,
  `VariableBlurView`, `fadeStart = pocket - 12`, `fadeEnd = pocket + 16`, `radius = 8`),
  tint-free. On iOS 26 only, `TranscriptListViewController` hides `collectionView.bottomEdgeEffect`
  (a gray slab under the floating composer, which owns `contentInset.bottom` without a bottom
  edge container); iOS 27 keeps UIKit's bottom edge.
- `VariableBlurView` attaches a new filter on every change (never edit one in place, or
  Core Animation won't resend it). A scroll reveal (the drawer's title, iOS 26's header)
  changes the radius every half point scrolled, so the radius is drawn in
  `VariableBlurView.radiusStep` (0.5 pt) steps: a full reveal attaches a handful of
  filters, not one per frame, and lands on the tuned radius exactly
  (`DrawerPerfGateTests.headerRevealAttachesAHandfulOfFilters`). It keeps `UIVisualEffectView`'s tint subviews at alpha 0
  across appearance, window, and layout updates, so the material tint never reappears as a
  hard-edged gray band. iOS 26 also hides them outright and re-hides them on `AppThemeTrait`
  and contrast changes. `variableBlurAttachesANewFilterOnEveryLiveChange`,
  `variableBlurKeepsItsTintHiddenAcrossAppearanceChanges`,
  `variableBlurKeepsTintSubviewsHiddenAcrossAppearanceThemeAndContrastTraitChanges`,
  `testHeaderBlurTuningKnobsChangeTheBlurLive`.
- Reduce Transparency: opaque fade, no material. Increase Contrast: opaque wash.
- Header styles (A/C/D/F/G) are tuning presets only (`session.headerStyle`,
  `HeaderBlurTunables`); there's no Header Style picker. The old `session-header-preset`
  preference is ignored. Force App Blur and the header readout live in Experimental ›
  Troubleshooting. Judge the blur on a phone.
- The title capsule is centred on the header's centre line between the drawer button
  and the trailing controls, hugging its text (18 pt insets) with the project name
  beneath (omitted for `global`); long titles grow both ways, then truncate.
- While a page read runs (shown after 350 ms, held at least 900 ms), the title breathes
  (`TitleBreath`, D-48); Reduce Motion uses a steady dim. Auto Rename breathes from the
  tap; the new title waits for the breath to finish (`BreathingTitleHold`), then
  blur-replaces. A session switched in place shows its title at once. A failed or
  unchanged rename leaves the title and shows “Couldn’t rename” for 2.2 s (no alert).
  An unchanged rename prompt sends nothing. Its field (like every alert text field,
  Rename Server included) shows the system clear button while editing (`AlertTextFields`).
- Tapping the title plays `.tap` and opens the **Session sheet** (medium/large): title
  (tap to rename), project, directory, model, context, cost (a root includes its
  subagents), a **Media** row (Session Media, which replaces the sheet;
  [media.md](media.md#session-media)), then Compact, Fork, Export (Markdown or JSON),
  Pin, Mark as Read/Unread, Mute, Delete. The title's rename target grows downward over the location line to 44 pt
  or more as drawn: the sheet's grabber takes touches just above it.
- The glass **…** button opens the same actions as a menu
  (`SessionFeature.Action.sessionMenu`, `SessionActionPresentations`), with **Media**
  (`sessionMediaTapped`) before Session Info, **Open at Launch** (a checkmarked toggle)
  after Mute, plus **Report a
  Problem** when Developer Mode is on (`ProblemReportSheet`, `TraceUploadsFeature`). Its
  whole 44 pt square takes taps (`.contentShape(.rect)` on the `Menu`): the glass blooms
  across the square, and a circle-only target let corner taps press it and open nothing
  (`testHeaderControlsTakeTapsInsideTheEdgeContainer`). Its
  rim is the context gauge, computed like the TUI's `contextUsage`: neutral below 80%,
  orange from 80%, red from 95%, hidden when unknown. Read context from the first 8
  messages of the page refresh transcript response (no second message fetch) and on
  settlement after `session.step.ended` (`limit=8`), never by polling.
- **Send Feedback** (the session header's **…** menu, `session-menu-feedback`): see
  [Send Feedback](#send-feedback).
- **Report a Problem** (Developer Mode only, in the session header's **…** menu): opens a
  small sheet (`ProblemReportSheet`) with an optional note, an off-by-default **Include
  Screenshot** toggle, a one-line summary (`“App logs from the last 10 minutes, this
  session’s ID, app version and device model”`), **Send** (`openCodePrimaryButton()`,
  `.confirm` haptic), and **Cancel**. Nothing is uploaded automatically; pressing **Send**
  uploads the app-wide diagnostics timeline, recent `AppLog` lines, and the previous run
  (when recent or after an unexpected foreground exit) tagged with the session ID and
  a hashed server key (`ShareConversation.serverKey(for:)`; never message text, tokens,
  server addresses, usernames, or pairing codes) to `packages/voice-logs` under
  `RetryPolicy.send`. It then queues a short `[problem report …]` message (note, report ID,
  trace link) into the session's family root (else the most recent top-level session)
  with the full report attached as `report-<id>.md` through the composer's file upload,
  so the agent reads it with its tools (inline where the server has no uploads), and
  message IDs derived from the report ID, so a retry can't post twice; a failed upload
  still sends the report. The
  sheet shows **Sending…** until both settle, then **Sent** with a short report ID to copy
  (`.tap` haptic) or **Couldn’t send report** with **Try Again**; a “Sent to session” toast
  (`.success`, or “Couldn’t send to session” with `.error`) shows over Home.
- List actions and deletion exist only for list rows, never subagents, and go through
  Home via `SessionFeature.Action.Delegate`. Child sessions keep “Back to main session”.

## Multiple Windows (iPad, OC-512)

iPad only (`UIApplication.supportsMultipleScenes`); always on, no switch. An iPhone has one
window and every path below is off there (`SceneWindows.isSupported`,
`MultipleWindows.isSupported`), so it behaves exactly as a single-window app. Code:
`App/SceneWindows.swift`, `App/WindowRoster.swift`, `App/AppFeature+Windows.swift`,
`Core/ActiveScene.swift`, `Server/OpenCodeClient+SharedEvents.swift`; tests
`MultipleWindowsTests`, `WindowRosterTests`, `AppWideWorkTests`.

- **Opening.** Drawer row menu › Open in New Window (`macwindow.badge.plus`), or the Dock and
  App Exposé’s New Window. A row drag also carries the window’s `NSUserActivity`
  (`ai.opencode.mobilecode.session-window`); the iOS 27 simulator’s SpringBoard refuses that
  drop, so dragging out is unverified there.
- **Roles (`WindowRoster`).** Driven by scenes connecting and disconnecting
  (`UIScene.didDisconnectNotification`, the window’s probe view moving into a scene, and a
  sweep of `connectedScenes` before each join), never by a window’s state deiniting: SwiftUI
  may keep state after its scene goes or make new state for a live scene (a reload). The
  **primary** shows `OpenCodeApp.store`; a window joining after the primary’s scene
  disconnected takes it over (an iPhone scene reclaimed in the background, an iPad window
  closed and reopened), and state replaced in the same scene hands its role to the new
  state. Every further iPad window is **secondary**, with a store of its own. On iPhone new
  window state always takes over the one scene, so there is only ever one store.
- **App-wide work.** The system action inbox (Siri, App Intents, Spotlight, quick actions,
  controls), shares, and quick action and widget publishing belong to the **app-wide
  owner**: the connected primary, else the first connected secondary. `WindowAppFeature`
  drops `isAppWide` actions in any other store. `AppWideWork` is the one place that starts
  the inbox (which keeps only its newest listener) and reads pending shares, moving them to
  the owner’s current store at once, inside every roster change and store swap, so while any
  scene is connected the owner’s store is listening. It isn’t tied to a view, so a window
  going away can’t strand it; with no owner it stays where it is, still handling intents
  that run in the background.
- **Shared or per window.** Shared: the server list and saved server, pins, read dates,
  muted and manually unread sessions, cached snapshots, settings. Per window: the session
  shown, last-viewed session (in memory for a further window), the drawer, the sidebar
  (`HomeFeature.isSidebarShown`, in memory for a further window), the composer and its
  draft, Catch Up. Switching server in one window leaves the others on theirs. A call starts
  in one window at a time (a second is refused with `.warning`).
- **The window in use.** On iPad each window carries `ActiveSceneTracker`, a gesture
  recognizer that notes the touched scene and fails at once. Window-dependent services ask
  `ActiveScene`: the photo picker, the share sheets, full-screen media, Mermaid, location
  snapshots, the key-command HUD, `openURL` (a further window’s store gets
  `OpenURLEffect.activeScene`; links, the browser and Notification Settings open from the
  window that asked) and keyboard dismissal. In-App Notice and request-dock haptics,
  sounds (Sound Effects, [experiments.md](experiments.md#sound-effects-oc-588-d-142)) and
  announcements play only in the window in use (`SceneWindow.isFront`). Untracked (iPhone),
  every lookup is the old one.
- **Notification taps** go to the connected window showing that session, else the connected
  window in use on that server, else the store doing the app-wide work. A closed window’s
  kept state never gets one.
- **Restoration.** A further window’s value (server + session) follows the session it
  shows, so SwiftUI brings it back on that session.
- **Shared server reads.** On iPad, one `/api/event` upstream per server for every window
  (`SharedEventStreams`), and the session list and attention reads every window’s Home makes
  after the same event join one request started within 150 ms (`SharedReads`).
- **Lab.** `OPENCODE_LAB_DISCONNECT_ON_BACKGROUND=1` (DEBUG) disconnects a scene when it
  backgrounds while keeping its window state alive.
- **Simulator `backboardd` restarts.** The iPad simulator’s `backboardd` aborts in Core
  Animation (`FlattenNode::retain_surface` → `MTLTextureDescriptor` validation) in Windowed
  Apps mode, mostly on a minute boundary, with OpenCode uninstalled too: a simulator bug.
  With two OpenCode windows open it also fires on most transitions, so iPad checks beyond
  one step at a time need a real iPad.

## Settings

- Settings pushes full screen from the right over the drawer and session
  (`SettingsPresentation`): an overlay with its own navigation stack, never a push over
  Home (that restarts the session's tasks) and never a sheet. Home parallaxes and dims
  beneath; a leading-edge swipe (28 pt, `SettingsNavigator`) follows the finger; Back
  returns to the drawer as it was. VoiceOver escape goes back one level. The push runs on
  `Motion.surface`; a swipe's release commits by `MotionRelease.shouldCommit` and settles
  from the finger's speed. Reduce Motion cross-fades, a swipe's release included. Every way
  in sets `HomeFeature.State.isSettingsShown`.
- Root (D-145 option 2): the connection card; then Appearance, Sessions, Voice, and
  Notifications; What’s New, **Controls & Shortcuts** (`settings-controls-and-shortcuts`) and
  **Send Feedback** (`settings-feedback`); Server Details while
  that experiment is on; then
  **Experimental** (`settings-experimental`, value “2 On” while experiments are on, a style
  menu off its default counting as one) and **Developer** (`settings-developer`, value On or
  Off for Developer Mode), footer “Unfinished features, diagnostics, and live tuning.”; then
  the version line. The old Advanced page is gone: every experiment is in Experimental and
  Developer holds only the developer tools.
- In the App Store build (`APP_STORE`, docs/releasing.md#app-store-build) the root is the
  connection card, **Server Details** under it, the preferences, then **Controls & Shortcuts**
  (`settings-controls-and-shortcuts`), **About**
  (`settings-about`, `AboutView`: version, build, Privacy Policy, Support, Record
  Diagnostics and Troubleshooting), **Send Feedback** (`settings-feedback`) and **Privacy
  Policy** (`settings-privacy-policy`,
  `AppLinks.privacyPolicy`), and the version line. No What’s New, Experimental or Developer.
- **Controls & Shortcuts** page (`ControlsAndShortcutsView`, `ControlsAndShortcutsFeature`),
  in both builds: where to find every system piece the app ships, so App Review (or anyone)
  can find and try it. Spec: [system-integrations.md](system-integrations.md#controls--shortcuts-page).
- **Sessions** page (`SessionsSettingsView`, `Settings › Sessions`, D-145 option 2):
  regular preferences for the session screen, grouped by where they act.
  - **Open at Launch** (`settings-open-at-launch`): New Session, Last Session, or the
    session chosen from its ⋯ menu (see Open at Launch above).
  - **New Sessions:** **Start In** (`@Shared(.newSessionStart)`, `NewSessionStart`), as Rune
    desktop's “New sessions start in”. **Default Directory** (the default) starts a draft
    that names no folder in the folder the server was started in (`GET /api/location`,
    read on every connect into `HomeFeature.Action.defaultDirectoryLoaded` and kept with
    the saved snapshot); until the server has said, or under **Recent Project**, it starts in
    the project with the newest session. A folder asked for (the voice agent, the first
    computer paired) or a restored unsent draft's folder still wins. The footer names the
    folder once known.
  - **Composer:** **Return Key Sends** (`@Shared(.returnKeySends)`, off by default, footer
    `“⌘↩︎ always sends.”`). Return inserts a new line unless enabled. **Default Agent**
    follows while Agent Selection is on.
  - Graduated experiments join the section for where they act; a new area gets a section
    here before it gets its own page.
- **Appearance** page (`AppearanceSettingsView`, `ThemesSettingsView`, `Theme.swift`,
  `ThemePalette+Generated.swift`): the **Mode** picker (`System`, `Light`, `Dark`) and a
  **Theme** row showing the active theme's name and a three-dot palette swatch
  (`ThemeSwatchTile`: overlapping canvas, accent, and syntax dots with card knockout rings,
  D-110), pushing **Themes** (`Settings › Appearance › Themes`). On **Themes**, the top of
  the screen is an edge-to-edge live session-timeline stage (`AppearanceTranscriptPreview`,
  rendering real `TranscriptMessageRow` views in the theme's own canvas, D-109) while the
  curated starter **Theme** list (`System`, `OpenCode`, `Tokyo Night`, `Catppuccin`,
  `Dracula`, `Rosé Pine`, `GitHub` — generated by `scripts/generate-themes.ts` from
  `packages/ui/src/theme/themes/*.json`, showing only each theme's three-dot swatch and
  name) scrolls independently below across a progressive-blur soft scroll edge
  (`ThemesSoftEdgeBackdrop`, tunable via `AppearanceTunables`
  `settings.themes.softEdgeHeight`/`.softEdgeBlur` in `.tuningContext(.settings)`). Choosing
  a theme or mode cross-fades the Settings surfaces (`SettingsThemeSurface`), preview, and
  window traits (`AppThemeTrait` with `affectsColorAppearance = true`) live in place without
  cell teardown; `System` delegates directly to UIKit system colours and is pixel-identical
  to default iOS.
- **Notifications** page: this iPhone's notification permission; **Server**, whether the
  server runs the notify plugin (`GET /api/plugin`, read each time the page opens) with
  **Set Up with OpenCode** while it's missing or not running and **Check Again**; and the
  **In-App Notices** picker (`Off`, `Needs Input`, `All Activity`). Set Up takes What's
  New's Try It path: the new-session draft, keeping anything typed, gets
  `HomeFeature.notifyPluginSetUpPrompt` (`opencode plugin add opencode-mobile-notifications`,
  dropping the old private-repo entry) for the user to review and send.
- **Voice** page (`VoiceSettingsView`, `VoiceSettingsFeature`): the dot scope plays a
  simulated exchange while Voice is on, above the **Voice** switch. For GPT-Live and
  Realtime, one **Voice Provider** row (`VoiceProviderPage.swift`) comes first: who runs
  calls, where, and Ready, No key, Update OpenCode or Offline. It opens the provider page
  (Choose Automatically, Other Providers, and Your OpenAI Account, the only place the
  phone's OpenAI key appears)
  ([voice.md](voice.md#voice-provider-server-voice-and-gemini-live-oc-440)). Then
  **Model** (provider-grouped `VoiceEngine` menu); Grok has no provider row and keeps its
  **xAI Key** row (`Verified` / `Saved` / `Missing` status and inline editor) under Model.
  Then **Voice** (`CallVoicePicker` with disk-cached TTS previews per provider and voice);
  and **Raise to Talk**, **Call Sounds** (voice.md, Sounds) and **Call History**
  (`VoiceCallLogList`). The rows follow `VoiceRoute.resolve`: Grok always shows its xAI
  phone-key row and no unrelated server error. Home’s Start Call and What’s New’s call
  action use the same route availability. The full precedence table is in
  [voice.md](voice.md#engines-and-settings).
- **Server Details** page (OC-513, D-125 Overview Tiles;
  `ServerDetails.swift` reducer, `ServerDetailsView.swift`, `ServerDetailsTrays.swift`,
  `ServerBrand.swift`): the last row of Settings › Developer (p217), keyed by the server's
  `persistenceID` so a server switch opens a fresh page. One unscoped read each of
  `GET /api/mcp`, `/api/skill`, and `/api/integration` (no `location`, so it never fans out).
  **Problem banners** sit on top, sign-in first then failures, each with its action (**Sign In**,
  **Retry**); a banner leaves while its server connects. Then three **tiles**: **MCP Servers**
  (connected count and each server's brand tile ringed in its status colour: green connected,
  dashed orange needs sign-in, red failed, a travelling blue arc connecting, a faint rim off),
  **Accounts** (count and overlapping provider marks), and **Skills** (count and the first
  names). Each tile or banner opens a **sheet** that zooms out of it: the MCP list with a
  capsule action per row (Connect, Retry, Sign In, Disconnect), one server with its full error
  and one action, the accounts with their method (Sign-In, API Key, Environment), or the
  searchable skills. Connect and Retry call `POST /api/experimental/mcp/{name}/connect`
  (retried only when unsent: it restarts the server), Disconnect `/disconnect`, then reread.
  Sign In runs the integration's OAuth method (`GET /api/integration/{id}`, `POST
  …/connect/oauth`), opens the page and polls the attempt, or asks for the code in `code`
  mode, then connects; leaving the page cancels the read, the polling and the attempt. The
  server sends no logos: known services use bundled marks (`mcp-*`, `provider-*` in
  `ProviderIcons.xcassets`), others a monogram tile. The server has no plan or usage route.
  Pull to refresh.
- **Experimental** page (`ExperimentalSettingsView`, `Settings › Experimental`): the
  experiments in open groups by `ExperimentalGroup` (Composer, Calls, Drawer, Transcript;
  [experiments.md](experiments.md#settings)), nothing else.
- Choices in Settings lists (In-App Notices) are
  `SettingsMenuRow`s, as native Settings shows them: the whole row opens the menu, and the
  value sits in the secondary colour with an up-and-down chevron, never the tint.
- **Developer** page (`DiagnosticsView`, `Settings › Developer`, from the root): grouped into sections with
  one-line footers: **Recording and Diagnostics** (Developer Mode, Record Diagnostics,
  Include Transcripts and Touch Probe (docs/motion-tooling.md) while recording in Debug and
  TestFlight builds, Motion Watch and Demo Call Audio with one-line row descriptions
  when Developer Mode is on, and Troubleshooting), **Team Feedback** (enrollment status for
  `opencode://team/join` links, Replay Tutorial, and Leave Team Feedback, routing three-finger
  Scrawl recordings and redacted `ProblemReportBundle` diagnostics to the Problems board's
  Team Feedback queue), while Developer Mode is on **Tuning** (Mac pairing and
  Playgrounds including Onboarding), then **Server Details** (above).
- **Connection card** (`ConnectionCard`, `ConnectionMonitor`): an EKG of real
  `/api/info` health checks on an LED grid; system green when connected, orange when slow
  or unstable (contrast variants on light), neutral while reconnecting or switching, red
  offline (`ConnectionTraceTint`). Name (`friendlyName`: user's name verbatim, else
  the machine's name formatted as “My Mac”, or “Server 1” for an unnamed IP), status glyph and round trip (the
  rolling average of the last three answered checks, like a game's ping), address and route;
  Retry inline while Offline; a 401 reads “Sign-in failed · 401” with Edit Server…
  instead of Retry. It opens the server page (status, address, version, Servers, Rename
  Server…). Switching from there stays in Settings
  (“Switching to <server>”, `switchingTo`).

## Send Feedback

A form that posts to Bellhop, the team's feedback inbox (`OpenCode/Settings/Feedback/`,
`FeedbackFeature` on Home). One multipart `POST https://api.blhp.app/v1/feedback`, no SDK;
the contract is <https://blhp.app/docs/feedback.md>, which rejects unknown fields.

- **Ways in:** Settings › **Send Feedback** and the session header's **…** menu. Both send
  `HomeFeature.Action.feedback(.requested(context))`; the sheet presents from Home's root,
  over Settings too. Neither shows when the build has no report key.
- **Report key:** `BELLHOP_REPORT_KEY` in `Project.swift`, read from Info.plist
  (`BellhopReportKey`, `FeedbackConfiguration`). It is publishable: it can only send feedback
  to this app. Rotate it there.
- **Screenshot:** the app's own key window, rendered as the form opens
  (`FeedbackImage.windowJPEG`), never the device's screen, through `ScreenCaptureFeedback`
  (flash and shutter). `ScreenshotPolicy.problemReport` applies, so Settings, other marked
  screens and password fields give no picture. The person can remove it and add photos, up
  to 5 images. Every image leaves as a JPEG at 80%, at most 2048 px on its longest side.
- **Form:** category (Bug, Idea, Question), optional subject, message (required), the
  images and an optional email; **Send** is in the navigation bar, where the keyboard never
  covers it, and turns into a spinner while sending. There is no anonymous switch (Ryan,
  November 2026): feedback without an email is the anonymous kind, and the email is never
  remembered, so the next one starts anonymous too.
- **What's sent:** the app's name, version (the Settings one) and build; `ios`, the iOS
  version, model identifier and locale; `install_id` (`@Shared(.feedbackInstallID)`, a random
  UUID made on the first send with an email, never a hardware ID); and `metadata`: `screen` (the
  top `.screenName`), `instance` (the server's name in the app), `model`, `agent`, `commit`.
- **Without an email** it goes as `"anonymous": true`: no install ID and no `instance` (a
  server's name can name its owner). The field's footer says so, and what is still sent.
- **Sending:** an `Idempotency-Key` (a UUID made at Send) and the body are built once
  (`FeedbackRequest`) and repeated for every retry, and for **Try Again** while nothing the
  send carries has changed. `FeedbackSender` retries network failures and 5xx up to 4 times
  with backoff, and `409`/`429` after `Retry-After` (up to 20 s); no other 4xx.
- **Errors**, in a row at the top of the form that scrolls into view (Send tries again):
  offline, an image too large (`413`) or
  unreadable (`415`), too many sends (`429`), and “Feedback is unavailable right now.” for a
  key problem (`401`/`403`, logged).
- **Privacy:** the app's `PrivacyInfo.xcprivacy` declares what a send carries (email address,
  customer support, photos, user ID for the install ID, other diagnostic data), linked and not
  tracking, for app functionality. The App Store build keeps the form (Settings › Send
  Feedback, beside About, and the session menu): it's started by the person, shows what it
  sends, and carries no timeline or app log.
- **After:** “Thanks for the Feedback”. When the response says `"email": "pending"`: “If the
  team replies, you’ll get an email. You’ll need to confirm your address once.” Nothing is
  emailed at submission.
- Haptics: `.confirm` on Send, `.success` or `.error` on the result, `.warning` for an email
  that doesn't parse.

## What’s New

- When you ship something user-facing, add one file to `OpenCode/Settings/WhatsNew/Entries/`
  named `<yyyy-mm-dd>-<NN>-<id>.swift` (the entry's day and ID; `NN` orders a day's entries,
  higher is newer, so take one above that day's highest) declaring
  `nonisolated extension WhatsNewShipped { static let <camelCaseID>: WhatsNewEntry = .feature(…) }`
  (or `.smaller(…)`). That file is the whole change: the build's “Register items” phase
  (`scripts/registries.py`) generates `WhatsNewEntry.all`, newest first by the file's day
  and `NN`, into the gitignored `WhatsNewList.generated.swift`. `correct-check.py` fails on
  a misnamed entry file, an entry declared outside `Entries/`, or a committed generated list.
  Example: `Entries/2026-10-31-01-mute-sessions.swift` declaring
  `static let muteSessions: WhatsNewEntry = .feature(id: "mute-sessions", day: "2026-10-31", …)`.
  What's New top entries are user-facing features only (`audience: .everyone`); developer
  tooling entries are marked developer (`audience: .developer`) and shown only in
  Developer Mode under **Developer Updates** (never triggering the drawer's unseen badge).
- A **feature** (`.feature`): new permanent ID, day, optional `audience` (`.everyone` by
  default, `.developer` for developer tooling), few-word Title Case title, SF Symbol,
  tile `Tint`, one or two plain sentences, two to six one-sentence `details`, a concrete
  `example`, and a `tryIt` destination where possible (`newSession`, `prompt(text)`,
  `modelList`, `call`, or `open(page)` for a Settings page: `themes`, `sessions`, `voice`,
  `notifications`, `servers`, `experimental`, `experiment("<ExperimentalFeature raw value>")`,
  `developer`; they navigate, never send).
- A **smaller change** (`.smaller`): ID, day, title, symbol, one sentence, and an
  optional `tryIt` (usually `open(page)` for the setting it names; it gives the row a page).
- List rows carry no action: icon, title, summary, unread dot and chevron. An entry with a
  `tryIt` puts its action on its page as one full-width `openCodePrimaryButton()` pinned in
  the page's foot (`.safeAreaBar(edge: .bottom)`, so it stays in reach above the scroll
  edge), labelled by what it does: “Try It” for a prompt (VoiceOver hint “Opens a new
  session with the prompt typed in”), “Open Themes” for a Settings page, “Manage Servers”,
  “Start a Call” or “Set Up Voice”, “Choose a Model”, “New Session”. Entries without one
  show no button. A smaller change with a `tryIt` opens a page too (the same
  `WhatsNewDetail`); the rest stay plain rows. The button sends
  `WhatsNewFeature.Action.tryTapped(_:from:)` with the entry's ID: a Settings page pushes
  over that entry's page (`WhatsNewFeature.State.settingsPage`, also Voice's settings for a
  call before Voice is set up); the rest leave What’s New through Home (`tryWhatsNew`).
  Build the list's rows inline in its `ForEach`: rows returned by a helper method left
  every other row empty on iOS 27. A
  prompt opens a new session on the server in use, in the most recent project, with the
  prompt typed in and not sent. There's one new-session draft, so words already in it
  stay and the prompt goes below them (`typeBelow`), once: a draft already holding it
  (whitespace aside) is left as is. Over an open draft with words, Try It stays on that
  draft. An `experiment` page scrolls Settings › Experimental to that
  row and tints it briefly.
- Prefer adding a detail to an existing feature over a new entry. Name only settings
  paths that exist. When merging entries keep the newest one's ID and day
  (`WhatsNewTests.previousIDs`).
- UI tests scroll historical entries into view before asserting on them: new entries
  move older ones below the lazy list's initial viewport.
- What’s New is a page pushed like Settings, from the drawer row or Settings. Unseen
  features bring back the drawer row with dots; smaller changes never do. Entries are
  seen when the page closes (`WhatsNewFeature.Action.closed`). Settings › What’s New ›
  Show in Drawer (or Hide on the row) turns the row off.
- A fresh install starts with every entry seen (t485): the first launch of a build that
  records `InstallHistory` (`AppFeature+Migrations`) finds no saved server, seen ID or
  earlier migration marker, marks `WhatsNewEntry.all` seen and records `.fresh`, so only
  entries from later builds come as new. Anything an earlier build saved records
  `.paired`: an upgrade, which keeps what it hasn't read. Saving a server
  (`OpenCodeServer.remember`) records `.paired`; nothing resets it.

## Notifications and the app badge

- Notifications are opt-in and anonymous. Composer sends (never voice delegations)
  attach `metadata.notification.callbackURL` (`PromptNotification`); the server's notify
  plugin (`packages/notify-plugin`) encrypts the title, body, session ID and status on
  the user's server, for this phone. The app automatically exchanges P-256 public keys
  directly with the plugin over the saved server's HTTPS connection (never via the relay);
  it uses a saved HTTPS alternate if the current address is HTTP. No additional setting
  or pairing code. With no secure enrollment, the updated plugin sends only a generic alert.
- The stateless relay (`anomalyco/opencode-notify-relay`) receives a sealed callback on `/v2/notify`
  and forwards only ciphertext and a random ref under “OpenCode” / “New activity”. The
  notification extension authenticates and decrypts locally before showing a preview or
  counting it. A failed or unavailable key leaves the placeholder; a tap routes only
  from verified content. Removing the server forgets the ref, key and cached callback.
  The app reads keys off the main actor (`NotificationKeysClient`) and caches each
  ref's derived key until it is paired again or removed. Clearing delivered
  notifications reads the session from the `<ref>:<sessionID>` thread the extension
  wrote after verifying, decrypting only when it isn't there.
  Empty `NOTIFY_RELAY_URL` hides notifications. Older plugins do not understand v2 URLs;
  deploy the relay first, then update the plugin and app. See the relay's README for its protocol.
- The app badge (`AppIconBadge.swift`) is Catch Up's count for the server in use.
  Publish `appBadgeLedger` only once list and attention reads have settled on a live
  connection, so outages hold the last count. Permission requests include `.badge`, and
  the notification center's answer is remembered for the run (looked at again when a
  scene comes back active, a prompt is answered, or the notification settings page
  opens), so a badge update never waits on it. `AppIconBadge` writes the ledger and calls
  `setBadgeCount` only when they change, so a session switch that keeps the count costs
  no badge call; the scene going inactive or coming back active makes the next publish
  write both, since the extension may have changed them meanwhile.
- The ledger (session IDs, hashed server key `ShareConversation.serverKey(for:)`, and
  notification ref) goes to the App Group; the notification service extension adds a
  finished run's session while the app isn't live (not for another server, a muted
  session, or the one on screen). The relay and plugin know nothing about it.
