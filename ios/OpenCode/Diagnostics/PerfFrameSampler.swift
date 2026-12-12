#if DEBUG || PERF
import Foundation
import QuartzCore

/// How late each display-link callback came for the frame it was due to
/// prepare, at whatever rate the display ran (docs/performance.md,
/// "Smoothness"). Each callback names the frame it prepares
/// (`targetTimestamp`); the next callback normally comes for exactly that
/// frame (`timestamp`), so a rate change (60 to 120 Hz and back) or a slow
/// steady cadence costs nothing, and only time past that deadline counts.
nonisolated struct PerfFrameClock: Equatable, Sendable {
  struct Frame: Equatable, Sendable {
    /// Time between the two callbacks.
    var intervalMs: Double
    /// The period the previous callback was scheduled for.
    var periodMs: Double
    /// How far past its deadline this callback came.
    var lateMs: Double
  }

  private var deadline: CFTimeInterval?
  private var period: CFTimeInterval = 0
  private var last: CFTimeInterval = 0

  /// One callback for the frame at `timestamp`, preparing the one at
  /// `target`. Nil for the first.
  mutating func tick(timestamp: CFTimeInterval, target: CFTimeInterval) -> Frame? {
    defer {
      deadline = target
      period = target - timestamp
      last = timestamp
    }
    guard let deadline, period > 0 else { return nil }
    // Display timestamps are vsync times; a hair of float noise isn't lateness.
    let late = timestamp - deadline
    return Frame(
      intervalMs: (timestamp - last) * 1_000,
      periodMs: period * 1_000,
      lateMs: late > period * 0.01 ? late * 1_000 : 0
    )
  }
}

/// Callback lateness summed over a window: long frames, the hitch time
/// they add, the frames they drop, and main-thread stalls. Pure, so tests
/// can feed it frames.
nonisolated struct PerfFrameWindow: Equatable, Sendable {
  /// A callback this many milliseconds past its deadline is a main-thread stall.
  static let stallThresholds: [Double] = [50, 100, 250]

  var frames = 0
  /// Time the window covers, callback to callback.
  var spanMs = 0.0
  /// Callbacks half a period or more past their deadline.
  var long = 0
  /// Their lateness, added up.
  var hitchMs = 0.0
  /// Refreshes no frame was prepared for.
  var dropped = 0
  /// Callbacks past their deadline by each of `stallThresholds`.
  var stalls = [0, 0, 0]
  /// The latest callback.
  var maxLateMs = 0.0

  /// True when the frame was a stall.
  @discardableResult
  mutating func add(_ frame: PerfFrameClock.Frame) -> Bool {
    frames += 1
    spanMs += frame.intervalMs
    maxLateMs = max(maxLateMs, frame.lateMs)
    if frame.lateMs >= frame.periodMs * 0.5 {
      long += 1
      hitchMs += frame.lateMs
      dropped += max(1, Int((frame.lateMs / frame.periodMs).rounded()))
    }
    for (index, threshold) in Self.stallThresholds.enumerated() where frame.lateMs >= threshold {
      stalls[index] += 1
    }
    return frame.lateMs >= Self.stallThresholds[0]
  }
}
#endif

#if PERF
/// Samples every display frame while a PERF build runs a smoothness suite
/// (`OPENCODE_PERF_FRAMES=1` with lab marks on) and posts a `frames_window`
/// mark every half second and a `frame_stall` mark for each stall. A
/// callback past its deadline means the main thread was busy, so these are
/// main-thread hitches; frames the render server drops don't show. Only in
/// PERF builds.
enum PerfFrameSampler {
  @MainActor static func startIfRequested() {
    guard LabMarks.isEnabled, ProcessInfo.processInfo.environment["OPENCODE_PERF_FRAMES"] == "1" else { return }
    PerfFrameLink.shared.start()
  }
}

