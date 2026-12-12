import ComposableArchitecture
import Foundation

extension SessionFeature.State {
    var id: Int { navigationID }

    nonisolated struct DraftState: Equatable, Sendable {
      var text = ""
      var attachments: [OpenCodeOutgoingAttachment] = []
      var files: [ComposerFileAttachment] = []
      /// A shared location from the + menu, sent at the top of the prompt.
      var location: SharedLocation?
      var chips: [ComposerAutocompleteChip] = []
      var undoSnapshot: UndoSnapshot?

      mutating func append(_ other: Self) {
        text = SharedComposerDraft.joined(text, other.text)
        attachments.append(contentsOf: other.attachments)
        files.append(contentsOf: other.files)
        if location == nil { location = other.location }
        for chip in other.chips where !chips.contains(where: { $0.id == chip.id }) {
          chips.append(chip)
        }
        if let restored = undoSnapshot?.restoredDraft, text != restored {
          undoSnapshot = nil
        }
      }
    }
    /// The title's syncing cue (it breathes, `titleBreathing`) while a page
    /// read runs: shown once the read has run `resyncCueDelay`, then held at
    /// least `resyncCueMinimum`. A read that starts while it shows carries it
    /// on, so back-to-back reads breathe as one.
    struct ResyncState: Equatable {
      /// The read the cue waits on.
      var refreshID: Int
      var isShown = false
      var responseReceived = false
      var minimumElapsed = false
    }
    var isResyncing: Bool { resync?.isShown == true }
    var errorMessage: String? {
      get {
        guard let loadError, !isDraft, !initialTranscriptIsFresh, !isRunning,
              queuedInputs.isEmpty, !isTranscriptLoading, items.isEmpty
        else { return nil }
        return loadError
      }
      set { loadError = newValue }
    }
    enum EarlierHistory: Equatable {
      /// The newest authoritative window has not started a cursor chain yet.
      case unknownEdge
      /// Pages are walking backward in search of an item already loaded.
      case seekingOverlap(cursor: String?)
      /// An overlap was found, so subsequent pages are known to be older.
      case paging(cursor: String?)
      case loading(cursor: String?, reachedLoadedItems: Bool)
      case exhausted
    }
    var effectiveDirectory: String? { session?.directory ?? draftProject?.directory }

    /// Where a session whose folder is gone (a removed worktree, say) can
    /// move: its project's own folder, when that's somewhere else.
    var missingFolderMoveTarget: OpenCodeProject? {
      guard let session, let project = SessionListContext.project(for: session, in: projects),
            project.directory != session.directory, !project.isHomeFolder else { return nil }
      return project
    }

