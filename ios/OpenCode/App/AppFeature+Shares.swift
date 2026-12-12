import ComposableArchitecture
import Foundation

extension AppFeature {
  func receiveShares(_ shares: [ReceivedShare], _ state: inout State) -> Effect<Action> {
    LaunchBloomController.completeColdLaunch()
    let saved = state.knownServers
    let known = shares.filter { share in saved.contains { $0.persistenceID == share.handoff.serverID } }
    if known.count < shares.count {
      state.shareError = "The server you shared to is no longer saved on this device. Connect to it again, then share again."
      discardStagedFiles(of: shares.filter { share in !known.contains { $0.handoff.id == share.handoff.id } })
    }
    state.pendingShares.append(contentsOf: known)
    state.pendingShares.sort { $0.handoff.createdAt < $1.handoff.createdAt }
    guard let serverID = state.pendingShares.last?.handoff.serverID else { return .none }
    if state.home?.server.persistenceID == serverID { return deliverPendingShares(&state) }
    // Shares name the server whose sessions the sheet offered; switch to it.
    guard let server = saved.first(where: { $0.persistenceID == serverID }),
          state.connectingServerID != server.id else { return .none }
    return selectServer(server, &state)
  }

  /// Shares that will never reach a composer would otherwise leave their
  /// staged files behind.
  func discardStagedFiles(of shares: [ReceivedShare]) {
    shares.flatMap(\.files).forEach { ComposerFileStaging.discard($0.url) }
  }

  /// Hands the open server's shares to Home, which opens the newest target.
  func deliverPendingShares(_ state: inout State) -> Effect<Action> {
    guard let serverID = state.home?.server.persistenceID else { return .none }
    let ready = state.pendingShares.filter { $0.handoff.serverID == serverID }
    guard !ready.isEmpty else { return .none }
    state.pendingShares.removeAll { $0.handoff.serverID == serverID }
    return .send(.home(.sharesReceived(ready)))
  }
}
