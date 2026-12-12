# `OpenCodeShare`: Share Extension Target

Spec: [docs/system-integrations.md](../docs/system-integrations.md).

## What lives here

- `ShareViewController.swift` (`UIViewController` entry point hosting `ShareView` and extracting `NSExtensionItem` attachments).
- `ShareView.swift` & `ShareModel.swift` (Share Sheet UI and `@Observable` model).
- `ShareMotion.swift` (the app's motion roles for the sheet, built from `ShareComposition.Roles`, a unit-tested copy of `Motion`'s defaults: the extension can't compile `Motion`, which reads `TuningStore`). Animate through it, never with literal curves.
- `ShareNotifier.swift` (local notification posting when a background send from the sheet fails or completes).
- `Info.plist` & `OpenCodeShare.entitlements`.

## Shared files compiled from `OpenCode/` (`Project.swift`)

`OpenCodeShare` links **no external Swift packages** (no TCA, no `Sharing`). It compiles these shared files from `OpenCode/`:

- `Core/AppGroup.swift` (`group.ai.opencode.mobilecode` container)
- `Core/ServerID.swift` (stable server ID normalization)
- `Server/OpenCodeServer.swift` (server identity, Basic Auth, custom headers, `URLSessionConfiguration`)
- `Composer/AttachmentFileType.swift` (file MIME & UTType classification)
- `System/Share/ShareHandoff.swift` (`ReceivedShare`, `ShareTargets`, the `Shares/` queue)
- `System/Share/SharedImageEncoder.swift` (the shared JPEG downscale and re-encode)
- `System/Share/ComposerFileStaging.swift` (`ComposerStagedFile`, staging and bounded copies)
- `System/Share/SharedItemLoader.swift` (`NSItemProvider` staging: images, files, links, text)
- `System/Share/ShareCredentials.swift` (App Group keychain credentials)
- `System/Share/ShareSender.swift` (`ShareSendRequest`, direct V2 prompt sending from the sheet)
- `System/Share/ShareConversation.swift`, `ShareComposition.swift`, `ShareSuggestion.swift`

## Invariants & traps

- **Never duplicate `OpenCodeServer` auth/header helpers:** `ShareSender` must call `OpenCodeServer`'s `basicAuthValue`, `resolvedCustomHeaders` and `addingConfiguredHeaders` rather than maintaining its own copy. It uses `URLSession.shared` because the extension links no `Dependencies` (and so no `OpenCodeTransport`, which owns the app's session configurations).
- **Haptics exception:** Because `OpenCodeShare` does not link `Dependencies` or `HapticsClient`, `ShareView` is the **only** place in the repository permitted to use SwiftUI `.sensoryFeedback`.
- **Never decode a shared image at full size:** the extension has a ~120 MB memory limit. Go through `SharedImageEncoder` (downsamples from the file, or draws an in-memory `UIImage` once at the sent size); never `jpegData` or `pngData` on an original.
- **Keep pure decision logic in `ShareComposition` / `ShareSender`:** Put testable state transitions in `System/Share/ShareComposition.swift` so `OpenCodeTests/ShareComposerTests.swift` can unit-test them directly in the main test target.

## Verification

- Unit: `ShareComposerTests`, `ShareHandoffTests`.
- UI: `ShareComposerUITests`, `ShareExtensionLabTests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh area settings`).
