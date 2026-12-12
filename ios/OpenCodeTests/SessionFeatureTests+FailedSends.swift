import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  // MARK: Failed sends

  static let sentID = "msg_00000000000100000000000000"

  /// A send store whose POSTs follow `attempt` (by its 1-based number) and
  /// whose message reads find the prompt only once `serverHasIt` is set.
  func failedSendStore(
    _ state: SessionFeature.State,
    kept: UndeliveredPrompts = UndeliveredPrompts(),
    attempts: LockIsolated<[(String, OpenCodeDelivery)]>,
    serverHasIt: LockIsolated<Bool> = .init(false),
    attempt: @escaping @Sendable (Int) throws(OpenCodeClientError) -> Void
  ) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.serverID = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = kept
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, messageID, delivery throws(OpenCodeClientError) in
        let count = attempts.withValue { $0.append((messageID, delivery)); return $0.count }
        try attempt(count)
      }
      $0.openCodeClient.message = { _, _, messageID throws(OpenCodeClientError) in
        guard serverHasIt.value else { throw OpenCodeClientError(message: "Missing", statusCode: 404) }
        return [.userText(id: messageID, text: "hello")]
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.getSession = { _, _ in try? await Task.sleep(for: .seconds(3600)); return testSession() }
      $0.openCodeClient.transcript = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      // The reply's wait isn't part of these tests.
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
  }

  @Test
  func aFailedSendKeepsItsBubbleAndTheComposerStaysEmpty() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: session, draft: "hello"), kept: kept, attempts: attempts) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }

    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(\.promptFailed) {
      $0.promptStates = [:]
      $0.isAwaitingReply = false
      $0.failedSends = [.init(
        pending: .init(messageID: Self.sentID, text: "hello", attachments: [], requestEpoch: 1),
        reason: "The server returned HTTP 400."
      )]
    }
    // Home's cache hears the confirmed transcript, without the failed message.
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: []))
    // The words stay in their bubble, not back in the composer.
    #expect(store.state.items == [.userText(id: Self.sentID, text: "hello")])
    #expect(store.state.draft.isEmpty)
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).map(\.pending.messageID) == [Self.sentID])

    // It reached the server after all: the transcript's copy settles it.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptResponse(sessionID: session.id, .success([.userText(id: Self.sentID, text: "hello")])))
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.items.map(\.id) == [Self.sentID])
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).isEmpty)
  }

  @Test
  func retrySendsTheSameMessageAgain() async {
    let session = testSession()
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: session, draft: "hello"), attempts: attempts) { count throws(OpenCodeClientError) in
      if count == 1 { throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    await store.send(.failedSendRetryTapped(Self.sentID)) {
      $0.failedSends = []
      $0.isAwaitingReply = true
      $0.promptStates[Self.sentID] = .init(requestEpoch: 2)
    }
    await store.receive(.promptAdmitted(sessionID: session.id, messageID: Self.sentID, requestEpoch: 2))
    #expect(attempts.value.map(\.0) == [Self.sentID, Self.sentID], "Retry reuses the message ID")
    #expect(store.state.items == [.userText(id: Self.sentID, text: "hello")], "The bubble stays in place")
    #expect(store.state.lastSentItemID == Self.sentID)
    #expect(store.state.sendGeneration == 1, "A retry doesn't fly from the composer")
    await store.skipInFlightEffects()
  }

  @Test
  func retryAfterATimeoutTheServerReceivedDoesNotSendTwice() async {
    let session = testSession()
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let serverHasIt = LockIsolated(false)
    let store = failedSendStore(makeState(session: session, draft: "hello"), attempts: attempts, serverHasIt: serverHasIt) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError.unreachable(.interrupted)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    // Every lookup missed it, so it shows as failed…
    await store.receive(\.promptFailed)
    #expect(store.state.failedSends.ids == [Self.sentID])
    // It was tried again on its own, for its whole window, before failing for good.
    let tried = attempts.value.count
    #expect(tried > 5)
    // …but the server admitted it late. Retry finds it instead of posting.
    serverHasIt.setValue(true)
    await store.send(.failedSendRetryTapped(Self.sentID))
    await store.receive(.promptAdmitted(sessionID: session.id, messageID: Self.sentID, requestEpoch: 2))
    #expect(attempts.value.count == tried, "No further POST")
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.items == [.userText(id: Self.sentID, text: "hello")])
    await store.skipInFlightEffects()
  }

  nonisolated static let folderGone = OpenCodeClientError(
    message: OpenCodeClientError.folderGoneMessage, statusCode: 404
  )

  /// A session in a worktree that was removed, whose project lives on.
  func folderGoneState() -> SessionFeature.State {
    var state = makeState(session: testSession(directory: "/work/linked"), draft: "hello")
    state.projects = [OpenCodeProject(id: "p", name: "repo", directory: "/work/repo")]
    return state
  }

  func expectFolderGoneFailure(_ store: TestStoreOf<SessionFeature>, sessionID: String) async {
    await store.send(.sendTapped) { expectOptimisticSend(&$0) }
    await store.receive(\.promptFailed) {
      $0.promptStates = [:]
      $0.isAwaitingReply = false
      $0.failedSends = [.init(
        pending: .init(messageID: Self.sentID, text: "hello", attachments: [], requestEpoch: 1),
        reason: OpenCodeClientError.folderGoneMessage
      )]
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: sessionID, items: []))
  }

  @Test
  func aSessionWhoseFolderIsGoneMovesToItsProjectAndSendsAgain() async {
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let moves = LockIsolated<[String]>([])
    let store = failedSendStore(folderGoneState(), attempts: attempts) { count throws(OpenCodeClientError) in
      if count == 1 { throw Self.folderGone }
    }
    store.dependencies.openCodeClient.moveSession = { _, sessionID, directory in
      moves.withValue { $0.append("\(sessionID) → \(directory)") }
    }

    await expectFolderGoneFailure(store, sessionID: "ses_1")
    #expect(store.state.failedSends.first?.isFolderGone == true)
    #expect(store.state.missingFolderMoveTarget?.directory == "/work/repo")

    await store.send(.failedSendMoveTapped(Self.sentID)) { $0.movingFailedSendID = Self.sentID }
    // The send goes again under its own ID once the session has moved.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.receive(.missingFolderMoved(sessionID: "ses_1", messageID: Self.sentID, directory: "/work/repo")) {
      $0.movingFailedSendID = nil
      $0.session?.directory = "/work/repo"
      $0.familySessions[0].directory = "/work/repo"
      // Requests, models, and shells are read again in the new folder.
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
      $0.isLoadingModels = true
      $0.failedSends = []
      $0.isAwaitingReply = true
      $0.promptStates[Self.sentID] = .init(requestEpoch: 2)
    }
    await store.receive(.promptAdmitted(sessionID: "ses_1", messageID: Self.sentID, requestEpoch: 2))
    #expect(moves.value == ["ses_1 → /work/repo"])
    #expect(attempts.value.map(\.0) == [Self.sentID, Self.sentID])
    #expect(store.state.missingFolderMoveTarget == nil, "Already in its project's folder")
    await store.skipInFlightEffects()
  }

  @Test
  func aSessionWithNowhereToMoveOffersOnlyRetry() async {
    var state = folderGoneState()
    // Its project's folder is the one that's gone.
    state.projects = [OpenCodeProject(id: "p", name: "linked", directory: "/work/linked")]
    let store = failedSendStore(state, attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw Self.folderGone
    }

    await expectFolderGoneFailure(store, sessionID: "ses_1")
    #expect(store.state.missingFolderMoveTarget == nil)
    await store.send(.failedSendMoveTapped(Self.sentID))
  }

  /// A move on its way holds Move to and Retry, and a failed move keeps
  /// offering Move to once settled.
  @Test
  func aMoveOnItsWayHoldsAnotherMoveAndRetry() async {
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let moves = LockIsolated(0)
    let gate = AsyncStream<Void>.makeStream()
    let store = failedSendStore(folderGoneState(), attempts: attempts) { _ throws(OpenCodeClientError) in
      throw Self.folderGone
    }
    store.dependencies.openCodeClient.moveSession = { _, _, _ throws(OpenCodeClientError) in
      let count = moves.withValue { $0 += 1; return $0 }
      if count == 1 { for await _ in gate.stream { break } }
      throw OpenCodeClientError(message: "Directory does not exist: /work/repo", statusCode: 400)
    }

    await expectFolderGoneFailure(store, sessionID: "ses_1")
    await store.send(.failedSendMoveTapped(Self.sentID)) { $0.movingFailedSendID = Self.sentID }
    await store.send(.failedSendMoveTapped(Self.sentID))
    await store.send(.failedSendRetryTapped(Self.sentID))
    gate.continuation.finish()
    await store.receive(\.missingFolderMoveFailed) {
      $0.movingFailedSendID = nil
      $0.failedSends[id: Self.sentID]?.reason = "Couldn’t move session"
    }
    #expect(moves.value == 1)
    #expect(attempts.value.count == 1, "Retry waited for the move")
    #expect(store.state.failedSends[id: Self.sentID]?.isFolderGone == true)
    #expect(store.state.session?.directory == "/work/linked")

    // Settled, it can move again.
    await store.send(.failedSendMoveTapped(Self.sentID)) { $0.movingFailedSendID = Self.sentID }
    await store.receive(\.missingFolderMoveFailed) { $0.movingFailedSendID = nil }
    #expect(moves.value == 2)
  }

  /// Deleted while its move is on its way: the session still moves, and
  /// nothing is sent.
  @Test
  func deletingTheMovingSendLetsTheMoveFinishWithoutSending() async {
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let gate = AsyncStream<Void>.makeStream()
    let store = failedSendStore(folderGoneState(), attempts: attempts) { _ throws(OpenCodeClientError) in
      throw Self.folderGone
    }
    store.dependencies.openCodeClient.moveSession = { _, _, _ in
      for await _ in gate.stream { break }
    }

    await expectFolderGoneFailure(store, sessionID: "ses_1")
    await store.send(.failedSendMoveTapped(Self.sentID)) { $0.movingFailedSendID = Self.sentID }
    await store.send(.failedSendDeleteTapped(Self.sentID)) {
      $0.movingFailedSendID = nil
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
    }
    await store.receive(.acceptedTranscriptUpdated(sessionID: "ses_1", items: []))
    store.exhaustivity = .off(showSkippedAssertions: false)
    gate.continuation.finish()
    await store.receive(.missingFolderMoved(sessionID: "ses_1", messageID: Self.sentID, directory: "/work/repo")) {
      $0.session?.directory = "/work/repo"
      $0.familySessions[0].directory = "/work/repo"
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
      $0.isLoadingModels = true
    }
    #expect(attempts.value.count == 1, "Nothing sent")
    await store.skipInFlightEffects()
  }

  /// Moved by the server (or another screen's Move to): what was read in the
  /// old folder is read again in the new one, which clears a failed request read.
  @Test
  func aMovedSessionRereadsRequestsModelsAndShellsInItsNewFolder() async {
    let reads = LockIsolated<[String]>([])
    let requestsGate = AsyncStream<Void>.makeStream()
    let modelsGate = AsyncStream<Void>.makeStream()
    let shellsGate = AsyncStream<Void>.makeStream()
    var state = makeState(session: testSession(directory: "/work/linked"))
    state.streamIsHealthy = true
    state.requestLoadError = "Couldn’t load requests"
    state.requestFailureAwaitingReconnect = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, directory in
        reads.withValue { $0.append("requests \(directory)") }
        for await _ in requestsGate.stream { break }
        return OpenCodePendingRequests(permissions: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, directory in
        reads.withValue { $0.append("models \(directory ?? "none")") }
        for await _ in modelsGate.stream { break }
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.runningShells = { _, directory in
        reads.withValue { $0.append("shells \(directory)") }
        for await _ in shellsGate.stream { break }
        return []
      }
    }

    await store.send(.sessionMoved(sessionID: "ses_1", directory: "/work/repo")) {
      $0.session?.directory = "/work/repo"
      $0.familySessions[0].directory = "/work/repo"
      $0.requestLoadAttempt = .initial
      $0.requestLoadError = nil
      $0.pendingWorkPollSeconds = 60
      $0.isLoadingModels = true
    }
    await store.receive(.pendingInputsResponse(sessionID: "ses_1", []))
    requestsGate.continuation.finish()
    await store.receive(.pendingRequestsResponse(sessionID: "ses_1", .success(OpenCodePendingRequests(permissions: [])))) {
      $0.requestLoadAttempt = nil
      $0.requestFailureAwaitingReconnect = false
      $0.requestArrivalsAreLive = true
    }
    modelsGate.continuation.finish()
    await store.receive(.modelsResponse(.success(.init(models: [], defaultModel: nil)))) {
      $0.isLoadingModels = false
    }
    shellsGate.continuation.finish()
    await store.receive(.shellsResponse(sessionID: "ses_1", .success([])))
    #expect(reads.value.sorted() == ["models /work/repo", "requests /work/repo", "shells /work/repo"])

    // Already there: the server's event after this phone's move changes nothing.
    await store.send(.sessionMoved(sessionID: "ses_1", directory: "/work/repo"))
    await store.skipInFlightEffects()
  }

  /// A read on its way when the session moved, or a message read carrying
  /// the copy it started with, never takes the session back to the old folder.
  @Test
  func aReadThatPredatesTheMoveKeepsTheNewFolder() async {
    var state = makeState(session: testSession(directory: "/work/repo"))
    state.refresh = .init(id: 1, reason: .invalidation)
    state.refresh?.directoryChanged = true
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.refreshResponse(
      sessionID: "ses_1",
      requestID: 1,
      .success(.init(observed: testSession(directory: "/work/linked"), items: [], scope: .page, observedIsRead: true))
    ))
    #expect(store.state.session?.directory == "/work/repo")
    #expect(store.state.familySessions.map(\.directory) == ["/work/repo"])
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func editPutsTheWordsAndAttachmentsBackInTheComposer() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    let image = OpenCodeOutgoingAttachment(data: Data([0x89, 0x50]), mime: "image/png")
    var state = makeState(session: session, draft: "hello")
    state.pendingAttachments = [image]
    let store = failedSendStore(state, kept: kept, attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    #expect(store.state.items.map(\.id) == ["\(Self.sentID)-images", Self.sentID], "The image stays with its message")
    #expect(store.state.pendingAttachments.isEmpty)

    await store.send(\.binding.draft, "and then")
    await store.send(.failedSendEditTapped(Self.sentID)) {
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
      $0.draft = "hello\n\nand then"
      $0.pendingAttachments = [image]
    }
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).isEmpty)
  }

  @Test
  func deleteRemovesTheFailedMessage() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    let store = failedSendStore(makeState(session: session, draft: "hello"), kept: kept, attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    await store.send(.failedSendDeleteTapped(Self.sentID)) {
      $0.failedSends = []
      $0.items = []
      $0.optimisticPromptIDs = []
    }
    #expect(store.state.draft.isEmpty)
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).isEmpty)
  }

  @Test(arguments: [OpenCodeDelivery.steer, .queue])
  func retryKeepsTheDeliveryMode(_ delivery: OpenCodeDelivery) async {
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: testSession(), isRunning: true, draft: "Do this next"), attempts: attempts) { count throws(OpenCodeClientError) in
      if count == 1 { throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(delivery == .queue ? .queueTapped : .sendTapped)
    #expect(store.state.queuedInputs.map(\.delivery) == [delivery])
    await store.receive(\.promptFailed)
    // The pending row becomes a failed bubble in the transcript.
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.items == [.userText(id: Self.sentID, text: "Do this next")])
    #expect(store.state.failedSends[id: Self.sentID]?.pending.delivery == delivery)

    // Still mid-run, it goes back to a pending row with its mode.
    await store.send(.failedSendRetryTapped(Self.sentID))
    #expect(store.state.items.isEmpty)
    #expect(store.state.queuedInputs.map(\.delivery) == [delivery])
    await store.receive(\.promptAdmitted)
    #expect(attempts.value.map(\.1) == [delivery, delivery])
    #expect(attempts.value.map(\.0) == [Self.sentID, Self.sentID])
    await store.skipInFlightEffects()
  }

  @Test
  func theCacheNeverHoldsASendStillInFlight() async {
    let session = testSession()
    let earlier = OpenCodeTranscriptItem.userText(id: "msg_earlier", text: "Earlier")
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: makeState(session: session, cachedItems: [earlier], draft: "hello")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        for await _ in gate.stream { break }
        throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sendTapped)
    #expect(store.state.items.map(\.id) == [earlier.id, Self.sentID])
    // A read lands while the POST is still out: the cache gets only what the server confirmed.
    await store.send(.transcriptResponse(sessionID: session.id, .success([earlier])))
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: [earlier]))
    gate.continuation.yield()
    gate.continuation.finish()
    await store.receive(\.promptFailed)
    await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: [earlier]))
    #expect(store.state.items.map(\.id) == [earlier.id, Self.sentID])
  }

  @Test
  func restoringAFailedSendTheServerHasResolvesIt() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    kept.keep(
      .init(messageID: Self.sentID, text: "hello", attachments: [], requestEpoch: 1),
      reason: "The server returned HTTP 400.", serverKey: testServer.persistenceID, sessionID: session.id
    )
    // The transcript, from the server, already has it when the screen starts.
    let store = failedSendStore(
      makeState(session: session, cachedItems: [.userText(id: Self.sentID, text: "hello")]),
      kept: kept, attempts: .init([])
    ) { _ throws(OpenCodeClientError) in }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.items == [.userText(id: Self.sentID, text: "hello")])
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aFailedSendTheInboxHasKeepsItsBubbleAndImages() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    var state = makeState(session: session, draft: "hello")
    state.pendingAttachments = [OpenCodeOutgoingAttachment(data: Data([0x89, 0x50]), mime: "image/png")]
    let store = failedSendStore(state, kept: kept, attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Couldn’t reach the OpenCode server.")
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    let rows = store.state.items

    // The server had it after all and is holding it for the next step.
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: Self.sentID, text: "hello", delivery: .steer)]))
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.items == rows, "Its bubble, image included, stays until the echo")
    #expect(store.state.queuedInputs.isEmpty, "Never a second, pending copy")
    #expect(kept.entries(serverKey: testServer.persistenceID, sessionID: session.id).isEmpty)
  }

  @Test
  func aRetryTheInboxListsAsARunStartsIsShownOnce() async {
    let session = testSession()
    let attempts = LockIsolated<[(String, OpenCodeDelivery)]>([])
    let store = failedSendStore(makeState(session: session, draft: "hello"), attempts: attempts) { count throws(OpenCodeClientError) in
      if count == 1 { throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    await store.send(.failedSendRetryTapped(Self.sentID))
    await store.receive(\.promptAdmitted)
    // Another client started a run, so the server holds the retry in its inbox.
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.send(.pendingInputsResponse(sessionID: session.id, [.init(id: Self.sentID, text: "hello", delivery: .steer)]))
    #expect(store.state.items.filter { TranscriptEntry.promptID(for: $0) == Self.sentID }.count == 1)
    #expect(store.state.queuedInputs.isEmpty)
    await store.skipInFlightEffects()
  }

  /// The server admits an idle send to its inbox before its run's first step
  /// delivers it. The bubble is already in the transcript, so an inbox read
  /// landing first (or late, after the echo) never adds a steering row too.
  @Test(arguments: [false, true])
  func anIdleSendTheInboxListsIsShownOnce(listedAfterEcho: Bool) async {
    let session = testSession()
    let store = failedSendStore(makeState(session: session, draft: "hello"), attempts: .init([])) { _ throws(OpenCodeClientError) in }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.externalRunStateChanged(isRunning: true))
    let listing = [OpenCodePendingInput(id: Self.sentID, text: "hello", delivery: .steer)]
    if listedAfterEcho {
      await store.send(.transcriptResponse(sessionID: session.id, .success([.userText(id: Self.sentID, text: "hello")])))
    }
    await store.send(.pendingInputsResponse(sessionID: session.id, listing))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.items.filter { TranscriptEntry.promptID(for: $0) == Self.sentID }.count == 1)
    let entries = TranscriptEntry.build(from: store.state.visibleItems, isRunning: true)
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: entries, previousQueued: [],
      previousEntryStableIDs: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.id) }), previousQueuedStableIDs: [:],
      entries: entries, queued: store.state.queuedInputRows
    )
    #expect(plan.supersededQueuedIDs.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aFailedMessageRetriedMidRunKeepsItsRowIdentity() {
    let failed = TranscriptEntry.build(from: [.userText(id: Self.sentID, text: "hello")])
    let pending = [OpenCodeQueuedInput(input: .init(id: Self.sentID, text: "hello", delivery: .queue), images: [])]
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: failed, previousQueued: [],
      previousEntryStableIDs: ["user-\(Self.sentID)": "row-1"], previousQueuedStableIDs: [:],
      entries: [], queued: pending
    )
    #expect(plan.queuedStableIDs[Self.sentID] == "row-1")
  }

  @Test
  func aFailedSendComesBackWhenTheSessionReopens() async {
    let session = testSession()
    let kept = UndeliveredPrompts()
    let first = failedSendStore(makeState(session: session, draft: "hello"), kept: kept, attempts: .init([])) { _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }
    first.exhaustivity = .off(showSkippedAssertions: false)
    await first.send(.sendTapped)
    await first.receive(\.promptFailed)

    // The reader left and opened the session again: a new screen.
    let reopened = failedSendStore(
      makeState(session: session, cachedItems: [.userText(id: "msg_earlier", text: "Earlier")]),
      kept: kept, attempts: .init([])
    ) { _ throws(OpenCodeClientError) in }
    reopened.exhaustivity = .off(showSkippedAssertions: false)
    await reopened.send(.task)
    #expect(reopened.state.failedSends.ids == [Self.sentID])
    #expect(reopened.state.items.map(\.id) == ["msg_earlier", Self.sentID])
    // Caches never hold the failed bubble as if it were sent.
    #expect(reopened.state.cacheableItems.map(\.id) == ["msg_earlier"])
    await reopened.send(.task)
    #expect(reopened.state.items.map(\.id) == ["msg_earlier", Self.sentID], "Restoring twice adds nothing")
    await reopened.skipInFlightEffects()
  }

  /// Lets running effects reach their next clock sleep.
  func settleEffects() async {
    for _ in 0..<20 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(30))
  }

  @Test
  func interruptingAnActiveSessionWaitsForServerState() async {
    let session = testSession()
    let store = TestStore(initialState: makeState(session: session, isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.interrupt = { _, sessionID in
        #expect(sessionID == "ses_1")
        return true
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
      $0.continuousClock = TestClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptAcknowledged(sessionID: "ses_1", generation: 1, interrupted: true))
    await store.send(.interruptTapped)
    #expect(store.state.isExternallyActive)
    #expect(store.state.isInterrupting)
    await store.send(.externalRunStateChanged(isRunning: false)) {
      $0.isExternallyActive = false
      $0.isInterrupting = false
    }
    await store.receive(.refreshRequested(.runState))
    await store.receive(\.refreshResponse)
    await store.skipReceivedActions()
  }

  /// Stop's request goes again on a dropped connection on the shared request
  /// policy (five attempts), reading the session before each retry, then
  /// gives up: Stop comes back with “Couldn’t stop session”.
  @Test
  func interruptFailureKeepsSessionActiveAndShowsFeedback() async {
    let attempts = LockIsolated(0)
    let store = TestStore(initialState: makeState(isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.interrupt = { (_, _) throws(OpenCodeClientError) in
        attempts.withValue { $0 += 1 }
        throw OpenCodeClientError.unreachable(.interrupted)
      }
      $0.openCodeClient.isSessionActive = { _, _ in true }
    }

    await store.send(.interruptTapped) {
      $0.isInterrupting = true
      $0.runWorkGeneration = 1
      $0.stopAttempt = .init(steering: [])
    }
    await store.receive(.interruptFailed(sessionID: "ses_1", generation: 1)) {
      $0.isInterrupting = false
      $0.stopAttempt = nil
      $0.items = [.info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t stop session")]
    }
    #expect(attempts.value == 5, "The first try and four more")
    #expect(store.state.isExternallyActive)
    #expect(store.state.isRunning, "Stop is back for another try")
  }
}
