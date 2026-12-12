import Foundation
#if DEBUG
import notify
#endif
import QuartzCore
import Synchronization
import UIKit

/// Scales animation time across Core Animation (`window.layer.speed`), SwiftUI,
/// and display-link/timeline simulations (`1×`, `0.5×`, `0.25×`, `0.1×`) from a
/// single continuous clock.
///
/// Gated by `TuningAccess.isAvailable` (Debug builds, and TestFlight builds
/// while Developer Mode is on). At `1×` (both before slow-mo is used and after
/// returning to `1×`), `scale`, `scaledDelta`, `now`, and `referenceNow` are
/// lock-free atomic reads with zero lock, allocation, or timer overhead.
nonisolated final class AnimationTimeScale: Sendable {
  static let shared = AnimationTimeScale()
  static let supportedScales: [Double] = [1.0, 0.5, 0.25, 0.1]

  struct FrameSample: Equatable, Sendable {
    var realTimestamp: CFTimeInterval
    var realTargetTimestamp: CFTimeInterval
    var rawFrameDuration: CFTimeInterval
    var virtualNow: CFTimeInterval
    var dt: CFTimeInterval
    var scale: Double
  }

  private struct State: Sendable {
    var scale: Double = 1.0
    var hasScaled = false
    var generation: UInt64 = 0
    var anchorMedia: CFTimeInterval = 0
    var anchorVirtualMedia: CFTimeInterval = 0
    var anchorRef: TimeInterval = 0
    var anchorVirtualRef: TimeInterval = 0
  }

  private let activeFlag = Atomic<Bool>(false)
  private let currentlyScaledFlag = Atomic<Bool>(false)
  private let scaleBits = Atomic<UInt64>(1.0.bitPattern)
  /// Virtual minus real media time when `scale == 1.0`, for lock-free 1× reads after returning from slow-mo.
  private let mediaOffsetBits = Atomic<UInt64>(0.0.bitPattern)
  /// Virtual minus real reference time when `scale == 1.0`, for lock-free 1× reads after returning from slow-mo.
  private let refOffsetBits = Atomic<UInt64>(0.0.bitPattern)
  private let appliedGeneration = Atomic<UInt64>(0)
  private let state = Mutex(State())
  @MainActor private static var windowObserverInstalled = false

  init() {}

  /// True once slow motion has been engaged in this session.
  var isActive: Bool { activeFlag.load(ordering: .relaxed) }

  /// True when the current animation speed differs from `1×`.
  var isScaled: Bool { currentlyScaledFlag.load(ordering: .relaxed) }

  /// Current animation time scale (`1.0`, `0.5`, `0.25`, `0.1`).
  var scale: Double {
    guard currentlyScaledFlag.load(ordering: .relaxed) else { return 1.0 }
    return Double(bitPattern: scaleBits.load(ordering: .relaxed))
  }

  /// Scales a raw display-link or timer delta by `scale`.
  func scaledDelta(_ rawDt: CFTimeInterval) -> CFTimeInterval {
    guard currentlyScaledFlag.load(ordering: .relaxed) else { return rawDt }
    let s = Double(bitPattern: scaleBits.load(ordering: .relaxed))
    return rawDt * s
  }

  /// Monotonic virtual media time (`CACurrentMediaTime()` domain) that advances
  /// at `scale × Δreal` and stays $C^0$ continuous across scale changes,
  /// including when returning to `1×` (lock-free at `1×`).
  func now(at realMediaTime: CFTimeInterval = CACurrentMediaTime()) -> CFTimeInterval {
    guard activeFlag.load(ordering: .relaxed) else { return realMediaTime }
    if !currentlyScaledFlag.load(ordering: .acquiring) {
      let offset = Double(bitPattern: mediaOffsetBits.load(ordering: .relaxed))
      return realMediaTime + offset
    }
    return state.withLock { state in
      guard state.hasScaled else { return realMediaTime }
      return state.anchorVirtualMedia + (realMediaTime - state.anchorMedia) * state.scale
    }
  }

  /// Monotonic virtual reference time (`Date.timeIntervalSinceReferenceDate`
  /// domain) that advances at `scale × Δreal` and stays continuous across scale
  /// changes (lock-free at `1×`).
  func referenceNow(at realRefTime: TimeInterval = Date.timeIntervalSinceReferenceDate) -> TimeInterval {
    guard activeFlag.load(ordering: .relaxed) else { return realRefTime }
    if !currentlyScaledFlag.load(ordering: .acquiring) {
      let offset = Double(bitPattern: refOffsetBits.load(ordering: .relaxed))
      return realRefTime + offset
    }
    return state.withLock { state in
      guard state.hasScaled else { return realRefTime }
      return state.anchorVirtualRef + (realRefTime - state.anchorRef) * state.scale
    }
  }

  /// Convenience for SwiftUI `TimelineView` bodies (`AnimationTimeScale.referenceTime(context.date)`).
  static func referenceTime(_ date: Date) -> TimeInterval {
    shared.referenceNow(at: date.timeIntervalSinceReferenceDate)
  }

  /// Current virtual reference time (`Date.timeIntervalSinceReferenceDate` domain).
  static func referenceTime() -> TimeInterval {
    shared.referenceNow()
  }

  /// Converts a duration in virtual animation seconds to real wall-clock
  /// seconds at the current scale (for `Task.sleep`).
  func wallSeconds(forVirtual duration: TimeInterval) -> TimeInterval {
    guard duration > 0 else { return 0 }
    let s = max(0.05, scale)
    return duration / s
  }

  /// Samples a `CADisplayLink` callback once, clamping raw hitches to
  /// `maxFrames` before scaling `dt` by `scale`.
  func sample(
    timestamp: CFTimeInterval,
    targetTimestamp: CFTimeInterval,
    previousTargetTimestamp: inout CFTimeInterval,
    maxFrames: Double = 1
  ) -> FrameSample {
    let rawFrame = max(1.0 / 240.0, targetTimestamp - timestamp)
    if previousTargetTimestamp == 0 { previousTargetTimestamp = timestamp }
    let rawDt = min(max(targetTimestamp - previousTargetTimestamp, 0), maxFrames * rawFrame)
    previousTargetTimestamp = targetTimestamp
    let s = scale
    return FrameSample(
      realTimestamp: timestamp,
      realTargetTimestamp: targetTimestamp,
      rawFrameDuration: rawFrame,
      virtualNow: now(at: targetTimestamp),
      dt: rawDt * s,
      scale: s
    )
  }

  /// Updates the animation time scale and re-anchors both the virtual clock and
  /// all active window layers so in-flight animations never jump.
  @discardableResult
  func setScale(
    _ requested: Double,
    mediaTime: CFTimeInterval = CACurrentMediaTime(),
    refTime: TimeInterval = Date.timeIntervalSinceReferenceDate,
    bypassAccessCheck: Bool = false
  ) -> Double {
    let clamped = Self.normalizeScale(requested)
    if !bypassAccessCheck, !TuningAccess.isAvailable, clamped != 1.0 {
      return 1.0
    }
    let (applied, gen) = state.withLock { state -> (Double, UInt64) in
      if !state.hasScaled {
        guard abs(clamped - 1.0) > 1e-6 else { return (1.0, state.generation) }
        state.hasScaled = true
        state.anchorMedia = mediaTime
        state.anchorVirtualMedia = mediaTime
        state.anchorRef = refTime
        state.anchorVirtualRef = refTime
        state.scale = clamped
      } else {
        state.anchorVirtualMedia += (mediaTime - state.anchorMedia) * state.scale
        state.anchorMedia = mediaTime
        state.anchorVirtualRef += (refTime - state.anchorRef) * state.scale
        state.anchorRef = refTime
        state.scale = clamped
      }
      state.generation &+= 1
      let isNonUnit = abs(clamped - 1.0) > 1e-6
      if !isNonUnit {
        mediaOffsetBits.store((state.anchorVirtualMedia - state.anchorMedia).bitPattern, ordering: .relaxed)
        refOffsetBits.store((state.anchorVirtualRef - state.anchorRef).bitPattern, ordering: .relaxed)
      }
      scaleBits.store(clamped.bitPattern, ordering: .relaxed)
      currentlyScaledFlag.store(isNonUnit, ordering: .releasing)
      activeFlag.store(true, ordering: .relaxed)
      return (clamped, state.generation)
    }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        self.applyGeneration(gen, scale: applied, mediaTime: mediaTime)
      }
    } else {
      DispatchQueue.main.async { [self] in
        self.applyGeneration(gen, scale: self.scale, mediaTime: CACurrentMediaTime())
      }
    }
    return applied
  }

  /// Resets the scale to `1×` (preserving virtual clock continuity for any
  /// already-started animations, and restoring `window.layer.speed = 1`).
  func reset(
    mediaTime: CFTimeInterval = CACurrentMediaTime(),
    refTime: TimeInterval = Date.timeIntervalSinceReferenceDate
  ) {
    _ = setScale(1.0, mediaTime: mediaTime, refTime: refTime, bypassAccessCheck: true)
  }

  /// Re-anchors a `CALayer`'s local timeline at `mediaTime` before changing its
  /// `speed` so in-flight Core Animation / SwiftUI animations continue from
  /// their exact current pose without jumping.
  nonisolated static func applyLayerSpeed(_ scale: Double, to layer: CALayer, at mediaTime: CFTimeInterval) {
    let targetSpeed = Float(scale)
    guard abs(layer.speed - targetSpeed) > 1e-5 else { return }
    let localNow = layer.convertTime(mediaTime, from: nil)
    layer.timeOffset = localNow
    layer.beginTime = mediaTime
    layer.speed = targetSpeed
  }

  nonisolated static func normalizeScale(_ value: Double) -> Double {
    guard value.isFinite else { return 1.0 }
    let clamped = min(max(value, 0.05), 2.0)
    if let match = supportedScales.first(where: { abs($0 - clamped) < 0.02 }) {
      return match
    }
    return (clamped * 100).rounded() / 100
  }

  /// Re-applies the current scale to every window, for a scene returning to
  /// the foreground while slowed.
  @MainActor
  func reapplyToWindows() {
    let current = scale
    guard abs(current - 1.0) > 1e-5 else { return }
    Self.applyToAllWindows(scale: current, mediaTime: CACurrentMediaTime())
  }

  @MainActor
  private func applyGeneration(_ gen: UInt64, scale: Double, mediaTime: CFTimeInterval) {
    let prev = appliedGeneration.load(ordering: .relaxed)
    guard gen >= prev else { return }
    appliedGeneration.store(gen, ordering: .relaxed)
    Self.applyToAllWindows(scale: scale, mediaTime: mediaTime)
  }

  @MainActor
  private static func applyToAllWindows(scale: Double, mediaTime: CFTimeInterval) {
    if !windowObserverInstalled, abs(scale - 1.0) > 1e-5 {
      windowObserverInstalled = true
      NotificationCenter.default.addObserver(
        forName: UIWindow.didBecomeVisibleNotification,
        object: nil,
        queue: .main
      ) { notification in
        let window = notification.object as? UIWindow
        MainActor.assumeIsolated {
          guard let window else { return }
          let current = AnimationTimeScale.shared.scale
          guard abs(current - 1.0) > 1e-5 || window.layer.speed != 1.0 else { return }
          applyLayerSpeed(current, to: window.layer, at: CACurrentMediaTime())
        }
      }
    }
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
      for window in scene.windows {
        applyLayerSpeed(scale, to: window.layer, at: mediaTime)
      }
    }
  }

  #if DEBUG
  @MainActor private static var labHooksInstalled = false
  @MainActor private static var labSpeedToken: Int32 = 0

  /// Installs `-lab-time-scale <scale>` / `OPENCODE_LAB_TIME_SCALE=<scale>` and
  /// the `ai.opencode.lab-sync.speed` Darwin notification bridge for lab recordings.
  @MainActor
  static func installLabHooksIfRequested() {
    let process = ProcessInfo.processInfo
    guard process.environment["OPENCODE_LAB_SERVER_URL"] != nil
      || process.environment["OPENCODE_LAB_TIME_SCALE"] != nil
      || process.arguments.contains("-lab-time-scale") else { return }
    if !labHooksInstalled {
      labHooksInstalled = true
      var token: Int32 = 0
      notify_register_dispatch("ai.opencode.lab-sync.speed", &token, .main) { t in
        var rawState: UInt64 = 0
        notify_get_state(t, &rawState)
        let requested = rawState > 0 ? Double(rawState) / 10000.0 : 1.0
        MainActor.assumeIsolated {
          _ = AnimationTimeScale.shared.setScale(requested, bypassAccessCheck: true)
          notify_post("ai.opencode.lab-sync.speed.applied")
        }
      }
      labSpeedToken = token
      NotificationCenter.default.addObserver(
        forName: UIScene.didActivateNotification,
        object: nil,
        queue: .main
      ) { _ in
        MainActor.assumeIsolated {
          let current = AnimationTimeScale.shared.scale
          guard abs(current - 1.0) > 1e-5 else { return }
          applyToAllWindows(scale: current, mediaTime: CACurrentMediaTime())
        }
      }
    }
    if let scale = requestedLabScale(arguments: process.arguments, environment: process.environment) {
      _ = shared.setScale(scale, bypassAccessCheck: true)
    }
  }

  nonisolated static func requestedLabScale(arguments: [String], environment: [String: String]) -> Double? {
    if let idx = arguments.firstIndex(of: "-lab-time-scale"), idx + 1 < arguments.count,
       let val = Double(arguments[idx + 1]), val.isFinite, val > 0 {
      return normalizeScale(val)
    }
    if let raw = environment["OPENCODE_LAB_TIME_SCALE"],
       let val = Double(raw), val.isFinite, val > 0 {
      return normalizeScale(val)
    }
    return nil
  }
  #endif
}

#if DEBUG
@_cdecl("opencode_lab_set_time_scale")
public func opencodeLabSetTimeScale(_ scale: Double) -> Double {
  AnimationTimeScale.shared.setScale(scale, bypassAccessCheck: true)
}
#endif
