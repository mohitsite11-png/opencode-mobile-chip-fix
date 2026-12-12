import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From a call log (Oct 25): asked for eye-tracking research, HOME started
/// a background subagent and replied that it had. The watch resolved on
/// that reply, so when the research landed two minutes and three unrelated
/// delegations later, nothing told the user until he asked twice. Work a
/// watched run starts in the background is watched too, and its result is
/// spoken once, at the next opening.
struct VoiceBackgroundResultTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let home = "ses_home"
  private let child = "ses_eye"
  private let started = "I've started the eye tracking research in the background."
  private let report = "macOS has no eye tracking; a webcam tracker is the realistic option."

  private var homeSession: OpenCodeSession {
    OpenCodeSession(id: home, title: "HOME", projectID: "p", directory: "/Users/kit/home", updatedAt: .distantPast)
  }

  @Test func backgroundWorkIsSpokenOnceWhenItLands() async {
    let work = VoiceBackgroundWork(sessionID: child, parentSessionID: home, description: "Eye tracking research")
    let eye = ReplyWatch.Prompt(promptID: "msg_eye", sessionID: home, title: "HOME", topic: "Research eye tracking for the Mac")
    let others = [
      ReplyWatch.Prompt(promptID: "msg_merge", sessionID: "ses_ios", title: "OpenCode iOS", topic: "Fix the merge conflicts"),
      ReplyWatch.Prompt(promptID: "msg_prune", sessionID: "ses_dots", title: "Dotfiles", topic: "Apply the prune"),
      ReplyWatch.Prompt(promptID: "msg_board", sessionID: "ses_board", title: "Board", topic: "Move OC-12 to Done"),
    ]
    let replies = [
      "msg_eye": started,
      "msg_merge": "Resolved both merge conflicts.",
      "msg_prune": "Removed the empty skill folders.",
      "msg_board": "OC-12 is Done.",
    ]
    let background = ReplyWatch.Prompt(work, title: "HOME", saidTurn: 0)
    let finished = AsyncStream.makeStream(of: Void.self)
    let announced = LockIsolated<[(promptIDs: [String], text: String)]>([])
    let clock = TestClock()

    var voice = VoiceFeature.State(server: server, session: homeSession)
    voice.phase = .live
    voice.usesDelegator = true
    voice.replyWatch.callPhase = .live
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitReply = { _, _, promptID in replies[promptID] }
      $0.voiceWork.backgroundWork = { [home] _, sessionID, promptID, _ in
        sessionID == home && promptID == "msg_eye" ? [work] : []
      }
      $0.voiceWork.awaitIdle = { [child] _, sessionID in
        #expect(sessionID == child)
        for await _ in finished.stream { return }
      }
      $0.voiceWork.backgroundReply = { [child, report] _, sessionID in sessionID == child ? report : nil }
      $0.voiceCall.announce = { _, promptIDs, text in announced.withValue { $0.append((promptIDs, text)) } }
    }

    // HOME replies that it started the work: that reply is spoken, and the
    // work it started in the background is watched in its own session.
    await store.send(.replyWatch(.sent([eye]))) { _ = $0.replyWatch.step(.sent([eye])) }
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_eye", reply: started))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_eye", reply: self.started))
    }
    await store.receive(.replyWatch(.sent([background]))) { _ = $0.replyWatch.step(.sent([background])) }
    #expect(store.state.replyWatch.isWatching(sessionID: child))
    #expect(!store.state.replyWatch.isWatching(sessionID: home))

    // The conversation moves on: three unrelated delegations finish.
    for (turn, prompt) in others.enumerated() {
      await store.send(.callEvent(.userTranscript(itemID: "u\(turn)", text: prompt.topic ?? "", final: true))) {
        _ = $0.tail.record(.user, prompt.topic ?? "", id: "u\(turn)")
        $0.replyWatch.noteUserActed()
        $0.captions.append(.init(id: "user-u\(turn)", role: .user, text: prompt.topic ?? ""))
      }
      await store.send(.replyWatch(.sent([prompt]))) { _ = $0.replyWatch.step(.sent([prompt])) }
      let reply = replies[prompt.promptID]
      await store.receive(.replyWatch(.waitSucceeded(promptID: prompt.promptID, reply: reply))) {
        _ = $0.replyWatch.step(.waitSucceeded(promptID: prompt.promptID, reply: reply))
      }
    }

    // The research lands while the voice is mid-request: it waits for that
    // request's answer, then speaks.
    await store.send(.replyWatch(.delegatorStarted(requestID: "r_status"))) {
      _ = $0.replyWatch.step(.delegatorStarted(requestID: "r_status"))
    }
    finished.continuation.yield()
    await store.receive(.replyWatch(.waitSucceeded(promptID: background.promptID, reply: report))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: background.promptID, reply: self.report))
    }
    #expect(store.state.replyWatch.deferredNotices.map(\.promptID) == [background.promptID])
    #expect(!announced.value.contains { $0.promptIDs == [background.promptID] }, "Held while the request runs")
    await store.send(.replyWatch(.delegatorFinished(requestID: "r_status", spoken: "OC-12 is Done."))) {
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "r_status", spoken: "OC-12 is Done."))
    }
    await store.finish()

    let spoken = announced.value.filter { $0.promptIDs == [background.promptID] }
    #expect(spoken.count == 1)
    let notice = ReplyWatch.Outcome.replied(report)
      .notice(for: "HOME", answering: ["Eye tracking research"], alreadyTold: nil, background: "Eye tracking research")
    #expect(spoken.first?.text == VoiceHandoff.earlierRequest(notice, topic: "Eye tracking research"))
    #expect(spoken.first?.text.contains(report) == true)
    #expect(announced.value.count == 5, "The started reply, three results, the research")
    #expect(store.state.replyWatch.watched.isEmpty)
    #expect(store.state.replyWatch.statusSummary(viewing: homeSession, draftDirectory: "/Users/kit/home")
      .contains("Background work “Eye tracking research” that \"HOME\" started (subagent session id \(child)): finished"))
    finished.continuation.finish()
  }

  nonisolated private func user(_ id: String) -> OpenCodeRunMessage {
    OpenCodeRunMessage(id: id, type: "user", text: "Research eye tracking")
  }

  nonisolated private func assistant(_ id: String, _ text: String = "", launching session: String? = nil) -> OpenCodeRunMessage {
    let launches = session.map { [OpenCodeRunMessage.Launch(sessionID: $0, description: "Eye tracking research")] } ?? []
    return OpenCodeRunMessage(id: id, type: "assistant", text: text, launches: launches)
  }

  nonisolated private func completion(_ id: String, of session: String) -> OpenCodeRunMessage {
    OpenCodeRunMessage(id: id, type: "synthetic", completedChildID: session)
  }

  /// Tool-only steps: a long run.
  nonisolated private func steps(_ prefix: String, _ count: Int) -> [OpenCodeRunMessage] {
    (0..<count).map { assistant("\(prefix)\($0)") }
  }

  /// Only background subagents the watched run started are followed: not
  /// one an earlier prompt started, nor one the next prompt did.
  @Test func backgroundLaunchesAreTheRunsOwn() {
    let messages = [
      user("msg_old"), assistant("a0", launching: "ses_prune"), assistant("a0t", "Started the prune."),
      user("msg_eye"), assistant("a1", launching: child), assistant("a1t", started),
      user("msg_next"), assistant("a2", launching: "ses_later"),
    ]
    let work = VoiceBackgroundWork(sessionID: child, parentSessionID: home, description: "Eye tracking research")
    #expect(VoiceWorkClient.pendingBackgroundWork(in: messages, of: home, afterPromptID: "msg_eye", reply: started) == [work])
    #expect(VoiceWorkClient.pendingBackgroundWork(in: messages, of: home, afterPromptID: "msg_missing", reply: started).isEmpty)
  }

  /// Sol's review: work counts as covered only when its completion landed
  /// before text of the reply the call read. One that finished after that
  /// reply, even in the moment before the search ran, is still news; so is
  /// one whose completion woke a later run of the session nobody read.
  @Test func onlyACompletionBeforeTheReadReplyCoversTheWork() {
    let work = VoiceBackgroundWork(sessionID: child, parentSessionID: home, description: "Eye tracking research")
    let finishedAfter = [user("msg_eye"), assistant("a1", launching: child), assistant("a1t", started), completion("s1", of: child)]
    #expect(VoiceWorkClient.pendingBackgroundWork(in: finishedAfter, of: home, afterPromptID: "msg_eye", reply: started) == [work])
    let wokeALaterRun = finishedAfter + [assistant("a2t", "The research is in: no eye tracking on macOS.")]
    #expect(VoiceWorkClient.pendingBackgroundWork(in: wokeALaterRun, of: home, afterPromptID: "msg_eye", reply: started) == [work])
    let finishedWithin = [user("msg_eye"), assistant("a1", launching: child), completion("s1", of: child), assistant("a1t", report)]
    #expect(VoiceWorkClient.pendingBackgroundWork(in: finishedWithin, of: home, afterPromptID: "msg_eye", reply: report).isEmpty)
    #expect(VoiceWorkClient.pendingBackgroundWork(in: finishedWithin, of: home, afterPromptID: "msg_eye", reply: nil) == [work], "No reply read covers nothing")
  }

  /// The run's prompt is past the first page: discovery pages back to it,
  /// and stops after `backgroundSearchPages` when it's gone.
  @Test func discoveryPagesBackToTheRunsPrompt() async throws {
    let reads = LockIsolated<[String?]>([])
    let pages: [String?: OpenCodeRunMessagesPage] = [
      nil: OpenCodeRunMessagesPage(messages: steps("n", 39) + [assistant("a1t", started)], next: "older"),
      "older": OpenCodeRunMessagesPage(messages: [user("msg_eye"), assistant("a1", launching: child)] + steps("o", 38), next: "oldest"),
    ]
    let found = try await withDependencies {
      $0.openCodeClient.runMessages = { _, _, cursor in
        reads.withValue { $0.append(cursor) }
        return pages[cursor] ?? OpenCodeRunMessagesPage(messages: steps(cursor ?? "x", 40), next: "\(cursor ?? "")+")
      }
    } operation: {
      try await VoiceWorkClient.live(VoiceWorkCoordinator()).backgroundWork(server, home, "msg_eye", started)
    }
    #expect(found.map(\.sessionID) == [child])
    #expect(reads.value == [nil, "older"])

    reads.setValue([])
    let gone = try await withDependencies {
      $0.openCodeClient.runMessages = { _, _, cursor in
        reads.withValue { $0.append(cursor) }
        return OpenCodeRunMessagesPage(messages: steps(cursor ?? "x", 40), next: "\(cursor ?? "")+")
      }
    } operation: {
      try await VoiceWorkClient.live(VoiceWorkCoordinator()).backgroundWork(server, home, "msg_gone", started)
    }
    #expect(gone.isEmpty)
    #expect(reads.value.count == VoiceWorkClient.backgroundSearchPages)
  }

  /// The race end to end, on a run longer than a page: the research finished
  /// after HOME's reply was read and before the search. It's watched, read
  /// at once (its session is already idle) and spoken once.
  @Test func workThatFinishedAfterTheReplyWasReadIsSpokenOnce() async {
    let pages: [String?: OpenCodeRunMessagesPage] = [
      nil: OpenCodeRunMessagesPage(messages: steps("n", 38) + [assistant("a1t", started), completion("s1", of: child)], next: "older"),
      "older": OpenCodeRunMessagesPage(messages: [user("msg_eye"), assistant("a1", launching: child)] + steps("o", 38), next: nil),
    ]
    let announced = await runEyeRequest(reply: started, pages: pages, watches: true)
    #expect(announced.map(\.promptIDs) == [["msg_eye"], ["background-\(child)"]])
    #expect(announced.last?.text.contains(report) == true)
  }

  /// Work whose completion HOME's read reply came after was told in it.
  @Test func workTheReadReplyCoveredIsNotSpokenAgain() async {
    let pages: [String?: OpenCodeRunMessagesPage] = [
      nil: OpenCodeRunMessagesPage(messages: [user("msg_eye"), assistant("a1", launching: child), completion("s1", of: child), assistant("a1t", report)], next: nil),
    ]
    let announced = await runEyeRequest(reply: report, pages: pages, watches: false)
    #expect(announced.map(\.promptIDs) == [["msg_eye"]])
  }

  private func runEyeRequest(reply: String, pages: [String?: OpenCodeRunMessagesPage], watches: Bool) async -> [(promptIDs: [String], text: String)] {
    let eye = ReplyWatch.Prompt(promptID: "msg_eye", sessionID: home, title: "HOME", topic: "Research eye tracking for the Mac")
    let background = ReplyWatch.Prompt(
      VoiceBackgroundWork(sessionID: child, parentSessionID: home, description: "Eye tracking research"),
      title: "HOME",
      saidTurn: 0
    )
    let announced = LockIsolated<[(promptIDs: [String], text: String)]>([])
    var voice = VoiceFeature.State(server: server, session: homeSession)
    voice.phase = .live
    voice.usesDelegator = true
    voice.replyWatch.callPhase = .live
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitReply = { _, _, _ in reply }
      $0.voiceWork.backgroundWork = VoiceWorkClient.live(VoiceWorkCoordinator()).backgroundWork
      $0.openCodeClient.runMessages = { _, _, cursor in pages[cursor] ?? OpenCodeRunMessagesPage(messages: [], next: nil) }
      $0.voiceWork.awaitIdle = { [child] _, sessionID in #expect(sessionID == child) }
      $0.voiceWork.backgroundReply = { [report] _, _ in report }
      $0.voiceCall.announce = { _, promptIDs, text in announced.withValue { $0.append((promptIDs, text)) } }
    }
    await store.send(.replyWatch(.sent([eye]))) { _ = $0.replyWatch.step(.sent([eye])) }
    await store.receive(.replyWatch(.waitSucceeded(promptID: "msg_eye", reply: reply))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_eye", reply: reply))
    }
    if watches {
      await store.receive(.replyWatch(.sent([background]))) { _ = $0.replyWatch.step(.sent([background])) }
      await store.receive(.replyWatch(.waitSucceeded(promptID: background.promptID, reply: report))) {
        _ = $0.replyWatch.step(.waitSucceeded(promptID: background.promptID, reply: self.report))
      }
    }
    await store.finish()
    #expect(store.state.replyWatch.watched.isEmpty)
    return announced.value
  }

  /// The server's shapes: a background `subagent` tool part and the
  /// `synthetic` completion that reports it.
  @Test func runMessagesDecodeLaunchesAndCompletions() throws {
    let json = Data(#"""
    {"data":[
      {"id":"s1","type":"synthetic","text":"<subagent …>","description":"Eye tracking research","metadata":{"source":"subagent","childID":"ses_eye","agent":"General","state":"completed"}},
      {"id":"a1","type":"assistant","content":[
        {"type":"reasoning","text":"Background it."},
        {"type":"tool","id":"t1","name":"subagent","state":{"status":"completed","input":{"description":"Eye tracking research","prompt":"…"},"metadata":{"sessionID":"ses_eye","status":"running"},"content":[{"type":"text","text":"working"}]}},
        {"type":"tool","id":"t2","name":"subagent","state":{"status":"completed","input":{"description":"Inline"},"metadata":{"sessionID":"ses_inline"}}},
        {"type":"tool","id":"t3","name":"subagent","state":{"status":"completed","input":{"notify":false},"metadata":{"sessionID":"ses_quiet","status":"running"}}},
        {"type":"tool","id":"t4","name":"task","state":{"status":"completed","input":{"background":true},"metadata":{"sessionID":"ses_legacy"}}},
        {"type":"tool","id":"t5","name":"subagent","state":{"status":"completed","input":{},"metadata":{"sessionID":"ses_done","status":"completed"}}},
        {"type":"text","text":"I've started it."}
      ]},
      {"id":"msg_eye","type":"user","text":"Research eye tracking"}
    ],"cursor":{"next":"older"}}
    """#.utf8)
    let page = try OpenCodeClient.decodeRunMessages(json)
    #expect(page.next == "older")
    #expect(page.messages == [
      OpenCodeRunMessage(id: "msg_eye", type: "user", text: "Research eye tracking"),
      OpenCodeRunMessage(id: "a1", type: "assistant", text: "I've started it.", launches: [
        .init(sessionID: "ses_eye", description: "Eye tracking research"), .init(sessionID: "ses_legacy"),
      ]),
      OpenCodeRunMessage(id: "s1", type: "synthetic", completedChildID: "ses_eye"),
    ])
  }

  /// A request that reads the session that started the work holds its
  /// result like that session's own, so its answer goes first.
  @Test func aReadOfTheParentSessionHoldsTheResult() {
    let work = VoiceBackgroundWork(sessionID: child, parentSessionID: home, description: "Eye tracking research")
    var watch = ReplyWatch(callPhase: .live)
    _ = watch.step(.sent([ReplyWatch.Prompt(work, title: "HOME", saidTurn: 0)]))
    _ = watch.step(.delegatorStarted(requestID: "r1"))
    _ = watch.step(.delegatorWaiting(sessionID: home, requestID: "r1", isWaiting: true))
    let effects = watch.step(.waitSucceeded(promptID: "background-\(child)", reply: report))
    #expect(watch.deferredNotices.first?.heldBy == ["r1"])
    #expect(effects.contains(.expireDeferral(key: "background-\(child)", after: ReplyWatch.claimedResultLimit)))
    #expect(!effects.contains { if case .findBackgroundWork = $0 { true } else { false } }, "Background work's own result follows nothing")
  }

  /// Incident 4 (Nov 1): under the session delegator, the parent Voice session
  /// receives `<subagent>` and relays a call-aware correction ("The check-in is
  /// already done"), so the phone must never announce the child subagent's raw
  /// text ("Avianca B8OE4C") or double-deliver when a user turn covers the run.
  @Test func sessionDelegatorRelaysParentSubagentCorrectionWithoutRawChildOrDoubleDelivery() async {
    let voiceSessionID = "ses_voice"
    let inboxChild = "ses_inbox"
    let rawChildStale = "The top priority is checking in online for Avianca B8OE4C before tonight's 11 PM flight."
    let correctedRelay = "Inbox isn't at zero, because eight handled emails need your OK. **The check-in is already done.**"
    let work = VoiceBackgroundWork(sessionID: inboxChild, parentSessionID: voiceSessionID, description: "Inbox zero pass")
    let background = ReplyWatch.Prompt(work, title: "Voice", saidTurn: 0)

    let rawBackgroundReads = LockIsolated(0)
    let announced = LockIsolated<[(promptIDs: [String], text: String)]>([])

    var unsolicitedVoice = VoiceFeature.State(server: server, session: homeSession)
    unsolicitedVoice.phase = .live
    unsolicitedVoice.usesSessionDelegator = true
    unsolicitedVoice.replyWatch.callPhase = .live
    unsolicitedVoice.replyWatch.noteUserActed()

    let parentUnsolicitedMessages: [OpenCodeRunMessage] = [
      user("msg_1"),
      assistant("a1", "The inbox-zero pass is running now.", launching: inboxChild),
      OpenCodeRunMessage(id: "idle_1", type: "idle"),
      completion("syn_inbox", of: inboxChild),
      assistant("a2", correctedRelay),
      OpenCodeRunMessage(id: "idle_2", type: "idle"),
    ]

    let store = TestStore(initialState: unsolicitedVoice) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitIdle = { _, _ in }
      $0.voiceWork.backgroundReply = { _, _ in
        rawBackgroundReads.withValue { $0 += 1 }
        return rawChildStale
      }
      $0.voiceWork.relayedBackgroundReply = VoiceWorkClient.live(VoiceWorkCoordinator()).relayedBackgroundReply
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.runMessages = { _, sessionID, _ in
        #expect(sessionID == voiceSessionID)
        return OpenCodeRunMessagesPage(messages: parentUnsolicitedMessages, next: nil)
      }
      $0.voiceCall.announce = { _, promptIDs, text in announced.withValue { $0.append((promptIDs, text)) } }
    }

    let cleanedRelay = "Inbox isn't at zero, because eight handled emails need your OK. The check-in is already done."
    await store.send(.replyWatch(.sent([background]))) {
      _ = $0.replyWatch.step(.sent([background]))
    }
    await store.receive(.replyWatch(.waitSucceeded(promptID: background.promptID, reply: cleanedRelay))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: background.promptID, reply: cleanedRelay))
    }
    await store.finish()

    #expect(rawBackgroundReads.value == 0, "Session delegator never fetches the child subagent's raw text")
    #expect(announced.value.count == 1)
    #expect(announced.value.first?.text.contains("The check-in is already done.") == true)
    #expect(announced.value.first?.text.contains("Avianca B8OE4C") == false)

    // Now test the double-delivery overlap (`L92 -> L94 -> L96`): `<subagent>`
    // lands in the same Voice-session run as a `[Voice delta]` user delegation,
    // whose own `completeFunction` speaks the combined reply. ReplyWatch must
    // supersede the background watch with zero `announce` calls.
    announced.setValue([])
    let parentCoveredMessages: [OpenCodeRunMessage] = [
      OpenCodeRunMessage(id: "idle_prev", type: "idle"),
      completion("syn_inbox", of: inboxChild),
      assistant("a_empty", ""),
      user("msg_2"),
      assistant("a_combined", "Carbon's enum plan is in and sent to Blood."),
      OpenCodeRunMessage(id: "idle_end", type: "idle"),
    ]
    var coveredVoice = VoiceFeature.State(server: server, session: homeSession)
    coveredVoice.phase = .live
    coveredVoice.usesSessionDelegator = true
    coveredVoice.replyWatch.callPhase = .live

    let coveredStore = TestStore(initialState: coveredVoice) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitIdle = { _, _ in }
      $0.voiceWork.backgroundReply = { _, _ in
        rawBackgroundReads.withValue { $0 += 1 }
        return rawChildStale
      }
      $0.voiceWork.relayedBackgroundReply = VoiceWorkClient.live(VoiceWorkCoordinator()).relayedBackgroundReply
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.runMessages = { _, _, _ in
        OpenCodeRunMessagesPage(messages: parentCoveredMessages, next: nil)
      }
      $0.voiceCall.announce = { _, promptIDs, text in announced.withValue { $0.append((promptIDs, text)) } }
    }

    await coveredStore.send(.replyWatch(.sent([background]))) {
      _ = $0.replyWatch.step(.sent([background]))
    }
    await coveredStore.receive(.replyWatch(.superseded(promptID: background.promptID))) {
      _ = $0.replyWatch.step(.superseded(promptID: background.promptID))
    }
    await coveredStore.finish()

    #expect(rawBackgroundReads.value == 0)
    #expect(announced.value.isEmpty, "A `<subagent>` run covered by a user delegation turn must not announce twice")

    // Multi-synthetic run (`L163 -> L164 -> L165 -> L168`) and combined reply.
    let multiMessages: [OpenCodeRunMessage] = [
      OpenCodeRunMessage(id: "idle_0", type: "idle"),
      completion("s_seer", of: "ses_seer"),
      assistant("a_seer", "The Seer audit found 3,000 lines; I'll park the duplicate."),
      completion("s_part", of: "ses_part"),
      assistant("a_tool", ""),
      assistant("a_part", "I've started Carbon on that review now."),
      OpenCodeRunMessage(id: "idle_1", type: "idle"),
    ]
    #expect(VoiceWorkClient.relayedSubagentReply(in: multiMessages, childSessionID: "ses_seer")
      == "The Seer audit found 3,000 lines; I'll park the duplicate.")
    #expect(VoiceWorkClient.relayedSubagentReply(in: multiMessages, childSessionID: "ses_part")
      == "I've started Carbon on that review now.")

    let combinedMessages: [OpenCodeRunMessage] = [
      OpenCodeRunMessage(id: "idle_0", type: "idle"),
      completion("s_1", of: "ses_1"),
      completion("s_2", of: "ses_2"),
      assistant("a_both", "Both audits finished."),
      OpenCodeRunMessage(id: "idle_1", type: "idle"),
    ]
    #expect(VoiceWorkClient.relayedSubagentReply(in: combinedMessages, childSessionID: "ses_1") == nil)
    #expect(VoiceWorkClient.relayedSubagentReply(in: combinedMessages, childSessionID: "ses_2") == "Both audits finished.")
  }

  /// Sol finding 5: if `<subagent>` arrives after the initial 150/400 ms poll
  /// window, or the parent Voice run after `<subagent>` has not yet settled to
  /// `"idle"`, ReplyWatch must keep retrying rather than dropping via `.superseded`.
  @Test func sessionDelegatorBackgroundWatchRetriesUntilSyntheticArrivesAndParentSettles() async {
    let voiceSessionID = "ses_voice"
    let inboxChild = "ses_inbox"
    let relayed = "The inbox check finished cleanly."
    let work = VoiceBackgroundWork(sessionID: inboxChild, parentSessionID: voiceSessionID, description: "Inbox check")
    let background = ReplyWatch.Prompt(work, title: "Voice", saidTurn: 0)

    let beforeSynthetic: [OpenCodeRunMessage] = [
      user("msg_1"),
      assistant("a1", "Running inbox check.", launching: inboxChild),
      OpenCodeRunMessage(id: "idle_1", type: "idle"),
    ]
    let unsettledAfterSynthetic: [OpenCodeRunMessage] = beforeSynthetic + [
      completion("syn_inbox", of: inboxChild),
      assistant("a_mid", "Looking at the result…"),
    ]
    let settledRelay: [OpenCodeRunMessage] = beforeSynthetic + [
      completion("syn_inbox", of: inboxChild),
      assistant("a2", relayed),
      OpenCodeRunMessage(id: "idle_2", type: "idle"),
    ]

    let pageReads = LockIsolated(0)
    let announced = LockIsolated<[String]>([])
    var voice = VoiceFeature.State(server: server, session: homeSession)
    voice.phase = .live
    voice.usesSessionDelegator = true
    voice.replyWatch.callPhase = .live
    voice.replyWatch.noteUserActed()

    let store = TestStore(initialState: voice) {
      VoiceFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.awaitIdle = { _, _ in }
      $0.voiceWork.checkSessionActive = { _, _ in false }
      $0.voiceWork.relayedBackgroundReply = VoiceWorkClient.live(VoiceWorkCoordinator()).relayedBackgroundReply
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.runMessages = { _, _, _ in
        let n = pageReads.withValue { $0 += 1; return $0 }
        // First 3 reads (initial + 150ms + 400ms): no `<subagent>` yet.
        // Next 3 reads (`fetchSettledReply` pass): `<subagent>` arrived, no `"idle"` yet.
        // Afterwards: `"idle"` settled with final relay.
        if n <= 3 { return OpenCodeRunMessagesPage(messages: beforeSynthetic, next: nil) }
        if n <= 6 { return OpenCodeRunMessagesPage(messages: unsettledAfterSynthetic, next: nil) }
        return OpenCodeRunMessagesPage(messages: settledRelay, next: nil)
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }

    let retryError = ReplyWatch.WaitError.retryable("Waiting for Voice session to relay background work.")
    await store.send(.replyWatch(.sent([background]))) {
      _ = $0.replyWatch.step(.sent([background]))
    }
    await store.receive(.replyWatch(.waitFailed(promptID: background.promptID, retryError, sessionStillActive: false))) {
      _ = $0.replyWatch.step(.waitFailed(promptID: background.promptID, retryError, sessionStillActive: false))
    }
    await store.receive(.replyWatch(.waitFailed(promptID: background.promptID, retryError, sessionStillActive: nil))) {
      _ = $0.replyWatch.step(.waitFailed(promptID: background.promptID, retryError, sessionStillActive: nil))
    }
    await store.receive(.replyWatch(.waitSucceeded(promptID: background.promptID, reply: relayed))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: background.promptID, reply: relayed))
    }
    await store.finish()

    #expect(announced.value.count == 1)
    #expect(announced.value.first?.contains(relayed) == true)
  }
}

/// From a call log: GPT-Live took no new turn while the delegator's 90 s wait
/// held its delegation open. A wait gives way to the user's words, not to a
/// tag or a cancelled wait.
struct VoiceWaitYieldTests {
  @Test(.timeLimit(.minutes(1)))
  func theUsersNextWordsEndADelegatorWait() async throws {
    let harness = LiveCallCoordinatorTests.Harness()
    var events = try await harness.start().makeAsyncIterator()
    var opened = harness.opened.makeAsyncIterator()
    let socket = try #require(await opened.next())
    socket.server.yield(.sessionStarted(id: "live_1", expiresAt: nil))
    #expect(try await events.next() == .connected)

    let heard = LockIsolated(false)
    let wait = Task {
      await harness.coordinator.nextUserWords()
      heard.setValue(true)
    }
    try await Task.sleep(for: .milliseconds(50))
    socket.server.yield(.inputTranscriptDelta(delta: "[gasp", startMilliseconds: 1_000, endMilliseconds: 1_100))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!heard.value, "A tag isn't the user talking")
    socket.server.yield(.inputTranscriptDelta(delta: "Hello?", startMilliseconds: 1_200, endMilliseconds: 1_500))
    await wait.value
    #expect(heard.value)

    let cancelled = Task { await harness.coordinator.nextUserWords() }
    try await Task.sleep(for: .milliseconds(50))
    cancelled.cancel()
    await cancelled.value
    #expect(await harness.coordinator.userWordWaiters.isEmpty)
    await harness.coordinator.end()
  }
}
