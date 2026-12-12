import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct SessionRefreshReviewTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_review", title: "Review", projectID: "p", directory: "/project", updatedAt: .distantPast)
  private let user = OpenCodeTranscriptItem.userText(id: "msg_user", text: "Check")
  private let text = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Unpersisted"))
  private let streamingText = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Unpersisted"), inProgress: true)

  @Test(arguments: [false, true])
  func idleSnapshotDoesNotResurrectRacedParts(targeted: Bool) async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.projectedMessageIDs = ["msg_reply"]
    state.liveText = ["msg_reply-text-0": "Unpersisted"]
    state.refresh = .init(id: 1, reason: .settlement(messageID: "msg_reply"), racedEvents: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Unpersisted"),
      .toolInputStarted(messageID: "msg_reply", toolID: "call", name: "shell"),
    ])
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(
      observed: session, items: targeted ? [] : [user], scope: targeted ? .message("msg_reply") : .page
    ))))
    #expect(store.state.items == [user])
    #expect(store.state.liveText.isEmpty)
    #expect(store.state.projectedMessageIDs.isEmpty)
  }

  @Test(arguments: [false, true])
  func terminalExecutionQueuesAFullReadBehindAPartSettlement(targeted: Bool) async {
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: OpenCodeToolCall(
      callID: "call", messageID: "msg_reply", name: "tool", status: .completed,
      input: .object([:]), output: ["Done"], error: nil, metadata: [:]
    ))
    let ghost = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-1", blocks: [])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.refresh = .init(id: 1, reason: .settlement(messageID: "msg_reply"))
    state.nextRefreshID = 1
    let finalRead = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        for await _ in finalRead.stream { break }
        return [user, text, tool]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.contentBatch(sessionID: session.id, events: [
      .textEnded(messageID: "msg_reply", ordinal: 0, text: "Unpersisted"),
      .toolSucceeded(messageID: "msg_reply", toolID: "call", output: ["Done"], metadata: [:]),
    ]))
    await store.receive(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.refresh?.followup == .runState)
    await store.receive(.refreshRequested(.runState))
    await store.send(.refreshRequested(.invalidation))
    #expect(store.state.refresh?.followup == .runState)
    #expect(store.state.projectedMessageIDs == ["msg_reply"])
    let stale = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: [])
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(
      observed: session, items: targeted ? [stale, ghost] : [user, stale, ghost],
      scope: targeted ? .message("msg_reply") : .page
    ))))
    #expect(store.state.items.contains(text), "R1 must replay the raced final text")
    #expect(store.state.items.contains(tool), "R1 must retain the completed tool absent from its snapshot")
    await store.receive(.refreshRequested(.runState))
    finalRead.continuation.yield(); finalRead.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(store.state.items == [user, text, tool], "The terminal read retires only the unpersisted part")
    #expect(store.state.projectedMessageIDs.isEmpty)
    await store.finish()
  }

  @Test(arguments: ["none", "submitting", "queued", "echoed"])
  func serverIdleSettlesAnAdmittedSendUnlessALocalPromptStillWaits(pending: String) async {
    let next = OpenCodeTranscriptItem.userText(id: "msg_next", text: "Next")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isAwaitingReply = true
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    if pending != "none" {
      state.promptStates["msg_next"] = .init(requestEpoch: 1, admission: pending == "submitting" ? .sent : .admitted)
      if pending != "submitting" { state.queuedInputs = [.init(id: "msg_next", text: "Next", delivery: .queue)] }
    }
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in pending == "echoed" ? [user, next] : [user] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.externalRunStateChanged(isRunning: false))
    #expect(store.state.isAwaitingReply == (pending != "none"))
    #expect(store.state.isRunning == (pending != "none"))
    await store.receive(\.refreshResponse)
    #expect(store.state.isAwaitingReply == (pending == "submitting" || pending == "queued"))
    #expect(store.state.items == (pending == "echoed" ? [user, next] : pending == "none" ? [user] : [user, text]))
    await store.finish()
  }

  @Test func failedIdleWaitDoesNotCompleteTheSendOrEraseItsProjection() async {
    let idle = AsyncStream<Void>.makeStream()
    let reads = LockIsolated(0)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user])
    state.draft = "Check"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { (_, _) throws(OpenCodeClientError) in
        for await _ in idle.stream { break }
        throw OpenCodeClientError(message: "Network interrupted")
      }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in reads.withValue { $0 += 1 }; return [user] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: "msg_reply", ordinal: 0, delta: "Unpersisted")]))
    idle.continuation.yield(); idle.continuation.finish()
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(store.state.isAwaitingReply)
    #expect(reads.value == 0, "A failed wait is not a terminal read")
    await store.send(.refreshRequested(.reconnect))
    await store.receive(\.refreshResponse)
    #expect(store.state.items.contains(streamingText))
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(\.refreshResponse)
    #expect(!store.state.isRunning)
    #expect(!store.state.items.contains(where: { $0.id == text.id }))
    await store.finish()
  }

  @Test(arguments: [SessionFeature.RefreshReason.invalidation, .settlement(messageID: "msg_next"), .reconnect, .watchdog])
  func laterPromptEchoSettlesIdleAwaitingReply(reason: SessionFeature.RefreshReason) async {
    let next = OpenCodeTranscriptItem.userText(id: "msg_next", text: "Next")
    let snapshot = LockIsolated([user, text])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isExternallyActive = true
    state.isAwaitingReply = true
    state.projectedMessageIDs = ["msg_reply"]
    state.queuedInputs = [.init(id: "msg_next", text: "Next", delivery: .queue)]
    state.promptStates["msg_next"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in snapshot.value }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(\.refreshResponse)
    #expect(store.state.isAwaitingReply)
    snapshot.setValue([user, next])
    await store.send(.refreshRequested(reason))
    await store.receive(\.refreshResponse)
    #expect(store.state.queuedInputs.isEmpty)
    #expect(!store.state.isAwaitingReply)
    #expect(!store.state.isRunning)
    #expect(store.state.projectedMessageIDs.isEmpty)
    #expect(store.state.items == [user, next])
    await store.finish()
  }

  @Test(arguments: [false, true])
  func explicitEchoOrCancellationReleasesTheLastIdlePrompt(cancel: Bool) async {
    let next = OpenCodeTranscriptItem.userText(id: "msg_next", text: "Next")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isExternallyActive = true
    state.isAwaitingReply = true
    state.projectedMessageIDs = ["msg_reply"]
    state.queuedInputs = [.init(id: "msg_next", text: "Next", delivery: .queue)]
    state.promptStates["msg_next"] = .init(requestEpoch: 1, admission: .admitted)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [user, text] }
      $0.openCodeClient.cancelPendingInput = { _, _, id in #expect(id == "msg_next") }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(\.refreshResponse)
    #expect(store.state.isAwaitingReply)
    if cancel {
      await store.send(.pendingInputCancelTapped("msg_next"))
      await store.receive(\.pendingInputsResponse)
    } else {
      await store.send(.promptEchoResponse(sessionID: session.id, messageID: "msg_next", requestEpoch: 1, items: [next]))
    }
    #expect(store.state.queuedInputs.isEmpty)
    #expect(!store.state.isAwaitingReply)
    #expect(!store.state.isRunning)
    #expect(store.state.projectedMessageIDs.isEmpty)
    await store.finish()
  }

  @Test(arguments: [false, true])
  func duplicateIdleSignalsShareTheInFlightTerminalRead(replyCompleted: Bool) async {
    let gate = AsyncStream<Void>.makeStream()
    let reads = LockIsolated(0)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isExternallyActive = true
    state.isAwaitingReply = true
    state.projectedMessageIDs = ["msg_reply"]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in
        let count = reads.withValue { $0 += 1; return $0 }
        if count == 1 { for await _ in gate.stream { break } }
        return [user]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(.refreshRequested(.runState))
    #expect(!store.state.isRunning)
    await store.send(replyCompleted ? .replyCompleted(sessionID: session.id) : .externalRunStateChanged(isRunning: false))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.refresh?.followup == nil)
    gate.continuation.yield(); gate.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(store.state.items == [user])
    #expect(store.state.projectedMessageIDs.isEmpty)
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(reads.value == 1)
    await store.send(.replyCompleted(sessionID: session.id))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(reads.value == 1, "A wait resolving after terminal reconciliation must also be a no-op")
  }

  @Test(arguments: [SessionFeature.RefreshReason.open, .reconnect])
  func contentBeforeTheRunningEventSurvivesTheFirstRead(reason: SessionFeature.RefreshReason) async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user])
    state.refresh = .init(id: 1, reason: reason)
    state.nextRefreshID = 1
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [user, text] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: "msg_reply", ordinal: 0, delta: "Unpersisted")]))
    #expect(store.state.isExternallyActive)
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(observed: session, items: [user], scope: .page))))
    #expect(store.state.items == [user, streamingText])
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(\.refreshResponse)
    #expect(store.state.items == [user, text])
    #expect(store.state.projectedMessageIDs.isEmpty)
    await store.finish()
  }

  @Test(arguments: [OpenCodeToolCall.Status.running, .completed, .error], [
    OpenCodeLiveContentEvent.toolInputStarted(messageID: "msg_reply", toolID: "call", name: "shell"),
    .toolInputDelta(messageID: "msg_reply", toolID: "call", delta: "{\"command\":"),
    .toolInputEnded(messageID: "msg_reply", toolID: "call", text: "{}"),
    .toolCalled(messageID: "msg_reply", toolID: "call", input: .object(["stale": .bool(true)])),
    .toolProgress(messageID: "msg_reply", toolID: "call", metadata: ["known": .bool(true)]),
  ])
  func racedEventsCannotRegressRESTTool(status: OpenCodeToolCall.Status, event: OpenCodeLiveContentEvent) async {
    let call = OpenCodeToolCall(
      callID: "call", messageID: "msg_reply", name: "read", status: status,
      input: .object(["path": .string("preview.png")]), output: ["Image read successfully"],
      error: status == .error ? "Failed" : nil, metadata: ["known": .bool(true)],
      images: [.init(id: "image", data: Data([1, 2, 3]))], startedAt: .distantPast
    )
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: call)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [tool])
    state.isExternallyActive = true
    state.refresh = .init(id: 1, reason: .settlement(messageID: "msg_reply"), racedEvents: [event])
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(
      observed: session, items: [tool], scope: .message("msg_reply")
    ))))
    #expect(store.state.items == [tool])
  }

  @Test func userSendIsIdleBeforeItsFinalTranscriptIsAccepted() async {
    let idle = AsyncStream<Void>.makeStream()
    let sentID = LockIsolated("")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.hasRenderedFirstContentFrame = true
    state.draft = "Check"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, id, _ in sentID.setValue(id) }
      $0.openCodeClient.waitForIdle = { _, _ in for await _ in idle.stream { break } }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [.userText(id: sentID.value, text: "Check")] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    await store.send(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: "msg_reply", ordinal: 0, delta: "Unpersisted")]))
    idle.continuation.yield(); idle.continuation.finish()
    await store.receive(\.refreshResponse)
    #expect(!store.state.isRunning)
    #expect(store.state.items.map(\.id) == [sentID.value])
    #expect(store.state.projectedMessageIDs.isEmpty)
    await store.finish()
  }

  @Test func revertedMessageFromAnEarlierRunIsNotProtectedInTheNextRun() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user, text])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [user, text] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.externalRunStateChanged(isRunning: false))
    await store.receive(\.refreshResponse)
    #expect(store.state.projectedMessageIDs.isEmpty)
    // The old reply was reverted on the server just before another run starts.
    store.dependencies.openCodeClient.transcript = { _, _, _ in [user] }
    await store.send(.externalRunStateChanged(isRunning: true))
    await store.receive(\.refreshResponse)
    #expect(store.state.items == [user])
  }

  @Test(arguments: [OpenCodeLiveContentEvent.textStarted(messageID: "msg_reply", ordinal: 0),
                    .textDelta(messageID: "msg_reply", ordinal: 0, delta: " \n")])
  func settlementWithNoProjectedRowReadsThePage(event: OpenCodeLiveContentEvent) async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [user])
    state.isExternallyActive = true
    let pageReads = LockIsolated(0), messageReads = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in pageReads.withValue { $0 += 1 }; return [user, text] }
      $0.openCodeClient.message = { _, _, _ in messageReads.withValue { $0 += 1 }; return [text] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.contentBatch(sessionID: session.id, events: [event]))
    await store.send(.refreshRequested(.settlement(messageID: "msg_reply")))
    await store.receive(\.refreshResponse)
    #expect(pageReads.value == 1)
    #expect(messageReads.value == 0)
    #expect(store.state.items == [user, text])
  }

  @Test func oldProjectedHistoryStaysBeforeTheWindow() async {
    let items: [OpenCodeTranscriptItem] = (0..<200).map { .assistantMarkdown(id: "msg_\($0)-text-0", blocks: []) }
    let next = OpenCodeTranscriptItem.userText(id: "msg_next", text: "Next")
    var state = SessionFeature.State(server: server, session: session, cachedItems: items)
    state.isExternallyActive = true
    state.projectedMessageIDs = Set((0..<200).map { "msg_\($0)" })
    state.refresh = .init(id: 1, reason: .invalidation)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(
      observed: session, items: [items.last!, next], scope: .page
    ))))
    #expect(store.state.items.first?.id == items.first?.id)
    #expect(store.state.items.last?.id == next.id)
    #expect(store.state.items.count == 201)
  }

  @Test func mergeCostScalesWithHistoryRatherThanPastRunCount() {
    func duration(_ count: Int) -> Double {
      let items: [OpenCodeTranscriptItem] = (0..<count).map { .assistantMarkdown(id: "msg_\($0)-text-0", blocks: []) }
      let projected = Set((0..<count).map { "msg_\($0)" })
      let fetched = [items.last!, .userText(id: "msg_next", text: "Next")]
      return (0..<3).map { _ in
        let start = Date.timeIntervalSinceReferenceDate
        let merged = SessionFeature.mergeTranscript(fetched: fetched, into: items, projectedMessageIDs: projected)
        #expect(merged.count == count + 1)
        return Date.timeIntervalSinceReferenceDate - start
      }.sorted()[1]
    }
    let small = duration(300), large = duration(1200)
    print("merge scaling: 300=\(small)s 1200=\(large)s ratio=\(large / max(small, 0.000001))")
    #expect(large < max(0.02, small * 9), "Four times the history should stay comfortably below quadratic growth")
  }

  @Test(arguments: [false, true])
  func retainedTailFollowsItsPredecessorsNewSiblingsBeforeANewSteer(hadText: Bool) async {
    let tool = OpenCodeTranscriptItem.tool(id: "msg_reply-tool-call", call: OpenCodeToolCall(
      callID: "call", messageID: "msg_reply", name: "shell", status: .running,
      input: .object([:]), output: [], error: nil, metadata: [:]
    ))
    let sibling = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-1", blocks: [])
    let steer = OpenCodeTranscriptItem.userText(id: "msg_steer", text: "Also check")
    var state = SessionFeature.State(server: server, session: session, cachedItems: hadText ? [user, text, tool] : [user, tool])
    state.isExternallyActive = true
    state.projectedMessageIDs = ["msg_reply"]
    state.queuedInputs = [.init(id: "msg_steer", text: "Also check")]
    state.refresh = .init(id: 1, reason: .invalidation)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshResponse(sessionID: session.id, requestID: 1, .success(.init(
      observed: session, items: hadText ? [user, text, sibling, steer] : [user, text, steer], scope: .page
    ))))
    #expect(store.state.items == (hadText ? [user, text, sibling, tool, steer] : [user, text, tool, steer]))
  }
}

