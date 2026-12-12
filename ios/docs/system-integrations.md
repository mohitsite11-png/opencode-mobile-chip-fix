# System integrations

Siri, Shortcuts, the Action button, Control Center and Lock Screen controls, quick
actions, Spotlight, `opencode://` links, the Share Sheet suggestions, and the share
extension. Code lives in `OpenCode/System/Intents/`, `OpenCodeShare/`, and
`OpenCodeWidgets/`.

## One router

- Every entry point makes a `SystemAction` (server key; destination: last viewed, a
  session, or a draft in an optional project; whether it starts a call).
- Intents post it to `SystemActionInbox`, which holds it until `AppFeature` listens.
  Quick actions arrive via
  `NotificationAppDelegate.application(_:configurationForConnecting:options:)` (cold) and
  `SystemSceneDelegate` (warm); Spotlight as `CSSearchableItemActionType`;
  links through `onOpenURL`.
- Pairing links (`https://host:port/auth/connect/<code>`, the universal link
  `https://opencode.ai/pair#<payload>` whose fragment is base64url JSON
  `{"code","urls","name"?}` (`applinks:opencode.ai`; the fragment never reaches a server and is
  never logged), and custom-scheme
  `opencode://pair?code=<code>&url=<origin>[&name=<name>]` / `opencode-ios://pair?…`) validate
  before touching Home or calls, ask for confirmation (`PendingPairing`) when
  opened from `onOpenURL`, a transcript tap, or an in-app browser tap, copy/share
  as the non-fetching `opencode-ios://pair` deep link, and are excluded from
  `LinkPreviewPolicy` and `BrowserLinkPolicy` so a preview or browser never
  spends the single-use code.
- `AppFeature.systemActionReceived` resolves the server like notifications do
  (switching servers, fetching a session the list lacks). Home's `systemActionOpened`
  opens the session (`sessionTapped`), a draft (as New Session), or a call (the call
  button's `voiceTapped`). Keep that one path; never add a second router.
- Links only open. Never let a URL start a call or send a message.
- `AppFeature` holds system actions until Home's list has loaded (`snapshotLoaded`).
  Last Viewed resolves from the remembered ID, fetched if unlisted.

## The session directory

- Intents' queries read `SessionDirectory` (`system-sessions.json` in the App Group;
  the widgets extension reads the controls' copy), never the network. It holds titles,
  project names and directories, pins, and last-viewed per server; never message text
  or credentials.
- Home publishes it whenever `systemPublication` changes; the same debounced publish
  (`SystemIntegrationClient`) updates Spotlight and quick actions. `HomeView` sends
  `systemPublishRequested(voiceAvailable:)` when Voice settings change.
- Entries carry no times: each server's sessions are in recency order, so a run's
  activity changes the directory only when it moves a session up the list. Home hands
  over the publication's inputs; `SystemIntegrationPublisher` builds the entry once
  the 500 ms debounce passes, off the main actor, and drops one that comes out the same
  as its last job. Siri's App Shortcut parameters update only when the sessions or
  projects themselves change, not their order; the controls' copy is read from the
  keychain once per launch (`ControlDirectoryStore.remembering`).
- System-facing IDs are `<serverKey>:<sessionID>` (the key is a short hash of the
  persistence ID), so no address reaches the system.
- Spotlight indexes titles and project names only, domain = server key. Removing a
  server deletes its domain; each publish deletes sessions that left the list.

## Intents and quick actions

- **Start Voice Call** defaults to Last Viewed Session, then New Session; without Voice
  set up it opens Settings.
- **Start Voice Call in Background** (App Shortcut “Background Call”, experimental
  `backgroundCallIntent`) is for the Action button: an `AudioRecordingIntent` and
  `LiveActivityIntent` (`supportedModes` background, then `.foreground(.dynamic)`). It
  shows the call's Live Activity as Connecting first (`VoiceLiveActivityClient.prestart`;
  ActivityKit refuses a background start with `.visibility` without
  `LiveActivityIntent`, and the mic must not open without an activity), then posts
  the action with `startsInBackground`, which Home's call path follows with
  `startIfNeeded` because no call view appears to send it. The call's first update
  takes the activity over (`awaitCall`). The experiment off, a cold launch (nothing
  listening on `SystemActionInbox`), a refused activity, or no call within 8 s
  ends the activity and `continueInForeground`s to Start Voice Call's path.
