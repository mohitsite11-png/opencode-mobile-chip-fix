# OC-492 startup results

2026-10-19, Release SDK host, M4 Pro mini, iOS 27 simulator. Ten cold starts
(first press since launch) and ten warm starts per revision. Both use an eight-second
discard/exit gap. The before build is `82012495` (instrumentation on `5b28613f`);
the after SDK is `562ea489`, also synced upstream in Scrawl `e3dc951`.

The after run prepares the transparent strip during a simulated 500 ms trigger hold.
The timing origin is the synchronous `Scrawl.toggle()` entry, excluding the hold and
gesture haptic. Production signposts also cover the recognized gesture before its
haptic. These are isolated SDK-host measurements, not full-app or physical-gesture
measurements. The runs used separate leased simulators on the same busy worker.

## Cumulative waterfall

Milliseconds from recognition-handler entry, **median / p90**:

| Stage | Cold before | Cold after | Warm before | Warm after |
| --- | ---: | ---: | ---: | ---: |
| Window created | 7.3 / 8.7 | during hold | 3.6 / 4.6 | during hold |
| Strip laid out | 242.3 / 260.1 | 0.3 / 0.5 | 47.6 / 61.3 | 0.2 / 0.2 |
| First presentation opportunity | 257.1 / 263.6 | **14.6 / 16.2** | 63.8 / 77.4 | **12.1 / 16.2** |
| Permission check completed | 10.8 / 11.6 | 17.9 / 19.7 | 3.6 / 4.6 | 12.4 / 16.6 |
| Audio session activated | 40.6 / 45.2 | 167.8 / 173.6 | 4.5 / 6.8 | 13.2 / 18.8 |
| Engine started / mic armed | unavailable | unavailable | unavailable | unavailable |
| Writer and pixel pool ready | 183.9 / 202.7 | 178.1 / 183.6 | 11.2 / 12.3 | 18.7 / 24.0 |
| First video frame captured | 213.1 / 232.7 | 215.6 / 226.5 | 41.2 / 46.0 | 57.2 / 60.0 |
| Video-only fallback ready | 213.1 / 232.8 | 215.6 / 226.5 | 41.2 / 46.1 | 57.2 / 60.0 |

First-presentation medians improve 94.3% cold and 81.1% warm. The maximum after
times are 16.91 ms cold and 16.95 ms warm, approximately one 60 Hz display turn,
including callback scheduling. This is a display-link bound, not pixel evidence or
a proven 120 Hz phone deadline. Video-only readiness pays for yielding the initial
display turn; it is **not** evidence that the microphone readiness target was met.

Prewarming costs 39.9 / 41.4 ms cold and 11.8 / 13.3 ms warm on main during the
hold. No work is added at launch, no microphone starts before recognition, and an
abandoned preparation is released after two seconds. There is no permanent warmer.

## Causes and changes

- The old window was empty while `isStarting`; its recording mode appeared only
  after audio and first capture completed. Startup now presents the same controls
  immediately and accepts early Draw, Send and Discard input.
- SwiftUI/glass construction happened after recognition. A three-finger candidate
  now mounts it transparently during the existing half-second hold.
- Writer construction and initial pixel allocation blocked main. They now run on
  a worker concurrently with microphone setup, after the prepared strip gets its
  first display turn. UIKit capture remains on main.
- Separate microphone queues could restore an old audio-session snapshot over a
  replacement. A shared serial audio queue orders setup and teardown; stop is
  idempotent, and cancellation rejects late startup callbacks.
- Finishing immediately could drop the sole queued video frame. Accepted frames
  now drain before the serial writer finishes.

## Verification and remaining evidence

Six hosted startup tests passed, zero skipped, including presentation before a
suspended audio completion, presentation before prepared hardware starts, early
Send/Discard, cancellation, and a valid movie after immediate Stop. All 49
platform-independent ScrawlKit tests passed.

The mini has **no audio-input device** (`system_profiler SPAudioDataType` lists only
Mac mini Speakers). Every microphone attempt reports `no microphone input`, so the
benchmark deliberately exits nonzero for missing `microphoneReady`. All 40 raw
waterfalls are retained in `before.json` and `after.json`; no missing audio result
is replaced with a successful number. The under-150 ms warm microphone target,
phone first-frame visibility, and real three-finger gesture arbitration remain
unverified. No speaker audio was played.

Worker runs:

- Before: `20261019-172134-80699`
- After and six hosted tests: `20261019-173433-847`

Regenerate the tables with `python3 perf/scrawl-start/report.py
perf/scrawl-start/results/before.json perf/scrawl-start/results/after.json`.
