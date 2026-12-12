import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import OpenCode

private func call(
  _ name: String,
  _ input: [String: OpenCodeJSONValue] = [:],
  status: OpenCodeToolCall.Status = .completed,
  startedAt: Date? = nil,
  completedAt: Date? = nil
) -> OpenCodeToolCall {
  OpenCodeToolCall(
    callID: UUID().uuidString, name: name, status: status, input: .object(input), output: [],
    error: status == .error ? "exit 101" : nil, metadata: [:], startedAt: startedAt, completedAt: completedAt
  )
}

private func tool(_ id: String, _ call: OpenCodeToolCall) -> OpenCodeTranscriptItem {
  .tool(id: id, call: call)
}

private func read(_ id: String, _ path: String, status: OpenCodeToolCall.Status = .completed) -> OpenCodeTranscriptItem {
  tool(id, call("read", ["path": .string(path)], status: status))
}

struct InlineRowsTests {
  @Test func consecutiveReadsMergeIntoOneRow() {
    let rows = InlineToolRow.rows([
      tool("t1", call("shell", ["command": .string("rg -l approvedChannels")])),
      read("r1", "~/.config"),
      read("r2", "~/code/chat-tools/README.md"),
      read("r3", "~/code"),
      tool("t2", call("shell", ["command": .string("cargo test --locked")])),
      read("r4", "src/main.rs"),
    ])
    #expect(rows.map(\.id) == ["t1", "r1", "t2", "r4"])
    #expect(rows[1].name == "Read")
    #expect(rows[1].detail == ".config, README.md, code")
    #expect(rows[1].memberIDs == ["r1", "r2", "r3"])
    #expect(rows[3].detail == "main.rs", "A lone read stays a plain row")
    #expect(rows[0].detailIsCommand && !rows[1].detailIsCommand, "Only commands are mono")
  }

  @Test func failedOrRunningReadsKeepTheirOwnRows() {
    let rows = InlineToolRow.rows([
      read("r1", "a.md"),
      read("r2", "missing.md", status: .error),
      read("r3", "b.md"),
      read("r4", "c.md", status: .running),
    ])
    #expect(rows.map(\.id) == ["r1", "r2", "r3", "r4"])
    #expect(rows[1].isFailed && !rows[1].isRunning)
    #expect(rows[3].isRunning && !rows[3].isFailed)
  }

  @Test func noticesStayInPlaceBetweenTools() {
    let rows = InlineToolRow.rows([
      read("r1", "a.md"),
      .notice(id: "n1", text: "Explore finished · Found the config", kind: .init(source: .subagent, outcome: .finished)),
      read("r2", "b.md"),
    ])
    #expect(rows.map(\.id) == ["r1", "n1", "r2"], "A notice breaks a run of reads")
    #expect(rows[1].name == "Explore finished")
    #expect(rows[1].detail == "Found the config")
  }

  @Test func executeNamesTheToolsItsScriptCalled() {
    let send = call("execute", ["code": .string("return await tools.slack.send({ channel: '#people-ops', text })")])
    #expect(InlineToolRow.detail(for: send) == "slack.send")
    let both = call("execute", ["code": .string("await tools[\"slack\"].search({}); return tools.slack.send({})")])
    #expect(InlineToolRow.detail(for: both) == "slack.search, slack.send")
  }

  @Test func executeNamesItsCatalogSearchNeverItsCode() {
    let namespace = call("execute", ["code": .string("return search({ namespace: 'slack', query: 'reply in thread' })")])
    #expect(InlineToolRow.detail(for: namespace) == "search slack")
    let query = call("execute", ["code": .string("return search({query: \"slack approved channels\"})")])
    #expect(InlineToolRow.detail(for: query) == "search “slack approved channels”")
    let plain = call("execute", ["code": .string("const x = 1 + 1\nreturn x")])
    #expect(InlineToolRow.detail(for: plain) == nil)
  }

  @Test func skillNamesTheSkill() {
    #expect(InlineToolRow.detail(for: call("skill", ["id": .string("chat-ops")])) == "chat-ops")
    #expect(InlineToolRow.detail(for: call("skill", ["name": .string("release-notes")])) == "release-notes")
    let rows = InlineToolRow.rows([tool("s1", call("skill", ["id": .string("chat-ops")]))])
    #expect(rows[0].name == "Skill" && rows[0].detail == "chat-ops")
  }

  @Test func questionDraftLosesTheStrayQuestionMark() {
    let draft = "Send this in her thread: \"Signed the contractor agreement and sent my new address to Payroll yesterday.\"?"
    #expect(InlineQuestion.quote(draft) == "Signed the contractor agreement and sent my new address to Payroll yesterday.")
    let curly = "Post this? “Thanks, everyone, for a great launch week!” ?"
    #expect(InlineQuestion.quote(curly) == "Thanks, everyone, for a great launch week!")
    #expect(InlineQuestion.quote("Which notes should go with the ETA?") == "Which notes should go with the ETA?")
    #expect(InlineQuestion.quote("Keep \"Tabs\" or \"Spaces\"?") == "Keep \"Tabs\" or \"Spaces\"?", "A short quote is part of the question")
  }

