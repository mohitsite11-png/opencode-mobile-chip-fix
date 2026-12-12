# `OpenCode/System`: OS Integrations, Live Activities, Share & Push Bridges

Specs: [docs/system-integrations.md](../../docs/system-integrations.md), [docs/drawer-and-settings.md](../../docs/drawer-and-settings.md).

## What lives here

- **App Intents, Siri, Shortcuts, Controls & Spotlight (`Intents/`):** `AppShortcuts.swift`, `ControlIntents.swift`, `QuickActions.swift`, `SessionDirectory.swift`, `SystemAction.swift`, `SystemEntities.swift`, `SystemIntegrationClient.swift`, `SystemIntents.swift`, `SystemPromptSender.swift`.
- **Live Activities (`LiveActivity/`):** `VoiceCallActivity.swift`, `VoiceLiveActivityClient.swift`, `DictationActivity.swift`, `DictationLiveActivityClient.swift`, `SessionActivity.swift`, `SessionLiveActivityClient.swift` (Session Live Activity, Experimental).
- **Share Extension handoff & sender (`Share/`):** `ShareComposition.swift`, `ShareConversation.swift`, `ShareCredentials.swift`, `ShareHandoff.swift` (models and the `Shares/` queue), `SharedImageEncoder.swift`, `ComposerFileStaging.swift`, `SharedItemLoader.swift`, `ShareInbox.swift`, `ShareSender.swift`, `ShareSuggestion.swift`.
- **Push notifications & app badge (`Notifications/`):** `SessionNotifications.swift`, `AppBadgeLedger.swift`, `AppIconBadge.swift`.
- **Does not belong here:** Extension-only UI controllers/views (`OpenCodeShare/`, `OpenCodeWidgets/`, `OpenCodeNotifications/`).

## Cross-target compilation rules (`Project.swift`)

Several files in `OpenCode/System/` are compiled directly into app extensions that **do not link TCA (`ComposableArchitecture`) or `Sharing`**:

- **Compiled into `OpenCodeShare`:** `ShareHandoff.swift`, `SharedImageEncoder.swift`, `ComposerFileStaging.swift`, `SharedItemLoader.swift`, `ShareCredentials.swift`, `ShareSender.swift`, `ShareConversation.swift`, `ShareComposition.swift`, `ShareSuggestion.swift` (alongside `Core/AppGroup.swift`, `Composer/AttachmentFileType.swift`, and `Server/OpenCodeServer.swift`). Keep these `Foundation` / `UIKit` / `Intents` / `ImageIO` / `Security` only.
- **Compiled into `OpenCodeNotifications`:** `AppBadgeLedger.swift`, `NotificationContent.swift`, `NotificationCrypto.swift`, `NotificationKeyStore.swift`. Apple frameworks only; the extension reads the dedicated notification Keychain group, not server credentials.
- **Compiled into `OpenCodeWidgets` (`OPENCODE_WIDGETS`):** `VoiceCallActivity.swift`, `DictationActivity.swift`, `SystemAction.swift`, `ControlIntents.swift`, `SystemEntities.swift`, `SessionDirectory.swift`. Note that `OpenCodeWidgets` has **no App Group entitlement**; widget entity queries read from the shared Keychain access group via `SessionDirectory.forQueries` (`#if OPENCODE_WIDGETS`).

## Canonical primitives (reuse, don't duplicate)

- **Server auth, headers & client IDs in `ShareSender`:** Always reuse `OpenCodeServer`'s `basicAuthValue`, `resolvedCustomHeaders` and `addingConfiguredHeaders` (`Server/OpenCodeServer.swift`), and share `ServerID.newSessionID` / `newMessageID` (`Core/ServerID.swift`) with `PromptOutbox` (`Composer/PromptOutbox.swift`). The extension links no `Dependencies`, so its requests use `URLSession.shared`; the app's session configurations live in `Server/OpenCodeTransport.swift`.
- **App Group suite & container:** Always reference `AppGroup.identifier` and `AppGroup.containerURL` (`Core/AppGroup.swift`) rather than hardcoding `"group.ai.opencode.mobilecode"` in `AppBadgeLedger`.
- **Opaque session identifiers:** `ShareConversation.serverKey(for:)` hashes `persistenceID` with SHA-256 so raw server URLs and credentials never reach Siri, Spotlight, Share Sheet suggestions, or push payloads.

- **Control copy:** `OpenCodeControlInfo` (`ControlIntents.swift`) is each control's name, symbol and description, for the widget's controls and Settings › Controls & Shortcuts; change it there, not in `OpenCodeControls.swift`.

## Verification

- Unit: `SystemIntegrationTests`, `ShareHandoffTests`, `ShareComposerTests`, `AppIconBadgeTests`, `VoiceLiveActivityTests`, `DictationLiveActivityTests`, `SessionLiveActivityTests`.
- UI: `SystemIntegrationTests`, `ShareComposerUITests`, `AppIconBadgeUITests`, `VoiceLiveActivityUITests`.
