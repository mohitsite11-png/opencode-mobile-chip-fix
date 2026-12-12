import ComposableArchitecture
import Foundation

/// What a session keeps across relaunch besides its composer: the model
/// picked for its next send, and the pending requests' answers in progress.
nonisolated struct PersistedSessionState: Codable, Equatable, Sendable {
  struct RequestAnswers: Codable, Equatable, Sendable {
    var formAnswers: [String: [String: OpenCodeFormValue]] = [:]
    /// The bar's words per request or page (`answerDrafts`).
    var answerDrafts: [String: String] = [:]
    var questionPageIndices: [String: Int] = [:]

    var isEmpty: Bool { formAnswers.isEmpty && answerDrafts.isEmpty && questionPageIndices.isEmpty }
  }

  /// A write: `requests` is nil while the screen knows of no pending
  /// request (not loaded yet, or all answered), which keeps what was saved.
  struct Update: Equatable, Sendable {
    var pendingModel: OpenCodeModelRef?
    var requests: RequestAnswers?
  }

  var pendingModel: OpenCodeModelRef?
  var requests = RequestAnswers()

  var isEmpty: Bool { pendingModel == nil && requests.isEmpty }
}

nonisolated struct SessionStateRecord: Codable, Equatable, Sendable {
  var serverID: String
  var sessionID: String
  var state: PersistedSessionState
  var updatedAt: Date
}

nonisolated extension PersistedComposerState {
  /// Returns whether anything changed.
  mutating func applySessionState(
    _ update: PersistedSessionState.Update,
    serverID: String,
    sessionID: String,
    at timestamp: Date
  ) -> Bool {
    var records = sessionStates ?? []
    let index = records.firstIndex { $0.serverID == serverID && $0.sessionID == sessionID }
    let old = index.map { records[$0].state } ?? PersistedSessionState()
    let new = PersistedSessionState(pendingModel: update.pendingModel, requests: update.requests ?? old.requests)
    guard new != old else { return false }
    if let index {
      if new.isEmpty {
        records.remove(at: index)
      } else {
        records[index].state = new
        records[index].updatedAt = timestamp
      }
    } else {
      records.append(SessionStateRecord(serverID: serverID, sessionID: sessionID, state: new, updatedAt: timestamp))
    }
    sessionStates = records.isEmpty ? nil : records
    return true
  }

  mutating func removeSessionStates(where shouldRemove: (SessionStateRecord) -> Bool) -> Bool {
    guard let records = sessionStates, records.contains(where: shouldRemove) else { return false }
    let kept = records.filter { !shouldRemove($0) }
    sessionStates = kept.isEmpty ? nil : kept
    return true
  }
}

extension SessionFeature.State {
  /// `answerDrafts` with the words on the bar now, which are only filed
  /// there when the bar moves to another page or request.
  var answerDraftsIncludingBar: [String: String] {
    var drafts = answerDrafts
    if parkedComposer != nil, let shown = requestDock.answerShownTarget { drafts[shown] = draft }
    return drafts
  }

  var persistedSessionWatch: SessionFeature.PersistedSessionWatch {
    let knowsRequests = !permissionRequests.isEmpty || !formRequests.isEmpty
    return SessionFeature.PersistedSessionWatch(
      serverID: server.persistenceID,
      sessionID: session?.id,
      readsOnView: readsOnView,
      update: .init(
        pendingModel: pendingModel,
        requests: knowsRequests
          ? .init(formAnswers: formAnswers, answerDrafts: answerDraftsIncludingBar, questionPageIndices: questionPageIndices)
          : nil
      )
    )
  }
}

extension SessionFeature {
  struct PersistedSessionWatch: Equatable {
    var serverID: String
    var sessionID: String?
    var readsOnView: Bool
    var update: PersistedSessionState.Update
  }

  func reconcilePersistedSession(from old: PersistedSessionWatch, in state: inout State) -> Effect<Action> {
    let current = state.persistedSessionWatch
    guard current.readsOnView, let sessionID = current.sessionID,
          old.serverID == current.serverID, old.sessionID == sessionID else { return .none }
    composerPersistence.scheduleSessionState(current.serverID, sessionID, current.update)
    return .none
  }

  /// Requests that just arrived take back the answers saved for them
  /// before a relaunch; the bar picks its words up when it docks.
  func restorePersistedAnswers(_ state: inout State) {
    guard state.readsOnView, let sessionID = state.session?.id,
          let saved = composerPersistence.loadSessionState(state.server.persistenceID, sessionID)?.requests,
          !saved.isEmpty else { return }
    for form in state.formRequests where state.formAnswers[form.id] == nil {
      if let answers = saved.formAnswers[form.id] { state.formAnswers[form.id] = answers }
      if state.questionPageIndices[form.id] == nil, let page = saved.questionPageIndices[form.id] {
        state.questionPageIndices[form.id] = page
      }
    }
    guard !state.isAnsweringRequest else { return }
    var drafts = saved.answerDrafts
    SessionFeature.pruneAnswerDrafts(&drafts, to: Set(state.reviewRequestIDs))
    for (key, text) in drafts where state.answerDrafts[key] == nil {
      state.answerDrafts[key] = text
    }
  }
}

extension HomeFeature.State {
  /// After a relaunch a session's waiting model pick comes back with it.
  /// A visit this launch already carries the pick (or its absence).
  func restorePersistedPick(into detail: inout SessionFeature.State) {
    guard let session = detail.session, detail.pendingModel == nil, sessionSnapshots[session.id] == nil else { return }
    @Dependency(\.composerPersistence) var composerPersistence
    guard let pick = composerPersistence.loadSessionState(server.persistenceID, session.id)?.pendingModel,
          pick != session.model,
          detail.models.isEmpty || SessionFeature.catalog(detail.models, offers: pick) else { return }
    detail.currentModel = pick
    detail.pendingModel = pick
  }
}
nonisolated extension SharedLocation: Codable {
  private enum CodingKeys: String, CodingKey {
    case latitude, longitude, accuracy, place, address, capturedAt
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      latitude: try container.decode(Double.self, forKey: .latitude),
      longitude: try container.decode(Double.self, forKey: .longitude),
      accuracy: try container.decodeIfPresent(Double.self, forKey: .accuracy),
      place: try container.decodeIfPresent(String.self, forKey: .place),
      address: try container.decodeIfPresent(String.self, forKey: .address),
      capturedAt: try container.decode(Date.self, forKey: .capturedAt)
    )
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(latitude, forKey: .latitude)
    try container.encode(longitude, forKey: .longitude)
    try container.encodeIfPresent(accuracy, forKey: .accuracy)
    try container.encodeIfPresent(place, forKey: .place)
    try container.encodeIfPresent(address, forKey: .address)
    try container.encode(capturedAt, forKey: .capturedAt)
  }
}

nonisolated extension OpenCodeDelivery: Codable {}

nonisolated extension PageShareRequest: Codable {
  private enum CodingKeys: String, CodingKey {
    case pageID, url, title
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      pageID: try container.decode(UUID.self, forKey: .pageID),
      url: try container.decode(URL.self, forKey: .url),
      title: try container.decode(String.self, forKey: .title)
    )
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(pageID, forKey: .pageID)
    try container.encode(url, forKey: .url)
    try container.encode(title, forKey: .title)
  }
}

