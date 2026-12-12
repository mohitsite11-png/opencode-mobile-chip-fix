import AVFoundation
import ComposableArchitecture
import Foundation

/// Settings → Experimental → Onboarding Playground (OC-351, D-72 Signal
/// Handshake): the onboarding's pages and their motion in a full-screen
/// sandbox. Welcome → story → the camera scanning for the Mac's pairing code
/// (the dot field ripples) → waiting → the server's reply earns one heartbeat
/// → the first session. The camera is real when the app already has access,
/// otherwise simulated; the server is simulated by a timer. Nothing here
/// reaches a server, the saved servers, the keychain or a persisted setting.
@Reducer
struct OnboardingPlaygroundFeature {
  /// D-72's three treatments, in its option order.
  nonisolated enum Variant: String, CaseIterable, Identifiable, Equatable, Sendable {
    case signalSweep, quietRelay, echoHandshake

    var id: String { rawValue }

    var title: String {
      switch self {
      case .signalSweep: "Signal Sweep"
      case .quietRelay: "Quiet Relay"
      case .echoHandshake: "Echo Handshake"
      }
    }

    /// The segmented control's label.
    var shortTitle: String {
      switch self {
      case .signalSweep: "Sweep"
      case .quietRelay: "Relay"
      case .echoHandshake: "Echo"
      }
    }

    /// The heartbeat wipes into the first session; Quiet Relay hands its
    /// signal to the session header and cross-fades instead.
    var wipes: Bool { self != .quietRelay }
  }

  /// One page of the onboarding.
  nonisolated enum Phase: String, CaseIterable, Equatable, Sendable {
    case welcome, story, camera, waiting, connected, failed, session
  }

  /// How the simulated server turns a code down.
  nonisolated enum Failure: String, CaseIterable, Identifiable, Equatable, Sendable {
    case wrongCode, unreachable

    var id: String { rawValue }

    var title: String {
      switch self {
      case .wrongCode: "Wrong Code"
      case .unreachable: "Unreachable"
      }
    }
  }

  /// How long the simulated server takes to answer.
  nonisolated enum Latency: Double, CaseIterable, Identifiable, Equatable, Sendable {
    case quick = 0.3, normal = 1.5, slow = 5

    var id: Double { rawValue }
    var title: String {
      switch self {
      case .quick: "0.3 s"
      case .normal: "1.5 s"
      case .slow: "5 s"
      }
    }
  }

  /// The control bar's phase buttons. Each interrupts whatever is running.
  nonisolated enum Control: String, CaseIterable, Identifiable, Equatable, Sendable {
    case welcome, story, camera, scan, reply, firstSession, fail

    var id: String { rawValue }

    var title: String {
      switch self {
      case .welcome: "Welcome"
      case .story: "Story"
      case .camera: "Camera"
      case .scan: "Scan"
      case .reply: "Reply"
      case .firstSession: "First Session"
      case .fail: "Fail"
      }
    }
  }

  nonisolated enum CameraFeed: Equatable, Sendable {
    /// The app already has camera access: the real preview.
    case live
    /// No access, or no camera: a drawn stand-in.
    case simulated
  }

  @ObservableState
  struct State: Equatable {
    var variant: Variant = .signalSweep
    var phase: Phase = .welcome
    var latency: Latency = .normal
    /// What the simulated server does with the next code: nil answers it.
    var failure: Failure?
    /// Why the last attempt failed, for the failure page.
    var failedWith: Failure = .unreachable
    /// Every reply from the server so far; each one is a heartbeat.
    var heartbeats = 0
    /// Replay is walking the flow on its own.
    var isReplaying = false
    var controlsHidden = false
    var cameraFeed: CameraFeed = .simulated
  }

  enum Action: Equatable {
    case task
    case controlTapped(Control)
    case variantChanged(Variant)
    case latencyChanged(Latency)
    case failureChanged(Failure?)
    case replayTapped
    case controlsHiddenChanged(Bool)
    case closeTapped

