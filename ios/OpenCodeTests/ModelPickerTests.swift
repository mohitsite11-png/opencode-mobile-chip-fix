import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

/// The model picker (D-20 round 7 option 1): the list's sections, the level
/// scale the meter and its panel step through, the meter's press, and picks
/// that wait for the next send.
@MainActor
struct ModelPickerTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private let cirrusZen = OpenCodeModel(modelID: "cirrus-4", providerID: "opencode", name: "Cirrus 4", variants: ["low", "high"])
  private let mini = OpenCodeModel(modelID: "cirrus-4-mini", providerID: "opencode", name: "Cirrus 4 Mini")
  private let cirrusRouter = OpenCodeModel(modelID: "vendor/cirrus-4", providerID: "openrouter", name: "Cirrus 4", variants: ["low", "medium", "high", "max"])
  private let basalt = OpenCodeModel(modelID: "basalt-pro", providerID: "halcyon", name: "Basalt Pro")

  // MARK: Sections

  @Test func favoritesThenOneSectionPerProviderInTheServersOrder() {
    let sections = ModelPickerSection.sections(models: [cirrusZen, cirrusRouter, mini, basalt], favorites: [basalt.id, cirrusRouter.id])
    #expect(sections.map(\.title) == ["Favorites", "OpenCode", "OpenRouter", "Halcyon"])
    #expect(sections[0].models == [cirrusRouter, basalt])
    #expect(sections[1].models == [cirrusZen, mini])
    #expect(sections[2].models == [cirrusRouter], "A favorite stays in its provider's section too")
  }

  @Test func aModelSeveralProvidersOfferIsListedUnderEach() {
    let sections = ModelPickerSection.sections(models: [cirrusZen, cirrusRouter], favorites: [])
    #expect(sections.map(\.title) == ["OpenCode", "OpenRouter"])
    #expect(sections.flatMap(\.models).map(\.name) == ["Cirrus 4", "Cirrus 4"])
  }

  @Test func searchDropsFavoritesAndMatchesNamesAndProviders() {
    let models = [cirrusZen, cirrusRouter, mini, basalt]
    let byName = ModelPickerSection.sections(models: models, favorites: [basalt.id], filter: "basalt")
    #expect(byName.map(\.title) == ["Halcyon"])
    let byProvider = ModelPickerSection.sections(models: models, favorites: [], filter: "OpenRouter")
    #expect(byProvider.flatMap(\.models) == [cirrusRouter])
    #expect(ModelPickerSection.sections(models: models, favorites: [], filter: "zzz").isEmpty)
  }

  // MARK: Search (OC-331)

  private let sonnet45 = OpenCodeModel(modelID: "claude-sonnet-4-5-20250929", providerID: "anthropic", name: "Claude Sonnet 4.5")
  private let sonnet4 = OpenCodeModel(modelID: "claude-sonnet-4-20250514", providerID: "anthropic", name: "Claude Sonnet 4")
  private let opus = OpenCodeModel(modelID: "claude-opus-4-1", providerID: "anthropic", name: "Claude Opus 4.1")
  private let zenSonnet = OpenCodeModel(modelID: "claude-sonnet-4-5", providerID: "opencode", name: "Claude Sonnet 4.5")
  private let zenMini = OpenCodeModel(modelID: "gpt-5-mini", providerID: "opencode", name: "GPT-5 Mini")
  private let kimi = OpenCodeModel(modelID: "kimi-k2", providerID: "opencode-go", name: "Kimi K2")
  private let gpt5 = OpenCodeModel(modelID: "gpt-5", providerID: "openai", name: "GPT-5")
  private let openAIMini = OpenCodeModel(modelID: "gpt-5-mini", providerID: "openai", name: "GPT-5 Mini")
  private let routerOpus = OpenCodeModel(modelID: "anthropic/claude-opus-4.1", providerID: "openrouter", name: "Claude Opus 4.1")
  private let gemini = OpenCodeModel(modelID: "gemini-2.5-pro", providerID: "google", name: "Gemini 2.5 Pro")
  private var catalog: [OpenCodeModel] {
    [sonnet45, sonnet4, opus, zenSonnet, zenMini, kimi, gpt5, openAIMini, routerOpus, gemini]
  }

  private func search(_ query: String, favorites: Set<String> = []) -> [OpenCodeModel] {
    ModelSearch.rank(catalog, query: query, favorites: favorites)
  }

  @Test func aProvidersNameListsItsModels() {
    #expect(search("opencode") == [zenSonnet, zenMini, kimi], "OpenCode and OpenCode Go, in the server's order")
    #expect(search("OpenCode Go") == [kimi])
    #expect(search("anthropic") == [sonnet45, sonnet4, opus, routerOpus], "OpenRouter's Anthropic models by their IDs, last")
  }

  @Test func wordsMatchInAnyOrderAcrossNameAndProvider() {
    #expect(search("son 4.5") == [sonnet45, zenSonnet], "Not Sonnet 4, whose ID only has a date with 4 and 5 in it")
    #expect(search("4.5 son") == [sonnet45, zenSonnet])
    #expect(search("gpt mini") == [zenMini, openAIMini])
    #expect(search("anthropic opus") == [opus, routerOpus])
    #expect(search("opus anthropic") == [opus, routerOpus])
    #expect(search("sonnet opencode") == [zenSonnet])
    #expect(search("opencode gpt") == [zenMini])
  }

  @Test func betterMatchesComeFirstThenFavorites() {
    #expect(search("mini").first == zenMini, "A whole word before Gemini, which only contains it")
    #expect(search("mini").last == gemini)
    #expect(search("gpt mini", favorites: [openAIMini.id]) == [openAIMini, zenMini])
    #expect(search("gpt") == [zenMini, gpt5, openAIMini], "Equal matches keep the server's order")
    #expect(search("snt") == [sonnet45, sonnet4, zenSonnet], "Three letters may skip letters inside a word of the name")
    #expect(search("gpt5mini") == [zenMini, openAIMini], "Run together like the desktop's search")
    #expect(search("sonnet 5") == [sonnet45, zenSonnet], "The 5 in 4.5, not one inside Sonnet 4's date")
    #expect(search("sonnet 0929").isEmpty, "A number matches only where one starts")
  }

  @Test func emptyAndPunctuationQueriesKeepTheList() {
    #expect(search("") == catalog)
    #expect(search("  ·  ") == catalog)
    #expect(ModelSearch.normalize("Claude Sonnet 4.5") == "claude sonnet 4.5")
    #expect(ModelSearch.normalize("claude-sonnet-4-5") == "claude sonnet 4.5")
    #expect(ModelSearch.normalize("Gémini 2,5 – Pro") == "gemini 2 5 pro")
  }

  @Test func bothPickersShareTheSearch() {
    let sections = ModelPickerSection.sections(models: catalog, favorites: [opus.id], filter: "anthropic opus")
    #expect(sections.map(\.title) == ["Anthropic", "OpenRouter"])
    var plain = state(model: nil)
    plain.models = catalog
    plain.modelFilter = "anthropic opus"
    #expect(plain.filteredModels == [opus, routerOpus])
    #expect(plain.modelSections.map(\.title) == ["Anthropic", "OpenRouter"])
  }

  // MARK: Level scale

  @Test func levelsRunFromTheDefaultUpThroughTheSortedVariants() {
    let scale = ModelLevelScale(variants: ["high", "default", "low", "max", "medium"])
    #expect(scale.levels == [nil, "low", "medium", "high", "max"])
    #expect(scale.variants == ["low", "medium", "high", "max"])
    #expect(scale.isAdjustable)
    #expect(!ModelLevelScale(variants: []).isAdjustable)
    #expect(scale.index(of: "default") == 0)
    #expect(scale.index(of: "ultra") == 0, "A level the model no longer offers reads as its default")
    #expect(scale.stepped(from: "high", by: 1) == "max")
    #expect(scale.stepped(from: "max", by: 1) == "max")
    #expect(scale.stepped(from: nil, by: -1) == nil)
    #expect(ModelLevelScale.label(nil) == "Default")
    #expect(ModelLevelScale.label("xhigh") == "Extra High")
  }

  @Test func scrubbingStepsOneLevelPerThirtyPointsFromWhereTheHoldBegan() {
    let scale = ModelLevelScale(variants: ["low", "medium", "high", "max"])
    #expect(scale.scrubIndex(from: 3, translation: 14) == 3, "Under half a step stays put")
    #expect(scale.scrubIndex(from: 3, translation: 16) == 4)
    #expect(scale.scrubIndex(from: 3, translation: -61) == 1)
    #expect(scale.scrubIndex(from: 3, translation: 400) == 4)
    #expect(scale.scrubIndex(from: 3, translation: -400) == 0)
  }

  // MARK: Swipe ownership

  /// A drag over the composer that began on the level stays the level's to
  /// its last callback, even after the level's own gesture has let go.
  @Test func aDragKeepsTheOwnerItStartedWith() {
    let ownership = ComposerSwipeOwnership()
    let start = CGPoint(x: 40, y: 10)
    #expect(ownership.yields(startLocation: start, yieldsNow: true))
    #expect(ownership.yields(startLocation: start, yieldsNow: false), "The level let go first: still its drag")
    ownership.ended()
    #expect(!ownership.yields(startLocation: start, yieldsNow: false), "The next drag decides afresh")
    #expect(!ownership.yields(startLocation: CGPoint(x: 41, y: 10), yieldsNow: false))
    #expect(ownership.yields(startLocation: CGPoint(x: 90, y: 10), yieldsNow: true), "A new start decides afresh")
  }

  /// The list's rests: medium about half the large reach (never under
  /// 300 pt), a throw settling at the nearer rest or closing well below
  /// medium, and a pull past large rubber-banding.
  @Test func theListRestsLikeASheetsDetents() {
    let rests = ModelListDetent.Rests(large: 800)
    #expect(rests.medium == 400)
    #expect(ModelListDetent.Rests(large: 420).medium == 300)
    #expect(ModelListDetent.Rests(large: 200).medium == 200, "Never above large")
    #expect(ModelListDetent.rest(projected: 700, rests: rests) == .large)
    #expect(ModelListDetent.rest(projected: 520, rests: rests) == .medium)
    #expect(ModelListDetent.rest(projected: 230, rests: rests) == .medium)
    #expect(ModelListDetent.rest(projected: 200, rests: rests) == nil, "Thrown well below medium, it closes")
    #expect(ModelListDetent.reach(resting: 400, drag: 100, full: 800) == 300)
    #expect(ModelListDetent.reach(resting: 400, drag: 500, full: 800) == 0)
    let pulled = ModelListDetent.reach(resting: 800, drag: -400, full: 800)
    #expect(pulled > 800 && pulled < 848, "Past large it gives a little, never more than 48 pt")
  }

  /// A drag that begins mid-spring starts from where the glass is drawn,
  /// not from the rest it's heading for, and keeps that start; a drag the
  /// system cancels (no throw) settles at the nearer rest, never in between.
  @Test func aDragCatchesTheGlassWhereItIsAndACancelledOneSettles() {
    let first = ModelListDetent.drag(nil, drawnReach: 523, translation: 4)
    #expect(first == .init(start: 523, translation: 4), "Caught mid-spring at 523, not at a rest")
    #expect(ModelListDetent.reach(resting: first.start, drag: first.translation, full: 800) == 519, "No jump")
    let later = ModelListDetent.drag(first, drawnReach: 610, translation: -30)
    #expect(later.start == 523, "Later moves keep the catch")
    let rests = ModelListDetent.Rests(large: 800)
    #expect(ModelListDetent.rest(projected: 523 - 0, rests: rests) == .medium, "Let go (or cancelled) nearer medium")
    #expect(ModelListDetent.rest(projected: 700 - 0, rests: rests) == .large)
  }

  /// A drag the system cancels settles from where the finger left the glass,
  /// not from where it caught it: dragged from Half nearly to Full, it stays Full.
  @Test func aCancelledDragSettlesFromWhereTheFingerLeftIt() {
    let rests = ModelListDetent.Rests(large: 800)
    let nearlyFull = ModelListDetent.Drag(start: 400, translation: -360)
    #expect(ModelListDetent.settle(nearlyFull, predictedTranslation: nil, rests: rests) == .large)
    let barely = ModelListDetent.Drag(start: 400, translation: -60)
    #expect(ModelListDetent.settle(barely, predictedTranslation: nil, rests: rests) == .medium)
    let downFar = ModelListDetent.Drag(start: 400, translation: 260)
    #expect(ModelListDetent.settle(downFar, predictedTranslation: nil, rests: rests) == nil, "Left well below medium, it closes")
    #expect(ModelListDetent.settle(nearlyFull, predictedTranslation: 0, rests: rests) == .medium, "A throw's own prediction wins when there is one")
  }

  /// VoiceOver's grabber reads and adjusts the rest like a sheet's.
  @Test func theGrabberAdjustsTheRest() {
    #expect(ModelListDetent.medium.accessibilityValue == "Half")
    #expect(ModelListDetent.large.accessibilityValue == "Full")
    #expect(ModelListDetent.medium.adjusted(.increment) == .large)
    #expect(ModelListDetent.large.adjusted(.decrement) == .medium)
    #expect(ModelListDetent.large.adjusted(.increment) == .large)
  }

  /// One restore at a time: scheduling another or cancelling drops it.
  @Test func aFocusRestoreRunsOnceUnlessCancelled() async throws {
    let restore = ComposerFocusRestore()
    var runs: [String] = []
    restore.schedule(after: .milliseconds(30)) { runs.append("first") }
    restore.schedule(after: .milliseconds(30)) { runs.append("second") }
    try await Task.sleep(for: .milliseconds(150))
    #expect(runs == ["second"])
    restore.schedule(after: .milliseconds(30)) { runs.append("third") }
    restore.cancel()
    try await Task.sleep(for: .milliseconds(150))
    #expect(runs == ["second"])
  }

  /// D-65 option 3: level j of n fills j/n of the arc, so the lowest is never
  /// empty and the highest always full, at any count; Default fills to the
  /// middle, dimmed.
  @Test func theArcFillsToTheLevelAtAnyCount() {
    for levels in 1...6 {
      let count = levels + 1
      #expect(LevelArc.pose(index: 1, count: count).fill > 0)
      #expect(LevelArc.pose(index: levels, count: count) == (1, 1))
      let fills = (1...levels).map { LevelArc.pose(index: $0, count: count).fill }
      #expect(fills == fills.sorted() && Set(fills).count == levels, "Each level fills further")
      let standard = LevelArc.pose(index: 0, count: count)
      #expect(standard.lit < 1 && standard.fill > 0.5 - 0.001 && standard.fill <= 1, "Default reads dimmed, about halfway")
    }
    #expect(LevelArc.pose(index: 0, count: 5) == (0.625, 0.45))
    #expect(LevelArc.start(span: 240) == 150, "From bottom left, over the top, to bottom right")
    let rect = CGRect(x: 0, y: 0, width: 20, height: 20)
    #expect(LevelArc(fill: 0, span: 240).path(in: rect).isEmpty)
    let full = LevelArc(fill: 1, span: 240).path(in: rect).boundingRect
    #expect(abs(full.midX - 10) < 0.01 && full.minY > 1 && full.maxY < 19, "Centred in its box")
    #expect(LevelScrubberTunables.arcStroke.value == 2.45 && LevelScrubberTunables.arcSpan.value == 240)
  }

  @Test func theBackdropIsStrongestOverTheComposerAndGoneAtBothEnds() {
    let band = ProgressiveBlur.strengths(.band(0.46...0.66), samples: 50)
    #expect(band.first == 0 && band.last == 0)
    #expect(band[28] == 1)
  }

  // MARK: Reducer

  private func state(model: OpenCodeModelRef?) -> SessionFeature.State {
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now, model: model)
    var state = SessionFeature.State(server: server, session: session)
    state.models = [cirrusZen, cirrusRouter, mini, basalt]
    return state
  }

  /// Opening the list from the composer refreshes the catalog, but no sheet.
  @Test func openingTheListRefreshesTheCatalogWithoutASheet() async {
    var initial = state(model: cirrusZen.ref(variant: "high"))
    initial.modelFilter = "old search"
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [self.cirrusZen, self.basalt], defaultModel: nil) }
    }
    await store.send(.modelListOpened)
    await store.receive(\.modelsResponse.success) {
      $0.models = [self.cirrusZen, self.basalt]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.basalt]) }
    }
    #expect(store.state.activePicker == nil)
  }

  /// The catalog refresh arrives after the list has grown, maybe after a
  /// query was typed: it never touches the search. Folding the list away
  /// clears it, so the next opening starts empty.
  @Test func openingKeepsATypedQueryAndClosingClearsIt() async {
    // "bas" typed into Search Models before the deferred refresh is sent.
    var typed = state(model: cirrusZen.ref(variant: "high"))
    typed.modelFilter = "bas"
    let store = TestStore(initialState: typed) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [self.cirrusZen, self.basalt], defaultModel: nil) }
    }
    await store.send(.modelListOpened)
    await store.receive(\.modelsResponse.success) {
      $0.models = [self.cirrusZen, self.basalt]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.basalt]) }
    }
    #expect(store.state.modelFilter == "bas", "A query typed before the refresh lands is kept")
    await store.send(.modelListClosed) { $0.modelFilter = "" }
  }

  /// A pick from a provider's section, and a level from the meter, only change
  /// the composer: both wait for the next send (no `switchModel` here).
  @Test func picksAndLevelsWaitForTheNextSend() async {
    let store = TestStore(initialState: state(model: cirrusZen.ref(variant: "high"))) { SessionFeature() }
    #expect(store.state.currentLevelScale?.levels == [nil, "low", "high"])
    #expect(store.state.currentLevel == "high")

    // Another provider's Cirrus 4 offers High too, so it keeps it.
    await store.send(.modelPicked(cirrusRouter)) {
      $0.currentModel = self.cirrusRouter.ref(variant: "high")
      $0.pendingModel = self.cirrusRouter.ref(variant: "high")
    }
    #expect(store.state.currentLevelScale?.count == 5)
    await store.send(.variantPicked("max")) {
      $0.currentModel = self.cirrusRouter.ref(variant: "max")
      $0.pendingModel = self.cirrusRouter.ref(variant: "max")
    }
    // A model with no levels has no meter.
    await store.send(.modelPicked(mini)) {
      $0.currentModel = self.mini.ref
      $0.pendingModel = self.mini.ref
    }
    #expect(store.state.currentLevelScale == nil)
  }

  @Test func holdingARowFavoritesThatProvidersModel() async {
    let store = TestStore(initialState: state(model: nil)) { SessionFeature() }
    await store.send(.toggleFavoriteModel(cirrusRouter)) {
      $0.$favoriteModelIDs.withLock { $0 = [self.cirrusRouter.id] }
    }
    #expect(store.state.modelSections.first?.title == "Favorites")
    #expect(store.state.modelSections.first?.models == [cirrusRouter])
    await store.send(.toggleFavoriteModel(cirrusRouter)) {
      $0.$favoriteModelIDs.withLock { $0 = [] }
    }
  }

  /// The default plain picker sheet: favorites sort ahead of the rest, the
  /// composer chip names the model and its thinking variant ("Cirrus 4 · High"),
  /// choosing a variant from the Thinking menu keeps the sheet open, and
  /// choosing a model closes it.
  @Test func plainPickerSheetSortsFavoritesAndKeepsSheetOpenWhenChangingThinking() async {
    var initial = state(model: cirrusZen.ref(variant: "high"))
    initial.$favoriteModelIDs.withLock { $0 = [basalt.id] }
    defer { initial.$favoriteModelIDs.withLock { $0 = [] } }
    initial.modelFilter = "stale"
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in
        OpenCodeModelCatalog(models: [self.cirrusZen, self.cirrusRouter, self.mini, self.basalt], defaultModel: nil)
      }
    }
    #expect(store.state.currentModelLabel == "Cirrus 4 · High")
    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.modelFilter = ""
    }
    await store.receive(\.modelsResponse.success) {
      $0.$modelDisplayNamesByServer.withLock {
        $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.cirrusRouter, self.mini, self.basalt])
      }
    }
    #expect((store.state.favoriteModels + store.state.unfavoriteModels).map(\.id) == [
      basalt.id, cirrusZen.id, cirrusRouter.id, mini.id,
    ])
    await store.send(.variantPicked("low")) {
      $0.currentModel = self.cirrusZen.ref(variant: "low")
      $0.pendingModel = self.cirrusZen.ref(variant: "low")
    }
    #expect(store.state.activePicker == .model, "Changing Thinking keeps the Model sheet open")
    #expect(store.state.currentModelLabel == "Cirrus 4 · Low")
    await store.send(.modelPicked(cirrusRouter)) {
      $0.currentModel = self.cirrusRouter.ref(variant: "low")
      $0.pendingModel = self.cirrusRouter.ref(variant: "low")
      $0.activePicker = nil
    }
  }

  /// Opening the model picker while the initial model catalog fetch is still
  /// in flight cancels the hung request and starts a fresh fetch instead of
  /// dropping the retry behind `isLoadingModels`.
  @Test func openingPickerWhileLoadingRestartsModelCatalogFetchAndCancelsHungLoad() async {
    let attempts = LockIsolated(0)
    let firstCancelled = LockIsolated(false)
    let firstStarted = AsyncStream.makeStream(of: Void.self)

    var initial = state(model: nil)
    initial.models = []
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          firstStarted.continuation.yield()
          await withTaskCancellationHandler {
            while !Task.isCancelled {
              try? await Task.sleep(for: .seconds(60))
            }
          } onCancel: {
            firstCancelled.setValue(true)
          }
          throw OpenCodeClientError(message: "Cancelled")
        }
        return OpenCodeModelCatalog(models: [self.cirrusZen, self.basalt], defaultModel: self.cirrusZen)
      }
    }

    // Initial load begins when the picker opens the first time.
    await store.send(.modelListOpened) {
      $0.isLoadingModels = true
    }
    var iterator = firstStarted.stream.makeAsyncIterator()
    await iterator.next()
    #expect(attempts.value == 1)

    // Reopening the picker while `isLoadingModels` is still true restarts the
    // request cleanly rather than returning `.none`.
    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [self.cirrusZen, self.basalt]
      $0.currentModel = self.cirrusZen.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.basalt]) }
    }
    #expect(attempts.value == 2)
    #expect(firstCancelled.value)
  }

  /// A plugin's models landed after the first read (`model.updated`): the
  /// list is read again and replaces the partial one, and a burst of changes
  /// cancels the read in flight and ends in one answer.
  @Test func aCatalogChangeReadsTheModelsAgainOnceAcrossABurst() async {
    let attempts = LockIsolated(0)
    let firstStarted = AsyncStream.makeStream(of: Void.self)
    var initial = state(model: cirrusZen.ref)
    initial.models = [cirrusZen]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          firstStarted.continuation.yield()
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
          }
          throw OpenCodeClientError(message: "Cancelled")
        }
        return OpenCodeModelCatalog(models: [self.cirrusZen, self.basalt], defaultModel: nil)
      }
    }
    await store.send(.catalogChanged(.models))
    var iterator = firstStarted.stream.makeAsyncIterator()
    await iterator.next()
    await store.send(.catalogChanged(.models))
    await store.receive(\.modelsResponse.success) {
      $0.models = [self.cirrusZen, self.basalt]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.basalt]) }
    }
    #expect(attempts.value == 2)
  }

  /// An empty first answer (a cold server's plugins still loading) leaves
  /// the list empty; the change that follows fills it.
  @Test func aCatalogChangeFillsAListThatCameBackEmpty() async {
    let models = LockIsolated<[OpenCodeModel]>([])
    var initial = state(model: cirrusZen.ref)
    initial.models = []
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: models.value, defaultModel: nil) }
    }
    await store.send(.modelListOpened) { $0.isLoadingModels = true }
    await store.receive(\.modelsResponse.success) { $0.isLoadingModels = false }

    models.setValue([cirrusZen, basalt])
    await store.send(.catalogChanged(.models)) { $0.isLoadingModels = true }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [self.cirrusZen, self.basalt]
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen, self.basalt]) }
    }
  }

  /// A failed model catalog fetch records `modelsLoadError` rather than
  /// leaving an indistinguishable empty state, and retrying clears the error.
  @Test func failedModelCatalogRecordsErrorAndRetriesOnReopen() async {
    let shouldFail = LockIsolated(true)
    let timeoutError = OpenCodeClientError(message: "The request timed out.")
    var initial = state(model: nil)
    initial.models = []
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        if shouldFail.value {
          throw timeoutError
        }
        return OpenCodeModelCatalog(models: [self.cirrusZen], defaultModel: self.cirrusZen)
      }
    }

    await store.send(.modelListOpened) {
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.failure) {
      $0.isLoadingModels = false
      $0.modelsLoadError = timeoutError.localizedDescription
    }

    shouldFail.setValue(false)
    await store.send(.modelListOpened) {
      $0.isLoadingModels = true
      $0.modelsLoadError = nil
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [self.cirrusZen]
      $0.currentModel = self.cirrusZen.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [self.cirrusZen]) }
    }
  }

  @Test func searchableSheetsAvoidForcedNavigationBarDrawerOnMac() throws {
    #expect(
      String(describing: SearchFieldPlacement.alwaysVisibleDrawer(isiOSAppOnMac: false))
        == String(describing: SearchFieldPlacement.navigationBarDrawer(displayMode: .always))
    )
    #expect(
      String(describing: SearchFieldPlacement.alwaysVisibleDrawer(isiOSAppOnMac: true))
        == String(describing: SearchFieldPlacement.automatic)
    )
    #expect(
      String(describing: SearchFieldPlacement.alwaysVisibleDrawer(isiOSAppOnMac: false))
        != String(describing: SearchFieldPlacement.alwaysVisibleDrawer(isiOSAppOnMac: true))
    )

    let root = try SessionHeaderStyleTests.resolveRepoRoot()
    for relativePath in [
      "OpenCode/Session/SessionView.swift",
      "OpenCode/Session/ComposerViews.swift",
      "OpenCode/Session/DictationViews.swift",
      "OpenCode/Session/SessionHeaderBackdrop.swift",
      "OpenCode/Session/SessionTranscriptView.swift",
      "OpenCode/Session/SessionView+Header.swift",
      "OpenCode/Session/SessionView+Composer.swift",
      "OpenCode/Session/SessionView+ComposerControls.swift",
      "OpenCode/Session/SessionView+ModelPicker.swift",
      "OpenCode/Session/SessionView+Attachments.swift",
      "OpenCode/Session/SessionView+PhotoSheet.swift",
      "OpenCode/Session/DraftProjects.swift",
      "OpenCodeShare/ShareView.swift",
    ] {
      let source = try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
      #expect(
        !source.contains("placement: .navigationBarDrawer(displayMode: .always)"),
        "\(relativePath) must guard .navigationBarDrawer(displayMode: .always) on Mac ('Designed for iPad')"
      )
    }
  }

  // MARK: - Model names and levels (OC-397)

  private let opus55 = OpenCodeModel(modelID: "claude-opus-5-5", providerID: "anthropic", name: "Claude Opus 5.5", variants: ["low", "medium", "high", "max"])
  private let sonnet55Anthropic = OpenCodeModel(modelID: "claude-sonnet-5-5", providerID: "anthropic", name: "Claude Sonnet 5.5", variants: ["low", "medium", "high"])
  private let sonnet55Zen = OpenCodeModel(modelID: "claude-sonnet-5-5", providerID: "opencode", name: "Claude Sonnet 5.5", variants: ["low", "medium", "high"])
  private let argon = OpenCodeModel(modelID: "gemini-4-argon", providerID: "console-google", name: "Gemini 4 Argon", variants: ["low", "medium", "high"])
  private let astra = OpenCodeModel(modelID: "gpt-6-astra", providerID: "openai", name: "GPT-6 Astra", variants: ["low", "medium", "high", "xhigh"])
  private let haiku = OpenCodeModel(modelID: "claude-haiku-4-5", providerID: "anthropic", name: "Claude Haiku 4.5")

  @Test func shortNamesStripRedundantVendorWordsAndDisambiguateSharedShortNames() {
    #expect(opus55.shortName == "Opus 5.5")
    #expect(sonnet55Anthropic.shortName == "Sonnet 5.5")
    #expect(argon.shortName == "Gemini 4 Argon", "Single-word family before a version digit stays intact")
    let googleArgon = OpenCodeModel(modelID: "gemini-4-argon", providerID: "console-google", name: "Google Gemini 4 Argon")
    #expect(googleArgon.shortName == "Gemini 4 Argon", "Redundant provider word is stripped")
    #expect(astra.shortName == "GPT-6 Astra", "Hyphenated GPT-6 stays whole")
    let zenModel = OpenCodeModel(modelID: "opencode-zen", providerID: "opencode", name: "OpenCode Zen")
    #expect(zenModel.shortName == "Zen")
    let models = [opus55, sonnet55Anthropic, sonnet55Zen, argon, astra]
    #expect(models.ambiguousShortNames == ["Sonnet 5.5"], "Only Sonnet 5.5 is offered by two providers")
    #expect(ModelProviderGroup.title(for: "opencode") == "OpenCode")
    #expect(ModelProviderGroup.title(for: "opencode-go") == "OpenCode Go")
    #expect(ModelProviderGroup.canonicalVendorTitle(for: "console-google") == "Google")
    #expect(ModelProviderGroup.title(for: "console-google") == "Console Google", "The old picker keeps main's titles")
    #expect(ModelProviderGroup.title(for: "fireworks-ai") == "Fireworks Ai")
    #expect(ModelProviderGroup.canonicalVendorTitle(for: "fireworks-ai") == "Fireworks AI")
  }

  /// New Model Picker (OC-469): Recent sits between Favorites and the
  /// providers, most recent first, without favorites, up to its limit, and
  /// goes while searching, as Favorites does.
  @Test func theSheetsRecentSitsAfterFavoritesWithoutThemUpToItsLimit() {
    let models = [opus55, sonnet55Anthropic, argon, astra, haiku]
    let recents = [opus55.id, "gone/model", argon.id, astra.id, haiku.id, sonnet55Anthropic.id]
    let sections = ModelPickerSection.sections(models: models, favorites: [opus55.id], recents: recents, recentLimit: 3)
    #expect(sections.map(\.title) == ["Favorites", "Recent", "Anthropic", "Console Google", "OpenAI"])
    #expect(sections[0].models == [opus55])
    #expect(sections[1].models == [argon, astra, haiku], "Up to 3, most recent first, skipping favorites and models no longer listed")
    #expect(sections[2].models == [opus55, sonnet55Anthropic, haiku], "Providers still list every model")

    let searching = ModelPickerSection.sections(models: models, favorites: [opus55.id], filter: "argon", recents: recents, recentLimit: 3)
    #expect(!searching.contains { $0.kind == .recent || $0.kind == .favorites }, "Searching drops Recent with Favorites")
    #expect(ModelPickerSection.sections(models: models, favorites: [], recents: recents, recentLimit: 0).first?.kind != .recent)
    #expect(ModelPickerSection.sections(models: models, favorites: [], recents: [], recentLimit: 3).first?.kind != .recent)
    #expect(ModelPickerSection.sections(models: models, favorites: []).map(\.title) == ["Anthropic", "Console Google", "OpenAI"],
            "Without recents (the custom picker's list) nothing changes")
  }

  @Test func searchParsesTrailingLevelAndReturnPicksBestMatchAtThatLevel() async throws {
    let models = [opus55, sonnet55Anthropic, argon, astra, haiku]
    let parsedHigh = ModelSearch.parseLevelQuery("argon high")
    #expect(parsedHigh.terms == ["argon"] && parsedHigh.level == "high")
    let parsedMax = ModelSearch.parseLevelQuery("opus max")
    #expect(parsedMax.terms == ["opus"] && parsedMax.level == "max")
    let parsedPlain = ModelSearch.parseLevelQuery("high")
    #expect(parsedPlain.terms == ["high"] && parsedPlain.level == nil, "Single word stays a model query")

    var initial = state(model: opus55.ref(variant: "medium"))
    initial.models = models
    initial.$modelVariants.withLock { $0 = [argon.id: "low"] }
    initial.modelFilter = "argon high"

    let store = TestStore(initialState: initial) { SessionFeature() }
    let resolved = try #require(ModelSearch.resolvePick(
      store.state.models,
      query: store.state.modelFilter,
      favorites: store.state.favoriteModelIDs,
      recents: store.state.recentModelIDs
    ))
    let level = resolved.hasExplicitLevel ? resolved.variant : store.state.rememberedLevel(for: resolved.model)
    await store.send(.modelPickedWithLevel(resolved.model, level)) {
      $0.currentModel = self.argon.ref(variant: "high")
      $0.pendingModel = self.argon.ref(variant: "high")
      $0.$recentModelIDs.withLock { $0 = [self.argon.id] }
      $0.$modelVariants.withLock { $0[self.argon.id] = "high" }
    }
    #expect(store.state.currentModelShortName == "Gemini 4 Argon")
    #expect(store.state.currentChipLevelLabel == "High")
  }

  /// The chip shows no level word at the model's default level, so a long
  /// model name isn't cut off for "Default".
  @Test func theChipHidesTheDefaultLevelWord() {
    var atDefault = state(model: astra.ref(variant: nil))
    atDefault.models = [astra, haiku]
    #expect(atDefault.currentLevelScale != nil)
    #expect(atDefault.currentChipLevelLabel == nil)

    var atHigh = state(model: astra.ref(variant: "high"))
    atHigh.models = [astra]
    #expect(atHigh.currentChipLevelLabel == "High")

    var noLevels = state(model: haiku.ref(variant: nil))
    noLevels.models = [haiku]
    #expect(noLevels.currentChipLevelLabel == nil)
  }

  /// New Model Picker (OC-469): a row's level menu picks that model at the
  /// level and leaves the sheet open; tapping a row picks it and closes it.
  /// A selection only when the model or level changes.
  @Test func theSheetsLevelMenuPicksAndStaysOpenAndARowTapCloses() async {
    var initial = state(model: opus55.ref(variant: "high"))
    initial.models = [opus55, argon]
    initial.activePicker = .model
    initial.$modelVariants.withLock { $0 = [:] }
    initial.$recentModelIDs.withLock { $0 = [] }
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    await store.send(.modelLevelPicked(argon, "high")) {
      $0.currentModel = self.argon.ref(variant: "high")
      $0.pendingModel = self.argon.ref(variant: "high")
      $0.$modelVariants.withLock { $0[self.argon.id] = "high" }
      $0.$recentModelIDs.withLock { $0 = [self.argon.id] }
    }
    #expect(log.value == ["selection"])
    await store.send(.modelLevelPicked(argon, "high"))
    #expect(log.value == ["selection"], "Re-choosing the shown level is quiet")
    await store.send(.modelPickedWithLevel(opus55, "high")) {
      $0.currentModel = self.opus55.ref(variant: "high")
      $0.pendingModel = self.opus55.ref(variant: "high")
      $0.$modelVariants.withLock { $0[self.opus55.id] = "high" }
      $0.$recentModelIDs.withLock { $0 = [self.opus55.id, self.argon.id] }
      $0.activePicker = nil
    }
    #expect(log.value == ["selection", "selection"])
  }

  @Test func aPickFromALevelDragThatTickedIsQuietOnRelease() async {
    var initial = state(model: opus55.ref(variant: "high"))
    initial.models = [opus55, argon]
    initial.$modelVariants.withLock { $0 = [:] }
    initial.$recentModelIDs.withLock { $0 = [] }
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    // The drag ticked each stop it crossed; letting go adds no selection.
    await store.send(.modelPickedWithLevel(argon, "high", ticked: true)) {
      $0.currentModel = self.argon.ref(variant: "high")
      $0.pendingModel = self.argon.ref(variant: "high")
      $0.$modelVariants.withLock { $0[self.argon.id] = "high" }
      $0.$recentModelIDs.withLock { $0 = [self.argon.id] }
    }
    #expect(log.value.isEmpty)
  }

  @Test func aRowLevelIsASelectionOnlyWhenTheLevelChanges() async {
    var initial = state(model: opus55.ref(variant: "high"))
    initial.models = [opus55, argon]
    initial.$modelVariants.withLock { $0 = [self.opus55.id: "low"] }
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    // The current model's shown level is already High: only its memory catches up.
    await store.send(.modelRowLevelChanged(opus55, "high")) {
      $0.pendingModel = self.opus55.ref(variant: "high")
      $0.$modelVariants.withLock { $0[self.opus55.id] = "high" }
    }
    await store.send(.modelRowLevelChanged(opus55, "high"))
    #expect(log.value.isEmpty)
    await store.send(.modelRowLevelChanged(argon, "low")) {
      $0.$modelVariants.withLock { $0[self.argon.id] = "low" }
    }
    #expect(log.value == ["selection"])
  }

}
