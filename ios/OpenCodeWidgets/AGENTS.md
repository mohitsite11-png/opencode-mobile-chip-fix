# `OpenCodeWidgets`: Control Center & Live Activities Extension

Specs: [docs/system-integrations.md](../docs/system-integrations.md), [docs/voice.md](../docs/voice.md).

## What lives here

- `OpenCodeWidgetsBundle.swift` (`@main` `WidgetBundle` registering Live Activities and Control Center controls).
- `OpenCodeControls.swift` (Control Center controls for starting a voice call, dictating, or opening a session).
- `VoiceCallLiveActivity.swift` (Dynamic Island & Lock Screen presentation for active voice calls).
- `DictationLiveActivity.swift` (Dynamic Island & Lock Screen presentation for active dictation).
- `SessionRunLiveActivity.swift` (Dynamic Island & Lock Screen presentation for a run a send started; Experimental).
- `Assets.xcassets/`, `Info.plist`, & `OpenCodeWidgets.entitlements`.

## Shared files compiled from `OpenCode/` (`Project.swift`)

`OpenCodeWidgets` compiles with `-DOPENCODE_WIDGETS` (`SWIFT_ACTIVE_COMPILATION_CONDITIONS`) and shares:

- `System/LiveActivity/VoiceCallActivity.swift`, `DictationActivity.swift` & `SessionActivity.swift`
- `System/Intents/SystemAction.swift`, `ControlIntents.swift`, `SystemEntities.swift`, `SessionDirectory.swift`

## Invariants & traps

- **No App Group in `OpenCodeWidgets`:** The widget extension does not carry the App Group entitlement. Control Center entity queries (`SessionDirectory.forQueries`) read the session directory from the shared Keychain access group (`$(AppIdentifierPrefix)ai.opencode.mobilecode.shared`), gated under `#if OPENCODE_WIDGETS`.
- **No TCA imports in shared widget files:** Files compiled into `OpenCodeWidgets` must not import `ComposableArchitecture` or `Sharing`.

## Verification

- Unit: `VoiceLiveActivityTests`, `DictationLiveActivityTests`, `SessionLiveActivityTests`, `SystemIntegrationTests`.
- UI: `VoiceLiveActivityUITests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh area voice`). They skip where ActivityKit reads Live Activities as off (simslim's `widgets` category off). Live Activity buttons also need `com.apple.linkd` (simslim's `other` category): without it chronod finds no metadata for their intents (“There is no metadata for ToggleVoiceMuteIntent”) and a tap never reaches the app. A tapped island stays expanded until the intent finishes (seconds in the simulator), so tests wait for it to settle before expanding it again.
