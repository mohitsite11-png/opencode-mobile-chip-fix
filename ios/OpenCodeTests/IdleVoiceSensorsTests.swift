import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Between calls, Raise to Talk's motion sensors and the GPT-Live warm-up
/// do no work on an idle session: motion runs only from the proximity
/// sensor covered until the raise is decided (or at the ear), proximity
/// monitoring has one owner across screens, and warming stops a minute
/// after anyone could be heading for a call.
@MainActor
struct IdleVoiceSensorsTests {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: "ses_idle", title: "Idle", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  final class Probe {
    var motion: [Bool] = []
    var raises = 0
    var covers = 0
    var near: [Bool] = []
    var proximity: [Bool] = []
  }

  func detector(
    _ probe: Probe, clock: TestClock<Duration>, heldUp: @escaping () -> Bool = { true },
    takesRaise: Bool = true, proximity: ProximityMonitoring? = nil
  ) -> RaiseToEarDetector {
    let monitoring = proximity ?? ProximityMonitoring { on in probe.proximity.append(on); return true }
    let detector = RaiseToEarDetector(
      clock: clock, isHeldUp: heldUp, onMotion: { probe.motion.append($0) }, proximity: monitoring, onNote: { _ in }
    )
    detector.start(
      onRaise: { probe.raises += 1; return takesRaise },
      onNear: { probe.near.append($0) },
      onCover: { probe.covers += 1 }
    )
    return detector
  }

  @Test func motionStaysOffWhileTheSensorIsClear() async {
    let probe = Probe()
    let clock = TestClock()
    let detector = detector(probe, clock: clock)
    await clock.advance(by: .seconds(3_600))
    #expect(probe.motion.isEmpty, "An hour on an idle session reads no motion")
    #expect(probe.proximity == [true], "Proximity is the trigger and stays on")
    detector.stop()
    #expect(probe.motion.isEmpty)
    #expect(probe.proximity == [true, false])
  }

  @Test func motionRunsFromCoverThroughTheEarAndStopsOnceLowered() async {
    let probe = Probe()
    let clock = TestClock()
    let heldUp = LockIsolated(true)
    let detector = detector(probe, clock: clock, heldUp: { heldUp.value })

    detector.proximityChanged(near: true)
    #expect(probe.motion == [true], "Starts with the cover, ahead of the dwell's posture check")
    #expect(probe.covers == 1)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(probe.raises == 1)
    #expect(probe.near == [true])
    #expect(probe.motion == [true], "Stays on at the ear, for the lower's posture")

    heldUp.setValue(false)
    detector.proximityChanged(near: false)
    await clock.advance(by: RaiseToEarDetector.lowerDwell)
    #expect(probe.near == [true, false])
    #expect(probe.motion == [true, false], "Off once lowered")
    detector.stop()
    #expect(probe.motion == [true, false])
  }

  @Test func aBriefCoverOrARefusedRaiseTurnsMotionStraightOff() async {
    let probe = Probe()
    let clock = TestClock()
    let detector = detector(probe, clock: clock, takesRaise: false)

    detector.proximityChanged(near: true)
    await clock.advance(by: .milliseconds(400))
    detector.proximityChanged(near: false)
    #expect(probe.raises == 0)
    #expect(probe.motion == [true, false])

    // Refused (dictating): not at the ear, so nothing left to decide.
    detector.proximityChanged(near: true)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(probe.raises == 1)
    #expect(probe.motion == [true, false, true, false])
    #expect(detector.isNear && !detector.isAtEar)
    detector.stop()
  }

  @Test func aCoverLyingFlatTurnsMotionOffAfterTheDwell() async {
    let probe = Probe()
    let clock = TestClock()
    let heldUp = LockIsolated(true)
    let detector = detector(probe, clock: clock, heldUp: { heldUp.value })
    // No posture yet when the sensor's covered (motion just started, so it
    // trusts proximity); flat by the time the dwell ends.
    detector.proximityChanged(near: true)
    heldUp.setValue(false)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(probe.raises == 0, "Flat on a table is no raise")
    #expect(probe.motion == [true, false])
    detector.stop()
  }

