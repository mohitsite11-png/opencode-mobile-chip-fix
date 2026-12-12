import CoreMotion
import Dependencies
import Synchronization
import UIKit

/// Raise to Talk's sensor: the proximity sensor covered while the phone is
/// held up (not lying flat), for a moment. Runs only while a session is on
/// screen with the setting on; proximity monitoring also dims the screen at
/// the ear, as in a phone call.
///
/// Proximity is the trigger. Device motion (the gyroscope and accelerometer)
/// runs only while it's needed: from the sensor being covered until the raise
/// is decided, and while at the ear. With the sensor clear it's off, so an
/// idle session reads no motion at all. The posture as the sensor's covered
/// comes from motion's first samples (`motionPoll` in), and is checked again
/// as the dwell ends.
///
/// Leaving the ear requires proximity to stay clear for `lowerDwell` (0.8 s)
/// and the phone to no longer be held up (`!isHeldUp`), so a brief proximity
/// flicker at the ear never flips the call to the loudspeaker.
@MainActor
final class RaiseToEarDetector {
  /// How long the phone must be up and covered before it counts as raised.
  /// At 350 ms a finger or palm passing over the sensor while reading
  /// could start a call.
  static let dwell: Duration = .milliseconds(600)
  /// How long proximity must stay clear (and the phone lowered) before leaving the ear.
  static let lowerDwell: Duration = .milliseconds(800)
  /// Maximum clear-proximity wait before lowering even if the phone still reads as held up.
  static let lowerCap: Duration = .milliseconds(2_500)
  /// How often to re-check motion while proximity is clear at the ear but the
  /// phone is still held up; also how soon after a cover its posture is read.
  static let motionPoll: Duration = .milliseconds(100)

  private let motion = CMMotionManager()
  private let clock: any Clock<Duration>
  private let heldUp: (() -> Bool)?
  private let gravitySource: (() -> Gravity?)?
  private let onNote: (String) -> Void
  /// Tests watch motion start and stop here instead of running CoreMotion.
  private let onMotion: ((Bool) -> Void)?
  private let proximity: ProximityMonitoring
  private var holdsProximity = false
  private var observer: (any NSObjectProtocol)?
  private var pending: Task<Void, Never>?
  private var onRaise: (() -> Bool)?
  private var onNear: ((Bool) -> Void)?
  private var onCover: (() -> Void)?
  private var callIsLive: () -> Bool = { false }
  private(set) var isNear = false
  private(set) var isAtEar = false
  private(set) var isMotionOn = false
  /// The sample CoreMotion still holds from before motion last started:
  /// stale, so never read as the current posture.
  private var staleSample: TimeInterval?

  init(
    clock: any Clock<Duration> = ContinuousClock(),
    isHeldUp: (() -> Bool)? = nil,
    gravity: (() -> Gravity?)? = nil,
    onMotion: ((Bool) -> Void)? = nil,
    proximity: ProximityMonitoring? = nil,
    onNote: ((String) -> Void)? = nil
  ) {
    self.clock = clock
    self.heldUp = isHeldUp
    self.gravitySource = gravity
    self.onMotion = onMotion
    self.proximity = proximity ?? .shared
    if let onNote {
      self.onNote = onNote
    } else {
      @Dependency(\.voiceCallLog) var voiceCallLog
      self.onNote = { voiceCallLog.noteCurrent(.marker, $0) }
    }
  }

  /// Whether this phone can do it (simulators and iPads have no proximity sensor).
  static var isSupported: Bool {
    let device = UIDevice.current
    let was = device.isProximityMonitoringEnabled
    device.isProximityMonitoringEnabled = true
    let supported = device.isProximityMonitoringEnabled
    device.isProximityMonitoringEnabled = was
    return supported
  }

