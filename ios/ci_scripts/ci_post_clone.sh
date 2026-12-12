#!/bin/sh
set -eu

# Xcode Cloud cannot present the trust prompt for macros from pinned packages.
defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES

# TCA has toolchain-specific manifests: Swift 6.4 adds swift-issue-reporting,
# while older Swift versions use xctest-dynamic-overlay. Reconcile the committed
# pins with the selected Xcode before Cloud's strict archive dependency check.
# Cloud sets strict-resolution user defaults, so this resolver invocation must
# temporarily override them, restoring the original values before archiving.
# Keep Package.resolved as the starting point; do not run a package update or
# delete the lockfile. A resolution failure must stop the build here.
repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)  # ios/ inside opencode-mobile
# The "App Store" workflow archives the App Store variant (docs/releasing.md#app-store-build):
# Project.swift reads APP_STORE when the project is generated below.
case "${CI_WORKFLOW:-}" in
  "App Store"*) export APP_STORE=1; echo "App Store build (APP_STORE=1)" ;;
esac
xcodebuild -version
xcrun swift --version
"$repository/scripts/ensure-project.sh"
only_resolved=$(defaults read com.apple.dt.Xcode IDEPackageOnlyUseVersionsFromResolvedFile 2>/dev/null || printf absent)
disable_resolution=$(defaults read com.apple.dt.Xcode IDEDisableAutomaticPackageResolution 2>/dev/null || printf absent)
restore_default() {
  if [ "$2" = absent ]; then
    defaults delete com.apple.dt.Xcode "$1" >/dev/null 2>&1 || true
  else
    # `read` returns 0/1, but `write -bool` accepts words, not numbers.
    case "$2" in
      1|YES|yes|true) defaults write com.apple.dt.Xcode "$1" -bool YES ;;
      0|NO|no|false) defaults write com.apple.dt.Xcode "$1" -bool NO ;;
      *) return 1 ;;
    esac
  fi
}
restore_resolution_policy() {
  restore_default IDEPackageOnlyUseVersionsFromResolvedFile "$only_resolved"
  restore_default IDEDisableAutomaticPackageResolution "$disable_resolution"
}
trap restore_resolution_policy EXIT
defaults write com.apple.dt.Xcode IDEPackageOnlyUseVersionsFromResolvedFile -bool NO
defaults write com.apple.dt.Xcode IDEDisableAutomaticPackageResolution -bool NO
xcodebuild -resolvePackageDependencies \
  -project "$repository/OpenCode.xcodeproj" \
  -scheme OpenCode
restore_resolution_policy
trap - EXIT

# The overrides above are restored before the archive. Verify
# the reconciled lockfile with the same strict policy used by Xcode Cloud.
xcodebuild -resolvePackageDependencies \
  -project "$repository/OpenCode.xcodeproj" \
  -scheme OpenCode \
  -disableAutomaticPackageResolution \
  -onlyUsePackageVersionsFromResolvedFile


# The version shown in Settings comes from git history (scripts/version.sh),
# which needs the full history. The App Store version (MARKETING_VERSION)
# stays fixed, so builds don't each need Beta App Review.
if [ "$(git -C "$repository" rev-parse --is-shallow-repository)" = true ]; then
  git -C "$repository" fetch --unshallow --quiet
fi
echo "Version $("$repository/scripts/version.sh")"
python3 "$repository/scripts/correct-check.py"
