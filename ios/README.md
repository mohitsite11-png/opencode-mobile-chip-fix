# OpenCode for iOS

<img width="1672" height="941" alt="image" src="https://github.com/user-attachments/assets/5889b3e5-0b15-403d-b901-ba82d2217bf5" />

Native SwiftUI client for OpenCode V2, using the Composable Architecture. The image
above is an earlier product snapshot; use the native review lab for current UI.

## Sessions

The session drawer is the only session list. The app launches into the last
session you viewed on the saved server (its persisted transcript draws the
first frame while the server revalidates), or into a draft when nothing is
remembered. The drawer button inside the session, or one horizontal drag, slides the
session aside as a card and reveals the drawer:

- **Pinned:** sessions you pinned on this phone, in the order you arranged them.
  Long-press drag reorders; VoiceOver offers Move Up and Move Down actions.
- **Recents:** every other session, newest server update first.

Rows are one line with a quiet indicator: orange for a pending question, form or
permission, blue for unread, and a running indicator while the agent works. Search
filters both sections. Holding a row offers Pin/Unpin · Read/Unread · Mute/Unmute ·
Delete; rows have no swipe actions (a leftward drag closes the drawer). Deletion asks
first and removes the session from the server for every client. A glass **New Session**
pill and a Settings cog float at the bottom; Settings holds the connection and servers,
Notifications, Voice, Diagnostics, Experimental, and What’s New. Pins are phone-local
and scoped to the saved server.

Agent-facing specs for each area are indexed in [AGENTS.md](AGENTS.md).

## Build and test

Use an **iPhone 17 Pro Max** simulator. The deployment target is iOS 26;
`Project.swift` is the source of truth, and `OpenCode.xcodeproj` is generated
deterministically (and gitignored):

```sh
scripts/ensure-project.sh
xcodebuild test -project OpenCode.xcodeproj -scheme OpenCode \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max' \
  -derivedDataPath .lab-build CODE_SIGNING_ALLOWED=NO
```

`OpenCode` runs unit tests. Native interaction tests use `OpenCodeApprovals` and
their documented fixture/Drive servers. Keep `Package.resolved` committed.
HotReloadKit is opt-in through `scripts/hotreload-local.sh`; the normal project
does not require its checkout.

## Release through Xcode Cloud

Builds come only from Xcode Cloud. An approved GitHub Release's `v*` tag starts
the existing workflow, which archives, numbers and uploads the build and
distributes it to external TestFlight; pushing `main` doesn't build. This app
repository uses `main`; `v2` refers to the separate OpenCode server repository.

```sh
gh release create "v$(scripts/version.sh <sha>)" --target "$(git rev-parse <sha>)" --generate-notes
```

Never archive or upload a build yourself or pick a build number: an outside
upload takes Xcode Cloud's next number and fails its runs. A release is not
proof of a successful build or available beta: verify the cloud result,
processing, assignment to **External**, and Beta App Review status. Missing
local App Store Connect access can block verification, not an authorized
release. Version changes require an explicitly approved value. Team identity
and verification rules are in [docs/releasing.md](docs/releasing.md#testflight).

`ci_scripts/ci_post_clone.sh` resolves packages with the selected cloud Xcode
before its strict archive step. TCA provides toolchain-specific manifests, so a
lockfile produced by an older local Swift compiler can omit dependencies required
by a newer cloud compiler. The script starts from the committed pins, reports the
Xcode/Swift versions, and fails immediately if resolution fails. Keep the resulting
cloud dependency graph in mind when comparing local and cloud build results.
Cloud's strict-resolution defaults are overridden only for the reconciliation
command; a second strict check validates the resulting lockfile, and the archive
retains Cloud's strict policy.

## Native UI iteration

- [Session lab](scripts/SESSION_LAB.md): step the SwiftUI app through controlled conversation checkpoints in Simulator.
- [Responsiveness gauntlet](scripts/GAUNTLET.md): a timed, latency-injecting fixture plus `GauntletTests` that prove the session drawer and transcript keep up over a slow link.
- [Feature tour](scripts/FEATURE_TOUR.md): record the paced `TourTests` walkthrough of the real app against the gauntlet fixture.
- [Review gallery](tools/session-review/README.md): capture screenshots and videos, then label and annotate them in a local React companion app.
- [Native UI guidance](docs/native-ui-guidance.md): dated Apple/TCA research and implementation rules.
- [Native test guide](OpenCodeUITests/README.md): schemes, fixtures, and the real-server Drive drawer demo.
