# Connection ownership and error-reporting validation

Use a normal macOS Unix user for Simulator/serve-sim/UI tests, not root. The
fixture is synthetic and loopback-only; it never proxies to another server or
executes application writes. No real credentials are required or logged.

## Fixture

```sh
python3 scripts/connection-fixture.py
python3 scripts/connection-fixture.py --self-test
```

The default ports are 4161 (Alpha) and 4162 (Beta). Self-test uses ephemeral ports
if those are busy; it never kills an existing listener. It verifies actual HTTP
envelopes, SSE framing, write rejection, delayed-response order, error injection
and cross-port reset. Health remains fast and successful. Only the root session
list receives configured delay/status. Unsupported API writes return 404.

Configure either port:

```sh
curl -fsS http://127.0.0.1:4161/fixture/config \
  -H 'Content-Type: application/json' \
  -d '{"delays_ms":{"A":5000,"B":8000},"reset_metrics":true}'

curl -fsS http://127.0.0.1:4161/fixture/metrics
```

Metrics contain only method, allowlisted route, server label, scope, start/end
timestamps, configured delay, status and socket outcome. They do not contain
request headers, passwords, bodies or raw queries. A completed socket write
does not establish that the application accepted its snapshot.

Reset after outstanding delayed requests have finished:

```sh
curl -fsS http://127.0.0.1:4161/fixture/config \
  -H 'Content-Type: application/json' -d '{"reset":true}'
```

## Before/after race recording

Baseline: main at `06d6b4e59b865374c76bba41208d5f71863aef5a`.

1. With zero delays, add both fixture addresses through the real manual server
   form, using username `opencode` and an empty password. Open Alpha, then Beta,
   and return to the saved-server picker.
2. Set the delays above. Start a native screen recording and wait for the
   recorder's readiness message.
3. Select Alpha, then select Beta while Alpha's session list remains in flight.
   Health success moves a server to the top: re-find Beta by its port rather
   than assuming fixed row positions.
4. Record through both delayed responses. Check the fixture timeline alongside
   the actual pixels. Selecting Beta must never display Alpha's session data.
5. Repeat against the fixed build with identical fixture settings/device/theme.

The baseline can display **Alpha server session** after Beta was selected, then
replace it with Beta later. The corrected flow keeps Beta's **Loading sessions**
phase visible until Beta's snapshot arrives. This is a correctness and truthful
progress improvement, not a claim that waiting for the correct server is faster
than incorrectly presenting another server's data.

## Screenshot-ready error and copy check

```sh
curl -fsS http://127.0.0.1:4161/fixture/config \
  -H 'Content-Type: application/json' \
  -d '{"delays_ms":{"A":0,"B":0},"statuses":{"A":503,"B":200}}'
```

Select Alpha. Compare the baseline's message-only failure with the new card's
title, phase, safe hostname/port, attempt number and app version/build. Tap
**Copy error report** and inspect the copied text, not only the button feedback.
The generated report includes a copy-time UTC timestamp; it excludes URL
userinfo, path, query, fragment, username, password and scanned QR data.

Also check a long hostname, malformed URL and invalid QR through the regression
tests. Client transport/HTTP messages are already sanitized; this change does
not introduce raw response-body collection or a general provider-log exporter.

## Native tests

```sh
xcodegen generate
xcodebuild test -scheme OpenCode \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' \
  -only-testing:OpenCodeTests/AppFeatureTests \
  -only-testing:OpenCodeTests/ConnectionErrorReportTests
```

Tests hold effects open and deliver results out of order. They cover obsolete
health/Home successes and failures, same-address retries, cancellation/editing/
scanning in both phases, complete credential adoption, visible Home-loading
progress, immutable failure context and diagnostic redaction. The progress
regression was also run against the original implementation and failed after
health succeeded while Home was still pending.
