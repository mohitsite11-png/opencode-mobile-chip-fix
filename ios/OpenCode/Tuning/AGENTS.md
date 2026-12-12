# `OpenCode/Tuning`: Live Tunables, Tuning Panel & Playgrounds

Spec: [docs/tuning.md](../../docs/tuning.md).

## What lives here

- **Tunables & store:** `Tunable.swift`, `TuningStore.swift`, `AnimationTimeScale.swift`.
- **In-app Tuning Panel & remote bridge:** `TuningFeature.swift`, `TuningPanelView.swift`, `TuningOverlay.swift`, `TuningPlacement.swift`, `TuningGestures.swift`, `TuningRemote.swift` (WebSocket sync with `scripts/tune-server.ts`), `MotionXRay.swift` (`#if DEBUG` presentation-layer recorder & anomaly detector).
- **Interactive Playgrounds (`Playgrounds/`):** `PlaygroundFixtureEngine.swift`, `PlaygroundHostView.swift` (`TuningPlaygroundView` routes Motion to its own screen), `PlaygroundScenario.swift`, `MotionPlaygroundView.swift` + `MotionPlaygroundStages.swift` (one live example per motion role, built only from `Core/Motion`).
- **Does not belong here:** Permanent feature state or production settings (`Settings/`).

## Canonical primitives (reuse, don't duplicate)

- **Phone-judged constants are `Tunable`s:** Springs, fades, blurs, opacities, and spacing values that Kit dials in on a phone must be declared as `Tunable`s (`Tunable.swift`), never hardcoded magic numbers.
- **Baking agreed values:** Once Kit settles on tuned values, bake them back into source literals with `bun scripts/tune.ts bake` (`scripts/tune.ts` scans `OpenCode/**/*.swift`).

## Invariants & traps

- **Scrawl quietness inside Playgrounds:** `PlaygroundHostView` names itself for Scrawl (`Diagnostics/ScreenTags.swift`) and suppresses inner `.screenName` / `.screenContext` tags from the real views it hosts.
- **MotionWatch replay:** When `MotionWatch` (`Diagnostics/Traces/MotionWatch.swift`) catches a jump inside a playground, `PlaygroundReplayContext` captures the playground, preset, action, and `timeScale` so "Replay that" can reproduce it deterministically.

## Verification

- Unit: `TuningTests`, `PlaygroundFixtureTests`.
- UI: `PlaygroundsUITests`, `TuningPanelPiPLabTests`, `TuningDrawerSpacingLabTests`, `TuningPanelLabTests`, `TuningMacLabTests` (`~/bin/mac-sim-lease -- scripts/test-tier.sh area settings`).
