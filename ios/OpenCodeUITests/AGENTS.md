# `OpenCodeUITests`: UI, Lab & Gauntlet Test Suite

Specs: [TestPlans/README.md](../TestPlans/README.md), [OpenCodeUITests/README.md](README.md), [scripts/SESSION_LAB.md](../scripts/SESSION_LAB.md), [docs/motion-tooling.md](../docs/motion-tooling.md).

## What lives here

- `FixtureUITestCase.swift` & `GauntletUITestCase.swift` (base classes that talk to `scripts/session-lab.py`, `scripts/gauntlet-fixture.py`, and `scripts/approval-fixture.py`).
- `LabCompare.swift`, `GlassMotion.swift`, & `PerfBaselineSupport.swift` (synced before/after video markers `markSyncPoint()`, glass layer tracing, and perf baseline helpers).
- Area, smoke, gauntlet, perf, motion, and lab recording test classes (kept flat in `OpenCodeUITests/` because `scripts/test-plans.py` scans `OpenCodeUITests/*.swift` and tests use `#filePath` depth-2 repo root resolution).

## Invariants & traps

- **Every UI test must have a tier:** a new file starts with `// test-tier: <area|perf|motion|lab>` (or is listed in `TestPlans/tiers.json`, which wins). After adding, renaming, or removing a `func test...()`, run `python3 scripts/test-plans.py` followed by `python3 scripts/test-plans.py --check`.
- **Never run `MotionAuditTests`, a whole UI class, or the entire UI target as a routine check:**
  - Before hand-back: `~/bin/mac-sim-lease -- scripts/test-tier.sh smoke`, then `area <name>` or `changed` (add `--ui` when opting in to the area UI plan).
  - `full` and `motion` run only when `scripts/test-tier.sh areas` prints them at ship time, nightly, or when Kit asks.
- **Before/after visual proof:** Visible UI changes need 1–2 dark stills (lab-compare framing is fine). Motion changes use `scripts/lab-compare.sh` with `markSyncPoint()` in `LabCompare.swift` so before and after recordings align frame-accurately.

## Verification

- Check test plan assignments without building: `python3 scripts/test-plans.py --check`
- Smoke tier (unit tests by default; `--ui` adds Smoke UI): `~/bin/mac-sim-lease -- scripts/test-tier.sh smoke`
- Changed area tiers: `~/bin/mac-sim-lease -- scripts/test-tier.sh changed`
