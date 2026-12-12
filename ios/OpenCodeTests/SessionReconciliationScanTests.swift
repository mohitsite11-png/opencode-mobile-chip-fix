import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A refresh, a settlement, an older page and a session switch work on the
/// rows they touch, not on every row of a long session. Each test counts the
/// rows walked (`TranscriptScan`) over an 800-row transcript.
@MainActor
struct SessionReconciliationScanTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_scan", title: "Scan", projectID: "p", directory: "/p", updatedAt: .distantPast)

  private func history(_ count: Int) -> [OpenCodeTranscriptItem] {
    (0..<count).map { .userText(id: "msg_\(String(format: "%04d", $0))", text: "Message \($0)") }
  }

  private func counting<T>(_ body: () throws -> T) rethrows -> (T, Int) {
    let tally = NewMessagesMark.Tally()
    let result = try TranscriptScan.$tally.withValue(tally) { try body() }
    return (result, tally.count)
  }

  /// A refresh while a reply streams keeps the streamed part (absent from
  /// REST) in place, linking only the window it overlaps.
  @Test func mergeWithAStreamedPartLinksOnlyTheWindow() {
    let older = history(800)
    let window = older.suffix(29) + [OpenCodeTranscriptItem.assistantMarkdown(id: "msg_live-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Settled"))]
    let streamed = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_live-text-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming"))
    let tail = OpenCodeTranscriptItem.userText(id: "msg_steer", text: "Steer")
    let existing = older + [window.last!, streamed, tail]
    let fetched = Array(window) + [tail]
    let (merged, linked) = counting {
      SessionFeature.mergeTranscript(fetched: fetched, into: existing, projectedMessageIDs: ["msg_live"])
    }
    #expect(merged.map(\.id) == older.map(\.id) + ["msg_live-text-0", "msg_live-text-1", "msg_steer"])
    #expect(linked <= 3 * (fetched.count + 2), "Linked \(linked) rows of \(existing.count)")
  }

  /// A window that doesn't overlap still places a held part, after the
  /// row it followed.
  @Test func mergeWithNoOverlapStillPlacesHeldParts() {
    let existing = history(5) + [.assistantMarkdown(id: "msg_live-text-0", blocks: [])]
    let fetched = [OpenCodeTranscriptItem.userText(id: "msg_new", text: "New")]
    let merged = SessionFeature.mergeTranscript(fetched: fetched, into: existing, projectedMessageIDs: ["msg_live"])
    #expect(merged.map(\.id) == history(5).map(\.id) + ["msg_live-text-0", "msg_new"])
  }

  /// A held part whose message has rows only above the window goes after
  /// them, above the window: the span links never drop it.
  @Test func mergePlacesAHeldPartAfterItsMessagesOlderRows() {
    let first = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_a-text-0", blocks: [])
    let other = OpenCodeTranscriptItem.userText(id: "msg_b", text: "B")
    let window = OpenCodeTranscriptItem.userText(id: "msg_w", text: "W")
    let held = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_a-text-1", blocks: [])
    let merged = SessionFeature.mergeTranscript(fetched: [window], into: [first, other, window, held], projectedMessageIDs: ["msg_a"])
    #expect(merged.map(\.id) == ["msg_a-text-0", "msg_a-text-1", "msg_b", "msg_w"])
  }

  /// The same newest window again reads only the rows up to the first
  /// older one, and the window's first row from the end.
  @Test func anUnchangedRefreshOfALongSessionScansAFewRows() async {
    let items = history(800)
    var state = SessionFeature.State(server: server, session: session, cachedItems: items)
    state.hasRenderedFirstContentFrame = true
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let tally = NewMessagesMark.Tally()
    await TranscriptScan.$tally.withValue(tally) {
      await store.send(.transcriptResponse(sessionID: session.id, .success(Array(items.suffix(30)))))
    }
    #expect(store.state.items == items)
    #expect(tally.count <= 40, "Scanned \(tally.count) rows of 800")
    await store.skipReceivedActions()
  }

  @Test func firstUnseenReadsOnlyTheTailAfterTheLastSeenRow() {
    let items = history(800) + (0..<3).map { .userText(id: "msg_new\($0)", text: "New") }
    let seen = Set(history(800).map(\.id))
    let (first, scanned) = counting { NewMessagesMark.firstUnseen(in: items, seen: seen, unread: false) }
    #expect(first == nil, "The reader's own messages never count")
    #expect(scanned <= 4)
    let reply = history(800) + [.assistantMarkdown(id: "msg_reply-text-0", blocks: [])]
    let (unseen, tailScan) = counting { NewMessagesMark.firstUnseen(in: reply, seen: seen) }
    #expect(unseen == "msg_reply-text-0")
    #expect(tailScan <= 2)
    // A viewed time alone, with nothing after it, marks nothing.
    #expect(NewMessagesMark.firstUnseen(in: reply, seen: [], viewedMilliseconds: Int64.max / 2) == nil)
  }

  /// Leaving a long session keeps the newest seen rows, enough to reopen
  /// it on the right divider, rather than a set of every row.
  @Test func switchSnapshotKeepsOnlyTheNewestSeenRows() throws {
    var state = SessionFeature.State(server: server, session: session, cachedItems: history(800))
    state.hasRenderedFirstContentFrame = true
    let snapshot = try #require(SessionFeature.SwitchSnapshot(state))
    #expect(snapshot.seenItemIDs.count == SessionFeature.SwitchSnapshot.seenTailLimit)
    #expect(snapshot.seenItemIDs.contains("msg_0799"))
    #expect(!snapshot.seenItemIDs.contains("msg_0000"))

    // Reopened on its newest window with a reply that arrived meanwhile.
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "msg_reply-text-0", blocks: [])
    var reopened = SessionFeature.State(server: server, session: session, cachedItems: Array(history(800).suffix(30)) + [reply])
    reopened.noteOpening(seen: snapshot.seenItemIDs)
    #expect(reopened.newMessages?.itemID == reply.id)
  }

  /// An older page lands above Home's cached newest rows and the divider:
  /// nothing Home keeps changed, so it isn't told.
  @Test func anOlderPageAboveTheNewestRowsIsNotPublished() async {
    let newest = Array(history(100).suffix(40))
    var state = SessionFeature.State(server: server, session: session, cachedItems: newest)
    state.hasRenderedFirstContentFrame = true
    state.earlierHistory = .loading(cursor: "c1", reachedLoadedItems: true)
    let page = OpenCodeTranscriptPage(items: Array(history(100).prefix(60)), next: "c2")
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: "c1", .success(page))) {
      $0.items = history(100)
      $0.earlierHistory = .paging(cursor: "c2")
      $0.earlierHistoryInsertionID = "msg_0000"
    }
  }

  /// A short session's page does reach Home's cached rows.
  @Test func anOlderPageUnderTheCachedRowsIsPublished() async {
    let newest = Array(history(20).suffix(10))
    var state = SessionFeature.State(server: server, session: session, cachedItems: newest)
    state.hasRenderedFirstContentFrame = true
    state.earlierHistory = .loading(cursor: "c1", reachedLoadedItems: true)
    let page = OpenCodeTranscriptPage(items: Array(history(20).prefix(10)), next: nil)
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.earlierHistoryResponse(sessionID: session.id, generation: 0, cursor: "c1", .success(page))) {
      $0.items = history(20)
      $0.earlierHistory = .exhausted
      $0.earlierHistoryInsertionID = "msg_0000"
    }
    await store.receive(\.acceptedTranscriptUpdated)
  }

  @Test func messageRowsMatchesWhatBelongsToTheMessage() {
    let rows = SessionFeature.MessageRows("msg_a")
    #expect(rows.contains(.userText(id: "msg_a", text: "")))
    #expect(rows.contains(.userImages(id: "msg_a-images", images: [])))
    #expect(!rows.contains(.userImages(id: "msg_ab-images", images: [])))
    #expect(rows.contains(.assistantMarkdown(id: "msg_a-text-0", blocks: [])))
    #expect(!rows.contains(.assistantMarkdown(id: "msg_ab-text-0", blocks: [])))
    let call = OpenCodeToolCall(callID: "c", messageID: "msg_a", name: "read", status: .completed, input: .null, output: [], error: nil, metadata: [:])
    #expect(rows.contains(.tool(id: "other", call: call)))
    #expect(SessionFeature.containsMessage("msg_a", in: history(50) + [.assistantMarkdown(id: "msg_a-text-0", blocks: [])]))
    #expect(!SessionFeature.containsMessage("msg_a", in: history(50)))
  }
}
