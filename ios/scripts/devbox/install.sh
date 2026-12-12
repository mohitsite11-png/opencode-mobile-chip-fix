#!/bin/zsh
# Install or update the lane tooling on the app devbox (docs/devbox.md).
# Run from a checkout: scripts/devbox/install.sh [ssh destination, default ios-devbox]
# Idempotent: re-run after changing scripts/devbox/lane. Needs Xcode in /Applications.
set -euo pipefail
HOST=${1:-ios-devbox}
here=${0:A:h}

scp -q $here/lane $HOST:/tmp/lane
ssh $HOST zsh -s <<'REMOTE'
set -euo pipefail
eval "$(/opt/homebrew/bin/brew shellenv)"
export PATH="$HOME/.bun/bin:$PATH"
# Non-interactive ssh shells read only ~/.zshenv.
grep -q 'brew shellenv' ~/.zshenv 2>/dev/null || cat >> ~/.zshenv <<'EOF'
eval "$(/opt/homebrew/bin/brew shellenv)"
export PATH="$HOME/.bun/bin:$PATH"
EOF
install -m 755 /tmp/lane /opt/homebrew/bin/lane && rm /tmp/lane
mkdir -p ~/lanes
[[ -f ~/lanes/config ]] || cat > ~/lanes/config <<'EOF'
# Lane tooling settings (docs/devbox.md). Lanes beyond the simulators that exist are created on first use.
LANES=12
BUILD_SLOTS=3
DEVICE_TYPE="iPhone 17 Pro"
IPAD_LANES=2
IPAD_DEVICE_TYPE="iPad Pro 13-inch (M5)"
# RUNTIME=com.apple.CoreSimulator.SimRuntime.iOS-27-0   # default: newest installed iOS
TTL_MINUTES=120
EOF

# Photos' background media analysis has nothing to analyse on a build box and
# competes with builds for CPU; keep it off (re-enable: launchctl enable, then log in again).
launchctl disable gui/$(id -u)/com.apple.mediaanalysisd
# The disable takes effect from the next login: SIP refuses bootout, and launchd
# still starts the loaded daemon on demand after it's killed.

for f in jq tmux node oven-sh/bun/bun; do brew list ${f:t} >/dev/null 2>&1 || brew install -q $f; done
command -v serve-sim >/dev/null || bun install -g serve-sim

xcode=$(ls -d /Applications/Xcode*.app | sort -V | tail -1)
[[ $(xcode-select -p) == $xcode/Contents/Developer ]] || sudo xcode-select -s $xcode
sudo xcodebuild -license accept
xcodebuild -checkFirstLaunchStatus || sudo xcodebuild -runFirstLaunch
xcrun simctl list runtimes | grep -q '^iOS' || xcodebuild -downloadPlatform iOS
xcrun -f metal >/dev/null 2>&1 && xcrun metal --version >/dev/null 2>&1 || xcodebuild -downloadComponent MetalToolchain

# InjectionLite as a simulator dylib, inserted into lane launches with
# DYLD_INSERT_LIBRARIES, so the app needs no package for hot reload.
pkg=~/lanes/injection/pkg
mkdir -p $pkg/Sources/InjectionDylib
cat > $pkg/Package.swift <<'EOF'
// swift-tools-version:5.9
import PackageDescription
let package = Package(
  name: "InjectionDylib",
  platforms: [.iOS(.v17)],
  products: [.library(name: "InjectionDylib", type: .dynamic, targets: ["InjectionDylib"])],
  dependencies: [.package(url: "https://github.com/johnno1962/InjectionLite", branch: "main")],
  targets: [.target(name: "InjectionDylib", dependencies: [.product(name: "InjectionLite", package: "InjectionLite")])]
)
EOF
print '@_exported import InjectionLite' > $pkg/Sources/InjectionDylib/InjectionDylib.swift
(cd $pkg && xcodebuild build -scheme InjectionDylib -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath ~/lanes/injection/dd \
  -skipMacroValidation -skipPackagePluginValidation > ~/lanes/injection/build.log 2>&1) \
  || { tail -20 ~/lanes/injection/build.log; exit 1; }
# Boot the lanes at login (auto-login is on) and refresh free lanes nightly at 03:30.
mkdir -p ~/Library/LaunchAgents
agent() { # label, schedule xml, lane command
  cat > ~/Library/LaunchAgents/$1.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>-c</string><string>/opt/homebrew/bin/lane $3</string></array>
  $2
  <key>StandardOutPath</key><string>$HOME/lanes/$3.log</string>
  <key>StandardErrorPath</key><string>$HOME/lanes/$3.log</string>
</dict></plist>
PLIST
  launchctl bootout gui/$(id -u)/$1 2>/dev/null || true
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/$1.plist 2>/dev/null || true
}
agent co.anomaly.lanes.boot '<key>RunAtLoad</key><true/>' boot-all
agent co.anomaly.lanes.refresh '<key>StartCalendarInterval</key><dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>30</integer></dict>' refresh

rm -rf ~/lanes/injection/InjectionDylib.framework
cp -R ~/lanes/injection/dd/Build/Products/Debug-iphonesimulator/PackageFrameworks/InjectionDylib.framework ~/lanes/injection/
print "lane tooling installed; $(xcodebuild -version | head -1); InjectionLite $(git -C ~/lanes/injection/dd/SourcePackages/checkouts/InjectionLite rev-parse --short HEAD)"
REMOTE
