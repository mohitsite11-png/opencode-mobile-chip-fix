import AVFoundation
import Dependencies
import UIKit

/// The session and players Sound Effects go through. Everything but `load`
/// is called under the audio session owner's lock. Faked in tests.
nonisolated protocol SoundEffectsAudio: AnyObject, Sendable {
  /// Reads the sounds into memory. Never touches the audio session.
  func load()
  /// `.ambient`, then active: only right before a permitted play.
  func activate() throws
  /// Inactive with `.notifyOthersOnDeactivation`, so other apps' audio resumes.
  func deactivate() throws
  /// Starts `effect`. `finished` runs once it plays out, never after `stop`.
  func start(_ effect: SoundEffect, volume: Float, finished: @escaping @Sendable () -> Void) -> Bool
  func stop()
}

/// Plays admitted sounds on the idle session and gives it back: activates
/// only while the app is active and no call, dictation or media holds the
/// session, stops at once when one starts, the app leaves, the route changes
/// or an interruption begins, and deactivates as the sound ends.
nonisolated final class SoundEffectsPlayback: SoundEffectOutput, @unchecked Sendable {
  enum StopReason: String, Sendable {
    case holder, background, interruption, route
  }

  private let owner: AudioSessionOwner
  private let audio: any SoundEffectsAudio
  private let perform: @Sendable (@escaping @Sendable () -> Void) -> Void
  /// The sound playing on a session this activated. Under the owner's lock.
  private var playing: Int?
  /// Whether the app is active, from its notifications. Under the owner's lock.
  private var appIsActive: Bool
  private var nextID = 0
  private var observers: [NSObjectProtocol] = []
  private let notifications: NotificationCenter

  /// `perform` runs session work off the caller's thread (synchronous in tests).
  init(
    owner: AudioSessionOwner,
    audio: any SoundEffectsAudio,
    notifications: NotificationCenter = .default,
    appIsActive: Bool,
    perform: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
  ) {
    self.owner = owner
    self.appIsActive = appIsActive
    self.audio = audio
    self.notifications = notifications
    self.perform = perform
    owner.onHolderActivating { [weak self] in self?.stop(.holder) }
    let names: [Notification.Name] = [
      UIApplication.didBecomeActiveNotification,
      UIApplication.willResignActiveNotification,
      UIApplication.didEnterBackgroundNotification,
      AVAudioSession.interruptionNotification,
      AVAudioSession.routeChangeNotification,
    ]
    observers = names.map { name in
      notifications.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
        self?.handle(notification)
      }
    }
  }

  deinit {
    observers.forEach(notifications.removeObserver)
  }

  /// The bundled sounds on the shared session; silent in simulators, which
  /// play through the Mac's speakers, unless `OPENCODE_SIMULATOR_SOUNDS=1`.
  @MainActor static func live() -> any SoundEffectOutput {
#if targetEnvironment(simulator)
    guard ProcessInfo.processInfo.environment["OPENCODE_SIMULATOR_SOUNDS"] == "1" else { return SilentSoundEffects() }
#endif
    @Dependency(\.audioSessionOwner) var owner
    let queue = DispatchQueue(label: "ai.opencode.sound-effects", qos: .userInitiated)
    return SoundEffectsPlayback(
      owner: owner,
      audio: BundledSoundEffectsAudio(),
      appIsActive: UIApplication.shared.applicationState == .active
    ) { queue.async(execute: $0) }
  }

  /// What ends a sound early. Our own category change and port
  /// reconfiguration don't: activating for a sound posts them.
  static func stopReason(for notification: Notification) -> StopReason? {
    switch notification.name {
    case UIApplication.didEnterBackgroundNotification:
      return .background
    case AVAudioSession.interruptionNotification:
      let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
        .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
      return type == .began ? .interruption : nil
    case AVAudioSession.routeChangeNotification:
      let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
        .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
      switch reason {
      case .categoryChange, .routeConfigurationChange: return nil
      default: return .route
      }
    default:
      return nil
    }
  }

  private func handle(_ notification: Notification) {
    switch notification.name {
    case UIApplication.didBecomeActiveNotification:
      owner.withIdleState { _ in appIsActive = true }
    case UIApplication.willResignActiveNotification:
      owner.withIdleState { _ in appIsActive = false }
    default:
      if let reason = Self.stopReason(for: notification) { stop(reason) }
    }
  }

  func prepare() {
    perform { [audio] in audio.load() }
  }

  func play(_ effect: SoundEffect, volume: Float) {
    perform { [self] in
      audio.load()
      // The one eligibility check, under the lock the app's and holders'
      // changes take: a play queued before the app left or a call started
      // finds it out here, never after activating.
      let skipped: String? = owner.withIdleState { isIdle in
        guard appIsActive else { return "inactive" }
        guard isIdle else { return "session_held" }
        if playing != nil {
          audio.stop()
          playing = nil
        }
        do {
          try audio.activate()
        } catch {
          return "activate_failed code=\((error as NSError).code)"
        }
        nextID += 1
        let id = nextID
        let started = audio.start(effect, volume: volume) { [weak self] in
          guard let self else { return }
          perform { self.finish(id) }
        }
        guard started else {
          deactivate()
          return "start_failed"
        }
        playing = id
        return nil
      }
      if let skipped { AppLog.app.debug("sound_effect_skipped \(effect.rawValue) reason=\(skipped)") }
    }
  }

  /// Whether a sound this started is still playing.
  var isPlaying: Bool { owner.withIdleState { _ in playing != nil } }

  private func finish(_ id: Int) {
    owner.withIdleState { isIdle in
      guard playing == id else { return }
      playing = nil
      // A holder that activated since owns the session now.
      if isIdle { deactivate() }
    }
  }

  /// Stops the sound at once. Gives the session back unless a holder is
  /// taking it, or an interruption already took it.
  func stop(_ reason: StopReason) {
    owner.withIdleState { isIdle in
      if reason == .background { appIsActive = false }
      guard playing != nil else { return }
      audio.stop()
      playing = nil
      LabMarks.mark("sound_effect_stopped reason=\(reason.rawValue)")
      if isIdle, reason != .holder, reason != .interruption { deactivate() }
    }
  }

  private func deactivate() {
    do {
      try audio.deactivate()
    } catch {
      AppLog.app.error("Couldn’t release sound effects audio session (\((error as NSError).code))")
    }
  }
}

