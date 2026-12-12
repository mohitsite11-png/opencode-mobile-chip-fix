import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Sending never waits for the server: each send shows at once, and the
/// outbox delivers a session's sends one at a time, in order.
@MainActor
struct SendOutboxTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .distantPast)
  private let first = "msg_00000000000100000000000000"
  private let second = "msg_00000000000200000000000000"
  private let third = "msg_00000000000300000000000000"

  /// POSTs in arrival order, each with its delivery.
  private typealias Posts = LockIsolated<[(id: String, delivery: OpenCodeDelivery)]>

  /// A gate a test opens to let a held request finish.
  private final class Gate: Sendable {
    private let stream = AsyncStream<Void>.makeStream()
    func wait() async { for await _ in stream.stream { break } }
    func open() {
      stream.continuation.yield()
      stream.continuation.finish()
    }
  }

  private func store(
    _ state: SessionFeature.State,
    posts: Posts,
    post: @escaping @Sendable (_ id: String, _ attempt: Int) async throws(OpenCodeClientError) -> Void = { _, _ throws(OpenCodeClientError) in },
    dependencies: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, id, delivery throws(OpenCodeClientError) in
        let attempt = posts.withValue { posts in
          posts.append((id, delivery))
          return posts.filter { $0.id == id }.count
        }
        try await post(id, attempt)
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "Chat", projectID: "p", directory: "/project", updatedAt: .distantPast)
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Missing", statusCode: 404) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, _ in Issue.record("Nothing waiting in the outbox needs a PATCH") }
      $0.openCodeClient.cancelPendingInput = { _, _, _ in Issue.record("Nothing waiting in the outbox needs a DELETE") }
      // The reply's wait isn't part of these tests.
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
      // After Stop, the server has nothing running.
      $0.openCodeClient.isSessionActive = { _, _ in false }
      dependencies(&$0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func running(draft: String) -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [.userText(id: "msg_earlier", text: "Earlier")])
    state.isExternallyActive = true
    state.draft = draft
    return state
  }

  private func type(_ text: String, into store: TestStoreOf<SessionFeature>) async {
    await store.send(\.binding.draft, text)
  }

  /// Lets the outbox's worker run up to its next wait.
  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  /// Waits for the server to have admitted each send. Delivery is in order,
  /// but each send's report reaches the reducer from its own effect, so the
  /// actions may arrive in either order.
  private func waitForAdmission(of ids: [String], in store: TestStoreOf<SessionFeature>) async {
    // A screen that came back follows a send too, so an older report of the
    // same send may arrive first and change nothing.
    for _ in 0..<(ids.count * 2) where !ids.allSatisfy({ store.state.promptStates[$0]?.admission == .admitted }) {
      await store.receive(\.promptAdmitted, timeout: .seconds(2))
    }
    for id in ids {
      #expect(store.state.promptStates[id]?.admission == .admitted, "\(id) was admitted")
    }
  }

  @Test
  func twoQuickSendsWhileTheFirstPostIsSlowBothShowAndDeliverInOrder() async {
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts) { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }

    await store.send(.sendTapped)
    #expect(store.state.canSendPrompt == false, "Nothing typed yet")
    await type("Then check the share extension", into: store)
    #expect(store.state.canSendPrompt, "The first send still on its way doesn't block the next")
    await store.send(.sendTapped)
    // Both show at once, in order, and the composer is clear.
    #expect(store.state.queuedInputs.map(\.id) == [first, second])
    #expect(store.state.queuedInputs.map(\.delivery) == [.steer, .steer])
    #expect(store.state.draft.isEmpty)
    #expect(store.state.lastSentItemID == second)
    #expect(store.state.sendGeneration == 2, "Each send flies from the composer")
    await settle()
    #expect(posts.value.map(\.id) == [first], "The second waits for the first, in order")

    slow.open()
    await waitForAdmission(of: [first, second], in: store)
    #expect(posts.value.map(\.id) == [first, second])
    #expect(!store.state.isSubmittingPrompt)
    await store.skipInFlightEffects()
  }

  /// A send being tried again looks like any send on its way: no note, no
  /// failure, Working as at its first moment, until the server has it.
  @Test
  func aTransientFailureRetriesQuietlyThenSucceeds() async {
    let posts = Posts([])
    let identities = LockIsolated<[NetworkRetry.Correlation]>([])
    let third = Gate()
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts) { _, attempt throws(OpenCodeClientError) in
      if let identity = NetworkRetry.manualOperation?.current { identities.withValue { $0.append(identity) } }
      switch attempt {
      case 1: throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
      case 2: throw OpenCodeClientError.unreachable(.interrupted)
      default: await third.wait()
      }
    }

    await store.send(.sendTapped)
    #expect(store.state.items == [.userText(id: first, text: "hello")], "The bubble shows at once")
    let atFirst = (store.state.isRunning, store.state.deliveryNotes, store.state.promptStates[first]?.admission)
    _ = await eventually { posts.value.count == 3 }
    await settle()
    // Two failed attempts later, it reads exactly as it did when it left.
    #expect(store.state.deliveryNotes.isEmpty, "No Sending… or retrying line")
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.isRunning == atFirst.0)
    #expect(store.state.deliveryNotes == atFirst.1)
    #expect(store.state.promptStates[first]?.admission == atFirst.2)
    third.open()
    await waitForAdmission(of: [first], in: store)
    #expect(store.state.deliveryNotes.isEmpty)
    #expect(store.state.failedSends.isEmpty)
    #expect(posts.value.map(\.id) == [first, first, first], "The same ID each time")
    #expect(identities.value.map(\.attempt) == [1, 2, 3])
    #expect(Set(identities.value.map(\.operationID)).count == 1)
    await store.skipInFlightEffects()
  }

  /// The actual TestFlight 341 error: an immediate ATS -1022 from an HTTP
  /// origin that answered other requests, then success on manual Retry.
  /// Drive the live client's error translation under the outbox's `.once`
  /// scope, so this pins quiet recovery and one owner of the retry together.
  @Test func anATSFailureOnAWorkingHTTPOriginRetriesSilentlyThroughTheLiveClient() async throws {
    let admissions = LockIsolated<[String]>([])
    let wirePosts = LockIsolated(0)
    let fixture = WireFixture(scheme: "http") { request in
      guard request.method == "POST" else { return .json(status: 200, body: #"{"data":[]}"#) }
      if wirePosts.withValue({ $0 += 1; return $0 }) == 1 {
        return .failure(.appTransportSecurityRequiresSecureConnection)
      }
      if let id = try? request.json()["id"] as? String { admissions.withValue { $0.append(id) } }
      return .json(status: 200, body: #"{"data":{}}"#)
    }
    defer { fixture.close() }
    // As during a real connection, a successful read establishes that ATS
    // allowed the exact origin. The send itself has never been admitted.
    _ = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, session.id)
    let posts = Posts([])
    let retry = Gate()
    var state = SessionFeature.State(server: fixture.server, session: session)
    state.draft = "hello"
    let server = fixture.server
    let sessionID = session.id
    let store = store(state, posts: posts) { id, attempt throws(OpenCodeClientError) in
      #expect(NetworkRetry.policy == .once)
      if attempt == 2 { await retry.wait() }
      try await OpenCodeClient.liveValue.sendPrompt(server, sessionID, "hello", [], [], id, .steer)
    }

    await store.send(.sendTapped)
    _ = await eventually { posts.value.count == 2 }
    await settle()
    #expect(wirePosts.value == 1, "Only the outbox retries; the client's once scope is preserved")
    #expect(store.state.failedSends.isEmpty)
    #expect(store.state.deliveryNotes.isEmpty)
    #expect(store.state.isRunning)
    #expect(store.state.items == [.userText(id: first, text: "hello")])
    retry.open()
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.map(\.id) == [first, first])
    #expect(wirePosts.value == 2)
    #expect(admissions.value == [first], "Exactly one admission, with the original message ID")
    let headers = fixture.requests.filter { $0.method == "POST" }.map(\.headers)
    #expect(headers.map { $0["X-OpenCode-Attempt"] } == ["1", "2"])
    #expect(headers[0]["X-OpenCode-Op"] == headers[1]["X-OpenCode-Op"])
    #expect(headers[0]["X-OpenCode-Req"] != headers[1]["X-OpenCode-Req"])
    #expect(store.state.failedSends.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aTerminalFailureOffersRetryAndHoldsLaterSends() async {
    let posts = Posts([])
    let identities = LockIsolated<[NetworkRetry.Correlation]>([])
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts) { id, attempt throws(OpenCodeClientError) in
      if let identity = NetworkRetry.manualOperation?.current { identities.withValue { $0.append(identity) } }
      guard id == first, attempt == 1 else { return }
      await slow.wait()
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }

    await store.send(.sendTapped)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    slow.open()
    await store.receive(\.promptFailed)
    #expect(store.state.failedSends.ids == [first])
    #expect(store.state.items.last == .userText(id: first, text: "Use the staging bucket"), "Its words stay in its bubble")
    #expect(store.state.queuedInputs.map(\.id) == [second], "The later send is still shown")
    #expect(store.state.deliveryNotes == [second: .waiting])
    await settle()
    #expect(posts.value.map(\.id) == [first], "The later send waits behind the failed one")

    await store.send(.failedSendRetryTapped(first))
    #expect(store.state.queuedInputs.map(\.id) == [first, second], "Shown ahead of the send that waited behind it")
    await waitForAdmission(of: [first, second], in: store)
    #expect(posts.value.map(\.id) == [first, first, second], "Retried in its own place, ahead of the later send")
    #expect(identities.value.map(\.attempt) == [1, 2, 1])
    #expect(identities.value[0].operationID == identities.value[1].operationID)
    #expect(identities.value[1].operationID != identities.value[2].operationID)
    #expect(store.state.failedSends.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func deletingAFailedSendLetsTheLaterOnesGo() async {
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts) { id, _ throws(OpenCodeClientError) in
      guard id == first else { return }
      await slow.wait()
      throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400)
    }

    await store.send(.sendTapped)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    slow.open()
    await store.receive(\.promptFailed)
    await store.send(.failedSendDeleteTapped(first))
    await waitForAdmission(of: [second], in: store)
    #expect(posts.value.map(\.id) == [first, second])
    await store.skipInFlightEffects()
  }

  /// Move to Queue and Delete on sends still waiting in the outbox change
  /// what's posted, with no PATCH or DELETE afterwards.
  @Test
  func changesToWaitingSendsAreMadeBeforeTheyArePosted() async {
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts) { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }

    await store.send(.sendTapped)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    await type("Never mind", into: store)
    await store.send(.sendTapped)
    await store.send(.pendingInputMoveToQueueTapped(second))
    await store.send(.pendingInputCancelTapped(third))
    #expect(store.state.queuedInputs.map(\.id) == [first, second])
    #expect(store.state.promptStates[third] == nil, "A send never posted has nothing to wait for")

    slow.open()
    await waitForAdmission(of: [first, second], in: store)
    await settle()
    #expect(posts.value.map(\.id) == [first, second], "The deleted send was never posted")
    #expect(posts.value.map(\.delivery) == [.steer, .queue], "The moved send was posted queued")
    await store.skipInFlightEffects()
  }

  @Test
  func aDraftsSecondSendGoesToTheSessionItsFirstCreates() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let created = OpenCodeSession(id: "ses_new", title: "New session", projectID: "p", directory: "/project", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.draft = "Find the flaky test"
    let posts = Posts([])
    let sessions = LockIsolated<[String]>([])
    let creations = LockIsolated(0)
    let slowCreate = Gate()
    let store = store(state, posts: posts, dependencies: {
      $0.openCodeClient.createSession = { _, _, _ in
        creations.withValue { $0 += 1 }
        await slowCreate.wait()
        return created
      }
      $0.openCodeClient.sendPrompt = { _, sessionID, _, _, _, id, delivery in
        sessions.withValue { $0.append(sessionID) }
        posts.withValue { $0.append((id, delivery)) }
      }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    })

    await store.send(.sendTapped)
    await type("And fix it", into: store)
    await store.send(.sendTapped)
    // Both show while the session is still being created.
    #expect(store.state.items.map(\.id) == [first])
    #expect(store.state.queuedInputs.map(\.id) == [second])
    #expect(store.state.draft.isEmpty)

    slowCreate.open()
    await waitForAdmission(of: [first, second], in: store)
    #expect(store.state.session == created)
    #expect(creations.value == 1, "One session for both")
    #expect(sessions.value == [created.id, created.id])
    #expect(posts.value.map(\.id) == [first, second])
    await store.skipInFlightEffects()
  }

  /// A screen opened after its session's sends left shows them, still on
  /// their way, and hears when they land.
  @Test
  func sendsStillOnTheirWayComeBackWithTheirSession() async {
    let outbox = PromptOutbox()
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let sent = store(running(draft: "Use the staging bucket"), posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }, dependencies: { $0.promptOutbox = outbox })
    await sent.send(.sendTapped)
    await sent.skipInFlightEffects()

    let reopened = store(running(draft: ""), posts: posts, dependencies: { $0.promptOutbox = outbox })
    await reopened.send(.task)
    #expect(reopened.state.queuedInputs.map(\.id) == [first])
    #expect(reopened.state.isSubmittingPrompt)
    slow.open()
    await reopened.receive(\.promptAdmitted)
    #expect(!reopened.state.isSubmittingPrompt)
    #expect(posts.value.map(\.id) == [first], "Sent once")
    await reopened.skipInFlightEffects()
  }

  // MARK: Intent on the outbox item

  /// Lets the first attempts fail and the send settle into waiting to try
  /// again (nothing in the store marks it: a retry is silent).
  private func waitForRetry(_ posts: Posts, attempts: Int = 1, in store: TestStoreOf<SessionFeature>, id: String? = nil) async {
    let outbox = store.dependencies.promptOutbox
    let id = id ?? first
    _ = await eventually { posts.value.count >= attempts && outbox.isRetrying(id) }
    await settle()
  }

  private let transient = OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)

  @Test
  func deletingASendBeingRetriedMeansItsNeverPostedAgain() async {
    let posts = Posts([])
    let clock = TestClock()
    let transient = transient
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw transient }
    }, dependencies: { $0.continuousClock = clock })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await store.send(.pendingInputCancelTapped(first))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(store.state.promptStates[first] == nil)
    await clock.advance(by: .seconds(60))
    await settle()
    #expect(posts.value.map(\.id) == [first], "Deleted while it waited to try again: never posted again")
    await store.finish()
  }

  @Test
  func movingASendBeingRetriedToTheQueuePostsItQueued() async {
    let posts = Posts([])
    let clock = TestClock()
    let transient = transient
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw transient }
    }, dependencies: { $0.continuousClock = clock })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await store.send(.pendingInputMoveToQueueTapped(first))
    await settle()
    await clock.advance(by: .seconds(1))
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.map(\.delivery) == [.steer, .queue], "The next attempt posts it as it stands")
    await store.skipInFlightEffects()
  }

  @Test
  func aSendDeletedWhileBeingPostedStaysDeletedAcrossASwitchAndIsTakenBackOnAdmission() async {
    let root = session
    let child = OpenCodeSession(id: "ses_child", title: "Inspect", projectID: "p", directory: "/project", updatedAt: .distantPast, parentID: root.id)
    var state = running(draft: "Use the staging bucket")
    state.familySessions = [root, child]
    let posts = Posts([])
    let cancels = LockIsolated<[String]>([])
    let slow = Gate()
    let first = first
    let store = store(state, posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }, dependencies: {
      $0.openCodeClient.cancelPendingInput = { _, sessionID, id in
        #expect(NetworkRetry.manualOperation == nil, "Post-admission user intents have their own retry identity")
        cancels.withValue { $0.append("\(sessionID)/\(id)") }
      }
    })

    await store.send(.sendTapped)
    await settle()
    await store.send(.pendingInputCancelTapped(first))
    #expect(store.state.queuedInputs.isEmpty)
    await store.send(.familyPicked(child.id))
    await store.send(.familyPicked(root.id))
    #expect(!store.state.queuedInputs.contains { $0.id == first }, "Coming back doesn't bring it back")
    #expect(store.state.promptStates[first] == nil)

    slow.open()
    #expect(await eventually { cancels.value == ["\(root.id)/\(first)"] }, "The server is told to drop it once it's admitted")
    #expect(!store.state.queuedInputs.contains { $0.id == first })
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func aFamilySwitchRoundTripKeepsSendsStillOnTheirWay() async {
    let root = session
    let child = OpenCodeSession(id: "ses_child", title: "Inspect", projectID: "p", directory: "/project", updatedAt: .distantPast, parentID: root.id)
    var state = running(draft: "Use the staging bucket")
    state.familySessions = [root, child]
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let store = store(state, posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    })

    await store.send(.sendTapped)
    // Home's snapshot of the session, taken as the reader leaves it, never
    // holds a send still on its way.
    let snapshot = SessionFeature.SwitchSnapshot(store.state)
    #expect(snapshot?.queued.isEmpty == true)
    await store.send(.familyPicked(child.id))
    await store.send(.familyPicked(root.id))
    #expect(store.state.queuedInputs.map(\.id) == [first])
    #expect(store.state.promptStates[first]?.admission == .sent)
    // Home restores its snapshot after the session's own switch: the outbox's send stays.
    var restored = store.state
    snapshot?.restoreSessionData(into: &restored)
    #expect(restored.queuedInputs.map(\.id) == [first])
    #expect(restored.pendingPromptPositions[first] != nil)

    slow.open()
    await waitForAdmission(of: [first], in: store)
    await store.skipInFlightEffects()
  }

  @Test
  func aSendAdmittedWhileAwayIsThereOnTheFirstFrameBack() async {
    let root = session
    let child = OpenCodeSession(id: "ses_child", title: "Inspect", projectID: "p", directory: "/project", updatedAt: .distantPast, parentID: root.id)
    var state = running(draft: "Use the staging bucket")
    state.familySessions = [root, child]
    let outbox = PromptOutbox()
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let store = store(state, posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }, dependencies: { $0.promptOutbox = outbox })

    await store.send(.sendTapped)
    await store.send(.familyPicked(child.id))
    slow.open()
    #expect(await eventually { outbox.contents(serverKey: server.persistenceID, sessionID: root.id).admitted.map(\.messageID) == [first] })
    await store.send(.familyPicked(root.id))
    #expect(store.state.queuedInputs.map(\.id) == [first], "Shown until the transcript has it")
    #expect(store.state.promptStates[first]?.admission == .admitted)
    await store.skipInFlightEffects()
  }

  // MARK: A failed send in an idle session

  @Test
  func anIdleSessionHeldByAFailedSendIsntWorkingAndRetryKeepsTheOrder() async {
    let posts = Posts([])
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "Use the staging bucket"
    let first = first
    let store = store(state, posts: posts) { id, attempt throws(OpenCodeClientError) in
      if id == first, attempt == 1 { throw OpenCodeClientError(message: "The server returned HTTP 400.", statusCode: 400) }
    }

    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    #expect(!store.state.isRunning)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    #expect(!store.state.isRunning, "Nothing goes until Retry or Delete, so nothing is working")
    #expect(store.state.items.map(\.id) == [first, second])
    #expect(store.state.deliveryNotes == [second: .waiting])
    await settle()
    #expect(posts.value.map(\.id) == [first])

    await store.send(.failedSendRetryTapped(first))
    #expect(store.state.items.map(\.id) == [first, second], "The retried bubble keeps its place")
    #expect(store.state.isRunning)
    await waitForAdmission(of: [first, second], in: store)
    #expect(posts.value.map(\.id) == [first, first, second])
    #expect(store.state.items.map(\.id) == [first, second])
    await store.skipInFlightEffects()
  }

  // MARK: Stop

  @Test
  func stopHoldsTheSendsNotYetPostedAndLetsThePostingOneFinish() async {
    let posts = Posts([])
    let identities = LockIsolated<[NetworkRetry.Correlation]>([])
    let interrupts = LockIsolated(0)
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { id, attempt throws(OpenCodeClientError) in
      if let identity = NetworkRetry.manualOperation?.current { identities.withValue { $0.append(identity) } }
      if id == first, attempt == 1 { await slow.wait() }
    }, dependencies: {
      $0.openCodeClient.interrupt = { _, _ in interrupts.withValue { $0 += 1 }; return true }
    })

    await store.send(.sendTapped)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    await type("And the widget", into: store)
    await store.send(.sendTapped)
    await settle()
    await store.send(.interruptTapped)
    #expect(store.state.failedSends.ids == [second, third], "Held, with Retry and Delete")
    #expect(store.state.failedSends.map(\.reason) == [SessionFeature.stoppedReason, SessionFeature.stoppedReason])
    #expect(store.state.queuedInputs.map(\.id) == [first], "The one being posted finishes its attempt")
    await store.receive(\.interruptAcknowledged)

    slow.open()
    await waitForAdmission(of: [first], in: store)
    await settle()
    #expect(interrupts.value == 1, "Stop never interrupts again on its own")
    #expect(posts.value.map(\.id) == [first], "Nothing else is posted after Stop")

    await store.send(.failedSendRetryTapped(second))
    await waitForAdmission(of: [second], in: store)
    await settle()
    #expect(posts.value.map(\.id) == [first, second], "Only what's retried goes")
    #expect(identities.value.map(\.attempt) == [1, 1], "A stopped unposted send's first request is not a retry")
    await store.skipInFlightEffects()
  }

  @Test
  func stopWithNothingRunningOnTheServerClearsAtOnce() async {
    let posts = Posts([])
    let slow = Gate()
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts, post: { _, _ throws(OpenCodeClientError) in await slow.wait() }, dependencies: {
      $0.openCodeClient.interrupt = { _, _ in false }
    })

    await store.send(.sendTapped)
    #expect(store.state.isRunning, "Waiting for its send, the session looks busy")
    await store.send(.interruptTapped) { $0.isInterrupting = true }
    await store.receive(.interruptAcknowledged(sessionID: session.id, generation: 2, interrupted: false)) { $0.isInterrupting = false }
    slow.open()
    await store.skipInFlightEffects()
  }

  @Test
  func stopOnADraftCallsOffItsCreationAndReturnsTheWords() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let created = OpenCodeSession(id: "ses_new", title: "New session", projectID: "p", directory: "/project", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.draft = "Find the flaky test"
    let posts = Posts([])
    let slowCreate = Gate()
    let store = store(state, posts: posts, dependencies: {
      $0.openCodeClient.createSession = { _, _, _ in
        await slowCreate.wait()
        return created
      }
    })

    await store.send(.sendTapped)
    await type("And fix it", into: store)
    await store.send(.sendTapped)
    #expect(store.state.isRunning)
    await store.send(.interruptTapped)
    #expect(store.state.draft == "Find the flaky test\n\nAnd fix it", "Their words come back, in order")
    #expect(store.state.items.isEmpty)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(!store.state.isRunning)
    slowCreate.open()
    await settle()
    #expect(posts.value.isEmpty, "Nothing is posted")
    #expect(store.state.session == nil)
    await store.finish()
  }

  // MARK: Creating the session

  @Test
  func aRetriedSessionCreationUsesTheSameID() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.draft = "Find the flaky test"
    let posts = Posts([])
    let ids = LockIsolated<[String?]>([])
    let store = store(state, posts: posts, dependencies: {
      $0.openCodeClient.createSession = { _, directory, id throws(OpenCodeClientError) in
        let count = ids.withValue { $0.append(id); return $0.count }
        if count == 1 { throw OpenCodeClientError.unreachable(.interrupted) }
        return OpenCodeSession(id: id ?? "ses_server", title: "New session", projectID: "p", directory: directory, updatedAt: .distantPast)
      }
      $0.openCodeClient.getSession = { _, id in
        OpenCodeSession(id: id, title: "New session", projectID: "p", directory: "/project", updatedAt: .distantPast)
      }
    })

    await store.send(.sendTapped)
    await store.receive(\.sessionCreated)
    #expect(ids.value.count == 2)
    #expect(ids.value[0] == ids.value[1], "A retry after a lost response can't make a second session")
    #expect(ids.value[0]?.hasPrefix("ses_") == true)
    #expect(store.state.session?.id == ids.value[0])
    await store.skipInFlightEffects()
  }

  // MARK: Retry-After

  @Test
  func retryAfterIsReadAsSecondsOrADate() {
    #expect(OpenCodeClientError.retryAfter("7") == 7)
    #expect(OpenCodeClientError.retryAfter(nil) == nil)
    let now = Date(timeIntervalSince1970: 1_000_000)
    #expect(OpenCodeClientError.retryAfter("Mon, 12 Jan 1970 13:47:00 GMT", now: now) == 20)
  }

  @Test
  func aTooManyRequestsWaitsAsLongAsTheServerAsks() async {
    let posts = Posts([])
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw OpenCodeClientError(message: "The server returned HTTP 429.", statusCode: 429, retryAfter: 30) }
    }, dependencies: { $0.continuousClock = clock })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await settle()
    await clock.advance(by: .seconds(5))
    await settle()
    #expect(posts.value.count == 1, "Not before the 30 s it asked for")
    await clock.advance(by: .seconds(25))
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.count == 2)
    await store.skipInFlightEffects()
  }

  // MARK: Stop, simplified

  @Test
  func aSendStoppedMidPostThatFailsIsAFailedSendAndTheLaneGoesOn() async {
    let posts = Posts([])
    let slow = Gate()
    let first = first
    let transient = transient
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { id, attempt throws(OpenCodeClientError) in
      guard id == first, attempt == 1 else { return }
      await slow.wait()
      throw transient
    }, dependencies: {
      $0.openCodeClient.interrupt = { _, _ in true }
    })

    await store.send(.sendTapped)
    await settle()
    await store.send(.interruptTapped)
    await store.receive(\.interruptAcknowledged)
    slow.open()
    await store.receive(\.promptFailed)
    #expect(store.state.failedSends.ids == [first], "Not silently held: a failed send with Retry")
    await settle()
    #expect(posts.value.map(\.id) == [first], "Not tried again after Stop")

    await store.send(.failedSendRetryTapped(first))
    await waitForAdmission(of: [first], in: store)
    await type("Then check the share extension", into: store)
    await store.send(.sendTapped)
    await waitForAdmission(of: [second], in: store)
    #expect(posts.value.map(\.id) == [first, first, second], "The lane goes on")
    await store.skipInFlightEffects()
  }

  @Test
  func aSendStoppedWhileWaitingToRetryCanBeRetriedAtOnce() async {
    let posts = Posts([])
    let clock = TestClock()
    let transient = transient
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw transient }
    }, dependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.interrupt = { _, _ in true }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await store.send(.interruptTapped)
    #expect(store.state.failedSends.ids == [first], "Held at once")
    #expect(store.state.failedSends[id: first]?.reason == SessionFeature.stoppedReason)
    await store.send(.failedSendRetryTapped(first))
    await waitForAdmission(of: [first], in: store)
    await settle()
    #expect(posts.value.map(\.id) == [first, first])
    #expect(store.state.failedSends.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test
  func aSendAdmittedLateAfterStopIsntInterruptedAgain() async {
    let posts = Posts([])
    let interrupts = LockIsolated(0)
    let slow = Gate()
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, _ throws(OpenCodeClientError) in
      await slow.wait()
    }, dependencies: {
      $0.openCodeClient.interrupt = { _, _ in interrupts.withValue { $0 += 1 }; return true }
    })

    await store.send(.sendTapped)
    await settle()
    await store.send(.interruptTapped)
    await store.receive(\.interruptAcknowledged)
    slow.open()
    await waitForAdmission(of: [first], in: store)
    await settle()
    #expect(interrupts.value == 1, "The run it starts is the reader's to stop")
    #expect(store.state.failedSends.isEmpty, "Delivered")
    await store.skipInFlightEffects()
  }

  @Test
  func stopOnADraftWhoseSessionExistsIsThatSessionsStop() async {
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    let created = OpenCodeSession(id: "ses_new", title: "New session", projectID: "p", directory: "/project", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, draftProject: project, projects: [project])
    state.draft = "Find the flaky test"
    let posts = Posts([])
    let creations = LockIsolated(0)
    let interrupted = LockIsolated<[String]>([])
    let slow = Gate()
    let first = first
    let store = store(state, posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }, dependencies: {
      $0.openCodeClient.createSession = { _, _, _ in
        creations.withValue { $0 += 1 }
        return created
      }
      $0.openCodeClient.getSession = { _, _ in created }
      $0.openCodeClient.interrupt = { _, id in interrupted.withValue { $0.append(id) }; return true }
    })

    await store.send(.sendTapped)
    await type("And fix it", into: store)
    await store.send(.sendTapped)
    #expect(await eventually { creations.value == 1 && posts.value.count == 1 }, "Created, and the first send is being posted")
    await store.send(.interruptTapped)
    await store.receive(\.sessionCreated)
    await store.receive(.interruptTapped)
    #expect(store.state.session == created, "The screen moves to the session")
    #expect(store.state.draft.isEmpty, "Nothing goes back into a draft whose session exists")
    #expect(store.state.failedSends.ids == [second], "Its unsent send is held, as any session's Stop does")
    #expect(await eventually { interrupted.value == [created.id] })

    slow.open()
    await waitForAdmission(of: [first], in: store)
    #expect(creations.value == 1)
    #expect(posts.value.map(\.id) == [first])
    await store.skipInFlightEffects()
  }

  // MARK: Deferred changes the server refuses

  @Test
  func aRefusedMoveToQueueWhileAwayComesBackAsPosted() async {
    let root = session
    let child = OpenCodeSession(id: "ses_child", title: "Inspect", projectID: "p", directory: "/project", updatedAt: .distantPast, parentID: root.id)
    var state = running(draft: "Use the staging bucket")
    state.familySessions = [root, child]
    let outbox = PromptOutbox()
    let posts = Posts([])
    let patches = LockIsolated(0)
    let slow = Gate()
    let first = first
    let store = store(state, posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
    }, dependencies: {
      $0.promptOutbox = outbox
      $0.openCodeClient.setPendingInputDelivery = { _, _, _, _ throws(OpenCodeClientError) in
        patches.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "The server returned HTTP 409.", statusCode: 409)
      }
    })

    await store.send(.sendTapped)
    await settle()
    await store.send(.pendingInputMoveToQueueTapped(first))
    await store.send(.familyPicked(child.id))
    slow.open()
    #expect(await eventually { outbox.contents(serverKey: server.persistenceID, sessionID: root.id).admitted.count == 1 })
    #expect(patches.value == 1)
    #expect(outbox.contents(serverKey: server.persistenceID, sessionID: root.id).admitted.map(\.delivery) == [.steer])
    await store.send(.familyPicked(root.id))
    #expect(store.state.queuedInputs.map(\.id) == [first])
    #expect(store.state.queuedInputs.map(\.delivery) == [.steer], "As the server has it")
    await store.skipInFlightEffects()
  }

  @Test
  func aRefusedDeleteKeepsTheMessageAndReadsTheInboxAgain() async {
    let posts = Posts([])
    let reads = LockIsolated(0)
    let admitted = LockIsolated(false)
    let slow = Gate()
    let first = first
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { id, _ throws(OpenCodeClientError) in
      if id == first { await slow.wait() }
      admitted.setValue(true)
    }, dependencies: {
      $0.openCodeClient.cancelPendingInput = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "The server returned HTTP 409.", statusCode: 409)
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        reads.withValue { $0 += 1 }
        return admitted.value ? [OpenCodePendingInput(id: first, text: "Use the staging bucket", delivery: .steer)] : []
      }
    })

    await store.send(.sendTapped)
    await settle()
    await store.send(.pendingInputCancelTapped(first))
    #expect(store.state.queuedInputs.isEmpty)
    let before = reads.value
    slow.open()
    await store.receive(\.pendingInputUpdateFailed)
    await store.receive(\.pendingInputsResponse, timeout: .seconds(2))
    #expect(reads.value > before, "The inbox is read again")
    #expect(store.state.queuedInputs.map(\.id) == [first], "The server still has it, so it's back on screen")
    await store.skipInFlightEffects()
  }

  // MARK: The retry budget

  private let offline = OpenCodeClientError.unreachable(.notSent)

  @Test
  func offlinePastTheBudgetIsAFailedSendWithNoAttemptAfterIt() async {
    let posts = Posts([])
    let probes = LockIsolated(0)
    let clock = TestClock()
    let offline = offline
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "Ship it from the train"
    let store = store(state, posts: posts, post: { _, _ throws(OpenCodeClientError) in throw offline }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.isOffline = { true }
      $0.networkPath.available = { while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) } }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        probes.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await settle()
    let probesBefore = probes.value
    await clock.advance(by: .seconds(299))
    await settle()
    #expect(posts.value.count == 1, "Offline, it waits for the network rather than spending attempts")
    #expect(probes.value == 0, "A request that never left isn't looked for")
    await clock.advance(by: .seconds(2))
    await store.receive(\.promptFailed, timeout: .seconds(2))
    await clock.advance(by: .seconds(120))
    await settle()
    #expect(posts.value.count == 1, "No attempt once the budget ran out")
    #expect(probes.value == probesBefore, "Nor another look for it")
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func theServerAnsweringEndsAConnectionBackoffAtOnce() async {
    let posts = Posts([])
    let clock = TestClock()
    let (answers, answer) = AsyncStream<Void>.makeStream()
    let lost = OpenCodeClientError.unreachable(.interrupted)
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      if attempt == 1 { throw lost }
    }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.serverAnswered = { _ in for await _ in answers { return } }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await settle()
    #expect(posts.value.count == 1)
    // Another request got through: the route is back. No clock advance.
    answer.yield()
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.count == 2)
    await store.skipInFlightEffects(strict: false)
  }

  @Test
  func deletingASendWaitingForTheNetworkWithdrawsIt() async {
    let posts = Posts([])
    let clock = TestClock()
    let offline = offline
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, _ throws(OpenCodeClientError) in throw offline }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.isOffline = { true }
      $0.networkPath.available = { while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) } }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await store.send(.pendingInputCancelTapped(first))
    await clock.advance(by: .seconds(60))
    await settle()
    #expect(posts.value.count == 1)
    #expect(store.state.promptStates[first] == nil)
    #expect(store.state.queuedInputs.isEmpty)
    await store.finish()
  }

  @Test
  func stoppingASendWaitingForTheNetworkHoldsItAsStopped() async {
    let posts = Posts([])
    let clock = TestClock()
    let offline = offline
    let store = store(running(draft: "Use the staging bucket"), posts: posts, post: { _, _ throws(OpenCodeClientError) in throw offline }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.isOffline = { true }
      $0.networkPath.available = { while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) } }
      $0.openCodeClient.interrupt = { _, _ in true }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await store.send(.interruptTapped)
    await clock.advance(by: .seconds(60))
    await settle()
    #expect(posts.value.count == 1)
    #expect(store.state.failedSends[id: first]?.reason == SessionFeature.stoppedReason)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Riding out an outage (OC-231)

  /// A server down for two minutes (a Mac waking, a restart, a tunnel
  /// finding its way back) no longer turns the send into a failed send: it
  /// keeps trying past the old five attempts and goes once the server answers.
  @Test
  func aSendOutlastsAnOutageLongerThanTheOldBudget() async {
    let posts = Posts([])
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "Ship it after the outage"
    let store = store(state, posts: posts) { _, attempt throws(OpenCodeClientError) in
      // About two minutes of 503s and dropped connections.
      guard attempt > 12 else {
        throw attempt.isMultiple(of: 2) ? OpenCodeClientError.unreachable(.interrupted) : OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
      }
    }

    await store.send(.sendTapped)
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.count == 13)
    #expect(store.state.failedSends.isEmpty, "Never shown as Couldn’t send")
    await store.skipInFlightEffects()
  }

  /// Validation, auth, and other answers sending again can't change still
  /// fail at once.
  @Test(arguments: [400, 401, 404, 409, 422, 500])
  func aFailureThatCantPassStillFailsAtOnce(status: Int) async {
    let posts = Posts([])
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts) { _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP \(status).", statusCode: status)
    }

    await store.send(.sendTapped)
    await store.receive(\.promptFailed, timeout: .seconds(2))
    #expect(posts.value.count == 1)
    #expect(store.state.failedSends.ids == [first])
    await store.skipInFlightEffects(strict: false)
  }

  /// After the window it's offered for Retry, having tried far more than five times.
  @Test
  func aSendStillFailingAfterItsWindowIsOfferedForRetry() async {
    let posts = Posts([])
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts) { _, _ throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "The server returned HTTP 503.", statusCode: 503)
    }

    await store.send(.sendTapped)
    await store.receive(\.promptFailed, timeout: .seconds(5))
    #expect(posts.value.count > 20)
    #expect(store.state.failedSends.ids == [first])
    await store.skipInFlightEffects(strict: false)
  }

  /// The server answering while an attempt was still out (the event stream
  /// reconnecting during a POST that then times out) means the route is
  /// back: it goes again at once rather than waiting out its backoff.
  @Test
  func theServerAnsweringDuringAnAttemptRetriesAtOnce() async {
    let posts = Posts([])
    let clock = TestClock()
    let (answers, answer) = AsyncStream<Void>.makeStream()
    let attemptOut = Gate()
    let timeout = Gate()
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      guard attempt == 1 else { return }
      await attemptOut.open()
      await timeout.wait()
      throw OpenCodeClientError.unreachable(.timedOut)
    }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.serverAnswered = { _ in for await _ in answers { return } }
    })

    await store.send(.sendTapped)
    await attemptOut.wait()
    answer.yield()
    await settle()
    timeout.open()
    // No clock advance: the backoff never runs.
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.count == 2)
    await store.skipInFlightEffects(strict: false)
  }

  /// Time in the background doesn't spend the window: a send waiting for
  /// the network when the app was suspended gets a fresh window when it
  /// runs out, rather than failing the moment the app comes back.
  @Test
  func timeInTheBackgroundDoesNotSpendTheWindow() async {
    let posts = Posts([])
    let clock = TestClock()
    let (phases, phase) = AsyncStream<AppPhase>.makeStream()
    let offline = offline
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "Ship it from the train"
    let store = store(state, posts: posts, post: { _, _ throws(OpenCodeClientError) in throw offline }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.isOffline = { true }
      $0.networkPath.available = { while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) } }
      $0.networkPath.appPhases = { phases }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, in: store)
    await settle()
    await clock.advance(by: .seconds(60))
    phase.yield(.background)
    await settle()
    // Suspended past the window; it runs out as the app comes back.
    await clock.advance(by: .seconds(250))
    await settle()
    #expect(store.state.failedSends.isEmpty, "It waits again with a fresh window")
    // Back in the foreground after another long suspension (no second
    // background entry: the window restarted while still in the background).
    await clock.advance(by: .seconds(200))
    phase.yield(.active)
    await settle()
    await clock.advance(by: .seconds(110))
    await settle()
    #expect(store.state.failedSends.isEmpty, "Coming back starts the window over too")
    // Five more minutes offline in the foreground do end it.
    await clock.advance(by: .seconds(301))
    await store.receive(\.promptFailed, timeout: .seconds(2))
    #expect(posts.value.count == 1)
    await store.skipInFlightEffects(strict: false)
  }

  /// A server that answers while every attempt is out (reads get through,
  /// this request doesn't) gets one immediate retry, then the backoff.
  @Test
  func aReconnectDuringEveryAttemptStillBacksOff() async {
    let posts = Posts([])
    let clock = TestClock()
    let (answers, answer) = AsyncStream<Void>.makeStream()
    var state = SessionFeature.State(server: server, session: session)
    state.draft = "hello"
    let store = store(state, posts: posts, post: { _, attempt throws(OpenCodeClientError) in
      guard attempt <= 2 else { return }
      answer.yield()
      try? await Task.sleep(for: .milliseconds(100))
      throw OpenCodeClientError.unreachable(.interrupted)
    }, dependencies: {
      $0.continuousClock = clock
      $0.networkPath.serverAnswered = { _ in for await _ in answers { return } }
    })

    await store.send(.sendTapped)
    await waitForRetry(posts, attempts: 2, in: store)
    try? await Task.sleep(for: .milliseconds(200))
    await settle()
    #expect(posts.value.count == 2, "The first reconnect retried at once; the second waits")
    await clock.advance(by: .seconds(2))
    await waitForAdmission(of: [first], in: store)
    #expect(posts.value.count == 3)
    await store.skipInFlightEffects(strict: false)
  }

}
