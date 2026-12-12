import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A new session's project (D-34): the recent projects above the composer,
/// the Project sheet, and folders browsed on the server.
@MainActor
struct NewSessionDraftTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let projects = (1...7).map { OpenCodeProject(id: "p\($0)", name: "project-\($0)", directory: "/srv/code/project-\($0)") }
  private let start = FolderBrowserFeature.Route(path: nil)

  private func draft(_ project: OpenCodeProject? = nil, text: String = "") -> SessionFeature.State {
    var state = SessionFeature.State(server: server, draftProject: project ?? projects[0], projects: projects)
    state.draft = text
    return state
  }

  /// Nothing in these tests may create a session or send a prompt.
  private func noSends(_ dependencies: inout DependencyValues) {
    dependencies.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
      Issue.record("Choosing a project must not create a session")
      throw OpenCodeClientError(message: "Unexpected")
    }
    dependencies.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Choosing a project must not send") }
  }

  private func listing(_ directory: String, _ folders: [String]) -> OpenCodeDirectoryListing {
    OpenCodeDirectoryListing(directory: directory, folders: folders)
  }

  // MARK: Recent projects

  @Test func visibleProjectSlotsSurviveRecencyRefreshesAndRepeatedPicks() {
    var order = DraftProjectOrder()
    let identity = draft().taskIdentity
    order.update(Array(projects.prefix(5)), chosen: projects[0], identity: identity)
    let original = order.projects.map(\.directory)
    order.update(Array(projects.prefix(5).reversed()), chosen: projects[3], identity: identity)
    #expect(order.projects.map(\.directory) == original)

    // A folder outside the five replaces only the last slot, rather than
    // pushing four visible rows down. Selecting a retained row keeps it there.
    order.update([projects[6]] + Array(projects.prefix(4)), chosen: projects[6], identity: identity)
    #expect(order.projects.map(\.id) == ["p1", "p2", "p3", "p4", "p7"])
    order.update(Array(projects.prefix(5)), chosen: projects[1], identity: identity)
    #expect(order.projects.map(\.id) == ["p1", "p2", "p3", "p4", "p7"])
    order.update(Array(projects.prefix(5)), chosen: projects[4], identity: identity)
    #expect(order.projects.map(\.id) == ["p1", "p2", "p3", "p4", "p5"])
  }

  @Test func visibleProjectSlotsUseDirectoryIdentityAndFillAnInitiallyEmptyDraft() {
    var order = DraftProjectOrder()
    let identity = draft().taskIdentity
    order.update([], chosen: nil, identity: identity)
    order.update([], chosen: projects[0], identity: identity)
    order.update(Array(projects.prefix(5)), chosen: projects[0], identity: identity)
    let renamed = OpenCodeProject(id: "new-id", name: "Renamed", directory: projects[2].directory)
    order.update([renamed] + projects, chosen: renamed, identity: identity)
    #expect(order.projects.count == 5)
    #expect(order.projects[2] == renamed)
  }

  /// The Project sheet lists a folder once even when the server has it
  /// under two projects (TestFlight build 640 showed `/` twice).
  @Test func projectSheetListsEachFolderOnce() {
    let root = OpenCodeProject(id: "global", name: "/", directory: "/")
    let rootAgain = OpenCodeProject(id: "root-git", name: "/", directory: "/")
    let copy = OpenCodeProject(id: "p1-again", name: "project-1", directory: projects[0].directory)
    var state = draft()
    state.projects = [root, projects[0], rootAgain, copy, projects[1]]
    #expect(state.filteredProjects.map(\.id) == ["global", "p1", "p2"])
    state.projectFilter = "project"
    #expect(state.filteredProjects.map(\.id) == ["p1", "p2"])
  }

  @Test func aNewDraftVisitRestoresCurrentProjectRecency() {
    var home = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    let first = home.makeDraft()
    var order = DraftProjectOrder()
    order.update(first.recentProjects, chosen: first.draftProject, identity: first.taskIdentity)
    let original = order.projects

    home.sessions = [OpenCodeSession(
      id: "ses_recent", title: "Recent", projectID: projects[6].id,
      directory: projects[6].directory, updatedAt: Date(timeIntervalSince1970: 100)
    )]
    let next = home.makeDraft()
    #expect(next.taskIdentity != first.taskIdentity)
    // A refresh within the original visit must still leave its slots alone.
    order.update(next.recentProjects, chosen: nil, identity: first.taskIdentity)
    #expect(order.projects == original)
    order.update(next.recentProjects, chosen: next.draftProject, identity: next.taskIdentity)
    #expect(order.projects == next.recentProjects)
    #expect(order.projects != original)
  }

  /// Settings › Sessions › Start In: Default Directory (the default) starts
  /// in the folder the server was started in; Recent Project, or a server
  /// that hasn't said, in the project with the newest session. A folder
  /// asked for wins either way.
  @Test func newSessionsStartInTheServersDefaultDirectoryUnlessSetOtherwise() {
    let snapshot = OpenCodeHomeSnapshot(projects: projects, sessions: [], activeSessionIDs: [], defaultDirectory: "/home/me")
    var home = HomeFeature.State(server: server, snapshot: snapshot)
    #expect(home.makeDraft().draftProject?.directory == "/home/me")
    #expect(home.makeDraft().recentProjects.first?.directory == "/home/me")
    #expect(home.makeDraft(directory: projects[3].directory).draftProject == projects[3])

    @Shared(.newSessionStart) var start
    $start.withLock { $0 = .recentProject }
    defer { $start.withLock { $0 = .defaultDirectory } }
    #expect(home.makeDraft().draftProject == projects[0])

    $start.withLock { $0 = .defaultDirectory }
    home.defaultDirectory = nil
    #expect(home.makeDraft().draftProject == projects[0])
  }

  /// A new draft carries the model of the person's last session here, for
  /// when the phone has no pick of its own (`newSessionModel`).
  @Test func aNewDraftCarriesTheLastSessionsModel() {
    let opus = OpenCodeModelRef(id: "opus", providerID: "example", variant: "high")
    let sessions = [
      OpenCodeSession(id: "old", title: "Old", projectID: "p1", directory: projects[0].directory, updatedAt: Date(timeIntervalSince1970: 10),
                      model: OpenCodeModelRef(id: "older", providerID: "example")),
      OpenCodeSession(id: "new", title: "New", projectID: "p2", directory: projects[1].directory, updatedAt: Date(timeIntervalSince1970: 20), model: opus),
    ]
    let snapshot = OpenCodeHomeSnapshot(projects: projects, sessions: sessions, activeSessionIDs: [], defaultDirectory: "/home/me")
    var home = HomeFeature.State(server: server, snapshot: snapshot)
    #expect(home.makeDraft().lastSessionModel == opus)
    home.sessions = []
    #expect(home.makeDraft().lastSessionModel == nil)
  }

  @Test func aServerChangeDropsEveryPreviousProjectSlot() {
    let first = draft()
    let otherServer = OpenCodeServer(url: "http://localhost:10", username: "", password: "")
    var next = SessionFeature.State(server: otherServer, draftProject: nil, projects: [], visit: first.visit)
    #expect(next.taskIdentity.visit == first.taskIdentity.visit)
    #expect(next.taskIdentity != first.taskIdentity)
    var order = DraftProjectOrder()
    order.update(first.recentProjects, chosen: first.draftProject, identity: first.taskIdentity)

    // An empty snapshot must clear old folders immediately, even before loading.
    order.update(next.recentProjects, chosen: next.draftProject, identity: next.taskIdentity)
    #expect(order.projects.isEmpty)
    let folder = OpenCodeProject.folder("/other-server/work", among: [])
    next.projects = [folder]
    next.draftProject = folder
    order.update(next.recentProjects, chosen: next.draftProject, identity: next.taskIdentity)
    #expect(order.projects == [folder])

    // Switching directly between populated drafts resets all five slots too.
    order.update(first.recentProjects, chosen: first.draftProject, identity: first.taskIdentity)
    #expect(order.projects == first.recentProjects)
    order.update(next.recentProjects, chosen: next.draftProject, identity: next.taskIdentity)
    #expect(order.projects == [folder])
  }

  @Test func theListShowsTheFiveMostRecentProjects() {
    #expect(draft().recentProjects.map(\.id) == ["p1", "p2", "p3", "p4", "p5"])
    #expect(draft(projects[3]).recentProjects.map(\.id) == ["p1", "p2", "p3", "p4", "p5"], "A recent choice keeps its place")
  }

  @Test func aChosenProjectOutsideTheFiveLeadsTheList() {
    #expect(draft(projects[6]).recentProjects.map(\.id) == ["p7", "p1", "p2", "p3", "p4"])
    let folder = OpenCodeProject.folder("/srv/scratch", among: projects)
    #expect(draft(folder).recentProjects.map(\.name) == ["scratch", "project-1", "project-2", "project-3", "project-4"])
  }

  @Test func aFolderAlreadyListedByDirectoryIsntListedTwice() {
    var twin = projects
    twin.insert(OpenCodeProject(id: "other-id", name: "project-2 copy", directory: projects[1].directory), at: 2)
    var state = draft()
    state.projects = twin
    #expect(state.recentProjects.map(\.id) == ["p1", "p2", "p3", "p4", "p5"], "One row per directory")
    state.draftProject = OpenCodeProject(id: "folder:/srv/code/project-2", name: "project-2", directory: projects[1].directory)
    #expect(state.recentProjects.map(\.id) == ["p1", "p2", "p3", "p4", "p5"], "A folder that is a listed project's directory keeps its place")
  }

  @Test func onceTheFirstSendLeavesTheProjectStays() async {
    var state = draft(projects[0])
    state.outboxDraftID = "msg_first"
    state.items = [.userText(id: "msg_first", text: "Fix the build")]
    state.activePicker = .project
    state.folderBrowser = FolderBrowserFeature.State(server: server)
    #expect(!state.canChooseProject)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { noSends(&$0) }
    // A pick that lands mid-flight closes the sheet and changes nothing.
    await store.send(.projectPicked(projects[3])) {
      $0.activePicker = nil
    }
    #expect(store.state.draftProject == projects[0])
    await store.send(.projectButtonTapped)
    #expect(store.state.activePicker == nil)
  }

  @Test func theSessionArrivingClosesTheProjectSheet() async {
    var state = draft(projects[0])
    state.openProjectPicker()
    let initialIdentity = state.taskIdentity
    let created = OpenCodeSession(id: "ses_new", title: "New session", projectID: "p1", directory: projects[0].directory, updatedAt: .distantPast)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionCreated(created))
    #expect(store.state.taskIdentity == initialIdentity, "A draft becoming its created session keeps its taskIdentity so .task does not re-run")
    #expect(store.state.activePicker == nil)
    await store.send(.projectPickerDismissed)
    #expect(store.state.folderBrowser == nil)
    #expect(!store.state.canChooseProject)
    await store.skipInFlightEffects()
  }

  @Test func aDraftTheVoiceAgentOpensInAFolderStartsThere() {
    let project = OpenCodeProject(id: "p1", name: "project-1", directory: "/srv/code/project-1")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [project], sessions: [], activeSessionIDs: []))
    let known = home.makeDraft(directory: "/srv/code/project-1")
    #expect(known.draftProject == project)
    let folder = home.makeDraft(directory: "/srv/scratch")
    #expect(folder.draftProject == OpenCodeProject(id: "folder:/srv/scratch", name: "scratch", directory: "/srv/scratch"),
            "Not the first project")
    #expect(home.makeDraft().draftProject == project)
  }

  /// Every entry point that opens a fresh draft from an existing draft
  /// advances `taskIdentity` so `SessionView`'s `.task(id: store.taskIdentity)`
  /// runs once and loads `models`.
  @Test func everyDraftFromADraftGetsAFreshTaskIdentityAndLoadsModels() async {
    let model = OpenCodeModel(
      modelID: "cirrus-4",
      providerID: "opencode",
      name: "Cirrus 4",
      variants: ["low", "high"]
    )
    let prior = OpenCodeSession(
      id: "ses_prior",
      title: "Prior session",
      projectID: projects[0].id,
      directory: projects[0].directory,
      updatedAt: .distantPast,
      model: model.ref(variant: "high")
    )
    let catalog = OpenCodeModelCatalog(models: [model], defaultModel: model)
    let home = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [projects[0], projects[1]], sessions: [prior], activeSessionIDs: [])
    )
    let initialIdentity = home.sessionDetail?.taskIdentity
    #expect(initialIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 1, sessionID: nil))
    #expect(home.sessionDetail?.currentModel == nil, "The prior session’s model comes with the catalog, as a fallback")
    #expect(home.sessionDetail?.currentModelName == "Model")

    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      noSends(&$0)
      $0.openCodeClient.modelCatalog = { _, _ in catalog }
    }

    // 1. Initial draft runs .task and loads models.
    await store.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
      $0.sessionDetail?.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [model]) }
    }
    #expect(store.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(store.state.sessionDetail?.currentLevelScale != nil)

    // 2. New Session from a draft gets a new taskIdentity and loads models when .task runs.
    await store.send(.newSessionTapped) {
      $0.detailGeneration = 2
      $0.sessionDetail = SessionFeature.State(
        server: self.server,
        draftProject: self.projects[0],
        projects: [self.projects[0], self.projects[1]],
        lastSessionModel: model.ref(variant: "high"),
        navigationID: 2
      )
    }
    #expect(store.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 2, sessionID: nil))
    #expect(store.state.sessionDetail?.taskIdentity != initialIdentity)
    await store.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
    }
    #expect(store.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(store.state.sessionDetail?.currentLevelScale != nil)

    // 3. What's New "Try It" from a draft gets a new taskIdentity and loads models.
    await store.send(.whatsNew(.tryTapped(.prompt("Try this"), from: "math-and-diagrams"))) {
      $0.drawerCloseRequests = 1
      $0.detailGeneration = 3
      var draft = SessionFeature.State(
        server: self.server,
        draftProject: self.projects[0],
        projects: [self.projects[0], self.projects[1]],
        lastSessionModel: model.ref(variant: "high"),
        navigationID: 3
      )
      draft.setTyped("Try this")
      $0.sessionDetail = draft
    }
    #expect(store.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 3, sessionID: nil))
    await store.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
    }
    #expect(store.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(store.state.sessionDetail?.currentLevelScale != nil)

    // 4. Notify plugin "Set Up" over a draft keeps what's typed there and adds its prompt below.
    await store.send(.notifyPluginSetUpTapped) {
      $0.drawerCloseRequests += 1
      $0.sessionDetail?.typeBelow(HomeFeature.notifyPluginSetUpPrompt)
    }
    #expect(store.state.sessionDetail?.draft.hasPrefix("Try this") == true)
    #expect(store.state.sessionDetail?.draft.contains(OpenCodeNotifyPluginStatus.packageEntry) == true)
    #expect(store.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 3, sessionID: nil))

    // 5. Voice/deep-link openDraft from a draft gets a new taskIdentity and loads models.
    await store.send(.sessionDetail(.presented(.delegate(.openDraft(projects[1].directory))))) {
      $0.detailGeneration = 4
      $0.sessionDetail = SessionFeature.State(
        server: self.server,
        draftProject: self.projects[1],
        projects: [self.projects[1], self.projects[0]],
        lastSessionModel: model.ref(variant: "high"),
        navigationID: 4
      )
    }
    #expect(store.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 4, sessionID: nil))
    await store.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
    }
    #expect(store.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(store.state.sessionDetail?.currentLevelScale != nil)
  }

  /// Switching servers from the drawer while both servers start on an initial
  /// draft (`visit == 1, session == nil`) still changes `taskIdentity` via
  /// `server.persistenceID`, so the new server's draft loads its model catalog.
  @Test func switchingServersFromADraftAdvancesTaskIdentityAndLoadsTheNewServersModels() async {
    let laptop = OpenCodeServer(url: "http://192.168.1.20:4096", username: "opencode", password: "a")
    let studio = OpenCodeServer(url: "http://10.0.0.4:4096", username: "opencode", password: "b", name: "Studio")
    let laptopModel = OpenCodeModel(modelID: "laptop-4", providerID: "opencode", name: "Laptop 4", variants: ["low", "high"])
    let studioModel = OpenCodeModel(modelID: "studio-4", providerID: "opencode", name: "Studio 4", variants: ["low", "high"])
    let laptopPrior = OpenCodeSession(
      id: "ses_laptop", title: "Laptop", projectID: projects[0].id, directory: projects[0].directory,
      updatedAt: .distantPast, model: laptopModel.ref(variant: "high")
    )
    let studioPrior = OpenCodeSession(
      id: "ses_studio", title: "Studio", projectID: projects[1].id, directory: projects[1].directory,
      updatedAt: .distantPast, model: studioModel.ref(variant: "high")
    )
    let laptopSnapshot = OpenCodeHomeSnapshot(projects: [projects[0]], sessions: [laptopPrior], activeSessionIDs: [])
    let studioSnapshot = OpenCodeHomeSnapshot(projects: [projects[1]], sessions: [studioPrior], activeSessionIDs: [])

    var app = AppFeature.State()
    app.connection = .connected
    app.home = HomeFeature.State(server: laptop, snapshot: laptopSnapshot)
    app.$savedServers.withLock { $0 = [laptop, studio] }

    let laptopIdentity = app.home?.sessionDetail?.taskIdentity
    #expect(laptopIdentity == SessionFeature.State.TaskIdentity(serverID: laptop.persistenceID, visit: 1, sessionID: nil))

    let (snapshots, continuation) = AsyncStream<OpenCodeHomeSnapshot>.makeStream()
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      noSends(&$0)
      $0.continuousClock = TestClock()
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await snapshot in snapshots { return snapshot }
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.modelCatalog = { server, _ in
        let model = server.persistenceID == studio.persistenceID ? studioModel : laptopModel
        return OpenCodeModelCatalog(models: [model], defaultModel: model)
      }
    }

    await store.send(.home(.sessionDetail(.presented(.task)))) {
      $0.home?.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.home.sessionDetail.presented.modelsResponse.success) {
      $0.home?.sessionDetail?.isLoadingModels = false
      $0.home?.sessionDetail?.models = [laptopModel]
      $0.home?.sessionDetail?.currentModel = laptopModel.ref(variant: "high")
      $0.home?.sessionDetail?.automaticModel = laptopModel.ref(variant: "high")
      $0.home?.sessionDetail?.$modelDisplayNamesByServer.withLock { $0[laptop.persistenceID] = .init(models: [laptopModel]) }
    }
    #expect(store.state.home?.sessionDetail?.currentModelName == "Laptop 4")

    await store.send(.home(.serverSwitchTapped(studio))) {
      $0.returnServer = laptop
      $0.home?.switchingTo = studio
      $0.serverURL = studio.url
      $0.password = studio.password
      $0.serverName = "Studio"
      $0.connection = .connecting
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: studio, switchesBack: true)
    }
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(studio)
      $0.$savedServer.withLock { $0 = studio }
      $0.$savedServers.withLock { $0 = [studio, laptop] }
    }
    continuation.yield(studioSnapshot)
    continuation.finish()
    await store.receive(\.homeResponse) {
      $0.connection = .connected
      $0.connectionAttempt = nil
      $0.returnServer = nil
      $0.home = HomeFeature.State(server: studio, snapshot: studioSnapshot)
      $0.$cachedHomeSnapshots.withLock {
        $0[studio.persistenceID] = .init(serverID: studio.persistenceID, snapshot: studioSnapshot, capturedAt: Date(timeIntervalSince1970: 0))
      }
    }

    let studioIdentity = store.state.home?.sessionDetail?.taskIdentity
    #expect(studioIdentity == SessionFeature.State.TaskIdentity(serverID: studio.persistenceID, visit: 1, sessionID: nil))
    #expect(studioIdentity != laptopIdentity, "Both initial drafts have visit 1, but serverID distinguishes them")

    await store.send(.home(.sessionDetail(.presented(.task)))) {
      $0.home?.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.home.sessionDetail.presented.modelsResponse.success) {
      $0.home?.sessionDetail?.isLoadingModels = false
      $0.home?.sessionDetail?.models = [studioModel]
      $0.home?.sessionDetail?.currentModel = studioModel.ref(variant: "high")
      $0.home?.sessionDetail?.automaticModel = studioModel.ref(variant: "high")
      $0.home?.sessionDetail?.$modelDisplayNamesByServer.withLock { $0[studio.persistenceID] = .init(models: [studioModel]) }
    }
    #expect(store.state.home?.sessionDetail?.currentModelName == "Studio 4")
    #expect(store.state.home?.sessionDetail?.currentLevelScale != nil)
  }

  /// When a live call or carried dictation keeps `navigationID` unchanged
  /// (`keepsIdentity`), `visit` still advances on `draft → draft` and
  /// `draft-created session → draft`, so `taskIdentity` changes, `.task` runs
  /// `stopSessionWork`, and `models` loads for the new draft.
  @Test func keepsIdentityMovesAdvanceVisitAndRunTask() async {
    let model = OpenCodeModel(
      modelID: "cirrus-4",
      providerID: "opencode",
      name: "Cirrus 4",
      variants: ["low", "high"]
    )
    let prior = OpenCodeSession(
      id: "ses_prior",
      title: "Prior session",
      projectID: projects[0].id,
      directory: projects[0].directory,
      updatedAt: .distantPast,
      model: model.ref(variant: "high")
    )
    let catalog = OpenCodeModelCatalog(models: [model], defaultModel: model)
    var home = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [projects[0], projects[1]], sessions: [prior], activeSessionIDs: [])
    )
    home.sessionDetail?.dictationPhase = .recording
    #expect(home.sessionDetail?.navigationID == 1)
    #expect(home.sessionDetail?.visit == 1)
    #expect(home.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 1, sessionID: nil))

    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      noSends(&$0)
      $0.openCodeClient.modelCatalog = { _, _ in catalog }
    }

    // 1. Carried dictation: draft -> draft keeps navigationID == 1, advances visit to 2, and runs .task.
    await store.send(.newSessionTapped) {
      $0.detailGeneration = 2
      var next = SessionFeature.State(
        server: self.server,
        draftProject: self.projects[0],
        projects: [self.projects[0], self.projects[1]],
        lastSessionModel: model.ref(variant: "high"),
        navigationID: 1,
        visit: 2
      )
      next.inheritsLiveWork = true
      next.dictationPhase = .recording
      $0.sessionDetail = next
    }
    #expect(store.state.sessionDetail?.id == 1, "The .ifLet identity stays 1 so the recording's effect lives on")
    #expect(store.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 2, sessionID: nil))

    await store.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.inheritsLiveWork = false
      $0.sessionDetail?.runWorkGeneration = 1
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
      $0.sessionDetail?.$modelDisplayNamesByServer.withLock { $0[self.server.persistenceID] = .init(models: [model]) }
    }
    #expect(store.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(store.state.sessionDetail?.currentLevelScale != nil)

    // 2. Carried dictation on a draft-created session -> draft: keeps navigationID == 1, advances visit to 3,
    // stops the old session's work (superseding runWorkGeneration), and loads models for the new draft.
    let created = OpenCodeSession(
      id: "ses_created",
      title: "Created session",
      projectID: projects[0].id,
      directory: projects[0].directory,
      updatedAt: .distantPast,
      model: model.ref(variant: "high")
    )
    var createdHome = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [projects[0], projects[1]], sessions: [prior], activeSessionIDs: [])
    )
    createdHome.detailGeneration = 2
    createdHome.sessionDetail?.navigationID = 1
    createdHome.sessionDetail?.visit = 2
    createdHome.sessionDetail?.draftBecameSessionID = created.id
    createdHome.sessionDetail?.session = created
    createdHome.sessionDetail?.familySessions = [created]
    createdHome.sessionDetail?.familyRootID = created.id
    createdHome.sessionDetail?.dictationPhase = .recording
    let createdSessionIdentity = createdHome.sessionDetail?.taskIdentity
    #expect(createdSessionIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 2, sessionID: nil))

    let createdStore = TestStore(initialState: createdHome) { HomeFeature() } withDependencies: {
      noSends(&$0)
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.openCodeClient.modelCatalog = { _, _ in catalog }
    }
    await createdStore.send(.newSessionTapped) {
      $0.detailGeneration = 3
      $0.dictationActivity = .init(title: "New session", startedAt: Date(timeIntervalSince1970: 0))
      var next = SessionFeature.State(
        server: self.server,
        draftProject: self.projects[0],
        projects: [self.projects[0], self.projects[1]],
        lastSessionModel: model.ref(variant: "high"),
        navigationID: 1,
        visit: 3
      )
      next.inheritsLiveWork = true
      next.dictationPhase = .recording
      $0.sessionDetail = next
    }
    #expect(createdStore.state.sessionDetail?.id == 1)
    #expect(createdStore.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 3, sessionID: nil))
    #expect(createdStore.state.sessionDetail?.taskIdentity != createdSessionIdentity)

    await createdStore.send(.sessionDetail(.presented(.task))) {
      $0.sessionDetail?.inheritsLiveWork = false
      $0.sessionDetail?.runWorkGeneration = 1
      $0.sessionDetail?.isLoadingModels = true
    }
    await createdStore.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
      $0.sessionDetail?.models = [model]
      $0.sessionDetail?.currentModel = model.ref(variant: "high")
      $0.sessionDetail?.automaticModel = model.ref(variant: "high")
    }
    #expect(createdStore.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(createdStore.state.sessionDetail?.currentLevelScale != nil)

    // 3. Live call on a draft-created session -> draft keeps navigationID == 1, advances visit to 3,
    // stops the old session's work (superseding runWorkGeneration), and loads models for the new draft.
    var callHome = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [projects[0], projects[1]], sessions: [created], activeSessionIDs: [])
    )
    callHome.detailGeneration = 2
    callHome.sessionDetail?.navigationID = 1
    callHome.sessionDetail?.visit = 2
    callHome.sessionDetail?.draftBecameSessionID = created.id
    callHome.sessionDetail?.session = created
    callHome.sessionDetail?.familySessions = [created]
    callHome.sessionDetail?.familyRootID = created.id
    callHome.sessionDetail?.runWorkGeneration = 4
    var voice = VoiceFeature.State(server: server, session: created)
    voice.phase = .live
    callHome.sessionDetail?.voice = voice

    let callStore = TestStore(initialState: callHome) { HomeFeature() } withDependencies: {
      noSends(&$0)
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.openCodeClient.modelCatalog = { _, _ in catalog }
      $0.voiceCall.updateInstructions = { _, _ in }
    }
    callStore.exhaustivity = .off(showSkippedAssertions: false)

    await callStore.send(.newSessionTapped)
    #expect(callStore.state.sessionDetail?.id == 1, "The .ifLet identity stays 1 so the live call's effects survive")
    #expect(callStore.state.sessionDetail?.visit == 3)
    #expect(callStore.state.sessionDetail?.inheritsLiveWork == true)
    #expect(callStore.state.sessionDetail?.taskIdentity == SessionFeature.State.TaskIdentity(serverID: server.persistenceID, visit: 3, sessionID: nil))
    #expect(callStore.state.sessionDetail?.taskIdentity != createdSessionIdentity,
            "Moving from a draft-created session to a new draft under keepsIdentity still changes taskIdentity")

    await callStore.send(.sessionDetail(.presented(.task)))
    #expect(callStore.state.sessionDetail?.inheritsLiveWork == false, "stopSessionWork ran for the previous session")
    #expect(callStore.state.sessionDetail?.runWorkGeneration == 1, "supersedeRunWork advanced the new detail's runWorkGeneration")
    await callStore.receive(\.sessionDetail.presented.modelsResponse.success)
    #expect(callStore.state.sessionDetail?.models == [model])
    #expect(callStore.state.sessionDetail?.currentModelName == "Cirrus 4")
    #expect(callStore.state.sessionDetail?.currentLevelScale != nil)
    await callStore.skipInFlightEffects()
  }

  @Test func pickingARecentProjectChangesOnlyTheDraftsProject() async {
    let store = TestStore(initialState: draft(text: "Keep this")) { SessionFeature() } withDependencies: { noSends(&$0) }
    await store.send(.draftProjectTapped(projects[2])) {
      $0.draftProject = self.projects[2]
    }
    #expect(store.state.draft == "Keep this")
    #expect(store.state.session == nil)
    #expect(store.state.items.isEmpty)
  }

  // MARK: The Project sheet

  @Test func cancellingTheProjectSheetKeepsTheDraft() async {
    var state = draft(projects[1], text: "Half a thought")
    let image = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png")
    state.pendingAttachments = [image]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { noSends(&$0) }
    await store.send(.projectButtonTapped) {
      $0.activePicker = .project
      $0.folderBrowser = FolderBrowserFeature.State(server: self.server)
    }
    // A folder pushed, then the sheet swiped away.
    await store.send(.folderBrowser(.presented(.routesChanged([start])))) {
      $0.folderBrowser?.routes = [self.start]
    }
    // The stack stays as it was while the sheet slides away, then goes.
    await store.send(\.binding.activePicker, nil) {
      $0.activePicker = nil
    }
    await store.send(.projectPickerDismissed) {
      $0.folderBrowser = nil
    }
    #expect(store.state.draft == "Half a thought")
    #expect(store.state.pendingAttachments == [image])
    #expect(store.state.draftProject == projects[1])
  }

  @Test func reopeningTheSheetStartsAtTheTop() async {
    var state = draft()
    state.projectFilter = "har"
    state.activePicker = .project
    state.folderBrowser = FolderBrowserFeature.State(server: server, routes: [start, .init(path: "/srv")])
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(\.binding.activePicker, nil) {
      $0.activePicker = nil
    }
    await store.send(.projectPickerDismissed) {
      $0.folderBrowser = nil
    }
    await store.send(.projectButtonTapped) {
      $0.activePicker = .project
      $0.projectFilter = ""
      $0.folderBrowser = FolderBrowserFeature.State(server: self.server)
    }
  }

  // MARK: Folders on the server

  @Test func browsingReadsOnlyTheFoldersOpened() async {
    let reads = LockIsolated<[String?]>([])
    var state = draft()
    state.openProjectPicker()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      noSends(&$0)
      $0.openCodeClient.listDirectory = { _, path in
        reads.withValue { $0.append(path) }
        return path == nil
          ? OpenCodeDirectoryListing(directory: "/srv", folders: ["/srv/code", "/srv/notes"])
          : OpenCodeDirectoryListing(directory: path!, folders: ["/srv/code/lantern"])
      }
    }
    // Opening the sheet reads nothing.
    #expect(reads.value.isEmpty)
    await store.send(.folderBrowser(.presented(.folderAppeared(start)))) {
      $0.folderBrowser?.listings[self.start] = .loading
    }
    await store.receive(\.folderBrowser.presented.listed) {
      $0.folderBrowser?.listings[self.start] = .loaded(self.listing("/srv", ["/srv/code", "/srv/notes"]))
    }
    let code = FolderBrowserFeature.Route(path: "/srv/code")
    await store.send(.folderBrowser(.presented(.folderAppeared(code)))) {
      $0.folderBrowser?.listings[code] = .loading
    }
    await store.receive(\.folderBrowser.presented.listed) {
      $0.folderBrowser?.listings[code] = .loaded(self.listing("/srv/code", ["/srv/code/lantern"]))
    }
    // Coming back up shows what it showed.
    await store.send(.folderBrowser(.presented(.folderAppeared(start))))
    #expect(reads.value == [nil, "/srv/code"])
  }

  @Test func aFolderThatFailsToListOffersTryAgain() async {
    let attempts = LockIsolated(0)
    var state = draft()
    state.openProjectPicker()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      noSends(&$0)
      $0.openCodeClient.listDirectory = { _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { $0 += 1; return $0 }
        if attempt == 1 { throw OpenCodeClientError(message: "The server couldn’t list this folder", statusCode: 500) }
        return OpenCodeDirectoryListing(directory: "/srv", folders: [])
      }
    }
    await store.send(.folderBrowser(.presented(.folderAppeared(start)))) {
      $0.folderBrowser?.listings[self.start] = .loading
    }
    await store.receive(\.folderBrowser.presented.listed) {
      $0.folderBrowser?.listings[self.start] = .failed("The server couldn’t list this folder")
    }
    // An unlisted folder can't be chosen, and appearing again doesn't retry on its own.
    await store.send(.folderBrowser(.presented(.selectTapped(start))))
    await store.send(.folderBrowser(.presented(.folderAppeared(start))))
    #expect(attempts.value == 1)
    await store.send(.folderBrowser(.presented(.retryTapped(start)))) {
      $0.folderBrowser?.listings[self.start] = .loading
    }
    await store.receive(\.folderBrowser.presented.listed) {
      $0.folderBrowser?.listings[self.start] = .loaded(self.listing("/srv", []))
    }
    #expect(store.state.draftProject == projects[0], "A failure leaves the draft's project alone")
  }

  @Test func choosingAFolderMakesItTheDraftsProjectWithoutCreatingASession() async {
    var state = draft(text: "Fix the build")
    state.openProjectPicker()
    let lantern = FolderBrowserFeature.Route(path: "/srv/code/lantern")
    state.folderBrowser?.routes = [start, lantern]
    state.folderBrowser?.listings[lantern] = .loaded(listing("/srv/code/lantern", []))
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { noSends(&$0) }
    let folder = OpenCodeProject(id: "folder:/srv/code/lantern", name: "lantern", directory: "/srv/code/lantern")
    await store.send(.folderBrowser(.presented(.selectTapped(lantern))))
    await store.receive(\.folderBrowser.presented.delegate.selected)
    await store.receive(\.projectPicked) {
      $0.draftProject = folder
      $0.activePicker = nil
    }
    await store.send(.projectPickerDismissed) {
      $0.folderBrowser = nil
    }
    #expect(store.state.session == nil)
    #expect(store.state.draft == "Fix the build")
    #expect(store.state.recentProjects.first == folder)
  }

  @Test func aFolderThatIsAKnownProjectChoosesThatProject() {
    #expect(OpenCodeProject.folder("/srv/code/project-3", among: projects) == projects[2])
    #expect(OpenCodeProject.folder("/", among: projects).name == "/")
  }

  @Test func theTitleMenuClimbsToAnyFolderAbove() async {
    var state = FolderBrowserFeature.State(server: server)
    let code = FolderBrowserFeature.Route(path: "/srv/code")
    state.routes = [start, code, .init(path: "/srv/code/lantern")]
    state.listings[start] = .loaded(listing("/srv", ["/srv/code"]))
    let store = TestStore(initialState: state) { FolderBrowserFeature() } withDependencies: {
      $0.openCodeClient.listDirectory = { _, path in OpenCodeDirectoryListing(directory: path ?? "/", folders: ["/srv"]) }
    }
    // A folder already on the stack pops back to it.
    await store.send(.ancestorTapped("/srv/code")) {
      $0.routes = [self.start, code]
    }
    await store.send(.ancestorTapped("/srv")) {
      $0.routes = [self.start]
    }
    // One above where browsing began starts again from there, and loads it.
    let root = FolderBrowserFeature.Route(path: "/")
    await store.send(.ancestorTapped("/")) {
      $0.routes = [root]
      $0.listings[root] = .loading
    }
    await store.receive(\.listed) {
      $0.listings[root] = .loaded(self.listing("/", ["/srv"]))
    }
    #expect(FolderBrowserFeature.ancestors(of: "/Users/sam/code") == ["/", "/Users", "/Users/sam"])
    #expect(FolderBrowserFeature.ancestors(of: "/").isEmpty)
    #expect(FolderBrowserFeature.ancestors(of: #"C:\Users\sam\code"#) == [#"C:\"#, #"C:\Users"#, #"C:\Users\sam"#])
    #expect(FolderBrowserFeature.ancestors(of: #"C:\"#).isEmpty)
    #expect(FolderBrowserFeature.ancestors(of: #"\\nas\share\code"#) == [#"\\nas\share"#])
    #expect(FolderBrowserFeature.name(of: #"C:\Users\sam"#) == "sam")
    #expect(FolderBrowserFeature.name(of: #"C:\"#) == #"C:\"#)
  }

  // MARK: First send

  @Test func theFirstSendCreatesTheSessionInTheChosenFolder() async {
    let created = LockIsolated<[String]>([])
    var state = draft(text: "Find the flaky test")
    state.draftProject = .folder("/srv/code/lantern", among: projects)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.createSession = { _, directory, id in
        created.withValue { $0.append(directory) }
        return OpenCodeSession(id: id ?? "ses_new", title: "New session", projectID: "global", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "New session", projectID: "global", directory: "/srv/code/lantern", updatedAt: .distantPast)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    #expect(!store.state.canChooseProject, "The send has left: the list and chip go, and picks wait")
    await store.receive(\.sessionCreated, timeout: .seconds(2))
    #expect(created.value == ["/srv/code/lantern"], "One session, in the folder")
    #expect(store.state.session?.directory == "/srv/code/lantern")
    await store.skipInFlightEffects()
  }

  /// A send made while a call's session is still being created (the call
  /// ended quickly) creates that same session, never a second one.
  @Test func aSendWhileTheCallsSessionIsBeingMadeCreatesThatOne() async {
    let ids = LockIsolated<[String?]>([])
    var state = draft(text: "Find the flaky test")
    state.callSessionID = "ses_fromthecall"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.createSession = { _, directory, id in
        ids.withValue { $0.append(id) }
        return OpenCodeSession(id: id ?? "ses_new", title: "New session", projectID: "p1", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "New session", projectID: "p1", directory: "/srv/code/project-1", updatedAt: .distantPast)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.sessionCreated, timeout: .seconds(2))
    #expect(ids.value == ["ses_fromthecall"])
    #expect(store.state.session?.id == "ses_fromthecall")
    await store.skipInFlightEffects()
  }

  /// Deleting a draft's only send, which failed, makes it unsent again: its
  /// project can change.
  @Test func deletingTheOnlyFailedSendFreesTheProject() async {
    let store = TestStore(initialState: draft(text: "Find the flaky test")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "No such folder", statusCode: 400)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptFailed, timeout: .seconds(2))
    #expect(!store.state.canChooseProject)
    let id = try? #require(store.state.failedSends.first?.id)
    await store.send(.failedSendDeleteTapped(id ?? ""))
    #expect(store.state.canChooseProject)
    await store.send(.projectPicked(projects[2]))
    #expect(store.state.draftProject == projects[2])
  }

  @Test func aDraftWithoutAProjectOpensTheSheetInsteadOfSending() async {
    var state = SessionFeature.State(server: server, draftProject: nil, projects: [])
    state.draft = "Keep this"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: { noSends(&$0) }
    await store.send(.sendTapped) {
      $0.activePicker = .project
      $0.folderBrowser = FolderBrowserFeature.State(server: self.server)
    }
    #expect(store.state.draft == "Keep this")
    #expect(store.state.recentProjects.isEmpty)
  }

  // MARK: Listings

  @Test func listedEntriesResolveAgainstTheServersLocation() {
    // What V2 answered for `?path=/Users` from a server whose default location is /Users/kit.
    let listing = OpenCodeClient.directoryListing(
      location: "/Users/kit", path: "/Users",
      entries: [("../Shared/", "directory"), ("./", "directory"), ("../.localized", "file"), ("../.hidden/", "directory")]
    )
    #expect(listing.directory == "/Users")
    #expect(listing.folders == ["/Users/kit", "/Users/Shared", "/Users/.hidden"], "By name, hidden folders last, no files")
    let home = OpenCodeClient.directoryListing(location: "/Users/kit", path: nil, entries: [("code/", "directory"), ("Desktop/", "directory")])
    #expect(home.directory == "/Users/kit")
    #expect(home.folders == ["/Users/kit/code", "/Users/kit/Desktop"])
  }

  @Test func listedEntriesFromAWindowsServerKeepTheirDrive() {
    // A Windows server's default location and entries use backslashes.
    let home = OpenCodeClient.directoryListing(
      location: #"C:\Users\logan"#, path: nil,
      entries: [(#"Documents\"#, "directory"), (#"AppData\"#, "directory"), ("NTUSER.DAT", "file")]
    )
    #expect(home.directory == #"C:\Users\logan"#)
    #expect(home.folders == [#"C:\Users\logan\AppData"#, #"C:\Users\logan\Documents"#])
    let documents = OpenCodeClient.directoryListing(
      location: #"C:\Users\logan"#, path: #"C:\Users\logan\Documents"#,
      entries: [(#"Documents\code\"#, "directory"), (#"Documents\"#, "directory"), (#"..\Public\"#, "directory")]
    )
    #expect(documents.directory == #"C:\Users\logan\Documents"#)
    #expect(documents.folders == [#"C:\Users\logan\Documents\code"#, #"C:\Users\Public"#])
    let share = OpenCodeClient.directoryListing(location: #"\\nas\share"#, path: nil, entries: [(#"repo\"#, "directory")])
    #expect(share.directory == #"\\nas\share"#)
    #expect(share.folders == [#"\\nas\share\repo"#])
  }
}
