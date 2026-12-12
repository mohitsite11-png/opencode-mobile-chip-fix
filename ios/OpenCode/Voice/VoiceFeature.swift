import ComposableArchitecture
import Foundation
import UIKit

/// One voice call attached to the open session. It follows the screen: the
/// drawer moves it to another session, and New Session moves it to the draft,
/// where the first spoken request creates the session. The voice model
/// converses; the target session does the work; its reply comes back as speech.
/// One caption line the transcript shows: a finished caption or the agent's live reply.
struct CaptionTarget: Equatable, Identifiable {
  var id: String
  var isUser: Bool
  var text: String
  /// Still streaming: the last word may be cut mid-word.
  var isLive = false
}

@Reducer
struct VoiceFeature {
  nonisolated static let builtInFallbackNote = "Using built-in delegator for this call"

  @ObservableState
  struct State: Equatable {
    enum Phase: Equatable {
      case connecting
      case live
      /// The model asked to hang up; `spoken` flips once its goodbye response
      /// has been delivered, so the drain that ends the call is the right one.
      case endingAfterGoodbye(spoken: Bool)
      case ended
      case failed(String)
      /// The connection was lost and couldn't be restored; the call can be rejoined.
      case dropped

      /// A card above the composer replaces the call bar.
      var showsCard: Bool {
        switch self {
        case .failed, .dropped: true
        case .connecting, .live, .endingAfterGoodbye, .ended: false
        }
      }

      var isTerminal: Bool {
        switch self {
        case .ended, .failed, .dropped: true
        case .connecting, .live, .endingAfterGoodbye: false
        }
      }

      var replyWatchPhase: ReplyWatch.CallPhase {
        switch self {
        case .connecting: .connecting
        case .live: .live
        case .endingAfterGoodbye: .ending
        case .ended, .failed, .dropped: .ended
        }
      }
    }

    struct Caption: Equatable, Identifiable {
      var id: String
      var role: VoiceTranscriptTail.Role
      var text: String
    }

    struct PendingWork: Equatable {
      var callID: String
      var capture: VoiceTranscriptTail.Capture
      var promptID: String?
      var superseded = false
      /// It carried the long header (D4a).
      var explainsHeader = false
      /// Where it was sent: a move never redirects it. A draft's gains its
      /// session once created.
      var target: VoiceWorkTarget? = nil
      /// The call's `moves` when it was sent, so a draft's request is
      /// adopted only by the draft it was spoken on.
      var move = 0
    }

    /// D4a: when this call last delegated into a session, and the compaction
    /// that session had when it last got the long header.
    struct Handoff: Equatable {
      var lastDelegationAt: Date
      var compactionID: String?
    }

    /// The newest finished compaction the session screen has seen.
    struct CompactionMark: Equatable {
      var sessionID: String
      var compactionID: String
    }

    /// Moves the user didn't make; every other reason is their own switch.
    enum MoveReason {
      static let agentSwitched = "the voice agent switched"
      static let agentOpenedDraft = "the voice agent opened a draft"
      static let sessionWentAway = "the session went away on the server"
      static let unprompted: Set<String> = [agentSwitched, agentOpenedDraft, sessionWentAway]
    }

    var target: VoiceWorkTarget
    var sessionTitle: String
    /// The page open over the session in the in-app browser.
    var viewing: VoiceViewingPage?
    /// Why the call last moved sessions, for the call log ("you opened it",
    /// "the voice agent switched").
    var moveReason: String?
    /// The last move was one the user didn't make (`MoveReason.unprompted`),
    /// keyed by the move: only those get a notice. Their own switches stay quiet.
    var unpromptedMove: Int? {
      moveReason.map(MoveReason.unprompted.contains) == true ? moves : nil
    }
    var directoryName: String { URL(fileURLWithPath: target.directory).lastPathComponent }
    /// The session is waiting on a native approval or answer.
    var targetNeedsInput = false
    /// The app is in front of the user: not in the background, where
    /// locking the phone or switching apps puts it (`AppFeature.isInForeground`).
    var isAppVisible = true
    /// The user said this call that they're looking at the screen (the
    /// delegator's `set_user_looking`), until they say they've stopped; a
    /// new call starts assuming they aren't.
    var userLooking = false
    var phase: Phase = .connecting {
      didSet { replyWatch.callPhase = phase.replyWatchPhase }
    }
    var isMuted = false
    var isAssistantSpeaking = false
    var pendingWork: [PendingWork] = []
    var captions: [Caption] = []
    var liveAssistantText = ""
    var liveAssistantItemID: String?
    /// The call's conversation, continuous across moves.
    var tail: VoiceTranscriptTail
    /// An earlier call's last lines in the session on screen, for the voice
    /// model; never this call's own lines.
    var previousCallTail: [String] = []
    var previousEndedAt: Date?
    /// Call Memory (experimental): earlier calls as this one started knowing them.
    var callMemory: VoiceCallMemory.Recall?
    /// Moves since the call started.
    var moves = 0
    /// Sessions this call has been on, so each keeps its tail for the next call.
    var visitedSessionIDs: [String] = []
    /// Where the screen last moved from, for a request spoken around the move.
    var lastMove: Move?
    struct Move: Equatable {
      var sessionID: String?
      var title: String
      var at: Date
    }
    /// How far the floating call (Living Orb) has grown: orb, card or sheet.
    var floatingStage = FloatingCallStageFeature.State()
    /// An agent asking to see the screen (Share Screen with Agents).
    var screenRequest = VoiceScreenRequestFeature.State()
    /// An agent asking to open a link on the phone (Open Links from Calls).
    var openLink = VoiceOpenLinkFeature.State()
    /// Music or a clip an agent plays on the call (Audio in Calls).
    var callAudio = VoiceCallAudioFeature.State()
    /// Another app or call took the audio; the bar shows a pause glyph until it's back.
    var isAudioInterrupted = false
    /// The call is moving to a new connection and it has taken over a second.
    var isReconnecting = false
    /// Microphone audio is backing up on the way to the voice model: what the
    /// user says may not be heard until it clears.
    var isConnectionPoor = false
    /// When the call first connected; reconnects keep it, a new call clears it.
    var connectedAt: Date?
    /// The target the model was configured with when the call started.
    var startedTarget: VoiceWorkTarget?
    /// No start has run yet: the call bar's appearance may start it. After
    /// that, only an explicit request (Try Again, Rejoin) starts it again.
    var awaitsFirstStart: Bool { startedTarget == nil && phase == .connecting }
    /// The page the model was told about when the call started.
    var startedViewing: VoiceViewingPage?
    /// Requests left behind when the call moved; the model is told they keep
    /// running in their own session.
    var abandonedCallIDs: [String] = []
    /// The model the call's next request applies, as a typed send would: on
    /// a draft, the one the session it creates starts with; on a session, a
    /// pick still waiting for the next send. Kept out of `target` so picking
    /// one isn't a move.
    var pendingModel: OpenCodeModelRef?
    /// The route locked in when the call starts: its engine and provider are
    /// what the call runs on.
    var activeRoute: VoiceRoute = .phoneKey(.gptLive)
    var activeEngine: VoiceEngine? { activeRoute.engine }
    var activeProvider: ServerVoiceProvider { activeRoute.provider }
    /// Whether `supportServer` supports `POST /api/experimental/voice/session`.
    var serverVoiceSupport: ServerVoiceSupport = .unknown
    /// The saved server that brokered the last server-brokered start, when it
    /// wasn't the call's own (Settings › Voice › Voice Provider).
    var serverVoiceBroker: OpenCodeServer?
    /// The server `serverVoiceSupport` describes.
    var supportServer: OpenCodeServer { serverVoiceBroker ?? target.server }
    /// The server brokering the call, named while it connects and when it
    /// fails. Nil on this iPhone.
    var callPlace: VoiceCallPlace?
    /// A failed start says why and offers the one fix; a Grok call's card
    /// shows the error as it came, with Check API Key for its xAI key.
    var diagnosesFailure = false
    /// The provider the App Store build asks about before a first call (`VoiceAIConsent`).
    var pendingAIConsent: ServerVoiceProvider?