extension OpenCodeToolCall {
  static func test(
    callID: String? = nil,
    name: String,
    status: Status = .completed,
    input: OpenCodeJSONValue = .null
  ) -> Self {
    Self(callID: callID ?? name, name: name, status: status, input: input, output: [], error: nil, metadata: [:])
  }
}

@MainActor
struct SharedLocationTests {
  private let spot = SharedLocation(
    latitude: 37.3349, longitude: -122.00902, accuracy: 12.4,
    place: "Apple Park", address: "1 Apple Park Way, Cupertino, CA 95014",
    capturedAt: Date(timeIntervalSince1970: 1_800_000_000)
  )

  @Test func theBlockReadsPlainlyAndParsesBack() throws {
    let prompt = spot.prompt(with: "Find me coffee nearby")
    #expect(prompt.hasPrefix("<shared-location>\nPlace: Apple Park\nAddress: 1 Apple Park Way, Cupertino, CA 95014\nCoordinates: 37.334900, -122.009020\nAccuracy: ±12 m"))
    #expect(prompt.contains("Map: https://maps.apple.com/?ll=37.334900,-122.009020"))
    let parsed = try #require(SharedLocation.parse(prompt))
    #expect(parsed.remainder == "Find me coffee nearby")
    #expect(parsed.location.place == "Apple Park")
    #expect(parsed.location.address == spot.address)
    #expect(abs(parsed.location.latitude - 37.3349) < 1e-6)
    #expect(parsed.location.capturedAt == spot.capturedAt)
    #expect(SharedLocation.parse("Coordinates: 1, 2") == nil)
  }

