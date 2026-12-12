# Test tiers

The app has about 2,100 unit tests (`OpenCodeTests`, about 3 minutes in all)
and 516 UI tests (`OpenCodeUITests`, 15–60 s each, about 4 hours run one after
another). Most changes need a few minutes of them, not hours. The tiers say
which.

| Tier | When | What | Wall time |
| --- | --- | --- | --- |
| **Smoke** | Every change, before handing back | Unit tests (`OpenCodeTests`) by default; add `--ui` (or `OPENCODE_ALLOW_UI_TESTS=1`) for the 13-test UI smoke plan (8 + the 5 tap-audit tests) | ≈ 3 min (unit only); +10 min with `--ui` |
| **Area** | Before handing back a change in that area | Unit tests (`OpenCodeTests`) by default; add `--ui` for that area's `OpenCodeUITests` plan | ≈ 3 min (unit only); 4½–22 min with `--ui` |
| **Changed** | Branch diff check | Unit tests (`OpenCodeTests`) by default; add `--ui` for `Smoke` + touched area UI plans | ≈ 3 min (unit only) |
| **Full** | Only when explicitly requested (`--ui`) | Unit + every UI test but motion and the lab group (387) | ≈ 60 min with `--ui --shard`, ≈ 3½ h on one simulator |
| **Motion** | Only when asked: at ship time for motion changes, nightly, or Kit | `MotionAuditTests` (61 tests) via `scripts/motion-audit.sh` | ≈ 15 min sharded, ≈ 50 min on one simulator |

**Tap audit.** `TapTargetAuditTests` (5 tests) is in the composer and drawer areas (so
nightly Full), not Smoke. The release gates run it alone, before a release, only when the
batch touches composer, drawer or core: `hivemind run --transparent --worker mini --
scripts/tap-audit.sh`. It takes about 8–10 minutes on one simulator.

Areas (`TestPlans/tiers.d/`): **transcript** (129 tests), **composer** (100),
**drawer** (62, Drawer and Catch Up), **voice** (25), **media** (20), **settings**
(41, Settings and System). Full adds 9 measurements (`perf`). The **lab** group
(69) is left out of Full: lab-compare recordings, demos and tours, and tests that
need a server the runner doesn't start; most skip themselves anyway.

## Running

```sh
mac-sim-lease -- scripts/test-tier.sh smoke                 # unit tests (OpenCodeTests) only by default
mac-sim-lease -- scripts/test-tier.sh smoke --random-order  # shuffle unit test order and print the seed
mac-sim-lease -- scripts/test-tier.sh smoke --seed 42       # replay a seeded random-order unit run
mac-sim-lease -- scripts/test-tier.sh area composer         # unit tests (OpenCodeTests) only by default
mac-sim-lease -- scripts/test-tier.sh changed               # unit tests (OpenCodeTests) only by default
mac-sim-lease -- scripts/test-tier.sh area composer --ui    # opt in to Composer OpenCodeUITests (1 simulator)
hivemind run --transparent -- scripts/test-tier.sh full --ui --shard --motion
hivemind run --transparent -- scripts/test-tier.sh motion --only 'testReturnTo*'
hivemind run --transparent -- scripts/test-tier.sh unit --seed 42  # replay a nightly's unit run
hivemind run --transparent -- scripts/test-tier.sh tests SessionLabTests/testX --repeat 5  # named UI tests with fixtures
scripts/test-tier.sh list composer                          # what a tier's UI plan lists
scripts/test-tier.sh areas                                  # which areas a diff touches
```

## Unit test isolation and network guard

UI fixture launches pin the system English QWERTY keyboard with the
`AppleKeyboards` launch argument, alongside their locale. Shared simulators can
retain a third-party keyboard from another app's tests; that editor can take
focus without exposing the system `Keyboard` element these tests exercise.
The launch override leaves the simulator's global keyboard preferences intact.

For diagnosis on a branch with known correctness-preflight failures, add
`--keep-going`. The preflight still runs and its failure still makes the final
exit nonzero, but the requested tests run too and retain their result bundles.
Without the flag, preflight failures stop the run before building.

`OpenCodeTests/TestIsolationGuard.swift` wraps every Swift Testing `@Test` and
`XCTestCase` in `OpenCodeTests`:

- **State leak guard:** Snapshots process-global state before and after each test
  (`DockedKeyboard.frameInScreen`, `UIView.areAnimationsEnabled`, `AnimationTimeScale.shared.scale`,
  extra `UIWindow`s and first responders, `TuningStore.shared` overrides, and
  `@Shared` keys), resets any dirty state so later tests start clean, and fails the
  leaking test with the probe name and leaked value.
