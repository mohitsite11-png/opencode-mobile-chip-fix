# Versioning, TestFlight, and beta feedback

The short rules are in AGENTS.md. This is the detail.

## Versions

- Every first-parent commit on `main` gets its own app version from git history
  (`scripts/version.sh`); nobody bumps it. From the baseline (`ec7d822` = 0.2.0): patch
  per commit, minor for 400+ changed lines (generated and lock files excluded), major
  only for a breaking-change marker (`type!:` or `BREAKING CHANGE`). Use `!` only when
  the user asks for a major. Don't change the baseline, threshold, or rules without
  approval.
- That version shows only in Settings: the “Stamp version” build phase writes
  `OpenCodeVersion` and `OpenCodeCommit` (`+` when dirty) into the built Info.plist.
  Never put it in `MARKETING_VERSION`/`CFBundleShortVersionString`: each new App Store
  version sends a build through Beta App Review.
- `MARKETING_VERSION` is set in `Project.swift`, the same on every target. TestFlight builds
  are **9.0.0** and stay there (Ryan, November 2026): Apple closes a version to new uploads
  once the App Store approves it, so TestFlight sits far above any App Store version and
  keeps uploading. The App Store build (`APP_STORE=1`) takes `appStoreVersion` (1.0 for the
  first release), which matches the version in App Store Connect and is raised by hand for
  each App Store release (1.0.1, 1.1, …), never automatically.
- TestFlight orders by version before build number: a stray higher version hides later
  builds (build 227 hid 228–264). Expire such a build (`asc builds expire --build <n>`);
  never raise the version to match. App Store builds (1.x) sort under TestFlight's 9.0.0.
- Someone on a TestFlight build (9.0.0) who wants the App Store version deletes the app
  first: iOS doesn't install a lower version over a higher one. Their servers come back
  from the keychain. App Store to TestFlight installs straight over.
- Never change `CURRENT_PROJECT_VERSION` or `CFBundleVersion` automatically. Xcode Cloud
  owns its build counter; never copy it into `Project.swift` or make version-bump commits.

## Dependencies and Xcode Cloud

- Keep `Package.resolved` at the repo root committed (`scripts/ensure-project.sh`
  materializes it into `OpenCode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`).
  Never delete it or broadly upgrade dependencies to fix a resolution error.
- Keep `ci_scripts/ci_post_clone.sh` executable with macro trust setup and explicit
  package resolution before Cloud's strict archive. TCA has toolchain-specific manifests
  (Swift 6.4 needs `swift-issue-reporting`; older uses `xctest-dynamic-overlay`), so
  local and cloud Xcode can need different graphs.
- Cloud sets `IDEPackageOnlyUseVersionsFromResolvedFile` and
  `IDEDisableAutomaticPackageResolution`. The setup script overrides both temporarily,
  restores them (also on failure), then checks strictly. Keep archive resolution strict.
  Test resolver changes against a deliberately stale lockfile in an isolated copy with
  Cloud's defaults on.
- After dependency or Xcode changes: compare local and cloud Xcode/Swift, run the
  post-clone setup, then `xcodebuild -resolvePackageDependencies -project
  OpenCode.xcodeproj -scheme OpenCode -disableAutomaticPackageResolution
  -onlyUsePackageVersionsFromResolvedFile`, and inspect lockfile changes. Only a cloud
  archive verifies a cloud repair.

## TestFlight

- Team Anomaly Innovations (`5NZ4Q7NXJ4`), app `6788226734` (`ai.opencode.mobilecode`);
  widgets `ai.opencode.mobilecode.widgets`. Never change identifiers without approval.
- Each target (`OpenCode`, `OpenCodeShare`, `OpenCodeNotifications`, `OpenCodeWidgets`)
  and `Vendor/ScrawlKit` embeds its own `PrivacyInfo.xcprivacy` with `NSPrivacyTracking =
  false`, `NSPrivacyCollectedDataTypes` empty except the app's Send Feedback entries (email
  address, customer support, photos, user ID, other diagnostic data: linked, not tracking,
  app functionality; the App Privacy label in App Store Connect must say the same), and the
  exact Required Reason API codes
  that target calls (`CA92.1`/`1C8F.1` UserDefaults, `35F9.1` system boot time with
  `monotonicSeconds` anchored to app launch, `C617.1`/`3B52.1` file timestamps; verified
  by `PrivacyManifestTests`). Developer Mode trace and call-log uploads are internal-only
  and intentionally not declared in `NSPrivacyCollectedDataTypes`.