    /// The Stop in flight: the steering messages waiting when it was tapped
    /// (a next run that takes them means it took), and whether the server
    /// has taken it, after which only reads remain.
    struct StopAttempt: Equatable {
      var steering: Set<String>
      var acknowledged = false
    }
    typealias DictationPhase = DictationFeature.State.Phase
    typealias SendingDictation = DictationFeature.State.Sending
    typealias DictationHold = DictationFeature.State.Hold
    typealias DiscardedDictation = DictationFeature.State.Discarded
    typealias CarriedDictation = DictationFeature.State.Carried
    var dictationPhase: DictationPhase {
      get { dictation.phase }
      set { dictation.phase = newValue }
    }
    var dictationError: String? {
      get { dictation.error }
      set { dictation.error = newValue }
    }
    var dictationBase: String {
      get { dictation.base }
      set { dictation.base = newValue }
    }
    var dictationRecording: Int {
      get { dictation.recording }
      set { dictation.recording = newValue }
    }
    var dictationPress: Int {
      get { dictation.press }
      set { dictation.press = newValue }
    }
    var sendingDictation: SendingDictation? {
      get { dictation.sending }
      set { dictation.sending = newValue }
    }
    var dictationEndedAt: Date? {
      get { dictation.endedAt }
      set { dictation.endedAt = newValue }
    }
    var dictationHold: DictationHold? {
      get { dictation.hold }
      set { dictation.hold = newValue }
    }
    struct PendingPromptPosition: Equatable, Sendable {
      var precedingPromptIDs: Set<String>
      var precedingMessageIDs: Set<String>
      var requestEpoch: Int
      var isBeforeWindow = false
    }
    struct PromptState: Equatable, Sendable {
      enum Admission: Equatable, Sendable { case sent, admitted }
      var requestEpoch: Int
      var admission: Admission = .sent
      /// False for voice admissions: their row is local, their run is not
      /// owned by the composer.
      var ownsRun = true
    }
    var pendingAttachments: [OpenCodeOutgoingAttachment] {
      get { composerAttachments.pendingAttachments }
      set { composerAttachments.pendingAttachments = newValue }
    }
    /// Non-image files: uploading, uploaded (sent as path references), or failed.
    var pendingFiles: [ComposerFileAttachment] {
      get { composerAttachments.pendingFiles }
      set { composerAttachments.pendingFiles = newValue }
    }
    /// A location from the + menu, waiting to go with the next message.
    var pendingLocation: SharedLocation? {
      get { composerAttachments.pendingLocation }
      set { composerAttachments.pendingLocation = newValue }
    }
    /// The + menu's Location is finding the phone.
    var isLocating: Bool {
      get { composerAttachments.isLocating }
      set { composerAttachments.isLocating = newValue }
    }
    /// Why the last Location couldn't be shared, until dismissed.
    var locationError: String? {
      get { composerAttachments.locationError }
      set { composerAttachments.locationError = newValue }
    }
    /// Send was tapped while files were still uploading; the message goes
    /// with this delivery once they land.
    var sendAfterUploads: OpenCodeDelivery? {
      get { composerAttachments.sendAfterUploads }
      set { composerAttachments.sendAfterUploads = newValue }
    }
    /// Shared files absorbed into this composer whose uploads haven't started.
    var unstartedUploadIDs: [UUID] {
      get { composerAttachments.unstartedUploadIDs }
      set { composerAttachments.unstartedUploadIDs = newValue }
    }
    /// The composer as an undo/revert left it, plus the pre-undo snapshot
    /// that Undo/Redo restores when the reverted draft is still untouched.
    nonisolated struct UndoSnapshot: Codable, Equatable, Sendable {
      var restoredDraft: String
      var priorDraft = ""
      var restoredLocation: SharedLocation?
      var priorLocation: SharedLocation?
      var attachmentIDs: Set<UUID> = []
      var fileIDs: Set<UUID> = []
    }
    var undoSnapshot: UndoSnapshot? {
      get { parkedComposer != nil ? parkedComposer?.undoSnapshot : composerAttachments.undoSnapshot }
      set {
        if parkedComposer != nil {
          parkedComposer?.undoSnapshot = newValue
        } else {
          composerAttachments.undoSnapshot = newValue
        }
      }
    }

    mutating func updateWorkingRun(from old: WorkingRun.Signal) {
      workingRun.update(from: old, to: workingRunSignal, items: items, failedSends: Set(failedSends.map(\.id)))
    }

    /// The reply to what was last sent from the open page: its text, or nil
    /// while the agent is still working on it.
    struct BrowserPeek: Equatable {
      var text: AttributedString?
    }

    /// A reply's text for the peek: its prose, keeping inline styling, one
    /// block per line. Tables and images wait for the transcript.
    static func peekText(_ blocks: [OpenCodeMarkdownBlock]) -> AttributedString {
      var result = AttributedString()
      for block in blocks {
        let piece: AttributedString? = switch block.kind {
        case let .paragraph(text), let .blockquote(text), let .heading(_, text): text
        case let .numberedItem(marker, text): AttributedString("\(marker) ") + text
        case let .listItem(marker, _, text): AttributedString("\(marker) ") + text
        case let .code(code): AttributedString(code.source)
        default: nil
        }
        guard let piece, !piece.characters.isEmpty else { continue }
        if !result.characters.isEmpty { result += AttributedString("\n") }
        result += piece
      }
      return result
    }

