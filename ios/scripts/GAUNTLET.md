# Responsiveness gauntlet

The real iOS app against a loopback fixture that *moves on a clock* and can delay
every REST response and SSE frame. Where the session lab freezes rendering
checkpoints, the gauntlet exercises freshness: runs start and finish, sessions ask
for input, prompts get replies, and the session drawer must keep up over a slow link.

Everything is synthetic. No credentials, forwarding, or real execution.

## Start

```sh
python3 scripts/gauntlet-fixture.py serve          # http://127.0.0.1:4120
python3 scripts/gauntlet-fixture.py self-test      # HTTP/SSE contract, ~3s
```

Nine root sessions across two projects. The ninth is an additive feature-tour
conversation with rich rendering fixtures. Control it from another shell:

```sh
python3 scripts/gauntlet-fixture.py act latency --profile cellular    # rtt 180 ms, 3 Mbps
python3 scripts/gauntlet-fixture.py act latency --rtt 200 --jitter 0  # exact
python3 scripts/gauntlet-fixture.py act compression                    # identity bodies
python3 scripts/gauntlet-fixture.py act compression --enabled         # gzip (the default)
python3 scripts/gauntlet-fixture.py act start ses_gauntlet_03         # execution.started
python3 scripts/gauntlet-fixture.py act ask ses_gauntlet_05           # permission.asked
python3 scripts/gauntlet-fixture.py act resolve ses_gauntlet_05
python3 scripts/gauntlet-fixture.py act end ses_gauntlet_03           # appends a reply, execution.succeeded
python3 scripts/gauntlet-fixture.py act create                        # session.created
python3 scripts/gauntlet-fixture.py act reply-delay --ms 1200         # prompt → reply latency
python3 scripts/gauntlet-fixture.py act outage --enabled              # streams end, /api/* answers 503
python3 scripts/gauntlet-fixture.py act outage                        # and back
python3 scripts/gauntlet-fixture.py act drop --ms 3000                # a network fault: connections lost for 3 s
python3 scripts/gauntlet-fixture.py act drop --ms 3000 --status 503   # …or every request answers 503
python3 scripts/gauntlet-fixture.py act drop --ms 2000 --keep-streams # requests fail; the event stream holds
python3 scripts/gauntlet-fixture.py act reset
```

`act stream ses_gauntlet_long --pace-ms 30` streams a long reply into a session
the way a V2 server does, built from the long session's own parts: a step with
reasoning, a read and a grep, a step with a short answer and a shell call, then
a step with its three longest Markdown answers (code blocks included), two words
a delta on the wall clock (about 15 s). The REST messages follow along, and it
ends with a `fixture_stream_end` mark (docs/performance.md, "Smoothness").