- **Unmocked network block:** `NetworkBlockURLProtocol` rejects real HTTP/HTTPS/WS/WSS
  requests in unit tests and fails the test with the HTTP method and host (no path, query,
  or credentials). Local `URLProtocol` fixtures register their host with
  `TestNetworkBlock.registerMockHost(_:)` / `unregisterMockHost(_:)`, and opt-in
  live contract or benchmark tests use `TestNetworkBlock.withRealNetworkAllowed(_:)` /
  `withRealNetworkAllowedSync(_:)`.
- **Random order:** Pass `--random-order` (or `--seed <seed>` / `OPENCODE_TEST_SEED=<seed>`)
  to `scripts/test-tier.sh` to deterministically permute `OpenCodeTests` execution order
  and print the seed for reproduction.
- **Kill switch:** Set `OPENCODE_DISABLE_TEST_ISOLATION_GUARD=1` (or
  `TEST_RUNNER_OPENCODE_DISABLE_TEST_ISOLATION_GUARD=1` under `xcodebuild`) to disable
  the leak guard and network block for A/B overhead benchmarking.

By default, `smoke`, `area`, and `changed` run `OpenCodeTests` (`-skip-testing:OpenCodeUITests`)
and skip `OpenCodeUITests`. Pass `--ui` (or `OPENCODE_ALLOW_UI_TESTS=1`) to run UI test plans,
and `--shard` (or `OPENCODE_ALLOW_UI_SHARDS=1`) to allow multi-simulator UI sharding on remote
workers (`MAC_REMOTE_SHARD_UITESTS` defaults to `0`). Approval tests share one fixture, so they
always run together on one simulator.

In Xcode, pick the plan in the scheme's test plan menu: `OpenCode` has **Unit**;
`OpenCodeApprovals` has **All** (the default, every UI test, so any
`-only-testing` keeps working), **Smoke**, the six areas, **Full** and **Motion**.

## Performance

`scripts/perf-run.sh` is separate from the tiers: an optimized build,
`PerformanceLabTests` and `PerformanceBaselineTests` (and with `--smooth`,
`PerformanceSmoothnessTests`; all in the lab group),
one JSON of medians and p90s, a history and a regression table. See
[docs/performance.md](../docs/performance.md).

## Quarantine

`TestPlans/quarantine.json` lists flaky UI tests whose failures warn instead of
blocking the release gates (smoke UI, tap audit, inset audit). Each entry has the
test id (`OpenCodeUITests/<Class>/<test>`), a reason, the card tracking the fix,
the day it was added and an expiry at most 7 days later. Unit tests, the build,
lint and `correct-check` always block, and so does any failure that isn't a
quarantined test. An expired entry blocks again: fix the test or renew the entry
with a new date and reason. `scripts/quarantine.py --check` (also run by
`correct-check` and `test-plans.py --check`) validates the file;
`scripts/quarantine.py list` shows what's quarantined.

To prove a timing-sensitive unit test deterministic (or catch it flaking), run it
many times while every core spins:
`~/bin/mac-sim-lease -- scripts/stress-test.sh 20 'Suite/test()'` (`all` runs the
whole unit suite so neighbours vary; `MAC_SIM_RUNTIME=26.5` for the iOS 26.5
simulator, which the train's workers don't always use).

## Changing the tiers

`TestPlans/tiers.json` holds the shape: areas in order with their titles, the
smoke list, and what each group is for. Each area's `paths` and `tests` live in
its own fragment, `TestPlans/tiers.d/<area>.json` (and `core.json`, `perf.json`,
`motion.json`, `lab.json`), merged on read: objects key by key, lists
concatenated. So two branches filing tests in different areas never edit the
same file.

A new UI test file needs neither: give it a `// test-tier: <area|perf|motion|lab>`
line near its top (classes named `*CompareTests`, `*TourTests`, `*DemoTests` or
`*StillsTests` are `lab` without one). It files every test in the file that the
tiers don't list. Edit a fragment only to file a single test elsewhere than its
file's tier, or to change an area's paths. Then:

```sh
scripts/test-plans.py           # regenerate the .xctestplan files
scripts/test-plans.py --check   # fails on a stale plan or a UI test with no tier
```

Each area's `paths` lists the code it covers, as globs. `scripts/test-plans.py
--changed [BASE]` maps a diff to areas (plus `motion` when motion code changed
and `full` when shared plumbing in `core` changed). A test-impact selector can
read the same files.
