# Session review gallery

A local React companion for inspecting the real SwiftUI app. Select a captured
scenario, review screenshots or short native recordings, and save categorized
notes with point pins or video timestamps. This is developer tooling; it is not
part of the iOS application.

## Reproducible state catalog

Stable state IDs work like Drive's flow/checkpoint addresses. From the repository root:

```sh
# Start once in a terminal; defaults to the dedicated OpenCode Session Lab device.
python3 tools/session-review/lab.py up

# Browse the recipes (also accepts --json).
python3 tools/session-review/lab.py catalog

# Build current native sources and regenerate one state, light + dark by default.
python3 tools/session-review/lab.py reproduce session/tool-running
python3 tools/session-review/lab.py reproduce session/permission --appearance dark

# Regenerate every state in both appearances.
python3 tools/session-review/lab.py capture

# Change the fixture of an already-connected app without rebuilding.
python3 tools/session-review/lab.py show session/markdown
```

Each reproduction runs the real native XCTest recipe and exports initial/detail
screenshots plus an H.264 clip into the existing gallery at **http://127.0.0.1:4111**.
Use **More → Refresh captures** after capture completes. **Copy reproduce command** on a capture
copies its state and appearance. Reproduction builds the current working tree,
not the historical commit shown by an old capture; source revision, fingerprint,
dirty state, and source changes during capture are recorded with each new set.
Earlier captures and their annotations remain intact. Missing checkpoints or a
zero-test run cannot publish a successful set.

## Services

From the repository root, the lab controller starts both services and boots the
explicitly selected dedicated simulator:

```sh
python3 tools/session-review/lab.py up --device 8551E9D9-7768-4AFF-BC5D-7EFFF9FC5662 --open
```

Keep that command running; Ctrl-C stops only services it started. Existing healthy
services are reused. From another terminal:

```sh
python3 tools/session-review/lab.py status
python3 tools/session-review/lab.py show markdown
python3 tools/session-review/lab.py capture --device 8551E9D9-7768-4AFF-BC5D-7EFFF9FC5662
```

`status` returns JSON and exits 0 only when both services are ready. `show` selects
and reads back a synthetic checkpoint. `capture` defaults to both appearances and
delegates to the same XCTest/video exporter below. Wrong simulator IDs fail closed.
Exit codes: 0 success, 1 failure/not ready, 2 service-readiness timeout, 130 interruption;
capture forwards the underlying runner's failure status. Service logs are in
`.lab-output/services/`. The launch → ready → checkpoint → cleanup path and wrong
target rejection have been exercised locally. This is a thin controller over the
existing fixtures and XCTest, not a separate UI automation engine.

For just the gallery (no simulator or fixture):

```sh
cd tools/session-review
bun install
bun run dev
```

Open **http://127.0.0.1:4111**. Annotations persist in
`.lab-output/review/annotations.json`, independently of the browser. Captures and
metadata live beside it. **More → Export notes** downloads a JSON copy of the catalog
and notes. Reload the page after adding a new capture run.

Both pages have a page **Appearance** selector (Light/Dark), shared across navigation
and reloads. The initial choice follows the system appearance. **Capture appearance**
is separate: it filters/selects real native light or dark captures without altering
their pixels. Reference images are never inverted to manufacture an opposite mode.

### Keyboard-first browser

The sidebar is an eleven-state outline, including `session/subagent` for delegated-task presentation and `session/history` for a 240-message paged conversation. Pick **Initial**, **Detail**, or **Video** above
the preview; the version selector defaults to the newest matching capture. Older
captures with open annotations are marked **notes** in that selector. Notes are
collapsed by default. Page appearance, refresh, and export are under **More**.

| Key | Action |
| --- | --- |
| `j` / `k`, `↓` / `↑` | Next / previous state |
| `h` / `l`, `←` / `→` | Initial / detail / video |
| `/`, then Enter | Find and select a state |
| `d` | Toggle native capture light/dark |
| `n` | Toggle notes |
| Space | Play/pause video |
| `?` | Show shortcuts |
| Escape | Leave search or close notes/help |

Shortcuts leave text fields and native selects alone. Tab focus remains visible;
changing state, frame, appearance, or version protects an unsaved annotation draft.

## Competitor references

### OpenCode web / desktop UI

Native presentation references:

- Numbered Markdown items use a separate, quieter marker gutter so wrapped text
  aligns with the item body.
- Code token colors follow the V2 `oc-2` theme's pink, green, and purple palette
  (`packages/ui/src/theme/themes/oc-2.json` and `styles/tokens/colors.css`). The
  native tokenizer is still lightweight; it does not use the web Shiki grammar.
- Consecutive tools, including a single tool, appear under **Used N …**. The count
  uses SwiftUI's numeric transition, disabled for Reduced Motion or inactive scenes.
