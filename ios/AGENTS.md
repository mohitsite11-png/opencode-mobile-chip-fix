# OpenCode iOS: agent rules

Rules for every change. Area specs live in `docs/`; read the one for the area you touch
before changing it, and update it in the same commit when behaviour changes. Each
subsystem folder has its own `AGENTS.md` (what lives there, what to reuse, its traps);
it loads when you read files in that folder. Every file lives in a subsystem folder,
never at `OpenCode/`'s root (`python3 scripts/correct-check.py`), and stays under
about 1,200 lines: add to the area file (`SessionView+Composer.swift`), not the base.

## Subsystems and area docs

| Subsystem | Folder & local rules | Spec | Test tier |
| --- | --- | --- | --- |
| App entry & root scene | [OpenCode/App/AGENTS.md](OpenCode/App/AGENTS.md) | [architecture.md](docs/architecture.md) | `smoke`, `full` |
| Shared primitives, logging, haptics, glass, motion, themes | [OpenCode/Core/AGENTS.md](OpenCode/Core/AGENTS.md) | [architecture.md](docs/architecture.md), [native-ui-guidance.md](docs/native-ui-guidance.md), [motion.md](docs/motion.md) | `smoke`, `full` |
| V2 server client, auth, network retries | [OpenCode/Server/AGENTS.md](OpenCode/Server/AGENTS.md) | [network-resilience.md](docs/network-resilience.md) | `smoke`, `full` |
| Session container, header, stack, shells | [OpenCode/Session/AGENTS.md](OpenCode/Session/AGENTS.md) | [transcript.md](docs/transcript.md), [drawer-and-settings.md](docs/drawer-and-settings.md) | `area transcript` |
| Transcript rows, Markdown, math, scrolling | [OpenCode/Transcript/AGENTS.md](OpenCode/Transcript/AGENTS.md) | [transcript.md](docs/transcript.md), [transcript-flicker.md](docs/transcript-flicker.md) | `area transcript` |
| Composer, attachments, dictation, model picker, requests, outbox | [OpenCode/Composer/AGENTS.md](OpenCode/Composer/AGENTS.md) | [composer.md](docs/composer.md) | `area composer` |
| Drawer, Home, Catch Up, server switcher, notices | [OpenCode/Drawer/AGENTS.md](OpenCode/Drawer/AGENTS.md) | [drawer-and-settings.md](docs/drawer-and-settings.md) | `area drawer` |
| Settings, connection, pairing, Onboarding, What’s New | [OpenCode/Settings/AGENTS.md](OpenCode/Settings/AGENTS.md) | [drawer-and-settings.md](docs/drawer-and-settings.md), [experiments.md](docs/experiments.md) | `area settings` |
| Voice calls (GPT-Live WebRTC & Realtime) | [OpenCode/Voice/AGENTS.md](OpenCode/Voice/AGENTS.md) | [voice.md](docs/voice.md), [voice-gpt-live.md](docs/voice-gpt-live.md), [voice-resume.md](docs/voice-resume.md) | `area voice` |
| Media viewer, agent files, link previews, Mermaid | [OpenCode/Media/AGENTS.md](OpenCode/Media/AGENTS.md) | [media.md](docs/media.md), [link-previews.md](docs/link-previews.md) | `area media` |
| Experimental in-app browser | [OpenCode/Browser/AGENTS.md](OpenCode/Browser/AGENTS.md) | [experiments.md](docs/experiments.md) | `area media` |
| Siri, controls, Spotlight, links, Live Activities, Share & Push bridges | [OpenCode/System/AGENTS.md](OpenCode/System/AGENTS.md), [OpenCodeShare/AGENTS.md](OpenCodeShare/AGENTS.md), [OpenCodeWidgets/AGENTS.md](OpenCodeWidgets/AGENTS.md), [OpenCodeNotifications/AGENTS.md](OpenCodeNotifications/AGENTS.md) | [system-integrations.md](docs/system-integrations.md), [drawer-and-settings.md](docs/drawer-and-settings.md) | `area settings`, `area voice` |
| Tunables, Tuning Panel, Playgrounds | [OpenCode/Tuning/AGENTS.md](OpenCode/Tuning/AGENTS.md) | [tuning.md](docs/tuning.md) | `area settings` |
| Diagnostics, perf signposts, Developer Mode traces, Scrawl | [OpenCode/Diagnostics/AGENTS.md](OpenCode/Diagnostics/AGENTS.md) | [performance.md](docs/performance.md), [motion-tooling.md](docs/motion-tooling.md) | `area settings` |
| Unit tests, UI/lab tests, scripts & release tooling | [OpenCodeTests/AGENTS.md](OpenCodeTests/AGENTS.md), [OpenCodeUITests/AGENTS.md](OpenCodeUITests/AGENTS.md), [scripts/AGENTS.md](scripts/AGENTS.md) | [SESSION_LAB.md](scripts/SESSION_LAB.md), [motion-tooling.md](docs/motion-tooling.md), [performance.md](docs/performance.md) | [TestPlans/README.md](TestPlans/README.md) |
| Versions, TestFlight, beta feedback | [scripts/AGENTS.md](scripts/AGENTS.md) | [releasing.md](docs/releasing.md) | |
| Code health: simplify and review coverage | `scripts/code-health.ts` | [code-health.md](docs/code-health.md) | |