  @Test func coveringTheSensorAwayFromTheEarNudgesWarming() async {
    let probe = Probe()
    let clock = TestClock()
    let detector = detector(probe, clock: clock)
    detector.proximityChanged(near: true)
    #expect(probe.covers == 1)
    await clock.advance(by: RaiseToEarDetector.dwell)
    #expect(probe.raises == 1)
    // At the ear, a re-cover is no new intent.
    detector.proximityChanged(near: false)
    detector.proximityChanged(near: true)
    #expect(probe.covers == 1)
    detector.stop()
  }

  @Test func poppingAScreenLeavesProximityOnForTheOneStillListening() {
    let probe = Probe()
    let clock = TestClock()
    let monitoring = ProximityMonitoring { on in probe.proximity.append(on); return on }
    let parent = detector(probe, clock: clock, proximity: monitoring)
    let child = detector(probe, clock: clock, proximity: monitoring)
    #expect(monitoring.holders == 2)
    child.stop()
    #expect(monitoring.holders == 1)
    #expect(probe.proximity.last == true, "The parent still listens")
    parent.stop()
    #expect(monitoring.holders == 0)
    #expect(probe.proximity.last == false)
    // A second stop holds nothing to release.
    parent.stop()
    #expect(monitoring.holders == 0)
  }

  @Test func noSensorHoldsNothing() {
    let probe = Probe()
    let monitoring = ProximityMonitoring { _ in false }
    let detector = detector(probe, clock: TestClock(), proximity: monitoring)
    #expect(monitoring.holders == 0)
    detector.stop()
    #expect(monitoring.holders == 0)
  }

  // MARK: Warming

  @Test func aWarmWindowWarmsSixTimesAndThenNothing() async {
    let clock = TestClock()
    let warms = LockIsolated(0)
    let task = Task { await LiveSocketWarmer.warmWindow(clock: clock) { warms.withValue { $0 += 1 } } }
    await clock.advance(by: .seconds(120))
    await task.value
    // Was every 10 s for as long as the screen was up: 12 in two minutes.
    #expect(warms.value == 6)
    await clock.advance(by: .seconds(3_600))
    #expect(warms.value == 6)
  }

  @Test func aCancelledWindowStopsWarming() async {
    let clock = TestClock()
    let warms = LockIsolated(0)
    let task = Task { await LiveSocketWarmer.warmWindow(clock: clock) { warms.withValue { $0 += 1 } } }
    await clock.advance(by: .seconds(25))
    task.cancel()
    await task.value
    await clock.advance(by: .seconds(120))
    #expect(warms.value == 3)
  }

  @Test func webRTCWarmUpsCloseTogetherSendOneRequest() {
    let requests = LockIsolated<[String]>([])
    let warmer = LiveSocketWarmer(warmRTC: { key in requests.withValue { $0.append(key) } })
    let start = Date(timeIntervalSince1970: 1_000)
    withDependencies { $0.liveTransportChoice = LiveTransportChoice() } operation: {
      warmer.warm(apiKey: "k", now: start)
      // Another screen, a nudge, the call itself: the connection is still open.
      warmer.warm(apiKey: "k", now: start.addingTimeInterval(1))
      warmer.warm(apiKey: "k", now: start.addingTimeInterval(4))
      #expect(requests.value == ["k"])
      warmer.warm(apiKey: "k", now: start.addingTimeInterval(LiveSocketWarmer.maxAge / 2))
      warmer.warm(apiKey: "other", now: start.addingTimeInterval(LiveSocketWarmer.maxAge / 2 + 1))
    }
    #expect(requests.value == ["k", "k", "other"])
  }

  // MARK: Reducer

  @Test func aCoveredScreenStartsNoCallFromTheEar() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    state.isCovered = true
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.raisedToEar)
    #expect(store.state.voice == nil)
  }

  @Test func startingAPhoneKeyCallWarmsItsConnectionOnce() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    // A draft with no project: the tap opens the project picker, so no call
    // runs, but the connection still warms for the call that follows.
    let state = SessionFeature.State(server: server, draftProject: nil, projects: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = " sk-test " }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    #expect(state.voiceRoute.warmsPhoneConnection)
    let warms = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.liveSocketWarmer.warm = { key in warms.withValue { $0.append(key) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceTapped)
    await store.finish()
    #expect(warms.value == ["sk-test"])
  }
}
