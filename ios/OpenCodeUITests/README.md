# Native approval-flow evidence

The UI suites launch the actual app against a loopback fixture. Every suite
passes `OPENCODE_LAB_SERVER_URL` in the launch environment; DEBUG builds read it
in `AppFeature.State.init` and pre-seed the saved server (plus, for the gauntlet
and tour, a cached home snapshot and remembered session), so each launch
restores an already-connected app. From there the tests use native taps, text
input, scrolling, sheet dismissal, and confirmation dialogs. No store injection,
keychain edits, alternate app screens, or generated UI are involved.

The shared launch, drawer, and fixture helpers live in `FixtureUITestCase.swift`;
the gauntlet and feature tour share `GauntletUITestCase.swift`.
Manual server entry (**Enter a Server Manually** / **Change Server**) is not
exercised by any UI test; reducer tests cover its connection logic.

## Fixture

On the Mac hosting the simulator:

```sh
python3 scripts/approval-fixture.py --self-test
python3 scripts/approval-fixture.py --port 4105
```

The Python standard library is sufficient. The fixture binds **127.0.0.1 only**,
does not execute the displayed commands, never proxies to a real server, and
does not log credentials. It serves real REST envelopes and a long-lived SSE
stream with invalidation events and heartbeats.

```sh
curl -sS -X POST http://127.0.0.1:4105/fixture/reset \
  -H 'Content-Type: application/json' -d '{"mode":"normal"}'
curl -sS http://127.0.0.1:4105/fixture/state
```

`reset` replaces server state and clears recorded replies/read counts. It emits
a server invalidation event by default. Set `"emitEvent": false` to suppress that
event (the app's normal REST polling still runs). `state` returns every accepted
and rejected approval mutation (as `posts`), including exact `method`, `path`,
`sessionID`, `requestID`, `kind`, `action`, `message`, `payload`, HTTP `status`, and
`accepted`, plus pending IDs and per-route read counts. It does not include
request headers.

Modes:

- `normal`: root **Approval playground**, child **UI checks** / agent **QA**;
  a two-page question **form** and a child-owned shell permission.
- `question`: the modern two-page question form alone.
- `permission`: shell permission, long command, 12 file paths, tool context and
  optional-save patterns. All content is synthetic.
- `permission-no-save`: same permission without `save`; Always allow must be absent.
- `permission-empty`: no resources, save patterns, source, or metadata.
- `submit-failure`: question form; first valid reply fails with 503, second
  succeeds with 204. The first failure does not remove the form.
- `expired`: no pending requests. Reset to this while editing to simulate another
  client resolving the request. SSE plus normal polling removes it from the app.
- `initial-fetch-failure`: pending endpoints fail with 503 until reset. The home
  session and transcript still load. Reset with `emitEvent: false` then tap Retry.
- `empty-options`: one free-response field, no predefined options.
- `many-options`: one multiselect field with 24 verbose options.
- `empty-question`: deliberately invalid empty `fields`, for the escape/skip
  behavior only. **Core normally guarantees at least one field.**
- `malformed-form`: intentionally wrong form-list envelope, for decoder-failure
  investigation. This is not the primary baseline.
- `dinner`, `dinner-multi`, `dinner-text`, `dinner-three`: the root session
  asks (single choice, multiple choice, free text, three questions); a reply
  settles its question tool with `metadata.answers`, and a dismissal fails it,
  so the transcript's settled row shows.
- `lab-shell`, `lab-edit`: the root session asks to run `rm -rf .lab-output` or
  to edit a file (with `metadata.files[0].patch`); the reply settles the tool,
  a denial with a reason as `permission.rejected`.

Replies may carry a `message` (permission reply body, form cancel `?message=`);
`posts` records it.

## Contract assumptions

The modern shape is verified against `origin/v2` at
`41cb354c3eac138959b1a6c4690385b7c3a6d666` in:

- `packages/core/src/tool/plugin/question.ts` (`toField`)
- `packages/schema/src/form.ts`
- `packages/protocol/src/groups/form.ts`

Every mode serves only current V2 routes: `/api/info`, `/api/form`, and
session `/inbox`; older routes such as `/api/question/request` return **404**.
Questions are returned by `/api/form`:

```json
{
  "id": "frm_approval_choices",
  "sessionID": "ses_approval_child",
  "title": "Questions",
  "metadata": {"kind": "question", "tool": {"messageID": "msg_approval_question", "id": "call_approval_question"}},
  "fields": [
    {"key": "q0", "type": "string", "title": "Interface", "description": "How should we handle approval requests?", "custom": true,
      "options": [{"value": "Use native controls", "label": "Use native controls", "description": "A focused sheet with clear choices and safe actions."}]},
    {"key": "q1", "type": "string", "title": "Verification", "description": "What should we verify?", "custom": true, "options": []}
  ]
}
```

Core's question-to-form adapter sets `custom: true` and does not set `required`.
Do not add fixture-only required validation to manufacture passing UI behavior.
The exact modern reply uses **singular `answer`**, not `answers`:

```text
POST /api/session/ses_approval_child/form/frm_approval_choices/reply
{"answer":{"q0":"Use native controls","q1":"Keyboard and scrolling"}}

DELETE /api/session/ses_approval_child/form/frm_approval_choices
(no body; recorded with action "cancel". Current V2 has no POST …/cancel route.)

POST /api/session/ses_approval_child/permission/per_approval_shell/reply
{"decision":"once"}  // or "reject" / "always"
```

Success is an empty 204 response. A wrong owner, wrong request ID, expired
request, duplicate reply, invalid payload, or unsaveable `always` does not succeed.
Parent-query family traversal, session lookup, active
sessions, models, pending input, transcript, and permission tool-context routes
match `OpenCodeClient.swift`. Unimplemented routes return 404, never fake success.

## Run the UI tests

`OpenCodeUITests` is a UI-testing target (`Project.swift`) in the opt-in
`OpenCodeApprovals` scheme. Materialize `OpenCode.xcodeproj` with `keel ensure`
(`scripts/ensure-project.sh`) after project changes.
The default `OpenCode` unit-test scheme does not require a fixture server.

Use a dedicated **iPhone 17 Pro Max** simulator. Each launch replaces the saved
server with the fixture's, so do not run on someone's active simulator.

Run the Simulator and UI-test runner under a normal macOS user, not root. A
root-owned simulator can deadlock keyboard rendering in accessibility preference
lookups. Headless `serve-sim` interaction does not require a logged-in desktop.

```sh
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCodeApprovals \
  -destination 'platform=iOS Simulator,id=<SIMULATOR_UDID>' \
  -parallel-testing-enabled NO \
  -only-testing:OpenCodeUITests/ApprovalFlowTests \
  -resultBundlePath .lab-output/approval-after.xcresult
```

Default URL is `http://127.0.0.1:4105`. To change it, set
`APPROVAL_FIXTURE_URL` in the **UI test runner's environment** (scheme test
environment or the test target's `EnvironmentVariables` in an `.xctestrun`
file). The test uses that URL for fixture control and passes it to the app as
`OPENCODE_LAB_SERVER_URL`. Shell environment inheritance by `xcodebuild` alone
is not guaranteed.