## Scope

- Build only what Kit asked for. Tester feedback is a bug report at most: fix reproducible
  bugs, never add features or visible changes from it without Kit's confirmation.
- Show anything visible Kit didn't ask for as a prototype or screenshot first. Gate
  unfinished features behind Experimental, off by default (docs/experiments.md).
- Native SwiftUI only. Never introduce React Native, Expo, or a web view app shell.
- Team chat: Slack #mooey (`C0C70GDV9MM`). Post product and UI ideas there when asked.

## Architecture

Decisions and rules: [docs/architecture.md](docs/architecture.md). Before adding a helper,
check `OpenCode/Core/AGENTS.md` and the touched subsystem's `AGENTS.md` so you reuse
existing primitives instead of duplicating them.

- TCA reducers own durable state, navigation, and cancellable I/O. Plain objects own
  60–120 Hz motion, audio meters, and byte batching (`EventBatcher`), sending reducers
  coarse semantic events or bounded batches, never per-frame actions.
- Small `@Reducer` features with `@ObservableState`, scoped stores, `@Presents` for
  presentation, cancellable effects. Split big features into child reducers; never call
  `reduce(into:action:)` from a reducer (use private helpers).
- Test with exhaustive `TestStore` by default, cancellation included. Never add test-only
  flags to production state; configure through dependencies.
- Services are `@Dependency` clients, never new `static let shared` business singletons;
  a single process-wide instance stays private behind its client. Hot loops resolve a
  dependency once in `init`.
- No side effects in views: pasteboard, URL opening, file cleanup, and network go through
  actions and dependencies. No stores in cells: hosted cells get `Equatable` values and
  action closures (`TranscriptDisclosureState` holds row UI state).
- UIKit owns containers, lists and collections, keyboard geometry, gesture arbitration,
  responders, and anything that updates per frame (`UICollectionView` with diffable data,
  native cells, `observe {}` / `UIKitNavigation` for TCA). SwiftUI owns leaves: Liquid
  Glass controls and morphs (`glassEffectID`), forms and Settings, and hosted Markdown
  until a native renderer matches it. A new list is a collection view; a new scrolling
  row is a native cell unless it needs a glass morph.
- Hosting seams: one host per surface, value props plus an action closure, no
  environment overrides (`scenePhase`) to make hosted content work; if a fix needs one,
  move that leaf to UIKit.
- Metal for continuous per-frame visuals (`MTKView` via `DotScopeMetalShared`, SwiftUI
  `.colorEffect`/`.layerEffect`); never text or layout, never `.layerEffect` over hosted
  UIKit views.
- Private APIs only when no public API can do it, with a kill switch, `AppLog` logging, and
  a tested public fallback (see docs/architecture.md).
- Mutate `@Shared` keys only in reducers, only when the value changes. Key `.onChange` on
  small `Equatable` values. Protocol decoding stays out of reducers.
- Keep `ComposableArchitecture2Deprecations` on; no deprecated observation or navigation.
- Materialize `OpenCode.xcodeproj` (gitignored) from `Project.swift` via `keel ensure` or
  `scripts/ensure-project.sh`; `scripts/test-tier.sh`, `mac-remote`, `mac-sim-lease`, and
  `ci_post_clone.sh` run it automatically (~2 ms when clean).
- iOS 26.0 minimum for every target, set once in `Project.swift`. Never pass
  `IPHONEOS_DEPLOYMENT_TARGET` to `xcodebuild` (it breaks swift-perception). No pre-26
  fallbacks. Gate iOS 27 APIs through `Glass.swift` helpers or availability
  checks; never raise targets or upgrade dependencies for a new API. Recheck official
  availability before adopting a newer SDK feature (docs/native-ui-guidance.md).
