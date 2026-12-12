import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct SlowMotionTests {
  @Test func theToggleReturnsToTheLastSlowSpeed() {
    var slowMotion = SlowMotion()
    #expect(slowMotion.scale == 1.0 && !slowMotion.isSlowed)
    slowMotion.toggle()
    #expect(slowMotion.scale == 0.25)
    slowMotion.toggle()
    #expect(slowMotion.scale == 1.0)
    slowMotion.select(0.1)
    slowMotion.select(1.0)
    #expect(slowMotion.lastSlowScale == 0.1)
    slowMotion.toggle()
    #expect(slowMotion.scale == 0.1)
    slowMotion.select(0.49)
    #expect(slowMotion.scale == 0.5 && slowMotion.lastSlowScale == 0.5)
  }

  @Test func labelsReadAsSpeeds() {
    #expect(SlowMotion.scales.map(SlowMotion.label) == ["1×", "0.5×", "0.25×", "0.1×"])
  }

  @MainActor
  @Test func thePanelAndQuickToggleSlowTheAppUntilTuningTurnsOff() async {
    defer { AnimationTimeScale.shared.reset() }
    let played = LockIsolated<[Haptic]>([])
    let tuning = TuningStore(defaults: nil)
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    await store.send(.slowMotionToggled) { $0.slowMotion.select(0.25) }
    #expect(AnimationTimeScale.shared.scale == 0.25)
    #expect(tuning.playgroundStatus.timeScale == 0.25)
    await store.send(.slowMotionSelected(0.1)) { $0.slowMotion.select(0.1) }
    #expect(AnimationTimeScale.shared.scale == 0.1)
    // The same speed again changes nothing and plays nothing.
    await store.send(.slowMotionSelected(0.1))
    await store.send(.slowMotionToggled) { $0.slowMotion.select(1.0) }
    #expect(AnimationTimeScale.shared.scale == 1.0)
    await store.send(.slowMotionToggled) { $0.slowMotion.select(0.1) }
    #expect(played.value == [.selection, .selection, .selection, .selection])
    await store.send(.turnOffTapped) {
      $0.$enabled.withLock { $0 = false }
      $0.slowMotion.select(1.0)
    }
    #expect(AnimationTimeScale.shared.scale == 1.0)
  }

  @MainActor
  @Test func theMacsSpeedShowsInThePanel() async {
    defer { AnimationTimeScale.shared.reset() }
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = TuningStore(defaults: nil)
    }
    await store.send(.remote(.message(.slowmo(0.5)))) { $0.slowMotion.select(0.5) }
  }
}
