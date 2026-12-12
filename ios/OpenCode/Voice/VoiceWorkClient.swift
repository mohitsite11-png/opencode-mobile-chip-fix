import Dependencies
import Foundation

/// The bridge from a voice delegation to the OpenCode server. The voice
/// feature never talks to `OpenCodeClient` directly, so this seam stays
/// independently testable and decoupled from the rest of the app.
nonisolated struct VoiceWorkTarget: Equatable, Sendable {
  var server: OpenCodeServer
  /// Nil while the call sits on a new session's draft: the first request
  /// creates the session in `directory`.
  var sessionID: String?
  var directory: String
  /// Set only on a submission: the model applied before its prompt (a
  /// draft's, or the screen's waiting pick). The call's own target never
  /// carries one.
  var model: OpenCodeModelRef? = nil
  /// Set only on a submission from a draft whose session the screen is
  /// already creating: creating it again finds that one.
  var newSessionID: String? = nil
}

nonisolated struct VoiceWorkAdmission: Equatable, Sendable {
  /// Nil when nothing was sent: the draft's session was created, but its
  /// model couldn't be set (`modelError`).
  var promptID: String?
  /// The session this request created, when the target was a draft.
  var createdSession: OpenCodeSession?
  /// The submission's model was refused, so its prompt wasn't sent.
  var modelError: OpenCodeClientError? = nil
}

/// Work a session started in the background for a prompt the call watched
/// (a background subagent), still running when that prompt's run finished.
nonisolated struct VoiceBackgroundWork: Equatable, Sendable {
  /// The session doing it.
  var sessionID: String
  /// The session that started it.
  var parentSessionID: String
  var description: String
}

nonisolated extension ReplyWatch {
  /// How long a deferred result waits at most from arrival before speaking
  /// anyway, whether claimed or held behind another foreground turn.
  static let claimedResultLimit: Duration = .seconds(20)
}

nonisolated extension ReplyWatch.Outcome {
  func notice(for title: String) -> String {
    switch self {
    case let .replied(reply):
      let bounded = Self.spoken(reply)
      return "The session “\(title)” finished the work you started there. Tell the user only what's new since you last spoke about it; don't repeat the request or anything you already said, and if nothing is new, say nothing. Its reply: \(bounded)"
    case .finishedWithoutText:
      return "The session “\(title)” finished the work you started there without a text reply. Tell the user briefly that “\(title)” finished its steps."
    case let .replyUnreadable(reason):
      return "The session “\(title)” finished the work you started there, but its latest reply couldn’t be read (\(reason)). Tell the user “\(title)” is done and offer to read the session."
    case let .failed(message):
      return "The session “\(title)” stopped with an error on the work you started there: \(message). Tell the user briefly what failed."
    case let .unreachable(message):
      return "Couldn’t reach the OpenCode server while waiting for “\(title)” (\(message)). Tell the user the server connection dropped while waiting on “\(title)”, and offer to check it again."
    }
  }

  /// A reply as the voice agent gets it: code collapsed, bounded.
  private static func spoken(_ reply: String) -> String {
    let cleaned = LiveContentChunker.collapseCodeBlocks(in: reply.trimmingCharacters(in: .whitespacesAndNewlines))
    return cleaned.count > VoiceHandoff.replyLimit ? String(cleaned.prefix(VoiceHandoff.replyLimit)) + "…" : cleaned
  }

  /// Background work's result: the user heard only that it started, so it's
  /// news to tell them unasked.
  private func backgroundNotice(for title: String, work: String) -> String {
    let started = "The background work “\(work)” that the session “\(title)” started for the user"
    switch self {
    case let .replied(reply):
      let bounded = Self.spoken(reply)
      return "\(started) has finished. Unless you've just told the user what it found, tell them now, briefly, without waiting to be asked; if you have, say nothing. Its result: \(bounded)"
    case .finishedWithoutText:
      return "\(started) has finished without a text result. Tell the user briefly that it's done."
    case let .replyUnreadable(reason):
      return "\(started) has finished, but its result couldn’t be read (\(reason)). Tell the user it's done and offer to read “\(title)”."
    case let .failed(message):
      return "\(started) stopped with an error: \(message). Tell the user briefly what failed."
    case let .unreachable(message):
      return "Couldn’t reach the OpenCode server while waiting for the background work “\(work)” in “\(title)” (\(message)). Tell the user the connection dropped while waiting on it, and offer to check it again."
    }
  }

  /// One reply for several requests, or one the delegator already reported
  /// in part: names what it answers and asks only for what's new.
  func notice(for title: String, answering topics: [String], alreadyTold: String?, background: String? = nil) -> String {
    let base = background.map { backgroundNotice(for: title, work: $0) } ?? notice(for: title)
    guard topics.count > 1 || alreadyTold != nil else { return base }
    var lead = ""
    if topics.count > 1 {
      lead += "This one reply answers \(topics.count) earlier requests: " + topics.map { "“\($0)”" }.joined(separator: ", ") + ". "
    }
    if let alreadyTold {
      lead += "You already told the user part of it: “\(alreadyTold)”. Say only what they haven't heard yet. "
    }
    return lead + base
  }
}

