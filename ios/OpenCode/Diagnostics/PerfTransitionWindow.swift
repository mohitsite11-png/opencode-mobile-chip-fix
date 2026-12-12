#if DEBUG || PERF
import CoreFoundation
import QuartzCore

/// Pure tracker behind `PerfTransitionWindow`: measures a named UI transition
/// from `start` over `windowMs`, waiting for the run loop's Core Animation
/// commit (`noteCommitted`) before recording `firstFrameMs` (to the committed
/// frame's display deadline) so pre-commit display-link ticks never report 0 ms,
/// and accounting for any synchronous frame-0 stall between `start` and the
/// first display callback.
nonisolated struct PerfTransitionTracker: Sendable {
  struct Sample: Equatable, Sendable {
    var name: String
    var firstFrameMs: Int
    var maxStallMs: Int
    var hitchMs: Int
    var frames: Int
  }

  private struct Window: Sendable {
    var start: CFTimeInterval
    var end: CFTimeInterval
    var committedAt: CFTimeInterval?
    var firstFrameMs: Int?
    var window = PerfFrameWindow()
  }

  private var clock = PerfFrameClock()
  private var open: [String: Window] = [:]

  var isEmpty: Bool { open.isEmpty }

  mutating func resetClock() {
    clock = PerfFrameClock()
  }

  @discardableResult
  mutating func begin(_ name: String, at start: CFTimeInterval, windowMs: Double) -> Bool {
    guard open[name] == nil else { return false }
    open[name] = Window(start: start, end: start + windowMs / 1_000)
    return true
  }

  mutating func noteCommitted(at time: CFTimeInterval) {
    for (name, var window) in open where window.committedAt == nil && time >= window.start {
      window.committedAt = time
      open[name] = window
    }
  }

  mutating func tick(timestamp: CFTimeInterval, targetTimestamp: CFTimeInterval) -> [Sample] {
    let clockFrame = clock.tick(timestamp: timestamp, target: targetTimestamp)
    let period = max(1.0 / 240.0, targetTimestamp - timestamp)
    var completed: [Sample] = []

    for name in open.keys.sorted() {
      guard var window = open[name] else { continue }
      // Fallback if a caller drives ticks without a run-loop commit observer
      // after a full frame period has elapsed.
      let committed = window.committedAt ?? (timestamp >= window.start + period ? timestamp : nil)
      if window.firstFrameMs == nil, let committed {
        let displayTime = max(targetTimestamp, committed)
        window.firstFrameMs = max(1, Int(((displayTime - window.start) * 1_000).rounded()))
        if let clockFrame {
          window.window.add(clockFrame)
        } else {
          // Link just woke from idle: measure any synchronous stall between `start`
          // and this first callback against one refresh period from `start`.
          let elapsed = max(0, timestamp - window.start)
          let late = elapsed - period
          let lateMs = late > period * 0.01 ? late * 1_000 : 0
          window.window.add(
            PerfFrameClock.Frame(
              intervalMs: elapsed * 1_000,
              periodMs: period * 1_000,
              lateMs: lateMs
            )
          )
        }
      } else if window.firstFrameMs != nil, let clockFrame {
        window.window.add(clockFrame)
      }

      if timestamp >= window.end, window.firstFrameMs != nil {
        open[name] = nil
        completed.append(
          Sample(
            name: name,
            firstFrameMs: window.firstFrameMs ?? 0,
            maxStallMs: Int(window.window.maxLateMs.rounded()),
            hitchMs: Int(window.window.hitchMs.rounded()),
            frames: window.window.frames
          )
        )
      } else if timestamp >= window.end + 2.0 {
        // Safety bound if no commit ever arrived.
        open[name] = nil
      } else {
        open[name] = window
      }
    }
    return completed
  }
}
#endif

#if PERF
import QuartzCore

/// A transition's cost, for the smoothness suite (frames pass only,
/// `OPENCODE_PERF_FRAMES=1`): from a moment the app names (a tap that opens
/// or closes something) over the next `windowMs`, it posts
/// - `perf_<name>`: time to the display frame due to show the first Core
///   Animation commit after it, so main-thread layout/commit work counts;
/// - `perf_<name>_stall`: the latest display-link callback in the window
///   (frame-0 synchronous stalls included), past its deadline (`PerfFrameClock`);
/// - `perf_<name>_hitch`: lateness of the window's long frames, added up.
/// One window per name at a time; a moment while its name is open isn't measured.
enum PerfTransitionWindow {
  nonisolated static func begin(_ name: String, windowMs: Double = 700) {
    guard isEnabled else { return }
    let start = CACurrentMediaTime()
    if Thread.isMainThread {
      MainActor.assumeIsolated { PerfTransitionLink.shared.begin(name, at: start, windowMs: windowMs) }
    } else {
      Task { @MainActor in PerfTransitionLink.shared.begin(name, at: start, windowMs: windowMs) }
    }
  }

  nonisolated private static let isEnabled = LabMarks.isEnabled && ProcessInfo.processInfo.environment["OPENCODE_PERF_FRAMES"] == "1"
}

@MainActor
private final class PerfTransitionLink: NSObject {
  fileprivate static let shared = PerfTransitionLink()

  private var link: CADisplayLink?
  private var observerInstalled = false
  private var tracker = PerfTransitionTracker()

  func begin(_ name: String, at start: CFTimeInterval, windowMs: Double) {
    guard tracker.begin(name, at: start, windowMs: windowMs) else { return }
    installCommitObserverIfNeeded()
    if let link {
      if link.isPaused {
        tracker.resetClock()
        link.isPaused = false
      }
    } else {
      let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      self.link = link
    }
  }

  private func installCommitObserverIfNeeded() {
    guard !observerInstalled else { return }
    observerInstalled = true
    // Sampled right after Core Animation's commit observer (order 2_000_000).
    let observer = CFRunLoopObserverCreateWithHandler(
      nil,
      CFRunLoopActivity.beforeWaiting.rawValue,
      true,
      2_000_001
    ) { _, _ in
      MainActor.assumeIsolated {
        PerfTransitionLink.shared.noteCommitted()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  private func noteCommitted() {
    guard !tracker.isEmpty else { return }
    tracker.noteCommitted(at: CACurrentMediaTime())
  }

  @objc private func tick(_ link: CADisplayLink) {
    for sample in tracker.tick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp) {
      LabMarks.post(event: "perf_\(sample.name)", ["ms": sample.firstFrameMs])
      LabMarks.post(event: "perf_\(sample.name)_stall", ["ms": sample.maxStallMs])
      LabMarks.post(event: "perf_\(sample.name)_hitch", ["ms": sample.hitchMs, "frames": sample.frames])
    }
    if tracker.isEmpty { link.isPaused = true }
  }
}
#endif
