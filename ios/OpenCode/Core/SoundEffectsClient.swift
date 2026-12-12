import ComposableArchitecture
import Sharing
import UIKit

/// The in-app sounds of Sound Effects (experimental, OC-588, D-142 Soft
/// Glass): Breath Ping's soft sines with air, in G major like the call cues,
/// bundled as CAFs in `Core/Sounds` (`scripts/render-sound-effects.mjs`).
/// Each plays with its haptic, on the same reducer path; a sound never
/// carries meaning on its own.
nonisolated enum SoundEffect: String, CaseIterable, Sendable {
  /// A reply finished in another session (an In-App Notice). B4 + G5.
  case replyDone
  /// A pending request docked or arrived in a notice. D5 → A5.
  case needsInput
  /// Catch Up's last card cleared. A G arpeggio.
  case catchUpDone
  /// A send failed after it left the composer. B♭4 → G4.
  case error
  /// A message went. Off unless Send Sound is on.
  case send

  /// A more urgent sound plays inside another's burst; an equal or lesser one doesn't.
  var priority: Int {
    switch self {
    case .send: 0
    case .replyDone: 1
    case .catchUpDone: 2
    case .error: 3
    case .needsInput: 4
    }
  }
}

/// Plays the vocabulary from reducers, beside `haptics.play`. Reducers decide
/// the event (Sound Effects on, no call); the live client adds the volume and
/// one sound per burst, and playback what only the moment of playing knows:
/// the app active, no call, dictation or media holding the audio session.
nonisolated struct SoundEffectsClient: Sendable {
  var play: @MainActor @Sendable (SoundEffect) -> Void = { _ in }
  /// Loads every sound so the first plays without delay.
  var prepare: @MainActor @Sendable () -> Void = {}
}

nonisolated extension SoundEffectsClient: DependencyKey {
  static let liveValue = Self(
    play: { LiveSoundEffects.shared.play($0) },
    prepare: { LiveSoundEffects.shared.prepare() }
  )

  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var soundEffects: SoundEffectsClient {
    get { self[SoundEffectsClient.self] }
    set { self[SoundEffectsClient.self] = newValue }
  }
}

extension SharedKey where Self == AppStorageKey<Double>.Default {
  /// Settings › Experimental › Sound Effects › Volume, 0–1 of the rendered level.
  nonisolated static var soundEffectsVolume: Self {
    Self[.appStorage("sound-effects-volume"), default: 1]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Settings › Experimental › Sound Effects › Send Sound. Off: the `.tap` already answers the finger.
  nonisolated static var soundEffectsSend: Self {
    Self[.appStorage("sound-effects-send"), default: false]
  }
}

/// One sound per burst: inside `window` of the last sound, only a more
/// urgent one plays (a request over a reply, never two replies).
nonisolated struct SoundEffectThrottle: Equatable, Sendable {
  static let window: Duration = .seconds(1)
  private var last: SoundEffect?
  private var lastAt: ContinuousClock.Instant?

  mutating func admits(_ effect: SoundEffect, at now: ContinuousClock.Instant) -> Bool {
    if let last, let lastAt, now - lastAt < Self.window, effect.priority <= last.priority { return false }
    last = effect
    lastAt = now
    return true
  }
}

/// Where admitted sounds go: the bundled players, or a recorder in tests.
nonisolated protocol SoundEffectOutput: Sendable {
  func prepare()
  func play(_ effect: SoundEffect, volume: Float)
}

/// The gate in front of the players: the volume and the throttle. Whether
/// the app is active and the session free is checked once, as the sound
/// starts (`SoundEffectsPlayback`). Silent-switch and mixing are `.ambient`'s.
@MainActor
final class LiveSoundEffects {
  fileprivate static let shared = LiveSoundEffects()

  private let now: @MainActor () -> ContinuousClock.Instant
  private let volume: @MainActor () -> Double
  private let output: any SoundEffectOutput
  private var throttle = SoundEffectThrottle()

  init(
    now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
    volume: @escaping @MainActor () -> Double = {
      @Shared(.soundEffectsVolume) var volume
      return volume
    },
    output: (any SoundEffectOutput)? = nil
  ) {
    self.now = now
    self.volume = volume
    self.output = output ?? SoundEffectsPlayback.live()
  }

  func prepare() {
    output.prepare()
  }

  /// Whether `effect` went to the players. Never at zero volume or inside a
  /// burst; the players then skip it unless the app is active and no call,
  /// dictation or media holds the session.
  @discardableResult
  func play(_ effect: SoundEffect) -> Bool {
    let level = min(1, max(0, volume()))
    guard level > 0, throttle.admits(effect, at: now()) else { return false }
    LabMarks.mark("sound_effect_\(effect.rawValue)")
    output.play(effect, volume: Float(level))
    return true
  }
}