  /// `onRaise` reports whether a call took the raise (started, or already
  /// running); one refused (while dictating) doesn't leave the phone at the
  /// ear, so the next raise counts at once. `callIsLive` picks the posture:
  /// starting a call needs `isAtEarPosture`, a call already running moves
  /// to the receiver on the looser `isHeldUp`. `onCover` hears the sensor
  /// covered away from the ear, a call perhaps on its way.
  func start(
    onRaise: @escaping () -> Bool,
    onNear: @escaping (Bool) -> Void,
    callIsLive: @escaping () -> Bool = { false },
    onCover: @escaping () -> Void = {}
  ) {
    guard !holdsProximity else { return }
    self.onRaise = onRaise
    self.onNear = onNear
    self.callIsLive = callIsLive
    self.onCover = onCover
    guard proximity.acquire() else { return }
    holdsProximity = true
    observer = NotificationCenter.default.addObserver(
      forName: UIDevice.proximityStateDidChangeNotification, object: UIDevice.current, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.proximityChanged(near: UIDevice.current.proximityState) }
    }
  }

  func stop() {
    pending?.cancel()
    pending = nil
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    if holdsProximity { proximity.release() }
    holdsProximity = false
    if isAtEar { onNear?(false) }
    isAtEar = false
    isNear = false
    updateMotion()
    onRaise = nil
    onNear = nil
    onCover = nil
    callIsLive = { false }
  }

  func proximityChanged(near: Bool) {
    guard near != isNear else { return }
    isNear = near
    let hadPending = pending != nil
    pending?.cancel()
    pending = nil
    defer { updateMotion() }

    if near {
      if isAtEar {
        if hadPending {
          onNote("Cancelled lower (proximity re-covered at ear)")
        }
        return
      }
      onCover?()
      // Motion starts with the cover, so the posture as it's covered comes
      // from its first samples: covered in a pocket is no raise, even if the
      // phone turns upright before the dwell ends. The dwell's end checks again.
      let clock = clock
      pending = Task { [weak self] in
        try? await clock.sleep(for: Self.motionPoll)
        guard !Task.isCancelled, self?.coveredHeldUp() == true else { return }
        try? await clock.sleep(for: Self.dwell - Self.motionPoll)
        guard !Task.isCancelled else { return }
        self?.completeRaise()
      }
    } else {
      guard isAtEar else { return }
      let clock = clock
      let maxPolls = max(0, Int(((Self.lowerCap - Self.lowerDwell).seconds / Self.motionPoll.seconds).rounded()))
      pending = Task { [weak self] in
        try? await clock.sleep(for: Self.lowerDwell)
        guard !Task.isCancelled else { return }
        var polls = 0
        while polls < maxPolls {
          guard let wait = self?.shouldWaitForLower() else { return }
          if !wait { break }
          polls += 1
          try? await clock.sleep(for: Self.motionPoll)
          guard !Task.isCancelled else { return }
        }
        self?.completeLower(reachedCap: polls >= maxPolls)
      }
    }
  }

  /// Whether the phone was held up as the sensor was covered; if not, the
  /// cover is no raise.
  private func coveredHeldUp() -> Bool {
    guard isNear, !isAtEar else { return false }
    if isHeldUpForRaise { return true }
    pending = nil
    updateMotion()
    return false
  }

  private func completeRaise() {
    pending = nil
    defer { updateMotion() }
    guard isNear, isHeldUpForRaise else { return }
    isAtEar = true
    onNear?(true)
    if onRaise?() != true { isAtEar = false }
  }

  /// Whether the lower poll loop should keep waiting for the phone to be lowered.
  /// Returns `nil` when lowering is no longer applicable (re-covered or already lowered).
  private func shouldWaitForLower() -> Bool? {
    guard !isNear, isAtEar else { return nil }
    return isHeldUpForLower
  }

  private func completeLower(reachedCap: Bool) {
    guard !isNear, isAtEar else { return }
    let cappedWhileHeldUp = reachedCap && isHeldUpForLower
    isAtEar = false
    pending = nil
    defer { updateMotion() }
    let duration = cappedWhileHeldUp ? Self.lowerCap : Self.lowerDwell
    let ms = Int((duration.seconds * 1_000).rounded())
    let reason = cappedWhileHeldUp ? " cap reached" : ", phone lowered"
    onNote("Debounced lower (\(ms) ms clear\(reason))")
    onNear?(false)
  }

  /// To start a call: held up with the screen near vertical
  /// (`isAtEarPosture`), not tipped back to read. A live call keeps the
  /// looser `isHeldUp` for moving to the receiver. No motion data: trust
  /// proximity.
  private var isHeldUpForRaise: Bool {
    if let heldUp { return heldUp() }
    guard let gravity else { return true }
    return callIsLive() ? Self.isHeldUp(gravity: gravity) : Self.isAtEarPosture(gravity: gravity)
  }

  private var gravity: Gravity? {
    if let gravitySource { return gravitySource() }
    guard let sample = motion.deviceMotion, sample.timestamp > staleSample ?? -1 else { return nil }
    return (sample.gravity.x, sample.gravity.y, sample.gravity.z)
  }

  /// Motion runs while a raise or a lower is being decided, or at the ear.
  private func updateMotion() {
    setMotion(isAtEar || pending != nil)
  }

  private func setMotion(_ on: Bool) {
    guard on != isMotionOn else { return }
    isMotionOn = on
    if let onMotion { return onMotion(on) }
    guard motion.isDeviceMotionAvailable else { return }
    if on {
      staleSample = motion.deviceMotion?.timestamp
      motion.deviceMotionUpdateInterval = 0.1
      motion.startDeviceMotionUpdates()
    } else {
      motion.stopDeviceMotionUpdates()
    }
  }

  /// When motion data is unavailable, lowering uses proximity alone (`lowerDwell`
  /// only) rather than spinning indefinitely waiting for motion samples.
  private var isHeldUpForLower: Bool { isHeldUp(defaultWhenMotionUnavailable: false) }

  private func isHeldUp(defaultWhenMotionUnavailable: Bool) -> Bool {
    if let heldUp { return heldUp() }
    guard let gravity else { return defaultWhenMotionUnavailable }
    return Self.isHeldUp(gravity: gravity)
  }

  typealias Gravity = (x: Double, y: Double, z: Double)

  /// Upright or tilted on its side (with the top never pointing down into a
  /// pocket), rather than face up or down on a table. Keeps a call at the ear.
  nonisolated static func isHeldUp(gravity: (x: Double, y: Double, z: Double)) -> Bool {
    abs(gravity.z) < 0.75 && (gravity.y < -0.35 || (abs(gravity.x) > 0.55 && gravity.y < -0.15))
  }

  /// Held up with the screen within about 30° of vertical, as against a
  /// cheek. Reading tips the screen back 40° or more (|z| ≥ 0.65), where a
  /// hand over the sensor isn't a raise.
  nonisolated static func isAtEarPosture(gravity: (x: Double, y: Double, z: Double)) -> Bool {
    abs(gravity.z) < 0.5 && isHeldUp(gravity: gravity)
  }
}

