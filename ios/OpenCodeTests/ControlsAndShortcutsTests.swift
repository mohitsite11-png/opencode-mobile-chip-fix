import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Settings › Controls & Shortcuts: the sample Live Activity starts, ends
/// itself after a minute, and ends on End Sample, on its own Stop, or when
/// the page goes; Notification Settings opens iOS Settings quietly.
@MainActor
struct ControlsAndShortcutsTests {
  typealias Feature = ControlsAndShortcutsFeature

  private let t0 = Date(timeIntervalSince1970: 5_000)

  private func makeStore(
    clock: TestClock<Duration> = TestClock(),
    shows: Bool = true,
    log: LockIsolated<[String]>,
    haptics: LockIsolated<[Haptic]> = LockIsolated([]),
    commands: AsyncStream<DictationCommand> = AsyncStream { $0.finish() }
  ) -> TestStoreOf<Feature> {
    TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = t0
      $0.haptics.play = { haptic in haptics.withValue { $0.append(haptic) } }
      $0.dictationLiveActivity.showSample = { [t0] content in
        #expect(content == .init(title: Feature.sampleTitle, startedAt: t0))
        log.withValue { $0.append("show") }
        return shows
      }
      $0.dictationLiveActivity.endSample = { log.withValue { $0.append("end") } }
      $0.dictationLiveActivity.update = { _, _ in Issue.record("the sample never drives a recording's activity") }
      $0.dictationLiveActivity.commands = { commands }
    }
  }

  @Test func theSampleEndsItselfAfterAMinute() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let haptics = LockIsolated<[Haptic]>([])
    let store = makeStore(clock: clock, log: log, haptics: haptics)

    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(true)) { $0.sample = .showing }
    await clock.advance(by: .seconds(59))
    #expect(log.value == ["show"])
    await clock.advance(by: .seconds(1))
    await store.receive(.sampleEnded) { $0.sample = .idle }
    await store.finish()
    #expect(log.value == ["show", "end"])
    #expect(haptics.value == [.tap])
  }

  @Test func endSampleEndsItAtOnceAndStopsTheTimer() async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let haptics = LockIsolated<[Haptic]>([])
    let store = makeStore(clock: clock, log: log, haptics: haptics)

    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(true)) { $0.sample = .showing }
    await store.send(.endSampleTapped) { $0.sample = .idle }
    await clock.advance(by: .seconds(120))
    await store.finish()
    #expect(log.value == ["show", "end"])
    #expect(haptics.value == [.tap, .cancel])
  }

  @Test func stopOnTheActivityEndsTheSample() async {
    let log = LockIsolated<[String]>([])
    let (commands, tap) = AsyncStream<DictationCommand>.makeStream()
    let store = makeStore(log: log, commands: commands)

    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(true)) { $0.sample = .showing }
    tap.yield(.stop)
    await store.receive(.sampleEnded) { $0.sample = .idle }
    await store.finish()
    #expect(log.value == ["show", "end"])
  }

  @Test func leavingThePageEndsTheSample() async {
    let log = LockIsolated<[String]>([])
    let store = makeStore(log: log)

    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(true)) { $0.sample = .showing }
    await store.send(.disappeared) { $0.sample = .idle }
    await store.finish()
    #expect(log.value == ["show", "end"])

    // Nothing showing: leaving ends nothing.
    await store.send(.disappeared)
    #expect(log.value == ["show", "end"])
  }

  @Test func aSampleThatCouldntStartSaysSoAndCanBeTriedAgain() async {
    let log = LockIsolated<[String]>([])
    let haptics = LockIsolated<[Haptic]>([])
    let store = makeStore(shows: false, log: log, haptics: haptics)

    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(false)) { $0.sample = .failed }
    await store.send(.showSampleTapped) { $0.sample = .starting }
    await store.receive(.sampleStarted(false)) { $0.sample = .failed }
    #expect(log.value == ["show", "show"])
    #expect(haptics.value == [.tap, .error, .tap, .error])
  }

  @Test func liveActivitiesTurnedOffInSettingsOfferNoSample() async {
    let log = LockIsolated<[String]>([])
    let (enablement, change) = AsyncStream<Bool>.makeStream()
    let store = makeStore(log: log)
    store.dependencies.dictationLiveActivity.enablement = { enablement }

    let task = await store.send(.task)
    change.yield(false)
    await store.receive(.liveActivitiesEnabledChanged(false)) { $0.liveActivitiesEnabled = false }
    await store.send(.showSampleTapped)
    change.yield(true)
    await store.receive(.liveActivitiesEnabledChanged(true)) { $0.liveActivitiesEnabled = true }
    await task.cancel()
    #expect(log.value.isEmpty)
  }

  @Test func notificationSettingsOpensIOSSettingsQuietly() async {
    let log = LockIsolated<[String]>([])
    let haptics = LockIsolated<[Haptic]>([])
    let opened = LockIsolated(0)
    let store = makeStore(log: log, haptics: haptics)
    store.dependencies.notificationPermission.openSettings = {
      opened.withValue { $0 += 1 }
      return true
    }

    await store.send(.notificationSettingsTapped)
    await store.finish()
    #expect(opened.value == 1)
    #expect(haptics.value.isEmpty, "navigation stays quiet")
  }

  /// The page lists the controls the widget bundle ships, from the copy the
  /// controls themselves use.
  @Test func thePageListsEveryControl() {
    #expect(OpenCodeControlInfo.all.map(\.id).sorted() == [
      OpenCodeControlKind.newSession, OpenCodeControlKind.openSession, OpenCodeControlKind.startCall,
    ].sorted())
  }
}