    /// Why the call couldn't start and its one fix, for the card.
    var failureDiagnosis: VoiceCallDiagnosis? {
      guard diagnosesFailure, case let .failed(message) = phase else { return nil }
      return .diagnose(message: message, route: activeRoute, place: callPlace?.name)
    }
    /// The voice locked in when the call starts.
    var activeVoice = CallVoice.default
    /// Session created by this draft call's first request; adopting it is the
    /// same conversation, not a user retarget.
    var adoptedDraftSessionID: String?
    /// The session the screen is creating for this draft (a client-minted
    /// ID): a request made before it lands creates that same session.
    var draftSessionID: String?
    /// Sessions this call has delegated into, by session ID.
    var handoffs: [String: Handoff] = [:]
    /// GPT-Live delegations run by the delegator, which work across sessions:
    /// moving the call never abandons them.
    var delegatorWork: [String] = []
    /// The delegator's conversation, continued across a call's requests.
    var delegatorResponseID: String?
    /// The call uses the delegator (locked in when it starts).
    var usesDelegator = false
    /// The call uses the OpenCode Session Delegator (`voiceSessionDelegator`, locked in when it starts).
    var usesSessionDelegator = false
    /// One-line note shown in the call's captions for this call alone (such as
    /// falling back to Built-in when a server broker rejects client delegation).
    var callNote: String?
    /// OpenCode Session Delegator state for this call.
    var sessionDelegator = VoiceSessionDelegator.State()
    /// Pure state machine tracking delegated session prompts and their outcomes.
    var replyWatch = ReplyWatch()
    /// This call's replay log, while it runs.
    var callLogID: UUID?
    /// The delegator asked to hang up once its goodbye is spoken.
    var endsAfterDelegation = false
    /// Raise to Talk: the phone is at the user's ear, so the call plays from
    /// the earpiece. Applied again on connect: a raise starts the call there.
    @ObservationStateIgnored
    let atEarBox = VoiceAtEarBox()
    var isAtEar = false {
      didSet { atEarBox.current = isAtEar }
    }
    /// The newest finished compaction the session screen has seen, by session ID.
    var compactions: [String: String] = [:]

    /// Where the call is and what it let go of. Home tells the voice model
    /// when either changes; New Session from a draft in the same folder
    /// leaves the target as it was but still lets work go, while a session
    /// changing folders stays the same session.
    struct Placement: Equatable {
      struct Target: Equatable {
        var server: OpenCodeServer
        var sessionID: String?
        var draftDirectory: String?
      }
      var target: Target
      var abandonedCallIDs: [String]
    }
    var placement: Placement {
      Placement(
        target: .init(
          server: target.server,
          sessionID: target.sessionID,
          draftDirectory: target.sessionID == nil ? target.directory : nil
        ),
        abandonedCallIDs: abandonedCallIDs
      )
    }
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var serverVoiceSupportByServer: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var voiceModelsByServer: [String: ServerVoiceModelsAnswer]
    @Shared(.callVoice) var callVoice = .default
    /// The OpenAI key (GPT-Live, Realtime, and the delegator).
    @Shared(.openAIAPIKey) var apiKey: String?
    /// The xAI key (Grok Voice).
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    /// Settings' last accepted key and model: a call skips the preflight then.
    @Shared(.verifiedVoiceKeyFingerprint) var verifiedKeyFingerprint: String?
    /// Read by the delegator's tools: which sessions the drawer pins.
    @Shared(.pinnedSessionKeys) var pinnedSessionKeys: [String]
    /// Read by the delegator's model tools: the picker's favorites.
    @Shared(.favoriteModelIDs) var favoriteModelIDs: Set<String>
    /// Read by `create_session`: the level last picked for each model.
    @Shared(.modelVariants) var modelVariants: [String: String] = [:]
    /// Read by `create_session`: the picker's recent picks.
    @Shared(.recentModelIDs) var recentModelIDs: [String] = []
    @Shared(.voiceDelegatorChoice) var voiceDelegatorChoice = .builtIn
    @Shared(.voiceDelegatorSessionIDs) var voiceDelegatorSessionIDs: [String: String]
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord]

