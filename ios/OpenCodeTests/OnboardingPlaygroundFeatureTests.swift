import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The Onboarding Playground (OC-351, D-72): every phase, interruptions,
/// the simulated server's failures and Replay, and that nothing in it
/// reaches a server, the saved servers or the keychain.
@MainActor
struct OnboardingPlaygroundFeatureTests {
  typealias Feature = OnboardingPlaygroundFeature

  /// Every way out of the sandbox, recorded so a test can prove none was taken.
  final class Escapes: Sendable {
    let calls = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    let dismissals = LockIsolated(0)
  }

  private func makeStore(
    _ state: Feature.State = Feature.State(),
    clock: TestClock<Duration>,
    escapes: Escapes,
    camera: Bool = false
  ) -> TestStoreOf<Feature> {
    TestStore(initialState: state) {
      Feature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(escapes.haptics)
      $0.onboardingCamera.isAuthorized = { camera }
      $0.dismiss = DismissEffect { escapes.dismissals.withValue { $0 += 1 } }
      $0.keychainStorage = .inMemory()
      let calls = escapes.calls
      @Sendable func record(_ call: String) { calls.withValue { $0.append(call) } }
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in
        record("redeemPairing")
        throw OpenCodeClientError(message: "sandbox")
      }
      $0.openCodeClient.health = { _ in record("health") }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        record("homeSnapshot")
        throw OpenCodeClientError(message: "sandbox")
      }
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
        record("createSession")
        throw OpenCodeClientError(message: "sandbox")
      }
    }
  }

  @Test func theFlowEarnsOneHeartbeatOnTheServersReply() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes, camera: true)

    await store.send(.task) { $0.cameraFeed = .live }
    await store.send(.getStartedTapped) { $0.phase = .story }
    await store.send(.connectTapped) { $0.phase = .camera }
    await store.send(.sampleCodeTapped) { $0.phase = .waiting }
    // Waiting stays quiet: no heartbeat until the server answers.
    await clock.advance(by: .milliseconds(1400))
    await clock.advance(by: .milliseconds(100))
    await store.receive(\.serverReplied) {
      $0.phase = .connected
      $0.heartbeats = 1
    }
    await store.send(.startSessionTapped) { $0.phase = .session }
    await store.send(.backTapped) { $0.phase = .connected }

    #expect(escapes.haptics.value == ["tap", "tap", "tap", "success", "tap"])
    #expect(escapes.calls.value.isEmpty)
  }

  @Test func aRealPairingCodeStaysInTheSandbox() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(Feature.State(phase: .camera), clock: clock, escapes: escapes)

    await store.send(.codeScanned("https://box.example/auth/connect/Ab3_x-9Q")) { $0.phase = .waiting }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.serverReplied) {
      $0.phase = .connected
      $0.heartbeats = 1
    }
    await store.send(.startSessionTapped) { $0.phase = .session }

    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    #expect(savedServer == nil)
    #expect(savedServers.isEmpty)
    #expect(escapes.calls.value.isEmpty, "The playground never redeems, connects or creates a session")
    // A code the camera reads again while waiting is ignored.
    await store.send(.codeScanned("https://box.example/auth/connect/Ab3_x-9Q"))
  }

  @Test func aCodeThatIsntAPairingCodeFailsAsAWrongCode() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(Feature.State(phase: .camera), clock: clock, escapes: escapes)

    await store.send(.codeScanned("https://example.com/menu")) { $0.phase = .waiting }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.pairingFailed) {
      $0.phase = .failed
      $0.failedWith = .wrongCode
    }
    #expect(escapes.haptics.value == ["error"])

    await store.send(.scanAgainTapped) { $0.phase = .camera }
    #expect(escapes.haptics.value == ["error", "tap"])
  }

  @Test func theFailureSwitchTurnsTheReplyDownAfterTheChosenLatency() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes)

    await store.send(.failureChanged(.unreachable)) { $0.failure = .unreachable }
    await store.send(.latencyChanged(.slow)) { $0.latency = .slow }
    await store.send(.latencyChanged(.slow))
    await store.send(.controlTapped(.scan)) { $0.phase = .waiting }
    await clock.advance(by: .milliseconds(4900))
    await clock.advance(by: .milliseconds(100))
    await store.receive(\.pairingFailed) {
      $0.phase = .failed
      $0.failedWith = .unreachable
    }

    // Try Again asks the same simulated server, which still turns it down.
    await store.send(.tryAgainTapped) { $0.phase = .waiting }
    await store.send(.failureChanged(nil)) { $0.failure = nil }
    await clock.advance(by: .seconds(5))
    await store.receive(\.pairingFailed) { $0.phase = .failed }

    #expect(escapes.haptics.value == ["selection", "selection", "tap", "error", "tap", "selection", "error"])
  }

  @Test func everyPhaseButtonInterruptsAPendingReply() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes)

    await store.send(.controlTapped(.scan)) { $0.phase = .waiting }
    await clock.advance(by: .seconds(1))
    // Back to the welcome mid-wait: the reply never arrives.
    await store.send(.controlTapped(.welcome)) { $0.phase = .welcome }
    await clock.advance(by: .seconds(5))

    await store.send(.controlTapped(.scan)) { $0.phase = .waiting }
    // Reply now: the heartbeat comes at once and the timer's reply is dropped.
    await store.send(.controlTapped(.reply)) {
      $0.phase = .connected
      $0.heartbeats = 1
    }
    await clock.advance(by: .seconds(5))

    await store.send(.controlTapped(.scan)) { $0.phase = .waiting }
    await store.send(.cancelTapped) { $0.phase = .camera }
    await clock.advance(by: .seconds(5))

    await store.send(.controlTapped(.firstSession)) { $0.phase = .session }
    await store.send(.controlTapped(.fail)) {
      $0.phase = .failed
      $0.failedWith = .unreachable
    }
    await store.send(.controlTapped(.story)) { $0.phase = .story }
    await store.send(.controlTapped(.camera)) { $0.phase = .camera }

    #expect(escapes.haptics.value == ["tap", "tap", "tap", "success", "tap", "cancel", "tap", "error", "tap", "tap"])
  }

  @Test func buttonsForAnotherPageDoNothing() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes)

    await store.send(.connectTapped)
    await store.send(.sampleCodeTapped)
    await store.send(.cancelTapped)
    await store.send(.tryAgainTapped)
    await store.send(.startSessionTapped)
    await store.send(.backTapped)
    await store.send(.serverReplied)
    await store.send(.pairingFailed(.wrongCode))
    await store.send(.replayStepped)
    #expect(escapes.haptics.value.isEmpty)
  }

  @Test func replayWalksTheWholeFlowFromTheWelcome() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(Feature.State(variant: .echoHandshake, phase: .failed), clock: clock, escapes: escapes)

    await store.send(.replayTapped) {
      $0.phase = .welcome
      $0.isReplaying = true
    }
    await clock.advance(by: .seconds(1.6))
    await store.receive(\.replayStepped) { $0.phase = .story }
    await clock.advance(by: .seconds(1.8))
    await store.receive(\.replayStepped) { $0.phase = .camera }
    await clock.advance(by: .seconds(2.4))
    await store.receive(\.replayStepped) { $0.phase = .waiting }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.serverReplied) {
      $0.phase = .connected
      $0.heartbeats = 1
    }
    await clock.advance(by: .seconds(1.6))
    await store.receive(\.replayStepped) {
      $0.phase = .session
      $0.isReplaying = false
    }
    #expect(escapes.haptics.value == ["tap", "success"])
  }

  @Test func anyButtonStopsReplay() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes)

    await store.send(.replayTapped) { $0.isReplaying = true }
    await clock.advance(by: .seconds(1.6))
    await store.receive(\.replayStepped) { $0.phase = .story }
    await store.send(.controlTapped(.fail)) {
      $0.phase = .failed
      $0.isReplaying = false
    }
    await clock.advance(by: .seconds(10))

    // A failure set on the server ends a replay at the failure page.
    await store.send(.failureChanged(.wrongCode)) { $0.failure = .wrongCode }
    await store.send(.replayTapped) {
      $0.phase = .welcome
      $0.isReplaying = true
    }
    await clock.advance(by: .seconds(1.6))
    await store.receive(\.replayStepped) { $0.phase = .story }
    await clock.advance(by: .seconds(1.8))
    await store.receive(\.replayStepped) { $0.phase = .camera }
    await clock.advance(by: .seconds(2.4))
    await store.receive(\.replayStepped) { $0.phase = .waiting }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.pairingFailed) {
      $0.phase = .failed
      $0.failedWith = .wrongCode
      $0.isReplaying = false
    }
  }

  @Test func theVariantChangesInPlace() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(Feature.State(phase: .connected, heartbeats: 2), clock: clock, escapes: escapes)

    await store.send(.variantChanged(.quietRelay)) { $0.variant = .quietRelay }
    await store.send(.variantChanged(.quietRelay))
    await store.send(.variantChanged(.echoHandshake)) { $0.variant = .echoHandshake }
    #expect(escapes.haptics.value == ["selection", "selection"])
  }

  @Test func hidingTheControlsIsQuietAndClosingDismissesAndStopsEverything() async {
    let clock = TestClock()
    let escapes = Escapes()
    let store = makeStore(clock: clock, escapes: escapes)

    await store.send(.controlsHiddenChanged(true)) { $0.controlsHidden = true }
    await store.send(.controlsHiddenChanged(false)) { $0.controlsHidden = false }
    await store.send(.controlTapped(.scan)) { $0.phase = .waiting }
    await store.send(.closeTapped)
    await clock.advance(by: .seconds(5))
    #expect(escapes.dismissals.value == 1)
    #expect(escapes.haptics.value == ["tap", "tap"])
  }
}
