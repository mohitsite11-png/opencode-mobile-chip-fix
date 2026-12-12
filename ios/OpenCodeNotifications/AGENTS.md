# `OpenCodeNotifications`: Notification Service Extension

Spec: [docs/drawer-and-settings.md](../docs/drawer-and-settings.md).

## What lives here

- `NotificationService.swift` (`UNNotificationServiceExtension` rewriting finished-session push notifications).
- `Info.plist` & `OpenCodeNotifications.entitlements`.

## Shared files compiled from `OpenCode/` (`Project.swift`)

`OpenCodeNotifications` links no external packages. It shares `NotificationCrypto.swift`, `NotificationKeyStore.swift` and `NotificationContent.swift` with the app to authenticate and decrypt previews locally. `AppBadgeLedger.swift` counts a verified session for the active server’s `ref`, skipping muted or currently viewed sessions.

## Invariants & traps

- **Server `ref` matching:** `AppBadgeLedger.badge(afterPushFor:ref:)` only updates the badge when the push's `ref` matches the active server's notification `ref`.
- **Keep the extension standalone:** The crypto and keychain files use CryptoKit, Security and LocalAuthentication; never import SwiftUI or ComposableArchitecture into the shared push code.

## Verification

- Unit: `AppIconBadgeTests`.
- UI: `AppIconBadgeUITests`, `SettingsPushLabTests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh area drawer` / `area settings`).
