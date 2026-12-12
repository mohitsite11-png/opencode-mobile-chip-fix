import Foundation
import Testing
@testable import OpenCode

@Suite struct TranscriptEntryTests {
#if DEBUG
  @Test func snapshotTraceDistinguishesFlickerFromNavigationAndOldHistory() {
    var trace = TranscriptSnapshotTrace()
    #expect(trace.record(sessionID: "s1", ids: ["text", "tool"], now: 0).reappeared.isEmpty)
    #expect(trace.record(sessionID: "s1", ids: ["text"], now: 1).vanished == ["tool"])
    #expect(trace.record(sessionID: "s1", ids: ["text", "tool"], now: 2).reappeared == ["tool"])
    _ = trace.record(sessionID: "s1", ids: ["text"], now: 3)
    #expect(trace.record(sessionID: "s1", ids: ["text", "tool"], now: 9).reappeared.isEmpty)
    #expect(trace.record(sessionID: "s2", ids: ["other"], now: 10).vanished.isEmpty)
  }
#endif

  @Test func completionNoticesCollapseWithToolsWithoutCrossingAnAnswer() {
    let notice = OpenCodeTranscriptItem.notice(id: "done", text: "Shell finished · Build app")
    let entries = TranscriptEntry.build(from: [
      tool("build", name: "shell"), notice, tool("read"),
      .assistantMarkdown(id: "answer", blocks: []),
      .notice(id: "later", text: "Subagent finished · Review"),
    ])
    #expect(entries.map(\.id) == ["group-build", "answer", "group-later"])
    #expect(entries[0].itemIDs == ["build", "done", "read"])
  }

  @Test func groupsConsecutiveUserAndToolItems() {
    let items: [OpenCodeTranscriptItem] = [
      .userImages(id: "text-images", images: []),
      .userText(id: "text", text: "Hello"),
      tool("read", name: "read"),
      tool("shell", name: "shell"),
      .assistantMarkdown(id: "answer", blocks: []),
    ]

    let entries = TranscriptEntry.build(from: items)

    #expect(entries.count == 3)
    #expect(entries[0].id == "user-text-images")
    #expect(entries[0].itemIDs == ["text-images", "text"])
    #expect(entries[1].id == "group-read")
    #expect(entries[1].itemIDs == ["read", "shell"])
    #expect(entries[2].id == "answer")
  }

  @Test func questionToolBreaksToolRuns() {
    let question = OpenCodeTranscriptItem.tool(
      id: "question",
      call: OpenCodeToolCall(
        callID: "call-question",
        name: "question",
        status: .completed,
        input: .object(["questions": .array([.object(["question": .string("Continue?")])])]),
        output: [],
        error: nil,
        metadata: [:]
      )
    )

    let entries = TranscriptEntry.build(from: [tool("one"), question, tool("two")])

    #expect(entries.map(\.id) == ["group-one", "question", "group-two"])
  }

  @Test func findsContainingEntry() {
    let entries = TranscriptEntry.build(from: [
      .userText(id: "first", text: "One"),
      .userText(id: "second", text: "Two"),
    ])

    #expect(TranscriptEntry.entryID(containing: "second", in: entries) == "user-second")
    #expect(TranscriptEntry.entryID(containing: "missing", in: entries) == nil)
  }

  @Test func adjacentPromptsKeepSeparateUserGroups() {
    let entries = TranscriptEntry.build(from: [
      .userText(id: "msg_first", text: "First"),
      .userText(id: "msg_second", text: "Second"),
      .userImages(id: "msg_third-images", images: []),
      .userText(id: "msg_third", text: "Third"),
    ])

    #expect(entries.map(\.id) == ["user-msg_first", "user-msg_second", "user-msg_third-images"])
    #expect(entries.last?.itemIDs == ["msg_third-images", "msg_third"])
  }

