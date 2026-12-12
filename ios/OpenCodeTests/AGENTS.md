# `OpenCodeTests`: Unit Test Suite

Spec: [TestPlans/README.md](../TestPlans/README.md).

## What lives here

- Fast, deterministic unit tests (`Testing` `@Test` and `XCTest`) for reducers, wire decoding, scroll math, retry policies, haptics, markdown/math parsing, and voice state machines.
- `WireFixture.swift` (shared JSON/SSE wire payload builders).
- **Keep `OpenCodeTests/` flat:** Several tests resolve the repository root via `URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()`; nesting files in subfolders breaks those path calculations.

## Invariants & traps

- **Exhaustive `TestStore` by default:** Test reducer state transitions and effects exhaustively, including effect cancellation (`await store.skipInFlightEffects()` only when explicitly testing a prefix of a flow). Never add test-only flags to production state; configure behavior through `@Dependency` overrides.
- **Network retries default to `.once` in tests:** Under tests, `NetworkRetry` runs requests once unless a test explicitly sets `NetworkRetry.$policy`.
- **Haptics audit:** `HapticsAuditTests.swift` pins which user actions emit which `Haptic` vocabulary values via `HapticsClient.recording(_:)`. Update it whenever an interaction's haptic changes.
- **Device stack guard:** `SessionHeaderStyleTests.swift` (`sessionAndHomeViewBodiesAreTypeErasedWithinDeviceStackBudget`) guards `SWIFT_ENABLE_OPAQUE_TYPE_ERASURE = YES` and the 64-byte stride cap on `SessionView.Body` and `HomeView.Body`.
- **No visual/layout assertions:** Don't write unit tests for visual appearance or animation feel; verify logic, state, and invariants here.

## Running unit tests

- Before hand-back (`smoke` and `changed` run `OpenCodeTests` by default):
  `~/bin/mac-sim-lease -- scripts/test-tier.sh smoke`
- All unit tests directly:
  `~/bin/mac-sim-lease -- scripts/test-tier.sh unit`
