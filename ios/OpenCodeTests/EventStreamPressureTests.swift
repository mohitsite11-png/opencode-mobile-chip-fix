import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A slow main thread under heavy delta load across sessions: the stream
/// sheds what's off screen instead of overflowing, and an overflow after a
/// quiet stretch reconnects at the shortest wait.
@MainActor
struct EventStreamPressureTests {
  private let server = OpenCodeServer(url: "https://home.example", username: "", password: "")

  @Test func pressureShedsOffScreenDeltasAndKeepsTheStreamConnected() async {
    // Nothing drains the stream until the store subscribes, as when the main
    // thread is busy. Eight slots; without shedding this sequence needs 14.
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 8, isFocused: { $0 == "ses_open" })
    func batch(_ sessionID: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: sessionID, events: events))
      await batcher.flush()
    }
    await batcher.receive(.connected)
    await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: "Hel")])
    await batch("ses_other", [.textDelta(messageID: "msg_other", ordinal: 0, delta: "a")])
    await batcher.receive(.executionStarted(sessionID: "ses_other"))
    // Half the buffer is waiting: the other session's deltas go.
    await batch("ses_other", [.textDelta(messageID: "msg_other", ordinal: 0, delta: "b")])
    await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: "lo")])
    for delta in ["c", "d", "e", "f", "g", "h"] {
      await batch("ses_other", [
        .textDelta(messageID: "msg_other", ordinal: 0, delta: delta),
        .reasoningDelta(messageID: "msg_other", ordinal: 1),
        .toolInputDelta(messageID: "msg_other", toolID: "call_1", delta: delta),
      ])
    }
    await batch("ses_other", [
      .textDelta(messageID: "msg_other", ordinal: 0, delta: "i"),
      .textEnded(messageID: "msg_other", ordinal: 0, text: "abcdefghi"),
    ])
    await batcher.receive(.executionEnded(sessionID: "ses_other"))

    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.events = { _ in pair.stream }
    }
    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_open", events: [.textDelta(messageID: "msg_open", ordinal: 0, delta: "Hel")])))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_other", events: [.textDelta(messageID: "msg_other", ordinal: 0, delta: "a")])))
    await store.receive(.serverEvent(.executionStarted(sessionID: "ses_other")))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_open", events: [.textDelta(messageID: "msg_open", ordinal: 0, delta: "lo")])))
    await store.receive(.serverEvent(.contentBatch(sessionID: "ses_other", events: [.textEnded(messageID: "msg_other", ordinal: 0, text: "abcdefghi")])))
    await store.receive(.serverEvent(.executionEnded(sessionID: "ses_other")))
    // Still connected: no overflow, no `.connectionLost`.
    #expect(store.state.isEventStreamLive)
    await store.skipInFlightEffects()
  }

  /// Only a screen reads the batcher's Markdown, so a session off screen
  /// streams without parsing. Opened mid-reply, its next batch projects the
  /// whole part; every batch still arrives, in order.
  @Test func onlySessionsOnScreenProjectMarkdown() async throws {
    let prepared = LockIsolated<[String: [String]]>([:])
    let markdown = MarkdownStreamClient(
      blocks: { _, _, _ in [] },
      prepare: { id, text, _ in prepared.withValue { $0[id, default: []].append(text) } }
    )
    let onScreen = LockIsolated<Set<String>>(["ses_open"])
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: markdown, isFocused: { onScreen.value.contains($0) })
    func batch(_ sessionID: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: sessionID, events: events))
      await batcher.flush()
    }
    for (session, message) in [("ses_open", "msg_open"), ("ses_hidden", "msg_hidden")] {
      await batch(session, [.textStarted(messageID: message, ordinal: 0), .textDelta(messageID: message, ordinal: 0, delta: "One")])
    }
    for word in [" two", " three"] {
      await batch("ses_open", [.textDelta(messageID: "msg_open", ordinal: 0, delta: word)])
      await batch("ses_hidden", [.textDelta(messageID: "msg_hidden", ordinal: 0, delta: word)])
    }
    #expect(prepared.value == ["msg_open-text-0": ["One", "One two", "One two three"]])

    onScreen.withValue { $0.insert("ses_hidden") }
    await batch("ses_hidden", [.textDelta(messageID: "msg_hidden", ordinal: 0, delta: " four")])
    #expect(prepared.value["msg_hidden-text-0"]?.last == "One two three four")

    pair.continuation.finish()
    var delivered: [String] = []
    for try await event in pair.stream {
      if case let .contentBatch(sessionID, _) = event { delivered.append(sessionID) }
    }
    #expect(delivered == ["ses_open", "ses_hidden", "ses_open", "ses_hidden", "ses_open", "ses_hidden", "ses_hidden"])
  }

  @Test func withoutPressureNothingIsShed() async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, capacity: 8, isFocused: { _ in false })
    let delta = OpenCodeServerEvent.contentBatch(sessionID: "ses_other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "x")])
    await batcher.receive(delta)
    await batcher.flush()
    pair.continuation.finish()
    var events: [OpenCodeServerEvent] = []
    for try await event in pair.stream { events.append(event) }
    #expect(events == [delta])
  }

  @Test func openingAfterAnOffscreenFlushShowsThePrefixFromTheQueuedBatch() async throws {
    let session = OpenCodeSession(id: "s", title: "Stream", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let focused = LockIsolated(false)
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, isFocused: { _ in focused.value })
    await batcher.receive(.contentBatch(sessionID: session.id, events: [
      .textStarted(messageID: "m", ordinal: 0), .textDelta(messageID: "m", ordinal: 0, delta: "First"),
    ]))
    await batcher.flush()
    await batcher.receive(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: "m", ordinal: 0, delta: " second")]))
    await batcher.flush()
    pair.continuation.finish()

    var iterator = pair.stream.makeAsyncIterator()
    _ = try await iterator.next() // Home consumed the first batch before the detail existed.
    focused.withValue { $0 = true }
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    guard case let .contentBatch(sessionID, events)? = try await iterator.next() else {
      Issue.record("Missing queued batch")
      return
    }
    #expect(events == [.textDelta(messageID: "m", ordinal: 0, delta: " second", accumulatedText: "First second")])
    await store.send(.contentBatch(sessionID: sessionID, events: events))
    #expect(store.state.items == [.assistantMarkdown(id: "m-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "First second"), inProgress: true)])
  }

  @Test func oldestFocusedPartKeepsStreamingWith32OtherUnfinishedParts() async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue, isFocused: { $0 == "open" })
    func batch(_ session: String, _ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: session, events: events))
      await batcher.flush()
    }
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "a", ordinal: 0)
    await batch("open", [start, .textDelta(messageID: "a", ordinal: 0, delta: "A")])
    for ordinal in 0..<32 {
      await batch("hidden", [.textStarted(messageID: "z", ordinal: ordinal), .textDelta(messageID: "z", ordinal: ordinal, delta: "Z")])
    }
    await batch("open", [.textDelta(messageID: "a", ordinal: 0, delta: "B")])
    await batch("open", [.textDelta(messageID: "a", ordinal: 0, delta: "C")])
    pair.continuation.finish()

    let session = OpenCodeSession(id: "open", title: "Stream", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    var rows: [[OpenCodeTranscriptItem]] = []
    for try await event in pair.stream {
      guard case let .contentBatch(sessionID, events) = event, sessionID == session.id else { continue }
      await store.send(.contentBatch(sessionID: sessionID, events: events))
      rows.append(store.state.items)
    }
    let expected: [[OpenCodeTranscriptItem]] = ["A", "AB", "ABC"].map { text in
      [.assistantMarkdown(id: "a-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: text), inProgress: true)]
    }
    #expect(rows == expected)
  }

  // With two slots, the first batch puts the stream under pressure. With 16,
  // even delivering every batch would leave more than half the buffer free.
  @Test(arguments: [2, 16])
  func oversizedOffscreenPartWaitsForItsEndAfterOpening(capacity: Int) async throws {
    let focused = LockIsolated(false)
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
    let markdown = MarkdownStreamClient(blocks: { _, _, _ in [] }, prepare: { _, _, _ in })
    let batcher = EventBatcher(continuation: pair.continuation, markdown: markdown, capacity: capacity, isFocused: { _ in focused.value })
    func batch(_ events: [OpenCodeLiveContentEvent]) async {
      await batcher.receive(.contentBatch(sessionID: "s", events: events))
      await batcher.flush()
    }
    let start = OpenCodeLiveContentEvent.textStarted(messageID: "m", ordinal: 0)
    let first = OpenCodeLiveContentEvent.textDelta(messageID: "m", ordinal: 0, delta: "A")
    // Exactly 512 KiB in this delta; the part as a whole is one byte over.
    let chunk = String(repeating: "é", count: 256 * 1024)
    let end = OpenCodeLiveContentEvent.textEnded(messageID: "m", ordinal: 0, text: "A" + chunk + "tail")
    await batch([start, first])
    await batch([.textDelta(messageID: "m", ordinal: 0, delta: chunk)])
    focused.withValue { $0 = true }
    await batch([.textDelta(messageID: "m", ordinal: 0, delta: "tail")])
    await batch([end])
    pair.continuation.finish()
    var delivered: [OpenCodeLiveContentEvent] = []
    for try await event in pair.stream {
      if case let .contentBatch(_, events) = event { delivered += events }
    }
    #expect(delivered == [start, .textDelta(messageID: "m", ordinal: 0, delta: "A", accumulatedText: "A"), end])
  }

  @Test func focusIsTheUnionOfEveryWindowsSessions() {
    let focus = EventStreamFocusClient.inMemory()
    let first = UUID(), second = UUID()
    focus.publish(first, ["ses_a", "ses_sub"])
    focus.publish(second, ["ses_b"])
    #expect(focus.contains("ses_a") && focus.contains("ses_sub") && focus.contains("ses_b"))
    focus.publish(first, [])
    #expect(!focus.contains("ses_a"))
    #expect(focus.contains("ses_b"))
  }

  /// An overflow after the connection kept up for a quiet stretch is a new
  /// burst: it reconnects at the first, shortest wait, not the 15 s the
  /// backoff had climbed toward.
  @Test func anOverflowAfterAQuietStretchRestartsTheBackoff() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 100)
    let streams = LockIsolated<[AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeConnectionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.homeSnapshotDate = .constant(now)
      $0.openCodeClient.events = { _ in
        let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream()
        pair.continuation.yield(.connected)
        streams.withValue { $0.append(pair.continuation) }
        return pair.stream
      }
    }
    func overflow(_ index: Int) { streams.value[index].finish(throwing: EventStreamOverflow()) }

    await store.send(.networkRerouted)
    await store.receive(.serverConnected(server)) {
      $0.hasConnected = true
      $0.isEventStreamLive = true
    }
    overflow(0)
    await store.receive(.connectionLost) {
      $0.connectionStatus = .reconnecting
      $0.isEventStreamLive = false
      $0.lastKnownActivityDeadline = now.addingTimeInterval(HomeFeature.lastKnownActivityLifetime)
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    // Straight away again: the backoff climbs (up to 2 s).
    overflow(1)
    await store.receive(.connectionLost) {
      $0.isEventStreamLive = false
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(2))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    // Kept up for the quiet stretch, then fell behind: a climbing backoff
    // would wait at least 2 s; a restarted one at most 1 s.
    await clock.advance(by: HomeConnectionFeature.overflowQuietStretch)
    overflow(2)
    await store.receive(.connectionLost) {
      $0.isEventStreamLive = false
      $0.isRecovering = true
      $0.recoveryFailures = 1
    }
    await clock.advance(by: .seconds(1))
    await store.receive(.serverConnected(server)) {
      $0.isEventStreamLive = true
      $0.isRecovering = false
      $0.recoveryFailures = 0
    }
    #expect(streams.value.count == 4)
    await store.skipInFlightEffects()
  }
}
