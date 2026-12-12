import ComposableArchitecture
import Foundation

/// Whether the user can see the app during a call. Ryan's call (Nov 17):
/// every request said "The user is viewing session …" with the phone
/// locked, and after he said he wasn't looking, so answers pointed at a
/// screen nobody saw instead of saying what changed. Ryan (Nov 19): the
/// user may be walking, driving or doing several things at once, so a call
/// assumes they aren't looking until they say they are.
nonisolated enum VoiceScreenVisibility: Equatable, Sendable {
  /// The app is in front and the user said, this call, that they're looking.
  case visible
  /// The app is in the background: the phone is locked or another app is in front.
  case appHidden
  /// The app is in front, but the user hasn't said they're looking at it
  /// (or said they stopped): the default.
  case notLooking

  var userSeesScreen: Bool { self == .visible }

  /// What the delegator is told while the user can't see the screen.
  var unseenNote: String? {
    switch self {
    case .visible:
      return nil
    case .appHidden:
      return "The user can't see the screen right now (the phone is locked or the app is in the background): \(Self.inWords)"
    case .notLooking:
      return "Assume the user isn't looking at the screen (they haven't said they are): \(Self.inWords)"
    }
  }

  private static let inWords = "refer to sessions by name and describe results in words (what changed, the key lines, counts), never \"as you can see\" or anything on screen."
}

extension VoiceFeature.State {
  /// Seen only when the app is in front and the user said they're looking.
  var screenVisibility: VoiceScreenVisibility {
    if !isAppVisible { return .appHidden }
    return userLooking ? .visible : .notLooking
  }

  func viewingSession(at date: Date) -> OpenCodeSession? {
    target.sessionID.map {
      OpenCodeSession(id: $0, title: sessionTitle, projectID: "", directory: target.directory, updatedAt: date)
    }
  }

  /// Adopts the session created for the current draft without treating it as a move.
  mutating func adoptDraftSession(_ session: OpenCodeSession) {
    target.sessionID = session.id
    draftSessionID = nil
    if let title = Self.usableTitle(session.title) {
      sessionTitle = title
    }
    adoptedDraftSessionID = session.id
    if phase == .live, startedTarget?.sessionID == nil, startedTarget?.directory == session.directory {
      startedTarget?.sessionID = session.id
    }
  }

  func isSessionExplained(_ sessionID: String, at date: Date) -> Bool {
    guard let handoff = handoffs[sessionID] else { return false }
    return date.timeIntervalSince(handoff.lastDelegationAt) <= VoiceHandoff.headerLapse
      && handoff.compactionID == compactions[sessionID]
  }

  func explainedSessionIDs(at date: Date) -> Set<String> {
    Set(handoffs.keys.filter { isSessionExplained($0, at: date) })
  }

  mutating func recordHandoff(sessionID: String, at date: Date) {
    handoffs[sessionID] = Handoff(lastDelegationAt: date, compactionID: compactions[sessionID])
  }
}

extension VoiceFeature {
  /// The user's saved servers, most recent first: the delegator can read
  /// sessions on any of them, each with its own credentials.
  static var savedServers: [OpenCodeServer] {
    @Shared(.savedServers) var servers
    @Shared(.savedServer) var current
    return servers + [current].compactMap { $0 }
  }

  /// How long optional context (a session's recent messages) may hold back
  /// a call's start or its instructions after a move.
  nonisolated static let contextDeadline: Duration = .milliseconds(600)

  /// The work's result, or nil if it takes longer than `limit`.
  nonisolated static func bounded<Value: Sendable>(
    _ limit: Duration, _ work: @escaping @Sendable () async -> Value
  ) async -> Value? {
    await withTaskGroup(of: Value?.self) { group in
      group.addTask { await work() }
      group.addTask { try? await Task.sleep(for: limit); return nil }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  func fetchRecentMessages(for target: VoiceWorkTarget) async -> [String] {
    guard let sessionID = target.sessionID else { return [] }
    return await Self.bounded(Self.contextDeadline) {
      (try? await voiceWork.recentMessages(target.server, sessionID, 12)) ?? []
    } ?? []
  }

  /// The app came to the front or left it, or the delegator recorded the
  /// user saying they're looking at the screen (or have stopped).
  func noteScreenVisibility(from before: VoiceScreenVisibility, _ state: State) -> Effect<Action> {
    let after = state.screenVisibility
    guard after != before, !state.phase.isTerminal else { return .none }
    if let recorder = voiceCallLog.recorder, let log = state.callLogID {
      recorder.note(log, .marker, after == .visible ? "The user can see the screen" : "The user can't see the screen (\(after == .appHidden ? "app in the background" : "not said to be looking"))")
    }
    guard state.phase == .live else { return .none }
    // The voice model hears only a change in whether the user sees the
    // screen; GPT-Live gets a short delta, Realtime and Grok new instructions.
    let voiceModel = before.userSeesScreen != after.userSeesScreen
      ? sendInstructions(state, delta: VoiceInstructions.screenUpdate(after), cancelID: CancelID.screenInstructions)
      : .none
    // Every other route's delegator reads it with each request. Server
    // Voice's reads what the app shows from its instructions.
    guard state.activeRoute.usesBrokerDelegator, state.usesDelegator else { return voiceModel }
    let instructions = VoiceDelegator.serviceInstructions(context: delegatorContext(state, otherRequests: state.delegatorWork.count))
    return .merge(voiceModel, .run { _ in await voiceCall.updateDelegatorInstructions(instructions) })
  }

  /// What the delegator is told the app shows: the session on screen (or the
  /// draft) and its status, work in flight, and a recent move.
  func delegatorContext(_ state: State, otherRequests: Int) -> String {
    var text = state.replyWatch.statusSummary(
      viewing: state.viewingSession(at: now),
      needsInput: state.targetNeedsInput,
      draftDirectory: state.target.directory,
      hasDirectVoiceWork: !state.pendingWork.isEmpty,
      otherDelegatorRequestsInFlight: otherRequests,
      screen: state.screenVisibility
    )
    if let move = state.lastMove, case let ago = now.timeIntervalSince(move.at), ago >= 0, ago <= VoiceHandoff.recentMoveWindow {
      text += "\n" + VoiceHandoff.recentMove(from: move.title, sessionID: move.sessionID, secondsAgo: Int(ago))
    }
    return text
  }
}