    /// Nil on a draft, which has nothing to remember yet.
    var transcriptKey: String? { target.sessionID.map { "\(target.server.id):\($0)" } }
    var isOnDraft: Bool { target.sessionID == nil }
    /// The key a call on `engine` uses. The lab's scripted call needs no key;
    /// unsigned simulator builds can't store one in the keychain.
    func callAPIKey(for engine: VoiceEngine) -> String? {
#if DEBUG
      if VoiceLabDemo.isEnabled || VoiceLabDemo.hasStandInServer { return "lab" }
      if let key = VoiceLabDemo.labAPIKey { return key }
#endif
      return engine.apiKey(openAI: apiKey, xAI: xaiAPIKey)
    }
    var resolvedEngine: VoiceEngine {
#if DEBUG
      if let override = VoiceLabDemo.overrideEngine { return override }
#endif
      return voiceEngine
    }
    var appContextSummary: String {
      if isOnDraft {
        return "New session draft in project \"\(directoryName)\"."
      }
      var summary = "Session \"\(sessionTitle)\" in project \"\(directoryName)\"."
      if targetNeedsInput {
        summary += " Waiting on user input in the app."
      }
      return summary
    }
    var instructionsContext: VoiceInstructions.Context {
      VoiceInstructions.Context(
        sessionTitle: sessionTitle,
        directoryName: directoryName,
        recentMessages: [],
        previousTail: previousCallTail,
        previousEndedAt: previousEndedAt,
        isNewSession: isOnDraft,
        managesSessions: usesDelegator || usesSessionDelegator,
        viewing: viewing,
        userSeesScreen: screenVisibility.userSeesScreen,
        memory: callMemory
      )
    }
    var isWorking: Bool { !pendingWork.isEmpty || !delegatorWork.isEmpty || sessionDelegator.hasActiveTurns }
    var hasAdmittedWork: Bool { pendingWork.contains { $0.promptID != nil && isHere($0) } }
    /// Prompts the target admitted for this call and has not answered yet:
    /// the call's claim that its session is running. Ending the call drops
    /// its work, so a finished call never holds a run open.
    var admittedPromptIDs: [String] { pendingWork.filter(isHere).compactMap(\.promptID) }

    /// Work sent to the session on screen (a draft's, from this draft).
    func isHere(_ work: PendingWork) -> Bool {
      guard let workTarget = work.target else { return true }
      return workTarget.sessionID == nil ? isOnDraft && work.move == moves : workTarget.sessionID == target.sessionID
    }

    nonisolated static func usableTitle(_ title: String) -> String? {
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Untitled session") != .orderedSame else { return nil }
      return trimmed
    }

    init(server: OpenCodeServer, session: OpenCodeSession) {
      target = VoiceWorkTarget(server: server, sessionID: session.id, directory: session.directory)
      sessionTitle = Self.usableTitle(session.title) ?? "New session"
      let previous = _transcripts.wrappedValue["\(server.id):\(session.id)"]
      let previousLines = VoiceTranscriptRecord.continuityLines(from: previous?.tail ?? [])
      tail = VoiceTranscriptTail(lines: previousLines)
      previousCallTail = previousLines
      previousEndedAt = previousLines.isEmpty ? nil : previous?.endedAt
    }

    /// A call started on a new session's draft in `directory`; its first
    /// request creates the session there.
    init(server: OpenCodeServer, draftDirectory directory: String, model: OpenCodeModelRef?) {
      target = VoiceWorkTarget(server: server, sessionID: nil, directory: directory)
      pendingModel = model
      sessionTitle = "New session"
      tail = VoiceTranscriptTail(lines: [])
    }

    /// Moves the call to another session when the user switches sessions.
    /// Only what the voice model is told changes: the conversation, captions,
    /// a reply being spoken, and requests still on their way all carry on.
    mutating func retarget(to session: OpenCodeSession, reason: String? = nil, endedAt: Date = Date()) {
      let leaving = sessionTitle
      sessionTitle = Self.usableTitle(session.title) ?? "New session"
      guard target.sessionID != session.id else { return }
      leave(title: leaving, reason: reason, at: endedAt)
      // The new screen hands over its own pick, if any.
      pendingModel = nil
      target.sessionID = session.id
      target.directory = session.directory
      previousCallTail = []
      previousEndedAt = nil
      callMemory?.lastCall = nil
    }

    /// Moves the call to a new session's draft in `directory`; the first
    /// request creates the session there. The conversation carries on.
    mutating func retargetToDraft(directory: String, model: OpenCodeModelRef?, reason: String? = nil, endedAt: Date = Date()) {
      leave(title: sessionTitle, reason: reason, at: endedAt)
      previousCallTail = []
      previousEndedAt = nil
      callMemory?.lastCall = nil
      pendingModel = model
      target.sessionID = nil
      target.directory = directory
      sessionTitle = "New session"
    }

    private mutating func leave(title: String, reason: String?, at date: Date) {
      moveReason = reason
      adoptedDraftSessionID = nil
      draftSessionID = nil
      // Another session's screen has its own page, if any.
      viewing = nil
      targetNeedsInput = false
      if let key = transcriptKey {
        // The next call there picks up from here.
        let tail = tail.lines, remembered = callMemory == nil ? nil : Self.usableTitle(title)
        $transcripts.withLock { records in
          var record = records[key] ?? VoiceTranscriptRecord(endedAt: date, tail: [], log: [])
          record.append(tail: tail, log: [], endedAt: date, title: remembered)
          records[key] = record
          VoiceTranscriptRecord.prune(&records)
        }
      }
      if let sessionID = target.sessionID, !visitedSessionIDs.contains(sessionID) { visitedSessionIDs.append(sessionID) }
      lastMove = Move(sessionID: target.sessionID, title: title, at: date)
      moves += 1
    }

    /// The session the call is on moved folders: the same session, so
    /// nothing the voice model was told changes.
    mutating func sessionMoved(_ sessionID: String, to directory: String) {
      if startedTarget?.sessionID == sessionID, startedTarget?.directory != directory {
        startedTarget?.directory = directory
      }
      if target.sessionID == sessionID, target.directory != directory {
        target.directory = directory
      }
    }

    /// The draft the call is on changed project: the same conversation,
    /// created somewhere else. A request already creating the session there
    /// keeps going on its own.
    mutating func moveDraft(to directory: String) {
      guard isOnDraft, target.directory != directory else { return }
      adoptedDraftSessionID = nil
      draftSessionID = nil
      abandonWork()
      target.directory = directory
    }

    /// Drops a reply still being spoken: it was cut off, or the call moved on.
    mutating func clearLiveReply() {
      liveAssistantText = ""
      liveAssistantItemID = nil
    }

    /// Work already admitted keeps running in its session; the call just stops waiting for it.
    private mutating func abandonWork() {
      for work in pendingWork { releaseUnadmitted(work) }
      abandonedCallIDs += pendingWork.map(\.callID)
      pendingWork = []
    }