Tests intentionally run serially because each resets one fixture. Every evidence
image is an `XCTAttachment` with `.keepAlways` and a descriptive name. Extract
attachments from the `.xcresult`; record native simulator videos separately.
The tests do not create or share image/video files outside XCTest.

For narrow-layout validation, repeat the same suite on a smaller iPhone
simulator. Keep before/after appearance, text size, locale, keyboard, and device
identical when comparing images. Screenshots prove states; recorded POSTs prove
owner/request/payload correctness. Neither substitutes for the other.

## Live server read contract (unit test)

For connection/API drift, `OpenCodeTests/OpenCodeClientDecodingTests/liveServerReadContract()`
is an opt-in, read-only integration check. It runs only when `OPENCODE_LIVE_SERVER`
is set, and then requires all of these in the unit test runner environment
(`TEST_RUNNER_`-prefixed through `xcodebuild`, or the generated `.xctestrun`
`OpenCodeTests.EnvironmentVariables`):

- `OPENCODE_LIVE_SERVER`: the server URL.
- `OPENCODE_LIVE_PASSWORD`: its password, sent as HTTP Basic auth for user
  `opencode`. Use an empty value for a server without a password.
- `OPENCODE_LIVE_SESSION_ID`: an existing session to read.
- `OPENCODE_LIVE_DIRECTORY`: that session's directory; the test checks it.

It exercises the actual Swift client for server info, that session, its
family's pending requests, and its queued input. The pending-request read is
location-scoped, so the server boots that directory's services if they are not
already running. It reads without sending or answering anything. This test
complements fixture-based native journeys; it does not prove physical-phone
connectivity.

## Drawer demo with OpenCode Drive

Not to be confused with `DrawerDemoTests/testDrawerWalkthrough()`, the paced drawer
walkthrough against `scripts/gauntlet-fixture.py` that `scripts/lab-compare.sh` records.

`HomeInboxDemoTests/testPinnedRecentJourney()` (in `DriveDemoTests.swift`) exercises the actual session drawer
against OpenCode Drive on loopback port 4116. It verifies Pin, the attention dot,
answering the real pending form, return to Pinned, and Unpin. Each session appears
once, and pin status survives the request.
The test skips unless `OPENCODE_HOME_DEMO=1` is set in the test-runner
environment. It does not use the approval fixture or mutate a production server.

Use [the Drive demo recipe](../tools/session-review/README.md#drawer-demo-with-opencode-drive)
to launch the isolated server and record the native journey. Unit tests separately
cover server-scoped persistence, search, pin order, deleted sessions, and
the distinction between pending input versus running/unread status.

## Share extension lab

`ShareExtensionLabTests` drives the real share sheet: it opens the app against
the session lab (which publishes share targets when the app leaves the
foreground), shares the newest Photos screenshot into OpenCode with a message,
then returns to the app and checks the session composer. It is skipped unless
`SHARE_LAB_SERVER_URL` is set. The App Group entitlement must be present, so
sign ad hoc rather than passing `CODE_SIGNING_ALLOWED=NO`:

```sh
python3 scripts/session-lab.py --port 4190 serve &
xcrun simctl io <UDID> screenshot /tmp/source.png && xcrun simctl addmedia <UDID> /tmp/source.png
xcrun simctl ui <UDID> appearance light   # or dark
TEST_RUNNER_SHARE_LAB_SERVER_URL=http://127.0.0.1:4190 TEST_RUNNER_SHARE_LAB_STYLE=light \
TEST_RUNNER_SHARE_LAB_OUTPUT=/tmp/share-shots \
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCodeApprovals \
  -destination 'id=<UDID>' -derivedDataPath .lab-build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
  -only-testing:OpenCodeUITests/ShareExtensionLabTests
```