- Iterate on SwiftUI and reducer bodies with HotReloadKit, gated behind `Env.flag("HOT_RELOAD")`
  in `Project.swift` (`HOT_RELOAD=true scripts/hotreload-local.sh`); the
  default project builds without `../hot-reload-kit`.
- Build-setting changes need the 1 MB stack guard test or a device check: phone main
  threads have much smaller stacks than simulators.

## Server contract

Detail: [OpenCode/Server/AGENTS.md](OpenCode/Server/AGENTS.md).

- Current V2 only, no fallbacks for older routes: `/api/info`, `/api/form` (questions are
  forms), session `/inbox`, experimental `/wait`, DELETE to cancel a form, `opencode pair`
  codes (JSON `{"code","urls"}` or one https link).
- REST snapshots are authoritative; SSE invalidates and projects. Keep SSE-only rows a REST
  window omits until a durable settlement; never re-append text deltas when reconciling.
- Never turn a failed request snapshot into empty attention state.
- For compatibility bugs compare the running server's `/openapi.json` with client routes;
  run the opt-in `liveServerReadContract()` test when changing connection or request routes.
- A `location[directory]`-scoped read (and session `permission`/`form` routes) boots
  that location's whole service graph, MCP processes included. Never fan them out over
  history; bound them to a small hot set (`HomeFeature.attentionDirectories`).

## Network retries

One policy, one layer (`NetworkRetry.swift`): rules, idempotency and budgets live in
[OpenCode/Server/AGENTS.md](OpenCode/Server/AGENTS.md) and
[docs/network-resilience.md](docs/network-resilience.md). A loop with its own retries
runs its calls under `NetworkRetry.$policy.withValue(.once)`. What the person sends rides
`RetryPolicy.send`; a multi-step voice tool shares one `RetryBudget`.

## Logging

- Log only through `AppLog` (categories `send`, `network`, `stream`, `voice`, `app`;
  `AppLog.perf` for gauntlet timing marks): sends, retry decisions, reconnects, failures.
  Never add another `Logger`; `NSLog` only in DEBUG lab traces.
- Log IDs, counts, lengths, statuses, timings. Never tokens, credentials, server
  addresses, pairing codes, message text, or file contents (`logSummary`, `logDescription`).

## Haptics

- One vocabulary (`Haptic`, `HapticsClient.swift`): `.tap` control acted, `.lightTap`
  the + menu or its recent photos opening and their rows chosen (as light as a pick),
  `.selection` choice changed, `.confirm` firm commit (start a call, confirmed delete, Stop
  Shell), `.cancel` backing out (End, Close, cancel dictation, Stop), `.threshold` drag
  crossed its act point, `.snap` drawer committed, `.attention` request docked (top screen
  only, not during a call), `.success`, `.warning`, `.error`.
- Play through `@Dependency(\.haptics)` (`play`; `prepare` at touch-down) or
  `.haptic(_:trigger:condition:)`. Never make a `UIFeedbackGenerator` or use
  `.sensoryFeedback` (the share extension is the one exception).
- Answer the finger on the press, not the animation. Copies play `.tap`; navigation
  (except opening the session sheet from the title, which taps) and closing stay quiet;
  no-ops play nothing. Voice cues: docs/voice.md. `HapticsAuditTests` pins it.

## UI style

- Follow the HIG ([Buttons][hig-buttons], [Materials][hig-materials],
  [Accessibility][hig-a11y]): standard controls, sheets, menus, safe areas, transitions.
