import Foundation

/// Pure state machine for delegated session prompts: tracks which sessions are
/// running, reconciles `/wait` with SSE and `/api/session/active` snapshots,
/// resolves every prompt to an explicit outcome, and gates spoken notices on
/// call phase and speaker quiet time.
nonisolated struct ReplyWatch: Equatable, Sendable {
  /// The shared session-wait policy's attempts (about seven minutes).
  static let maxRetryAttempts = RetryPolicy.sessionWait.maxAttempts ?? 30
  static let maxCompletedHistory = 8

  struct Prompt: Equatable, Identifiable, Sendable {
    var id: String { promptID }
    var promptID: String
    var sessionID: String
    var title: String
    var failures: Int = 0
    /// True once SSE or an active-session snapshot has reported the session
    /// idle and a direct reply fetch is in flight.
    var isFetchingSettledReply = false
    /// `ReplyWatch.userTurns` when it was said: a result landing after the
    /// conversation went on names what it was about.
    var turn = 0
    /// `userTurns` when the delegation that sent it was made, when known;
    /// otherwise it counts from when it was sent.
    var saidTurn: Int?
    /// What was asked, briefly, so a reply answering several requests can name them.
    var topic: String?
    /// Its own read came back (this text, empty for none) while a later
    /// prompt steered into the same run hadn't: the run resolves on that one.
    var ownReply: String?
    /// Set when this is work a watched prompt's session started in the
    /// background (a background subagent), watched in its own session.
    var background: VoiceBackgroundWork?
    /// Set when watching a session's current turn without an iPhone-sent prompt ID
    /// (`ios_voice_watch_session`).
    var readsLatestSessionReply = false

    /// Watched turns not sent as phone-steered prompts in the session's run:
    /// they settle on their own without blocking or absorbing turn prompts.
    var isIndependentWatch: Bool {
      readsLatestSessionReply || background != nil
    }

    init(
      promptID: String,
      sessionID: String,
      title: String,
      failures: Int = 0,
      isFetchingSettledReply: Bool = false,
      topic: String? = nil
    ) {
      self.promptID = promptID
      self.sessionID = sessionID
      self.title = title
      self.failures = failures
      self.isFetchingSettledReply = isFetchingSettledReply
      self.topic = topic
    }

    init(_ sent: VoiceDelegator.SentPrompt, saidTurn: Int? = nil) {
      self.init(promptID: sent.promptID, sessionID: sent.sessionID, title: sent.title, topic: sent.topic)
      self.saidTurn = saidTurn
    }

    /// Background work `title`'s session started for a prompt said at `saidTurn`.
    init(_ work: VoiceBackgroundWork, title: String, saidTurn: Int) {
      self.init(promptID: "background-\(work.sessionID)", sessionID: work.sessionID, title: title, topic: work.description)
      self.saidTurn = saidTurn
      background = work
    }
  }

  enum Outcome: Equatable, Sendable {
    case replied(String)
    case finishedWithoutText
    case replyUnreadable(String)
    case failed(String)
    case unreachable(String)

    var isFailure: Bool {
      switch self {
      case .replied, .finishedWithoutText: false
      case .replyUnreadable, .failed, .unreachable: true
      }
    }

    var contextSummary: String {
      switch self {
      case let .replied(reply):
        "replied: \(VoiceWorkClient.excerpt(LiveContentChunker.collapseCodeBlocks(in: reply), limit: 240))"
      case .finishedWithoutText:
        "finished without a text reply"
      case let .replyUnreadable(reason):
        "finished (reply unreadable: \(reason))"
      case let .failed(message):
        "failed: \(message)"
      case let .unreachable(message):
        "server unreachable: \(message)"
      }
    }

    func logMarker(for title: String, promptID: String? = nil) -> String {
      let to = promptID.map { " to \($0)" } ?? ""
      return switch self {
      case let .replied(reply):
        "Reply from “\(title)”\(to): \(VoiceWorkClient.excerpt(reply, limit: 240))"
      case .finishedWithoutText:
        "“\(title)” finished without text\(promptID.map { " (\($0))" } ?? "")"
      case let .replyUnreadable(reason):
        "“\(title)” reply unreadable: \(reason)"
      case let .failed(message):
        "“\(title)” failed: \(message)"
      case let .unreachable(message):
        "Gave up waiting on “\(title)”: \(message)"
      }
    }
  }

  struct Completed: Equatable, Identifiable, Sendable {
    var id: String { promptID }
    var promptID: String
    var sessionID: String
    var title: String
    var outcome: Outcome
    /// What the background work was, for background work's result.
    var background: String? = nil
  }

  /// A result waiting to be announced. Its text is written as it goes out,
  /// so it says what the delegator reported for the same run by then.
  struct HeldNotice: Equatable, Identifiable, Sendable {
    var id: String { promptID }
    var promptID: String
    /// Every prompt it answers (one, or several that settled in one run).
    var promptIDs: [String]
    var sessionID: String
    var title: String
    var outcome: Outcome
    var topics: [String]
    var turn: Int
    /// Set while it's held for a delegator request.
    var deferralKey: String? = nil
    /// The running delegator requests that read its session or are waiting
    /// on it: it waits for their answer, up to `claimedResultLimit`. Empty
    /// while held only behind other foreground delegator turns.
    var heldBy: Set<String> = []
    /// The background work, when it's background work's result: a request
    /// reading the session that started it holds it too.
    var background: VoiceBackgroundWork? = nil

    /// Without the prompts in `answered`, unless that would leave none.
    /// Its own session's, or background work the session started.
    func isAbout(_ sessionID: String) -> Bool {
      self.sessionID == sessionID || background?.parentSessionID == sessionID
    }

    func removing(_ answered: Set<String>) -> HeldNotice {
      let kept = promptIDs.indices.filter { !answered.contains(promptIDs[$0]) }
      guard !kept.isEmpty, kept.count < promptIDs.count else { return self }
      var notice = self
      notice.promptIDs = kept.map { promptIDs[$0] }
      if topics.count == promptIDs.count { notice.topics = kept.map { topics[$0] } }
      notice.promptID = notice.promptIDs.last ?? promptID
      return notice
    }
  }

  /// What the delegator reported for a session's run, kept only while
  /// results of that same run are still to be announced.
  struct DelegatorReply: Equatable, Sendable {
    var reply: String
    var promptIDs: Set<String>
  }

  enum CallPhase: String, Equatable, Sendable {
    case connecting
    case live
    case ending
    case ended
  }

  enum SettlementSource: String, Equatable, Sendable {
    case sse
    case stepEnded = "step"
    case snapshot
    case reconnect
  }

  enum WaitError: Equatable, Sendable {
    case retryable(String)
    case replyUnreadable(String)
    case failed(String)

    init(_ error: OpenCodeClientError) {
      if error.message == "The voice request is no longer in the recent transcript."
        || error.message.hasPrefix("Couldn’t decode ") {
        self = .replyUnreadable(error.message)
      } else if error.isRetryableWaitError {
        self = .retryable(error.message)
      } else {
        self = .failed(error.message)
      }
    }
  }

  enum LogEntry: Equatable, Sendable {
    case watchStarted(promptID: String, sessionID: String, title: String)
    case settled(promptID: String, title: String, source: SettlementSource)
    case retry(promptID: String, title: String, attempt: Int, error: String)
    case resolved(promptID: String, title: String, outcome: Outcome)
    case noticeSuppressed(title: String)
    case noticeDropped(title: String, phase: CallPhase)
  }

  enum Effect: Equatable, Sendable {
    case startWait(Prompt)
    case fetchSettledReply(Prompt, source: SettlementSource)
    case probeStepEnded(Prompt)
    case retryWait(Prompt, delaySeconds: Int)
    case cancelWatch(promptID: String)
    case refreshActiveSessions(source: SettlementSource)
    case announce(sessionID: String, promptIDs: [String], text: String)
    /// A result held for a delegator request goes out after this long anyway
    /// (`deferralExpired`), or the timer is cancelled once it's released.
    case expireDeferral(key: String, after: Duration)
    case cancelDeferralExpiry(key: String)
    /// Drops held announcements that answer only these prompts.
    case cancelWireAnnouncements(promptIDs: [String])
    /// A prompt's run finished: background work it started that's still
    /// running is watched too (`sent`), so its result is spoken when it lands.
    case findBackgroundWork(sessionID: String, promptID: String, title: String, turn: Int, reply: String?)
    case log(LogEntry)
  }

  enum Event: Equatable, Sendable {
    case sent([Prompt])
    /// Prompts one delegation sent for turns said before its latest
    /// (`heldBackTurns`): each counts from its own turn.
    case heldBack([String: Int])
    case sseStepEnded(sessionID: String)
    case sseExecutionEnded(sessionID: String, source: SettlementSource = .sse)
    case activeSessionsSnapshot(Set<String>, source: SettlementSource = .snapshot)
    case waitSucceeded(promptID: String, reply: String?)
    case waitFailed(promptID: String, WaitError, sessionStillActive: Bool? = nil)
    /// A newer steer into the same session replaced this prompt: cancel its
    /// watch so only the latest steer's settled reply speaks.
    case superseded(promptID: String)
    case reconnected
    case callPhaseChanged(CallPhase)
    /// A delegator request read `reply` for exactly these prompts (the ones it
    /// waited on or read the reply to); other prompts in the session still
    /// speak. It counts once the request's answer is spoken (`delegatorFinished`).
    case delegatorAnswered(sessionID: String, reply: String? = nil, promptIDs: [String], requestID: String)
    /// A delegator request started, or finished with the answer the voice
    /// speaks (nil when it failed: then nothing it read counts as told).
    /// A result from a session it read or is waiting on waits for it, so the
    /// answer and the result never say the same thing twice.
    case delegatorStarted(requestID: String)
    case delegatorFinished(requestID: String, spoken: String?)
    /// A delegator request began or ended a `wait_for_session` on a session.
    case delegatorWaiting(sessionID: String, requestID: String, isWaiting: Bool)
    /// A held result's deadline (`claimedResultLimit` from arrival) ran out: it speaks now.
    case deferralExpired(key: String)
  }

  /// What a delegator request read for a session, applied once it answers.
  struct PendingAnswer: Equatable, Sendable {
    var sessionID: String
    var reply: String?
    var promptIDs: [String]
  }

  private(set) var watched: [Prompt] = []
  private(set) var completed: [Completed] = []
  private(set) var resolvedPromptIDs: Set<String> = []
  private(set) var connectingNotices: [HeldNotice] = []
  /// What the delegator reported for a session's run, so a reply from the
  /// same run asks only for the rest.
  private(set) var delegatorReplies: [String: DelegatorReply] = [:]
  /// Results held for a delegator request that read their session or is
  /// waiting on it.
  private(set) var deferredNotices: [HeldNotice] = []
  /// Delegator requests running, what each has read so far, and the
  /// sessions each is waiting on.
  private(set) var delegatorsInFlight: Set<String> = []
  private(set) var pendingAnswers: [String: [PendingAnswer]] = [:]
  private(set) var delegatorWaits: [String: Set<String>] = [:]
  /// Final user turns and delegations so far this call, so a result can say
  /// which earlier request it answers.
  private(set) var userTurns = 0
  var activeSessionIDs: Set<String> = []
  var callPhase: CallPhase = .connecting

  init(
    watched: [Prompt] = [],
    completed: [Completed] = [],
    activeSessionIDs: Set<String> = [],
    callPhase: CallPhase = .connecting
  ) {
    self.watched = watched
    self.completed = completed
    self.resolvedPromptIDs = Set(completed.map(\.promptID))
    self.activeSessionIDs = activeSessionIDs
    self.callPhase = callPhase
  }

  /// The user finished a turn or a delegation started: results for earlier
  /// requests name what they were about.
  mutating func noteUserActed() {
    userTurns += 1
  }

  func isWatching(sessionID: String) -> Bool {
    watched.contains { $0.sessionID == sessionID }
  }

  func awaitsParentRelay(of sessionID: String) -> Bool {
    watched.contains { $0.background?.parentSessionID == sessionID }
  }

  func hasSettledWatch(activeSessionIDs: Set<String>) -> Bool {
    watched.contains { !activeSessionIDs.contains($0.sessionID) && !$0.isFetchingSettledReply }
  }

  func isSessionRunning(_ sessionID: String) -> Bool {
    activeSessionIDs.contains(sessionID) || isWatching(sessionID: sessionID)
  }

  /// Pure status header for the delegator's request context, derived from live
  /// session run state, tracked prompts, and recent completions rather than
  /// whether another delegator tool turn is in flight.
  func statusSummary(
    viewing: OpenCodeSession?,
    needsInput: Bool = false,
    draftDirectory: String,
    hasDirectVoiceWork: Bool = false,
    otherDelegatorRequestsInFlight: Int = 0,
    screen: VoiceScreenVisibility = .notLooking
  ) -> String {
    var lines: [String] = []
    if let viewing {
      let running = isSessionRunning(viewing.id) || hasDirectVoiceWork
      let place = "session \"\(viewing.title)\" (id \(viewing.id), project \(VoiceDelegatorWorkspace.folder(viewing.directory)), \(running ? "working" : "idle"))."
      var line = screen == .visible ? "The user is viewing \(place)" : "The call is attached to \(place)"
      if needsInput {
        line += " It is waiting on a pending request: the user's approval or answer goes through list_requests and answer_question or reply_permission, never send_message."
      }
      lines.append(line)
    } else {
      lines.append(screen == .visible
        ? "The user is on a new, empty session draft in the project folder \(draftDirectory)."
        : "The call is on a new, empty session draft in the project folder \(draftDirectory).")
    }
    if let unseen = screen.unseenNote { lines.append(unseen) }
    if !watched.isEmpty || !completed.isEmpty {
      lines.append("Tracked session work from this call:")
      for prompt in watched {
        if let work = prompt.background {
          lines.append("- Background work “\(work.description)” that \"\(prompt.title)\" started (subagent session id \(prompt.sessionID)): working; its result is spoken when it lands.")
          continue
        }
        let liveState = activeSessionIDs.contains(prompt.sessionID) ? "active on server" : "finishing / checking reply"
        lines.append("- \"\(prompt.title)\" (id \(prompt.sessionID), prompt \(prompt.promptID)): working (live status: \(liveState)).")
      }
      for item in completed.suffix(4) {
        // An excerpt, not the reply: read_session has all of it.
        let more = item.outcome.contextSummary.hasSuffix("…") ? " (excerpt; read_session of that session has the whole reply)" : ""
        if let work = item.background {
          lines.append("- Background work “\(work)” that \"\(item.title)\" started (subagent session id \(item.sessionID)): finished — \(item.outcome.contextSummary)\(more)")
          continue
        }
        lines.append("- \"\(item.title)\" (id \(item.sessionID), prompt \(item.promptID)): finished — \(item.outcome.contextSummary)\(more)")
      }
    }
    if otherDelegatorRequestsInFlight > 0 {
      lines.append("Other voice delegator requests currently in flight: \(otherDelegatorRequestsInFlight).")
    }
    return lines.joined(separator: "\n")
  }

  mutating func setSessionActive(_ sessionID: String, _ isActive: Bool) {
    if isActive {
      activeSessionIDs.insert(sessionID)
    } else {
      activeSessionIDs.remove(sessionID)
    }
  }

  mutating func removeCompleted(promptIDs: Set<String>) {
    completed.removeAll { promptIDs.contains($0.promptID) }
  }

  /// Value-returning `step`, for the table-driven state machine tests.
  func transition(_ event: Event) -> (ReplyWatch, [Effect]) {
    var next = self
    let effects = next.step(event)
    return (next, effects)
  }

  mutating func step(_ event: Event) -> [Effect] {
    switch event {
    case let .sent(prompts):
      var effects: [Effect] = []
      for var prompt in prompts {
        guard !watched.contains(where: { $0.promptID == prompt.promptID }),
              !resolvedPromptIDs.contains(prompt.promptID)
        else { continue }
        prompt.turn = min(prompt.saidTurn ?? userTurns, userTurns)
        watched.append(prompt)
        activeSessionIDs.insert(prompt.sessionID)
        effects.append(.log(.watchStarted(promptID: prompt.promptID, sessionID: prompt.sessionID, title: prompt.title)))
        effects.append(.startWait(prompt))
      }
      return effects

    case let .heldBack(turns):
      for index in watched.indices {
        if let turn = turns[watched[index].promptID] { watched[index].turn = min(watched[index].turn, turn) }
      }
      for index in deferredNotices.indices { restamp(&deferredNotices[index], turns) }
      for index in connectingNotices.indices { restamp(&connectingNotices[index], turns) }
      return []

    case let .sseExecutionEnded(sessionID, source):
      activeSessionIDs.remove(sessionID)
      let settled = fetchSettled(source: source) { $0.sessionID == sessionID }
      let relayed = watched.filter {
        $0.background?.parentSessionID == sessionID && $0.isFetchingSettledReply && $0.failures > 0
      }.map { Effect.fetchSettledReply($0, source: source) }
      return settled + relayed

    case let .sseStepEnded(sessionID):
      return watched
        .filter { $0.sessionID == sessionID && !$0.isFetchingSettledReply }
        .map(Effect.probeStepEnded)

    case let .activeSessionsSnapshot(ids, source):
      activeSessionIDs = ids
      return fetchSettled(source: source) { !ids.contains($0.sessionID) }

    case let .waitSucceeded(promptID, reply):
      guard let index = watched.firstIndex(where: { $0.promptID == promptID }) else { return [] }
      let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if watched[index].isIndependentWatch {
        let prompt = watched.remove(at: index)
        if !watched.contains(where: { $0.sessionID == prompt.sessionID }) {
          activeSessionIDs.remove(prompt.sessionID)
        }
        return resolve(prompt: prompt, outcome: trimmed.isEmpty ? .finishedWithoutText : .replied(trimmed))
      }
      watched[index].ownReply = trimmed
      // A read lands once the session is idle, so every prompt sent there
      // settled into this run, and each one's own read lands too. The run
      // resolves, as one notice, once they all have: its reply comes after
      // its last prompt, with any earlier text that doesn't repeat it.
      let sessionID = watched[index].sessionID
      guard watched.allSatisfy({ $0.sessionID != sessionID || $0.isIndependentWatch || $0.ownReply != nil }) else { return [] }
      return resolveRun(sessionID)

    case let .waitFailed(promptID, error, sessionStillActive):
      guard let index = watched.firstIndex(where: { $0.promptID == promptID }) else { return [] }
      switch error {
      case let .retryable(message):
        if sessionStillActive == false, !watched[index].isFetchingSettledReply {
          activeSessionIDs.remove(watched[index].sessionID)
          return fetchSettled(source: .snapshot) { $0.promptID == promptID }
        }
        watched[index].failures += 1
        let attempt = watched[index].failures
        if attempt < Self.maxRetryAttempts {
          let delaySeconds = Int(RetryPolicy.sessionWait.ceiling(beforeRetry: attempt).components.seconds)
          let prompt = watched[index]
          return [
            .log(.retry(promptID: prompt.promptID, title: prompt.title, attempt: attempt, error: message)),
            .retryWait(prompt, delaySeconds: delaySeconds),
          ]
        }
        let prompt = watched.remove(at: index)
        return resolve(prompt: prompt, outcome: .unreachable(message)) + resolveAnsweredRest(prompt.sessionID)

      case let .replyUnreadable(reason):
        return failWatched(at: index, outcome: .replyUnreadable(reason))

      case let .failed(message):
        return failWatched(at: index, outcome: .failed(message))
      }

    case let .superseded(promptID):
      guard let index = watched.firstIndex(where: { $0.promptID == promptID }) else { return [] }
      let prompt = watched.remove(at: index)
      resolvedPromptIDs.insert(prompt.promptID)
      return [.cancelWatch(promptID: prompt.promptID)] + resolveAnsweredRest(prompt.sessionID)

    case .reconnected:
      guard !watched.isEmpty else { return [] }
      return [.refreshActiveSessions(source: .reconnect)]

    case let .callPhaseChanged(newPhase):
      callPhase = newPhase
      switch newPhase {
      case .connecting, .ending:
        return []
      case .live:
        let queued = connectingNotices
        connectingNotices = []
        var effects: [Effect] = []
        for notice in queued { effects.append(announcement(notice)) }
        pruneDelegatorReplies()
        return effects
      case .ended:
        let cancelled = watched.map { Effect.cancelWatch(promptID: $0.promptID) }
        watched = []
        connectingNotices = []
        delegatorReplies = [:]
        let timers = deferredNotices.compactMap(\.deferralKey).map { Effect.cancelDeferralExpiry(key: $0) }
        deferredNotices = []
        delegatorsInFlight = []
        pendingAnswers = [:]
        delegatorWaits = [:]
        return cancelled + timers
      }

    case let .delegatorStarted(requestID):
      delegatorsInFlight.insert(requestID)
      return []

    case let .delegatorFinished(requestID, spoken):
      delegatorsInFlight.remove(requestID)
      delegatorWaits[requestID] = nil
      let answers = pendingAnswers.removeValue(forKey: requestID) ?? []
      var effects: [Effect] = []
      // Only an answer the voice speaks covers what the request read.
      if let spoken {
        for answer in answers { effects += apply(answer, spoken: spoken) }
      }
      // What it held speaks, unless another request holds it too. Results in
      // their grace keep it while another request runs (it may read them);
      // with none left running, nothing can, so they speak now.
      let noneRunning = delegatorsInFlight.isEmpty
      return effects + release { notice in
        notice.heldBy.remove(requestID) != nil || noneRunning
      }

    case let .delegatorAnswered(sessionID, reply, promptIDs, requestID):
      // Only a running request's read counts; one from a finished request
      // would never be applied.
      guard delegatorsInFlight.contains(requestID) else { return [] }
      activeSessionIDs.remove(sessionID)
      pendingAnswers[requestID, default: []].append(PendingAnswer(sessionID: sessionID, reply: reply, promptIDs: promptIDs))
      return claim(sessionID: sessionID, by: requestID)

    case let .delegatorWaiting(sessionID, requestID, isWaiting):
      guard delegatorsInFlight.contains(requestID) else { return [] }
      if isWaiting {
        delegatorWaits[requestID, default: []].insert(sessionID)
        return claim(sessionID: sessionID, by: requestID)
      }
      delegatorWaits[requestID]?.remove(sessionID)
      // A wait that read the reply still holds it through that read.
      guard pendingAnswers[requestID]?.contains(where: { $0.sessionID == sessionID }) != true else { return [] }
      return release { notice in
        notice.isAbout(sessionID) && notice.heldBy.remove(requestID) != nil
      }

    case let .deferralExpired(key):
      guard let index = deferredNotices.firstIndex(where: { $0.deferralKey == key }) else { return [] }
      let notice = deferredNotices.remove(at: index)
      if callPhase == .ending || callPhase == .ended {
        return [.log(.noticeDropped(title: notice.title, phase: callPhase))]
      }
      let effect = announcement(notice)
      pruneDelegatorReplies()
      return [effect]
    }
  }

  /// The running requests that read this session's run or are waiting on
  /// it: their answer will speak for it.
  func claimers(of sessionID: String) -> Set<String> {
    delegatorsInFlight.filter { request in
      delegatorWaits[request]?.contains(sessionID) == true
        || pendingAnswers[request]?.contains { $0.sessionID == sessionID } == true
    }
  }

  /// A request read this session or began waiting on it: its held results
  /// wait for that request now, keeping the single `claimedResultLimit`
  /// deadline started when each notice arrived.
  private mutating func claim(sessionID: String, by requestID: String) -> [Effect] {
    guard delegatorsInFlight.contains(requestID) else { return [] }
    for index in deferredNotices.indices where deferredNotices[index].isAbout(sessionID) {
      deferredNotices[index].heldBy.insert(requestID)
    }
    return []
  }

  /// Speaks the held results `releases` picks (it may update a notice's
  /// holders) that no running request holds any more.
  private mutating func release(_ releases: (inout HeldNotice) -> Bool) -> [Effect] {
    var effects: [Effect] = []
    var kept: [HeldNotice] = []
    for var notice in deferredNotices {
      guard releases(&notice), notice.heldBy.isDisjoint(with: delegatorsInFlight) else {
        kept.append(notice)
        continue
      }
      if let key = notice.deferralKey { effects.append(.cancelDeferralExpiry(key: key)) }
      if callPhase == .ending || callPhase == .ended {
        effects.append(.log(.noticeDropped(title: notice.title, phase: callPhase)))
      } else {
        effects.append(announcement(notice))
      }
    }
    deferredNotices = kept
    pruneDelegatorReplies()
    return effects
  }

  /// A delegator answer covering what its request read: those prompts are
  /// resolved without a notice, their held results cancelled, and what it
  /// said is kept for results of the same run still to come.
  private mutating func apply(_ answer: PendingAnswer, spoken: String) -> [Effect] {
    let sessionID = answer.sessionID, reply = answer.reply, promptIDs = answer.promptIDs
    var effects: [Effect] = []
    let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let outcome: Outcome = trimmed.isEmpty ? .finishedWithoutText : .replied(trimmed)
    let answered = Set(promptIDs)
    let matching = watched.filter { answered.contains($0.promptID) }
    watched.removeAll { answered.contains($0.promptID) }
    activeSessionIDs.remove(sessionID)
    // The session is idle: what is still to come from it is this run's.
    let unspoken = Set(watched.filter { $0.sessionID == sessionID }.map(\.promptID))
      .union((deferredNotices + connectingNotices).filter { $0.sessionID == sessionID }.flatMap(\.promptIDs))
      .subtracting(answered)
    let told = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
    if !told.isEmpty, !unspoken.isEmpty {
      delegatorReplies[sessionID] = DelegatorReply(reply: VoiceWorkClient.excerpt(told, limit: 300), promptIDs: unspoken)
    }
    for prompt in matching {
      effects += recordCompleted(prompt, outcome: outcome)
      effects.append(.log(.noticeSuppressed(title: prompt.title)))
    }
    effects += findBackgroundWork(startedBy: matching, outcome: outcome)
    let covered = { (notice: HeldNotice) in
      if notice.promptIDs.allSatisfy(answered.contains) { return true }
      if notice.background?.parentSessionID == sessionID,
         case let .replied(bgText) = notice.outcome,
         VoiceWorkClient.isRead(bgText, in: reply) || VoiceWorkClient.isRead(bgText, in: spoken) {
        return true
      }
      return false
    }
    let suppressed = (connectingNotices + deferredNotices).filter(covered)
    for key in deferredNotices.filter(covered).compactMap(\.deferralKey) {
      effects.append(.cancelDeferralExpiry(key: key))
    }
    connectingNotices.removeAll(where: covered)
    deferredNotices.removeAll(where: covered)
    // A held notice for a run the answer covered in part names only the rest.
    connectingNotices = connectingNotices.map { $0.removing(answered) }
    deferredNotices = deferredNotices.map { $0.removing(answered) }
    for notice in suppressed {
      effects.append(.log(.noticeSuppressed(title: notice.title)))
    }
    if !promptIDs.isEmpty {
      effects.append(.cancelWireAnnouncements(promptIDs: promptIDs))
    }
    // Earlier prompts of the run waiting on one the delegator just answered.
    effects += resolveAnsweredRest(sessionID)
    pruneDelegatorReplies()
    return effects
  }

  private mutating func fetchSettled(
    source: SettlementSource,
    where predicate: (Prompt) -> Bool
  ) -> [Effect] {
    var effects: [Effect] = []
    for index in watched.indices where !watched[index].isFetchingSettledReply && predicate(watched[index]) {
      watched[index].isFetchingSettledReply = true
      let prompt = watched[index]
      effects.append(.log(.settled(promptID: prompt.promptID, title: prompt.title, source: source)))
      effects.append(.fetchSettledReply(prompt, source: source))
    }
    return effects
  }

  private mutating func failWatched(at index: Int, outcome: Outcome) -> [Effect] {
    let prompt = watched.remove(at: index)
    if !watched.contains(where: { $0.sessionID == prompt.sessionID }) {
      activeSessionIDs.remove(prompt.sessionID)
    }
    return resolve(prompt: prompt, outcome: outcome) + resolveAnsweredRest(prompt.sessionID)
  }

  private mutating func recordCompleted(_ prompt: Prompt, outcome: Outcome, logged: Outcome? = nil) -> [Effect] {
    resolvedPromptIDs.insert(prompt.promptID)
    completed.append(Completed(promptID: prompt.promptID, sessionID: prompt.sessionID, title: prompt.title, outcome: outcome, background: prompt.background?.description))
    if completed.count > Self.maxCompletedHistory {
      completed.removeFirst(completed.count - Self.maxCompletedHistory)
    }
    return [
      .cancelWatch(promptID: prompt.promptID),
      .log(.resolved(promptID: prompt.promptID, title: prompt.title, outcome: logged ?? outcome)),
    ]
  }

  private mutating func resolve(prompt: Prompt, outcome: Outcome) -> [Effect] {
    resolve(prompts: [prompt], outcome: outcome)
  }

  /// Resolves every watched prompt of a session's run with the reply after
  /// its last prompt, keeping any earlier text the final reply doesn't repeat.
  private mutating func resolveRun(_ sessionID: String) -> [Effect] {
    let run = watched.filter { $0.sessionID == sessionID && !$0.isIndependentWatch }
    guard !run.isEmpty else { return [] }
    watched.removeAll { $0.sessionID == sessionID && !$0.isIndependentWatch }
    if !watched.contains(where: { $0.sessionID == sessionID }) {
      activeSessionIDs.remove(sessionID)
    }
    // Prompts after the run's last text got no reply: an earlier prompt's
    // reply, written before they arrived, never answers them.
    guard let lastAnswered = run.lastIndex(where: { $0.ownReply?.isEmpty == false }) else {
      return resolve(prompts: run, outcome: .finishedWithoutText)
    }
    let answered = Array(run[...lastAnswered])
    let unanswered = Array(run[(lastAnswered + 1)...])
    let final = answered.last?.ownReply ?? ""
    var parts: [String] = []
    for text in answered.dropLast().compactMap(\.ownReply) where !text.isEmpty && !final.contains(text) && !parts.contains(text) {
      parts.append(text)
    }
    let text = (parts + [final]).joined(separator: "\n\n")
    let effects = resolve(prompts: answered, outcome: .replied(text))
    return unanswered.isEmpty ? effects : effects + resolve(prompts: unanswered, outcome: .finishedWithoutText)
  }

  /// A run that finished may have started background work that outlives it
  /// (a background subagent): its first prompt anchors the search, so the
  /// whole run is covered. A failed run, background work's own result, and
  /// a call that's ending start nothing.
  private func findBackgroundWork(startedBy prompts: [Prompt], outcome: Outcome) -> [Effect] {
    guard !outcome.isFailure, callPhase == .live || callPhase == .connecting,
          let first = prompts.first(where: { $0.background == nil })
    else { return [] }
    let reply: String? = if case let .replied(text) = outcome { text } else { nil }
    return [.findBackgroundWork(sessionID: first.sessionID, promptID: first.promptID, title: first.title, turn: first.turn, reply: reply)]
  }

  /// Earlier prompts of a run whose own reads already landed, once its last
  /// prompt left another way (a failure, or the delegator answering it).
  private mutating func resolveAnsweredRest(_ sessionID: String) -> [Effect] {
    let rest = watched.filter { $0.sessionID == sessionID && !$0.isIndependentWatch }
    guard !rest.isEmpty, rest.allSatisfy({ $0.ownReply != nil }) else { return [] }
    return resolveRun(sessionID)
  }

  /// Resolves prompts one reply answers, with one notice for them all.
  private mutating func resolve(prompts: [Prompt], outcome: Outcome) -> [Effect] {
    guard let prompt = prompts.last else { return [] }
    var effects: [Effect] = []
    for item in prompts {
      // The call log shows each prompt's own reply: the run's text leads
      // with its earliest, which read as every prompt's answer.
      var logged = outcome
      if prompts.count > 1, case .replied = outcome, let own = item.ownReply {
        logged = own.isEmpty ? .finishedWithoutText : .replied(own)
      }
      effects += recordCompleted(item, outcome: outcome, logged: logged)
    }
    let notice = HeldNotice(
      promptID: prompt.promptID,
      promptIDs: prompts.map(\.promptID),
      sessionID: prompt.sessionID,
      title: prompt.title,
      outcome: outcome,
      topics: prompts.map { $0.topic ?? Self.untitledTopic($0.title) },
      turn: prompts.map(\.turn).min() ?? prompt.turn,
      background: prompt.background
    )
    switch callPhase {
    case .connecting:
      connectingNotices.append(notice)
    case .live where !delegatorsInFlight.isEmpty, .ending where !delegatorsInFlight.isEmpty:
      // A running request that read this run, or is waiting on it, tells
      // the user in its answer, and this then says only the rest. Unclaimed
      // notices from other sessions also wait while a foreground request is
      // running, releasing as soon as none is left (capped at `claimedResultLimit`).
      var held = notice
      held.deferralKey = notice.promptID
      held.heldBy = claimers(of: notice.sessionID).union(notice.background.map { claimers(of: $0.parentSessionID) } ?? [])
      deferredNotices.append(held)
      effects.append(.expireDeferral(key: notice.promptID, after: Self.claimedResultLimit))
    case .live:
      // Spoken now: the call holds it only so it doesn't cut off speech.
      effects.append(announcement(notice))
      pruneDelegatorReplies()
    case .ending, .ended:
      effects.append(.log(.noticeDropped(title: prompt.title, phase: callPhase)))
    }
    return effects + findBackgroundWork(startedBy: prompts, outcome: outcome)
  }

  /// The notice as it goes out: what the delegator already said of the same
  /// run, and which request it answers once the conversation went on.
  private mutating func announcement(_ notice: HeldNotice) -> Effect {
    var alreadyTold: String?
    if let told = delegatorReplies[notice.sessionID], !told.promptIDs.isDisjoint(with: notice.promptIDs) {
      alreadyTold = told.reply
      delegatorReplies[notice.sessionID]?.promptIDs.subtract(notice.promptIDs)
    }
    var text = notice.outcome.notice(for: notice.title, answering: notice.topics, alreadyTold: alreadyTold, background: notice.background?.description)
    if userTurns > notice.turn {
      // Several topics are already named in the notice.
      let topic = notice.topics.count == 1 ? notice.topics.first.flatMap { $0 == Self.untitledTopic(notice.title) ? nil : $0 } : nil
      text = VoiceHandoff.earlierRequest(text, topic: topic)
    }
    return .announce(sessionID: notice.sessionID, promptIDs: notice.promptIDs, text: text)
  }

  /// Forgets what the delegator reported once nothing of that run is left.
  private mutating func pruneDelegatorReplies() {
    let pending = Set(watched.map(\.promptID)).union((deferredNotices + connectingNotices).flatMap(\.promptIDs))
    for (sessionID, told) in delegatorReplies where told.promptIDs.isDisjoint(with: pending) {
      delegatorReplies[sessionID] = nil
    }
  }

  private func restamp(_ notice: inout HeldNotice, _ turns: [String: Int]) {
    if let turn = notice.promptIDs.compactMap({ turns[$0] }).min() { notice.turn = min(notice.turn, turn) }
  }

  /// The prompts of one delegation that answer a turn said before its
  /// latest, each with that turn. GPT-Live can hold a request back and hand
  /// it over with the next turn's, so one delegation carries several turns.
  /// Every prompt counts from the delegation (`now`) unless it's
  /// unambiguous: it shares two or more words with exactly one earlier turn
  /// and none with any other, and every turn after that one is another
  /// prompt's in the same way. A later turn no other prompt answers may be
  /// a correction (“Actually, Alice's instead”), so the prompt is fresh:
  /// a fresh answer led as an old one is worse than a missed lead.
  static func heldBackTurns(_ prompts: [(promptID: String, topic: String?)], among turns: [String], now: Int) -> [String: Int] {
    guard turns.count > 1, prompts.count > 1 else { return [:] }
    let words = turns.map(turnWords)
    let owned: [Int?] = prompts.map { prompt in
      guard let topic = prompt.topic else { return nil }
      let asked = turnWords(topic)
      let shared = words.map { asked.intersection($0).count }
      let matched = shared.indices.filter { shared[$0] > 0 }
      guard matched.count == 1, let turn = matched.first, shared[turn] >= 2 else { return nil }
      return turn
    }
    var stamps: [String: Int] = [:]
    for (index, prompt) in prompts.enumerated() {
      guard let turn = owned[index], turn < turns.count - 1 else { continue }
      let laterAreOthers = (turn + 1..<turns.count).allSatisfy { later in
        owned.indices.contains { $0 != index && owned[$0] == later }
      }
      if laterAreOthers { stamps[prompt.promptID] = now - (turns.count - 1 - turn) }
    }
    return stamps
  }

  private static let commonWords: Set<String> = [
    "the", "and", "for", "with", "this", "that", "you", "your", "what", "can", "please",
    "ask", "tell", "session", "okay", "also", "about", "it's", "from", "have", "are", "was",
    "actually", "instead", "just", "now", "check", "one", "other",
  ]

  /// Words of three or more letters, lowercased, possessives dropped.
  private static func turnWords(_ text: String) -> Set<String> {
    Set(text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
      .map { word in
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        return trimmed.hasSuffix("'s") ? String(trimmed.dropLast(2)) : trimmed
      }
      .filter { $0.count >= 3 && !commonWords.contains($0) })
  }

  static func untitledTopic(_ title: String) -> String {
    "an earlier request in “\(title)”"
  }

  static func milliseconds(_ duration: Duration) -> Int {
    max(0, Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000))
  }
}
