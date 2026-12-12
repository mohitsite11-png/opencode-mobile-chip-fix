import ComposableArchitecture
import Foundation

extension AppFeature {
  func renameServer(_ server: OpenCodeServer, name: String, state: inout State) {
    var renamed = state.knownServers.first { $0.persistenceID == server.persistenceID } ?? server
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    renamed.name = trimmed.isEmpty ? nil : trimmed
    if state.home?.server.persistenceID == renamed.persistenceID {
      state.home?.server.name = renamed.name
    }
    renamed.rememberName()
  }

  /// The form opens over Home; Home stays until the edit connects.
  func editServer(_ server: OpenCodeServer, _ state: inout State) -> Effect<Action> {
    let saved = state.knownServers.first { $0.persistenceID == server.persistenceID } ?? server
    state.editingSavedServer = saved
    state.manualEntryDraft = nil
    state.load(saved)
    state.isEditingServer = true
    return .none
  }

  /// The server in use isn't offered for removal; switch away first.
  func confirmRemoval(of server: OpenCodeServer, _ state: State) -> Effect<Action> {
    guard state.home?.server.persistenceID != server.persistenceID else { return .none }
    return .send(.serverDeleted(server))
  }

  /// Pairing's own screen: scan a code, or paste the link `opencode pair` prints.
  func beginScanningPairingCode(_ state: inout State) -> Effect<Action> {
    state.editingSavedServer = nil
    state.isScanningPairingCode = true
    return .none
  }

  /// Opens the form for a new server: the last failed entry, or a blank one.
  func beginNewServer(_ state: inout State) {
    state.isEditingServer = true
    state.editingSavedServer = nil
    if let draft = state.manualEntryDraft {
      state.load(draft)
    } else {
      state.serverURL = ""
      state.username = "opencode"
      state.password = ""
      state.alternateURLs = []
      state.serverName = ""
      state.headers = []
    }
  }

  /// Leaving Home to pair.
  func leaveHome(_ state: inout State) {
    if let current = state.home?.server { state.returnServer = current }
    state.home = nil
  }

  /// An empty or wrong clipboard is an ordinary mistake: say so beside Paste, not in an error report.
  func pastePairingCode(_ state: inout State) -> Effect<Action> {
    guard let text = pasteboard.string(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      haptics.play(.error)
      state.pasteError = emptyClipboardMessage
      return cancelConnection(&state)
    }
    if case let .failure(error) = validatePairing(text) {
      haptics.play(.error)
      state.pasteError = pairingProblem(for: error.message)
      return cancelConnection(&state)
    }
    return .send(.pairingCodeScanned(text))
  }

  func cancelConnection(_ state: inout State, connection: State.Connection = .picking) -> Effect<Action> {
    state.connection = connection
    state.connectionAttempt = nil
    state.diagnosis = nil
    state.isDiagnosingConnection = false
    state.pendingNotification = nil
    state.pendingSystemAction = nil
    return .merge(
      .cancel(id: CancelID.health), .cancel(id: CancelID.home), .cancel(id: CancelID.notification),
      .cancel(id: CancelID.systemSession), .cancel(id: CancelID.switchTimeout), .cancel(id: CancelID.diagnosis)
    )
  }

  /// A typed address without a scheme means plain HTTP on a LAN or tailnet.
  /// Explicit schemes are left to validation.
  static func withDefaultScheme(_ address: String) -> String {
    guard !address.isEmpty, !address.contains("://") else { return address }
    return "http://" + address
  }
}

let emptyClipboardMessage = "Your clipboard is empty"
let notAPairingLinkMessage = "That isn’t a pairing link"
