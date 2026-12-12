import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct ScreenAwakeTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_voice", title: "Fix flaky upload test", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  private func makeStore(_ calls: LockIsolated<[Bool]>, clock: TestClock<Duration>) -> TestStoreOf<AppFeature> {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    var app = AppFeature.State()
    app.connection = .connected
    app.home = home
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = clock
      $0.voiceCall.setMuted = { _ in }
      $0.voiceCall.end = {}
      $0.screenAwake.set = { awake in calls.withValue { $0.append(awake) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func voice(_ store: TestStoreOf<AppFeature>, _ action: VoiceFeature.Action) async {
    await store.send(.home(.sessionDetail(.presented(.voice(.presented(action))))))
  }

  /// Settles actions the effects sent back, then reads what the screen was told.
  private func settled(_ store: TestStoreOf<AppFeature>, _ calls: LockIsolated<[Bool]>) async -> [Bool] {
    await store.skipReceivedActions(strict: false)
    return calls.value
  }

  @Test func theScreenStaysAwakeFromConnectingUntilHangUp() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .connecting)
    #expect(await settled(store, calls) == [true], "Connecting already keeps it awake")

    await voice(store, .callEvent(.connected))
    await voice(store, .muteTapped)
    #expect(await settled(store, calls) == [true], "Nothing else in the call touches it")

    await voice(store, .endTapped)
    #expect(store.state.home?.sessionDetail?.voice?.phase == .ended)
    #expect(await settled(store, calls) == [true, false], "Hanging up lets it sleep while the bar sweeps out")
    await clock.advance(by: .seconds(DotScopeSimulation.exitDuration))
    #expect(await settled(store, calls) == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func theBackgroundLetsTheScreenSleepAndReturningKeepsItAwake() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await store.send(.foregroundChanged(false))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .live, "The call carries on in the background")
    #expect(await settled(store, calls) == [true, false])

    await store.send(.foregroundChanged(true))
    #expect(await settled(store, calls) == [true, false, true])

    // A call that ends in the background never turns it on.
    await store.send(.foregroundChanged(false))
    await voice(store, .endTapped)
    await store.send(.foregroundChanged(true))
    #expect(await settled(store, calls) == [true, false, true, false])
    await store.skipInFlightEffects()
  }

  /// A call that fails as it starts (no API key) turns the screen on and
  /// straight off again, in that order, with nothing left on.
  @Test func aCallThatFailsAsItStartsLeavesTheScreenFreeToSleep() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(calls, clock: TestClock())

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    #expect(calls.value == [true])
    await voice(store, .start)
    #expect(store.state.home?.sessionDetail?.voice?.phase == .failed("Add your OpenAI API key in Settings to use Voice."))
    #expect(calls.value == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func aFailedCallLetsTheScreenSleep() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await voice(store, .callEvent(.serviceError("The connection closed")))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .failed("The connection closed"))
    #expect(await settled(store, calls) == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func leavingHomeMidCallLetsTheScreenSleep() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await store.send(.pairingCodeScanned("not a pairing code"))
    #expect(store.state.home == nil)
    #expect(await settled(store, calls) == [true, false])
  }
}
