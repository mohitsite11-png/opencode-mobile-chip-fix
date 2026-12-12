import Dependencies
import Foundation
import Testing
@testable import OpenCode

/// Call Memory (experimental `voiceCallMemory`): what a call starts knowing
/// of earlier calls, and `recall_calls`' search over them.
struct VoiceCallMemoryTests {
  let now = Date(timeIntervalSince1970: 1_000_000)

  func record(minutesAgo: Double, title: String? = nil, log: [String], tail: [String] = []) -> VoiceTranscriptRecord {
    VoiceTranscriptRecord(endedAt: now.addingTimeInterval(-minutesAgo * 60), tail: tail, log: log, title: title)
  }

  @Test func aCallBackSoonCarriesOnFromBothSidesOfTheLastCall() throws {
    let log = (1...14).map { $0.isMultiple(of: 2) ? "assistant: reply \($0)" : "user: ask \($0)" }
    let recall = VoiceCallMemory.recall(records: ["srv:a": record(minutesAgo: 12, log: log)], serverID: "srv", key: "srv:a", now: now)
    let last = try #require(recall.lastCall)
    #expect(last.resumes)
    #expect(last.minutesAgo == 12)
    #expect(last.lines == Array(log.suffix(VoiceCallMemory.resumeTurns)))
    #expect(VoiceCallMemory.openingNotice(recall)?.contains("12 minutes ago") == true)
  }

  @Test func anOlderCallLeavesOnlyWhatTheUserSaidLast() throws {
    let log = ["user: fix the routing bug", "assistant: on it", "user: and ping Ryan", "assistant: sent"]
    let recall = VoiceCallMemory.recall(records: ["srv:a": record(minutesAgo: 3 * 60, log: log)], serverID: "srv", key: "srv:a", now: now)
    let last = try #require(recall.lastCall)
    #expect(!last.resumes)
    #expect(last.lines == ["user: and ping Ryan"])
    #expect(VoiceCallMemory.openingNotice(recall) == nil, "Only a call back soon opens by itself")
  }

  @Test func aRecordWithOnlyATailStillRemembersTheUser() {
    let recall = VoiceCallMemory.recall(records: ["srv:a": record(minutesAgo: 5, log: [], tail: ["user: check the deploy"])], serverID: "srv", key: "srv:a", now: now)
    #expect(recall.lastCall?.lines == ["user: check the deploy"])
  }

  @Test func otherSessionsAreThisServersNewestFirst() {
    let records = [
      "srv:a": record(minutesAgo: 1, title: "On screen", log: ["user: here"]),
      "srv:b": record(minutesAgo: 90, title: "Billing", log: ["user: refund flow", "assistant: ok"]),
      "srv:c": record(minutesAgo: 30, title: "Routing", log: ["user: shadow mode"]),
      "other:d": record(minutesAgo: 2, title: "Elsewhere", log: ["user: nope"]),
      "srv:e": record(minutesAgo: 10, title: "Silent", log: ["assistant: only me"]),
    ]
    let recall = VoiceCallMemory.recall(records: records, serverID: "srv", key: "srv:a", now: now)
    #expect(recall.otherSessions == [
      .init(title: "Routing", minutesAgo: 30, lastUserLine: "shadow mode"),
      .init(title: "Billing", minutesAgo: 90, lastUserLine: "refund flow"),
    ])
  }

  @Test func theSectionReplacesPreviousVoiceCallOnlyWithTheExperimentOn() {
    var context = VoiceInstructions.Context(
      sessionTitle: "Routing", directoryName: "infra", recentMessages: [],
      previousTail: ["user: earlier"], previousEndedAt: now, managesSessions: true
    )
    let off = VoiceInstructions.buildLive(context)
    #expect(off.contains("# Previous Voice Call"))
    #expect(!off.contains("# Call Memory"))

    context.memory = VoiceCallMemory.recall(records: ["srv:a": record(minutesAgo: 5, log: ["user: earlier", "assistant: sure"])], serverID: "srv", key: "srv:a", now: now)
    let on = VoiceInstructions.buildLive(context)
    #expect(on.contains("# Call Memory"))
    #expect(on.contains("assistant: sure"), "A call back carries both sides")
    #expect(on.contains("delegate it: the delegator can search them"))
    #expect(!on.contains("# Previous Voice Call"))
  }

  @Test func searchRanksSharedWordsThenTitleThenRecency() {
    let entries = [
      VoiceCallMemory.Entry(sessionID: "a", title: "Routing bot", endedAt: now.addingTimeInterval(-60), log: [
        "user: the routing bot keeps flapping", "assistant: checking", "user: lunch later",
      ]),
      VoiceCallMemory.Entry(sessionID: "b", title: "Billing", endedAt: now, log: [
        "user: flapping again in billing",
      ]),
    ]
    let hits = VoiceCallMemory.search(entries, query: "what did we say about the routing flapping", limit: 8)
    #expect(hits.map(\.line) == ["user: the routing bot keeps flapping", "user: flapping again in billing"])
    #expect(hits.first?.after == "assistant: checking")
    #expect(VoiceCallMemory.search(entries, query: "what did we talk about", limit: 8).isEmpty, "Only filler words")
  }

  @Test func searchNamesASessionByTitleAndListsEachLineOnce() {
    let shared = ["user: ship the logo"]
    let entries = [
      VoiceCallMemory.Entry(sessionID: "a", title: "Logo", endedAt: now, log: shared),
      VoiceCallMemory.Entry(sessionID: "b", title: "Other", endedAt: now.addingTimeInterval(-60), log: shared),
      VoiceCallMemory.Entry(sessionID: "c", title: "Billing refunds", endedAt: now, log: ["user: nothing here", "assistant: ok"]),
    ]
    #expect(VoiceCallMemory.search(entries, query: "logo", limit: 8).map(\.sessionID) == ["a"])
    let byTitle = VoiceCallMemory.search(entries, query: "refunds", limit: 8)
    #expect(byTitle.map(\.line) == ["user: nothing here"])
  }

  @Test func recallCallsIsInTheSchemaOnlyWithTheExperimentOn() {
    let names = { VoiceDelegator.tools.compactMap { $0["name"] as? String } }
    withDependencies { $0.experimentalFeatures = .testValue } operation: {
      #expect(!names().contains("recall_calls"))
    }
    withDependencies { $0.experimentalFeatures = .enabling([.voiceCallMemory]) } operation: {
      #expect(names().contains("recall_calls"))
    }
  }

  @Test func agesReadNaturally() {
    #expect(VoiceCallMemory.ago(0) == "under a minute ago")
    #expect(VoiceCallMemory.ago(25) == "25 minutes ago")
    #expect(VoiceCallMemory.ago(150) == "2 hours ago")
    #expect(VoiceCallMemory.ago(3 * 24 * 60) == "3 days ago")
  }
}