  @Test func identityPlanRetainsToolRowWhenLeadingMemberMoves() {
    let previous = TranscriptEntry.toolGroup(id: "tool-b", tools: [tool("tool-b"), tool("tool-c")])
    let grown = TranscriptEntry.toolGroup(id: "tool-a", tools: [tool("tool-a"), tool("tool-b"), tool("tool-c")])
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: [previous],
      previousQueued: [],
      previousEntryStableIDs: [previous.id: "stable-tools"],
      previousQueuedStableIDs: [:],
      entries: [grown],
      queued: []
    )

    #expect(plan.entryStableIDs[grown.id] == "stable-tools")
  }

  @Test func identityPlanResolvesGroupSplitAndMergeDeterministically() {
    let a = tool("a"), b = tool("b"), c = tool("c"), d = tool("d")
    let combined = TranscriptEntry.toolGroup(id: "a", tools: [a, b, c, d])
    let leading = TranscriptEntry.toolGroup(id: "a", tools: [a, b])
    let trailing = TranscriptEntry.toolGroup(id: "c", tools: [c, d])
    let split = TranscriptRowIdentityPlan.make(
      previousEntries: [combined],
      previousQueued: [],
      previousEntryStableIDs: [combined.id: "stable-combined"],
      previousQueuedStableIDs: [:],
      entries: [leading, trailing],
      queued: []
    )
    #expect(split.entryStableIDs[leading.id] == "stable-combined")
    #expect(split.entryStableIDs[trailing.id] == trailing.id)

    let merged = TranscriptRowIdentityPlan.make(
      previousEntries: [leading, trailing],
      previousQueued: [],
      previousEntryStableIDs: [leading.id: "stable-leading", trailing.id: "stable-trailing"],
      previousQueuedStableIDs: [:],
      entries: [combined],
      queued: []
    )
    #expect(merged.entryStableIDs[combined.id] == "stable-leading")
  }

  /// A notice shown after a read joins the read's group ahead of it once
  /// history has it, so the merged group is named for the notice. The read's
  /// row, on screen above, keeps its identity and reconfigures; the notice's
  /// own row is the one that leaves.
  @Test func identityPlanKeepsTheEarlierRowWhenAGroupTakesAnotherRowsName() {
    let read = tool("read"), notice = OpenCodeTranscriptItem.notice(id: "notice", text: "Shell finished · swift build")
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "text", blocks: OpenCodeMarkdownBlock.blocks(from: "Done."))
    let previous = TranscriptEntry.build(from: [read, text, notice], isRunning: true)
    #expect(previous.map(\.id) == ["group-read", "text", "group-notice"])
    let settled = TranscriptEntry.build(from: [notice, read, text])
    #expect(settled.map(\.id) == ["group-notice", "text", "reply-end-text"])
    let stable = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, "stable-\($0.id)") })
    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: previous,
      previousQueued: [],
      previousEntryStableIDs: stable,
      previousQueuedStableIDs: [:],
      entries: settled,
      queued: []
    )
    #expect(plan.entryStableIDs["group-notice"] == "stable-group-read", "The read's row keeps its identity")
    #expect(plan.entryStableIDs["text"] == "stable-text")
    #expect(!plan.entryStableIDs.values.contains("stable-group-notice"), "The notice's own row leaves")
  }

  /// Plans `entries` after `previous`, whose rows had `stable` identities.
  private func plan(
    _ previous: [TranscriptEntry], _ stable: [String: String], _ entries: [TranscriptEntry]
  ) -> TranscriptRowIdentityPlan {
    TranscriptRowIdentityPlan.make(
      previousEntries: previous, previousQueued: [], previousEntryStableIDs: stable,
      previousQueuedStableIDs: [:], entries: entries, queued: []
    )
  }

  private func group(_ members: OpenCodeTranscriptItem...) -> TranscriptEntry {
    .toolGroup(id: members[0].id, tools: members)
  }

  private func notice(_ id: String) -> OpenCodeTranscriptItem {
    .notice(id: id, text: "Shell finished · \(id)")
  }

  private func expectUnique(_ plan: TranscriptRowIdentityPlan, sourceLocation: SourceLocation = #_sourceLocation) {
    let ids = Array(plan.entryStableIDs.values)
    #expect(Set(ids).count == ids.count, "Duplicate stable IDs: \(plan.entryStableIDs)", sourceLocation: sourceLocation)
  }

  /// Members regroup so that one new row would fall back to an identity
  /// another row still holds: every row keeps a distinct identity.
  @Test func identityPlanNeverHandsOutATakenStableID() {
    let (a, b, c, d, e) = (tool("a"), tool("b"), tool("c"), tool("d"), tool("e"))
    let previous = [group(a, b, c), group(d, e)]
    let regrouped = plan(previous, ["group-a": "group-b", "group-d": "group-d"], [group(d), group(a, e), group(b, c)])
    expectUnique(regrouped)
    #expect(regrouped.entryStableIDs["group-a"] == "group-b", "The row that kept its first member keeps its identity")
    #expect(regrouped.entryStableIDs["group-d"] == "group-d")
    #expect(regrouped.entryStableIDs["group-b"] == "group-b#2", "A fresh identity, not one in use")
  }

  /// A notice merges into the read's group ahead of it, then they split
  /// again: the read keeps its identity throughout and no two rows share one.
  @Test func identityPlanSurvivesAMergeThenASplit() {
    let read = tool("read"), n = notice("n")
    let first = [group(read), group(n)]
    let merged = [group(n, read)]
    let step = plan(first, ["group-read": "group-read", "group-n": "group-n"], merged)
    expectUnique(step)
    #expect(step.entryStableIDs["group-n"] == "group-read")
    let split = plan(merged, step.entryStableIDs, [group(n), group(read)])
    expectUnique(split)
    #expect(split.entryStableIDs["group-read"] == "group-read", "Identity follows the read")
    #expect(split.entryStableIDs["group-n"] == "group-n")
  }

  /// Two notices ahead of the read in history: the read's row still keeps
  /// its identity; notices don't outvote its tool.
  @Test func identityPlanLetsToolsNotNoticesDecide() {
    let read = tool("read"), n1 = notice("n1"), n2 = notice("n2")
    let text = OpenCodeTranscriptItem.assistantMarkdown(id: "text", blocks: OpenCodeMarkdownBlock.blocks(from: "Done."))
    let previous = TranscriptEntry.build(from: [read, text, n1, n2], isRunning: true)
    let stable = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, "stable-\($0.id)") })
    let settled = plan(previous, stable, TranscriptEntry.build(from: [n1, n2, read, text]))
    expectUnique(settled)
    #expect(settled.entryStableIDs["group-n1"] == "stable-group-read")
    #expect(!settled.entryStableIDs.values.contains("stable-group-n1"))
  }

  /// A group that keeps its first member keeps its identity when a later
  /// row's members join it.
  @Test func identityPlanKeepsTheNameWhenLaterRowsJoin() {
    let read = tool("read"), n1 = notice("n1"), n2 = notice("n2")
    let notices = plan([group(read), group(n1, n2)], ["group-read": "s-read", "group-n1": "s-n1"], [group(read, n1, n2)])
    #expect(notices.entryStableIDs["group-read"] == "s-read")
    let (a, b, c) = (tool("a"), tool("b"), tool("c"))
    let tools = plan([group(a), group(b, c)], ["group-a": "s-a", "group-b": "s-b"], [group(a, b, c)])
    #expect(tools.entryStableIDs["group-a"] == "s-a")
  }

  @Test func tailIncludesTheReplyBehindItsActions() {
    let user = TranscriptEntry.single(.userText(id: "u", text: "Hi"))
    let reply = TranscriptEntry.single(.assistantMarkdown(id: "r", blocks: []))
    let end = TranscriptEntry.replyEnd(id: "reply-end-r", blocks: [])
    #expect(TranscriptEntry.tail(of: [user, reply, end]).map(\.id) == [end.id, reply.id])
    #expect(TranscriptEntry.tail(of: [user, reply]).map(\.id) == [reply.id])
    #expect(TranscriptEntry.tail(of: []).isEmpty)
  }

  @Test func queuedInputKeepsItsIdentityWhenEchoedThenPromoted() throws {
    let local = OpenCodeQueuedInput(input: OpenCodePendingInput(id: "msg_queued", text: "Steer here"))
    let inbox = OpenCodeQueuedInput(input: OpenCodePendingInput(id: "msg_queued", text: "Steer here"))
    let echoed = TranscriptRowIdentityPlan.make(
      previousEntries: [],
      previousQueued: [local],
      previousEntryStableIDs: [:],
      previousQueuedStableIDs: [local.id: local.id],
      entries: [],
      queued: [inbox]
    )

    #expect(echoed.queuedStableIDs[inbox.id] == local.id)
    #expect(echoed.promotedEntryIDs.isEmpty)
    #expect(echoed.supersededQueuedIDs.isEmpty)

    let entry = try #require(TranscriptEntry.build(from: [
      .userText(id: "msg_queued", text: "Steer here")
    ]).first)
    let promoted = TranscriptRowIdentityPlan.make(
      previousEntries: [],
      previousQueued: [inbox],
      previousEntryStableIDs: [:],
      previousQueuedStableIDs: echoed.queuedStableIDs,
      entries: [entry],
      queued: []
    )

    #expect(promoted.entryStableIDs[entry.id] == local.id)
    #expect(promoted.promotedEntryIDs == [entry.id])
    #expect(promoted.supersededQueuedIDs.isEmpty)
  }

  @Test func promotedEntrySupersedesAStaleInboxSnapshot() throws {
    let inbox = OpenCodeQueuedInput(input: OpenCodePendingInput(id: "msg_queued", text: "Steer here"))
    let entry = try #require(TranscriptEntry.build(from: [
      .userText(id: "msg_queued", text: "Steer here")
    ]).first)

    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: [],
      previousQueued: [inbox],
      previousEntryStableIDs: [:],
      previousQueuedStableIDs: [inbox.id: "local-queued"],
      entries: [entry],
      queued: [inbox]
    )

    #expect(plan.entryStableIDs[entry.id] == "local-queued")
    #expect(plan.queuedStableIDs[inbox.id] == "local-queued")
    #expect(plan.promotedEntryIDs == [entry.id])
    #expect(plan.supersededQueuedIDs == [inbox.id])

    let repeated = TranscriptRowIdentityPlan.make(
      previousEntries: [entry],
      previousQueued: [inbox],
      previousEntryStableIDs: plan.entryStableIDs,
      previousQueuedStableIDs: plan.queuedStableIDs,
      entries: [entry],
      queued: [inbox]
    )
    #expect(repeated.supersededQueuedIDs == [inbox.id])
  }

  /// A bubble already in the transcript (an idle send ahead of its echo)
  /// hides an inbox listing of the same message, in every later snapshot too.
  @Test func pendingRowNeverShowsBesideABubbleThatCameFirst() throws {
    let entry = try #require(TranscriptEntry.build(from: [.userText(id: "msg_sent", text: "Check it")]).first)
    let inbox = OpenCodeQueuedInput(input: OpenCodePendingInput(id: "msg_sent", text: "Check it", delivery: .steer))
    let listed = TranscriptRowIdentityPlan.make(
      previousEntries: [entry], previousQueued: [],
      previousEntryStableIDs: [entry.id: entry.id], previousQueuedStableIDs: [:],
      entries: [entry], queued: [inbox]
    )
    #expect(listed.supersededQueuedIDs == [inbox.id])
    #expect(listed.entryStableIDs[entry.id] == entry.id)
    let again = TranscriptRowIdentityPlan.make(
      previousEntries: [entry], previousQueued: [inbox],
      previousEntryStableIDs: listed.entryStableIDs, previousQueuedStableIDs: listed.queuedStableIDs,
      entries: [entry], queued: [inbox]
    )
    #expect(again.supersededQueuedIDs == [inbox.id])
  }

  @Test func identicalQueuedTextPromotesEachPromptExactlyOnce() {
    let first = OpenCodeQueuedInput(input: .init(id: "msg_first", text: "Again"))
    let second = OpenCodeQueuedInput(input: .init(id: "msg_second", text: "Again"))
    let entries = TranscriptEntry.build(from: [
      .userText(id: "msg_first", text: "Again"),
      .assistantMarkdown(id: "reply", blocks: []),
      .userText(id: "msg_second", text: "Again"),
    ])

    let plan = TranscriptRowIdentityPlan.make(
      previousEntries: [],
      previousQueued: [first, second],
      previousEntryStableIDs: [:],
      previousQueuedStableIDs: [first.id: first.id, second.id: second.id],
      entries: entries,
      queued: []
    )

    #expect(plan.promotedEntryIDs == ["user-msg_first", "user-msg_second"])
    #expect(plan.entryStableIDs["user-msg_first"] == "msg_first")
    #expect(plan.entryStableIDs["user-msg_second"] == "msg_second")
  }

  private func tool(_ id: String, name: String = "read") -> OpenCodeTranscriptItem {
    .tool(id: id, call: .test(callID: "call-\(id)", name: name))
  }
}