    /// Releases an unadmitted delegation's transcript capture and header state.
    mutating func releaseUnadmitted(_ work: PendingWork) {
      guard work.promptID == nil else { return }
      tail.release(work.capture)
      if work.explainsHeader, let sessionID = (work.target ?? target).sessionID {
        handoffs[sessionID] = nil
      }
    }

    /// The call's tail and captions, for each session it was on.
    mutating func persistTranscript(endedAt: Date) {
      let keys = (visitedSessionIDs + [target.sessionID].compactMap { $0 })
        .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        .map { "\(target.server.id):\($0)" }
      guard !keys.isEmpty else { return }
      let lines = captions.map { "\($0.role.rawValue): \($0.text)" }
      let tail = tail.lines
      // Call Memory names sessions; only the one on screen has its title here.
      let titled = callMemory == nil ? nil : transcriptKey, title = Self.usableTitle(sessionTitle)
      $transcripts.withLock { records in
        for key in keys {
          var record = records[key] ?? VoiceTranscriptRecord(endedAt: endedAt, tail: [], log: [])
          record.append(tail: tail, log: lines, endedAt: endedAt, title: key == titled ? title : nil)
          records[key] = record
        }
        VoiceTranscriptRecord.prune(&records)
      }
    }

    var captionTargets: [CaptionTarget] {
      var targets = callNote.map { [CaptionTarget(id: "call-note", isUser: false, text: $0)] } ?? []
      // The column keeps at most `CaptionReveal.maxLines`; twice that is
      // always enough for its oldest line to stay in the window.
      targets += captions.suffix(2 * CaptionReveal.maxLines).map { CaptionTarget(id: $0.id, isUser: $0.role == .user, text: $0.text) }
      if !liveAssistantText.isEmpty {
        // The settled caption reuses this ID, so its words don't appear twice.
        let id = "assistant-\(liveAssistantItemID ?? "live")"
        targets.append(CaptionTarget(id: id, isUser: false, text: liveAssistantText, isLive: true))
      } else if isWorking, let progress = sessionDelegator.progressCaption {
        targets.append(CaptionTarget(id: "delegator-progress", isUser: false, text: progress, isLive: false))
      }
      return targets
    }

