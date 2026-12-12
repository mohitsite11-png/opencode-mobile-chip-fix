# Releasing

Releases ship `dev` to Google Play. `.github/workflows/android-release.yml` and `.github/release/android/` are
the release boundary: changes there need Dax's review (`.github/CODEOWNERS` and a ruleset).

## Branches

Feature branch → squash-merged PR into `dev`, the default branch. CI (`ci.yml`) must pass to
merge. `dev` blocks deletion and force pushes.

## Cutting a release

`android-release.yml` runs from `dev` at noon and 6 p.m. Central with a patch bump. It skips when nothing
under `android/` changed since the last release or `ci.yml` hasn't passed on its commit yet (a run still
going waits for the next release time). To release now, or with a bigger bump:

```sh
gh workflow run android-release.yml --ref dev -f bump=patch   # or minor, major
```

A dispatch fails instead of skipping. Each run:

1. **plan** picks the version: the latest `android/vX.Y.Z` tag bumped by `bump`.
2. **build** builds the unsigned `:app:bundleRelease` and `:app:assembleRelease` with no secrets
   and reports the digest of their `SHA256SUMS`.
3. **publish** (environment `release`, allowed only on `dev`) checks out only `.github/release/android/`,
   verifies the bundle and APK against that digest, signs the bundle with the Play upload key
   (`sign-bundle.sh`) and the APK with the sideload key (`sign-apk.sh`), uploads the bundle to
   Google Play internal testing and, when the
   `PLAY_OPEN_TESTING` variable of the `release` environment is `true`, puts the same build on open testing (`beta`)
   (`ship-play.sh`). Only then does it tag `android/v<version>` and create the GitHub release with the
   APK attached (`opencode-android.apk`), so a failed run spends no version.

Both Play uploads refuse to commit while Google is reviewing earlier changes (Play's default
would cancel that review and start it again): the step fails and the track stays as it was. Once
Publishing overview shows no changes in review, re-run the failed jobs.

Report the tag, the workflow run and the Play version code.

## What a push to dev does

When it changes `android/`, CI runs `scripts/check.sh` and publishes the debug APK (`ai.opencode.mobilecode.debug`, installs
beside the Play build) as the rolling `android/dev-latest` GitHub pre-release for sideloading. Nothing
goes to Play.

## Versions

A release build's `versionName` is its version, from the latest tag and the bump. Other builds
are `0.1.0-<short sha>`. `versionCode` is `android-release.yml`'s run number plus 2000, so it only goes
up (Play rejects a code it has seen). Never bump either by hand. Re-running failed jobs keeps
the run number, so if Play already took that code, start a new run instead.

## Credentials

Nothing is stored in GitHub secrets. The `publish` job assumes
`arn:aws:iam::604439173067:role/github/opencode-mobile-release` over GitHub OIDC; the role
trusts only `android-release.yml` on `refs/heads/dev` in environment `release` (`anomalyco/secrets`).
It reads `opencode-mobile/release/*` from AWS Secrets Manager, step by step
(`with-secrets.sh`):

- `ANDROID_UPLOAD_KEYSTORE_BASE64` and `ANDROID_UPLOAD_KEYSTORE_PASSWORD`: the Play upload key
  (PKCS12), alias from the `release` environment's `ANDROID_UPLOAD_KEY_ALIAS` variable.
- `ANDROID_SIDELOAD_KEYSTORE_BASE64` and `ANDROID_SIDELOAD_KEYSTORE_PASSWORD`: the sideload key
  (PKCS12, holding only that key), which signs the APK on each GitHub release. Google holds the
  key Play installs are signed with, so an install from GitHub and one from Play can't update
  each other. If this key is lost, everyone who installed from GitHub has to uninstall before
  they can update. `sign-apk.sh` holds the SHA-256 of its certificate and fails the release
  before the Play upload when the keystore holds any other key.
- `PLAY_SERVICE_ACCOUNT_JSON`: the Play publishing service account.

## Google Play

- Account Anomaly Innovations, Inc. (`5599481792709483137`), app **OpenCode**
  `ai.opencode.mobilecode` (same ID as iOS), Play Console app id `4973267939382667246`.
- Play App Signing holds the app signing key. CI signs uploads with the **upload key** (see
  Credentials). If it's lost or leaks, request an upload key reset in Play Console
  (App integrity → App signing) with a new key's certificate; nothing else changes.
- The Play upload uses `PLAY_SERVICE_ACCOUNT_JSON`: a key for
  `play-publisher@opencode-android-play.iam.gserviceaccount.com` (Google Cloud project
  `opencode-android-play` in the anoma.ly org), invited in Play Console with only *View app
  information* and *Release apps to testing tracks* on OpenCode, so it can't publish to
  production. Rotate it with `gcloud iam service-accounts keys create` and `put-secret-value` on
  `opencode-mobile/release/PLAY_SERVICE_ACCOUNT_JSON`, then delete the old key.
- Internal testing: email list **Anomaly team** (everyone on Anomaly's Slack, up to 100).
  Testers opt in once at https://play.google.com/apps/internaltest/4698009188042349382, then
  install OpenCode from Play. Add people by editing that list in Play Console (Testing →
  Internal testing → Testers).
- Internal testing has no Google review. Closed or open testing (like iOS's External group)
  needs the store listing, content rating, data safety form and privacy policy first.
- Open testing: in Play Console (Testing → Open testing) choose the countries and set up the
  testers page, finish the items above, then `gh variable set PLAY_OPEN_TESTING -e release --body true`.
  Unset it (`gh variable delete PLAY_OPEN_TESTING -e release`) to stop. Google reviews open testing
  releases, so a build can take a while to reach testers; a newer release replaces one still in
  review. Anyone opts in at https://play.google.com/apps/testing/ai.opencode.mobilecode.
- Until Google has reviewed the app once, Play only accepts draft releases outside internal
  testing ("Only releases with status draft may be created on draft app"). `play-promote.sh`
  then leaves the build as the open testing track's draft and the job warns: send it for review
  in Play Console (Publishing overview → Send changes for review). v0.2.2 (33) was the first,
  sent for review on 2026-11-08.
