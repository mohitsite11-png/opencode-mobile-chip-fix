# App devbox: lanes quick start

The app devbox is a Mac mini (M4 Pro, 14 cores, 64 GB, macOS 27, Xcode 27, iOS 27
simulators) at `ios-devbox`. It's split into **lanes**: 12 iPhone lanes (iPhone 17
Pro) and 2 iPad lanes (iPad Pro 13-inch M5, lanes 13–14). Each lane is a simulator
(`lane-N`, always booted) plus a checkout path and DerivedData that stay warm
between leases. Many agents work at once, one lane each. Drive it from your
checkout with `scripts/lane`.

## Setup (once per machine)

Ryan adds your public key to the devbox. Then add to `~/.ssh/config`:

```
Host ios-devbox
  HostName aak1-6.macminivault.com
  User administrator
```

## The loop

```sh
scripts/lane acquire        # lease a lane; this worktree remembers it
scripts/lane up             # sync this checkout, build, launch with hot reload
# …edit Swift files…
scripts/lane reload         # sync; hot-reload the edits, or rebuild
scripts/lane shot           # screenshot → prints a local PNG path; read it
scripts/lane release        # when done
```

**iPad:** put `--ipad` before any command (`scripts/lane --ipad acquire`,
`scripts/lane --ipad up`, `scripts/lane --ipad shot`, …). The iPad lane is held
separately from the worktree's iPhone lane, so you can run both side by side.
Take one only when you're working on iPad layouts: there are just two.

Typical times: first build of a lane about 1 min, incremental build 10–35 s,
`reload` of a Swift edit 2.5–4 s, sync with nothing changed 1 s.

- `reload` hot-reloads Swift edits in `OpenCode/` into the running app and
  redraws it (the app's state survives; view-local `@State` resets). Edits to
  anything else the app build reads (`Project.swift`, assets, extension targets,
  deleted files) rebuild and relaunch. Tests, docs and tools don't touch the
  running app.
- If a hot reload can't work (a compile error, a new stored property or type, or
  the app crashing after it), it's logged to `~/lanes/injection-failures.log` on
  the devbox and the lane rebuilds and relaunches instead, so `reload` always
  ends with your code running.

## Commands

| Command | What it does |
|---|---|
| `scripts/lane status` | every lane, its holder and simulator, build slots, memory |
| `scripts/lane up [--env K=V]… [-- app args]` | sync, build, launch; `--env` reaches the app (e.g. `--env OPENCODE_LAB_SERVER_URL=http://127.0.0.1:4110`) |
| `scripts/lane launch …` | relaunch without building (`--no-hot-reload` runs without InjectionLite) |
| `scripts/lane build` | sync and build only |
| `scripts/lane test [-- xcodebuild args]` | sync and test on your lane's simulator, e.g. `scripts/lane test -- -only-testing:OpenCodeTests/SessionSheetTests`; default scheme `OpenCode`, UI tests with `-scheme OpenCodeApprovals`. Reuses the last test build while the checkout is unchanged (a different `-only-testing` doesn't rebuild) |
| `scripts/lane shot [file.png]` | screenshot, copied to this machine |
| `scripts/lane record start` / `stop [file.mp4]` | screen recording (H.264, full resolution), copied here on stop |
| `scripts/lane tap X Y` | tap at normalised 0–1 coordinates (0,0 top left) |
| `scripts/lane type TEXT` | type into the focused field |
| `scripts/lane sim <serve-sim command>` | any [serve-sim](https://www.npmjs.com/package/serve-sim) command on your simulator: `gesture '{…}'`, `button home`, `rotate landscape_left`, `ui`, `permissions`, `memory-warning` |
| `scripts/lane stream` | live view with touch control in your browser at `http://localhost:320N` (port forwarded for you) |
| `scripts/lane logs [-f]` | the app's console (InjectionLite reports there too) |
| `scripts/lane exec CMD` | run a command in the lane's checkout on the devbox, e.g. a lab server: `scripts/lane exec 'nohup python3 scripts/session-lab.py serve >/dev/null 2>&1 &'` |

`LANE=N` addresses a specific lane; `LANE_HOST` another ssh destination. Run on the
devbox itself, `scripts/lane` skips ssh.

## Rules

- One lane per agent. Leases expire after 2 hours without a lane command; any
  command extends them. Release when you're done. `scripts/lane acquire --wait 600`
  waits for a free lane.
- Builds and tests share 3 build slots and queue for the next free one;
  everything else (hot reload, screenshots, taps, recording) runs in parallel.
- Your lane's checkout is overwritten by every sync: edit in your own worktree,
  never on the devbox.
- Don't touch other lanes' simulators. Yours is yours to erase or reset while
  you hold it; leave it booted when you release it (booting is the expensive part).

## Admin

- Install or update the tooling: `scripts/devbox/install.sh` (copies
  `scripts/devbox/lane` to `/opt/homebrew/bin/lane`, writes `~/lanes/config`,
  builds InjectionLite, installs serve-sim, and the two LaunchAgents below).
- Lane counts (`LANES`, `IPAD_LANES`), device types, build slots and lease
  length: `~/lanes/config`. iPad lanes are numbered after the iPhone lanes.
  Measured idle cost with the app running: 12 booted simulators use 40% CPU and
  leave 76% of memory free; 22 use 50% and leave about 65%.
- The devbox logs in automatically after a restart; `co.anomaly.lanes.boot`
  then boots the lanes one at a time (`~/lanes/boot-all.log`), and
  `co.anomaly.lanes.refresh` reboots free lanes' simulators nightly at 03:30
  Central and deletes lane output older than 3 days (`~/lanes/refresh.log`).
- Build speed: lane builds and tests pass `COMPILER_INDEX_STORE_ENABLE=NO` and
  `DEBUG_INFORMATION_FORMAT=dwarf` (no index store or dSYMs); tests run as
  `build-for-testing` plus `test-without-building` with
  `-collect-test-diagnostics never`, and skip the build when the checkout's
  files haven't changed since the last one. DerivedData is `~/lanes/N/dd.noindex`
  so Spotlight leaves it alone, and `install.sh` keeps Photos' media analysis
  (`com.apple.mediaanalysisd`) disabled.
- Hot reload: InjectionLite is built as a simulator dylib and inserted at launch
  (`DYLD_INSERT_LIBRARIES`), watching only the lane's checkout and DerivedData
  (`INJECTION_DIRECTORIES`). Lane builds add `EMIT_FRONTEND_COMMAND_LINES=YES` and
  `-Xlinker -interposable` on the command line (builds and tests pass the same
  settings, so neither invalidates the other's cache). The app's Debug build
  rebuilds its SwiftUI tree on InjectionLite's notification (`InjectionRedraw` in
  `OpenCodeApp.swift`).