/// Wakes in-flight `/wait` calls when SSE or `/api/session/active` reports a
/// session has settled, so a wedged long-poll socket never holds back a reply.
/// It also owns each session's `/wait`: every reply watch and delegator wait
/// on a session shares one long poll, cancelled once none of them is left.
actor VoiceWorkCoordinator {
  /// A session on one server: two servers can share a session ID, and one
  /// server's settlement never ends a wait on the other.
  private struct SessionKey: Hashable {
    var server: String
    var sessionID: String
    init(_ server: OpenCodeServer, _ sessionID: String) {
      self.server = server.persistenceID
      self.sessionID = sessionID
    }
  }

  private var waiters: [SessionKey: [UUID: AsyncStream<Void>.Continuation]] = [:]

  private struct SharedWait {
    var generation: UUID
    var task: Task<Void, Never>
    var joined: [UUID: CheckedContinuation<Result<Void, OpenCodeClientError>, Never>]
  }
  private var sharedWaits: [SessionKey: SharedWait] = [:]
  private static let leftWait = OpenCodeClientError(message: "Stopped waiting")

  /// `client.waitForIdle`, made once per session however many wait on it.
  /// A waiter that's cancelled returns at once; the poll stops when the last
  /// one leaves.
  func sharedWaitForIdle(_ server: OpenCodeServer, sessionID: String, client: OpenCodeClient) async throws(OpenCodeClientError) {
    let key = SessionKey(server, sessionID)
    let id = UUID()
    let result = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, OpenCodeClientError>, Never>) in
        join(key, id: id, continuation, server: server, sessionID: sessionID, client: client)
      }
    } onCancel: {
      Task { await self.leave(key, id: id) }
    }
    try result.get()
  }

  private func join(
    _ key: SessionKey,
    id: UUID,
    _ continuation: CheckedContinuation<Result<Void, OpenCodeClientError>, Never>,
    server: OpenCodeServer,
    sessionID: String,
    client: OpenCodeClient
  ) {
    guard !Task.isCancelled else { return continuation.resume(returning: .failure(Self.leftWait)) }
    if sharedWaits[key] != nil {
      sharedWaits[key]?.joined[id] = continuation
      return
    }
    let generation = UUID()
    let task = Task {
      let result: Result<Void, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        try await client.waitForIdle(server, sessionID)
        result = .success(())
      } catch {
        result = .failure(error)
      }
      await self.finish(key, generation: generation, result)
    }
    sharedWaits[key] = SharedWait(generation: generation, task: task, joined: [id: continuation])
  }

  private func finish(_ key: SessionKey, generation: UUID, _ result: Result<Void, OpenCodeClientError>) {
    guard let wait = sharedWaits[key], wait.generation == generation else { return }
    sharedWaits[key] = nil
    for continuation in wait.joined.values { continuation.resume(returning: result) }
  }

  private func leave(_ key: SessionKey, id: UUID) {
    guard let continuation = sharedWaits[key]?.joined.removeValue(forKey: id) else { return }
    continuation.resume(returning: .failure(Self.leftWait))
    if let wait = sharedWaits[key], wait.joined.isEmpty {
      wait.task.cancel()
      sharedWaits[key] = nil
    }
  }

  /// Who's waiting on the session's `/wait` (0 when none is open), and how
  /// many session waits are open in all.
  func waiterCount(_ server: OpenCodeServer, sessionID: String) -> Int {
    sharedWaits[SessionKey(server, sessionID)]?.joined.count ?? 0
  }
  var openWaitCount: Int { sharedWaits.count }

  func noteSessionSettled(_ server: OpenCodeServer, _ sessionID: String) {
    settle(SessionKey(server, sessionID))
  }

  /// A snapshot of one server's running sessions settles only that server's waits.
  func noteActiveSessions(_ server: OpenCodeServer, _ activeIDs: Set<String>) {
    let settled = waiters.keys.filter { $0.server == server.persistenceID && !activeIDs.contains($0.sessionID) }
    for key in settled {
      settle(key)
    }
  }

  private func settle(_ key: SessionKey) {
    guard let sessionWaiters = waiters.removeValue(forKey: key) else { return }
    for continuation in sessionWaiters.values {
      continuation.yield()
      continuation.finish()
    }
  }

  func waitForIdleOrSettlement(
    _ server: OpenCodeServer,
    sessionID: String,
    client: OpenCodeClient
  ) async throws(OpenCodeClientError) {
    let id = UUID()
    let key = SessionKey(server, sessionID)
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    waiters[key, default: [:]][id] = continuation
    defer {
      waiters[key]?[id] = nil
      if waiters[key]?.isEmpty == true {
        waiters[key] = nil
      }
    }
    enum Outcome: Sendable {
      case settled
      case waitFailed(OpenCodeClientError)
    }
    let outcome = await withTaskGroup(of: Outcome.self, returning: Outcome.self) { group in
      group.addTask {
        do throws(OpenCodeClientError) {
          try await self.sharedWaitForIdle(server, sessionID: sessionID, client: client)
          return .settled
        } catch {
          return .waitFailed(error)
        }
      }
      group.addTask {
        for await _ in stream { break }
        return .settled
      }
      let first = await group.next() ?? .settled
      group.cancelAll()
      return first
    }
    if case let .waitFailed(error) = outcome {
      throw error
    }
    // A cancelled wait ends its settlement stream too: that isn't a
    // settlement, and the caller mustn't read the reply after it.
    if Task.isCancelled { throw Self.leftWait }
  }

  func fetchReply(
    _ server: OpenCodeServer,
    sessionID: String,
    promptID: String,
    client: OpenCodeClient,
    clock: any Clock<Duration>
  ) async throws(OpenCodeClientError) -> String? {
    let delays: [Duration] = [.milliseconds(150), .milliseconds(400)]
    for attempt in 0...delays.count {
      do throws(OpenCodeClientError) {
        return try await client.assistantReply(server, sessionID, promptID)
      } catch {
        // Only the projection lagging the settlement: a transport failure
        // already rode out the request's own retries.
        guard attempt < delays.count, error.isRetryableWaitError, error.transport == nil, !Task.isCancelled else {
          throw error
        }
        try? await clock.sleep(for: delays[attempt])
      }
    }
    return nil
  }
}

