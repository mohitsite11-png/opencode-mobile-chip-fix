import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A message sent into a session from outside its composer (the voice agent,
/// another client) must show before, or with, the Working line it starts:
/// the run's start arrives over the event stream at once, while the page read
/// that has the message can take seconds on a session heavy with images.
@MainActor
struct WorkingOrderTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/notes", updatedAt: .now)
  private let earlier: [OpenCodeTranscriptItem] = [
    .userText(id: "msg_1", text: "Add a lockbox to the desk"),
    .assistantMarkdown(id: "msg_2-text-0", blocks: []),
  ]
  private let voiceText = "Voice delegation. Instruction is the user's own spoken words since the previous delegation.\n{\n  \"instruction\" : \"improve the desk lockbox\"\n}"

  private var voiceInput: OpenCodePendingInput {
    OpenCodePendingInput(id: "msg_VOICE", text: voiceText, delivery: .steer)
  }

  private func promptIndex(_ id: String, in items: [OpenCodeTranscriptItem]) -> [Int] {
    items.indices.filter { TranscriptEntry.promptID(for: items[$0]) == id }
  }

  /// The real server's order for a steer into an idle session: enqueued,
  /// execution started, delivered, all within a millisecond, while the inbox
  /// read comes back empty and the page read is still on its way.
  @Test func anOutsideSendShowsAboveWorkingBeforeThePageRead() async {
    let page = AsyncStream<[OpenCodeTranscriptItem]>.makeStream()
    let pageReads = LockIsolated(0)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.getSession = { [session] _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        pageReads.withValue { $0 += 1 }
        for await items in page.stream { return items }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Idle, the server delivers it at once: it joins the transcript from its
    // admission, never waiting below Working as steering.
    await store.send(.inputEnqueued(voiceInput))
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count], "The message shows from its own event")
    #expect(store.state.queuedInputs.isEmpty)
    await store.send(.externalRunStateChanged(isRunning: true))
    #expect(store.state.isRunning)
    await store.send(.inputQueueChanged(deliveredID: "msg_VOICE"))

    // Delivered: it's in the transcript, which Working closes, while the
    // page read is still out.
    #expect(store.state.refresh != nil)
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
    #expect(store.state.queuedInputs.isEmpty)
    let message = TranscriptEntry.build(from: store.state.items, isRunning: true)
      .compactMap(TranscriptUserMessage.init(entry:)).last
    #expect(message?.id == "msg_VOICE")
    #expect(message?.voiceDelegation != nil, "Still a Voice message")

    // The page read lands with the server's copy: one row, in its place.
    page.continuation.yield(earlier + [
      .userText(id: "msg_VOICE", text: voiceText),
      .assistantMarkdown(id: "msg_3-text-0", blocks: []),
    ])
    await store.receive(\.refreshResponse)
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
    #expect(store.state.echoedPromptIDs.isEmpty)
    #expect(store.state.queuedInputs.isEmpty)
    page.continuation.finish()
    await store.finish()
    #expect(pageReads.value >= 1)
  }

  /// A page read that started before the delivery doesn't have the message;
  /// it mustn't take the delivered row away again.
  @Test func anEarlierPageReadKeepsTheDeliveredMessage() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier, isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      $0.openCodeClient.getSession = { [session] _, _ in session }
      $0.openCodeClient.transcript = { [earlier] _, _, _ in earlier }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.inputEnqueued(voiceInput))
    await store.send(.inputQueueChanged(deliveredID: "msg_VOICE"))
    await store.receive(\.refreshResponse)
    await store.skipReceivedActions(strict: false)
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
    #expect(store.state.queuedInputs.isEmpty, "Never also a pending row")
    await store.finish()
  }

  /// Mid-run, a steering message waits in the inbox (below Working) until the
  /// agent's next step takes it.
  @Test func aSteerIntoABusySessionWaitsAsSteeringUntilDelivered() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier, isRunning: true)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.pendingInputs = { [voiceInput] _, _ in [voiceInput] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.inputEnqueued(voiceInput))
    await store.receive(\.pendingInputsResponse)
    #expect(store.state.queuedInputRows.map(\.id) == ["msg_VOICE"])
    #expect(store.state.queuedInputRows.first?.waitsInQueuedPill == false, "A dim steering bubble in the transcript")
    #expect(promptIndex("msg_VOICE", in: store.state.items).isEmpty)
    // A second event for the same message (or a delivery change) adds no row.
    await store.send(.inputEnqueued(voiceInput))
    #expect(store.state.queuedInputs.count == 1)
    await store.finish()
  }

  /// Withdrawn before the idle run took it, it goes again.
  @Test func anIdleAdmissionCancelledBeforeDeliveryLeaves() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.inputEnqueued(voiceInput))
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
    await store.send(.inputCancelled("msg_VOICE"))
    #expect(store.state.items == earlier)
    await store.finish()
  }

  /// This screen's own sends keep their own rows; an event never adds another.
  @Test func anEventForThisScreensOwnSendAddsNothing() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: earlier + [.userText(id: "msg_MINE", text: "Typed")])
    state.optimisticPromptIDs = ["msg_MINE"]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.inputEnqueued(OpenCodePendingInput(id: "msg_MINE", text: "Typed")))
    #expect(store.state.queuedInputs.isEmpty)
    #expect(promptIndex("msg_MINE", in: store.state.items).count == 1)
    await store.finish()
  }

  /// Off screen: the voice agent sent into a busy session; opening it shows
  /// the message as steering at once, before any read.
  @Test func aVoiceSendWaitingOffScreenShowsOnEntry() async {
    let outbox = PromptOutbox()
    outbox.recordAdmitted(
      SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: voiceText, attachments: [], requestEpoch: 0),
      sessionID: session.id,
      serverKey: server.persistenceID
    )
    let store = TestStore(initialState: SessionFeature.State(
      server: server, session: session, cachedItems: earlier, initialTranscriptRequestIsExternal: true, isRunning: true
    )) { SessionFeature() } withDependencies: {
      $0.promptOutbox = outbox
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    #expect(store.state.queuedInputRows.map(\.id) == ["msg_VOICE"])
    #expect(store.state.queuedInputRows.first?.waitsInQueuedPill == false)
    #expect(TranscriptUserMessage(queued: store.state.queuedInputRows[0])?.voiceDelegation != nil)
    #expect(!store.state.hasPendingLocalPrompt, "A voice row restored on entry must not own the composer run")
    #expect(!store.state.hasMovingLocalPrompt)
    #expect(!store.state.hasSteerOnItsWay)
    await store.finish()
  }

  /// Off screen: it was delivered (the server said so) before the session was
  /// opened, and the cached transcript predates it: it shows as sent, ending
  /// the transcript Working closes.
  @Test func aVoiceSendDeliveredOffScreenShowsAsSentOnEntry() async {
    let outbox = PromptOutbox()
    // The delivery can be heard before the send's own response.
    outbox.markDelivered("msg_VOICE")
    outbox.recordAdmitted(
      SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: voiceText, attachments: [], requestEpoch: 0),
      sessionID: session.id,
      serverKey: server.persistenceID
    )
    let store = TestStore(initialState: SessionFeature.State(
      server: server, session: session, cachedItems: earlier, initialTranscriptRequestIsExternal: true, isRunning: true
    )) { SessionFeature() } withDependencies: {
      $0.promptOutbox = outbox
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
    await store.finish()
  }

  @Test func mountedVoiceAdmissionIgnoresOtherSessions() async {
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier)) {
      SessionFeature()
    }
    await store.send(.voicePromptAdmitted(sessionID: "ses_elsewhere"))
    await store.finish()
  }

  /// Delivery can beat the send callback. Restoring that admission twice
  /// must keep one delivered row even while REST still has the old page.
  @Test func mountedVoiceAdmissionPreservesEarlyDeliveryAndDeduplicates() async {
    let outbox = PromptOutbox()
    outbox.markDelivered("msg_VOICE")
    outbox.recordAdmitted(
      SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: voiceText, attachments: [], requestEpoch: 0),
      sessionID: session.id, serverKey: server.persistenceID
    )
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier)) {
      SessionFeature()
    } withDependencies: {
      $0.promptOutbox = outbox
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.transcript = { [earlier] _, _, _ in earlier }
      $0.openCodeClient.getSession = { [session] _, _ in session }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voicePromptAdmitted(sessionID: session.id))
    await store.send(.voicePromptAdmitted(sessionID: session.id))
    await store.finish()
    #expect(store.state.queuedInputs.isEmpty)
    #expect(promptIndex("msg_VOICE", in: store.state.items) == [earlier.count])
  }

  @Test func deliveryMarksARecordedSendAsSent() {
    let outbox = PromptOutbox()
    let pending = SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: "x", attachments: [], requestEpoch: 0)
    outbox.recordAdmitted(pending, sessionID: "ses_a", serverKey: "s")
    #expect(outbox.contents(serverKey: "s", sessionID: "ses_a").admitted.map(\.wasRunning) == [true])
    outbox.markDelivered("msg_VOICE")
    #expect(outbox.contents(serverKey: "s", sessionID: "ses_a").admitted.map(\.wasRunning) == [false])
    #expect(outbox.contents(serverKey: "s", sessionID: "ses_b").admitted.isEmpty)
  }

  /// Home hears every session's deliveries, so a send it recorded reads as
  /// sent wherever the screen is.
  @Test func homeMarksDeliveriesForEverySession() async {
    let outbox = PromptOutbox()
    outbox.recordAdmitted(
      SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: "x", attachments: [], requestEpoch: 0),
      sessionID: "ses_elsewhere", serverKey: server.persistenceID
    )
    let store = TestStore(initialState: HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) { HomeFeature() } withDependencies: {
      $0.promptOutbox = outbox
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.inputQueueChanged(sessionID: "ses_elsewhere", inputID: "msg_VOICE")))
    #expect(outbox.contents(serverKey: server.persistenceID, sessionID: "ses_elsewhere").admitted.map(\.wasRunning) == [false])
  }

  /// A message that is only a Pasted Text card still shows from its
  /// admission, card included.
  @Test func anOutsideSendOfOnlyAPastedCardShowsItsCard() async {
    let card = OpenCodeTranscriptFile(id: "msg_PASTE-inline-0", name: "Pasted text", mime: "text/plain", text: "a long paste")
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: earlier)) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.inputEnqueued(OpenCodePendingInput(id: "msg_PASTE", text: "", inlineFiles: [card])))
    #expect(store.state.items.last == .userFiles(id: "msg_PASTE-files", files: [card]))
    await store.finish()
  }

  /// Delivered into a session whose history is still loading, the echo is
  /// the newest row once the page lands, never above the history.
  @Test func anEchoIntoALoadingSessionStaysAfterTheHistory() {
    let merged = SessionFeature.mergeTranscript(
      fetched: earlier,
      into: [.userText(id: "msg_VOICE", text: "x")],
      echoedPromptIDs: ["msg_VOICE"]
    )
    #expect(merged.map(\.id) == earlier.map(\.id) + ["msg_VOICE"])
  }

  /// Withdrawn from the inbox before delivery, a recorded send doesn't come
  /// back as a pending row on entry.
  @Test func aCancelledRecordedSendIsForgotten() async {
    let outbox = PromptOutbox()
    outbox.recordAdmitted(
      SessionFeature.PendingPrompt(messageID: "msg_VOICE", text: "x", attachments: [], requestEpoch: 0),
      sessionID: "ses_elsewhere", serverKey: server.persistenceID
    )
    let store = TestStore(initialState: HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))) { HomeFeature() } withDependencies: {
      $0.promptOutbox = outbox
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.inputCancelled(sessionID: "ses_elsewhere", inputID: "msg_VOICE")))
    #expect(outbox.contents(serverKey: server.persistenceID, sessionID: "ses_elsewhere").admitted.isEmpty)
  }
}
