# `OpenCode/App`: App Entry & Root Scene

Spec: [docs/architecture.md](../../docs/architecture.md).

## What lives here

- `OpenCodeApp.swift` (`@main` app entry point, `UIApplicationDelegate` hooks, quick actions, push token registration, launch environment flags).
- `AppFeature.swift` (top-level TCA reducer routing between `OnboardingPlaygroundFeature` and `HomeFeature`, URL/intent handoffs, and scene lifecycle).
- `AppFeature+Migrations.swift` (preferences from earlier builds, moved once at launch: voice engine, Model Picker, and the old OpenCode Console sign-in's removal).
- `AppView.swift` (root window hierarchy, tuning overlay attachment, and top-level transition between onboarding and home).
- `LaunchBloom.swift` (the blank cold-launch cover matching iOS's launch screen, cut to content when ready; the name remains for existing cancellation/replay callers).
- **Does not belong here:** Feature state or server logic (belongs in `Drawer/`, `Session/`, `Settings/`, or `Server/`), or reusable primitives (`Core/`).

## Canonical primitives (reuse, don't duplicate)

- Launch arguments and lab overrides (`-lab-*`, `OPENCODE_LAB_*`) are parsed once at launch and injected via dependencies or `@Shared` keys, never re-parsed across views.
- Deep links (`opencode://`, `opencode-ios://`, universal links) and `SystemAction` handoffs route through `AppFeature` → `HomeFeature`, using `ShareConversation` (`System/Share/`) and `NotificationDestination` (`System/Notifications/`).

## Invariants & traps

- `AppView` is the default `HOTRELOAD_SOURCE` (`scripts/hotreload-local.sh`). Keep its body thin so type-checking stays well under the 500 ms warning budget.
- Cold-start signposts (`PerfTimeline` in `Diagnostics/`) begin at process start; never add synchronous disk or keychain reads on the main actor before the first frame that aren't needed to render the initial screen.
- Changes to `AppFeature.swift`, `AppView.swift`, or `OpenCodeApp.swift` select the `full` tier in `TestPlans/tiers.json`.

## Verification

- Unit: `AppFeatureTests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh unit`).
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh smoke`.
