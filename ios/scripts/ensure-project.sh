#!/bin/sh
# Ensure OpenCode.xcodeproj is materialized and up to date from Project.swift (~2ms when clean).
# Uses an installed `keel` binary if present, or bootstraps Vendor/Keel into $TMPDIR (~1.5s once)
# so Xcode Cloud and remote test workers need zero global installs or Homebrew formulas.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
KEEL_SRC="$ROOT/Vendor/Keel/Sources"
export KEEL_RUNTIME_SOURCES_DIR="$KEEL_SRC/Keel"

# Keep manifest compilation cache inside $TMPDIR on remote workers so shared hosts stay pristine.
TMP_BASE=${TMPDIR:-/tmp}
TMP_BASE=${TMP_BASE%/}
export KEEL_CACHE_DIR="${KEEL_CACHE_DIR:-$TMP_BASE/keel-cache-$(id -u)}"
# macOS purges $TMPDIR files nobody read for three days: a cached runtime that
# kept its dylib but lost Keel.swiftmodule fails every fresh checkout with
# "no such module 'Keel'" (ios-train check, Nov 11). Drop it; keel rebuilds it.
for runtime in "$KEEL_CACHE_DIR"/runtime/*/; do
  if [ -d "$runtime" ] && [ ! -e "${runtime}Keel.swiftmodule" ]; then rm -rf "$runtime"; fi
done

if command -v keel >/dev/null 2>&1; then
  KEEL_BIN=$(command -v keel)
else
  SRC_HASH=$(find "$KEEL_SRC" -name '*.swift' -print | LC_ALL=C sort | xargs cat | shasum -a 256 | cut -c1-16)
  BOOT_DIR="$TMP_BASE/keel-bootstrap-$SRC_HASH"
  KEEL_BIN="$BOOT_DIR/keel"
  if [ ! -x "$KEEL_BIN" ]; then
    STAGE="$TMP_BASE/keel-bootstrap-$SRC_HASH.$$"
    mkdir -p "$STAGE"
    xcrun swiftc -O -parse-as-library \
      -emit-library -emit-module -module-name Keel \
      -o "$STAGE/libKeel.dylib" -emit-module-path "$STAGE/Keel.swiftmodule" \
      -Xlinker -install_name -Xlinker "@executable_path/libKeel.dylib" \
      "$KEEL_SRC"/Keel/*.swift
    xcrun swiftc -O -parse-as-library \
      -emit-library -emit-module -module-name KeelCore \
      -I "$STAGE" -L "$STAGE" -lKeel \
      -o "$STAGE/libKeelCore.dylib" -emit-module-path "$STAGE/KeelCore.swiftmodule" \
      -Xlinker -install_name -Xlinker "@executable_path/libKeelCore.dylib" \
      "$KEEL_SRC"/KeelCore/*.swift
    xcrun swiftc -O -parse-as-library \
      -I "$STAGE" -L "$STAGE" -lKeel -lKeelCore \
      -Xlinker -rpath -Xlinker "@executable_path" \
      -o "$STAGE/keel" \
      "$KEEL_SRC"/keel-cli/*.swift
    mkdir -p "$(dirname "$BOOT_DIR")"
    if [ -d "$BOOT_DIR" ]; then
      rm -rf "$STAGE"
    else
      mv "$STAGE" "$BOOT_DIR"
    fi
  fi
fi

case "${1:-ensure}" in
  --check|check)
    exec "$KEEL_BIN" check -s "$ROOT/Project.swift" -r "$ROOT" -q
    ;;
  --generate|generate)
    exec "$KEEL_BIN" generate -s "$ROOT/Project.swift" -r "$ROOT" -q
    ;;
  *)
    exec "$KEEL_BIN" ensure -s "$ROOT/Project.swift" -r "$ROOT" "$@"
    ;;
esac
