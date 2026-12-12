# `OpenCode/Session`: Session Container, Header, Page Stack & Background Work

Specs: [docs/transcript.md](../../docs/transcript.md), [docs/drawer-and-settings.md](../../docs/drawer-and-settings.md), [docs/architecture.md](../../docs/architecture.md).

## What lives here

- **Session reducer (`SessionFeature*.swift`):** `SessionFeature.swift` keeps `State`'s stored properties, `Action`, dependencies and `body`; each area's reducer and helpers live in `SessionFeature+<Area>.swift` (`+State` computed state, `+Stream`, `+Send`, `+Delivery`, `+Run`, `+PendingInputs`, `+Requests`, `+History`, `+Refresh`, `+Models`, `+Dictation`, `+Attachments`, `+Browser`, `+Bindings`).
- **Session screen (`SessionView*.swift`):** `SessionView.swift` keeps the stored properties, `init`, `body` and the scaffold; `SessionView+Header`, `+Composer`, `+ComposerControls`, `+Autocomplete`, `+ModelPicker`, `+Attachments` and `+PhotoSheet` hold those areas' members. Standalone views split out of it: `ComposerViews.swift` (composer layout, pills, banners), `ComposerCallControls.swift` (Stop and its tap-only press guard), `DictationViews.swift` (hold-to-dictate and the recording bar), `SessionHeaderBackdrop.swift` (header blur), `SessionTranscriptView.swift`.
- **Header & title chrome:** `SessionHeaderStyle.swift`, `SessionContextRing.swift`, `TitleBreathing.swift`.
- **Subagent navigation stack:** `SessionPageStack.swift` (UIKit container keeping parent and pushed subagent/browser screens mounted so scroll position and tasks survive back navigation).
- **Session sheet & export:** `SessionSheetFeature.swift`, `SessionSheetView.swift`, `SessionExport.swift`.
- **New-session project & folder picking:** `DraftProjects.swift` (`DraftProjectList`, `DraftProjectStack`), `FolderBrowserFeature.swift`.
- **Background work & shells:** `BackgroundWorkPanel.swift` (Liquid Glass capsule-to-panel morph for running subagents, backgrounded scripts and background shells), `ShellOutputFeature.swift`, `ShellOutputView.swift`.
- **Agent & shell activity glyphs (`AgentActivity/`):** `AgentActivityGlyph.swift` (`DotScopeMetalShared`), `AgentActivityShaders.metal`, `AgentActivitySource.swift`, `ActivityGyro.swift`, `ShellGlyph.swift`, `ShellPromptGlyph.swift`.
- **Does not belong here:** Transcript collection view cells and Markdown layout (`Transcript/`), composer text input and attachments (`Composer/`), or drawer/Catch Up chrome (`Drawer/`).

## Canonical primitives (reuse, don't duplicate)

- **Shared Metal device/command queue:** `DotScopeMetalShared` (in `AgentActivityGlyph.swift`) is the single shared Metal setup for `MTKView`-backed glyphs and scopes (`DotScopeView`, `ConnectionScope`). Never create a new `MTLCreateSystemDefaultDevice()` per view.
- **Back-swipe arbitration:** `SessionPageStack` uses `BackSwipeRules` and `BackPanGestureRecognizer` from `Core/BackSwipe.swift` and respects `SessionStackPage.yieldsBackSwipe`.

## Invariants & traps

- **Where new code goes:** add a member to the `SessionView+<Area>.swift` or `SessionFeature+<Area>.swift` file for its area, not to the base file. Stored properties and initializers must stay in the base file (Swift requires them in the type's body). Keep every file under about 1,200 lines; when one outgrows that, split it by area the same way.

- **1 MB device stack limit:** `SessionView.Body` must stay type-erased (`opaqueTypeErasure: true` in `Project.swift`, guarded by `SessionHeaderStyleTests` `sessionAndHomeViewTypeMetadataFitDeviceOneMegabyteStack`). Keep `SessionView` subviews factored into small structs and never take action closures into deeply nested generic view builders where avoidable.
- **No `reduce(into:action:)` calls:** `SessionFeature` is large; factor logic into private helper methods on `SessionFeature` (or child reducers), never direct `reduce(into:action:)` calls.
- **Lazy folder browsing:** `FolderBrowserFeature` issues one `GET /api/fs/list` on the server's default location only when a folder is opened — never prefetch or boot other locations.
- **Haptics:** Stopping a shell plays `.confirm` on the confirmation action; cancelling/stopping a run plays `.cancel`.

## Verification

- Unit: `SessionFeatureTests`, `SessionHeaderStyleTests`, `SessionSheetTests`, `TitleBreathTests`, `BackgroundWorkTests`, `SubagentStackTests`, `ShellGlyphTests`, `NewSessionDraftTests`, `SelectedTranscriptCancellationTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area transcript` and `area composer`.