    // The onboarding's own buttons.
    case getStartedTapped
    case connectTapped
    case backTapped
    /// The live camera read a QR code. It's only decoded, never redeemed or kept.
    case codeScanned(String)
    case sampleCodeTapped
    case cancelTapped
    case tryAgainTapped
    case scanAgainTapped
    case startSessionTapped

    // The simulated server and Replay.
    case serverReplied
    case pairingFailed(Failure)
    case replayStepped
  }

  nonisolated enum CancelID: Hashable, Sendable { case pairing, replay }

  @Dependency(\.continuousClock) var clock
  @Dependency(\.haptics) var haptics
  @Dependency(\.onboardingCamera) var camera
  @Dependency(\.dismiss) var dismiss

  /// How long Replay rests on each page before the next step.
  static func replayPause(on phase: Phase) -> Duration {
    switch phase {
    case .welcome: .seconds(1.6)
    case .story: .seconds(1.8)
    case .camera: .seconds(2.4)
    case .connected: .seconds(1.6)
    case .waiting, .failed, .session: .zero
    }
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        state.cameraFeed = camera.isAuthorized() ? .live : .simulated
        return .none

      case let .controlTapped(control):
        let interrupted = interrupt(&state)
        switch control {
        case .welcome: return .merge(interrupted, show(.welcome, &state, haptic: .tap))
        case .story: return .merge(interrupted, show(.story, &state, haptic: .tap))
        case .camera: return .merge(interrupted, show(.camera, &state, haptic: .tap))
        case .scan: return .merge(interrupted, play(.tap), startPairing(&state, decodes: true))
        case .reply: return .merge(interrupted, reply(&state))
        case .firstSession: return .merge(interrupted, show(.session, &state, haptic: .tap))
        case .fail: return .merge(interrupted, fail(&state, with: state.failure ?? .unreachable))
        }

      case let .variantChanged(variant):
        guard state.variant != variant else { return .none }
        state.variant = variant
        return play(.selection)

      case let .latencyChanged(latency):
        guard state.latency != latency else { return .none }
        state.latency = latency
        return play(.selection)

      case let .failureChanged(failure):
        guard state.failure != failure else { return .none }
        state.failure = failure
        return play(.selection)

      case .replayTapped:
        let interrupted = interrupt(&state)
        state.phase = .welcome
        state.isReplaying = true
        return .merge(interrupted, play(.tap), scheduleReplayStep(after: .welcome))

      case let .controlsHiddenChanged(hidden):
        guard state.controlsHidden != hidden else { return .none }
        state.controlsHidden = hidden
        // Showing the controls is a control acting; tucking them away stays quiet.
        return hidden ? .none : play(.tap)

      case .closeTapped:
        return .merge(
          .cancel(id: CancelID.pairing),
          .cancel(id: CancelID.replay),
          .run { _ in await dismiss() }
        )

      case .getStartedTapped:
        guard state.phase == .welcome else { return .none }
        return .merge(interrupt(&state), show(.story, &state, haptic: .tap))

      case .connectTapped:
        guard state.phase == .story else { return .none }
        return .merge(interrupt(&state), show(.camera, &state, haptic: .tap))

      case .backTapped:
        let back: Phase? = switch state.phase {
        case .welcome: nil
        case .story: .welcome
        case .camera: .story
        case .waiting, .connected, .failed: .camera
        case .session: .connected
        }
        guard let back else { return .none }
        return .merge(interrupt(&state), show(back, &state, haptic: nil))

      case let .codeScanned(text):
        guard state.phase == .camera else { return .none }
        let decodes = OpenCodePairingLink.decode(text) != nil
        return .merge(interrupt(&state), startPairing(&state, decodes: decodes))

      case .sampleCodeTapped:
        guard state.phase == .camera else { return .none }
        return .merge(interrupt(&state), play(.tap), startPairing(&state, decodes: true))

      case .cancelTapped:
        guard state.phase == .waiting else { return .none }
        return .merge(interrupt(&state), show(.camera, &state, haptic: .cancel))

      case .tryAgainTapped:
        guard state.phase == .failed else { return .none }
        return .merge(interrupt(&state), play(.tap), startPairing(&state, decodes: true))

      case .scanAgainTapped:
        guard state.phase == .failed || state.phase == .connected else { return .none }
        return .merge(interrupt(&state), show(.camera, &state, haptic: .tap))

      case .startSessionTapped:
        guard state.phase == .connected else { return .none }
        return .merge(interrupt(&state), show(.session, &state, haptic: .tap))

      case .serverReplied:
        guard state.phase == .waiting else { return .none }
        let beat = reply(&state)
        guard state.isReplaying else { return beat }
        return .merge(beat, scheduleReplayStep(after: .connected))

      case let .pairingFailed(failure):
        guard state.phase == .waiting else { return .none }
        state.isReplaying = false
        return fail(&state, with: failure)

      case .replayStepped:
        guard state.isReplaying else { return .none }
        switch state.phase {
        case .welcome:
          state.phase = .story
          return scheduleReplayStep(after: .story)
        case .story:
          state.phase = .camera
          return scheduleReplayStep(after: .camera)
        case .camera:
          // The reply comes from the simulated server; Replay picks up there.
          return startPairing(&state, decodes: true)
        case .connected:
          state.phase = .session
          state.isReplaying = false
          return .none
        case .waiting, .failed, .session:
          state.isReplaying = false
          return .none
        }
      }
    }
  }

  /// Stops Replay and any pending reply: every button interrupts.
  private func interrupt(_ state: inout State) -> Effect<Action> {
    state.isReplaying = false
    return .merge(.cancel(id: CancelID.pairing), .cancel(id: CancelID.replay))
  }

  private func show(_ phase: Phase, _ state: inout State, haptic: Haptic?) -> Effect<Action> {
    state.phase = phase
    return haptic.map(play) ?? .none
  }

  /// A code was found: wait for the simulated server, which answers after
  /// the chosen latency unless a failure is set or the code isn't a pairing code.
  private func startPairing(_ state: inout State, decodes: Bool) -> Effect<Action> {
    state.phase = .waiting
    let latency = state.latency.rawValue
    let outcome: Action = if let failure = state.failure {
      .pairingFailed(failure)
    } else if decodes {
      .serverReplied
    } else {
      .pairingFailed(.wrongCode)
    }
    return .run { send in
      try await clock.sleep(for: .seconds(latency))
      await send(outcome)
    }
    .cancellable(id: CancelID.pairing, cancelInFlight: true)
  }

  /// The server answered: one heartbeat.
  private func reply(_ state: inout State) -> Effect<Action> {
    state.phase = .connected
    state.heartbeats += 1
    return play(.success)
  }

  private func fail(_ state: inout State, with failure: Failure) -> Effect<Action> {
    state.phase = .failed
    state.failedWith = failure
    return play(.error)
  }

  private func scheduleReplayStep(after phase: Phase) -> Effect<Action> {
    let pause = Self.replayPause(on: phase)
    return .run { send in
      try await clock.sleep(for: pause)
      await send(.replayStepped)
    }
    .cancellable(id: CancelID.replay, cancelInFlight: true)
  }

  private func play(_ haptic: Haptic) -> Effect<Action> {
    .run { _ in await haptics.play(haptic) }
  }
}

/// Whether the app may already use the camera. The playground never asks:
/// without access it shows a simulated feed.
nonisolated struct OnboardingCameraClient: Sendable {
  var isAuthorized: @Sendable () -> Bool
}

nonisolated extension OnboardingCameraClient: DependencyKey {
  static let liveValue = Self {
    AVCaptureDevice.authorizationStatus(for: .video) == .authorized && AVCaptureDevice.default(for: .video) != nil
  }

  static let testValue = Self(isAuthorized: unimplemented("OnboardingCameraClient.isAuthorized", placeholder: false))
}

nonisolated extension DependencyValues {
  var onboardingCamera: OnboardingCameraClient {
    get { self[OnboardingCameraClient.self] }
    set { self[OnboardingCameraClient.self] = newValue }
  }
}
