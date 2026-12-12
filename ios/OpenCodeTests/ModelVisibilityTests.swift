import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Hide Unused Models (OC-510): which models the Today and Sheet pickers
/// list, kept per server, and Settings › Models.
@MainActor
struct ModelVisibilityTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let other = OpenCodeServer(url: "http://localhost:10", username: "", password: "")

  private let cirrus = OpenCodeModel(modelID: "cirrus-4", providerID: "opencode", name: "Cirrus 4")
  private let mini = OpenCodeModel(modelID: "cirrus-4-mini", providerID: "opencode", name: "Cirrus 4 Mini")
  private let router = OpenCodeModel(modelID: "vendor/cirrus-4", providerID: "openrouter", name: "Cirrus 4")
  private let basalt = OpenCodeModel(modelID: "basalt-pro", providerID: "halcyon", name: "Basalt Pro")
  private var catalog: [OpenCodeModel] { [cirrus, mini, router, basalt] }

  // MARK: Rules

  @Test func hideListsEverythingButTheHiddenModelsAndProviders() {
    var visibility = ModelVisibility()
    visibility.setModel(mini, on: false)
    visibility.setProvider("openrouter", shown: false)
    #expect(visibility.visible(catalog, keeping: nil) == [cirrus, basalt])
  }

  @Test func onlyShowListsJustTheChosenModelsAndKeepsEachList() {
    var visibility = ModelVisibility()
    visibility.setModel(mini, on: false)
    visibility.mode = .onlyShow
    #expect(visibility.visible(catalog, keeping: nil) == catalog, "Nothing chosen yet lists everything")
    visibility.setModel(basalt, on: true)
    #expect(visibility.visible(catalog, keeping: nil) == [basalt])
    visibility.mode = .hide
    #expect(visibility.visible(catalog, keeping: nil) == [cirrus, router, basalt], "Hide's list survives the switch")
  }

  @Test func aHiddenProviderWinsOverOnlyShow() {
    var visibility = ModelVisibility(mode: .onlyShow, shownModelIDs: [basalt.id, cirrus.id])
    visibility.setProvider("halcyon", shown: false)
    #expect(visibility.visible(catalog, keeping: nil) == [cirrus])
  }

  @Test func onlyShowIgnoresChosenModelsTheCatalogNoLongerOffers() {
    let stale = ModelVisibility(mode: .onlyShow, shownModelIDs: ["opencode/retired-model"])
    #expect(stale.visible(catalog, keeping: nil) == catalog, "Only stale choices list everything")
    #expect(stale.isVisible(mini, in: catalog))
    let mixed = ModelVisibility(mode: .onlyShow, shownModelIDs: ["opencode/retired-model", basalt.id])
    #expect(mixed.visible(catalog, keeping: nil) == [basalt])
  }

  @Test func staleEntriesNameWhatTheCatalogDroppedAndCanBeForgotten() {
    var visibility = ModelVisibility(
      mode: .onlyShow,
      hiddenProviderIDs: ["gone-provider", "halcyon"],
      hiddenModelIDs: ["opencode/old-hidden", mini.id],
      shownModelIDs: ["opencode/old-shown", basalt.id]
    )
    let stale = visibility.staleEntries(in: catalog)
    #expect(stale.providerIDs == ["gone-provider"])
    #expect(stale.modelIDs == ["opencode/old-hidden", "opencode/old-shown"])
    #expect(stale.all == ["gone-provider", "opencode/old-hidden", "opencode/old-shown"])
    visibility.forget(stale)
    #expect(visibility == ModelVisibility(mode: .onlyShow, hiddenProviderIDs: ["halcyon"], hiddenModelIDs: [mini.id], shownModelIDs: [basalt.id]))
    #expect(visibility.staleEntries(in: catalog).isEmpty)
  }

  @Test func theCurrentModelStaysListed() {
    let visibility = ModelVisibility(hiddenModelIDs: [mini.id])
    #expect(visibility.visible(catalog, keeping: mini.id) == catalog)
  }

  // MARK: Pickers

  private func sessionState(_ visibility: ModelVisibility?, experiment: Bool = true) -> SessionFeature.State {
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now, model: cirrus.ref)
    var state = SessionFeature.State(server: server, session: session)
    state.models = catalog
    state.$hideModelsExperiment.withLock { $0 = experiment }
    if let visibility {
      state.$modelVisibilityByServer.withLock { $0 = [self.server.persistenceID: visibility] }
    }
    return state
  }

  /// The sections One Picker lists, from the models the picker may show.
  private func onePickerSections(_ state: SessionFeature.State) -> [ModelPickerSection] {
    OnePickerCatalog.sections(
      models: state.pickerModels,
      favorites: state.favoriteModelIDs,
      recents: [],
      currentModelID: nil,
      filter: state.modelFilter,
      recentLimit: 3,
      showsAllModels: true
    )
  }

  private func reset(_ state: SessionFeature.State) {
    state.$hideModelsExperiment.withLock { $0 = false }
    state.$modelVisibilityByServer.withLock { $0 = [:] }
  }

  @Test func experimentOffListsTheWholeCatalog() {
    let state = sessionState(ModelVisibility(hiddenModelIDs: [mini.id, basalt.id]), experiment: false)
    defer { reset(state) }
    #expect(state.pickerModels == catalog)
    #expect(state.filteredModels == catalog)
    #expect(state.hiddenModelCount == 0)
    #expect(onePickerSections(state).flatMap(\.models) == catalog)
  }

  @Test func bothPickersListOnlyVisibleModelsUntilShowAll() async {
    let state = sessionState(ModelVisibility(hiddenProviderIDs: ["openrouter"], hiddenModelIDs: [basalt.id]))
    defer { reset(state) }
    let models = catalog
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: models, defaultModel: nil) }
    }
    #expect(store.state.filteredModels == [cirrus, mini], "Today")
    #expect(onePickerSections(store.state).flatMap(\.models) == [cirrus, mini], "One Picker")
    #expect(store.state.hiddenModelCount == 2)

    await store.send(.showAllModelsToggled) { $0.showsAllModels = true }
    #expect(store.state.filteredModels == catalog)
    #expect(store.state.hiddenModelCount == 2, "Show Fewer keeps the count")

    await store.send(.modelListClosed) { $0.showsAllModels = false }
    #expect(store.state.filteredModels == [cirrus, mini])
  }

  /// Every model hidden and no current model: the list is empty but Show
  /// All still counts them, so the pickers show it rather than No Models.
  @Test func hidingEverythingStillOffersShowAll() {
    var state = sessionState(ModelVisibility(hiddenProviderIDs: ["opencode", "openrouter", "halcyon"]))
    defer { reset(state) }
    state.currentModel = nil
    #expect(state.currentModelInfo == nil)
    #expect(state.filteredModels.isEmpty)
    #expect(onePickerSections(state).isEmpty)
    #expect(state.hiddenModelCount == catalog.count, "The empty state gives way to Show All")
    state.showsAllModels = true
    #expect(state.filteredModels == catalog)
  }

  @Test func staleOnlyShowChoicesNeverEmptyThePickers() {
    var state = sessionState(ModelVisibility(mode: .onlyShow, shownModelIDs: ["opencode/retired-model"]))
    defer { reset(state) }
    state.currentModel = nil
    #expect(state.filteredModels == catalog)
    #expect(state.hiddenModelCount == 0)
  }

  @Test func eachServerKeepsItsOwnChoice() {
    let state = sessionState(nil)
    defer { reset(state) }
    state.$modelVisibilityByServer.withLock { $0 = [self.other.persistenceID: ModelVisibility(hiddenModelIDs: [self.mini.id])] }
    #expect(state.pickerModels == catalog)
  }

  // MARK: Settings › Models

  @Test func settingsTogglesWriteThisServersChoice() async {
    let models = catalog
    let store = TestStore(initialState: ModelVisibilitySettingsFeature.State(server: server)) {
      ModelVisibilitySettingsFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, directory in
        #expect(directory == nil)
        return OpenCodeModelCatalog(models: models, defaultModel: nil)
      }
      $0.haptics = .recording(LockIsolated<[String]>([]))
    }
    defer { store.state.$visibilityByServer.withLock { $0 = [:] } }
    let id = server.persistenceID

    await store.send(.task) { $0.isLoading = true }
    await store.receive(\.modelsLoaded) {
      $0.isLoading = false
      $0.models = self.catalog
    }
    #expect(store.state.providers.map(\.id) == ["opencode", "openrouter", "halcyon"])

    await store.send(.modelToggled(mini, on: false)) {
      $0.$visibilityByServer.withLock { $0 = [id: ModelVisibility(hiddenModelIDs: [self.mini.id])] }
    }
    #expect(store.state.summary(for: store.state.providers[0]) == "1 of 2")

    await store.send(.providerToggled("halcyon", shown: false)) {
      $0.$visibilityByServer.withLock { $0[id]?.hiddenProviderIDs = ["halcyon"] }
    }
    #expect(store.state.summary(for: store.state.providers[2]) == "Hidden")

    await store.send(.modeChanged(.onlyShow)) {
      $0.$visibilityByServer.withLock { $0[id]?.mode = .onlyShow }
    }
    await store.send(.modelToggled(mini, on: false))

    await store.send(.resetTapped) {
      $0.$visibilityByServer.withLock { $0 = [:] }
    }
    await store.send(.resetTapped)
  }

  @Test func settingsForgetsUnavailableModelsOnceTheCatalogLoads() async {
    let models = catalog
    var initial = ModelVisibilitySettingsFeature.State(server: server)
    let id = server.persistenceID
    let saved = ModelVisibility(mode: .onlyShow, hiddenProviderIDs: ["gone-provider"], shownModelIDs: ["opencode/retired-model", basalt.id])
    initial.$visibilityByServer.withLock { $0 = [id: saved] }
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) {
      ModelVisibilitySettingsFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: models, defaultModel: nil) }
      $0.haptics = .recording(log)
    }
    defer { store.state.$visibilityByServer.withLock { $0 = [:] } }

    #expect(store.state.staleEntries.isEmpty, "Nothing is stale before a catalog loads")
    await store.send(.forgetUnavailableTapped)
    await store.send(.task) { $0.isLoading = true }
    await store.receive(\.modelsLoaded) {
      $0.isLoading = false
      $0.models = models
    }
    #expect(store.state.staleEntries.all == ["gone-provider", "opencode/retired-model"])
    await store.send(.forgetUnavailableTapped) {
      $0.$visibilityByServer.withLock { $0[id] = ModelVisibility(mode: .onlyShow, shownModelIDs: [self.basalt.id]) }
    }
    #expect(store.state.staleEntries.isEmpty)
    #expect(log.value == ["tap"])
  }

  @Test func aFailedCatalogReadMarksNothingStale() async {
    let failure = OpenCodeClientError(message: "The server returned HTTP 502.", statusCode: 502)
    var initial = ModelVisibilitySettingsFeature.State(server: server)
    initial.$visibilityByServer.withLock { $0 = [self.server.persistenceID: ModelVisibility(hiddenModelIDs: [self.mini.id])] }
    let store = TestStore(initialState: initial) {
      ModelVisibilitySettingsFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in throw failure }
    }
    defer { store.state.$visibilityByServer.withLock { $0 = [:] } }
    await store.send(.task) { $0.isLoading = true }
    await store.receive(\.modelsLoaded) {
      $0.isLoading = false
      $0.loadError = failure.localizedDescription
    }
    #expect(store.state.staleEntries.isEmpty)
  }

  @Test func undoingEveryChangeForgetsTheServer() async {
    let store = TestStore(initialState: ModelVisibilitySettingsFeature.State(server: server)) {
      ModelVisibilitySettingsFeature()
    }
    defer { store.state.$visibilityByServer.withLock { $0 = [:] } }
    await store.send(.modelToggled(mini, on: false)) {
      $0.$visibilityByServer.withLock { $0 = [self.server.persistenceID: ModelVisibility(hiddenModelIDs: [self.mini.id])] }
    }
    await store.send(.modelToggled(mini, on: true)) {
      $0.$visibilityByServer.withLock { $0 = [:] }
    }
  }
}