nonisolated struct VoiceWorkClient: Sendable {
  /// Admits one delegation as steering, so a follow-up reaches a running
  /// session at its next step and an idle one starts at once.
  var submit: @Sendable (_ target: VoiceWorkTarget, _ text: String) async throws(OpenCodeClientError) -> VoiceWorkAdmission
  /// Waits for the run to settle and returns the attributed assistant text.
  var awaitReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ promptID: String) async throws(OpenCodeClientError) -> String?
  /// Waits for the session to settle on the same `/wait` as its reply
  /// watches: the delegator's `wait_for_session`.
  var awaitIdle: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void = { server, sessionID throws(OpenCodeClientError) in
    @Dependency(\.openCodeClient) var client
    try await client.waitForIdle(server, sessionID)
  }
  /// Reads the assistant reply directly once SSE or a snapshot reported the session settled.
  var fetchReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ promptID: String) async throws(OpenCodeClientError) -> String? = { server, sessionID, promptID throws(OpenCodeClientError) in
    @Dependency(\.openCodeClient) var client
    return try await client.assistantReply(server, sessionID, promptID)
  }
  /// The reply of the run a prompt was steered into, for a watched prompt
  /// whose own read found none (a later delegation joined the run first).
  var fetchRunReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ promptID: String) async throws(OpenCodeClientError) -> String? = { _, _, _ in nil }
  /// Background work a prompt's run started that's still running (a
  /// background subagent), so its result is spoken when it lands.
  /// `reply` is the run's reply as the call read it: work whose completion
  /// the session wrote that reply after was covered by it.
  var backgroundWork: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ promptID: String, _ reply: String?) async throws(OpenCodeClientError) -> [VoiceBackgroundWork] = { _, _, _, _ in [] }
  /// Background work's result: the final reply of the session doing it.
  var backgroundReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> String? = { _, _ in nil }
  /// Session-delegator background work's result: what `parentSessionID` said
  /// when `<subagent>` reported `childSessionID`'s completion, or nil when a
  /// user delegation turn in that run covers it (or the parent stayed silent).
  var relayedBackgroundReply: @Sendable (_ server: OpenCodeServer, _ parentSessionID: String, _ childSessionID: String) async throws(OpenCodeClientError) -> String? = { _, _, _ in nil }
  /// Tri-state active check: `true` if running, `false` if confirmed idle, `nil` if unreachable.
  var checkSessionActive: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async -> Bool? = { server, sessionID in
    @Dependency(\.openCodeClient) var client
    return try? await client.isSessionActive(server, sessionID)
  }
  var activeSessionIDs: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> Set<String> = { server throws(OpenCodeClientError) in
    @Dependency(\.openCodeClient) var client
    return try await client.homeSnapshot(server).activeSessionIDs
  }
  var noteSessionSettled: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async -> Void = { _, _ in }
  var noteActiveSessions: @Sendable (_ server: OpenCodeServer, _ activeSessionIDs: Set<String>) async -> Void = { _, _ in }
  /// Recent plain-text messages for the voice model's context.
  var recentMessages: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ limit: Int) async throws(OpenCodeClientError) -> [String]
}

