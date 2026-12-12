import Foundation
import Testing
@testable import OpenCode

@Suite struct ModelSwitchRuleTests {
  private let opus = OpenCodeModelRef(id: "claude-opus", providerID: "anthropic")
  private let haiku = OpenCodeModelRef(id: "claude-haiku", providerID: "anthropic")
  private let models = [
    OpenCodeModel(modelID: "claude-opus", providerID: "anthropic", name: "Claude Opus", variants: ["low", "high", "xhigh"]),
    OpenCodeModel(modelID: "claude-haiku", providerID: "anthropic", name: "Claude Haiku"),
  ]

  private func ref(_ model: OpenCodeModelRef, _ variant: String?) -> OpenCodeModelRef {
    OpenCodeModelRef(id: model.id, providerID: model.providerID, variant: variant)
  }

  @Test func decodesTheServersModelSwitchedMessage() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[
      {"id":"msg_user","type":"user","text":"Think harder","time":{"created":3}},
      {"id":"msg_level","type":"model-switched","model":{"id":"claude-opus","providerID":"anthropic","variant":"high"},
       "previous":{"id":"claude-opus","providerID":"anthropic"},"time":{"created":2}},
      {"id":"msg_agent","type":"agent-switched","agent":"plan","previous":"build","time":{"created":1}},
      {"id":"msg_first","type":"model-switched","model":{"id":"claude-opus","providerID":"anthropic"},"time":{"created":0}}
    ]}
    """#.utf8))
    // Newest first on the wire; chronological here. An agent switch's
    // string `previous` neither decodes as a model nor fails the page.
    #expect(items == [
      .modelSwitch(id: "msg_first", model: opus),
      .modelSwitch(id: "msg_level", model: ref(opus, "high"), previous: opus),
      .userText(id: "msg_user", text: "Think harder"),
    ])
  }

  @Test func readsLikeTheDesktopDivider() {
    func label(_ model: OpenCodeModelRef, from previous: OpenCodeModelRef?, catalog: [OpenCodeModel]? = nil) -> String {
      let label = ModelSwitchLabel(model: model, previous: previous, name: (catalog ?? models).model(for: model)?.name)
      return [label.title, label.variant].compactMap { $0 }.joined(separator: " · ")
    }
    #expect(label(haiku, from: opus) == "Switched to Claude Haiku")
    #expect(label(ref(opus, "high"), from: haiku) == "Switched to Claude Opus · High")
    // A thinking level alone names the model it stays on.
    #expect(label(ref(opus, "xhigh"), from: ref(opus, "high")) == "Switched to Claude Opus · Extra High")
    // Back to the default level says so, rather than reading as no change.
    #expect(label(opus, from: ref(opus, "high")) == "Switched to Claude Opus · Default")
    #expect(label(ref(opus, "default"), from: ref(opus, "low")) == "Switched to Claude Opus · Default")
    // Another model at its default level needs no level.
    #expect(label(haiku, from: ref(opus, "high")) == "Switched to Claude Haiku")
    // Until the catalog loads (or for a model it lacks), the model's ID.
    #expect(label(ref(opus, "low"), from: nil, catalog: []) == "Switched to claude-opus · Low")
    #expect(label(ref(opus, ""), from: opus) == "Switched to Claude Opus")
    #expect(ModelSwitchLabel(model: ref(opus, "high"), previous: opus, name: "Claude Opus").accessibilityLabel
      == "Switched to Claude Opus, High thinking")
    #expect(ModelSwitchLabel(model: ref(opus, "none"), previous: opus, name: "Claude Opus").accessibilityLabel
      == "Switched to Claude Opus, thinking off")
  }

  @Test func showsWhereTheSwitchLandedAndEndsTheReplyBefore() {
    let entries = TranscriptEntry.build(from: [
      .userText(id: "u1", text: "First"),
      .assistantMarkdown(id: "a1", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer.")),
      .modelSwitch(id: "switch", model: ref(opus, "high"), previous: opus),
      .userText(id: "u2", text: "Second"),
      .assistantMarkdown(id: "a2", blocks: OpenCodeMarkdownBlock.blocks(from: "Again.")),
    ], models: models)
    // The first reply's copy button stays with it, above the rule.
    #expect(entries.map(\.id) == ["user-u1", "a1", "reply-end-a1", "switch", "user-u2", "a2", "reply-end-a2"])
    // The catalog's name rides on the row, so its arrival changes the row.
    #expect(entries[3] == .single(.modelSwitch(id: "switch", model: ref(opus, "high"), previous: opus, name: "Claude Opus")))
    #expect(entries[3].rowInsets.top == TranscriptMetrics.sectionHalf)
    #expect(entries[3].rowInsets.bottom == TranscriptMetrics.flowHalf)
  }

  @Test func aSwitchInsideARunningTurnLeavesItsReplyWhole() {
    let a1 = OpenCodeTranscriptItem.assistantMarkdown(id: "a1", blocks: OpenCodeMarkdownBlock.blocks(from: "Working on it."))
    let switched = OpenCodeTranscriptItem.modelSwitch(id: "switch", model: ref(opus, "high"), previous: opus)
    let u1 = OpenCodeTranscriptItem.userText(id: "u1", text: "Go")
    // A steering send applied a model while the reply runs; its message waits.
    #expect(TranscriptEntry.build(from: [u1, a1, switched], isRunning: true).map(\.id) == ["user-u1", "a1", "switch"])
    // The reply goes on below the rule: one copy button for the whole turn.
    let a2 = OpenCodeTranscriptItem.assistantMarkdown(id: "a2", blocks: OpenCodeMarkdownBlock.blocks(from: "Done."))
    #expect(TranscriptEntry.build(from: [u1, a1, switched, a2]).map(\.id) == ["user-u1", "a1", "switch", "a2", "reply-end-a2"])
    // Once the run ends with nothing after it, the reply ends above it.
    #expect(TranscriptEntry.build(from: [u1, a1, switched]).map(\.id) == ["user-u1", "a1", "reply-end-a1", "switch"])
  }

  @Test func aSessionsFirstModelIsNoSwitch() {
    // The phone creates a session, then applies its model: the server records
    // that as a switch from nothing, ahead of the first message.
    let first = OpenCodeTranscriptItem.modelSwitch(id: "first", model: opus)
    #expect(TranscriptEntry.build(from: [first, .userText(id: "u1", text: "Hi")]).map(\.id) == ["user-u1"])
    // A switch from a known model shows even before any message.
    let known = OpenCodeTranscriptItem.modelSwitch(id: "known", model: haiku, previous: opus)
    #expect(TranscriptEntry.build(from: [known, .userText(id: "u1", text: "Hi")]).map(\.id) == ["known", "user-u1"])
    // After a message, a session that never had a model switched from its default.
    let later = OpenCodeTranscriptItem.modelSwitch(id: "later", model: haiku)
    #expect(TranscriptEntry.build(from: [.userText(id: "u1", text: "Hi"), later]).map(\.id) == ["user-u1", "later"])
    // Judged on everything loaded, not the window on screen: a window that
    // starts after the session's first message still shows a later one.
    let all: [OpenCodeTranscriptItem] = [first, .userText(id: "u1", text: "Hi"), later, .userText(id: "u2", text: "Again")]
    let starts = TranscriptEntry.sessionStartModelIDs(in: all)
    #expect(starts == ["first"])
    // Only ahead of everything: a window that opens on a reply keeps its switch.
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "a0", blocks: OpenCodeMarkdownBlock.blocks(from: "Earlier."))
    #expect(TranscriptEntry.sessionStartModelIDs(in: [reply, later]).isEmpty)
    #expect(TranscriptEntry.build(from: Array(all.suffix(2)), sessionStartModels: starts).map(\.id) == ["later", "user-u2"])
  }

  @Test func persistsInTheTranscriptCache() throws {
    let item = OpenCodeTranscriptItem.modelSwitch(id: "switch", model: ref(opus, "high"), previous: haiku)
    let data = try JSONEncoder().encode(item)
    #expect(try JSONDecoder().decode(OpenCodeTranscriptItem.self, from: data) == item)
  }
}