/// The transcript's window of loaded rows never starts partway through an
/// entry: a tool group or a send's rows show whole or not at all.
@MainActor
struct TranscriptWindowTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "", password: "")
  private func session() -> OpenCodeSession {
    .init(id: "ses_window", title: "Window", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
  }
  private func tool(_ id: String) -> OpenCodeTranscriptItem { .tool(id: id, call: .test(callID: "call-\(id)", name: "read")) }
  private func reply(_ id: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(id)"))
  }
  private func toolGroups(_ items: [OpenCodeTranscriptItem], isRunning: Bool = false) -> [[String]] {
    TranscriptEntry.build(from: items, isRunning: isRunning).compactMap {
      if case let .toolGroup(_, tools) = $0 { tools.map(\.id) } else { nil }
    }
  }
  private func replyEnds(_ items: [OpenCodeTranscriptItem], isRunning: Bool = false) -> [String] {
    TranscriptEntry.build(from: items, isRunning: isRunning).compactMap {
      if case .replyEnd = $0 { $0.id } else { nil }
    }
  }

  @Test func entryStartMovesBackToTheStartOfAToolGroupOrASend() {
    let items: [OpenCodeTranscriptItem] = [
      reply("r0"), tool("t0"), .notice(id: "n0", text: "Shell finished · Build"), tool("t1"),
      .userImages(id: "u1-images", images: []), .userText(id: "u1", text: "Look"), reply("r1"),
    ]
    #expect(TranscriptEntry.entryStart(at: 3, in: items) == 1)
    #expect(TranscriptEntry.entryStart(at: 2, in: items) == 1)
    #expect(TranscriptEntry.entryStart(at: 1, in: items) == 1)
    #expect(TranscriptEntry.entryStart(at: 5, in: items) == 4)
    #expect(TranscriptEntry.entryStart(at: 6, in: items) == 6)
    #expect(TranscriptEntry.entryStart(at: 0, in: items) == 0)
  }

  @Test func entryStartStopsAtWhatBreaksAGroup() {
    let question = OpenCodeTranscriptItem.tool(id: "q", call: OpenCodeToolCall(
      callID: "call-q", name: "question", status: .completed,
      input: .object(["questions": .array([.object(["question": .string("Continue?")])])]),
      output: [], error: nil, metadata: [:]
    ))
    let items: [OpenCodeTranscriptItem] = [
      tool("t0"), question, tool("t1"), tool("t2"),
      .userText(id: "u1", text: "One"), .userText(id: "u2", text: "Two"),
    ]
    #expect(TranscriptEntry.entryStart(at: 3, in: items) == 2)
    // Adjacent sends are separate entries.
    #expect(TranscriptEntry.entryStart(at: 5, in: items) == 5)
  }

  /// The FailedToolMix shape: a 19-tool group just past a 20-row window shows
  /// as one group of 19, never 18 with one left above.
  @Test func aGroupJustPastTheWindowShowsWhole() {
    let tools = (0..<19).map { tool("mix-\($0)") }
    let items = [.userText(id: "u", text: "Go")] + tools + [reply("r"), tool("one")]
    var state = SessionFeature.State(server: server, session: session(), cachedItems: items)
    state.visibleLimit = 20
    #expect(state.windowStart == 1)
    #expect(state.visibleItems.first?.id == "mix-0")
    #expect(toolGroups(state.visibleItems) == [tools.map(\.id), ["one"]])
    #expect(state.firstVisibleItemID == "mix-0")
  }

  /// A group the window has to cut hides whole once the tail moves past it,
  /// at every step between.
  @Test func aSlidingWindowNeverSplitsAGroup() {
    let tools = (0..<10).map { tool("t\($0)") }
    var items: [OpenCodeTranscriptItem] = [.userText(id: "u", text: "Go")] + tools
    var state = SessionFeature.State(server: server, session: session(), cachedItems: items)
    state.visibleLimit = 5
    for index in 0..<12 {
      items.append(reply("r\(index)"))
      state.items = items
      let groups = toolGroups(state.visibleItems)
      #expect(groups.isEmpty || groups == [tools.map(\.id)], "step \(index): \(groups)")
    }
  }

  /// OC-375/386: once drawn, rows arriving at the end keep the window's first
  /// row, and that row is a whole group's first.
  @Test func retainingTheRenderedStartKeepsTheGroupWhole() {
    let tools = (0..<10).map { tool("t\($0)") }
    let replies = (0..<15).map { reply("r\($0)") }
    var state = SessionFeature.State(server: server, session: session(), cachedItems: [.userText(id: "u", text: "Go")] + tools + replies)
    state.visibleLimit = 20
    state.hasRenderedFirstContentFrame = true
    #expect(state.visibleItems.first?.id == "t0")
    for index in 0..<8 {
      let previousFirstID = state.visibleItems.first?.id
      state.items.append(reply("late\(index)"))
      state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      #expect(state.visibleItems.first?.id == "t0", "after \(index + 1) arrivals")
      #expect(toolGroups(state.visibleItems) == [tools.map(\.id)])
    }
    #expect(replyEnds(state.visibleItems) == ["reply-end-late7"])
  }

  /// The WorkingLeaves shape: a row added and taken away again below the
  /// window's first row must not pull the reply above it into view, which
  /// would show that reply's end as new.
  @Test func aRowRemovedBelowTheStartNeverRevealsAnEarlierReplyEnd() {
    var items: [OpenCodeTranscriptItem] = [.userText(id: "u0", text: "Start")]
    for index in 1...12 { items += [.userText(id: "u\(index)", text: "Q\(index)"), reply("r\(index)")] }
    var state = SessionFeature.State(server: server, session: session(), cachedItems: items)
    state.visibleLimit = 20
    state.hasRenderedFirstContentFrame = true
    #expect(state.visibleItems.first?.id == "u3")
    let before = replyEnds(state.visibleItems)
    #expect(!before.contains("reply-end-r2"))

    var previousFirstID = state.visibleItems.first?.id
    state.items.append(.userText(id: "sent", text: "Check the run's end"))
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    previousFirstID = state.visibleItems.first?.id
    state.items.removeAll { $0.id == "sent" }
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    #expect(state.visibleItems.first?.id == "u3")
    previousFirstID = state.visibleItems.first?.id
    state.items += [.userText(id: "sent", text: "Check the run's end"), reply("streamed")]
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    #expect(state.visibleItems.first?.id == "u3")
    #expect(Set(replyEnds(state.visibleItems)).subtracting(before) == ["reply-end-streamed"])
  }

  /// Before the first frame nothing is retained: the window keeps its size,
  /// and moves past a group without splitting it.
  @Test func beforeTheFirstFrameTheWindowSlidesPastAGroupWhole() {
    let tools = (0..<4).map { tool("t\($0)") }
    var state = SessionFeature.State(server: server, session: session(), cachedItems: [.userText(id: "u", text: "Go")] + tools + [reply("r0")])
    state.visibleLimit = 4
    let previousFirstID = state.visibleItems.first?.id
    state.items += [reply("r1"), reply("r2")]
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    #expect(state.visibleItems.first?.id == "t0")
    state.items += [reply("r3"), reply("r4"), reply("r5")]
    #expect(state.visibleItems.map(\.id) == ["r2", "r3", "r4", "r5"])
  }
}

