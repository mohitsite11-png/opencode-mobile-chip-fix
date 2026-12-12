# Session-family discovery benchmark

This records the **actual native client over HTTP**, plus the historical UI's
tap-to-family-button delay. The server is a synthetic, read-only fixture with
**injected latency**, not a production OpenCode performance measurement. There
is no client replacement, reducer/store injection, live inference, or active run.

## Recorded result — 2026-09-05

Five real-HTTP native-client trials per implementation, 30 child sessions and
200 ms of injected response delay per family/active request:

- Serial baseline median: **6.6443 s**.
- Bounded-concurrent median: **1.2731 s**.
- **80.84% less waiting / 5.22× faster** for this fixture's family lookup.
- Both returned 31 members using exactly 32 requests per trial. Observed child
  concurrency changed from one to six; no requests or members were omitted.

The full trial values, source/fixture blob identities, scope and limitations are
in [`family-discovery-results.json`](family-discovery-results.json). These are
not production-wide or rendering-performance claims.

## Fixture and HTTP checks

Run on the same machine as the iOS Simulator (loopback stays on that machine):

Use a normal macOS Unix user for interactive Simulator and UI-test work, not
root. Headless `serve-sim` does not require desktop login; a root-owned simulator
can deadlock UIKit keyboard/accessibility preference handling.

```sh
python3 scripts/family-fixture.py --port 4165 --children 30 --delay-ms 200
```

It binds only `127.0.0.1`; port `0` selects an unused port and prints its URL.
An occupied port fails normally. Do not kill an existing listener to make room.
No credentials are needed, read, or logged. Stop this foreground process with
Ctrl-C. Run its HTTP self-tests without touching port 4165:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 scripts/test_family_fixture.py -v
curl -fsS 'http://127.0.0.1:4165/api/session?parentID=root&order=desc&limit=100'
curl -fsS -X POST http://127.0.0.1:4165/fixture/reset
curl -fsS http://127.0.0.1:4165/fixture/metrics | python3 -m json.tool
```

### Contract

- Root ID: `root`; title: **Family loading benchmark**; directory:
  `/fixture/family-benchmark`. Children: `child-01` through `child-30`, titled
  **Worker 01** through **Worker 30**, with `parentID: root`.
- `GET /api/info`: fixture version and process ID.
- `GET /api/project`: native project array (not a `data` envelope).
- `GET /api/session?parentID=null` or without `parentID`: fast root-only home
  list. `parentID=root`: ordered children; each child parent query: empty list.
  All session lists use `{ "data": [...] }` and honor `limit`.
- Every non-null `parentID` session query and every `GET /api/session/active`
  receives `--delay-ms` of server-side delay. Active status is `{ "data": {} }`.
  The initial home active-status request gets the same delay in both builds.
- `GET /api/session/{id}` returns `{ "data": session }`.
  `/message` returns a short user/assistant transcript, newest-first by default;
  `/message/{messageID}` returns one message; `/inbox` returns an empty list.
- `/api/model` and `/api/model/default` expose the session's **Fixture model**.
- `/api/permission/request` and `/api/form` return HTTP **200** with
  `{ "data": [] }`, without injected delay, so the benchmark does not measure
  request-error handling. Like current V2, `/api/question/request` is absent (404).
- `/api/event` emits one normal `server.connected` SSE event, then comment
  heartbeats every five seconds. No invented execution or session-change events.
- Unknown resources return 404. Unsupported API writes return 405 with a JSON
  error; nothing pretends to accept prompts, model changes, or other writes.
- `GET /fixture/metrics` returns configuration and request accounting.
  `POST /fixture/reset` clears finite-request metrics, leaving sessions and SSE
  untouched. Reset waits up to one second for outstanding requests, then returns
  409 if still busy; it never splits an in-flight request across generations.

Metrics include `requestedParentIDs` in start order, `activeCalls`,
`requestCount`, `finishedRequests`, `inFlight`, `maxConcurrency`,
`childRequestsInFlight`, and `maxChildConcurrency`. Each entry in `requests`
contains method/path/kind/parent, Unix and monotonic start/finish timestamps,
`durationMs`, response status/outcome, and concurrency at start. Controls are
excluded. Long-lived SSE is tracked separately as `openEventStreams`, not as a
finite request. Finishes are recorded after response bytes are flushed; a
disconnected client is marked accordingly.

## Native client: five trials, no timing threshold

The opt-in `FamilyDiscoveryBenchmarkTests` uses
`OpenCodeClient.liveValue.sessionFamily` unchanged. It fetches the root over HTTP,
resets metrics before each trial, times only the family call with a monotonic
clock, checks members and request counts, and prints `FAMILY_BENCHMARK` JSON lines
for five trials and their median. It skips by default in CI.

Use XcodeGen **2.46.0 or newer**, then build the chosen revision:

```sh
xcodegen generate
DERIVED=/tmp/opencode/family-after # use family-before for the baseline
xcodebuild build-for-testing \
  -project OpenCode.xcodeproj -scheme OpenCode \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' \
  -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO
```

Set these **test-runner `EnvironmentVariables` on the OpenCodeTests target in
the generated `.xctestrun` file**, not merely in the invoking shell:

```json
{
  "FAMILY_BENCHMARK_URL": "http://127.0.0.1:4165",
  "FAMILY_BENCHMARK_CHILDREN": "30"
}
```

In current xctestrun format this is
`TestConfigurations[].TestTargets[].EnvironmentVariables`; preserve other
existing variables. In the older format it is
`OpenCodeTests.EnvironmentVariables`. Then supply that file explicitly:

```sh
RUNFILE=/absolute/path/to/the/edited.xctestrun
xcodebuild test-without-building -xctestrun "$RUNFILE" \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' \
  -only-testing:OpenCodeTests/FamilyDiscoveryBenchmarkTests \
  -parallel-testing-enabled NO \
  -resultBundlePath /tmp/opencode/family-after.xcresult
```

Use a fresh result-bundle path for each run. Run the identical benchmark file
against baseline and candidate, with the same fixture arguments. Keep unrelated
app traffic off the fixture during these trials; use isolated test-host app
state rather than a saved live-server connection. Extra traffic fails the
request-count assertions instead of silently contaminating the result.

Children default to 30. The native benchmark accepts `0...98`; larger families
hit the client's existing traversal cap and are not this benchmark. The server
can serve larger configurations for separate cap investigations. There is **no
latency pass/fail threshold**, no excluded warmup trial, and no performance claim
until native runs are measured. Concurrency regression/red tests remain separate.

## Historical native before/after recording

This recipe targets the earlier UI used for the September 5 measurements. The
current app has no **Session family** toolbar button; child sessions open from
expanded subagent task cards. Use `session/subagent` in the native lab for current
navigation evidence. The HTTP benchmark above remains the family-discovery test.

1. Use the same iPhone 17 Pro Max Simulator and fixture for both builds. Connect
   the app manually to `http://127.0.0.1:4165` with no password.
2. Wait for the home list and initial SSE connection/home refresh to settle.
   Return to home before each trial. Reset fixture metrics; a 409 means wait for
   current requests to complete, not force a reset.
3. Start the native screen recording, tap **Family loading benchmark**, and
   record through the first appearance of the **Session family** toolbar button
   (`person.2`). That button is genuinely absent until the full traversal returns
   and the app learns it has multiple family members. The transcript itself may
   appear much earlier; do not confuse the two endpoints.
4. Open **Session family**, inspect workers, scroll to **Worker 30**, and open a
   worker to verify its real HTTP-backed transcript. Save the metrics after the
   traversal and separately note any later navigation requests.
5. Measure tap-to-button using recording frame timestamps, not repeated slow
   accessibility snapshots. Share the native recordings and measured client
   trials together, clearly labeled **synthetic 200 ms/request latency**.

For a single isolated 30-child family call, expect 31 parent queries plus one
active-status call: **32 HTTP requests in either build**. Idealized math only:

- Serial: `32 × 0.2 s = 6.4 s`.
- Six-way child batches, active status overlapping:
  `0.2 s + ceil(30 / 6) × 0.2 s = 1.2 s`.

This is an expected floor excluding scheduling, transfer, decode, and UI costs,
not measured improvement. Fixed batches also wait for their slowest member;
deep single-child chains do not receive the same benefit. Near the cap, the
concurrent implementation can start up to five speculative child queries.

The error regressions check the propagated error type and message rather than
whole-value equality, so additional diagnostic metadata does not change the
contract being tested.