`act rewrite ses_gauntlet_long --from-end 2 --from-end 28 --append 2` changes
history behind the app's back: each answer that many messages from the end
grows a paragraph, and two short answers land after the last, with no events,
so only a fresh snapshot (a reconnect's, say) shows them. It answers 400 when a
message there isn't an answer with text.

`act flap --enabled --drop-ms 3000 --every-ms 10000` repeats a `drop` on that
cadence until `act flap` (or a reset) stops it. `ses_gauntlet_long` is a real
597-message V2 session with lots of tool calls (`perf/fixtures/long-session.json`,
docs/performance.md), listed last; `GET /lab/marks?name=perf_*` returns marks
by name (a trailing `*` matches a prefix) without the rest of `/lab/state`.

Link profiles: `loopback` (0), `tailscale` (60 ±20 ms), `wifi-tailnet` (40 ms,
20 Mbps), `cellular` (180 ms, 3 Mbps). Half the RTT is applied before the
fixture reads state and half after, and each pushed SSE frame travels one way.
`--list-extra <ms>` delays only the session-list response so
`/api/session/active` and the list land apart, which is how a run that starts
mid-snapshot gets erased by a naive client.

A profile's `bandwidthKbps` shapes JSON response bodies, not SSE frames or
`/lab/*`. The fixture writes whatever a 20 ms token bucket has accrued, so a
24 KB page at 3 Mbps takes its 64 ms of wire time; sleeping once per kilobyte
cost about 13 ms a wake-up on macOS, which sent the same page in a third of a
second. A reader that is slow to drain the socket catches up on the next write
instead of extending the transfer.

Responses gzip when the client sends `Accept-Encoding: gzip`, which URLSession
always does, as the real V2 server does behind Tailscale Serve: a 40-message
page from the long session is 16.5 KB on the wire instead of 148.5 KB. Run
`python3 scripts/gauntlet-fixture.py --no-gzip serve`, or `act compression` with
no `--enabled`, to reproduce identity numbers; `act compression --enabled`
turns it back on. `reset` leaves compression as it is, so a scenario that turns
it off keeps it off.

`drop` is a network fault for `ms`: every API request loses its connection with
no response (or answers `status`), and open event streams are cut, as when the
radio fades on cellular; `"streams": false` (`--keep-streams`) leaves the event
stream up, as when a pooled request connection goes stale while the stream's
holds. `/lab/*` is never dropped. `NetworkResilienceTests` opens a session during
each.

Prompts (`POST /api/session/{id}/prompt`) require the client-minted `msg_` id, are
idempotent on it, start a run, and reply after `reply-delay`. `wait` blocks until
the run ends. Sessions can be created with `POST /api/session` and permanently
removed with `DELETE /api/session/{id}`; the fixture updates `/api/session`
immediately so the drawer's confirmed swipe-to-delete is exercised end to end.

Background work: `shell-start` (a user `!` shell; `"bytes"` seeds earlier
output) and `shell-tool-start` (a running foreground shell tool the session waits
on; `"elapsedMs"` backdates its `time.ran`) create shells that write a log line
every 250 ms. `GET /api/shell/{id}` and `/output` page the capture by byte cursor
like the real server, `shell-end` exits them (`"exit"` sets the code) while
keeping them readable, and `DELETE /api/shell/{id}` removes them. `POST
/api/session/{id}/background` completes running shell tools with the server's
“moved to the background” result, then streams a closing reply.

## Measure

DEBUG builds launched with `OPENCODE_LAB_MARKS_URL=http://127.0.0.1:4120/lab/mark`
post timing marks (`OpenCode/Diagnostics/LabMarks.swift`): `app_launch`,
`home_snapshot_request`, `home_snapshot_response`, `draft_first_frame`,
`session_tap`, `transcript_request`, `transcript_response`,
`transcript_decode_start`, `transcript_decode_end`, `session_data`,
`session_first_frame`, `session_layout_done`, `send_tap`, `prompt_admitted`,
and `indicator:<running|attention|idle>` whenever a drawer row's
status changes. The fixture stamps its own actions. `report` pairs them:

```sh
python3 scripts/gauntlet-fixture.py report
```

```json
{ "summary": { "start": { "n": 3, "p50": 212, "p95": 260, "missing": 0 },
               "open":  { "n": 6, "p50": 180, ... } } }
```

`start`/`ask`/`end`/`resolve` measure fixture action → matching drawer indicator.
`open` is row tap → first transcript frame; `send` is send tap → prompt admitted.
`cold_session` is process construction → remembered-session content;
`cold_draft` is process construction → the draft setup card. `/lab/state`
also retains timestamped REST/SSE request spans in `reads`, including status,
duration, query, and response byte count on the wire (gzipped when the client
negotiated it), across fixture resets. Every key carries the RTT in effect
(`open@rtt180`). `missing` counts actions the app never reflected — a
correctness failure, not a slow one.

XCUITest gestures block the runner until the finger lifts, so a test cannot
screenshot mid-drag itself. `POST /lab/screenshot` with
`{"udid", "name", "delayMs"}` schedules `xcrun simctl io <udid> screenshot` on
the host; `GET /lab/screenshot?name=` returns `{ready, png}` (base64) once taken.
The test reads its own `SIMULATOR_UDID`.

## Run the suite

```sh
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCodeApprovals \
  -destination 'platform=iOS Simulator,id=<UDID>' -derivedDataPath .lab-build \
  -parallel-testing-enabled NO -only-testing:OpenCodeUITests/GauntletTests \
  -resultBundlePath .lab-output/gauntlet.xcresult CODE_SIGNING_ALLOWED=NO
python3 scripts/gauntlet-fixture.py report
```

`GauntletTests` resets the fixture per test, walks the link profiles, verifies
that a row's trailing delete swipe does not close the drawer while a background
drag still does, and attaches screenshots. Xcode strips the `TEST_RUNNER_` prefix from test-runner environment
variables, so `TEST_RUNNER_GAUNTLET_PORT` and `_SHOWCASE` are read in Swift as
`GAUNTLET_PORT` and `GAUNTLET_SHOWCASE`.

`testMeasureHeavySessionOpen` ignores `GAUNTLET_PORT` and always targets a
second fixture instance on port **4122** (hard-coded in `GauntletTests.serverURL`),
keeping its heavy-session evidence (`ses_gauntlet_heavy`, served from
`perf/fixtures/heavy-session-messages.json`) out of the main fixture's report.
Start it before that test and read its report separately:

```sh
python3 scripts/gauntlet-fixture.py --port 4122 serve
python3 scripts/gauntlet-fixture.py --port 4122 report
```

XCUITest polls at 100ms, so its bounds are coarse (≤2s LAN, ≤3s cellular). Treat
the suite as the correctness gate and `report` as the number. Record kept/reverted
experiments in `perf/responsiveness.md`.