- At most four quick actions: static New Session (Info.plist), Start Call while Voice is
  set up, then recent sessions.
- Ask OpenCode runs in the background with the saved server's credentials
  (`SystemPromptSender`) and requires an unlocked phone.

## Controls (`OpenCodeWidgets/OpenCodeControls.swift`)

- **Start Call** and **Open Session** are configured with a session
  (`SessionControlConfiguration`, a `SessionEntity`: Last Viewed by default, New
  Session, pinned and recent). **New Session** takes none.
- Configuration queries run in the widgets extension, which compiles
  `SystemAction.swift`, `ControlIntents.swift`, `SystemEntities.swift`, and
  `SessionDirectory.swift` with `OPENCODE_WIDGETS` and reads
  `SessionDirectory.forQueries()`.
- The extension has no App Group. Never give it `system-sessions.json`, the App Group's
  keychain group, or `Shares/`. The app writes the controls' copy (`forControls`: pinned,
  50 newest recents, last viewed; titles, project names, IDs only) to one keychain item
  in a group only the two share (`ControlDirectoryStore`,
  `5NZ4Q7NXJ4.ai.opencode.mobilecode.controls`, after first unlock, this device only),
  then reloads `OpenCodeControlKind.sessionControls`. The app's own ID stays first in
  `keychain-access-groups`.
- A control's button carries only the choice's ID, so a tap runs no query; the router
  resolves it and says so if the session is gone. Labels come from the copy
  (`SessionControlValue`), so renames show without reconfiguring.
- `SessionControlTests`;
  `SystemIntegrationTests.testControlCenterOffersTheSessionsForASessionControl`.

## Controls & Shortcuts page

Settings › Controls & Shortcuts (`OpenCode/Settings/ControlsAndShortcutsView.swift`,
`ControlsAndShortcutsFeature.swift`) lists everything this section covers, in both builds,
so App Review can find and try it (1.0 (757) was paused under 2.1: “how to locate the widget
feature”). It names nothing compiled out of the App Store build or behind Experimental
(no Background Call, no Session Live Activity).

- A top note: OpenCode has no Home Screen widgets; its widget extension adds controls and
  Live Activities.
- **Controls:** each control's name, symbol and description from `OpenCodeControlInfo`
  (`ControlIntents.swift`), which the controls' gallery entries use too, then numbered steps
  for Control Center, the Lock Screen and the Action button. There's no public API to add a
  control and no `App-Prefs:` link, so the page only tells.
- **Live Activities:** **Show a Sample** starts a real dictation activity with
  `DictationActivityAttributes.isSample` through `DictationLiveActivityClient.showSample`. It
  must never look like recording (App Review could read a red mic as background microphone
  use): everywhere it shows (Lock Screen, expanded, compact and minimal island) a blue
  `sparkles` replaces the red mic, “Sample Live Activity · Sample · 0:12” the recording's
  line, and a neutral `xmark` End (“End sample”) the red Stop; the keyline is blue. A real
  recording's activity is unchanged. It ends after
  60 s, on **End Sample**, on the activity's Stop (Home ends any activity no recording owns;
  the page follows the command), or when the page goes (its store, and timer, go with it);
  launch ends a leftover one. It never replaces a recording's activity, and a recording
  starting takes over from it. With Live Activities off in iOS Settings
  (`ActivityAuthorizationInfo`, read again each time the app comes back) the button is
  disabled and the footer says so. One line each says when the real ones show (dictation,
  calls).
