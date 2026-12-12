import ComposableArchitecture
import Foundation
import Observation
import Testing
@testable import OpenCode

/// A streamed batch in a long session costs the window, not the session:
/// the projection reads no row above the one that streamed, the stamps and
/// window aren't rebuilt, and a batch that changes nothing a reader sees
/// (reasoning, an empty poll) tells no reader anything changed.
@MainActor
struct TranscriptStreamWorkTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "", password: "")
  private let session = OpenCodeSession(
    id: "ses_long", title: "Long", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10)
  )
  /// A minute's start, so a run of 75 ms batches stays inside it.
  private let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)

  /// An OpenCode ID minted at `date`: 12 hex digits of `ms × 4096`, then 14 characters.
  private func id(at date: Date, _ salt: Int) -> String {
    let value = (UInt64(date.timeIntervalSince1970 * 1000) &* 0x1000 &+ UInt64(salt % 0x1000)) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + String(format: "%014d", salt)
  }

  /// `turns` turns, two hours apart (each prompt stamped): a prompt, four
  /// tools and a reply.
  private func history(turns: Int) -> [OpenCodeTranscriptItem] {
    (0..<turns).flatMap { turn -> [OpenCodeTranscriptItem] in
      let time = start.addingTimeInterval(-Double(turns - turn) * 2 * 3600)
      let prompt = id(at: time, turn * 2)
      let answer = id(at: time.addingTimeInterval(5), turn * 2 + 1)
      let tools: [OpenCodeTranscriptItem] = (0..<4).map { index in
        .tool(id: "\(answer)-tool-t\(index)", call: OpenCodeToolCall(
          callID: "t\(index)", messageID: answer, name: "read", status: .completed,
          input: .object([:]), output: [], error: nil, metadata: [:]
        ))
      }
      return [.userText(id: prompt, text: "Prompt \(turn)")] + tools
        + [.assistantMarkdown(id: "\(answer)-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(turn)"))]
    }
  }

  private func makeStore(_ items: [OpenCodeTranscriptItem]) -> StoreOf<SessionFeature> {
    var state = SessionFeature.State(server: server, session: session, cachedItems: items, isRunning: true)
    state.hasRenderedFirstContentFrame = true
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    return withDependencies {
      $0.continuousClock = TestClock()
      $0.date.now = start
    } operation: {
      Store(initialState: state) { SessionFeature() }
    }
  }

  private func transcript(_ store: StoreOf<SessionFeature>) -> SessionTranscriptView {
    SessionTranscriptView(
      store: store, scrollEdgeBridge: SessionScrollEdgeBridge(),
      dismissKeyboard: {}, onPreviewImage: { _ in }, onOpenFile: { _ in }, top: .init()
    )
  }

  private func batch(_ events: OpenCodeLiveContentEvent...) -> SessionFeature.Action {
    .contentBatch(sessionID: session.id, events: events)
  }

  /// 6,000 rows: 40 batches of a streaming reply, then 40 of a tool's input.
  /// Each batch reads a row or two at the window's edge; nothing
  /// rebuilds the stamps or the window, and a reply's batch rebuilds no
  /// entries. What's drawn matches a cold build of the same rows.
  @Test func streamingIntoASixThousandRowSessionReadsTheWindowNotEveryRow() {
    let store = makeStore(history(turns: 1000))
    let view = transcript(store)
    let cache = SessionTranscriptView.ProjectionCache()
    let live = id(at: start, 9999)
    var now = start
    func project() -> TranscriptListViewController.Configuration {
      now += 0.075
      return view.configuration(using: cache, at: now.timeIntervalSinceReferenceDate)
    }
    func counting(_ body: () -> Void) -> Int {
      let tally = NewMessagesMark.Tally()
      TranscriptScan.$tally.withValue(tally) { body() }
      return tally.count
    }
    #expect(store.items.count == 6000)

    // The reply's row arrives: one rebuild of each stage.
    store.send(batch(.textStarted(messageID: live, ordinal: 0), .textDelta(messageID: live, ordinal: 0, delta: "Hello")))
    _ = project()
    let afterRow = (window: cache.windowBuilds, entries: cache.entryBuilds, stamps: cache.stampBuilds)
    let replyRows = counting {
      for _ in 0..<40 {
        store.send(batch(.textDelta(messageID: live, ordinal: 0, delta: " more words")))
        _ = project()
      }
    }
    #expect(replyRows <= 40 * 2, "Read \(replyRows) rows over 40 reply batches of 6,000 rows")
    #expect(cache.windowBuilds == afterRow.window)
    #expect(cache.entryBuilds == afterRow.entries, "A reply's batch only replaces its own entry")
    #expect(cache.stampBuilds == afterRow.stamps)

    // A tool starts (one rebuild), then its input streams: the window's
    // entries rebuild per batch, but the window and stamps hold.
    store.send(batch(.toolInputStarted(messageID: live, toolID: "edit", name: "edit")))
    _ = project()
    let afterTool = (window: cache.windowBuilds, stamps: cache.stampBuilds)
    let toolRows = counting {
      for _ in 0..<40 {
        store.send(batch(.toolInputDelta(messageID: live, toolID: "edit", delta: "x")))
        _ = project()
      }
    }
    #expect(toolRows <= 40 * 2, "Read \(toolRows) rows over 40 tool batches of 6,000 rows")
    #expect(cache.windowBuilds == afterTool.window)
    #expect(cache.stampBuilds == afterTool.stamps)

    // The same rows built cold.
    let config = view.configuration(using: cache, at: now.timeIntervalSinceReferenceDate)
    let cold = view.configuration(using: SessionTranscriptView.ProjectionCache(), at: now.timeIntervalSinceReferenceDate)
    #expect(config.entries == cold.entries)
    #expect(config.entries.contains { TranscriptTimeStamps.isStamp($0) }, "The window keeps its stamps")

    // Without a revision every row above the last is compared: the count
    // above would catch the projection going back to that.
    let compared = counting {
      let rows = SessionTranscriptView.ProjectionCache.Rows(items: store.items)
      _ = rows.prefixMatches(.init(items: store.items))
    }
    #expect(compared == store.items.count - 1)
  }

  /// A new minute rebuilds the stamps once; seconds don't.
  @Test func stampsRebuildOnTheMinuteNotTheSecond() {
    let store = makeStore(history(turns: 50))
    let view = transcript(store)
    let cache = SessionTranscriptView.ProjectionCache()
    let live = id(at: start, 9999)
    store.send(batch(.textStarted(messageID: live, ordinal: 0), .textDelta(messageID: live, ordinal: 0, delta: "Hello")))
    _ = view.configuration(using: cache, at: start.timeIntervalSinceReferenceDate)
    let built = cache.stampBuilds
    // Over 70 s, a batch a second.
    for second in 1...70 {
      store.send(batch(.textDelta(messageID: live, ordinal: 0, delta: " word")))
      _ = view.configuration(using: cache, at: start.addingTimeInterval(Double(second)).timeIntervalSinceReferenceDate)
    }
    #expect(cache.stampBuilds == built + 1)
  }

  /// Whether `action` tells the transcript, or anything showing the
  /// session's family or its requests, that something changed.
  private func invalidates(_ store: StoreOf<SessionFeature>, _ action: SessionFeature.Action) -> Bool {
    let view = transcript(store)
    let cache = SessionTranscriptView.ProjectionCache()
    let changed = LockIsolated(false)
    withObservationTracking {
      _ = view.configuration(using: cache)
      _ = store.familySessions
      _ = store.requestDock
      _ = store.session
      _ = store.viewedIdle
    } onChange: {
      changed.setValue(true)
    }
    store.send(action)
    return changed.value
  }

  /// Reasoning streams no row; an empty poll, an unchanged view receipt
  /// and a settled session re-read change nothing on screen. None of them
  /// redraws, and the empty inbox poll reads no row.
  @Test func batchesAndPollsThatChangeNothingRedrawNothing() {
    let store = makeStore(history(turns: 100))
    let live = id(at: start, 9999)
    // Settle what the first batch of a run writes.
    store.send(batch(.reasoningStarted(messageID: live, ordinal: 0)))
    store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    store.send(.viewAcknowledged(sessionID: session.id, idle: 50))

    for _ in 0..<10 {
      #expect(!invalidates(store, batch(.reasoningDelta(messageID: live, ordinal: 0))))
    }
    #expect(!invalidates(store, .pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))))
    #expect(!invalidates(store, .viewAcknowledged(sessionID: session.id, idle: 50)))
    let tally = NewMessagesMark.Tally()
    let inbox = TranscriptScan.$tally.withValue(tally) {
      invalidates(store, .pendingInputsResponse(sessionID: session.id, []))
    }
    #expect(!inbox)
    #expect(tally.count == 0, "An empty inbox poll read \(tally.count) rows")
    var settled = store.state
    settled.updateObservedSession(session)
    #expect(settled.familySessions == store.familySessions)

    // A text batch does redraw: the tracking above sees real changes.
    #expect(invalidates(store, batch(
      .textStarted(messageID: live, ordinal: 0), .textDelta(messageID: live, ordinal: 0, delta: "Answer")
    )))
  }

  /// A settlement's re-read of an unchanged session leaves the family alone.
  @Test func anUnchangedSessionReadLeavesTheFamilyUntouched() {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    let changed = LockIsolated(false)
    withObservationTracking { _ = state.familySessions } onChange: { changed.setValue(true) }
    state.updateObservedSession(session)
    #expect(!changed.value)
    var renamed = session
    renamed.title = "Renamed"
    state.updateObservedSession(renamed)
    #expect(changed.value)
    #expect(state.familySessions == [renamed])
  }
}
