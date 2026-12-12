import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A session's model pick and its requests' answers in progress outlive a
/// relaunch (`SessionStatePersistence.swift`).
@MainActor
struct SessionStatePersistenceTests {
  private let server = OpenCodeServer(url: "https://state.example", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_state", title: "State", projectID: "proj", directory: "/tmp/state", updatedAt: .now)
  private let pick = OpenCodeModelRef(id: "picked", providerID: "example")

  private func form() throws -> OpenCodeFormRequest {
    try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_state","sessionID":"ses_state","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","title":"First"},{"key":"q1","type":"string","title":"Second"}]}"#.utf8))
  }

  private func answers() -> PersistedSessionState.RequestAnswers {
    .init(
      formAnswers: ["frm_state": ["q0": .string("Native")], "frm_gone": ["q0": .string("Stale")]],
      answerDrafts: ["frm_state/q1": "Half typed", "frm_gone/q0": "Stale"],
      questionPageIndices: ["frm_state": 1]
    )
  }

  @Test func savedStateSurvivesARelaunchAndClearsWithItsSession() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "session-state-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = ComposerPersistence.make(storage: .live(directory), debounce: .seconds(60))
    first.scheduleSessionState(server.persistenceID, session.id, .init(pendingModel: pick, requests: answers()))
    // Nothing known about requests yet keeps what was saved for them.
    first.scheduleSessionState(server.persistenceID, session.id, .init(pendingModel: pick, requests: nil))
    await first.flush()

    let relaunched = ComposerPersistence.make(storage: .live(directory), debounce: .seconds(60))
    #expect(relaunched.loadSessionState(server.persistenceID, session.id) == .init(pendingModel: pick, requests: answers()))
    relaunched.removeSession(server.persistenceID, session.id)
    #expect(relaunched.loadSessionState(server.persistenceID, session.id) == nil)
  }

  @Test func nothingLeftToKeepDropsTheRecord() {
    var persisted = PersistedComposerState()
    let at = Date(timeIntervalSince1970: 1)
    let saved = persisted.applySessionState(.init(pendingModel: pick), serverID: "s", sessionID: "a", at: at)
    let unchanged = persisted.applySessionState(.init(pendingModel: pick), serverID: "s", sessionID: "a", at: at)
    let cleared = persisted.applySessionState(.init(pendingModel: nil, requests: .init()), serverID: "s", sessionID: "a", at: at)
    #expect(saved && !unchanged && cleared)
    #expect(persisted.sessionStates == nil)
    #expect(persisted.isEmpty)
  }

  @Test func filesWrittenBeforeSessionStatesStillDecode() throws {
    let data = Data(#"{"version":1,"drafts":[],"outbox":[],"undelivered":[]}"#.utf8)
    let decoded = try JSONDecoder().decode(PersistedComposerState.self, from: data)
    #expect(decoded.sessionStates == nil)
  }

  @Test func arrivingRequestsTakeBackTheirSavedAnswers() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    persistence.scheduleSessionState(server.persistenceID, session.id, .init(pendingModel: nil, requests: answers()))
    let request = try form()
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [request]))))
    #expect(store.state.formAnswers == ["frm_state": ["q0": .string("Native")]])
    #expect(store.state.questionPageIndices == ["frm_state": 1])
    #expect(store.state.answerDrafts == ["frm_state/q1": "Half typed"])
  }

  @Test func aRelaunchedSessionKeepsItsWaitingModelPick() {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    persistence.scheduleSessionState(server.persistenceID, session.id, .init(pendingModel: pick, requests: nil))
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    var detail = home.makeDetail(for: session, cachedItems: [])
    withDependencies { $0.composerPersistence = persistence } operation: {
      home.restorePersistedPick(into: &detail)
    }
    #expect(detail.pendingModel == pick)
  }

  @Test func aRestoredPickTheServerNoLongerOffersFallsBackToTheSessionsModel() async {
    let sessionModel = OpenCodeModel(modelID: "session-model", providerID: "example", name: "Session")
    var modelled = session
    modelled.model = sessionModel.ref
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    persistence.scheduleSessionState(server.persistenceID, session.id, .init(pendingModel: pick, requests: nil))
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [modelled], activeSessionIDs: []))
    var detail = home.makeDetail(for: modelled, cachedItems: [])
    // Already listed without it: the pick isn't restored.
    detail.models = [sessionModel]
    withDependencies { $0.composerPersistence = persistence } operation: {
      home.restorePersistedPick(into: &detail)
    }
    #expect(detail.pendingModel == nil)

    // Restored before the list loaded, a refresh without it drops it.
    detail.models = []
    detail.isLoadingModels = false
    withDependencies { $0.composerPersistence = persistence } operation: {
      home.restorePersistedPick(into: &detail)
    }
    #expect(detail.pendingModel == pick)
    let store = TestStore(initialState: detail) { SessionFeature() } withDependencies: {
      $0.composerPersistence = persistence
    }
    await store.send(.modelsResponse(.success(.init(models: [sessionModel], defaultModel: sessionModel)))) {
      $0.models = [sessionModel]
      $0.pendingModel = nil
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [sessionModel]) }
      $0.currentModel = sessionModel.ref
    }
    #expect(persistence.loadSessionState(server.persistenceID, session.id) == nil)
  }
}