- Question choices use full-width cards, leading selection controls, and a selected
  outline. Permissions show resource text directly rather than an extra heading.
- `session/subagent` compares native and web delegated-task cards. Select **Detail**
  to expand **Used**. The native card opens its child session and exposes a
  **Back to main session** action there.

**Compare web** in the native catalog pairs each state with screenshots of the
actual V2 `packages/app` renderer (the shared web/desktop application UI). These
are browser captures, not captures of desktop-native window chrome.

Start the reference app from a V2 checkout:

```sh
cd ../opencode/packages/app
VITE_OPENCODE_SERVER_HOST=127.0.0.1 VITE_OPENCODE_SERVER_PORT=4096 bun run dev --host 127.0.0.1 --port 4112 --strictPort
```

Then from this repository:

```sh
python3 tools/session-review/lab.py capture-web session/permission
python3 tools/session-review/lab.py capture-web
```

The capture script uses the checkout's Playwright and isolated API mock transport.
Install its headless Chromium with `bunx playwright install chromium --only-shell`
from `packages/app`, or set `PLAYWRIGHT_CHROMIUM_EXECUTABLE` to an installed
Chromium executable. `OPENCODE_SOURCE` selects a different V2 checkout;
`OPENCODE_WEB_URL` overrides port 4112. No real server or model is contacted.

Content comes directly from the native Python fixtures. Web-required message
timing/model metadata is added. Request captures open the original child session
because the native app reviews that child's requests from the parent; the gallery
labels this difference. The exported fixture snapshot, web revision, viewport,
appearance, and dirty-checkout flag accompany every capture set.

Use **More → Refresh captures** afterward. Native stills and web stills are matched
by state, appearance, and initial/detail phase; a native video uses a labeled web
still reference. Older native captures remain selectable for before/after review.

Open **http://127.0.0.1:4111/compare** for a ten-feature comparison with Codex in
ChatGPT, Claude Code in Claude, Cursor, and Happy. Feature-matched publisher images
sit beside our native captures; documentation-only gaps are explicit. The full
downloaded screen library can also be browsed with the checkbox.

Refresh the local App Store reference downloads from the repo root with
`python3 tools/session-review/import-references.py`. This downloads promotional
screenshots and metadata, not app binaries. Images stay in ignored lab output.
Reference URLs, retrieval dates, app versions and source image URLs are retained
in `.lab-output/review/references.json`. Competitor screens are read-only references;
use the native gallery to attach feedback to our implementation.

- Click **Place annotation pin**, then the screenshot, and write a note.
- For video, pause on a frame and choose **Annotate current time**, or place a pin.
- Click a note to edit; click its timestamp to seek the clip.
- Resolve/reopen notes without deleting them. The version selector marks older
  captures with open notes.
- A stale browser tab cannot overwrite a newer notebook revision. On conflict,
  the draft remains and the latest notebook loads; review it and save again.
- Switching captures or closing the page warns about a nonempty unsaved draft.

The server listens only on loopback. It serves catalogued media and writes only
the annotation notebook. This is one local server process, not a multi-user
service. `REVIEW_PORT` can override the gallery port.

## Capture the native scenarios

Prerequisites: Xcode, ffmpeg, the dedicated booted **OpenCode Session Lab** iPhone
17 Pro Max simulator, and `python3 scripts/session-lab.py serve` on port 4110.

From the repository root:

```sh
python3 tools/session-review/capture.py --device <dedicated-simulator-UDID>
```

The command builds the app/UI tests, records Simulator while running the native
gallery test, exports XCTest stills, and cuts H.264 browser-playable clips for
each checkpoint. It only publishes a catalog after a successful native test.
By default it runs every checkpoint in **both light and dark appearance**. Use
`--appearance light` or `--appearance dark` for a single-mode refresh. Each asset
records its appearance and has a distinct ID, so mode-specific annotations stay
attached to the correct image or clip.
Each run has a unique timestamp; new assets are prepended without changing prior
asset IDs or their annotations. Failed runs retain logs/result bundles for diagnosis.

The runner waits for Simulator to report **Recording started** before the UI test.
If a host restart leaves an orphaned recorder reporting **Resource busy**, shut
down and boot only the dedicated lab simulator, then rerun the capture command.
Previously completed test results and media remain on disk.

