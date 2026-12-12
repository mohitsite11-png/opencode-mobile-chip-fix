import Dependencies
import Foundation
import Synchronization

/// Shared activation, not exclusive ownership. Only the last holder releases
/// the session. Admission, recovery and release serialize the OS call too.
nonisolated final class AudioSessionOwner: @unchecked Sendable {
  fileprivate static let shared = AudioSessionOwner()
  private let lock = NSRecursiveLock()
  private var nextID = 0
  private var live: Set<Int> = []
  // Activation attempts retain teardown responsibility even if the OS throws.
  private var active: Set<Int> = []
  private var ready: Set<Int> = []
  /// Runs a failed deactivation's retry later, off the caller's thread.
  private let schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

  /// Delays before each retry of a deactivation iOS refused (`isBusy`, while
  /// a player or the haptic engine still runs on the session). A session
  /// left active in play-and-record mutes the app's haptics until reboot.
  static let retryDelays: [Duration] = [.milliseconds(500), .milliseconds(1500), .seconds(4)]

  init(schedule: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = AudioSessionOwner.dispatch) {
    self.schedule = schedule
  }

  @Sendable static func dispatch(after delay: Duration, _ work: @escaping @Sendable () -> Void) {
    let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: work)
  }

  var activeCount: Int { lock.withLock { active.count } }

  /// Runs `body` under the lock with whether no holder has the session (no
  /// call, dictation or media), so none activates midway. For sounds that
  /// borrow the idle session (Sound Effects).
  func withIdleState<T>(_ body: (_ isIdle: Bool) -> T) -> T {
    lock.withLock { body(active.isEmpty) }
  }

  /// Stops a borrowed sound as a holder activates, under the lock and before
  /// the holder touches the session.
  private var borrowerStop: (@Sendable () -> Void)?

  func onHolderActivating(_ stop: @escaping @Sendable () -> Void) {
    lock.withLock { borrowerStop = stop }
  }

  /// Creation does not activate or supersede anything. Releasing before
  /// activation permanently cancels admission. A `deactivate` that throws is
  /// retried while nothing else has activated since.
  func holder(deactivate: @escaping @Sendable () throws -> Void) -> Holder {
    lock.withLock {
      nextID += 1
      live.insert(nextID)
      return Holder(owner: self, id: nextID, deactivate: deactivate)
    }
  }

  /// Bumped by every activation: a retry still pending after one stands down.
  private var epoch = 0

  /// Deactivates as the last holder leaves. Under the lock.
  private func deactivate(_ body: @escaping @Sendable () throws -> Void, attempt: Int = 0) -> Bool {
    do {
      try body()
      if attempt > 0 { AppLog.voice.notice("Released audio session on retry \(attempt)") }
      return true
    } catch {
      let code = (error as NSError).code
      LabMarks.mark("audio_session_deactivate_failed attempt=\(attempt) code=\(code)")
      guard attempt < Self.retryDelays.count else {
        AppLog.voice.error("Couldn’t release audio session after \(attempt) retries (\(code))")
        return false
      }
      AppLog.voice.error("Couldn’t release audio session (\(code)), retry \(attempt + 1)")
      let epoch = epoch
      schedule(Self.retryDelays[attempt]) { [weak self] in
        guard let self else { return }
        lock.withLock {
          guard self.epoch == epoch, active.isEmpty else { return }
          _ = deactivate(body, attempt: attempt + 1)
        }
      }
      return false
    }
  }

  nonisolated final class Holder: Sendable {
    private let owner: AudioSessionOwner
    private let id: Int
    private let deactivate: @Sendable () throws -> Void

    fileprivate init(owner: AudioSessionOwner, id: Int, deactivate: @escaping @Sendable () throws -> Void) {
      self.owner = owner
      self.id = id
      self.deactivate = deactivate
    }

    /// Failure keeps teardown responsibility and permits another attempt.
    /// Only release ends ownership; a successful activation permits engine starts.
    func activate(_ body: () throws -> Void) throws {
      try Task.checkCancellation()
      try owner.lock.withLock {
        guard owner.live.contains(id) else { throw CancellationError() }
        owner.borrowerStop?()
        owner.active.insert(id)
        owner.ready.remove(id)
        owner.epoch += 1
        try body()
        try Task.checkCancellation()
        guard owner.live.contains(id) else { throw CancellationError() }
        owner.ready.insert(id)
      }
    }

    /// An OS interruption invalidates activation, not ownership.
    func invalidateActivation() {
      owner.lock.withLock { _ = owner.ready.remove(id) }
    }

    /// Serialize an engine start with release so it cannot implicitly activate
    /// a session after its holder has gone away or reactivation has failed.
    func withActive(_ body: () throws -> Void) throws {
      try Task.checkCancellation()
      try owner.lock.withLock {
        guard owner.live.contains(id), owner.ready.contains(id) else { throw CancellationError() }
        try body()
      }
    }

    /// Ends admission without touching the OS session: later activations and
    /// engine starts throw, and `release` still deactivates. For a hang-up
    /// that lands while another thread configures the engine: deactivating
    /// alongside AVFAudio's engine setup deadlocked audiomxd, which iOS then
    /// killed with the app.
    func withdraw() {
      owner.lock.withLock {
        owner.live.remove(id)
        owner.ready.remove(id)
      }
    }

    /// Whether this was the last holder and the session deactivated. A
    /// refused deactivation returns false and retries in the background.
    @discardableResult
    func release() -> Bool {
      owner.lock.withLock {
        owner.live.remove(id)
        owner.ready.remove(id)
        guard owner.active.remove(id) != nil, owner.active.isEmpty else { return false }
        return owner.deactivate(deactivate)
      }
    }

    deinit { release() }
  }
}

/// Press/cue identity is separate from activation. It cancels a hang-up tail
/// or dictation hold, but cannot revoke a running call's holder.
nonisolated enum AudioSessionGeneration {
  private struct State {
    var value = 0
    var onNext: (@Sendable () -> Void)?
  }
  private static let state = Mutex(State())
  static var value: Int { state.withLock { $0.value } }
  static func bump() -> Int {
    let (value, cancel) = state.withLock {
      $0.value += 1
      let cancel = $0.onNext
      $0.onNext = nil
      return ($0.value, cancel)
    }
    cancel?()
    return value
  }
  static func onNext(after generation: Int, _ cancel: @escaping @Sendable () -> Void) {
    let now = state.withLock {
      guard $0.value == generation else { return true }
      $0.onNext = cancel
      return false
    }
    if now { cancel() }
  }
}

nonisolated extension AudioSessionOwner: DependencyKey {
  static var liveValue: AudioSessionOwner { shared }
  static var testValue: AudioSessionOwner { AudioSessionOwner() }
}

nonisolated extension DependencyValues {
  var audioSessionOwner: AudioSessionOwner {
    get { self[AudioSessionOwner.self] }
    set { self[AudioSessionOwner.self] = newValue }
  }
}