- **Siri & Shortcuts:** one phrase per App Shortcut every build has, `ShortcutsLink()`, the
  Home Screen quick action and Spotlight. Keep the phrases in step with `AppShortcuts.swift`.
- **Share:** one line. **Notifications:** opens iOS's notification settings through
  `NotificationPermissionClient.openSettings`.
- `ControlsAndShortcutsTests`, `ControlsAndShortcutsUITests` (the sample needs simslim's
  `widgets` on; it skips otherwise).

## Share Sheet suggestions

- Opening or sending to a session donates an outgoing `INSendMessageIntent` with
  conversation `<serverKey>:<sessionID>` (`ShareSuggestion`); deleting a session
  deletes its donations. `OpenCodeShare` declares `IntentsSupported`.

## Share extension (`OpenCodeShare`, D-38)

- A composer: the shared content large at top, session chips above an app-style
  composer (New Session first, then Pinned, Recents, a search sheet), Send, and
  **Continue in OpenCode**. Opens on a suggestion's session, else last viewed.
- It compiles only Foundation files from the app (`OpenCodeServer`, `ShareHandoff`,
  `SharedImageEncoder`, `ComposerFileStaging`, `SharedItemLoader`, `ShareCredentials`,
  `ShareSender`, `ShareConversation`, `ShareComposition`, `ShareSuggestion`, plus
  `AppGroup` and `AttachmentFileType`); keep them free of Dependencies and TCA.
- It can't compile the app's motion roles (`Motion` reads `TuningStore`), so
  `ShareComposition.Roles` keeps a copy of their defaults and `ShareMotion` builds the
  same curves, poses and press from it; `ShareSendMotionTests` fails if a role's
  default changes without the copy.
- **Send** (`ShareSender`): create a New Session with a client-made `ses_` ID, upload
  files up to 25 MB (`/api/experimental/fs/write`), post the prompt with a client-made
  message ID and the notify callback in the app's wire format (`ShareSenderTests` vs
  `OpenCodeClient.promptBody`). Retry connection failures and busy answers on a 20 s
  budget; try other addresses once. On success: checkmark, `.sensoryFeedback(.success)`
  (the one exception to the haptics rule), donate, a local “sent” notification that
  opens the session, close.
- Failure offers Try Again and **Send Later**, which stages a `.send` in `Shares/` with
  the IDs it tried so nothing lands twice; the app sends it when the composer takes it
  (`sharedSendRequested`, no tap haptic), unless something was already typed there.
- **Continue in OpenCode** stages `.openInComposer` and opens `opencode://share` via the
  responder chain's `UIApplication`, falling back to a notification, then “Saved. Open
  OpenCode to continue”. The app opens the session with the share in the composer and
  the keyboard up (`composerFocusRequest`).
- Credentials reach the extension only through one App Group keychain item
  (`ShareCredentialStore.live`, after first unlock, this device only), written when the
  stream connects and when the app leaves the foreground, removed with the server.
  Every keychain read and write, and every `share-targets.json` write, runs on one serial
  queue in `ShareInboxClient.live`, never on the main thread. Home hands over
  `ShareTargetsPublication` on every change; the queue builds the targets from it and
  skips ones identical to the last written. `share-targets.json` never holds secrets. On upgrade the app and extension keep the
  saved server but discard legacy plaintext-capable push callbacks. The share sheet uses
  the app's encrypted callback; it does not receive the notification decryption key.
- The extension's Info.plist mirrors the app's ATS exceptions
  (`ShareCredentialsTests.extensionTransportSecurityMatchesTheApp`), and its
  `NSExtensionActivationRule` predicate accepts up to 10 files or `public.json` items,
  10 images, 10 movies, 1 web URL, and text. `SharedItemLoader` stages `UTType.json`
  and file-URL text representations as file attachments inside the provider callback,
  preserving compound filenames (such as `.txt.json`) and raw bytes.
