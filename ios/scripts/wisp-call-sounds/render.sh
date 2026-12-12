#!/bin/bash
# Re-renders the call cues in OpenCode/Voice/Sounds from a Wisp checkout
# (docs/voice.md, Sounds). Offline only: nothing plays.
#
#   scripts/wisp-call-sounds/render.sh ~/code/open-source/wisp
set -euo pipefail
wisp="$(cd "${1:?usage: render.sh <wisp checkout>}" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
sounds="$here/../../OpenCode/Voice/Sounds"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src" "$work/data" "$work/wav"
cp "$here/main.rs" "$work/src/main.rs"
cat > "$work/Cargo.toml" <<TOML
[package]
name = "wisp-call-sounds"
version = "0.0.0"
edition = "2024"

[dependencies]
wisp-audio = { path = "$wisp/crates/wisp-audio" }

[workspace]
TOML
# An empty data dir, so no local stem overrides leak in.
WISP_DATA_DIR="$work/data" cargo run --quiet --release --manifest-path "$work/Cargo.toml" -- "$work/wav"
for pack in "$work"/wav/*; do
  for wav in "$pack"/*.wav; do
    # IMA4 keeps the loop exactly 36 000 frames (AAC's priming would break its seam).
    afconvert -f caff -d ima4 "$wav" "$sounds/call_$(basename "$pack")_$(basename "$wav" .wav).caf"
  done
done
echo "Rendered from wisp $(git -C "$wisp" rev-parse --short HEAD) into $sounds"