- Glass is for controls and navigation, never message, code, image, or card backgrounds.
  Use native button styles; never layer custom glass or blur over system glass.
  Geometry, press clipping and identity rules: [Liquid Glass](docs/native-ui-guidance.md#liquid-glass).
- `openCodePrimaryButton()` for Next/Send, `openCodeSecondaryButton()` for Back/Skip.
  Peer controls share a size; hierarchy comes from style. Red only for destructive roles.
- Touch targets are at least 44 × 44 pt. Align visible glyphs and text, not hit frames.
- Align visible ink, not frames: SF Symbols carry uneven padding and mass. A glyph reads
  centred where its blurred ink's mass sits (the blur test), not where its box does: in a
  capsule's end that point sits on the end-cap's centre (x = radius, y = height / 2), in a
  circle on its centre, within 0.5 pt. Match the corner's concavity: no ink crowds the curve
  (nearer it than to the top edge, give or take 2 pt). Look at every crop; equal numbers
  aren't proof. Nudge with Tunables, keep the 44 pt target. Check: `scripts/inset-audit.sh`
  (OpticalInsetLabTests, a release gate).
- SF throughout (BerkeleyMono only for onboarding's brand marks). Dynamic Type, readable
  light/dark contrast, meaningful accessibility labels, selection cues beyond colour.
- Respect Reduce Motion, Reduce Transparency, and Increase Contrast. Keep message and
  attachment identities stable; keep purely visual animation state in views.
- When one element replaces another, the new one enters on the same frame the old one
  starts to leave (soften with blur, scale 0.96 and fade; shorter exit); never sequence
  an exit before an enter.
- Values Kit judges on a phone are `Tunable`s, not literals; bake agreed ones back
  (`bun scripts/tune.ts bake`, docs/tuning.md).
- Simulators under-render glass and edge blur: judge legibility on a phone.

### Tap targets

- One owner for hit shapes: icon and glass controls take theirs from
  `.openCodeTapTarget()` or `.openCodeGlassCircle(_:)` (`OpenCode/Core/TapTarget.swift`),
  which set the 44 pt frame and the interaction and VoiceOver shapes together. Never a
  circle or capsule content shape; a view faded to 0 also gets `.allowsHitTesting` and
  `.accessibilityHidden`.
- The target only sets a minimum: size the visible glass yourself, and pin a flexible
  label (`Color.clear`, a shape) with `.frame(width:height:)` first or it stretches.
- `scripts/correct-check.py` (`tap-target`) flags drift, including UI tests that tap an
  element's centre by coordinate (use `tap(_:)` or `tapDrawn()`, which rotate audited
  controls through their 0.1 / 0.9 corners). Escape hatch: `// tap-target: ok <reason>`.
- `TapTargetAuditTests` (`scripts/tap-audit.sh`) taps every control's centre and corners,
  keyboard up and down and at large text, and sweeps for invisible blockers. It runs in
  nightly, and before a TestFlight release when the batch touches composer, drawer or
  core (docs/architecture.md §7).

## UI vocabulary

| Concept | Say | Not |
| --- | --- | --- |
| A conversation with the agent | **session** | chat, conversation, thread |
| A child session the agent started | **subagent** (notices name its agent) | task, child, agent run, agent |
| A command the agent or `!` started | **shell** | job, process, terminal |
| Permission, question, or form for the user | **pending request**; **Needs your input** | prompt, answer needed |
| A user message not yet delivered | **pending message**: **steering** or **queued** | queued update |
| The agent is busy | **Working** | Running…, Thinking (unless reasoning) |
| A turn or shell cut short (status, labels, notices) | **interrupted** (“Interrupted”, `hand.raised.fill`) | stopped, cancelled, aborted |
| Swiping through unread and waiting sessions | **Catch Up** | inbox, review |

- “Agent” means a primary agent (Build, Plan) or the session's own assistant.
- Title Case (short articles and prepositions lowercase) for buttons, menus, titles,
  toggles, and empty states (“Mark as Read”). Sentence case for status, captions, banner
  details, and errors. No trailing period on labels, titles, or one-line status.
- Errors read “Couldn’t <verb> <noun>”, never “Could not” or “Unable to”.
- Stop is the verb the user taps (Stop, Stop Shell, “Stopping…” while it lands); what it leaves behind is **interrupted**.
- Counts: “1 subagent · 2 shells”, “3 pending requests”.
- Curly quotes and apostrophes, the ellipsis character, unspaced em dashes in prose only.
- Accessibility labels name the thing (“Choose model”); values carry state. Hide
  decorative glyphs.

## Testing and verification

- Loop mode while Kit is trying a change on his phone: the smallest change for one note, an
  incremental Debug build on the working branch, `scripts/phone-install.sh`, hand back. No
  tests, smoke, proof or review until he says it feels right.
- Ship mode, once: the unit tests you touched, `ios-train check`, one review. The release
  train runs smoke; don't run it before hand-back. Other test tiers (TestPlans/README.md):
  `scripts/test-tier.sh smoke`, `area <name>`, or `changed`
  (all run `OpenCodeTests` only by default; `OpenCodeUITests` require `--ui` or
  `OPENCODE_ALLOW_UI_TESTS=1`, and multi-shard sweeps require `--shard` or
  `OPENCODE_ALLOW_UI_SHARDS=1`).
- Full and Motion only when Kit explicitly asks (`hivemind run --transparent --
  scripts/test-tier.sh full --ui --shard --motion`). Never run `MotionAuditTests`, a whole UI
  class, or a multi-shard `OpenCodeUITests` sweep as a routine check.
- Give each new UI test file a `// test-tier: <area>` line near its top, never a list edit
  (`TestPlans/tiers.d/<area>.json` only for a single test filed apart from its file;
  `scripts/test-plans.py --check`).
- Unit tests (`OpenCodeTests`) run under `TestIsolationGuard` and `NetworkBlockURLProtocol`:
  never leave mutated `@Shared` keys, `DockedKeyboard.frameInScreen`, extra windows/first
  responders, or unmocked network calls behind (reproduce order-dependent failures with
  `scripts/test-tier.sh smoke --seed <seed>`).
- A simplify or review pass runs `bun scripts/code-health.ts pass start <area>`, does the work,
  then `pass finish`. Never write a pass record by hand (docs/code-health.md).
- Verify affected states in the lab in light and dark, with keyboard and accessibility;
  keep screenshots uncropped. A simulator pass doesn't prove a phone-only fix.
- A flaky UI test can go in `TestPlans/quarantine.json` (test id, reason, card, added,
  expiry at most 7 days later; TestPlans/README.md#quarantine): its failures then warn in
  the release gates instead of blocking. Unit tests, build, lint and `correct-check` always
  block; an expired entry blocks again.
- Proof: visible UI changes get 1–2 dark stills (lab-compare framing is fine); only motion
  gets a synced video. Mechanical, copy and test-only changes need none.
- When one element replaces another, the new one enters on the same frame the old one starts to
  leave; never sequence an exit before an enter.
- Visible UI and motion changes: use `scripts/proof <scenario or lab link> --feature OC-x [--review R-y] [--before <ref>] [--slow 0.25] [--trim auto]`; for per-frame `CALayer` presentation-tree inspection, anomaly reports, and before/after layer diffs, use `bun scripts/xray.ts` (docs/motion-tooling.md).

## Adding common items (one new file each, so parallel branches don't collide)

- Register, don't append: `scripts/registries.py` generates the lists at build time (gitignored
  `*.generated.swift`); never add an item to a shared list.
- Experiment: a case and its `row` line in `ExperimentalFeature.swift`; case order is
  Settings order (docs/experiments.md).
- What’s New entry: only `OpenCode/Settings/WhatsNew/Entries/<day>-<NN>-<id>.swift`
  (docs/drawer-and-settings.md#whats-new).
- UI test tier: a `// test-tier: <area>` line atop the test file (TestPlans/README.md).
- Tuning section: the Tunables enum's own `sectionTitles` (docs/tuning.md).

## Compute and agents

- Every build and simulator test runs through `~/bin/mac-sim-lease -- <cmd>` (sets
  `SIM_UDID`, `SIM_DD`) or `hivemind run -- <cmd>` without pinning a worker. Never bare
  `xcodebuild`. Other heavy jobs: `hivemind run --kind cargo|browser|render`.
- Never use Kit's MacBook Pro for compute (builds, tests, ffmpeg, recordings). The Pro is
  only for `git push`, phone installs in Kit's session, and the native Mac app.
- Primary simulator: iPhone 17 Pro Max, leased (one of Kit's two); never boot, create, or
  erase others. Afterwards shut down what you booted and stop any lab server you started
  (`session-lab.py`, `live-lab.ts`, `serve-sim`) unless handed to Kit. Check a simulator
  is idle first (`pgrep -fl xcodebuild`); if another session owns it, ask that session.
- Devbox (`ios-devbox`, Ryan's Mac mini): lanes via `scripts/lane` (docs/devbox.md),
  preferred over booting simulators; `scripts/devbox-test.sh` for heavy runs. One slot for
  Kit's agents: never bypass the queue or change anything outside your task folder.
- Disk: `~/bin/mac-ios-clean` (dry run; `--apply`); it skips dirty worktrees and the devbox.
- Give long foreground commands `timeout: 1800000` (or 0) so they aren't backgrounded.
- Subagents only; never create top-level sessions (`opencode run`, the session API).
- Never end a turn while something you started runs: block on it, never `sleep`-poll.
- One owner per file area. Your final message is the full report: HEAD, changes, tests, links.

## Shipping

- Agent PR Flow (Kit's global rules, `~/.dotfiles/docs/opencode-studio-host.md`): gate on
  unit tests, build and lint, not on known-red or quarantined UI legs (say so); one
  different-model review before the first push; wait with `skulk`, never poll GitHub.
- User-facing changes add a What’s New entry as one new file, nothing else, e.g.
  `Entries/2026-10-31-01-mute-sessions.swift` with `nonisolated extension WhatsNewShipped
  { static let muteSessions: WhatsNewEntry = .feature(id: "mute-sessions", day: "2026-10-31", …) }`
  (docs/drawer-and-settings.md#whats-new).
  What's New top entries are user-facing features only; developer tooling entries are
  marked developer and shown only in Developer Mode.
- **How `main` ships:** pushing `main` doesn't build. `.github/workflows/scheduled-release.yml`
  cuts a GitHub Release of `main` at noon and 6 p.m. Central when it has new commits; its
  `v*` tag starts Xcode Cloud, which builds and sends it to TestFlight. Keep `main`
  shippable, and tell Kit which scheduled release his change rides.
- **Never cut a release by hand** (Ryan and Kit, Nov 2026; agents cut eight in one day).
  Every GitHub Release pings external testers. No `gh release create`, release scripts or
  manual workflow runs. Only an urgent fix, and only with Kit's explicit OK for that release.
- Never archive and upload to TestFlight yourself (`asc publish`, `asc release`, `asc
  builds upload`, Organizer): it steals Xcode Cloud's build number and breaks every
  release after it.
- Never bump versions by hand (`scripts/version.sh`); `MARKETING_VERSION` only when Kit
  asks. `asc` runs on the Studio. Detail: docs/releasing.md.

## Team board

- https://opencode-team-board.anomalyco.workers.dev (unlisted, team only), via
  `bun scripts/board.ts <tool> '<json>'` (`tools` lists them). Team board invite code: `ocb-3qah-kkg3-wk96`.
- The token is in the main checkout's gitignored `.board.local.json`. If missing, ask once
  (“Want me to set you up on the team board? What name should I use?”), then
  `bun scripts/board.ts setup --name "<first name>"` and give them the sign-in link.
- Links for your user come only from `bun scripts/board.ts link <path or OC-12>` and are
  never posted anywhere shared. Never paste the token anywhere.
- At task start `join` (with your session ID) and read `brief`. Keep status, plan, parts,
  and blockers true; attach builds, PRs, prototypes; comment on decisions, not chatter.
  Never claim or lock a feature: mark it Blocked or Waiting with a reason.
- Evidence: `bun scripts/board.ts upload <file> --feature OC-12 --role before|after --as
  <agent>` (a before at start, an after at hand-back: 1–2 dark stills for visible UI, a
  synced video only for motion; `--role prototype` per round). No secrets or private data
  in media.

## Enforced rules

| Rule | Enforced by |
| --- | --- |
| No view side effects (`UIPasteboard`, `UIApplication.shared.open`, `@Shared` `$key.withLock`) | `scripts/correct-check.py` (`view-side-effects`) |
| Errors read “Couldn’t <verb> <noun>” (never “Could not”, “Unable to”, or straight `"Couldn't"`) | `scripts/correct-check.py` (`error-copy`) |
| Services are `@Dependency` clients; single-instance backings stay `private`/`fileprivate static let shared` | `fileprivate static let shared` + `scripts/correct-check.py` (`shared-singleton`) |
| Haptics go through `@Dependency(\.haptics)` or `.haptic(_:trigger:condition:)`, never `UIFeedbackGenerator` or `.sensoryFeedback` | `@available(*, unavailable)` in `OpenCode/Core/HapticsClient.swift`, `HapticsAuditTests`, `scripts/correct-check.py` (`haptics`) |
| Every UI test has a tier (`// test-tier:` or `TestPlans/tiers.d/`) | `scripts/test-plans.py --check` |
| Icon and glass controls take hit shapes from `TapTarget.swift`; faded views stop taking touches; UI tests don't tap centres by coordinate | `scripts/correct-check.py` (`tap-target`), `TapTargetAuditTests` |
| Target and ScrawlKit privacy manifests | `PrivacyManifestTests` |
| Pass records live on the `code-health` branch, never in `docs/code-health/passes` | `scripts/correct-check.py` (`code-health`) |
| `SWIFT_ENABLE_OPAQUE_TYPE_ERASURE` on `OpenCode` | `SessionHeaderStyleTests` |

[hig-buttons]: https://developer.apple.com/design/human-interface-guidelines/buttons
[hig-materials]: https://developer.apple.com/design/human-interface-guidelines/materials
[hig-a11y]: https://developer.apple.com/design/human-interface-guidelines/accessibility
