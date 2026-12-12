import ComposableArchitecture
import Foundation
import UIKit

extension AppFeature {
  func diagnosisInput(context: FailureContext, errorMessage: String, state: State) -> ConnectionDoctorInput? {
    var urls = context.details.map(\.endpoint)
    if urls.isEmpty, context.target != "Unavailable (invalid address)" {
      urls.append(Self.withDefaultScheme(context.target))
    }
    if !state.serverURL.isEmpty {
      urls.append(contentsOf: state.server.candidateURLs)
    }
    guard !urls.isEmpty else { return nil }
    let authServer: OpenCodeServer? = context.phase == .pair || state.serverURL.isEmpty ? nil : state.server
    return ConnectionDoctorInput(
      phase: context.phase.rawValue,
      candidateURLs: urls,
      errorMessage: errorMessage,
      priorDetails: context.details,
      server: authServer,
      deviceName: ThisDevice.name
    )
  }

  /// Zero-packet instant diagnosis from local interfaces and already-captured error details.
  func instantDiagnosis(for state: State) -> ConnectionDiagnosis? {
    guard let context = state.errorContext,
          let input = diagnosisInput(context: context, errorMessage: state.errorMessage ?? "", state: state)
    else { return nil }
    return connectionDoctor.instantDiagnose(input)
  }

  /// Opt-in active DNS/TCP/HTTP probe pass triggered only when the person asks to test.
  func runActiveConnectionTest(_ state: inout State) -> Effect<Action> {
    guard let context = state.errorContext,
          let input = diagnosisInput(context: context, errorMessage: state.errorMessage ?? "", state: state)
    else { return .none }
    state.isDiagnosingConnection = true
    let attemptID = state.connectionGeneration
    let doctor = connectionDoctor
    return .run { send in
      let result = await doctor.runActiveTest(input)
      await send(.connectionDiagnosisLoaded(attemptID: attemptID, result))
    }
    .cancellable(id: CancelID.diagnosis, cancelInFlight: true)
  }

  func handleDiagnosisFixAction(_ action: ConnectionDiagnosis.Action, _ state: inout State) -> Effect<Action> {
    haptics.play(.tap)
    switch action {
    case .runActiveTest:
      return runActiveConnectionTest(&state)
    case .openIOSSettings:
      return .run { _ in
        if let url = URL(string: UIApplication.openSettingsURLString) {
          _ = await ActiveScene.open(url)
        }
      }
    case .scanNewQR:
      return beginScanningPairingCode(&state)
    case .retry:
      return state.errorPhase == .pair ? beginScanningPairingCode(&state) : self.connect(&state)
    case .editServer:
      if state.serverURL.isEmpty, let endpoint = state.errorContext?.details.first?.endpoint {
        state.serverURL = endpoint
      }
      state.isEditingServer = true
      return .none
    }
  }
}
