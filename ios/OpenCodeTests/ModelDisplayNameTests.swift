import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct ModelDisplayNameTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let model = OpenCodeModel(
    modelID: "claude-opus-4-1", providerID: "opencode", name: "Claude Opus 4.1",
    variants: ["medium", "high"]
  )

  @Test func coldStartNamesTheModelBeforeTheCatalogArrives() async {
    let session = OpenCodeSession(id: "ses_1", title: "Working", projectID: "p", directory: "/project", updatedAt: .now, model: model.ref(variant: "medium"))
    let initial = SessionFeature.State(server: server, session: session, isRunning: true)
    let response = AsyncStream<OpenCodeModelCatalog>.makeStream()
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        for await catalog in response.stream { return catalog }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    await store.send(.modelListOpened) { $0.isLoadingModels = true }
    #expect(store.state.currentModelLabel == "Claude Opus 4.1 · Medium")
    #expect(store.state.currentModelShortName == "Opus 4.1")
    var named = model
    named.name = "Claude Opus Custom"
    response.continuation.yield(.init(models: [named]))
    response.continuation.finish()
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [named]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [named]) }
    }
    #expect(store.state.currentModelLabel == "Claude Opus Custom · Medium")
    #expect(store.state.currentModelShortName == "Opus Custom")
    await store.finish()
  }

  @Test func successfulLoadPersistsNamesForANewSessionWithNoCatalog() async throws {
    var named = model
    named.name = "Claude Opus Custom"
    let initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.modelsResponse(.success(.init(models: [named])))) {
      $0.models = [named]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [named]) }
    }
    // A serialization round trip proves the label cache has no in-memory-only
    // fields; the next screen reads the same file-backed shared key at init.
    let encoded = try JSONEncoder().encode(store.state.modelDisplayNamesByServer)
    let decoded = try JSONDecoder().decode([String: ModelDisplayNames].self, from: encoded)
    #expect(decoded[server.persistenceID]?.name(for: model.ref) == named.name)
    var next = SessionFeature.State(server: server, draftProject: nil, projects: [])
    next.currentModel = model.ref
    #expect(next.models.isEmpty)
    #expect(next.currentModelName == named.name)
    #expect(next.currentModelShortName == "Opus Custom")
    #expect(next.currentModelInfo == nil, "Remembering a name must not claim availability or capabilities")
  }

  @Test(arguments: [false, true])
  func failedReadRetriesOnReconnectAndKeepsRememberedName(transcriptIsRefreshing: Bool) async {
    var named = model
    named.name = "Claude Opus Custom"
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = model.ref
    if transcriptIsRefreshing { initial.refresh = .init(id: 1, reason: .resume) }
    initial.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = .init(models: [named]) }
    let attempts = LockIsolated(0)
    let failure = OpenCodeClientError(message: "Couldn’t load models")
    let retry = AsyncStream<OpenCodeModelCatalog>.makeStream()
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { $0 += 1; return $0 }
        if attempt == 1 { throw failure }
        for await catalog in retry.stream { return catalog }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    await store.send(.modelListOpened) { $0.isLoadingModels = true }
    await store.receive(\.modelsResponse.failure) {
      $0.isLoadingModels = false
      $0.modelsLoadError = failure.localizedDescription
    }
    #expect(store.state.currentModelShortName == "Opus Custom")
    await store.send(.eventStreamConnected(server)) {
      $0.streamIsHealthy = true
      $0.isLoadingModels = true
      $0.modelsLoadError = nil
    }
    if !transcriptIsRefreshing { await store.receive(.refreshRequested(.reconnect)) }
    retry.continuation.yield(.init(models: [model]))
    retry.continuation.finish()
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [self.model]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.model]) }
    }
    #expect(attempts.value == 2)
    #expect(store.state.currentModelShortName == "Opus 4.1")
    await store.finish()
  }

  @Test func reconnectDoesNotDropALoadedNameOrFetchAgain() async {
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = model.ref
    initial.models = [model]
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.eventStreamConnected(server)) { $0.streamIsHealthy = true }
    await store.receive(.refreshRequested(.reconnect))
    #expect(store.state.currentModelShortName == "Opus 4.1")
    await store.finish()
  }

  @Test func absentProviderBorrowsOnlyAnUnambiguousLabel() {
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = .init(id: model.key, providerID: "console-anthropic")
    var named = model
    named.name = "Claude Opus Custom"
    initial.models = [named]
    #expect(initial.currentModelName == "Claude Opus Custom")
    #expect(initial.currentModelInfo == nil)
    var other = named
    other.providerID = "anthropic"
    other.name = "Different Name"
    initial.models.append(other)
    #expect(initial.currentModelName == "Claude Opus 4.1")
  }

  @Test func catalogKeysAndServersKeepTheirOwnNames() {
    let fast = OpenCodeModel(modelID: model.modelID, providerID: model.providerID, name: "Opus Fast", catalogID: "fast")
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = fast.ref
    initial.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = .init(models: [model, fast]) }
    #expect(initial.currentModelName == "Opus Fast")
    initial.currentModel = model.ref
    #expect(initial.currentModelName == model.name)
    initial.server = OpenCodeServer(url: "http://localhost:10", username: "", password: "")
    initial.currentModel = fast.ref
    #expect(initial.currentModelName == "Fast")
  }

  @Test func emptyAndRawCatalogNamesCannotEraseAKnownLabel() async {
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = model.ref
    var named = model
    named.name = "Claude Opus Custom"
    initial.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = .init(models: [named]) }
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.modelsResponse(.success(.init(models: []))))
    var raw = model
    raw.name = raw.modelID
    await store.send(.modelsResponse(.success(.init(models: [raw])))) { $0.models = [raw] }
    #expect(store.state.currentModelShortName == "Opus Custom")
  }

  @Test(arguments: ["fast", "ultrafast"])
  func siblingModesNeverNameTheBaseModel(mode: String) {
    var base = model
    base.name = "Claude Opus Custom"
    let sibling = OpenCodeModel(
      modelID: base.modelID, providerID: "console-anthropic", name: "Opus \(mode.capitalized)",
      catalogID: "\(base.key)-\(mode)"
    )
    let ref = OpenCodeModelRef(id: base.key, providerID: sibling.providerID)
    let remembered = ModelDisplayNames(models: [sibling])
    #expect(remembered.name(for: ref) == nil)
    #expect(remembered.unambiguousName(for: ref) == nil)
    let all = ModelDisplayNames(models: [sibling, base])
    #expect(all.unambiguousName(for: ref) == base.name)
    #expect(all.name(for: sibling.ref) == sibling.name)

    var state = SessionFeature.State(server: server, draftProject: nil, projects: [])

    state.currentModel = ref
    state.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = remembered }
    state.models = [sibling, base]
    #expect(state.currentModelInfo == nil, "A sibling's API ID is not its catalogue key")
    #expect(state.currentModelName == base.name, "A cached Fast label cannot beat the live base key")
    base.providerID = sibling.providerID
    state.models = [sibling, base]
    #expect(state.currentModelInfo == base)
    #expect(state.currentModelName == base.name)
  }

  @Test(arguments: ["opencode", "opencode-go", "console-anthropic"])
  func chipIdentitySurvivesCatalogArrivalWithTheSameNameAndIcon(provider: String) {
    var named = model
    named.providerID = provider
    var state = SessionFeature.State(server: server, draftProject: nil, projects: [])
    state.currentModel = named.ref
    state.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = .init(models: [named]) }
    let before = OnePickerChip.ModelKey(state: state)
    #expect(before.id == "\(provider)/\(named.key)")
    named.canonicalProviderID = "anthropic"
    state.models = [named]
    let after = OnePickerChip.ModelKey(state: state)
    #expect(before == after)
    let expectedIcon = ProviderIcon.showsInlineMark(for: provider)
      ? OnePickerProviderMark.resolvedAssetName(providerID: provider, canonical: "anthropic")
      : nil
    #expect(after.icon == expectedIcon)
    state.currentModel?.variant = "high"
    #expect(OnePickerChip.ModelKey(state: state) == after, "Changing the level does not roll the name")
    named.name = "Claude Opus Renamed"
    state.models = [named]
    #expect(OnePickerChip.ModelKey(state: state) != after, "An actual label change still rolls")
  }

  @Test func nativeOpenCodeOmitsInlineProviderMark() {
    #expect(!ProviderIcon.showsInlineMark(for: "opencode"))
    #expect(ProviderIcon.showsInlineMark(for: "opencode-go"))
    #expect(ProviderIcon.showsInlineMark(for: "anthropic"))
    #expect(ProviderIcon.showsInlineMark(for: "console-anthropic"))
  }

  @Test func reorderedCatalogDoesNotRewriteRememberedNames() async throws {
    let other = OpenCodeModel(modelID: "other", providerID: "example", name: "Other Model")
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = model.ref
    initial.models = [model, other]
    initial.$modelDisplayNamesByServer.withLock { $0[server.persistenceID] = .init(models: [self.model, other]) }
    let store = TestStore(initialState: initial) { SessionFeature() }
    let original = store.state.modelDisplayNamesByServer
    await store.send(.modelsResponse(.success(.init(models: [other, model])))) {
      $0.models = [other, self.model]
      // No @Shared mutation: only the live picker order changes.
    }
    #expect(store.state.modelDisplayNamesByServer == original)
    await store.send(.modelsResponse(.success(.init(models: [other])))) { $0.models = [other] }
    #expect(store.state.modelDisplayNamesByServer == original, "A directory's subset keeps absent names in place too")
    await store.finish()
  }

  @Test(arguments: [false, true])
  func failureAfterSSEConnectedRetriesOnceOnContactOrForeground(foreground: Bool) async {
    var initial = SessionFeature.State(server: server, draftProject: nil, projects: [])
    initial.currentModel = model.ref
    initial.requestsConnectionIsAvailable = true
    initial.hasRenderedFirstContentFrame = true
    let responses = AsyncStream<Result<OpenCodeModelCatalog, OpenCodeClientError>>.makeStream()
    let attempts = LockIsolated(0)
    let failure = OpenCodeClientError(message: "Couldn’t load models")
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        attempts.withValue { $0 += 1 }
        for await result in responses.stream { return try result.get() }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    await store.send(.modelListOpened) { $0.isLoadingModels = true }
    await store.send(.eventStreamConnected(server)) { $0.streamIsHealthy = true }
    await store.receive(.refreshRequested(.reconnect))
    responses.continuation.yield(.failure(failure))
    await store.receive(\.modelsResponse.failure) {
      $0.isLoadingModels = false
      $0.modelsLoadError = failure.localizedDescription
    }
    let wake: SessionFeature.Action = foreground ? .visibilityChanged(true) : .requestsConnectionChanged(true)
    await store.send(wake) {
      if foreground { $0.isVisible = true }
      $0.isLoadingModels = true
      $0.modelsLoadError = nil
    }
    if foreground { await store.receive(.refreshRequested(.resume)) }
    await store.send(wake)
    await store.send(.requestsConnectionChanged(true))
    responses.continuation.yield(.success(.init(models: [model])))
    responses.continuation.finish()
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [self.model]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.model]) }
    }
    #expect(attempts.value == 2)
    await store.finish()
  }
}
