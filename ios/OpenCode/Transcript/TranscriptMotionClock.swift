import ComposableArchitecture
import QuartzCore

nonisolated struct TranscriptMotionClock: Sendable {
  var now: @Sendable () -> CFTimeInterval = { AnimationTimeScale.shared.now() }
  var schedulesDisplayLink: @Sendable () -> Bool = { true }
}

nonisolated extension TranscriptMotionClock: DependencyKey {
  static let liveValue = Self()
  static let testValue = Self()
}

extension DependencyValues {
  nonisolated var transcriptMotionClock: TranscriptMotionClock {
    get { self[TranscriptMotionClock.self] }
    set { self[TranscriptMotionClock.self] = newValue }
  }
}