The gallery captures the eleven catalog states in `catalog.py` (a subset of
`session-lab.py`'s checkpoints), each with initial/detail stills and a clip. Native
actions include typing into the composer, scrolling, expanding tools, and moving
through a question. Fixture commands never execute on a real server.

XCTest attachment timestamps bracket the clips, with margins for recorder startup.
Clips are visual-review evidence rather than timing benchmarks. The full recording,
result bundle, attachment manifest, and build/test logs remain in the run directory.
Source revision and dirty state are recorded before building, with a SHA-256
fingerprint of native sources/project inputs. Runs explicitly flag source changes
during capture. Each still retains its own XCTest timestamp. Keep the working tree
stable during a capture; the fingerprint detects changes but does not archive a
reproducible source diff. Record an exact revision for release comparisons.

## Drawer demo with OpenCode Drive

This is a separate native journey, not a `session/*` fixture checkpoint. It runs
a real isolated V2 server with simulated model replies and real pending forms.
No production session or model provider is contacted.

In one terminal, launch the installed Drive CLI against a compatible V2 checkout:

```sh
opencode-drive check tools/session-review/home-demo.drive.ts
OPENCODE_DRIVE_MEDIA_DIR="$PWD/.lab-output/drive" opencode-drive start \
  --name ios-home-demo --script tools/session-review/home-demo.drive.ts \
  --dev ../opencode
```

Keep that process running. Wait for **Native home demo sessions are ready** and
copy the artifacts directory printed at startup. In another terminal:

```sh
python3 tools/session-review/drive-home.py --artifacts <printed-artifacts-directory>
```

The bridge binds only `127.0.0.1:4116`, reads credentials from that specific Drive
instance, and forwards native REST/SSE requests without fabricating responses or
logging credentials. It never discovers the user's normal OpenCode service.

With the dedicated lab Simulator booted, record the journey:

```sh
python3 tools/session-review/record-home.py --appearance light
```

The recorder builds the current app, enables only the opt-in home test, verifies
six checkpoints, and exports screenshots plus a short `home-demo.mp4` into a new
`.lab-output/home-demo-<timestamp>-<appearance>/` directory. The complete native
recording and xcresult remain beside the trimmed video. The flow pins a chat,
creates a question through the real server/Drive model, answers through native
controls, verifies return to Pinned, and unpins it. Drawer search and
server-scoped persistence have reducer coverage.

Use a fresh Drive instance for another take, including `--appearance dark`:
answering a question consumes that scripted transition. Stop the bridge with
Ctrl-C when finished: it writes `files/home-demo.stop` in the isolated artifacts,
allowing the Drive script to finish and shut down its server. Without the bridge,
create that marker yourself. Drive 2.1.0 reports this long-lived script as still
starting, so its named `stop` command cannot stop it yet
([tracked upstream](https://github.com/anomalyco/opencode-drive/issues/88)).
These recordings prove Simulator interaction, not physical-device or APNs behavior.

## Streaming table on a real server

`table-stream.drive.ts` streams reasoning, a bold-heavy Markdown table, a
mid-turn paragraph, a held pause, and a closing line from a real isolated V2
server. Each prompt carries a token the simulated model echoes, so the native
test targets one turn even after reruns:

```sh
OPENCODE_DRIVE_MEDIA_DIR="$PWD/.lab-output/drive" opencode-drive start \
  --name ios-table-stream --script tools/session-review/table-stream.drive.ts --dev ../opencode
python3 tools/session-review/drive-home.py --artifacts <printed-artifacts-directory>
TEST_RUNNER_OPENCODE_TABLE_DEMO=1 xcodebuild test-without-building ... \
  -only-testing:OpenCodeUITests/DriveTableStreamTests
```

The script creates its session over plain HTTP because Drive's bundled SDK can
lag the V2 wire shape. It asserts painted pixels, not just accessibility.

## Working order on a real server

`working-order.drive.ts` serves two sessions; a prompt containing `slow <ms>`
holds its turn that long. `DriveWorkingOrderTests` sends a Voice message into the
open session from outside the composer, as the voice agent does, and checks it
shows before (and above) the Working line its run starts. `--page-delay 4` holds
each newest-page read, as a session heavy with screenshots does on a phone:

```sh
OPENCODE_DRIVE_MEDIA_DIR="$PWD/.lab-output/drive" opencode-drive start \
  --name ios-working-order --script tools/session-review/working-order.drive.ts --dev ../opencode
python3 tools/session-review/drive-home.py --artifacts <printed-artifacts-directory> --page-delay 4
TEST_RUNNER_OPENCODE_WORKING_ORDER=1 xcodebuild test-without-building -scheme OpenCodeApprovals ... \
  -only-testing:OpenCodeUITests/DriveWorkingOrderTests
```

## Checks

```sh
cd tools/session-review
bun run typecheck
bun run test
```

Drive scripts are checked separately with `opencode-drive check`, which supplies
the installed Drive/Effect types; they are excluded from the gallery's tsconfig.

Storage tests cover durable readback, stale-tab rejection, immutable capture
association, video timestamps, coordinate validation, and refusal to overwrite a
corrupt notebook. Browser testing verifies the actual annotation and playback UI.

The native fixture guide is [scripts/SESSION_LAB.md](../../scripts/SESSION_LAB.md).
The architecture decisions are in [docs/architecture.md](../../docs/architecture.md).
