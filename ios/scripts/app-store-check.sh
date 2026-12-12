#!/bin/zsh
# The App Store build's string gate (docs/releasing.md#app-store-build): builds
# Release for a generic iOS device with APP_STORE=1 (unsigned) and fails when any
# executable in the app (the app, its extensions, its frameworks) holds one of the
# strings below. App Review's scanner reads plain strings (1.0 (718) was rejected
# for `itms-services` in a block list), so it greps each Mach-O file's raw bytes,
# symbol names included. Strings of 15 bytes or less can be stored inside
# instructions, where no grep sees them: the code behind them is compiled out
# with `#if APP_STORE`, and this is the backstop.
#
#   scripts/app-store-check.sh                  # build, then check
#   scripts/app-store-check.sh --no-build       # check the last build
#
# DerivedData: $APP_STORE_DD, else .lab-build-app-store. The project is
# regenerated without APP_STORE afterwards.
set -uo pipefail
cd "${0:A:h:h}"
dd=${APP_STORE_DD:-$PWD/.lab-build-app-store}
build=1
[[ ${1:-} == --no-build ]] && build=0

# Extended regular expressions. CAFilter skips Core Animation's public kCAFilter… constants.
forbidden=(
  UIRemoteKeyboardWindow allWindowsIncluding variableBlur inputNormalizeEdges '(^|[^k])CAFilter'
  private_api private-apis-disabled disable-private-apis
  kitlangton scrawl Scrawl voice-logs 'workers\.dev' itms- capture_app_screenshot /Users/kit
)

# The earlier keychain item's name, read once to carry a TestFlight install's servers
# over (docs/releasing.md#app-store-build): the one place `kitlangton` may appear.
typeset -A allowed=( kitlangton 'dev\.kitlangton\.opencode\.servers' )

if (( build )); then
  trap 'scripts/ensure-project.sh >/dev/null 2>&1' EXIT
  APP_STORE=1 scripts/ensure-project.sh >/dev/null || exit $?
  mkdir -p "$dd"
  log=$dd/app-store-build.log
  print "app-store-check: building Release with APP_STORE=1 (log $log)"
  APP_STORE=1 xcodebuild build -project OpenCode.xcodeproj -scheme OpenCode -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$dd" \
    -skipMacroValidation -skipPackagePluginValidation \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO </dev/null > "$log" 2>&1
  rc=$?
  if (( rc )); then
    grep -E 'error:|\*\* BUILD FAILED' "$log" | sort -u | head -30
    print -u2 "app-store-check: build failed (exit $rc)"
    exit $rc
  fi
fi

app=$dd/Build/Products/Release-iphoneos/OpenCode.app
[[ -d $app ]] || { print -u2 "app-store-check: no app at $app"; exit 66 }

binaries=()
for f in $(find "$app" -type f -perm -u+x); do
  file -b "$f" | grep -q 'Mach-O' && binaries+=("$f")
done
(( ${#binaries} )) || { print -u2 "app-store-check: no executables in $app"; exit 66 }

failed=0
for f in $binaries; do
  rel=${f#$app/}
  hits=()
  for s in $forbidden; do
    n=$(LC_ALL=C grep -a -o -E -- "$s" "$f" | wc -l | tr -d ' ')
    if (( n )) && [[ -n ${allowed[$s]:-} ]]; then
      (( n -= $(LC_ALL=C grep -a -o -E -- "${allowed[$s]}" "$f" | wc -l | tr -d ' ') ))
    fi
    (( n > 0 )) && hits+=("$s×$n")
  done
  if (( ${#hits} )); then
    failed=1
    print "FAIL $rel: ${hits[*]}"
  else
    print "ok   $rel ($(( $(stat -f %z "$f") / 1024 )) KB)"
  fi
done

if (( failed )); then
  print -u2 "app-store-check: forbidden strings in the App Store build"
  exit 1
fi
print "app-store-check: ${#binaries} executables clean of ${#forbidden} strings"