nonisolated extension VoiceWorkClient: DependencyKey {
  static let liveValue: Self = live(VoiceWorkCoordinator())

  /// The live client on its own coordinator: tests get a fresh one.
  static func live(_ coordinator: VoiceWorkCoordinator) -> Self {
    Self(
      submit: { target, text throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        // One budget for the delegation, as for a delegator tool: creating,
        // the model, and the prompt retry within what's left of it.
        let budget = RetryBudget(VoiceDelegatorWorkspace.Latency.standard.total)
        var created: OpenCodeSession?
        let sessionID: String
        if let existing = target.sessionID {
          sessionID = existing
        } else {
          let session = try await budget.required { () throws(OpenCodeClientError) in
            try await client.createSession(target.server, target.directory, target.newSessionID ?? ServerID.newSessionID())
          }
          created = session
          sessionID = session.id
        }
        // Like a typed send: the model (a draft's, or a pick since the last
        // send) goes just before the prompt, and a refused one sends nothing.
        if let model = target.model {
          do throws(OpenCodeClientError) {
            try await budget.required { () throws(OpenCodeClientError) in try await client.switchModel(target.server, sessionID, model) }
          } catch {
            // A session just created is handed back so it isn't left behind.
            guard let created else {
              var error = error
              error.message = "Couldn’t switch model: \(error.message)"
              throw error
            }
            return VoiceWorkAdmission(promptID: nil, createdSession: created, modelError: error)
          }
        }
        if created == nil { await client.moveToBackgroundBeforeSteer(target.server, sessionID) }
        let promptID = try await budget.required { () throws(OpenCodeClientError) in
          try await client.sendPromptConfirming(target.server, sessionID, text, .steer)
        }
        return VoiceWorkAdmission(promptID: promptID, createdSession: created)
      },
      awaitReply: { server, sessionID, promptID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        @Dependency(\.continuousClock) var clock
        try await coordinator.waitForIdleOrSettlement(server, sessionID: sessionID, client: client)
        return try await coordinator.fetchReply(server, sessionID: sessionID, promptID: promptID, client: client, clock: clock)
      },
      awaitIdle: { server, sessionID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        try await coordinator.waitForIdleOrSettlement(server, sessionID: sessionID, client: client)
      },
      fetchReply: { server, sessionID, promptID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        @Dependency(\.continuousClock) var clock
        return try await coordinator.fetchReply(server, sessionID: sessionID, promptID: promptID, client: client, clock: clock)
      },
      fetchRunReply: { server, sessionID, promptID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        return try await client.runReply(server, sessionID, promptID)
      },
      backgroundWork: { server, sessionID, promptID, reply throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        // The run may be longer than a page: read back to its prompt.
        var messages: [OpenCodeRunMessage] = []
        var cursor: String?
        for _ in 0..<Self.backgroundSearchPages {
          let page = try await client.runMessages(server, sessionID, cursor)
          messages = page.messages + messages
          guard !messages.contains(where: { $0.id == promptID }), let next = page.next else { break }
          cursor = next
        }
        return Self.pendingBackgroundWork(in: messages, of: sessionID, afterPromptID: promptID, reply: reply)
      },
      backgroundReply: { server, sessionID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        return Self.replyAfterPrompt(in: try await client.transcript(server, sessionID, 40), afterPromptID: nil)
      },
      relayedBackgroundReply: { server, parentSessionID, childSessionID throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        @Dependency(\.continuousClock) var clock
        let delays: [Duration] = [.milliseconds(150), .milliseconds(400)]
        for attempt in 0...delays.count {
          try await coordinator.waitForIdleOrSettlement(server, sessionID: parentSessionID, client: client)
          var messages: [OpenCodeRunMessage] = []
          var cursor: String?
          for _ in 0..<Self.backgroundSearchPages {
            let page = try await client.runMessages(server, parentSessionID, cursor)
            messages = page.messages + messages
            guard !messages.contains(where: { $0.completedChildID == childSessionID }), let next = page.next else { break }
            cursor = next
          }
          switch Self.subagentRelayOutcome(in: messages, childSessionID: childSessionID) {
          case let .replied(reply):
            return reply
          case .coveredOrSilent:
            return nil
          case .pending:
            guard attempt < delays.count, !Task.isCancelled else {
              throw OpenCodeClientError(message: "Waiting for Voice session to relay background work.")
            }
            try? await clock.sleep(for: delays[attempt])
          }
        }
        throw OpenCodeClientError(message: "Waiting for Voice session to relay background work.")
      },
      noteSessionSettled: { server, sessionID in
        await coordinator.noteSessionSettled(server, sessionID)
      },
      noteActiveSessions: { server, activeIDs in
        await coordinator.noteActiveSessions(server, activeIDs)
      },
      recentMessages: { server, sessionID, limit throws(OpenCodeClientError) in
        @Dependency(\.openCodeClient) var client
        let items = try await client.transcript(server, sessionID, limit)
        return Self.formatRecentMessages(items)
      }
    )
  }

  static let testValue = Self(
    submit: { _, _ in VoiceWorkAdmission(promptID: "msg_test") },
    awaitReply: { _, _, _ in nil },
    checkSessionActive: { _, _ in false },
    recentMessages: { _, _, _ in [] }
  )

  /// Recent messages, each excerpted. With `fullLatestReply` (the delegator's
  /// read), the newest reply comes whole: every text part of it, newest first,
  /// sharing `replyReadLimit`; and anything cut says how much is left and the
  /// `message_id` that reads it all.
  static func formatRecentMessages(_ items: [OpenCodeTranscriptItem], fullLatestReply: Bool = false) -> [String] {
    let budgets = fullLatestReply ? latestReplyBudgets(items) : [:]
    return items.enumerated().compactMap { index, item -> String? in
      switch item {
      case let .userText(id, text, _):
        let content = VoiceHandoff.parse(text)?.instruction ?? text
        return "user: " + Self.excerpt(content, readMore: fullLatestReply ? id : nil)
      case let .assistantMarkdown(id, blocks, _):
        let text = OpenCodeMarkdownBlock.markdown(from: blocks)
        guard !text.isEmpty else { return nil }
        if let budget = budgets[index] {
          return "assistant: " + Self.bounded(text, limit: budget, readMore: id)
        }
        return "assistant: " + Self.excerpt(text, readMore: fullLatestReply ? id : nil)
      default:
        return nil
      }
    }
  }

  /// The newest reply's text parts (back from the last one to the prompt
  /// before it), each with its share of `replyReadLimit`, newest first.
  private static func latestReplyBudgets(_ items: [OpenCodeTranscriptItem]) -> [Int: Int] {
    guard let last = items.lastIndex(where: { replyText($0) != nil }) else { return [:] }
    var indices: [Int] = []
    for index in stride(from: last, through: items.startIndex, by: -1) {
      if isPrompt(items[index]) { return budgets(indices, in: items) }
      if replyText(items[index]) != nil { indices.append(index) }
    }
    return budgets(indices, in: items)
  }

  /// `replyReadLimit` shared by these text parts, newest first; none gets
  /// less than an excerpt.
  private static func budgets(_ indices: [Int], in items: [OpenCodeTranscriptItem]) -> [Int: Int] {
    var budgets: [Int: Int] = [:]
    var left = replyReadLimit
    for index in indices.sorted(by: >) {
      let budget = max(left, excerptLimit)
      budgets[index] = budget
      left = max(0, left - min(replyText(items[index])?.count ?? 0, budget))
    }
    return budgets
  }

  private static func promptItemID(_ item: OpenCodeTranscriptItem) -> String? {
    switch item {
    case let .userText(id, _, _), let .userImages(id, _), let .userFiles(id, _): id
    default: nil
    }
  }

  private static func isPrompt(_ item: OpenCodeTranscriptItem) -> Bool {
    promptItemID(item) != nil
  }

  private static func matchesPrompt(_ item: OpenCodeTranscriptItem, id: String) -> Bool {
    switch item {
    case let .userText(itemID, _, _): itemID == id
    case let .userImages(itemID, _), let .userFiles(itemID, _): itemID.hasPrefix(id + "-")
    default: false
    }
  }

  private static func replyText(_ item: OpenCodeTranscriptItem) -> String? {
    guard case let .assistantMarkdown(_, blocks, _) = item else { return nil }
    let text = OpenCodeMarkdownBlock.markdown(from: blocks).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  /// A reply for the delegator, every text part of it joined (a tool call
  /// can split the answer from a closing line): the run after
  /// `afterPromptID` up to the next prompt once it has text, or with nil the
  /// newest reply. Parts share `replyReadLimit`, and a cut one names its ID.
  static func fullReply(in items: [OpenCodeTranscriptItem], afterPromptID: String?) -> String? {
    let budgets: [Int: Int]
    if let afterPromptID {
      guard let anchor = items.lastIndex(where: { matchesPrompt($0, id: afterPromptID) }) else { return nil }
      var indices: [Int] = []
      for index in items.indices where index > anchor {
        if isPrompt(items[index]), !indices.isEmpty { break }
        if replyText(items[index]) != nil { indices.append(index) }
      }
      budgets = Self.budgets(indices, in: items)
    } else {
      // A prompt after the last text has no reply yet, not that one.
      let last = items.lastIndex { replyText($0) != nil } ?? items.startIndex
      if items[last...].contains(where: isPrompt) { return nil }
      budgets = latestReplyBudgets(items)
    }
    guard !budgets.isEmpty else { return nil }
    return budgets.keys.sorted().compactMap { index in
      replyText(items[index]).map { bounded($0, limit: budgets[index]!, readMore: items[index].id) }
    }.joined(separator: "\n\n")
  }

  /// One message by the ID a read gave: an assistant text part
  /// (`msg_…-text-0`), a user message, or a whole assistant message (its
  /// text parts joined). Nil when the transcript doesn't have it.
  static func messageText(in items: [OpenCodeTranscriptItem], id: String) -> String? {
    var parts: [String] = []
    for item in items {
      switch item {
      case let .userText(itemID, text, _) where itemID == id:
        return VoiceHandoff.parse(text)?.instruction ?? text
      case let .assistantMarkdown(itemID, blocks, _) where itemID == id || itemID.hasPrefix(id + "-text-"):
        let text = OpenCodeMarkdownBlock.markdown(from: blocks)
        if itemID == id { return text }
        if !text.isEmpty { parts.append(text) }
      default:
        break
      }
    }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }

  /// A page of a message from `offset`, at most `messageReadLimit`, saying
  /// where to continue when there's more.
  static func messagePage(_ text: String, id: String, offset: Int) -> String {
    guard offset < text.count else { return "" }
    let rest = String(text.dropFirst(max(0, offset)))
    let (kept, left) = cut(rest, limit: messageReadLimit)
    guard left > 0 else { return kept }
    return kept + "… [truncated: \(left) more characters; call read_session with message_id \"\(id)\" and offset \(offset + kept.count) to read on]"
  }

  /// Assistant text after `afterPromptID` (or after the newest user turn when
  /// `afterPromptID` is nil), never an earlier turn's assistant reply.
  static func replyAfterPrompt(
    in items: [OpenCodeTranscriptItem],
    afterPromptID: String?
  ) -> String? {
    let startIndex: Int
    if let afterPromptID {
      guard let anchor = items.lastIndex(where: { matchesPrompt($0, id: afterPromptID) }) else { return nil }
      startIndex = anchor + 1
    } else if let lastUser = items.lastIndex(where: isPrompt) {
      startIndex = lastUser + 1
    } else {
      startIndex = items.startIndex
    }
    guard startIndex < items.endIndex else { return nil }
    var reply: String?
    for item in items[startIndex...] {
      switch item {
      case .userText:
        // Prompts steered in before any text joined this run: its reply is
        // the run's, after them. Once there is text, the next prompt ends it.
        if reply != nil { return reply }
      case let .assistantMarkdown(id, _, _):
        if let text = replyText(item) { reply = Self.bounded(text, readMore: id) }
      default:
        break
      }
    }
    return reply
  }

  /// Pages read back looking for a watched prompt's run (40 messages each).
  static let backgroundSearchPages = 5

  /// Background subagents a prompt's run started (from the prompt to the
  /// next prompt after the run's text) whose results the read `reply` didn't
  /// cover: still running, or finished without the session writing text of
  /// that reply after its completion landed.
  static func pendingBackgroundWork(
    in messages: [OpenCodeRunMessage],
    of parentSessionID: String,
    afterPromptID promptID: String,
    reply: String?
  ) -> [VoiceBackgroundWork] {
    guard let anchor = messages.lastIndex(where: { $0.id == promptID }) else { return [] }
    var launched: [VoiceBackgroundWork] = []
    var finished: Set<String> = []
    var covered: Set<String> = []
    var sawText = false
    for message in messages[(anchor + 1)...] {
      if message.type == "user" {
        if sawText { break }
        continue
      }
      if let child = message.completedChildID { finished.insert(child) }
      for launch in message.launches where !launched.contains(where: { $0.sessionID == launch.sessionID }) {
        let description = launch.description?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        launched.append(VoiceBackgroundWork(sessionID: launch.sessionID, parentSessionID: parentSessionID, description: description ?? "background work"))
      }
      guard message.type == "assistant", !message.text.isEmpty else { continue }
      sawText = true
      if isRead(message.text, in: reply) { covered.formUnion(finished) }
    }
    return launched.filter { !covered.contains($0.sessionID) }
  }

  /// Text the read reply carries: its opening, since a long reply is cut.
  static func isRead(_ text: String, in reply: String?) -> Bool {
    guard let reply else { return false }
    return reply.contains(String(text.prefix(200)))
  }

  enum SubagentRelayOutcome: Equatable, Sendable {
    case pending
    case coveredOrSilent
    case replied(String)
  }

  /// What a session-delegator parent session said about a completed background
  /// subagent (`<subagent>` synthetic): `.pending` until `<subagent>` arrives
  /// and the parent's run after it settles (or is covered), `.coveredOrSilent`
  /// when a user turn or combined subagent reply covers it or it settled silent.
  static func subagentRelayOutcome(
    in messages: [OpenCodeRunMessage],
    childSessionID: String
  ) -> SubagentRelayOutcome {
    guard let anchor = messages.lastIndex(where: { $0.completedChildID == childSessionID }) else {
      return .pending
    }
    let runStart = messages[..<anchor].lastIndex(where: { $0.type == "idle" }).map { $0 + 1 }
      ?? messages.startIndex
    let launchedHere = messages[runStart..<anchor].contains {
      $0.launches.contains { $0.sessionID == childSessionID }
    }
    if !launchedHere, messages[runStart..<anchor].contains(where: { $0.type == "user" }) {
      return .coveredOrSilent
    }
    var reply: String?
    var settled = false
    for message in messages[(anchor + 1)...] {
      if message.type == "idle" {
        settled = true
        break
      }
      if message.type == "user" || message.completedChildID != nil {
        return reply.map(SubagentRelayOutcome.replied) ?? .coveredOrSilent
      }
      guard message.type == "assistant", !message.text.isEmpty else { continue }
      reply = Self.bounded(message.text, readMore: message.id)
    }
    guard settled else { return .pending }
    return reply.map(SubagentRelayOutcome.replied) ?? .coveredOrSilent
  }

  static func relayedSubagentReply(
    in messages: [OpenCodeRunMessage],
    childSessionID: String
  ) -> String? {
    if case let .replied(reply) = subagentRelayOutcome(in: messages, childSessionID: childSessionID) {
      return reply
    }
    return nil
  }

  /// For a read of an idle session with no prompt of its own: the reply to
  /// its newest prompt, and which of the `tracked` prompts it answers. When
  /// the newest prompts got no text, there is no reply and only they are
  /// answered (they finished without one); otherwise the prompts since the
  /// reply before it, steered in ahead of its text. Earlier prompts had
  /// replies of their own and still speak.
  static func newestReply(
    in items: [OpenCodeTranscriptItem],
    tracked: [String]
  ) -> (reply: String?, promptIDs: Set<String>) {
    func prompt(_ id: String) -> String? { tracked.first { id == $0 || id.hasPrefix($0 + "-") } }
    let last = items.lastIndex { replyText($0) != nil }
    let after = items[(last.map { $0 + 1 } ?? items.startIndex)...]
    // Sent after the last reply, or the session never replied: they finished without text.
    if last == nil || after.contains(where: isPrompt) {
      return (nil, Set(after.compactMap { promptItemID($0).flatMap(prompt) }))
    }
    guard let last, let reply = replyText(items[last]) else { return (nil, []) }
    var ids = Set<String>()
    // Back from the reply to the one before it, past that reply's own
    // earlier text parts (no prompt between them).
    var sawPrompt = false
    for item in items[..<last].reversed() {
      if let id = promptItemID(item) {
        sawPrompt = true
        if let id = prompt(id) { ids.insert(id) }
      } else if sawPrompt, replyText(item) != nil {
        break
      }
    }
    return (Self.bounded(reply, readMore: items[last].id), ids)
  }

  /// How much of a session's final reply the delegator reads.
  static let replyReadLimit = 6_000
  /// How much of one message a `read_session` by `message_id` returns.
  static let messageReadLimit = 12_000
  static let excerptLimit = 400

  /// The text whole when it fits; otherwise cut at a line or word break with
  /// a marker saying how much was left out, never silently mid-item. With
  /// `readMore`, the marker names the message ID that reads the rest.
  static func bounded(_ text: String, limit: Int = replyReadLimit, readMore id: String? = nil) -> String {
    let (kept, left) = cut(text, limit: limit)
    guard left > 0 else { return text }
    return kept + truncationMarker(left, readMore: id)
  }

  /// At most `limit` characters, ending at a line or word break near it,
  /// and how many characters were left out.
  private static func cut(_ text: String, limit: Int) -> (kept: String, left: Int) {
    guard text.count > limit else { return (text, 0) }
    var cut = String(text.prefix(limit))
    // Snap back to a break only near the end, never to the very start.
    let window = min(400, limit / 4)
    let near = { (index: String.Index) in index > cut.startIndex && cut.distance(from: index, to: cut.endIndex) <= window }
    if let line = cut.lastIndex(where: \.isNewline), near(line) {
      cut = String(cut[..<line])
    } else if let word = cut.lastIndex(of: " "), near(word) {
      cut = String(cut[..<word])
    }
    return (cut, text.count - cut.count)
  }

  private static func truncationMarker(_ left: Int, readMore id: String?) -> String {
    guard let id else { return "… (truncated, \(left) more characters)" }
    return "… [truncated: \(left) more characters; call read_session with message_id \"\(id)\" to read all]"
  }

  /// One line of at most `limit` characters. With `readMore`, a cut one says
  /// how much is left and the message ID that reads it all, so a reader never
  /// mistakes it for a reply that was itself cut off.
  static func excerpt(_ text: String, limit: Int = excerptLimit, readMore id: String? = nil) -> String {
    let collapsed = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    guard collapsed.count > limit else { return collapsed }
    guard let id else { return String(collapsed.prefix(limit)) + "…" }
    return String(collapsed.prefix(limit)) + truncationMarker(collapsed.count - limit, readMore: id)
  }
}

nonisolated extension DependencyValues {
  var voiceWork: VoiceWorkClient {
    get { self[VoiceWorkClient.self] }
    set { self[VoiceWorkClient.self] = newValue }
  }
}