    /// Voice is an opt-in feature (Settings → Voice): calls go through a
    /// server that brokers them, or the user's own key for the chosen engine;
    /// without either, the call button stays hidden.
    var voiceRoute: VoiceRoute {
      let hasOpenAIKey = !(openAIAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      let broker = VoiceBroker(
        choice: voiceServer, provider: serverVoiceProvider, connected: server, saved: VoiceFeature.savedServers,
        readiness: VoiceReadiness(
          answers: voiceModelsByServer, support: serverVoiceSupportByServer, hasPhoneKey: hasOpenAIKey, engine: voiceEngine
        )
      )
      return broker.route(
        engine: voiceEngine, support: broker.support(in: serverVoiceSupportByServer), hasOpenAIKey: hasOpenAIKey,
        hasXAIKey: !(xaiAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      )
    }

    var isVoiceAvailable: Bool {
#if DEBUG
      if VoiceLabDemo.isEnabled || VoiceLabDemo.hasStandInServer || VoiceLabDemo.labAPIKey != nil { return true }
#endif
      return voiceModeEnabled && voiceRoute.isAvailable
    }

    enum ActivePicker: String, Identifiable, Equatable {
      case model, project, requests, session, media
      var id: String { rawValue }
    }

    var contextLimit: Int? {
      guard let usage = contextUsage else { return nil }
      return models.model(for: usage.model)?.contextLimit
    }

    /// The share of the window used, as the TUI's percent; nil hides the ring.
    var contextFraction: Double? {
      guard let usage = contextUsage, let limit = contextLimit else { return nil }
      return Double(usage.tokens) / Double(limit)
    }

    /// A root's spend includes its subagents', as in the TUI.
    var sessionCost: Double? {
      guard let session else { return nil }
      if session.parentID != nil { return session.cost }
      let family = familySessions.filter { $0.id != session.id }
      let total = (session.cost ?? 0) + family.reduce(0) { $0 + ($1.cost ?? 0) }
      return total > 0 ? total : nil
    }

    var isDraft: Bool { session == nil }

    struct TaskIdentity: Hashable {
      var serverID: String
      var visit: Int
      var sessionID: String?
    }

    /// The screen's `.task` identity: each server, visit (`visit`), and
    /// session runs `.task` once, except that a draft becoming its own session
    /// (`draftBecameSessionID`) continues the task the draft already started.
    var taskIdentity: TaskIdentity {
      let continues = session != nil && session?.id == draftBecameSessionID
      return TaskIdentity(
        serverID: server.persistenceID,
        visit: visit,
        sessionID: continues ? nil : session?.id
      )
    }

    /// The model the next send applies: a draft's model for the session it
    /// creates, or a pick still waiting in a session.
    var sendModel: OpenCodeModelRef? { session == nil ? currentModel : pendingModel }

    /// Hands the call the model its next delegation applies, while it's on
    /// this screen's session or draft (a subagent's screen keeps the root's call).
    mutating func syncVoiceModel() {
      let model = sendModel
      guard let voice, voice.target.sessionID == session?.id, voice.pendingModel != model else { return }
      self.voice?.pendingModel = model
    }

    /// The server has `model` for `sessionID`: a pick it matches no longer waits.
    /// It may be a family member another screen of this family is showing.
    mutating func modelApplied(_ model: OpenCodeModelRef, sessionID: String) {
      if let index = familySessions.firstIndex(where: { $0.id == sessionID }) { familySessions[index].model = model }
      if session?.id == sessionID {
        if pendingModel == model { pendingModel = nil }
        // An earlier send's model landed after a newer pick went back to
        // this one: the composer's model waits again.
        if let current = currentModel, current != model { pendingModel = current }
        session?.model = model
        refresh?.modelChanged = true
      } else if familyPendingModels[sessionID] == model {
        familyPendingModels[sessionID] = nil
      }
      // A call on a family member off screen holds its own copy.
      if voice?.target.sessionID == sessionID, voice?.pendingModel == model { voice?.pendingModel = nil }
    }

    /// The Project sheet, from the top: search cleared, no folder pushed.
    mutating func openProjectPicker() {
      activePicker = .project
      projectFilter = ""
      folderBrowser = FolderBrowserFeature.State(server: server)
    }

    /// Typed admission and queued prompts bridge gaps in server execution;
    /// a voice call also owns work until its delegated replies arrive.
    var isRunning: Bool { isAwaitingReply || isExternallyActive || isRunningVoiceWork }

    /// The Working line's cached orb: per detail, and per draft run.
    var workingOrbKey: String { "\(navigationID)|" + (workingRun.key ?? session?.id ?? "draft") }

    var workingRunSignal: WorkingRun.Signal {
      WorkingRun.Signal(sessionID: session?.id, isRunning: isRunning, isInterrupting: isInterrupting, items: items)
    }

    /// Busy descendants are visible even after this session's own run ends,
    /// and so is an idle one whose tree still runs a job (an image, a video,
    /// a script), as on the desktop.
    /// Keep `isRunning` local: sending, interruption and voice target one run.
    var activeSubagents: [OpenCodeSession] {
      guard let selectedID = session?.id else { return [] }
      let parents = familyParents
      let owners = jobs.values.map(\.ownerSessionID)
      return familySessions.filter { member in
        guard member.id != selectedID,
              SessionActivity.ancestors(of: [member.id], parents: parents).contains(selectedID)
        else { return false }
        return activeFamilySessionIDs.contains(member.id)
          || owners.contains { SessionActivity.ancestors(of: [$0], parents: parents).contains(member.id) }
      }.sorted { $0.id < $1.id }
    }

    /// The selected session's own scripts moved to the background, while
    /// their job runs. Image and video jobs only keep their subagent listed.
    var backgroundScripts: [BackgroundScript] {
      guard let selectedID = session?.id else { return [] }
      return jobs.values
        .filter { $0.kind == .codemode && $0.sessionID == selectedID }
        .map { BackgroundScript(id: $0.id, title: scriptLabels[$0.id] ?? $0.id, startedAt: $0.startedAt) }
        .sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
    }

    /// Running jobs owned by the session or anything below it: its Stop cancels them.
    func runningJobIDs(inTreeOf sessionID: String) -> [String] {
      let parents = familyParents
      return jobs.values
        .filter { SessionActivity.ancestors(of: [$0.ownerSessionID], parents: parents).contains(sessionID) }
        .map(\.id).sorted()
    }

    /// A job this screen keeps: owned by its session or a family member, or
    /// started by one (a subagent job whose child isn't listed yet).
    func ownsJob(_ job: OpenCodeJob) -> Bool {
      guard let selectedID = session?.id else { return false }
      return [job.ownerSessionID, job.sessionID].contains { owner in
        owner == selectedID || familySessions.contains { $0.id == owner }
      }
    }

    private var familyParents: [String: String] {
      Dictionary(familySessions.compactMap { member in
        member.parentID.map { (member.id, $0) }
      }, uniquingKeysWith: { _, new in new })
    }

    var isBusy: Bool { isRunning || !activeSubagents.isEmpty }
    var hasBackgroundWork: Bool { !activeSubagents.isEmpty || !backgroundShells.isEmpty || !backgroundScripts.isEmpty }

    var transcriptSubagents: [String: TranscriptSubagent] {
      let selectedID = session?.id
      var result: [String: TranscriptSubagent] = [:]
      for member in familySessions where member.id != selectedID {
        result[member.id] = TranscriptSubagent(
          title: member.title,
          agent: member.agent,
          isKnown: true,
          isRunning: activeFamilySessionIDs.contains(member.id),
          needsInput: waitingSessionIDs.contains(member.id)
        )
      }
      let hasUnknownActive = activeFamilySessionIDs.contains { $0 != selectedID && result[$0] == nil }
      let hasUnknownWaiting = waitingSessionIDs.contains { $0 != selectedID && result[$0] == nil }
      guard hasUnknownActive || hasUnknownWaiting else { return result }
      let referencedIDs = subagentToolSessionIDs
      for id in activeFamilySessionIDs.union(waitingSessionIDs) where id != selectedID && result[id] == nil && referencedIDs.contains(id) {
        result[id] = TranscriptSubagent(
          title: nil,
          agent: nil,
          isKnown: false,
          isRunning: activeFamilySessionIDs.contains(id),
          needsInput: waitingSessionIDs.contains(id)
        )
      }
      return result
    }

    /// A voice call vouches for its pinned session from admission until the
    /// last delegated prompt answers or the call ends.
    private var isRunningVoiceWork: Bool {
      guard let voice, voice.target.sessionID == session?.id else { return false }
      return voice.hasAdmittedWork
    }

    /// The request the dock shows: the selected one while it's pending,
    /// else the first.
    var dockRequestID: String? { requestDock.dockRequestID }

    /// Drops requests matching `shouldRemove` and any answers, pages, errors,
    /// or selection for requests that are no longer pending.
    mutating func pruneRequests(
      removing shouldRemove: (any PendingRequest) -> Bool = { _ in false },
      keepingSelection: Set<String> = []
    ) {
      guard !requestDock.pruneChangesNothing(removing: shouldRemove, keepingSelection: keepingSelection) else { return }
      let clearedSelection = requestDock.prune(removing: shouldRemove, keepingSelection: keepingSelection)
      if clearedSelection, activePicker == .requests { activePicker = nil }
    }

    mutating func ensureSessionSheet() -> Bool {
      guard let session else { return false }
      if sessionSheet?.sessionID != session.id {
        sessionSheet = SessionSheetFeature.State(server: server, sessionID: session.id)
      }
      let model = pendingModel
      sessionSheet?.pendingModel = model
      return true
    }

    /// Records a session in this family as read up to its idle watermark.
    mutating func markViewed(_ session: OpenCodeSession) {
      guard let idle = session.idleMilliseconds else { return }
      if var shown = self.session, shown.id == session.id {
        shown.viewedMilliseconds = max(shown.viewedMilliseconds ?? 0, idle)
        self.session = shown
      }
      if let index = familySessions.firstIndex(where: { $0.id == session.id }) {
        familySessions[index].viewedMilliseconds = max(familySessions[index].viewedMilliseconds ?? 0, idle)
      }
    }

    /// The composer follows the model the server reports for the session
    /// (one opened from the cached list, or switched on another client),
    /// unless a pick of its own is still waiting.
    mutating func adoptServerModel(_ model: OpenCodeModelRef?) {
      guard let model, pendingModel == nil, currentModel != model else { return }
      currentModel = model
    }

    mutating func setRevertMessageID(_ messageID: String?) {
      session?.revertMessageID = messageID
      if let id = session?.id, let index = familySessions.firstIndex(where: { $0.id == id }) {
        familySessions[index].revertMessageID = messageID
      }
      refresh?.revertChanged = true
    }

    mutating func updateObservedSession(_ observed: OpenCodeSession) {
      if observed.revertMessageID == nil {
        clearUntouchedUndoDraft()
      }
      session = observed
      // An in-place write tells every reader of the family it changed, so
      // only write a change (a message's settlement re-reads the same session).
      if let index = familySessions.firstIndex(where: { $0.id == observed.id }), familySessions[index] != observed {
        familySessions[index] = observed
      }
      renameVoiceTarget(sessionID: observed.id, title: observed.title)
    }

    mutating func clearUntouchedUndoDraft() {
      let currentDraft = parkedComposer?.text ?? draft
      if let snapshot = undoSnapshot, currentDraft == snapshot.restoredDraft {
        applySessionComposer { composer in
          composer.text = snapshot.priorDraft
          if composer.location == snapshot.restoredLocation {
            composer.location = snapshot.priorLocation
          }
          composer.attachments.removeAll { snapshot.attachmentIDs.contains($0.id) }
          composer.files.removeAll { snapshot.fileIDs.contains($0.id) }
        }
        if parkedComposer != nil {
          pendingAttachments.removeAll { snapshot.attachmentIDs.contains($0.id) }
          pendingFiles.removeAll { snapshot.fileIDs.contains($0.id) }
        }
      }
      undoSnapshot = nil
    }

    /// The call's bar and Live Activity name its session.
    mutating func renameVoiceTarget(sessionID: String, title: String) {
      guard let resolved = VoiceFeature.State.usableTitle(title),
            voice?.target.sessionID == sessionID,
            voice?.sessionTitle != resolved
      else { return }
      voice?.sessionTitle = resolved
    }

    /// The session moved on: Stop and every run-state read in flight are
    /// stale. The reducer cancels their effects when the generation changes.
    mutating func supersedeRunWork() {
      runWorkGeneration &+= 1
      isInterrupting = false
      stopAttempt = nil
    }

    mutating func resetLiveProjection() {
      liveText.removeAll(keepingCapacity: true)
      projectedMessageIDs.removeAll(keepingCapacity: true)
      lastProjectedMessageID = nil
    }

    /// A shell the current run is waiting on, as in the TUI's background hint.
    struct ForegroundWork: Equatable {
      var key: String
      var startedAt: Date?
    }

    var showsMoveToBackground: Bool {
      guard offersManualMoveToBackground, let key = movableWorkKey, !movedWorkKeys.contains(key) else { return false }
      return foregroundWork?.key == key
    }

    /// A send the server hasn't taken yet. It never blocks the next one: the
    /// outbox delivers them in order.
    var isSubmittingPrompt: Bool { promptStates.values.contains { $0.admission == .sent } }
    var hasPendingLocalPrompt: Bool {
      isSubmittingPrompt || queuedInputs.contains { promptStates[$0.id]?.ownsRun == true }
    }
    /// A send from here that will still reach the agent without the reader
    /// acting: admitted, or on its way and not held behind a failed send.
    var hasMovingLocalPrompt: Bool {
      queuedInputs.contains { promptStates[$0.id]?.ownsRun == true && promptStates[$0.id]?.admission == .admitted }
        || (isSubmittingPrompt && failedSends.isEmpty)
    }

    /// A send from here the agent takes without waiting for a run to end
    /// well: an admitted steering message (Stop resumes it), or one still on
    /// its way. A queued message isn't: after Stop, or with nothing running,
    /// it's parked until the reader sends it.
    var hasSteerOnItsWay: Bool {
      queuedInputs.contains { $0.delivery == .steer && promptStates[$0.id]?.ownsRun == true && promptStates[$0.id]?.admission == .admitted }
        || (failedSends.isEmpty && promptStates.contains { id, prompt in
          prompt.admission == .sent && (deliveryOverrides[id] ?? sentDeliveries[id]) != .queue
        })
    }

    var supportsFileUploads: Bool { !uploadUnsupportedServerIDs.contains(server.persistenceID) }
    var isUploadingFiles: Bool { composerAttachments.isUploadingFiles }
    var isWaitingForUploads: Bool { composerAttachments.isWaitingForUploads }

    /// Something to send: text, inline media, or files.
    var hasPromptContent: Bool {
      draftShape.hasText || composerAttachments.hasContent
    }

    /// The composer's text, inline media, and files, saved while elsewhere.
    var draftState: DraftState {
      get {
        DraftState(
          text: draft,
          attachments: pendingAttachments,
          files: pendingFiles,
          location: pendingLocation,
          chips: autocomplete.chips,
          undoSnapshot: composerAttachments.undoSnapshot
        )
      }
      set {
        draft = newValue.text
        pendingAttachments = newValue.attachments
        pendingFiles = newValue.files
        pendingLocation = newValue.location
        autocomplete.chips = newValue.chips
        composerAttachments.undoSnapshot = newValue.undoSnapshot
      }
    }

    /// Applies `change` to the session's composer (`parkedComposer` while a
    /// request holds the bar, or the live composer, rebasing any running
    /// recording onto `text`).
    mutating func applySessionComposer(_ change: (inout DraftState) -> Void) {
      var composer = sessionComposer
      change(&composer)
      if parkedComposer != nil {
        parkedComposer = composer
      } else {
        setTyped(composer.text)
        pendingAttachments = composer.attachments
        pendingFiles = composer.files
        pendingLocation = composer.location
        autocomplete.chips = composer.chips
        composerAttachments.undoSnapshot = composer.undoSnapshot
      }
    }

    /// Restores a saved composer. An upload still in flight when it was saved
    /// lost its effect, so it comes back as failed and retryable.
    mutating func restoreDraft(_ saved: DraftState) {
      applySessionComposer { composer in
        composer = saved
        composer.files = saved.files.map { file in
          guard file.isUploading else { return file }
          var interrupted = file
          interrupted.status = .failed("Couldn’t upload")
          return interrupted
        }
      }
      if parkedComposer == nil, hasLiveDictation { clearEditedUndoDraft() }
    }

    /// A failed upload blocks sending until it is retried or removed. Earlier
    /// sends still on their way never do.
    var canSendPrompt: Bool {
      !isWaitingForUploads && hasPromptContent && !pendingFiles.contains(where: \.isFailed)
    }

    /// Whether the selected model reads `input` ("pdf", "image") natively.
    func currentModelReads(_ input: String) -> Bool {
      guard let currentModel else { return false }
      return models.model(for: currentModel)?.inputs.contains(input) == true
    }

    /// A call is connecting, live, or leaving: its audio holds the session.
    /// A failed or dropped call's card leaves it free.
    var callOwnsAudio: Bool { voice.map { !$0.phase.showsCard } ?? false }

    var isLoadingEarlier: Bool {
      if case .loading = earlierHistory { true } else { false }
    }

    /// The newest finished compaction in the session a call is on, while the
    /// screen shows it. Nil without a call, so the scan only runs during one.
    var voiceCompaction: VoiceFeature.State.CompactionMark? {
      guard let session, voice?.target.sessionID == session.id else { return nil }
      return completedCompactionMark
    }

    /// Projects this screen's (or `targetScreen`'s) model pick, pending
    /// request state, and finished compaction onto the active call when the
    /// call targets that screen.
    mutating func syncVoiceTarget(from targetScreen: Self? = nil) {
      let target = targetScreen ?? self
      guard var voice, voice.target.sessionID == target.session?.id else { return }
      voice.pendingModel = target.sendModel
      voice.targetNeedsInput = target.hasPendingRequests
      if let mark = target.completedCompactionMark {
        voice.compactions[mark.sessionID] = mark.compactionID
      }
      self.voice = voice
    }

    /// Enforces cross-field invariants on `SessionFeature.State` after a
    /// parent (`HomeFeature`) constructs, restores, or retargets a screen
    /// outside `SessionFeature.body`'s `.onChange` hooks.
    mutating func reconcileInvariants(targetScreen: Self? = nil) {
      if !wantsRequestDock, isAnsweringRequest {
        endAnswering()
      }
      syncVoiceTarget(from: targetScreen)
    }

    /// Some request dock is (or should be) replacing the composer.
    var hasPendingRequests: Bool { requestDock.hasPendingRequests }

    var reviewRequestIDs: [String] { requestDock.reviewRequestIDs }

    /// Sessions a pending request waits on: their activity glyphs show Waiting for Input.
    var waitingSessionIDs: Set<String> { requestDock.waitingSessionIDs }

    /// Transient request failures stay quiet while connectivity is already
    /// explaining the outage. A failure becomes actionable only after the
    /// reconnect-triggered retry itself has settled unsuccessfully.
    var settledRequestLoadError: String? {
      guard requestsConnectionIsAvailable, requestLoadAttempt == nil else { return nil }
      return requestLoadError
    }

    var queuedInputRows: [OpenCodeQueuedInput] {
      queuedInputs.map { OpenCodeQueuedInput(input: $0, images: queuedInputImages[$0.id].flatMap { $0.isEmpty ? nil : $0 }) }
    }
}
