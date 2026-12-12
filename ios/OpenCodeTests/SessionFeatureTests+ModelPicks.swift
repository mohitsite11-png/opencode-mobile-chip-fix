import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  /// A retry that finds its message already landed still applies the model
  /// it carries (a pick made since it failed), once; if that's refused, the
  /// pick keeps waiting.
  @Test
  func aRetryThatAlreadyLandedAppliesItsPick() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let slow = OpenCodeModel(modelID: "slow-sam", providerID: "opencode", name: "Slow Sam")
    for refused in [false, true] {
      let switched = LockIsolated<[String]>([])
      let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
      let serverHasIt = LockIsolated(false)
      let store = failedSendStore(makeState(session: testSession(), draft: "hello"), attempts: attempts, serverHasIt: serverHasIt) { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
      }
      store.dependencies.openCodeClient.switchModel = { _, _, ref throws(OpenCodeClientError) in
        switched.withValue { $0.append(ref.id) }
        if refused, ref.id == "slow-sam" { throw OpenCodeClientError(message: "Unknown model", statusCode: 400) }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.modelPicked(fast))
      await store.send(.sendTapped)
      await store.receive(\.promptFailed)
      await store.send(.modelPicked(slow))
      serverHasIt.setValue(true)
      await store.send(.failedSendRetryTapped(Self.sentID))
      await store.receive(\.promptAdmitted)
      #expect(switched.value == ["fast-frank", "slow-sam"])
      #expect(attempts.value.count == 1, "The landed prompt isn't posted again")
      #expect(store.state.pendingModel == (refused ? slow.ref : nil))
      await store.skipInFlightEffects()
    }
  }

  /// Every send before the server admits one carries the pick, so a later
  /// send never goes without it if the first is deleted or fails.
  @Test
  func everySendCarriesAPickUntilOneIsAdmitted() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let calls = LockIsolated<[String]>([])
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: makeState(session: testSession(), draft: "one")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.switchModel = { _, _, ref in calls.withValue { $0.append("model \(ref.id)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        if text == "one" { for await _ in gate { break } }
        calls.withValue { $0.append("prompt \(text)") }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.modelPicked(fast))
    await store.send(.sendTapped)
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("two")))
    await store.send(.sendTapped)
    open.yield()
    await store.receive(\.modelApplied)
    await store.receive(\.modelApplied)
    #expect(calls.value == ["model fast-frank", "prompt one", "model fast-frank", "prompt two"])
    #expect(store.state.pendingModel == nil)
    await store.skipInFlightEffects()
  }

  /// A pick made on a draft while its first send creates the session waits
  /// for that session's next send.
  @Test
  func aDraftPickMadeWhileItsSessionIsCreatedWaitsForTheNextSend() async {
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo")
    let first = OpenCodeModelRef(id: "fast-frank", providerID: "opencode")
    let second = OpenCodeModel(modelID: "slow-sam", providerID: "opencode", name: "Slow Sam")
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.currentModel = first
    state.draft = "hello"
    let (gate, open) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, _, _ in
        for await _ in gate { break }
        return created
      }
      $0.openCodeClient.switchModel = { _, _, _ in }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.send(.modelPicked(second))
    #expect(store.state.session == nil)
    open.yield()
    await store.receive(\.sessionCreated)
    await store.receive(\.modelApplied)
    #expect(store.state.pendingModel == second.ref, "The first send carried the draft's earlier model")
    #expect(store.state.currentModel == second.ref)
    await store.skipInFlightEffects()
  }

  /// A subagent's screen keeps the root's pick, and the call on the root
  /// keeps it too.
  @Test
  func aSubagentVisitKeepsTheRootsPick() async {
    let root = testSession(id: "ses_root", title: "Root", updatedAt: .distantPast)
    let childModel = OpenCodeModelRef(id: "child-model", providerID: "opencode")
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, model: childModel, parentID: root.id)
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    var state = makeState(session: root, hasRenderedFirstContentFrame: false)
    state.familySessions = [root, child]
    var voice = VoiceFeature.State(server: testServer, session: root)
    voice.phase = .live
    state.voice = voice
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.prepare = {}
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.modelPicked(fast))
    #expect(store.state.voice?.pendingModel == fast.ref)
    await store.send(.familyPicked(child.id))
    #expect(store.state.currentModel == childModel)
    #expect(store.state.pendingModel == nil)
    #expect(store.state.voice?.pendingModel == fast.ref, "The call is still on the root")
    await store.send(.familyPicked(root.id))
    #expect(store.state.currentModel == fast.ref)
    #expect(store.state.pendingModel == fast.ref, "The root's pick came back")
    await store.send(.familyPicked(child.id))
    // A send to the root settles while the subagent is on screen: the call's
    // copy goes too, so its next delegation doesn't apply it again.
    await store.send(.modelApplied(sessionID: root.id, fast.ref))
    #expect(store.state.voice?.pendingModel == nil)
    await store.send(.familyPicked(root.id))
    #expect(store.state.currentModel == fast.ref, "The root's model, now applied")
    #expect(store.state.pendingModel == nil)
    await store.skipInFlightEffects()
  }

  /// A refresh that kept the copy of the session it started from never
  /// takes back a model applied meanwhile; one it read does.
  @Test func aRefreshsOldCopyKeepsAModelAppliedMeanwhile() async {
    let old = OpenCodeModelRef(id: "old-model", providerID: "example")
    let new = OpenCodeModelRef(id: "new-model", providerID: "example")
    let session = testSession(id: "ses_stream", title: "Stream", model: old)
    var state = makeState(session: session)
    state.hasRenderedFirstContentFrame = true
    state.refresh = .init(id: 1, reason: .open)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.modelApplied(sessionID: session.id, new))
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(observed: session, items: [], scope: .page))))
    #expect(store.state.session?.model == new)
    #expect(store.state.familySessions.first?.model == new)

    // A read that started before the model was applied predates it too.
    let reading = TestStore(initialState: state) { SessionFeature() }
    reading.exhaustivity = .off(showSkippedAssertions: false)
    await reading.send(.modelApplied(sessionID: session.id, new))
    await reading.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(observed: session, items: [], scope: .page, observedIsRead: true))))
    #expect(reading.state.session?.model == new)
  }

  /// A session opened from the cached list follows the model the server
  /// reports for it (switched on another client meanwhile), unless a pick
  /// made here still waits; a copy the refresh didn't read changes nothing.
  @Test func anOpenedSessionAdoptsTheServersModelUnlessAPickWaits() async {
    let cached = OpenCodeModelRef(id: "cached-model", providerID: "example")
    let server = OpenCodeModelRef(id: "server-model", providerID: "example", variant: "high")
    let picked = OpenCodeModel(modelID: "picked-model", providerID: "example", name: "Picked")
    let opened = testSession(id: "ses_stream", title: "Stream", model: cached)
    var current = opened
    current.model = server
    var state = makeState(session: opened)
    state.hasRenderedFirstContentFrame = true
    state.refresh = .init(id: 1, reason: .open)
    #expect(state.currentModel == cached)

    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: opened.id, requestID: 1, .success(.init(observed: current, items: [], scope: .page, observedIsRead: true))))
    #expect(store.state.currentModel == server)
    #expect(store.state.session?.model == server)
    #expect(store.state.pendingModel == nil, "Nothing to apply: the server has it")

    let picking = TestStore(initialState: state) { SessionFeature() }
    picking.exhaustivity = .off(showSkippedAssertions: false)
    await picking.send(.modelPicked(picked))
    await picking.send(.refreshResponse(sessionID: opened.id, requestID: 1, .success(.init(observed: current, items: [], scope: .page, observedIsRead: true))))
    #expect(picking.state.currentModel == picked.ref, "The pick made here still waits")
    #expect(picking.state.pendingModel == picked.ref)

    // A model applied while the read was on its way outranks what it read.
    let applying = TestStore(initialState: state) { SessionFeature() }
    applying.exhaustivity = .off(showSkippedAssertions: false)
    await applying.send(.modelPicked(picked))
    await applying.send(.modelApplied(sessionID: opened.id, picked.ref))
    await applying.send(.refreshResponse(sessionID: opened.id, requestID: 1, .success(.init(observed: current, items: [], scope: .page, observedIsRead: true))))
    #expect(applying.state.currentModel == picked.ref)
    #expect(applying.state.session?.model == picked.ref)

    let unread = TestStore(initialState: state) { SessionFeature() }
    unread.exhaustivity = .off(showSkippedAssertions: false)
    await unread.send(.refreshResponse(sessionID: opened.id, requestID: 1, .success(.init(observed: current, items: [], scope: .page))))
    #expect(unread.state.currentModel == cached)
  }

  /// An earlier send's model landing after a newer pick went back to it
  /// leaves the composer's model waiting, so the chip never lies.
  @Test
  func aModelLandingAfterARepickLeavesTheComposersWaiting() async {
    let a = OpenCodeModel(modelID: "model-a", providerID: "opencode", name: "A")
    let b = OpenCodeModel(modelID: "model-b", providerID: "opencode", name: "B")
    let store = TestStore(initialState: makeState(session: testSession())) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.modelPicked(a))
    await store.send(.modelApplied(sessionID: "ses_1", a.ref))
    #expect(store.state.pendingModel == nil)
    // B is picked and sent; A is picked again before B's send lands.
    await store.send(.modelPicked(b))
    await store.send(.modelPicked(a))
    await store.send(.modelApplied(sessionID: "ses_1", b.ref))
    #expect(store.state.session?.model == b.ref)
    #expect(store.state.pendingModel == a.ref, "The next send applies A")
  }

  /// Like the desktop app, a queued send never switches the run it waits
  /// behind: its pick waits, and applies when its message starts, so the
  /// switch lands with the turn it's for. A pick changed meanwhile isn't
  /// taken back.
  @Test
  func aQueuedSendLeavesTheRunsModelAndAppliesItsPickWhenItStarts() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let slow = OpenCodeModel(modelID: "slow-sam", providerID: "opencode", name: "Slow Sam")
    for repicked in [false, true] {
      let calls = LockIsolated<[String]>([])
      var state = makeState(session: testSession(), draft: "Do this afterwards")
      state.isExternallyActive = true
      let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
        $0.uuid = .incrementing
        $0.serverID = .incrementing
        $0.openCodeClient.switchModel = { _, _, ref in calls.withValue { $0.append("model \(ref.id)") } }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in calls.withValue { $0.append("prompt \(text) \(delivery)") } }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
        $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
        $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Missing", statusCode: 404)
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.modelPicked(fast))
      await store.send(.queueTapped)
      await store.receive(\.promptAdmitted)
      #expect(calls.value == ["prompt Do this afterwards queue"], "The running turn keeps its model")
      #expect(store.state.pendingModel == fast.ref, "The pick still waits")
      #expect(store.state.queuedPicks[Self.sentID] == fast.ref)

      if repicked { await store.send(.modelPicked(slow)) }
      // The run ends and the queued message starts: history has it.
      let epoch = store.state.promptStates[Self.sentID]?.requestEpoch ?? store.state.pendingPromptPositions[Self.sentID]?.requestEpoch
      await store.send(.promptEchoResponse(
        sessionID: "ses_1", messageID: Self.sentID, requestEpoch: epoch ?? -1,
        items: [.userText(id: Self.sentID, text: "Do this afterwards")]
      ))
      #expect(store.state.queuedPicks.isEmpty)
      if repicked {
        #expect(calls.value.count == 1, "A newer pick waits for the next send instead")
        #expect(store.state.pendingModel == slow.ref)
      } else {
        await store.receive(\.modelApplied)
        #expect(calls.value.last == "model fast-frank")
        #expect(store.state.pendingModel == nil)
        #expect(store.state.session?.model == fast.ref)
      }
      await store.skipInFlightEffects(strict: false)
    }
  }

  /// Send Now applies a queued send's pick even while its post is still on
  /// its way, and Move to Queue makes a waiting pick wait with the message.
  @Test
  func sendNowMidPostAndMoveToQueueKeepTheQueuedPick() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let calls = LockIsolated<[String]>([])
    let (gate, open) = AsyncStream<Void>.makeStream()
    var state = makeState(session: testSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.switchModel = { _, _, ref in calls.withValue { $0.append("model \(ref.id)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in
        for await _ in gate { break }
        calls.withValue { $0.append("prompt \(text) \(delivery)") }
      }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in calls.withValue { $0.append("deliver \(delivery)") } }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.modelPicked(fast))
    await store.send(.queueTapped)
    await store.send(.pendingInputSendNowTapped(Self.sentID))
    await store.receive(\.modelApplied)
    #expect(calls.value.contains("model fast-frank"), "Applied while the queued post waits on the wire")
    #expect(!calls.value.contains { $0.hasPrefix("prompt") })
    open.yield()
    await store.receive(\.promptAdmitted)

    // Move to Queue with a newer pick waiting: it waits with the message.
    let slow = OpenCodeModel(modelID: "slow-sam", providerID: "opencode", name: "Slow Sam")
    await store.send(.modelPicked(slow))
    await store.send(.pendingInputMoveToQueueTapped(Self.sentID))
    #expect(store.state.queuedPicks[Self.sentID] == slow.ref)
    await store.skipInFlightEffects()
  }

  /// A queued send's pick survives leaving the session and coming back.
  @Test
  func aQueuedPickSurvivesASessionSwitch() {
    let pick = OpenCodeModelRef(id: "fast-frank", providerID: "opencode")
    var state = makeState(session: testSession())
    state.queuedInputs = [OpenCodePendingInput(id: "msg_q", text: "Later", delivery: .queue)]
    state.pendingModel = pick
    state.queuedPicks = ["msg_q": pick]
    let snapshot = SessionFeature.SwitchSnapshot(state)
    var returned = makeState(session: testSession())
    snapshot?.restore(into: &returned)
    #expect(returned.queuedPicks == ["msg_q": pick])
    #expect(returned.pendingModel == pick)
  }

  /// Send Now makes a queued send a steer, which applies its pick at once.
  @Test
  func sendNowAppliesAQueuedSendsPick() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let calls = LockIsolated<[String]>([])
    var state = makeState(session: testSession(), draft: "Do this afterwards")
    state.isExternallyActive = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.switchModel = { _, _, ref in calls.withValue { $0.append("model \(ref.id)") } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in calls.withValue { $0.append("prompt \(text) \(delivery)") } }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, delivery in calls.withValue { $0.append("deliver \(delivery)") } }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.modelPicked(fast))
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.pendingInputSendNowTapped(Self.sentID))
    await store.receive(\.modelApplied)
    #expect(calls.value.contains("model fast-frank"))
    #expect(store.state.pendingModel == nil)
    #expect(store.state.queuedPicks.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A model the server refuses fails the send, as in the TUI, rather than
  /// running it on another model.
  @Test
  func aRefusedModelFailsTheSendWithoutPostingIt() async {
    let fast = OpenCodeModel(modelID: "fast-frank", providerID: "opencode", name: "Fast Frank")
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: testSession(), draft: "hello"), attempts: attempts) { _ throws(OpenCodeClientError) in }
    store.dependencies.openCodeClient.switchModel = { _, _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Model not found", statusCode: 400)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.modelPicked(fast))
    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    #expect(attempts.value.isEmpty)
    #expect(store.state.failedSends.first?.reason == "Couldn’t switch model: Model not found")
    #expect(store.state.pendingModel == fast.ref)
  }

  /// A draft's model goes with its sends: applied to the session the first
  /// creates, before that send's prompt.
  @Test
  func aDraftAppliesItsModelBeforeTheFirstPrompt() async {
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let created = testSession(id: "ses_new", title: "Untitled session", directory: "/tmp/demo")
    let model = OpenCodeModelRef(id: "fast-frank", providerID: "opencode")
    var state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.currentModel = model
    state.draft = "hello"
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.createSession = { _, _, _ in calls.withValue { $0.append("create") }; return created }
      $0.openCodeClient.switchModel = { _, sessionID, ref in calls.withValue { $0.append("model \(sessionID) \(ref.id)") } }
      $0.openCodeClient.sendPrompt = { _, sessionID, _, _, _, _, _ in calls.withValue { $0.append("prompt \(sessionID)") } }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.sessionCreated)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["create", "model ses_new fast-frank", "prompt ses_new"])
    #expect(store.state.pendingModel == nil)
    await store.skipInFlightEffects()
  }

  @Test
  func loadingCatalogShowsDefaultModelForImplicitSessionSelection() async {
    let defaultModel = OpenCodeModel(modelID: "example-model", providerID: "example", name: "Example Model")
    let store = TestStore(initialState: makeState(session: testSession(directory: "/tmp/demo"))) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, directory in
        #expect(directory == "/tmp/demo")
        return OpenCodeModelCatalog(models: [defaultModel], defaultModel: defaultModel)
      }
    }

    #expect(store.state.currentModelName == "Model")
    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [defaultModel]
      $0.currentModel = defaultModel.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [defaultModel]) }
    }
    #expect(store.state.currentModelName == "Example Model")
  }

  /// With nothing configured or picked, a new session starts on the server's
  /// default model, which carries no variant, at the level last picked for it.
  @Test(arguments: [nil, "high"] as [String?])
  func aDraftStartsOnTheServersDefaultAtItsRememberedLevel(remembered: String?) async {
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus", variants: ["low", "high"])
    let other = OpenCodeModel(modelID: "other", providerID: "example", name: "Other", variants: ["low", "high"])
    let bareDefault = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.$modelVariants.withLock { $0 = [opus.id: remembered ?? "default", other.id: "low"] }
    defer { state.$modelVariants.withLock { $0 = [:] } }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [other, opus], defaultModel: bareDefault) }
    }

    #expect(store.state.currentModel == nil)
    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [other, opus]
      $0.currentModel = opus.ref(variant: remembered)
      $0.automaticModel = opus.ref(variant: remembered)
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [other, opus]) }
    }
  }

  /// With no `model` configured, the server's default is only its newest
  /// model: a draft starts on the last model picked instead, as in the TUI.
  @Test
  func aDraftStartsOnTheLastPickedModelWhenNoneIsConfigured() async {
    let newest = OpenCodeModel(modelID: "newest", providerID: "example", name: "Newest")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus", variants: ["low", "high"])
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.$recentModelIDs.withLock { $0 = ["gone/model", opus.id, newest.id] }
    state.$modelVariants.withLock { $0 = [opus.id: "high"] }
    defer {
      state.$recentModelIDs.withLock { $0 = [] }
      state.$modelVariants.withLock { $0 = [:] }
    }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest) }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [newest, opus]
      $0.currentModel = opus.ref(variant: "high")
      $0.automaticModel = opus.ref(variant: "high")
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest, opus]) }
    }
  }

  /// The order a new session's model is chosen in: the configured model,
  /// else the most recent pick still offered, else the last session's, else
  /// the server's default.
  @Test
  func aNewSessionsModelPrefersTheConfiguredOneThenRecentPicksThenTheLastSession() {
    let newest = OpenCodeModel(modelID: "newest", providerID: "example", name: "Newest")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus", variants: ["low", "high"])
    let other = OpenCodeModel(modelID: "other", providerID: "example", name: "Other")
    let models = [newest, opus, other]
    let recents = [other.id, opus.id]
    let lastSession = opus.ref(variant: "high")

    // A configured model wins over recents and the last session.
    let configured = OpenCodeModelCatalog(models: models, defaultModel: opus, configuredModel: opus.ref(variant: "low"))
    #expect(configured.newSessionModel(levels: [:], recents: recents, lastSession: other.ref) == opus.ref(variant: "low"))
    #expect(configured.newSessionModel(levels: [opus.id: "high"], recents: recents) == opus.ref(variant: "high"))
    #expect(configured.newSessionModel(levels: [opus.id: "default"], recents: recents) == opus.ref)

    let unoffered = OpenCodeModelCatalog(models: models, defaultModel: newest, configuredModel: .init(id: "gone", providerID: "example"))
    #expect(unoffered.newSessionModel(levels: [:], recents: recents) == other.ref)

    // Recents beat the last session, which beats the server's newest.
    let unconfigured = OpenCodeModelCatalog(models: models, defaultModel: newest)
    #expect(unconfigured.newSessionModel(levels: [:], recents: ["gone/model"] + recents, lastSession: lastSession) == other.ref)
    #expect(unconfigured.newSessionModel(levels: [:], recents: [], lastSession: lastSession) == lastSession)
    #expect(unconfigured.newSessionModel(levels: [opus.id: "default"], recents: [], lastSession: lastSession) == opus.ref)
    #expect(unconfigured.newSessionModel(levels: [:], recents: ["gone/model"], lastSession: .init(id: "gone", providerID: "example")) == newest.ref)
    #expect(unconfigured.newSessionModel(levels: [:], recents: []) == newest.ref)
    #expect(OpenCodeModelCatalog(models: [], defaultModel: nil).newSessionModel(levels: [:], recents: recents) == nil)
  }

  /// The last session's model is the newest root session's that names one,
  /// archived sessions and subagents aside.
  @Test
  func theLastSessionsModelIsTheNewestRootSessions() {
    func session(_ id: String, _ model: String?, at seconds: TimeInterval, parent: String? = nil, archived: Bool = false) -> OpenCodeSession {
      OpenCodeSession(
        id: id, title: id, projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: seconds),
        model: model.map { OpenCodeModelRef(id: $0, providerID: "example") }, parentID: parent,
        archivedMilliseconds: archived ? 1 : nil
      )
    }
    let sessions = [
      session("older", "opus", at: 10),
      session("unnamed", nil, at: 40),
      session("subagent", "tiny", at: 50, parent: "older"),
      session("archived", "gone", at: 60, archived: true),
      session("newest", "sonnet", at: 30),
    ]
    #expect(sessions.lastUsedModel == OpenCodeModelRef(id: "sonnet", providerID: "example"))
    #expect([OpenCodeSession]().lastUsedModel == nil)
  }

  /// With no pick on this phone, a draft starts on the person's last
  /// session's model rather than the server's newest (often a free alpha).
  @Test
  func aDraftWithNoRecentPicksStartsOnTheLastSessionsModel() async {
    let newest = OpenCodeModel(modelID: "seaglass-alpha-free", providerID: "opencode", name: "Seaglass Alpha Free")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus", variants: ["low", "high"])
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(
      server: testServer, draftProject: project, projects: [project], lastSessionModel: opus.ref(variant: "high")
    )
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest) }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [newest, opus]
      $0.currentModel = opus.ref(variant: "high")
      $0.automaticModel = opus.ref(variant: "high")
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest, opus]) }
    }
  }

  /// A `model` set in the config still comes first.
  @Test
  func aDraftStartsOnTheConfiguredModelBeforeRecentsAndTheLastSession() async {
    let configured = OpenCodeModel(modelID: "configured", providerID: "example", name: "Configured")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let other = OpenCodeModel(modelID: "other", providerID: "example", name: "Other")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project], lastSessionModel: other.ref)
    state.$recentModelIDs.withLock { $0 = [opus.id] }
    defer { state.$recentModelIDs.withLock { $0 = [] } }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in
        OpenCodeModelCatalog(models: [configured, opus, other], defaultModel: configured, configuredModel: configured.ref)
      }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [configured, opus, other]
      $0.currentModel = configured.ref
      $0.automaticModel = configured.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [configured, opus, other]) }
    }
  }

  /// No pick and no session to go by: the server's default is all there is.
  @Test
  func aDraftWithNoRecentPicksOrSessionsStartsOnTheServersDefault() async {
    let newest = OpenCodeModel(modelID: "seaglass-alpha-free", providerID: "opencode", name: "Seaglass Alpha Free")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let store = TestStore(initialState: SessionFeature.State(server: testServer, draftProject: project, projects: [project])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest) }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [newest, opus]
      $0.currentModel = newest.ref
      $0.automaticModel = newest.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest, opus]) }
    }
  }

  /// A config that couldn't be read names no model, so the server's newest
  /// never beats a recent pick.
  @Test
  func aDraftWhoseConfigWasntReadStillStartsOnTheLastPick() async {
    let newest = OpenCodeModel(modelID: "seaglass-alpha-free", providerID: "opencode", name: "Seaglass Alpha Free")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.$recentModelIDs.withLock { $0 = [opus.id] }
    defer { state.$recentModelIDs.withLock { $0 = [] } }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      // What `modelCatalog` returns when `/api/config` fails.
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest, configuredModel: nil) }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [newest, opus]
      $0.currentModel = opus.ref
      $0.automaticModel = opus.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest, opus]) }
    }
  }

  /// A cold server's first list can lack the provider of the usual model:
  /// the draft chooses again when the full list arrives, until it's picked.
  @Test
  func aDraftChoosesAgainWhenTheCatalogGrowsUntilAPick() async {
    let newest = OpenCodeModel(modelID: "seaglass-alpha-free", providerID: "opencode", name: "Seaglass Alpha Free")
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let state = SessionFeature.State(server: testServer, draftProject: project, projects: [project])
    state.$recentModelIDs.withLock { $0 = [opus.id] }
    defer { state.$recentModelIDs.withLock { $0 = [] } }
    let catalogs = LockIsolated([
      OpenCodeModelCatalog(models: [newest], defaultModel: newest),
      OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest),
      OpenCodeModelCatalog(models: [newest, opus], defaultModel: newest),
    ])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in catalogs.withValue { $0.removeFirst() } }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [newest]
      $0.currentModel = newest.ref
      $0.automaticModel = newest.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest]) }
    }
    await store.send(.catalogChanged(.models))
    await store.receive(\.modelsResponse.success) {
      $0.models = [newest, opus]
      $0.currentModel = opus.ref
      $0.automaticModel = opus.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [newest, opus]) }
    }
    await store.send(.modelPickedWithLevel(newest, nil)) {
      $0.currentModel = newest.ref
      $0.activePicker = nil
      $0.$recentModelIDs.withLock { $0 = [newest.id, opus.id] }
    }
    await store.send(.catalogChanged(.models))
    await store.receive(\.modelsResponse.success)
  }

  /// A model picked on the draft stays when the catalog is read again.
  @Test
  func aDraftsPickOutlastsTheServersDefault() async {
    let opus = OpenCodeModel(modelID: "opus", providerID: "example", name: "Opus")
    let other = OpenCodeModel(modelID: "other", providerID: "example", name: "Other")
    let project = OpenCodeProject(id: "proj_1", name: "demo", directory: "/tmp/demo")
    let store = TestStore(initialState: SessionFeature.State(server: testServer, draftProject: project, projects: [project])) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in OpenCodeModelCatalog(models: [opus, other], defaultModel: opus) }
    }

    await store.send(.modelButtonTapped) {
      $0.activePicker = .model
      $0.isLoadingModels = true
    }
    await store.receive(\.modelsResponse.success) {
      $0.isLoadingModels = false
      $0.models = [opus, other]
      $0.currentModel = opus.ref
      $0.automaticModel = opus.ref
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [opus, other]) }
    }
    await store.send(.modelPicked(other)) {
      $0.currentModel = other.ref
      $0.activePicker = nil
    }
    await store.send(.modelButtonTapped) { $0.activePicker = .model }
    await store.receive(\.modelsResponse.success)
    #expect(store.state.currentModel == other.ref)
  }

  @Test
  func openingThePickerRefreshesModelsAlreadyListed() async {
    let tiny = OpenCodeModel(modelID: "example-model-tiny", providerID: "opencode", name: "Example Model Tiny")
    let added = OpenCodeModel(modelID: "example-model-added", providerID: "example", name: "Example Model Added")
    let catalogs = LockIsolated([
      OpenCodeModelCatalog(models: [tiny, added], defaultModel: nil),
      OpenCodeModelCatalog(models: [], defaultModel: nil),
    ])
    var state = makeState(session: testSession(directory: "/tmp/demo"))
    state.models = [tiny]
    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in catalogs.withValue { $0.removeFirst() } }
    }

    // The listed models stay up (no spinner) while the server is asked again.
    await store.send(.modelButtonTapped) { $0.activePicker = .model }
    await store.receive(\.modelsResponse.success) {
      $0.models = [tiny, added]
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: [tiny, added]) }
    }

    // A momentarily empty answer keeps what is listed.
    await store.send(.modelButtonTapped)
    await store.receive(\.modelsResponse.success)
  }

  /// A model and its Fast mode share an API model ID and differ only by
  /// catalog key: the picker lists each once, checks only the session's
  /// model, and switching names the key.
  @Test
  func modesSharingAnAPIModelIDAreDistinctPickerRows() async {
    let base = OpenCodeModel(modelID: "model-a", providerID: "example", name: "Model A", variants: ["high"])
    let fast = OpenCodeModel(
      modelID: "model-a", providerID: "example", name: "Model A Fast", catalogID: "model-a-fast", variants: ["high"]
    )
    let catalog = OpenCodeModelCatalog(models: [base, fast], defaultModel: nil)
    var state = makeState(
      session: testSession(directory: "/tmp/demo", model: OpenCodeModelRef(id: "model-a", providerID: "example", variant: "high"))
    )
    state.models = catalog.models
    state.$favoriteModelIDs.withLock { $0 = [fast.id] }
    defer { state.$favoriteModelIDs.withLock { $0 = [] } }
    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in catalog }
    }
    // Opening refreshes the list behind the picker; the answer replaces it.
    await store.send(.modelButtonTapped) { $0.activePicker = .model }
    await store.receive(\.modelsResponse.success) {
      $0.$modelDisplayNamesByServer.withLock { $0[self.testServer.persistenceID] = .init(models: catalog.models) }
    }

    var rows: [OpenCodeModel] { store.state.favoriteModels + store.state.unfavoriteModels }
    #expect(rows.map(\.id) == ["example/model-a-fast", "example/model-a"])
    #expect(store.state.favoriteModels == [fast])
    #expect(rows.filter { $0.id == store.state.currentModelInfo?.id } == [base])
    #expect(store.state.currentModelLabel == "Model A · High")

    await store.send(.modelPicked(fast)) {
      $0.currentModel = OpenCodeModelRef(id: "model-a-fast", providerID: "example", variant: "high")
      $0.pendingModel = OpenCodeModelRef(id: "model-a-fast", providerID: "example", variant: "high")
      $0.activePicker = nil
    }
    #expect(rows.filter { $0.id == store.state.currentModelInfo?.id } == [fast])
    #expect(store.state.currentModelLabel == "Model A Fast · High")
  }

  @Test
  func togglingFavoritePinsModel() async {
    let fast = OpenCodeModel(modelID: "example-model-fast", providerID: "opencode", name: "Example Model Fast")
    let tiny = OpenCodeModel(modelID: "example-model-tiny", providerID: "opencode", name: "Example Model Tiny")

    var state = makeState()
    state.models = [tiny, fast]

    let store = TestStore(initialState: state) {
      SessionFeature()
    }

    await store.send(.toggleFavoriteModel(fast)) {
      $0.$favoriteModelIDs.withLock { $0 = [fast.id] }
    }
    #expect(store.state.favoriteModels == [fast])
    #expect(store.state.unfavoriteModels == [tiny])

    await store.send(.toggleFavoriteModel(fast)) {
      $0.$favoriteModelIDs.withLock { $0 = [] }
    }
  }
}