/// One owner for the process-wide `isProximityMonitoringEnabled`: on while
/// any detector holds it, so a screen that stops (a subagent popped) never
/// turns it off under one still listening (its parent).
@MainActor
final class ProximityMonitoring {
  fileprivate static let shared = ProximityMonitoring { on in
    UIDevice.current.isProximityMonitoringEnabled = on
    return UIDevice.current.isProximityMonitoringEnabled
  }

  private let setEnabled: (Bool) -> Bool
  private(set) var holders = 0

  /// `setEnabled` switches the sensor and reports whether it's on now.
  init(setEnabled: @escaping (Bool) -> Bool) {
    self.setEnabled = setEnabled
  }

  /// Turns the sensor on; `false` (and no hold) where there's none.
  func acquire() -> Bool {
    guard setEnabled(true) else { return false }
    holders += 1
    return true
  }

  func release() {
    guard holders > 0 else { return }
    holders -= 1
    if holders == 0 { _ = setEnabled(false) }
  }
}

nonisolated struct RaiseToEarClient: Sendable {
  var isSupported: @MainActor @Sendable () -> Bool
  var monitor: @Sendable (
    _ onRaise: @escaping @MainActor () -> Bool,
    _ onNear: @escaping @MainActor (Bool) -> Void,
    _ callIsLive: @escaping @MainActor () -> Bool,
    _ onCover: @escaping @MainActor () -> Void
  ) async -> Void
}

nonisolated extension RaiseToEarClient: DependencyKey {
  static let liveValue = Self(
    isSupported: { RaiseToEarDetector.isSupported },
    monitor: { onRaise, onNear, callIsLive, onCover in
      let detector = await MainActor.run {
        let detector = RaiseToEarDetector()
        detector.start(onRaise: onRaise, onNear: onNear, callIsLive: callIsLive, onCover: onCover)
        return detector
      }
      await withTaskCancellationHandler {
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
      } onCancel: {
        Task { @MainActor in detector.stop() }
      }
    }
  )
  static let testValue = Self(
    isSupported: { false },
    monitor: { _, _, _, _ in }
  )
}

nonisolated extension DependencyValues {
  var raiseToEar: RaiseToEarClient {
    get { self[RaiseToEarClient.self] }
    set { self[RaiseToEarClient.self] = newValue }
  }
}

/// Holds the latest `VoiceFeature.State.isAtEar` across the async preflight and
/// recent-messages window so `voiceCall.start` reads the current state at the
/// moment the audio session actually starts.
nonisolated final class VoiceAtEarBox: Equatable, Sendable {
  private let value: Mutex<Bool>

  init(_ initial: Bool = false) {
    value = Mutex(initial)
  }

  var current: Bool {
    get { value.withLock { $0 } }
    set { value.withLock { $0 = newValue } }
  }

  static func == (lhs: VoiceAtEarBox, rhs: VoiceAtEarBox) -> Bool { true }
}