nonisolated private struct SilentSoundEffects: SoundEffectOutput {
  func prepare() {}
  func play(_ effect: SoundEffect, volume: Float) {}
}

/// The bundled CAFs, read into memory up front. `AVAudioPlayer(data:)`
/// without `prepareToPlay()`: preparing would activate the session.
nonisolated final class BundledSoundEffectsAudio: NSObject, SoundEffectsAudio, AVAudioPlayerDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var players: [SoundEffect: AVAudioPlayer] = [:]
  private var current: (player: AVAudioPlayer, finished: @Sendable () -> Void)?

  func load() {
    lock.withLock {
      guard players.isEmpty else { return }
      for effect in SoundEffect.allCases {
        guard let url = Bundle.main.url(forResource: effect.rawValue, withExtension: "caf") else {
          AppLog.app.error("Missing sound effect \(effect.rawValue)")
          continue
        }
        do {
          let player = try AVAudioPlayer(data: Data(contentsOf: url))
          player.delegate = self
          players[effect] = player
        } catch {
          AppLog.app.error("Couldn’t load sound effect \(effect.rawValue) (\((error as NSError).code))")
        }
      }
    }
  }

  func activate() throws {
    let session = AVAudioSession.sharedInstance()
    if session.category != .ambient { try session.setCategory(.ambient) }
    try session.setActive(true)
  }

  func deactivate() throws {
    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func start(_ effect: SoundEffect, volume: Float, finished: @escaping @Sendable () -> Void) -> Bool {
    lock.withLock {
      guard let player = players[effect] else { return false }
      player.volume = volume
      player.currentTime = 0
      guard player.play() else { return false }
      current = (player, finished)
      return true
    }
  }

  func stop() {
    lock.withLock {
      current?.player.stop()
      current = nil
    }
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    let finished: (@Sendable () -> Void)? = lock.withLock {
      guard let current, current.player === player else { return nil }
      self.current = nil
      return current.finished
    }
    finished?()
  }
}