@MainActor
private final class PerfFrameLink: NSObject {
  fileprivate static let shared = PerfFrameLink()
  private static let windowMs = 500.0

  private var link: CADisplayLink?
  private var clock = PerfFrameClock()
  private var window = PerfFrameWindow()
  private var windowStart = 0

  func start() {
    guard link == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick(_ link: CADisplayLink) {
    let wall = Self.wallMs()
    guard let frame = clock.tick(timestamp: link.timestamp, target: link.targetTimestamp) else {
      windowStart = wall
      return
    }
    if window.add(frame) {
      let late = Int(frame.lateMs.rounded())
      LabMarks.post(event: "frame_stall", ["stallMs": late, "since": wall - late])
    }
    guard window.spanMs >= Self.windowMs else { return }
    LabMarks.post(event: "frames_window", [
      "since": windowStart, "frames": window.frames, "spanMs": Int(window.spanMs.rounded()),
      "long": window.long, "hitchMs": Int(window.hitchMs.rounded()), "dropped": window.dropped,
      "stall50": window.stalls[0], "stall100": window.stalls[1], "stall250": window.stalls[2],
      "maxMs": Int(window.maxLateMs.rounded()),
    ])
    window = PerfFrameWindow()
    windowStart = wall
  }

  private static func wallMs() -> Int { Int(Date().timeIntervalSince1970 * 1_000) }
}
#endif

#if PERF
/// Main-thread latency to the next frame, for the smoothness suite (frames
/// pass only, `OPENCODE_PERF_FRAMES=1`): from a moment the app names to the
/// display frame due to show its result (the first display-link callback's
/// `targetTimestamp` after it), posted as a `perf_<name>` mark with `ms` and
/// any counts. Main-thread work for it delays that callback, so it counts.
/// One measurement at a time, and each name at most every 250 ms, so its
/// marks cost no more than the sampler's own: a moment while one is pending
/// or within 250 ms of the last of its name isn't measured.
///
/// - `keystroke`: the composer accepting a keystroke. HID delivery before
///   UIKit sees the key isn't in it.
/// - `delta_batch`: the session reducer taking a batch of streamed content
///   events (`events` counts them), through projection, transcript apply and
///   layout, to the frame showing them.
enum PerfFrameLatency {
  nonisolated static func begin(_ name: String, _ counts: [String: Int] = [:]) {
    guard isEnabled else { return }
    let start = CACurrentMediaTime()
    if Thread.isMainThread {
      MainActor.assumeIsolated { PerfLatencyLink.shared.begin(name, at: start, counts) }
    } else {
      Task { @MainActor in PerfLatencyLink.shared.begin(name, at: start, counts) }
    }
  }

  nonisolated private static let isEnabled = LabMarks.isEnabled && ProcessInfo.processInfo.environment["OPENCODE_PERF_FRAMES"] == "1"
}

@MainActor
private final class PerfLatencyLink: NSObject {
  fileprivate static let shared = PerfLatencyLink()

  private var link: CADisplayLink?
  private static let minimumInterval: CFTimeInterval = 0.25
  private var pending: (name: String, start: CFTimeInterval, counts: [String: Int])?
  private var lastStart: [String: CFTimeInterval] = [:]

  func begin(_ name: String, at start: CFTimeInterval, _ counts: [String: Int]) {
    guard pending == nil, start - (lastStart[name] ?? -.infinity) >= Self.minimumInterval else { return }
    pending = (name, start, counts)
    lastStart[name] = start
    if let link {
      link.isPaused = false
    } else {
      let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      self.link = link
    }
  }

  @objc private func tick(_ link: CADisplayLink) {
    link.isPaused = true
    guard let pending else { return }
    self.pending = nil
    let ms = Int(((link.targetTimestamp - pending.start) * 1_000).rounded())
    LabMarks.post(event: "perf_\(pending.name)", pending.counts.merging(["ms": ms]) { $1 })
  }
}
#endif