- The only release path is a GitHub Release. Its `v*` tag starts the existing Xcode Cloud
  workflow (`Default`, tag start condition `v` prefix; pushes to `main` no longer build),
  which archives with App Store Connect distribution and distributes to the `External`
  group with tester notification. Never create a replacement workflow or duplicate
  post-action.
- `.github/workflows/scheduled-release.yml` releases `main` automatically at noon and
  6 p.m. Central when it has commits since the last release. That is how `main` ships.
- Never cut a release by hand (Ryan and Kit, November 2026): every release pings external
  testers, and agents cut eight in one day. Only an urgent fix gets one, and only with Kit's explicit OK
  for that release, from a green `main` commit:
  `gh release create "v$(scripts/version.sh <sha>)" --target "$(git rev-parse <sha>)" --generate-notes`
  (`--target` needs the full SHA). Report the tag, the Xcode Cloud run, and the TestFlight
  build number.
- Xcode Cloud owns the build number. Never archive and upload a build yourself (`asc
  publish`, `asc release testflight`, `asc builds upload`, Xcode Organizer): an outside
  upload takes Cloud's next number, and every Cloud run after it fails distribution with
  “The bundle version must be higher than the previously uploaded version” (builds
  705–712 and 717–718, November 2026). If that error appears, raise the next build number
  above the highest uploaded one in App Store Connect › Xcode Cloud › Settings, then
  re-run the release.
- Cloud failures: read check runs (`gh api repos/anomalyco/opencode-ios/commits/<sha>/check-runs`,
  including `output.title`, `output.summary`, `output.text`). Name the failing phase
  (resolution, compilation, signing, distribution) before changing code.
- Use the `app-store-connect` skill and `asc`; `appstoreconnect.json` is the manifest.
  Never add app-specific archive or upload scripts.
- `asc` runs on the Studio (`hivemind run --worker studio -- asc …`), never the MacBook Pro.
- If Cloud archives but fails to export or sign (not the bundle-version error above),
  `scripts/testflight-upload.sh [build]` (on the Studio) ships that run's own archive under
  its own Cloud build number and submits it to External and Twitter. It is the only
  sanctioned upload outside Cloud.
- Verify: `asc builds show --build <n> --json`, `asc groups list --json`,
  `asc beta-review status --build <n> --json` (Anomaly provider). Done means `VALID`,
  assigned to the intended groups, approved, in Testing, notifying testers.
- Never recreate `External`, add another external group, or change its testers or public
  link unless asked.