  @Test func questionListsOptionsWithYoursChosen() {
    let question = OpenCodeQuestion(question: "Send this in her thread: \"Signed the contractor agreement yesterday.\"?", header: "Reply to Maya")
    let lines = InlineQuestion.lines(
      questions: [question], options: [["Send it", "Edit first", "Don’t send"]],
      answers: [["Send it"]], dismissed: false, reason: nil
    )
    #expect(lines == [
      .init(text: "Signed the contractor agreement yesterday.", kind: .prompt),
      .init(text: "Send it", kind: .chosen),
      .init(text: "Edit first", kind: .unchosen),
      .init(text: "Don’t send", kind: .unchosen),
    ])
    let typed = InlineQuestion.lines(
      questions: [OpenCodeQuestion(question: "How should I sign off?", header: "Sign-off")],
      options: [["Thanks!", "Cheers"]], answers: [["Talk soon, Kit"]], dismissed: false, reason: nil
    )
    #expect(typed.last == .init(text: "“Talk soon, Kit”", kind: .chosen), "A typed answer follows the options, quoted")
    let dismissed = InlineQuestion.lines(
      questions: [OpenCodeQuestion(question: "Add a reminder?", header: "Payroll")],
      options: [["Add reminder", "Not now"]], answers: [], dismissed: true, reason: "Already on my list"
    )
    #expect(dismissed.map(\.kind) == [.prompt, .unchosen, .unchosen, .decision, .note])
  }

  @Test func optionsAlignWithTheDecodedQuestions() {
    let form = call("question", ["questions": .array([
      .object(["question": .string("Which channel?"), "header": .string("Channel"),
               "options": .array([.object(["label": .string("#people-ops")]), .object(["label": .string("#general")])])]),
      .object(["question": .string("  "), "options": .array([.object(["label": .string("Skipped")])])]),
      .object(["question": .string("Anything else?"), "header": .string("")]),
    ])])
    #expect(InlineQuestion.options(in: form) == [["#people-ops", "#general"], []])
    #expect(form.questions?.count == 2)
  }

  @Test func headerCountsToolsAndFailures() {
    let start = Date(timeIntervalSince1970: 1_000)
    let items: [OpenCodeTranscriptItem] = [
      tool("t1", call("shell", status: .completed, startedAt: start, completedAt: start.addingTimeInterval(20))),
      read("r1", "a.md"),
      .notice(id: "n1", text: "Shell finished", kind: .init(source: .shell, outcome: .finished)),
      tool("t2", call("shell", status: .completed, startedAt: start.addingTimeInterval(30), completedAt: start.addingTimeInterval(108))),
    ]
    let header = InlineToolGroupHeader(items)
    #expect(header.title == "Used 3 tools", "Notices don't count")
    #expect(header.failed == 0)
    #expect(header.spoken == "Used 3 tools", "No elapsed duration in the header")

    let failed = InlineToolGroupHeader(items + [tool("t3", call("shell", status: .error))])
    #expect(failed.title == "Used 4 tools")
    #expect(failed.failed == 1)
    #expect(failed.spoken == "Used 4 tools, 1 failed")

    #expect(InlineToolGroupHeader([tool("t1", call("shell", status: .running, startedAt: start))]).spoken == "Used 1 tool")
    #expect(InlineToolGroupHeader([read("r1", "a.md")]).title == "Used 1 tool")
    #expect(InlineToolGroupHeader([.notice(id: "n1", text: "Shell finished", kind: .init(source: .shell, outcome: .finished))]).title == "Shell finished")
  }

  @Test func declinedCallsAreNotFailures() {
    var denied = call("shell", status: .error)
    denied.errorType = "permission.rejected"
    let header = InlineToolGroupHeader([tool("t1", denied)])
    #expect(header.failed == 0)
    #expect(header.cue == "Denied")
    #expect(header.spoken == "Used 1 tool, Denied")
  }

  /// The row's edge layer can go mid-motion (its cell reused or scrolled
  /// away): the band then counts from the toggle and is settled, never
  /// replaying from now.
  @MainActor @Test func aLostEdgeCountsFromTheRequest() throws {
    let state = TranscriptDisclosureState()
    state.animateToggle = { _, _, _, toggle in
      toggle()
      let edge = CALayer()
      state.attachEdge(edge, from: 36, to: 205)
    }
    state.toggle(\.toolGroups, "group", in: "entry")
    let motion = try #require(state.motion("group"))
    #expect(motion.start == motion.requested, "No restart from now")
    #expect(motion.isSettled(at: motion.requested + 1))
    #expect(motion.reveal(at: motion.requested + 1) > 0.999)
  }
}
