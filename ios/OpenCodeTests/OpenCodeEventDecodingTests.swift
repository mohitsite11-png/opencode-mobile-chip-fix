import Foundation
import Testing
@testable import OpenCode

struct OpenCodeEventDecodingTests {
  @Test func decodesSanitizedLiveSessionContract() throws {
    let lines = #"""
    {"type":"server.connected","data":{}}
    {"type":"session.step.started","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture"}}
    {"type":"session.text.started","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0}}
    {"type":"session.text.delta","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0,"delta":"Hel"}}
    {"type":"session.text.ended","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0,"text":"Hello"}}
    {"type":"session.reasoning.started","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0}}
    {"type":"session.reasoning.delta","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0,"delta":"Why"}}
    {"type":"session.reasoning.ended","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","ordinal":0,"text":"Why"}}
    {"type":"session.tool.input.started","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","name":"shell"}}
    {"type":"session.tool.input.delta","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","delta":"{}"}}
    {"type":"session.tool.input.ended","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","text":"{}"}}
    {"type":"session.tool.called","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","input":{},"executed":false}}
    {"type":"session.tool.progress","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","metadata":{"state":"running"}}}
    {"type":"session.tool.success","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","content":[{"type":"text","text":"done"}],"executed":false}}
    {"type":"session.tool.failed","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture","id":"tool_fixture","error":{"message":"failed"},"executed":false}}
    {"type":"session.step.streamed","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture"}}
    {"type":"session.step.ended","data":{"sessionID":"ses_fixture","assistantMessageID":"msg_fixture"}}
    {"type":"session.inbox.enqueued","data":{"sessionID":"ses_fixture","inboxID":"msg_input","item":{"type":"user"}}}
    {"type":"session.inbox.delivered","data":{"sessionID":"ses_fixture","inboxID":"msg_input"}}
    """#.split(separator: "\n")

    let events = try lines.compactMap { try OpenCodeClient.decodeStreamFrame(Data($0.utf8), decoder: JSONDecoder()) }
    #expect(events.count == lines.count)
    #expect(events.first == .connected)
    #expect(events.contains { if case .inputEnqueued(sessionID: "ses_fixture", input: _) = $0 { true } else { false } })
    let content = events.flatMap { event -> [OpenCodeLiveContentEvent] in
      guard case let .contentBatch(_, values) = event else { return [] }
      return values
    }
    #expect(content.count == 16)
    #expect(content.contains(.textEnded(messageID: "msg_fixture", ordinal: 0, text: "Hello")))
    #expect(content.contains(.toolSucceeded(messageID: "msg_fixture", toolID: "tool_fixture", output: ["done"], metadata: [:])))
  }

  /// V2's `session.created`, `session.forked` and `session.viewed` frames
  /// (packages/schema/src/session-event.ts), as `GET /api/event` sends them.
  @Test func sessionLifecycleFramesCarryAncestryAndTheViewedWatermark() throws {
    let decoder = JSONDecoder()
    func decode(_ frame: String) throws -> OpenCodeServerEvent? {
      try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: decoder)
    }
    #expect(try decode(#"{"type":"session.created","data":{"sessionID":"ses_child","projectID":"p","location":{"directory":"/p"},"parentID":"ses_root","slug":"s","version":"2"}}"#)
      == .sessionCreated(sessionID: "ses_child", parentID: "ses_root"))
    #expect(try decode(#"{"type":"session.created","data":{"sessionID":"ses_root","projectID":"p","location":{"directory":"/p"},"slug":"s","version":"2"}}"#)
      == .sessionCreated(sessionID: "ses_root", parentID: nil))
    // A fork is a new root: its parentID is the session it was copied from.
    #expect(try decode(#"{"type":"session.forked","data":{"sessionID":"ses_fork","parentID":"ses_source","boundary":{"type":"through","messageID":"msg_1"}}}"#)
      == .sessionCreated(sessionID: "ses_fork", parentID: nil))
    #expect(try decode(#"{"type":"session.viewed","data":{"sessionID":"ses_root","idle":1789440123456}}"#)
      == .sessionViewChanged(sessionID: "ses_root", idle: 1789440123456))
    #expect(try decode(#"{"type":"session.viewed","data":{"sessionID":"ses_root"}}"#) == nil)
    #expect(try decode(#"{"type":"session.archived","data":{"sessionID":"ses_root"}}"#)
      == .sessionArchiveChanged(sessionID: "ses_root", isArchived: true))
    #expect(try decode(#"{"type":"session.unarchived","data":{"sessionID":"ses_root"}}"#)
      == .sessionArchiveChanged(sessionID: "ses_root", isArchived: false))
  }

  /// `session.moved` (Move to, or the server reviving a session whose folder
  /// is gone) carries where the session lives now.
  @Test func sessionMovedFramesCarryTheNewFolder() throws {
    let decoder = JSONDecoder()
    func decode(_ frame: String) throws -> OpenCodeServerEvent? {
      try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: decoder)
    }
    #expect(try decode(#"{"type":"session.moved","data":{"sessionID":"ses_1","location":{"directory":"/work/repo","workspaceID":"w"},"projectID":"p"}}"#)
      == .sessionMoved(sessionID: "ses_1", directory: "/work/repo"))
    // Without a folder it still settles the session's messages from REST.
    #expect(try decode(#"{"type":"session.moved","data":{"sessionID":"ses_1","location":{},"projectID":"p"}}"#)
      == .messageInvalidated(sessionID: "ses_1"))
    // Another event's odd location never spoils its payload.
    #expect(try decode(#"{"type":"session.renamed","data":{"sessionID":"ses_1","title":"T","location":"/p"}}"#)
      == .sessionRenamed(sessionID: "ses_1", title: "T"))
  }

  /// `model.updated`, `provider.updated` and `agent.updated` carry no payload
  /// (packages/schema/src/model.ts): the catalog and its folder, from the
  /// event's own `location`, are all they say.
  @Test func catalogFramesNameTheCatalogAndItsFolder() throws {
    let decoder = JSONDecoder()
    func decode(_ frame: String) throws -> OpenCodeServerEvent? {
      try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: decoder)
    }
    #expect(try decode(#"{"id":"evt_1","created":1,"type":"model.updated","location":{"directory":"/work/repo"},"data":{}}"#)
      == .catalogChanged(.models, directory: "/work/repo"))
    #expect(try decode(#"{"id":"evt_2","created":1,"type":"provider.updated","location":{"directory":"/work/repo","workspaceID":"w"},"data":{}}"#)
      == .catalogChanged(.models, directory: "/work/repo"))
    #expect(try decode(#"{"id":"evt_3","created":1,"type":"agent.updated","location":{"directory":"/work/repo"},"data":{}}"#)
      == .catalogChanged(.agents, directory: "/work/repo"))
    // No location, or one the app can't read, is unscoped.
    #expect(try decode(#"{"type":"model.updated","data":{}}"#) == .catalogChanged(.models, directory: nil))
    #expect(try decode(#"{"type":"model.updated","location":"/p","data":{}}"#) == .catalogChanged(.models, directory: nil))
  }

  @Test func shellLifecycleFramesNameTheOwnerAndEnd() throws {
    let decoder = JSONDecoder()
    let created = #"{"type":"shell.created","location":{"directory":"/repo"},"data":{"info":{"id":"sh_1","status":"running","command":"bun dev\n--port 3000","cwd":"/repo","shell":"/bin/zsh","file":"/tmp/sh_1.out","pid":4,"metadata":{"sessionID":"ses_1"},"time":{"started":1}}}}"#
    let user = #"{"type":"shell.created","data":{"info":{"id":"sh_2","status":"running","command":"ls","cwd":"/repo","shell":"/bin/zsh","file":"/tmp/sh_2.out","metadata":{"sessionID":"ses_1","background":true},"time":{"started":1}}}}"#
    let started = try OpenCodeClient.decodeStreamFrame(Data(created.utf8), decoder: decoder)
    #expect(started == .shellStarted(OpenCodeShell(
      id: "sh_1", command: "bun dev\n--port 3000", sessionID: "ses_1", startedAt: Date(timeIntervalSince1970: 0.001)
    )))
    if case let .shellStarted(shell)? = started { #expect(shell.title == "bun dev") }
    #expect(try OpenCodeClient.decodeStreamFrame(Data(user.utf8), decoder: decoder)
      == .shellStarted(OpenCodeShell(
        id: "sh_2", command: "ls", sessionID: "ses_1", isUserCommand: true, startedAt: Date(timeIntervalSince1970: 0.001)
      )))
    for type in ["shell.exited", "shell.deleted"] {
      let frame = #"{"type":"\#(type)","location":{"directory":"/repo"},"data":{"id":"sh_1","exit":0,"status":"exited"}}"#
      #expect(try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: decoder) == .shellEnded(shellID: "sh_1"))
    }
  }

  @Test func streamFramesDecodeOnceAndThrowOnServerFailure() throws {
    let decoder = JSONDecoder()
    // The bytes after `data:` keep their leading space; JSON tolerates it.
    let frame = Data(#" {"type":"session.text.delta","data":{"sessionID":"s","assistantMessageID":"m","ordinal":0,"delta":"Hi"}}"#.utf8)
    #expect(try OpenCodeClient.decodeStreamFrame(frame, decoder: decoder)
      == .contentBatch(sessionID: "s", events: [.textDelta(messageID: "m", ordinal: 0, delta: "Hi")]))
    #expect(try OpenCodeClient.decodeStreamFrame(Data(#"{"type":"unknown.event"}"#.utf8), decoder: decoder) == nil)
    #expect(try OpenCodeClient.decodeStreamFrame(Data("not json".utf8), decoder: decoder) == nil)

    let failure = OpenCodeClientError(message: "The event stream reported a server failure.")
    for frame in [#"{"_tag":"Die","cause":{}}"#, #"{"type":"server.connected","_tag":"Fail"}"#] {
      #expect(throws: failure) { try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: decoder) }
    }
  }

  /// A tool's live payloads are bounded as REST bounds them: 220 KB of shell
  /// output doesn't cross to the main thread, and the settled read of the
  /// same call matches the live row instead of replacing it.
  @Test func liveToolPayloadsAreBoundedLikeTheSettledRead() throws {
    let big = String(repeating: "0123456789\n", count: 20_000)
    let state: [String: Any] = [
      "status": "completed", "input": ["command": big],
      "content": [["type": "text", "text": big]], "metadata": ["diff": big, "title": "ok"],
    ]
    func live(_ type: String, _ data: [String: Any]) throws -> OpenCodeLiveContentEvent? {
      let frame = try JSONSerialization.data(withJSONObject: [
        "type": type, "data": data.merging(["sessionID": "s", "assistantMessageID": "m", "id": "t"]) { a, _ in a },
      ])
      guard case let .contentBatch(_, events)? = try OpenCodeClient.decodeStreamFrame(frame, decoder: JSONDecoder()) else { return nil }
      return events.first
    }
    let page = try OpenCodeClient.decodeTranscriptPage(JSONSerialization.data(withJSONObject: ["data": [[
      "id": "m", "type": "assistant", "content": [["type": "tool", "id": "t", "name": "shell", "state": state]],
    ]]]))
    guard case let .tool(_, settled)? = page.items.first,
          case let .toolSucceeded(_, _, output, metadata)? = try live("session.tool.success", ["content": state["content"]!, "metadata": state["metadata"]!]),
          case let .toolCalled(_, _, input)? = try live("session.tool.called", ["input": state["input"]!]),
          case let .toolInputEnded(_, _, text)? = try live("session.tool.input.ended", ["text": big])
    else {
      Issue.record("Expected a settled tool row and its live events")
      return
    }
    #expect(output == settled.output)
    #expect(metadata == settled.metadata)
    #expect(input == settled.input)
    #expect(metadata["title"] == .string("ok"))
    #expect(output.map(\.utf8.count) == [OpenCodeToolBounds.textLimit + "\n… output truncated".utf8.count])
    #expect(text.utf8.count == OpenCodeToolBounds.textLimit + "\n… output truncated".utf8.count)
  }

  /// Nothing shows reasoning's text, so its frames don't carry it.
  @Test func reasoningFramesDecodeWithoutTheirText() throws {
    let thinking = String(repeating: "hmm ", count: 10_000)
    for (type, key, event) in [
      ("session.reasoning.delta", "delta", OpenCodeLiveContentEvent.reasoningDelta(messageID: "m", ordinal: 2)),
      ("session.reasoning.ended", "text", .reasoningEnded(messageID: "m", ordinal: 2)),
    ] {
      let frame = try JSONSerialization.data(withJSONObject: [
        "type": type, "data": ["sessionID": "s", "assistantMessageID": "m", "ordinal": 2, key: thinking],
      ])
      #expect(try OpenCodeClient.decodeStreamFrame(frame, decoder: JSONDecoder()) == .contentBatch(sessionID: "s", events: [event]))
    }
  }

  @Test func adjacentDeltasForOnePartCoalesceWithoutReordering() {
    var pending: [OpenCodeLiveContentEvent] = []
    pending.appendCoalescingDeltas([
      .textDelta(messageID: "m", ordinal: 0, delta: "Hel"),
      .textDelta(messageID: "m", ordinal: 0, delta: "lo"),
      .textDelta(messageID: "m", ordinal: 1, delta: "Other part"),
      .reasoningDelta(messageID: "m", ordinal: 0),
      .reasoningDelta(messageID: "m", ordinal: 0),
      .toolInputDelta(messageID: "m", toolID: "t", delta: "{\"a\""),
    ])
    pending.appendCoalescingDeltas([
      .toolInputDelta(messageID: "m", toolID: "t", delta: ":1}"),
      .toolInputDelta(messageID: "m", toolID: "u", delta: "{}"),
      .textDelta(messageID: "m", ordinal: 0, delta: "!"),
      .textEnded(messageID: "m", ordinal: 0, text: "Hello!"),
      .textDelta(messageID: "m", ordinal: 0, delta: "late"),
    ])

    #expect(pending == [
      .textDelta(messageID: "m", ordinal: 0, delta: "Hello"),
      .textDelta(messageID: "m", ordinal: 1, delta: "Other part"),
      .reasoningDelta(messageID: "m", ordinal: 0),
      .toolInputDelta(messageID: "m", toolID: "t", delta: "{\"a\":1}"),
      .toolInputDelta(messageID: "m", toolID: "u", delta: "{}"),
      .textDelta(messageID: "m", ordinal: 0, delta: "!"),
      .textEnded(messageID: "m", ordinal: 0, text: "Hello!"),
      .textDelta(messageID: "m", ordinal: 0, delta: "late"),
    ])
  }

  @Test func decodesInboxEvents() throws {
    for type in ["session.inbox.enqueued", "session.inbox.delivery.changed"] {
      let data = Data("{\"type\":\"\(type)\",\"data\":{\"sessionID\":\"ses_fixture\"}}".utf8)
      #expect(try OpenCodeClient.decodeStreamFrame(data, decoder: JSONDecoder()) == .inputEnqueued(sessionID: "ses_fixture", input: nil))
    }
    let cancelled = Data("{\"type\":\"session.inbox.cancelled\",\"data\":{\"sessionID\":\"ses_fixture\",\"inboxID\":\"msg_cancel\"}}".utf8)
    #expect(try OpenCodeClient.decodeStreamFrame(cancelled, decoder: JSONDecoder()) == .inputCancelled(sessionID: "ses_fixture", inputID: "msg_cancel"))
    for type in ["session.inbox.delivered"] {
      let data = Data("{\"type\":\"\(type)\",\"data\":{\"sessionID\":\"ses_fixture\",\"inboxID\":\"msg_input\"}}".utf8)
      #expect(try OpenCodeClient.decodeStreamFrame(data, decoder: JSONDecoder()) == .inputQueueChanged(sessionID: "ses_fixture", inputID: "msg_input"))
    }
  }

  /// A V2 server's `session.inbox.enqueued` frame (captured from an isolated
  /// server) carries the admitted message, so it shows without an inbox read.
  @Test func enqueuedEventCarriesTheAdmittedMessage() throws {
    let frame = #"{"id":"evt_1","created":1791607104311,"type":"session.inbox.enqueued","location":{"directory":"/tmp/demo"},"data":{"inboxID":"msg_ABC123","sessionID":"ses_demo","item":{"type":"user","payload":{"text":"hello there","metadata":{"displayText":"hi"}},"delivery":"queue"}},"durable":{"aggregateID":"ses_demo","seq":1,"version":1}}"#
    let event = try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: JSONDecoder())
    guard case let .inputEnqueued(sessionID, input?)? = event else {
      Issue.record("Expected an enqueued input, got \(String(describing: event))")
      return
    }
    #expect(sessionID == "ses_demo")
    #expect(input.id == "msg_ABC123")
    #expect(input.text == "hello there")
    #expect(input.delivery == .queue)

    // An item the app can't read leaves the event itself intact.
    let odd = #"{"type":"session.inbox.enqueued","data":{"inboxID":"msg_x","sessionID":"ses_demo","item":{"kind":42}}}"#
    #expect(try OpenCodeClient.decodeStreamFrame(Data(odd.utf8), decoder: JSONDecoder()) == .inputEnqueued(sessionID: "ses_demo", input: nil))
  }

  @Test func compactionLifecycleInvalidatesOnlyOnStartEndAndFailure() throws {
    let decoder = JSONDecoder()
    for type in ["session.compaction.started", "session.compaction.ended", "session.compaction.failed"] {
      let frame = Data(#"{"type":"\#(type)","data":{"sessionID":"ses_compact"}}"#.utf8)
      #expect(try OpenCodeClient.decodeStreamFrame(frame, decoder: decoder) == .messageInvalidated(sessionID: "ses_compact"))
    }
    #expect(try OpenCodeClient.decodeStreamFrame(
      Data(#"{"type":"session.compaction.delta","data":{"sessionID":"ses_compact","text":"Summary"}}"#.utf8), decoder: decoder
    ) == nil)
    // Catalog events' payloads are never read.
    for catalog in [
      #"{"type":"provider.updated","data":{"providers":[1,2,3]}}"#,
      #"{"type":"model.updated","data":{"models":[1,2,3]}}"#,
    ] {
      #expect(try OpenCodeClient.decodeStreamFrame(Data(catalog.utf8), decoder: decoder) == .catalogChanged(.models, directory: nil))
    }
    #expect(!OpenCodeLiveContentEvent.reasoningEnded(messageID: "m", ordinal: 0).isDurableBoundary)
    #expect(OpenCodeLiveContentEvent.textEnded(messageID: "m", ordinal: 0, text: "hello").isDurableBoundary)
  }
}