struct ReplyEndTests {
  private func reply(_ id: String, _ text: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: text))
  }

  private func replyEnds(_ entries: [TranscriptEntry]) -> [String] {
    entries.compactMap { if case let .replyEnd(_, blocks) = $0 { OpenCodeMarkdownBlock.markdown(from: blocks) } else { nil } }
  }

  @Test func eachFinishedReplyEndsWithItsWholeText() {
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Why?"),
      reply("a1", "First part."),
      .tool(id: "t1", call: .test(callID: "c1", name: "bash")),
      reply("a2", "Second part."),
      .userText(id: "u2", text: "And now?"),
      reply("a3", "Done."),
    ]
    let entries = TranscriptEntry.build(from: items)
    #expect(replyEnds(entries) == ["First part.\n\nSecond part.", "Done."])
    // The first reply's actions sit right before the next question.
    let index = entries.firstIndex { $0.id == "reply-end-a2" }
    #expect(index.map { entries[$0 + 1].userMessageID } == "u2")
  }

  @Test func aReplyStillRunningHasNoActionsYet() {
    let items: [OpenCodeTranscriptItem] = [.userText(id: "u1", text: "Why?"), reply("a1", "Working on it")]
    #expect(replyEnds(TranscriptEntry.build(from: items, isRunning: true)).isEmpty)
    #expect(replyEnds(TranscriptEntry.build(from: items, isRunning: false)) == ["Working on it"])
  }

  @Test func copiedRepliesKeepTheirMarkdown() {
    let source = """
    ## Fix

    The **order** of `rules` matters, see [docs](https://example.com).

    1. First
    2. Second
       - nested

    ```swift
    let x = 1
    ```

    | A | B |
    | --- | --- |
    | 1 | 2 |
    """
    let markdown = replyEnds(TranscriptEntry.build(from: [reply("a1", source)])).first
    #expect(markdown == """
    ## Fix

    The **order** of `rules` matters, see [docs](https://example.com).

    1. First
    2. Second
      - nested

    ```swift
    let x = 1
    ```

    | A | B |
    | --- | --- |
    | 1 | 2 |
    """)
  }
}

struct TaskListAndExecuteTests {
  @Test func taskItemsTakeTheirBoxAsTheMarker() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    - [ ] Book dinner
    - [x] Reply to Dmitriy
      - [X] nested done
    - plain bullet
    1. [ ] numbered stays numbered
    """)
    let markers = blocks.compactMap { block -> String? in
      if case let .listItem(marker, _, text) = block.kind { return "\(marker) \(String(text.characters))" }
      return nil
    }
    #expect(markers == ["[ ] Book dinner", "[x] Reply to Dmitriy", "[x] nested done", "• plain bullet"])
    #expect(OpenCodeMarkdownBlock.markdown(from: blocks) == "- [ ] Book dinner\n- [x] Reply to Dmitriy\n  - [x] nested done\n- plain bullet\n1. [ ] numbered stays numbered")
  }

  @Test func executeRowsNameTheToolsTheirScriptCalls() {
    let code = """
    const all = JSON.parse(await tools.slack.channels({}) || "[]")
    for (const id of all) await tools.slack.search({ query: "dinner" })
    await tools["browser-control"].status()
    await tools.slack.search({ query: "again" })
    devtools.open()
    """
    #expect(OpenCodeToolCall.calledTools(in: code) == ["slack.channels", "slack.search", "browser-control.status"])
    let call = OpenCodeToolCall.test(callID: "c", name: "execute", status: .running, input: .object(["code": .string(code)]))
    #expect(call.subtitle == "slack.channels, slack.search, browser-control.status")
    let plain = OpenCodeToolCall.test(callID: "c", name: "execute", status: .running, input: .object(["code": .string("return 1 + 1")]))
    #expect(plain.subtitle == "return 1 + 1")
  }
}