    var statusText: String {
      switch phase {
      case .connecting: "Connecting…"
      case .live where isReconnecting: "Reconnecting…"
      case .live where isConnectionPoor: "Weak connection"
      case .live where isAudioInterrupted: "Paused"
      case .live where targetNeedsInput: "Needs your input"
      case .live where isWorking: sessionDelegator.progressCaption ?? "Working"
      case .live where isAssistantSpeaking: "Speaking"
      case .live: isMuted ? "Muted" : "Listening"
      case .endingAfterGoodbye: "Ending…"
      case .ended: "Ended"
      case .dropped: "Call ended"
      case let .failed(message): message
      }
    }
  }

  enum Action: Equatable {
    case start
    /// The call's view appeared: starts the call once. A view that comes
    /// back (a drawer swap, Settings closing) must not restart a live call
    /// or retry a failed one.
    case startIfNeeded
    case rejoinTapped
    /// A failed call's Try Again.
    case tryAgainTapped
    case callDropped
    case reconnectingShown
    case callEvent(VoiceCallEvent)
    case callEnded(errorMessage: String?)
    case workAdmitted(callID: String, promptID: String)
    /// The session screen saw a finished compaction in the call's session.
    case compactionObserved(State.CompactionMark)
    case sessionStarted(callID: String, OpenCodeSession)
    /// The draft the call is on got its session some other way (the screen
    /// created it for the call, or a typed send did).
    case draftSessionCreated(OpenCodeSession)
    case sessionRenamed(String)
    /// The call moved to another session or a draft: refresh the model's instructions.
    case targetChanged
    /// The page open over the session in the in-app browser, if any.
    case viewingChanged(VoiceViewingPage?)
    /// The app came to the front (true) or went to the background.
    case appVisibilityChanged(Bool)
    /// The delegator recorded the user saying they're looking at the screen
    /// (true) or aren't (false).
    case delegatorNotedLooking(Bool)
    case workReplied(callID: String, reply: String?)
    case workFailed(callID: String, message: String)
    case delegatorOpened(OpenCodeSession, toolID: String? = nil)
    case delegatorPinned(OpenCodeSession, Bool)
    case delegatorRequestedEnd
    /// The delegator answered or dismissed a request in this session.
    case delegatorSettledRequest(sessionID: String)
    case delegatorOpenedDraft(String?)
    /// The delegator switched a session's model, or the draft's when nil.
    case delegatorSwitchedModel(sessionID: String?, OpenCodeModelRef)
    /// A request applied the screen's waiting pick to its session before
    /// its prompt.
    case pendingModelApplied(sessionID: String, OpenCodeModelRef)
    /// A session the delegator created couldn't take the draft's model: it
    /// waits there for the next send.
    case delegatorKeptPick(sessionID: String, OpenCodeModelRef)
    case delegatorExplained(sessionID: String)
    case delegatorFinished(callID: String, Result<VoiceDelegator.Outcome, OpenCodeClientError>)
    case sessionDelegatorAutomaticResolved(
      callID: String,
      serverScopeKey: String,
      sessionID: String,
      created: OpenCodeSession?
    )
    case sessionDelegatorAdmitted(callID: String, VoiceSessionDelegator.Admission)
    case sessionDelegatorAdmissionFailed(callID: String, OpenCodeClientError)
    case sessionDelegatorTools(sessionID: String, events: [OpenCodeLiveContentEvent])
    case sessionDelegatorStreamReconnected
    case sessionDelegatorReconciledTools([OpenCodeRunMessage.ToolCall])
    case sessionDelegatorSessionDeleted(String)
    case replyWatch(ReplyWatch.Event)
    case muteTapped
    case atEarChanged(Bool)
    /// The finger's own hang-up: the bar's End, or Close on a call's card.
    case endPressed
    case endTapped
    case floatingStage(FloatingCallStageFeature.Action)
    case screenRequest(VoiceScreenRequestFeature.Action)
    case openLink(VoiceOpenLinkFeature.Action)
    case callAudio(VoiceCallAudioFeature.Action)
    case serverVoiceSupportUpdated(ServerVoiceSupport)
    /// What a starting call's broker said of its voice models, asked because
    /// nothing was known yet (`VoiceModelsCache`, `epoch` as asked).
    case callModelsLoaded(serverID: String, asked: Int, ServerVoiceModelsAnswer)
    case callRouteResolved(VoiceRoute, usesDelegator: Bool, usesSessionDelegator: Bool = false, note: String? = nil)
    /// Automatic moved a starting call to the phone's key.
    case callPlaceChanged(VoiceCallPlace?)
    /// Automatic moved a starting call to another ready server (nil: the call's own).
    case callBrokerMoved(OpenCodeServer?, VoiceCallPlace?)
    /// A failed call's card: its fix button.
    case failureFixTapped(VoiceCallFix)
    case aiConsentAnswered(Bool)
    case delegate(Delegate)

    @CasePathable
    enum Delegate: Equatable {
      /// A failed call's card: Settings › Voice, at the page that fixes it.
      case openVoiceSettings(VoiceSettingsPage)
      case serverVoiceSupportChanged(ServerVoiceSupport)
      case sessionCreated(OpenCodeSession)
      /// Automatic OpenCode Session Delegator created its dedicated `"Voice"` session.
      case delegatorSessionCreated(OpenCodeSession)
      /// A voice send was accepted and recorded in the phone's outbox.
      case promptAdmitted(sessionID: String)
      /// The delegator put a session on the user's screen.
      case openSession(OpenCodeSession, toolID: String? = nil)
      /// SSE requests are arbitrated with MCP at App scope before any lookup.
      case openSessionRequested(toolID: String, targetID: String)
      /// The delegator pinned or unpinned a session.
      case setPinned(OpenCodeSession, Bool)
      /// The delegator answered or dismissed a request in this session: its
      /// requests are read again, so the dock and “Needs your input” follow
      /// the server.
      case requestSettled(sessionID: String)
      /// The delegator opened a new session's draft, in a project when given.
      case openDraft(String?)
      /// The delegator switched a session's model (already saved on the
      /// server), or the draft's when the ID is nil.
      case modelSwitched(sessionID: String?, OpenCodeModelRef)
      /// A request applied the screen's waiting pick (`pendingModel`).
      case pendingModelApplied(sessionID: String, OpenCodeModelRef)
      /// The session's model is picked but not set: it waits for the next send.
      case pickWaiting(sessionID: String, OpenCodeModelRef)
      case ended
    }
  }

  @Dependency(\.voiceCall) var voiceCall
  @Dependency(\.voiceAudio) var voiceAudio
  @Dependency(\.realtimePreflight) var realtimePreflight
  @Dependency(\.serverVoice) var serverVoice
  @Dependency(\.experimentalFeatures) var experimentalFeatures
  @Dependency(\.voiceWork) var voiceWork
  @Dependency(\.voiceDelegator) var voiceDelegator
  @Dependency(\.voiceSessionDelegator) var voiceSessionDelegator
  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.serverID) var serverID
  @Dependency(\.voiceSessionBoard) var voiceSessionBoard
  @Dependency(\.promptOutbox) var promptOutbox
  @Dependency(\.voiceCallLog) var voiceCallLog
  @Dependency(\.haptics) var haptics
  @Dependency(\.openURL) var openURL
  @Dependency(\.date.now) var now
  @Dependency(\.uuid) var uuid
  @Dependency(\.continuousClock) var clock

  nonisolated enum CancelID: Hashable, Sendable {
    case call, goodbye, instructions, screenInstructions, reconnecting, replyActiveRefresh
    case workAdmission(String)
    case workCall(String)
    case replyWatch(String)
    case replyStepProbe(String)
    case replyDeferral(String)
    /// Work that belongs to this call alone (a delegator answer and what it
    /// releases, the goodbye after it): ending the call cancels it, so none
    /// of it reaches a call started later on the same host.
    case callScope
  }

  var body: some Reducer<State, Action> {
    VoiceTimeline()
    Scope(state: \.floatingStage, action: \.floatingStage) { FloatingCallStageFeature() }
    Scope(state: \.screenRequest, action: \.screenRequest) { VoiceScreenRequestFeature() }
    Scope(state: \.openLink, action: \.openLink) { VoiceOpenLinkFeature() }
    Scope(state: \.callAudio, action: \.callAudio) { VoiceCallAudioFeature() }
    Reduce { state, action in
      switch action {
      case .startIfNeeded:
        guard state.awaitsFirstStart else { return .none }
        return .send(.start)

      case .start:
        return startCall(&state)

      case let .aiConsentAnswered(agreed):
        return answerAIConsent(agreed, &state)

      case let .callRouteResolved(route, usesDelegator, usesSessionDelegator, note):
        state.setActiveRoute(route, usesDelegator: usesDelegator, usesSessionDelegator: usesSessionDelegator)
        if let note { state.callNote = note }
        return .none

      case let .callPlaceChanged(place):
        state.callPlace = place
        return .none

      case let .failureFixTapped(fix):
        switch fix {
        case .setUpOnIPhone:
          return .send(.delegate(.openVoiceSettings(VoiceCallFix.setUpPage(diagnosed: state.diagnosesFailure))))
        case .chooseProvider:
          return .send(.delegate(.openVoiceSettings(.provider)))
        case .updateOpenCode:
          return .run { _ in await openURL(VoiceCallFix.downloadURL) }
        case .openSettings:
          return .run { _ in
            guard let url = await MainActor.run(body: { URL(string: UIApplication.openSettingsURLString) }) else { return }
            await openURL(url)
          }
        }

      case let .callBrokerMoved(server, place):
        state.serverVoiceBroker = server
        state.serverVoiceSupport = state.serverVoiceSupportByServer[server?.persistenceID ?? state.target.server.persistenceID] ?? .unknown
        state.callPlace = place
        return .none

      case let .callModelsLoaded(serverID, epoch, answer):
        VoiceModelsCache.record(answer, serverID: serverID, asked: epoch)
        return .none

      case let .serverVoiceSupportUpdated(support):
        guard support == .supported || support == .unsupported else { return .none }
        let serverID = state.supportServer.persistenceID
        let changed = state.serverVoiceSupport != support || state.serverVoiceSupportByServer[serverID] != support
        guard changed else { return .none }
        state.serverVoiceSupport = support
        if state.serverVoiceSupportByServer[serverID] != support {
          state.$serverVoiceSupportByServer.withLock { $0[serverID] = support }
        }
        return .send(.delegate(.serverVoiceSupportChanged(support)))

      case let .atEarChanged(atEar):
        guard state.isAtEar != atEar else { return .none }
        state.isAtEar = atEar
        guard !state.phase.isTerminal else { return .none }
        return .run { _ in await voiceCall.setAtEar(atEar) }

      case .callEvent(.connected):
        let firstConnect = state.connectedAt == nil
        if state.phase != .live { AppLog.voice.notice(firstConnect ? "Call connected" : "Call reconnected") }
        state.phase = .live
        if state.connectedAt == nil { state.connectedAt = now }
        let flush = settleSessionDelegatorTurns(&state, initialWatchEffects: state.replyWatch.step(.callPhaseChanged(.live)))
        // A page opened or closed while connecting is news to the model.
        let page: Effect<Action> = state.startedViewing == state.viewing ? .none : instructViewing(state)
        state.startedViewing = state.viewing
        let isAtEar = state.isAtEar
        let reroute: Effect<Action> = .run { _ in await voiceCall.setAtEar(isAtEar) }
        // Moved while connecting: the model was configured for the old target.
        // A draft that only got its session meanwhile hasn't moved: the model
        // just learns it's attached to it.
        let adopted = state.lastMove == nil && !state.isOnDraft
          && state.startedTarget?.sessionID == nil && state.startedTarget?.directory == state.target.directory
        if adopted { state.startedTarget = state.target }
        let retarget: Effect<Action> = if state.startedTarget == state.target {
          .merge(reroute, page, adopted ? updateAttachedInstructions(state) : .none)
        } else {
          .merge(reroute, .send(.targetChanged))
        }
        return .merge(retarget, flush, firstConnect ? callMemoryOpening(state) : .none)

      case .callEvent(.userSpeechStarted):
        state.isAssistantSpeaking = false
        return .none

      case let .callEvent(.userTranscript(itemID, text, final)):
        guard final else { return .none }
        // Words that land after a delegation wait for the next one: the voice
        // agent delegates again when they change the work.
        let outcome = state.tail.record(.user, text, id: itemID)
        guard outcome != .empty, outcome != .duplicate else { return .none }
        if outcome == .added { state.replyWatch.noteUserActed() }
        upsertCaption(&state, id: "user-\(itemID)", role: .user, text: text)
        return .none

      case let .callEvent(.assistantDelta(itemID, delta)):
        state.isAssistantSpeaking = true
        if state.liveAssistantItemID != itemID {
          state.liveAssistantItemID = itemID
          state.liveAssistantText = ""
        }
        state.liveAssistantText += delta
        return .none

      case let .callEvent(.assistantDone(itemID, text)):
        let spoken = text.isEmpty ? state.liveAssistantText : text
        state.liveAssistantText = ""
        state.liveAssistantItemID = nil
        if state.phase == .endingAfterGoodbye(spoken: false) { state.phase = .endingAfterGoodbye(spoken: true) }
        guard state.tail.record(.assistant, spoken) == .added else { return .none }
        upsertCaption(&state, id: "assistant-\(itemID ?? uuid().uuidString)", role: .assistant, text: spoken)
        return .none

      case .callEvent(.assistantPlaybackFinished):
        state.isAssistantSpeaking = false
        if state.phase == .endingAfterGoodbye(spoken: true) {
          return .send(.endTapped)
        }
        return .none

      case let .callEvent(.serverDelegation(callID)):
        guard state.usesDelegator else { return .none }
        state.replyWatch.noteUserActed()
        return delegateToDelegator(&state, callID: callID, onCall: true)

      case let .callEvent(.functionCall(callID, name, arguments)):
        switch name {
        case "delegate":
          if !callID.hasPrefix("client_verify_") { state.replyWatch.noteUserActed() }
          return delegateWork(&state, callID: callID, framing: arguments["text"]?.stringValue)
        case "end_voice_session":
          // The goodbye is a separate response; end when it has drained, or
          // after a bounded wait if it never comes.
          return .merge(
            completeFunction(callID: callID, output: "{\"status\":\"ending\"}"),
            beginEndingAfterGoodbye(&state, timeout: .seconds(6))
          )
        default:
          return completeFunction(callID: callID, output: VoiceHandoff.failure("Unknown tool"))
        }

      case .callEvent(.audioInterrupted):
        state.isAudioInterrupted = true
        state.isAssistantSpeaking = false
        return .none

      case .callEvent(.audioResumed), .callEvent(.routeChanged):
        state.isAudioInterrupted = false
        return .none

      case .callEvent(.reconnecting):
        // The reply in progress was cut off with the connection.
        state.isAssistantSpeaking = false
        state.clearLiveReply()
        // A quick swap stays invisible; only a slow one says so.
        return .run { send in
          try await clock.sleep(for: .seconds(1))
          await send(.reconnectingShown)
        }
        .cancellable(id: CancelID.reconnecting, cancelInFlight: true)

      case .reconnectingShown:
        guard !state.phase.isTerminal else { return .none }
        state.isReconnecting = true
        return .none

      case .callEvent(.reconnected):
        state.isReconnecting = false
        state.isConnectionPoor = false
        return .merge(
          .cancel(id: CancelID.reconnecting),
          runReplyWatch(state.replyWatch.step(.reconnected), state: state)
        )

      case let .callEvent(.connectionPoor(poor)):
        guard state.isConnectionPoor != poor else { return .none }
        state.isConnectionPoor = poor
        if poor { haptics.play(.warning) }
        return .none

      case .callDropped:
        guard !state.phase.isTerminal else { return .none }
        return finish(&state, phase: .dropped)

      case .tryAgainTapped:
        CallTrigger.tryAgain.log()
        return .send(.start)

      case .rejoinTapped:
        CallTrigger.rejoin.log()
        // The new call's instructions carry this call's tail as the previous call.
        state.previousEndedAt = now
        state.captions = []
        state.clearLiveReply()
        return .send(.start)

      case let .callEvent(.serviceError(message)):
        return finish(&state, phase: .failed(message))

      case let .callEnded(errorMessage):
        guard !state.phase.isTerminal else { return .none }
        return finish(&state, phase: errorMessage.map(State.Phase.failed) ?? .ended)

      case let .sessionStarted(callID, session):
        // The draft became this session: the call and the screen follow it,
        // unless the request was let go (the call moved or ended) meanwhile.
        guard let index = state.pendingWork.firstIndex(where: { $0.callID == callID }) else { return .none }
        let wasHere = state.isHere(state.pendingWork[index])
        state.pendingWork[index].target?.sessionID = session.id
        guard wasHere, state.isOnDraft, !state.phase.isTerminal else { return .none }
        state.adoptDraftSession(session)
        return .merge(
          .send(.delegate(.sessionCreated(session))),
          updateAttachedInstructions(state)
        )

      case let .draftSessionCreated(session):
        // The call is on that session from here, as if it had started there:
        // not a move. Connecting, the model hears of it on connect.
        guard state.isOnDraft, state.target.directory == session.directory, !state.phase.isTerminal else { return .none }
        state.adoptDraftSession(session)
        return updateAttachedInstructions(state)

      case let .viewingChanged(page):
        guard state.viewing != page else { return .none }
        state.viewing = page
        guard state.phase == .live else { return .none }
        return instructViewing(state)

      case let .sessionRenamed(title):
        guard let resolved = State.usableTitle(title), !state.isOnDraft else { return .none }
        state.sessionTitle = resolved
        return updateAttachedInstructions(state)

      case .targetChanged:
        return retargetCall(&state)

      case let .workAdmitted(callID, promptID):
        guard let index = state.pendingWork.firstIndex(where: { $0.callID == callID }) else { return .none }
        for earlier in 0..<index {
          state.pendingWork[earlier].superseded = true
        }
        state.pendingWork[index].promptID = promptID
        state.tail.accept(state.pendingWork[index].capture)
        let workTarget = state.pendingWork[index].target ?? state.target
        guard let sessionID = workTarget.sessionID else { return .none }
        if state.pendingWork[index].explainsHeader {
          // Recorded on admission too, for a draft whose session this request created.
          state.recordHandoff(sessionID: sessionID, at: state.handoffs[sessionID]?.lastDelegationAt ?? now)
        }
        return waitForWorkReply(
          callID: callID,
          server: workTarget.server,
          sessionID: sessionID,
          promptID: promptID
        )

      case let .compactionObserved(mark):
        state.compactions[mark.sessionID] = mark.compactionID
        return .none

      case let .workReplied(callID, reply):
        let superseded = state.pendingWork.first(where: { $0.callID == callID })?.superseded ?? false
        state.pendingWork.removeAll { $0.callID == callID }
        let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if callID.hasPrefix("client_verify_") {
          let output = VoiceActionClaim.correctsVoice(trimmed) ? VoiceHandoff.completion(trimmed) : ""
          return completeFunction(callID: callID, output: output)
        }
        if trimmed.isEmpty, superseded {
          return .run { _ in await voiceCall.closeDelegation(callID, .superseded) }
        }
        return completeFunction(callID: callID, output: VoiceHandoff.completion(trimmed))

      case let .delegatorOpened(session, toolID):
        guard !state.phase.isTerminal else { return .none }
        return .send(.delegate(.openSession(session, toolID: toolID)))

      case let .delegatorPinned(session, pinned):
        guard !state.phase.isTerminal else { return .none }
        return .send(.delegate(.setPinned(session, pinned)))

      case .delegatorRequestedEnd:
        state.endsAfterDelegation = true
        return .none

      case let .appVisibilityChanged(visible):
        guard state.isAppVisible != visible else { return .none }
        let before = state.screenVisibility
        state.isAppVisible = visible
        return noteScreenVisibility(from: before, state)

      case let .delegatorNotedLooking(looking):
        guard !state.phase.isTerminal, state.userLooking != looking else { return .none }
        let before = state.screenVisibility
        state.userLooking = looking
        return noteScreenVisibility(from: before, state)

      case let .delegatorSettledRequest(sessionID):
        return .send(.delegate(.requestSettled(sessionID: sessionID)))

      case let .delegatorOpenedDraft(directory):
        guard !state.phase.isTerminal else { return .none }
        return .send(.delegate(.openDraft(directory)))

      case let .delegatorSwitchedModel(sessionID, model):
        guard !state.phase.isTerminal else { return .none }
        if sessionID == nil, state.isOnDraft { state.pendingModel = model }
        if let sessionID, sessionID == state.target.sessionID { state.pendingModel = nil }
        return .send(.delegate(.modelSwitched(sessionID: sessionID, model)))

      case let .pendingModelApplied(sessionID, model):
        if sessionID == state.target.sessionID, state.pendingModel == model { state.pendingModel = nil }
        return .send(.delegate(.pendingModelApplied(sessionID: sessionID, model)))

      case let .delegatorKeptPick(sessionID, model):
        if sessionID == state.target.sessionID { state.pendingModel = model }
        return .send(.delegate(.pickWaiting(sessionID: sessionID, model)))

      case let .delegatorExplained(sessionID):
        state.recordHandoff(sessionID: sessionID, at: now)
        return .none

      case let .delegatorFinished(callID, result):
        // From a call that has since ended (its work was dropped then).
        guard state.delegatorWork.contains(callID) else { return .none }
        state.delegatorWork.removeAll { $0 == callID }
        let isVerify = callID.hasPrefix("client_verify_")
        switch result {
        case let .success(outcome):
          if let responseID = outcome.responseID { state.delegatorResponseID = responseID }
          let prompts = outcome.unanswered.map { ReplyWatch.Prompt($0) }
          let speaks = !outcome.spoken && (!isVerify || VoiceActionClaim.correctsVoice(outcome.reply))
          // What it read counts as told only now its answer is spoken (never
          // when `interrupted`), and results held for it go out after it.
          let watchEffects = state.replyWatch.step(.sent(prompts))
            + state.replyWatch.step(.delegatorFinished(requestID: callID, spoken: outcome.interrupted == nil ? (isVerify ? "VERIFIED" : outcome.reply) : nil))
          var ending: Effect<Action> = .none
          if state.endsAfterDelegation, state.phase == .live {
            // Like Realtime's end_voice_session: end once the goodbye has
            // played, or after a bounded wait if it never comes.
            state.endsAfterDelegation = false
            ending = beginEndingAfterGoodbye(&state, timeout: .seconds(8))
          }
          return .merge(
            answerThenRelease(
              callID: callID,
              output: speaks ? VoiceHandoff.completion(outcome.reply) : "",
              watchEffects,
              state: state
            ),
            ending
          )
        case let .failure(error):
          return answerThenRelease(
            callID: callID,
            output: isVerify ? "" : VoiceHandoff.failure(error.message),
            state.replyWatch.step(.delegatorFinished(requestID: callID, spoken: nil)),
            state: state
          )
        }

      case let .sessionDelegatorAutomaticResolved(callID, serverScopeKey, sessionID, created):
        return reduceSessionDelegatorAutomaticResolved(
          &state,
          callID: callID,
          serverScopeKey: serverScopeKey,
          sessionID: sessionID,
          created: created
        )

      case let .sessionDelegatorAdmitted(callID, admission):
        return reduceSessionDelegatorAdmitted(&state, callID: callID, admission: admission)

      case let .sessionDelegatorAdmissionFailed(callID, error):
        return reduceSessionDelegatorAdmissionFailed(&state, callID: callID, error: error)

      case let .sessionDelegatorTools(sessionID, events):
        return reduceSessionDelegatorTools(&state, sessionID: sessionID, events: events)

      case .sessionDelegatorStreamReconnected:
        return reduceSessionDelegatorStreamReconnected(&state)

      case let .sessionDelegatorReconciledTools(calls):
        return reduceSessionDelegatorReconciledTools(&state, calls: calls)

      case let .sessionDelegatorSessionDeleted(sessionID):
        return reduceSessionDelegatorSessionDeleted(&state, sessionID: sessionID)

      case let .replyWatch(event):
        return settleSessionDelegatorTurns(&state, initialWatchEffects: state.replyWatch.step(event))

      case let .workFailed(callID, message):
        if let index = state.pendingWork.firstIndex(where: { $0.callID == callID }) {
          state.releaseUnadmitted(state.pendingWork[index])
          state.pendingWork.remove(at: index)
          if !state.pendingWork.isEmpty,
             !state.pendingWork.contains(where: { !$0.superseded }) {
            state.pendingWork[state.pendingWork.endIndex - 1].superseded = false
          }
        }
        return completeFunction(callID: callID, output: callID.hasPrefix("client_verify_") ? "" : VoiceHandoff.failure(message))

      case .muteTapped:
        state.isMuted.toggle()
        let muted = state.isMuted
        haptics.voice(.forMute(isMuted: muted))
        return .run { _ in await voiceCall.setMuted(muted) }

      case .endPressed:
        guard state.phase.showsCard || !state.phase.isTerminal else { return .none }
        // The press answers the finger at once; the call's own cue lands
        // later, as the ending sweep reaches End.
        haptics.play(.cancel)
        return .send(.endTapped)

      case .endTapped:
        // A failed or dropped call stays up as a card until dismissed; ending it then is the
        // same teardown without a second transcript write. It keeps its
        // failure, so the host knows there's no bar to sweep out.
        if state.phase.showsCard {
          return .send(.delegate(.ended))
        }
        // Already hung up: the bar is sweeping out.
        guard !state.phase.isTerminal else { return .none }
        haptics.voice(.ended)
        return .merge(finish(&state, phase: .ended), .run { _ in await voiceCall.end() })

      case .screenRequest(.requested), .openLink(.requested):
        // Nothing of the call's covers the request's card: the floating
        // call goes back to the orb, held there until the card goes.
        if state.holdsClientToolCard {
          state.floatingStage.dragTarget = nil
          state.floatingStage.stage = .orb
        }
        state.floatingStage.isHeld = state.holdsClientToolCard
        return .none

      case .screenRequest, .openLink:
        state.floatingStage.isHeld = state.holdsClientToolCard
        return .none

      case .floatingStage, .callAudio, .delegate:
        return .none
      }
    }
    VoiceCallLogging()
  }

  /// Keeps the newest `VoiceTranscriptRecord.maxLogLines`, all a session's
  /// log keeps at hang-up; the line updated is almost always the newest.
  private func upsertCaption(_ state: inout State, id: String, role: VoiceTranscriptTail.Role, text: String) {
    if let index = state.captions.lastIndex(where: { $0.id == id }) {
      state.captions[index].text = text
    } else {
      state.captions.append(State.Caption(id: id, role: role, text: text))
      if state.captions.count > VoiceTranscriptRecord.maxLogLines {
        state.captions.removeFirst(state.captions.count - VoiceTranscriptRecord.maxLogLines)
      }
    }
  }

  /// One exit for every way a call stops: persist once, drop in-flight work
  /// and timers, and tell the host only when the call is actually over.
  /// Dropped work is abandoned, not interrupted: the session keeps running.
  private func finish(_ state: inout State, phase: State.Phase) -> Effect<Action> {
    let inFlightCallIDs = state.pendingWork.map(\.callID)
      + state.abandonedCallIDs
      + state.delegatorWork
      + state.sessionDelegator.inFlightCallIDs
    let watchEffects = state.replyWatch.step(.callPhaseChanged(.ended))
    state.delegatorWork = []
    for capture in state.sessionDelegator.resetForCallEnd() {
      state.tail.release(capture)
    }
    state.persistTranscript(endedAt: now)
    state.isAssistantSpeaking = false
    state.isReconnecting = false
    state.isAudioInterrupted = false
    state.clearLiveReply()
    state.pendingWork = []
    state.abandonedCallIDs = []
    state.phase = phase
    // The kind only: a failure's message can carry the service's own text.
    let ended = switch phase {
    case .failed: "failed"
    case .dropped: "dropped"
    default: "ended"
    }
    AppLog.voice.notice("Call \(ended)")
    let cancel: Effect<Action> = .merge(
      .cancel(id: CancelID.call),
      .cancel(id: CancelID.goodbye),
      .cancel(id: CancelID.callScope),
      .merge(inFlightCallIDs.map { .cancel(id: CancelID.workAdmission($0)) }),
      .merge(inFlightCallIDs.map { .cancel(id: CancelID.workCall($0)) }),
      .cancel(id: CancelID.reconnecting),
      .cancel(id: CancelID.instructions),
      .cancel(id: CancelID.replyActiveRefresh),
      runReplyWatch(watchEffects, state: state)
    )
    // Refused in this pass, so the reply leaves before the socket closes.
    let screenRequest = VoiceScreenRequestFeature().endCall(&state.screenRequest).map(Action.screenRequest)
    let openLink = VoiceOpenLinkFeature().endCall(&state.openLink).map(Action.openLink)
    let callAudio = VoiceCallAudioFeature().endCall(&state.callAudio).map(Action.callAudio)
    state.floatingStage.isHeld = false
    return phase == .ended
      ? .merge(cancel, screenRequest, openLink, callAudio, .send(.delegate(.ended)))
      : .merge(cancel, screenRequest, openLink, callAudio)
  }
}