- Shared images go through `SharedImageEncoder`, the composer's encoder (1568 px long
  edge, JPEG 0.8), one item at a time so the extension stays under its memory limit.
  Files downsample straight from disk up to 100 MB (RAW up to 20 MB: developing RAW
  peaks past the limit); in-memory data is capped at 20 MB; an in-memory `UIImage` is
  drawn once at the sent size, never re-encoded at full size first.
  `ShareComposerUITests` needs a simulator build that keeps entitlements.

## Session Live Activity (Experimental, OC-576)

- `sessionLiveActivity`, off by default; off, nothing is tracked and nothing changes.
- An accepted send on the open screen (or the session a draft's send creates) starts
  following its root session's run (`HomeFeature.State.sessionActivity`,
  `HomeFeature+SessionActivity.swift`); a later send replaces it. ActivityKit starts an
  activity only in the foreground, so a run that settled before it showed gets none.
- It shows the session title and Working with the agent's step (a tool's row title,
  Thinking, Replying; never message text) and a timer; Needs your input while the session
  has a pending request; then Done with the reply's opening prose line
  (`SessionLiveActivity.preview(in:)`, 80 characters, never logged; the widget marks it
  `.privacySensitive()`, so it's redacted while locked and on a hidden-content Lock Screen)
  or Failed. A run stopped from the
  app ends it at once. A settled activity ends with `.after` 4 minutes.
  Tapping opens `opencode://session/<id>?server=<key>`, where a pending request docks.
- While it works, a step change alone reaches ActivityKit at most every 1.5 s
  (`SessionActivityStepThrottle`: the latest step when the interval ends, or at once when
  the scene goes inactive, since the Lock Screen is next); a start, a
  rename, Needs your input, Done, Failed or an end goes at once. ActivityKit budgets
  updates, and each one wakes the widgets extension.
- Home keeps it current while the app runs (the derived `sessionActivityRun`, watched in
  `detailChain` and after `builtBody`'s fast stream path). On leaving, the stream's 30 s
  hold plus one background-task `/wait` (25 s, `waitToSettleSessionActivity`) can settle
  it. There is no push: a run still going after that shows its last state, then reads
  “Last seen working” once stale (15 minutes after its last update), until the app runs again.
- The widget is `OpenCodeWidgets/SessionRunLiveActivity.swift`; attributes in
  `System/LiveActivity/SessionActivity.swift`; the owner is `LiveSessionActivity`.
  `SessionLiveActivityTests` cover the mapping, Home, and leaving Home.

## Client tools and Share Screen with Agents (Experimental)

- The app hosts a client MCP server named `ios` over OpenCode's
  `/api/experimental/client-mcp` WebSocket (`System/ClientTools/`): the server is the MCP
  client and the phone answers its JSON-RPC (`initialize`, `ping`, `tools/list`,
  `tools/call`). Agents in that location always see `ios_voice_open_url` (`url`, optional
  `title`; [voice.md](voice.md#open-link-requests)) and the audio tools
  ([below](#audio-in-calls)).
- `share-screen-with-agents`, off by default under Calls, adds
  `ios_voice_request_screen` (optional `reason`), which asks the person during a
  call ([voice.md](voice.md#screen-requests-experimental-sharescreenwithagents)). It returns
  `{"type":"image","data":<base64>,"mimeType":"image/jpeg"}` with a text line, or
  `isError` with the reason it was refused. `tools/list` offers it only while the
  experiment is on (`ClientToolsFeature.State.tools`); a call to it while off is refused as
  an unknown tool. The tool set is part of `ClientToolsTarget`, so turning it on or off
  reconnects and the server lists tools afresh.
- One socket (`AppFeature.clientToolsTarget`): Home's server, in the call's directory,
  from the call's start until it ends, in the foreground or not. Every tool refuses
  outside a live call, so an open session without a call has no socket. Only the
  connection's fields (address, credentials, headers, directory) count as a change, so a
  renamed server or refreshed snapshot keeps the socket. The server attaches a client MCP
  per location (`location[directory]`), so only sessions in that directory see the tool.
  Authorized with Basic like every request, so no ticket. Moving the call moves it.
  `ClientToolsFeature` redials after 0.5 s, doubling to a minute, so a long call
  (in the background too) doesn't dial a server that's away every few seconds. The
  server's `notifications/initialized` resets the wait. A reroute redials at once
  and resets it too, whether the slot is waiting or still dialling. A request
  reaching the server wakes one wait per stretch without a socket and keeps the
  backoff, since a server that answers REST may still refuse the client MCP route
  (`answerWakeUsed`). Each dial goes to the address the server answers on now
  (`ServerLinkClient.route`). A failed keep-alive ping closes the socket so it
  reconnects. A handshake answered 404, 405 or 501 (`ClientMcpProtocol.permanentStatuses`)
  means the server has no client MCP route: the slot logs it once and stops
  (`unavailable`), and won't connect to that server (address, credentials, headers) again
  until the target's server changes or the app restarts. There's no older route to fall
  back to. Status and closes log under `network` with their slot, without addresses.
- A second socket (`delegatorClientToolsTarget`, slot `delegator`) for the session a
  live call's delegator steers when it's in another directory: the Automatic "Voice"
  session usually lives in the server's default one. Its ID comes from the delegator
  (the session it last steered, else the remembered Automatic or picked one, never the
  call's own); one `getSession` per call reads its directory
  (`AppFeature.voiceDelegatorLocation`), then the socket opens on Home's server. It
  closes when the call ends or the delegator moves into the call's directory. It offers the same tools as the first (the delegator is what
  plays audio on the call), and its calls take the same refusals and exactly-once
  replies.
- Every `tools/call` gets exactly one reply. `ClientMcpSockets` records each call as it
  arrives; a reply goes out only if its call is still unanswered (`reply` returns whether
  it went), and runs in its own task, so a cancelled caller still answers. A socket torn
  down (a new target, off, backgrounded) stays 250 ms for replies already on their way,
  then refuses what's left before it closes; a socket that closed by itself refuses
  nothing, as the server has failed those calls. Either way `ClientToolsFeature` sends
  `.disconnected(connection:)`, which takes that socket's card or capture away.
- A request is refused at once when no live call is on screen, the app is in the
  background, or something covers the call's composer: the drawer, Settings, What’s New,
  Catch Up, server editing, the pairing scan or confirmation, an alert, a
  picker, folders, a shell's output, the in-app browser, or an answer in progress
  (`AppFeature.State.screenRequestRefusal`, `openLinkRefusal`). The server's attached-MCP
  execution limit (10 minutes) comfortably covers the card's 60 s.
- One client tool card at a time: a link while a screen request is up or capturing, or
  a screen request while a link is up, is refused as busy. A link's scheme is checked
  first, so a bad link is refused whatever the phone is doing.
- Whole-phone capture (other apps) would need a ReplayKit broadcast upload extension; not
  here. `ClientToolsTests` cover the protocol, exactly-once replies,
  reconnects, refusals and routing.

## Audio in Calls

- The same `ios` client MCP server always offers `ios_voice_play_audio` (`url`,
  optional `title`) and `ios_voice_audio_control` (`action`)
  ([voice.md](voice.md#audio-in-calls)). Both are listed with `readOnlyHint: false`.
- They follow the same one-reply rule as screen requests (its unanswered calls are
  refused as a socket closes), but aren't refused in the background or when something
  covers the composer; they need only a live call.
- The phone fetches the URL itself, so the audio must be reachable from it over https.
  For a file on the agent's Mac, the agent should either upload it somewhere public
  (a short-lived R2 or S3 presigned URL) or serve it over the tailnet with
  `tailscale serve` (`https://<mac>.<tailnet>.ts.net:<port>/file.mp3`; the phone is on the
  tailnet). A server route that streams a workspace file to the phone would remove that
  step; it isn't built.

## Verifying

- Siri, the Action button, and a control's tap need a phone. `SystemIntegrationTests`
  drives links, quick actions (warm and cold), Spotlight, and control configuration in
  the simulator.