- First App Store version: `asc versions select-build --name <version> --build <n>`
  (associates build and icon; doesn't submit).

## App Store build

The App Store variant is the same `main` with `APP_STORE=1` in the environment when the
project is generated and built. `Project.swift` then adds the `APP_STORE` Swift compilation
condition to the app, its three extensions and `OpenCodeTests` (every configuration, so a
Debug run or a unit test sees the same app), drops the ScrawlKit package and leaves the
What's New entry files out. Unset (the default, Debug and the TestFlight workflow) nothing
changes. Code behind `#if APP_STORE` / `#if !APP_STORE` is compiled out, so its strings and
symbols aren't in that binary: App Review's scanner reads plain strings (1.0 (718) was
rejected for `itms-services` in a block list).

What the App Store build leaves out or changes:

- **Scrawl and Team Feedback** (recorder, problems board uploads, the three-finger gesture,
  `opencode-ios://scrawl` and `tether` links, `opencode://team/join`): compiled out, not linked.
- **Developer Mode** and everything it uploads (call logs, Report a Problem, the delegator's
  `capture_app_screenshot`), Touch Probe, Motion Watch and Demo Call Audio: off, with no way to
  turn them on. `DeveloperMode` is a stub that uploads nothing.
- **Tuning**: no Tuning Panel, gestures, `opencode://tune` pairing or tune socket
  (`TuningAccess.isAvailable` is false); every `Tunable` reads its baked value. Playgrounds
  are unreachable.
- **Experiments**: Settings › Experimental is gone and every experiment reads off
  (`ExperimentalFeature.isActive`, `ExperimentalFeatures.liveValue`). The Background Call
  intent and its App Shortcut, the screen-request client tool (Share Screen with Agents),
  the in-app browser's routing and Call Memory's `recall_calls` delegator tool are compiled
  out.
- **Private APIs**: compiled out (docs/architecture.md §5); the public fallbacks run.
- **`InternalBuild.isTestFlight`** is false: App Review's install has a sandbox receipt too,
  and must not get TestFlight's default diagnostics.
- **Voice calls go through a server only** (Server Voice: the server's key or its OpenCode
  Console connection). No phone OpenAI/xAI keys, no Your OpenAI Account page, no Grok, no
  voice previews; a This iPhone pick chooses automatically. Without a server that can take
  the call, the call's card says “Couldn’t find an OpenCode server for voice calls.” with
  Voice Settings. On-device dictation is unchanged.
- **Consent**: before a provider (OpenAI or Google) first hears a call, a sheet says so,
  with Continue and Not Now (`VoiceAIConsentSheet`, stored per provider).
- **Settings**: Developer becomes **About** (version, build, Privacy Policy, Support, the
  on-device recorder and Troubleshooting export); Server Details sits under the server card;
  a Privacy Policy row; no What's New.
- The saved-servers keychain item is the App Store build's own
  (`ai.opencode.mobilecode.servers`). On first use it copies the servers and notification
  callbacks a TestFlight install saved under the earlier item (`KeychainStorage.adopt`), so a
  tester who installs it stays paired; phone voice keys are not copied. The earlier item's
  name is the one `kitlangton` string `scripts/app-store-check.sh` allows in the binary.

Build and check it locally (unsigned Release for a generic device, then a string scan of
every executable in the app; it exits non-zero on any hit):

```sh
scripts/app-store-check.sh            # APP_STORE=1 Release build + scan
APP_STORE=1 scripts/ensure-project.sh # then any xcodebuild builds the variant
scripts/ensure-project.sh             # back to the normal project
```

Run unit tests the same way: generate with `APP_STORE=1`, then build and test as usual.
`AppStoreBuildTests` runs only there; suites for compiled-out features skip themselves.

Shipping it to App Review goes through a second Xcode Cloud workflow, **App Store**
(archive only, started by hand on the release branch or commit; it distributes to no
tester group). `ci_scripts/ci_post_clone.sh` exports `APP_STORE=1` before
`scripts/ensure-project.sh` when `CI_WORKFLOW` starts with “App Store”, so the archive is the
App Store variant at `appStoreVersion`. Starting a run, choosing its build for the App Store
version and submitting are Ryan's or Kit's call; agents don't without being asked.

## Beta feedback

- Read tester screenshots and crashes with `scripts/beta-feedback.py` (`--since 7d`,
  `--build N`, `--json`); it mirrors everything into gitignored `.beta-feedback/`.
- Crashes are symbolicated automatically via `asc builds dsym` (Cloud archive fallback),
  checked by binary UUID. Key dSYMs on the TestFlight build number, never the dSYM's
  `CFBundleVersion`. `--dsym <path> --build N` registers one.
- Run on demand; reproduce in the lab before fixing. Feature requests go to Kit as a
  question, never straight into the app.
- After a fix: `beta-feedback.py done <id> --commit <sha> --note "…"`; `ignore` for
  non-actionable, `reopen` to revisit; `--all` before starting a possible duplicate.
  Leave submissions in App Store Connect.
- Triage status (`.beta-feedback/triage.json`) is local to the checkout; a fresh checkout
  may show addressed reports as new.
- Diagnostics go to our log server (`packages/voice-logs`) only with **Developer Mode**
  on (`Settings › Developer`, off by default): finished voice call logs and
  explicit **Report a Problem** sends from the session menu (`TraceUploadsFeature`) under a
  random per-phone owner key, viewable at `/c/<owner>` for 30 days. Nothing uploads from
  `TraceUploadsFeature` automatically. A sent report also goes into the session it was
  made from (else Home's most recent session) as a queued message on that server, with a
  `[problem report <id> · …]` header line, the note, the report ID and the trace page
  (`/c/<owner>/t/<id>`). The full report (summary, timeline, app log) rides as
  `report-<id>.md`, uploaded like a composer file (`uploadFile` into the session's
  directory, an `Attached file:` path line and a chip) so the agent reads it with its
  tools; a server without uploads (`uploadUnsupportedServerIDs`) or a failed attachment
  gets the summary inline. A failed trace upload still sends the report and says so, and Try Again then sends only the trace link. A “Sent to session” toast
  confirms it (`.success`; `.error` with “Couldn’t send to session”).