  @Test func theTranscriptShowsTheCardAndOnlyTheTypedText() {
    let message = TranscriptUserMessage(id: "msg_1", text: spot.prompt(with: "Here"), images: [], files: [], pending: nil)
    #expect(message.location?.place == "Apple Park")
    #expect(message.displayText == "Here")
  }

  @Test func locationAttachesThenSendsAtTheTopOfThePrompt() async {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_loc", title: "Loc", projectID: "p", directory: "/tmp", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Where am I?"
    let sent = LockIsolated<[String]>([])
    let spot = spot
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.location.current = { spot }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(60)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.locationTapped) { $0.isLocating = true }
    await store.receive(\.locationResponse) {
      $0.isLocating = false
      $0.pendingLocation = spot
    }
    #expect(store.state.canSendPrompt)
    await store.send(.sendTapped)
    await store.skipInFlightEffects()
    #expect(store.state.pendingLocation == nil)
    #expect(sent.value == [spot.prompt(with: "Where am I?")])
  }

  @Test func deniedLocationExplainsItself() async {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_denied", title: "Denied", projectID: "p", directory: "/tmp", updatedAt: .distantPast)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.location.current = { throw LocationClientError.denied }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.locationTapped)
    await store.receive(\.locationResponse)
    #expect(store.state.pendingLocation == nil)
    #expect(store.state.locationError == LocationClientError.denied.localizedDescription)
  }

  @MainActor @Test func locationSnapshotIsInertInTestsAndInjectable() async {
    let defaultSnapshot = await LocationClient.testValue.snapshot(spot, CGSize(width: 260, height: 120), 3, true)
    #expect(defaultSnapshot == nil)
    let stub = UIImage()
    let injected = LocationClient(
      current: { spot },
      snapshot: { _, _, _, _ in stub }
    )
    let loaded = await injected.snapshot(spot, CGSize(width: 260, height: 120), 3, true)
    #expect(loaded === stub)
  }

  @Test func authoritativeRefreshStartsTranscriptBeforeGetSessionFinishes() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_parallel", title: "Parallel", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let sessionGate = AsyncStream<Void>.makeStream()
    let transcriptStarted = AsyncStream<Void>.makeStream()
    let items: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Hello")]
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in
        for await _ in sessionGate.stream { break }
        return session
      }
      $0.openCodeClient.transcript = { _, _, _ in
        transcriptStarted.continuation.yield()
        transcriptStarted.continuation.finish()
        return items
      }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshRequested(.open))
    for await _ in transcriptStarted.stream { break }
    sessionGate.continuation.yield()
    sessionGate.continuation.finish()
    await store.receive(\.refreshResponse) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
      $0.items = items
    }
    await store.receive(\.acceptedTranscriptUpdated)
    await store.finish()
  }

  @Test func wireDecodedShortSessionMarksEarlierHistoryExhaustedImmediately() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_short", title: "Short", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let payload = Data(#"{"data":[{"id":"m1","type":"user","text":"Hello"}]}"#.utf8)
    let historyCalls = LockIsolated(0)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        try OpenCodeClient.decodeTranscript(payload)
      }
      $0.openCodeClient.historyPage = { _, _, _ in
        historyCalls.withValue { $0 += 1 }
        return .init(items: [], next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshRequested(.open))
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.earlierHistory == .exhausted)
    #expect(!store.state.hasEarlierItems)
    await store.send(.showEarlierTapped)
    #expect(historyCalls.value == 0)
    await store.finish()
  }

  @Test func wireDecodedLongSessionTransitionsDirectlyToPagingCursor() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_long_cursor", title: "Long", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let payload = Data(#"{"data":[{"id":"m2","type":"user","text":"Newest"},{"id":"m1","type":"user","text":"Older"}],"cursor":{"next":"cur_before_m1"}}"#.utf8)
    let requestedCursors = LockIsolated<[String?]>([])
    let oldest = OpenCodeTranscriptItem.userText(id: "m0", text: "Oldest")
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        try OpenCodeClient.decodeTranscript(payload)
      }
      $0.openCodeClient.historyPage = { _, _, cursor in
        requestedCursors.withValue { $0.append(cursor) }
        return .init(items: [oldest], next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshRequested(.open))
    await store.receive(\.refreshResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.earlierHistory == .paging(cursor: "cur_before_m1"))
    #expect(store.state.earlierHistoryInsertionID == "m1")
    #expect(store.state.hasEarlierItems)
    await store.send(.showEarlierTapped)
    await store.receive(\.earlierHistoryResponse)
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(requestedCursors.value == ["cur_before_m1"])
    #expect(store.state.items.map(\.id) == ["m0", "m1", "m2"])
    #expect(store.state.earlierHistory == .exhausted)
    await store.finish()
  }

  @Test func inFlightInitialRefreshHoldsEarlierHistoryNetworkRequestBeforeFirstFrame() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_cached_race", title: "Cached Race", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let cached = (0..<30).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var state = SessionFeature.State(server: server, session: session, cachedItems: cached)
    state.refresh = .init(id: 1, reason: .open)
    let historyCalls = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.historyPage = { _, _, _ in
        historyCalls.withValue { $0 += 1 }
        return .init(items: [], next: nil)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.hasEarlierItems)
    await store.send(.showEarlierTapped)
    #expect(store.state.visibleLimit == 60)
    #expect(!store.state.isLoadingEarlier)
    #expect(historyCalls.value == 0)
    await store.finish()
  }

  @Test func selectedTranscriptCarriesPageCursorThroughActionWithoutStaticSideChannel() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_selected_cursor", title: "Selected", projectID: "p", directory: "/project", updatedAt: .distantPast)
    // Decode a stale wire payload with identical item IDs and no cursor outside the reducer;
    // because pageCursor travels explicitly on selectedTranscriptResponse/transcriptResponse,
    // that stray decode cannot mark a later cursorless transcriptResponse exhausted.
    let stalePayload = Data(#"{"data":[{"id":"m1","type":"user","text":"Hello"}]}"#.utf8)
    _ = try? OpenCodeClient.decodeTranscript(stalePayload)

    let items: [OpenCodeTranscriptItem] = [.userText(id: "m1", text: "Hello")]
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.transcriptResponse(sessionID: session.id, .success(items)))
    #expect(store.state.earlierHistory == .unknownEdge)

    await store.send(.transcriptResponse(
      sessionID: session.id,
      .success(items),
      pageCursor: .init(next: "cur_explicit")
    ))
    #expect(store.state.earlierHistory == .paging(cursor: "cur_explicit"))
    #expect(store.state.earlierHistoryInsertionID == "m1")
  }

  @Test func restPageOverlappingOnlyProjectedTailResetsEarlierHistoryToUnknownEdge() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let session = OpenCodeSession(id: "ses_sse_gap", title: "SSE Gap", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let m1 = OpenCodeTranscriptItem.userText(id: "m1", text: "First durable")
    var state = SessionFeature.State(server: server, session: session, cachedItems: [m1])
    state.earlierHistory = .exhausted
    state.initialTranscriptIsFresh = true
    state.refresh = .init(id: 1, reason: .invalidation)

    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.contentBatch(
      sessionID: session.id,
      events: [
        .textDelta(messageID: "m2", ordinal: 0, delta: "Projected middle"),
        .textDelta(messageID: "m3", ordinal: 0, delta: "Projected tail"),
      ]
    ))
    #expect(store.state.projectedMessageIDs == ["m2", "m3"])

    let m3Durable = OpenCodeTranscriptItem.assistantMarkdown(
      id: "m3-text-0",
      blocks: OpenCodeMarkdownBlock.blocks(from: "Projected tail")
    )
    await store.send(.refreshResponse(
      sessionID: session.id,
      requestID: 1,
      .success(.init(
        observed: session,
        items: [m3Durable],
        scope: .page,
        pageCursor: .init(next: "cur_m3")
      ))
    ))
    #expect(store.state.earlierHistory == .unknownEdge)
    #expect(store.state.earlierHistoryInsertionID == nil)
    #expect(store.state.earlierHistoryGeneration == 1)
  }

  @MainActor @Test func locationTappedPrefetchesCompactSnapshotBeforeDeliveringLocationResponse() async {
    let events = LockIsolated<[String]>([])
    let prefetchedSizes = LockIsolated<[CGSize]>([])
    let spot = spot
    let stub = UIImage()
    let store = TestStore(initialState: ComposerAttachmentsFeature.State()) {
      ComposerAttachmentsFeature()
    } withDependencies: {
      $0.location = LocationClient(
        current: {
          events.withValue { $0.append("current") }
          return spot
        },
        snapshot: { _, size, _, _ in
          events.withValue { $0.append("snapshot") }
          prefetchedSizes.withValue { $0.append(size) }
          return stub
        },
        cachedSnapshot: { _, _, _, _ in stub }
      )
    }
    await store.send(.locationTapped) {
      $0.isLocating = true
      $0.locationError = nil
    }
    await store.receive(.locationResponse(.success(spot))) {
      $0.isLocating = false
      $0.pendingLocation = spot
    }
    #expect(events.value == ["current", "snapshot"])
    #expect(prefetchedSizes.value == [SharedLocationCard.compactMapSize])
  }

  @MainActor @Test func locationEntranceTraceHasOneContinuousEntranceWithNoHeightJumpAbove1_5pt() {
    let trace = LocationAttachmentTrace()
    trace.resetForTesting()

    // 20 frames of entrance (0 -> 1) with resolution starting mid-flight at frame 10
    // and completing across frames 10...28: one continuous entrance, zero second pop.
    let totalFrames = 28
    for frame in 0...totalFrames {
      let gateProgress = min(1, CGFloat(frame) / 18)
      let resolvedProgress = frame < 10 ? 0 : min(1, CGFloat(frame - 10) / 18)
      let m = ComposerLocationEntranceModifier.metrics(
        gateProgress: gateProgress,
        resolvedProgress: resolvedProgress,
        reduceMotion: false
      )
      trace.record(
        scale: m.scale,
        opacity: m.opacity,
        height: m.height,
        resolvedProgress: m.resolved
      )
    }

    let parsed = LocationAttachmentTrace.parse(trace.summary)
    #expect(parsed.count >= 15)
    #expect(abs((parsed.first?.scale ?? 0) - ComposerLocationAttachment.entranceScale) < 0.01)
    #expect(abs((parsed.last?.scale ?? 0) - 1) < 0.01)
    #expect((parsed.first?.opacity ?? 1) == 0)
    #expect(abs((parsed.last?.opacity ?? 0) - 1) < 0.01)
    #expect(abs((parsed.last?.resolvedProgress ?? 0) - 1) < 0.01)
    for idx in 1..<parsed.count {
      #expect(parsed[idx].scale >= parsed[idx - 1].scale - 0.001)
      #expect(parsed[idx].opacity >= parsed[idx - 1].opacity - 0.001)
    }
    let maxJump = LocationAttachmentTrace.maxHeightJump(in: parsed)
    #expect(maxJump <= 1.5, "Max frame-to-frame height jump was \(maxJump) pt (> 1.5 pt)")

    // Reduce Motion: constant scale = 1, blur = 0, height jump = 0, opacity cross-fades 0 -> 1.
    trace.resetForTesting()
    for step in 0...10 {
      let progress = CGFloat(step) / 10
      let m = ComposerLocationEntranceModifier.metrics(
        gateProgress: progress,
        resolvedProgress: progress,
        reduceMotion: true
      )
      #expect(m.scale == 1)
      #expect(m.blur == 0)
      trace.record(
        scale: m.scale,
        opacity: m.opacity,
        height: m.height,
        resolvedProgress: m.resolved
      )
    }
    let reducedSamples = LocationAttachmentTrace.parse(trace.summary)
    #expect(LocationAttachmentTrace.maxHeightJump(in: reducedSamples) == 0)
    #expect((reducedSamples.first?.opacity ?? 1) == 0)
    #expect(abs((reducedSamples.last?.opacity ?? 0) - 1) < 0.01)
  }

  @MainActor @Test func locationTappedDeliversLocationAfterPrefetchTimeoutAndLoadsMapAsyncWithoutHeightChange() async {
    #expect(LocationClient.defaultPrefetchTimeout == .milliseconds(1200))

    // 1. OneShotRequestGate: cancelling a request whose underlying cancel()
    // never invokes its completion handler (like -[MKMapSnapshotter cancel])
    // cancels the request once and resumes the continuation once with nil.
    let cancelCount = LockIsolated(0)
    let gate = OneShotRequestGate<UIImage>()
    let gateTask = Task {
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          guard gate.arm(continuation) else { return }
          gate.started { cancelCount.withValue { $0 += 1 } }
        }
      } onCancel: {
        gate.cancel()
      }
    }
    try? await Task.sleep(for: .milliseconds(15))
    gateTask.cancel()
    let gateResult = await gateTask.value
    #expect(gateResult == nil)
    #expect(cancelCount.value == 1)
    // Late completion or duplicate cancel after cancellation is a no-op.
    gate.finish(UIImage())
    gate.cancel()
    #expect(cancelCount.value == 1)

    // 2. Full default 1.2 s timeout path in ComposerAttachmentsFeature with a
    // never-completing snapshot dependency that ignores task cancellation.
    let snapshotAttempts = LockIsolated(0)
    let hungContinuation = LockIsolated<CheckedContinuation<UIImage?, Never>?>(nil)
    defer { hungContinuation.withValue { $0?.resume(returning: nil); $0 = nil } }
    let stub = UIImage()
    let spot = spot
    let client = LocationClient(
      current: { spot },
      snapshot: { _, _, _, _ in
        let attempt = snapshotAttempts.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          // Uncooperative never-completing snapshot: never resumes on Task.cancel().
          return await withCheckedContinuation { continuation in
            hungContinuation.setValue(continuation)
          }
        }
        return stub
      },
      cachedSnapshot: { _, _, _, _ in nil }
    )
    let store = TestStore(initialState: ComposerAttachmentsFeature.State()) {
      ComposerAttachmentsFeature()
    } withDependencies: {
      $0.location = client
    }

    let started = ContinuousClock.now
    await store.send(.locationTapped) {
      $0.isLocating = true
      $0.locationError = nil
    }
    await store.receive(.locationResponse(.success(spot)), timeout: .seconds(3)) {
      $0.isLocating = false
      $0.pendingLocation = spot
    }
    let elapsed = ContinuousClock.now - started
    #expect(elapsed >= .milliseconds(1100))
    #expect(elapsed < .milliseconds(2500))
    #expect(snapshotAttempts.value == 1)
    #expect(hungContinuation.value != nil)

    // When the card mounts with no cached map and the map finishes loading async,
    // its compact size stays constant at 220 x 136 with zero height change.
    let beforeAsyncMap = ComposerLocationEntranceModifier.metrics(
      gateProgress: 1,
      resolvedProgress: 1,
      reduceMotion: false
    )
    let asyncLoaded = await client.snapshot(spot, SharedLocationCard.compactMapSize, 3, true)
    #expect(asyncLoaded === stub)
    #expect(snapshotAttempts.value == 2)
    let afterAsyncMap = ComposerLocationEntranceModifier.metrics(
      gateProgress: 1,
      resolvedProgress: 1,
      reduceMotion: false
    )
    #expect(beforeAsyncMap.height == SharedLocationCard.defaultCompactSize.height)
    #expect(afterAsyncMap.height == beforeAsyncMap.height)
  }

  @MainActor @Test func composerFoldLayoutMatchesMainWhenNoLocationIsMountedIncludingPreparingDictationRow() {
    // 1. An absent attachment row starts at zero so its first reservation can
    // animate into the layout. Existing attachments keep the row revealed.
    #expect(
      ComposerFoldLayout.attachmentRevealProgress(
        locationMounted: false,
        locationPresented: false,
        hasNonLocationAttachments: false,
        reduceMotion: false
      ) == 0
    )
    #expect(
      ComposerFoldLayout.attachmentRevealProgress(
        locationMounted: false,
        locationPresented: false,
        hasNonLocationAttachments: true,
        reduceMotion: false
      ) == 1
    )
    #expect(
      ComposerFoldLayout.attachmentRevealProgress(
        locationMounted: true,
        locationPresented: false,
        hasNonLocationAttachments: false,
        reduceMotion: false
      ) == 0
    )
    #expect(
      ComposerFoldLayout.attachmentRevealProgress(
        locationMounted: true,
        locationPresented: true,
        hasNonLocationAttachments: false,
        reduceMotion: false
      ) == 1
    )

    // 2. Composer + bottom "Preparing dictation…" (.composerFolds()) row without location:
    // unfolded visible range is 0...y (92 pt total), never clipped at frames[last].maxY (64 pt).
    let composerSize = CGSize(width: 340, height: 64)
    let preparingRowSize = CGSize(width: 340, height: 20)
    let unfoldedWithPreparing = ComposerFoldLayout.frames(
      sizes: [composerSize, preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 22,
      isFolded: false,
      attachmentRevealProgress: ComposerFoldLayout.attachmentRevealProgress(
        locationMounted: false,
        locationPresented: false,
        hasNonLocationAttachments: false,
        reduceMotion: false
      ),
      spacing: 8
    )
    #expect(unfoldedWithPreparing.visible == 0...92)
    #expect(unfoldedWithPreparing.frames == [
      CGRect(x: 0, y: 0, width: 340, height: 64),
      CGRect(x: 0, y: 72, width: 340, height: 20),
    ])

    // When folded for active dictation, both main and ComposerFoldLayout clip to
    // frames[first].minY + foldTop...frames[last].maxY (22...64).
    let foldedWithPreparing = ComposerFoldLayout.frames(
      sizes: [composerSize, preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 22,
      isFolded: true,
      attachmentRevealProgress: 1,
      spacing: 8
    )
    #expect(foldedWithPreparing.visible == 22...64)

    // A fold top past the staying rows' bottom (iPad, mid-layout, build 735)
    // must not trap building the range: it collapses to an empty range.
    let foldTopPastBottom = ComposerFoldLayout.frames(
      sizes: [composerSize, preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 90,
      isFolded: true,
      attachmentRevealProgress: 1,
      spacing: 8
    )
    #expect(foldTopPastBottom.visible == 90...90)
    let halfFoldedPastBottom = ComposerFoldLayout.frames(
      sizes: [composerSize, preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 90,
      isFolded: false,
      foldProgress: 0.5,
      attachmentRevealProgress: 1,
      spacing: 8
    )
    #expect(halfFoldedPastBottom.visible.lowerBound <= halfFoldedPastBottom.visible.upperBound)
    let nonFinite = ComposerFoldLayout.frames(
      sizes: [CGSize(width: 340, height: CGFloat.nan), preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 22,
      isFolded: false,
      foldProgress: 0.5,
      attachmentRevealProgress: 0.5,
      spacing: 8
    )
    #expect(nonFinite.visible.lowerBound <= nonFinite.visible.upperBound)

    // Mid-fold the visible range passes between the two, so the height
    // animates instead of landing on the folded one (Kit's Oct 21 jump).
    let halfFolded = ComposerFoldLayout.frames(
      sizes: [composerSize, preparingRowSize],
      folds: [false, true],
      firstStayingFoldTop: 22,
      isFolded: false,
      foldProgress: 0.5,
      attachmentRevealProgress: 1,
      spacing: 8
    )
    #expect(halfFolded.visible == 11...78)

    // 3. Even while a location card is unfolding at the top (attachmentRevealProgress < 1),
    // the upper bound stays at `y` so a bottom composerFolds subview is never clipped.
    let attachmentSize = CGSize(width: 220, height: 136)
    let midLocationUnfold = ComposerFoldLayout.frames(
      sizes: [attachmentSize, composerSize, preparingRowSize],
      folds: [true, false, true],
      firstStayingFoldTop: 22,
      isFolded: false,
      attachmentRevealProgress: 0.5,
      spacing: 8
    )
    // Total y = 136 + 8 + 64 + 8 + 20 = 236; first staying minY = 144, lower = 144 * 0.5 = 72.
    #expect(midLocationUnfold.visible == 72...236)

    // 4. Verify real SwiftUI Layout sizing via UIHostingController with the
    // "Preparing dictation…" row and non-location attachments.
    let progressNoLocation = ComposerFoldLayout.attachmentRevealProgress(
      locationMounted: false,
      locationPresented: false,
      hasNonLocationAttachments: false,
      reduceMotion: false
    )
    let host = UIHostingController(
      rootView: ComposerFoldLayout(isFolded: false, attachmentRevealProgress: progressNoLocation, spacing: 8) {
        Color.clear.frame(width: 320, height: 64)
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Preparing dictation…").font(.footnote)
        }
        .frame(width: 320, height: 20)
        .composerFolds()
      }
    )
    let measured = host.sizeThatFits(in: CGSize(width: 320, height: 500))
    #expect(abs(measured.height - 92) < 0.5)
  }
}
