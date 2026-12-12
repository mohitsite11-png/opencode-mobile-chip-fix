import ComposableArchitecture
import Foundation

extension SessionFeature {
  /// Presentation data only. A new visit gets a new cancellation identity;
  /// known work paints immediately while its authoritative reads run again.
  struct SwitchSnapshot: Equatable {
    var session: OpenCodeSession
    var family: [OpenCodeSession]
    var familyReadAt: Date?
    var shells: [OpenCodeShell]
    /// Running jobs in the tree, kept by `jobUpdated` while away.
    var jobs: [String: OpenCodeJob] = [:]
    var permissions: [OpenCodePermissionRequest]
    var forms: [OpenCodeFormRequest]
    var formAnswers: [String: [String: OpenCodeFormValue]]
    var questionPageIndices: [String: Int]
    /// Docked questions left dragged down to their bar.
    var collapsedRequests: Set<String> = []
    /// What the bar held for each request or page (`answerDrafts`),
    /// including the words on it as the reader left.
    var answerDrafts: [String: String] = [:]
    var hasLoadedRequests: Bool
    var completedRequests: Set<String>
    /// The docked request the reader pinned (`selectedRequestID`).
    var selectedRequest: String?
    var queued: [OpenCodePendingInput]
    var positions: [String: State.PendingPromptPosition]
    var models: [OpenCodeModel]
    var currentModel: OpenCodeModelRef?
    var pendingModel: OpenCodeModelRef?
    var queuedPicks: [String: OpenCodeModelRef]
    var context: OpenCodeContextUsage?
    var movableWorkKey: String?
    var movedWorkKeys: Set<String>
    /// What was on screen as the reader left, for the New divider.
    var seenItemIDs: Set<String>
    var hasUnseenItems = false

    init?(_ state: State) {
      guard let session = state.session else { return nil }
      self.session = session
      family = state.familySessions
      familyReadAt = state.familyReadAt
      shells = state.shells
      jobs = state.jobs
      permissions = state.permissionRequests
      forms = state.formRequests
      formAnswers = state.formAnswers
      questionPageIndices = state.questionPageIndices
      collapsedRequests = state.requestDock.collapsedRequestIDs
      answerDrafts = state.answerDraftsIncludingBar
      hasLoadedRequests = state.hasLoadedPendingRequests
      completedRequests = state.completedRequestIDs
      selectedRequest = state.selectedRequestID
      queued = state.queuedInputs.filter { state.promptStates[$0.id]?.admission != .sent }
      let queuedIDs = Set(queued.map(\.id))
      positions = state.pendingPromptPositions.filter { queuedIDs.contains($0.key) }
      models = state.models
      currentModel = state.currentModel
      pendingModel = state.pendingModel
      queuedPicks = state.queuedPicks
      context = state.contextUsage
      movableWorkKey = state.movableWorkKey
      // A claim no send has acted on yet isn't a move.
      movedWorkKeys = state.movedWorkKeys.subtracting(state.autoBackgroundClaims.values)
      if !state.readsOnView {
        seenItemIDs = state.catchUpOpeningSeen ?? state.newMessagesBaseline ?? []
        hasUnseenItems = state.newMessages != nil || state.newMessagesUnread
      } else if let mark = state.newMessages,
                let index = state.items.lastIndex(where: { $0.id == mark.itemID }) {
        seenItemIDs = Self.seenTail(state.items[..<index])
        hasUnseenItems = true
      } else if let baseline = state.newMessagesBaseline,
                !baseline.isEmpty || state.newMessagesUnread || state.newMessagesBaselineTimestamp != nil || state.isTranscriptCovered || state.isBackgrounded || state.items.isEmpty {
        seenItemIDs = baseline.union(state.newMessagesWatched)
        hasUnseenItems = state.newMessagesUnread
      } else {
        seenItemIDs = Self.seenTail(state.items[...])
      }
    }

    /// The New divider goes after the last row the reader saw, so only the
    /// newest seen rows matter: the session reopens with its newest
    /// `initialFetchLimit` rows, and this keeps a few windows' worth in case
    /// some went meanwhile (a revert, a rewrite), never every row paged in.
    static let seenTailLimit = 4 * SessionFeature.initialFetchLimit

    static func seenTail(_ items: ArraySlice<OpenCodeTranscriptItem>) -> Set<String> {
      Set(items.suffix(seenTailLimit).lazy.map(\.id))
    }

    func restore(into state: inout State) {
      if let selected = state.session, session.updatedAt >= selected.updatedAt {
        if session.updatedAt > selected.updatedAt {
          state.session = session
        } else {
          state.session?.revertMessageID = session.revertMessageID
        }
      }
      state.familySessions = family
      state.familyReadAt = familyReadAt
      state.permissionRequests = permissions
      state.formRequests = forms
      state.formAnswers = Dictionary(uniqueKeysWithValues: forms.map { ($0.id, formAnswers[$0.id] ?? $0.defaultAnswers) })
      state.questionPageIndices = questionPageIndices
      state.requestDock.collapsedRequestIDs = collapsedRequests
      if !state.isAnsweringRequest { state.answerDrafts = answerDrafts }
      state.hasLoadedPendingRequests = hasLoadedRequests
      state.completedRequestIDs = completedRequests
      // The pin comes back only while its request is still waiting.
      state.selectedRequestID = selectedRequest
      state.pruneRequests()
      restoreSessionData(into: &state)
      // A waiting request takes the composer from the first frame: the
      // screen, a Catch Up card, or the session Catch Up returns to.
      if state.wantsRequestDock, !state.isAnsweringRequest { state.beginAnswering() }
    }

    /// Drops requests matching `shouldRemove` and any answers, pages, or pin
    /// for requests no longer cached.
    mutating func pruneRequests(removing shouldRemove: (any PendingRequest) -> Bool = { _ in false }) {
      permissions.removeAll { shouldRemove($0) }
      forms.removeAll { shouldRemove($0) }
      let live = Set(permissions.map(\.id) + forms.map(\.id))
      SessionFeature.prune(&formAnswers, to: live)
      SessionFeature.prune(&questionPageIndices, to: live)
      collapsedRequests.formIntersection(live)
      SessionFeature.pruneAnswerDrafts(&answerDrafts, to: live)
      if let selectedRequest, !live.contains(selectedRequest) { self.selectedRequest = nil }
    }

    /// `jobUpdated` for a session left: kept while it runs in this tree.
    mutating func apply(_ job: OpenCodeJob) {
      let owned = [job.ownerSessionID, job.sessionID].contains { owner in
        owner == session.id || family.contains { $0.id == owner }
      }
      if job.isRunning, owned {
        if jobs[job.id] != job { jobs[job.id] = job }
      } else if jobs[job.id] != nil {
        jobs[job.id] = nil
      }
    }

    /// Family navigation keeps the family's current discovery and requests.
    func restoreSessionData(into state: inout State) {
      state.shells = shells
      state.restoredShellIDs = Set(shells.map(\.id))
      state.jobs = jobs
      let promoted = Set(state.promotedPromptIDs).union(SessionFeature.promptIDs(in: state.items))
      // The outbox is the source of truth for this phone's own sends, and
      // the screen may already show them (`restoreOutbox`): they're laid
      // over the snapshot, never replaced by it.
      let local = state.queuedInputs.filter { state.promptStates[$0.id] != nil }
      let localIDs = Set(local.map(\.id))
      state.queuedInputs = queued.filter { !promoted.contains($0.id) && !localIDs.contains($0.id) } + local
      state.pendingPromptPositions = positions.filter { !promoted.contains($0.key) && !localIDs.contains($0.key) }
        .merging(state.pendingPromptPositions.filter { localIDs.contains($0.key) }) { _, local in local }
      state.models = models
      state.currentModel = currentModel
      state.pendingModel = pendingModel
      state.queuedPicks.merge(queuedPicks) { current, _ in current }
      state.syncVoiceModel()
      state.sessionSheet?.pendingModel = pendingModel
      state.contextUsage = context
      state.movableWorkKey = movableWorkKey
      state.movedWorkKeys = movedWorkKeys
    }
  }
}

/// The authoritative read in flight. Its unique ID rejects the response of
/// any read abandoned before it.
extension SessionFeature.State {
  struct Refresh: Equatable {
    var id: Int
    var reason: SessionFeature.RefreshReason
    /// A newer request that may have raced this read earns one follow-up.
    var followup: SessionFeature.RefreshReason?
    /// Live events that raced this read, replayed onto its result.
    var racedEvents: [OpenCodeLiveContentEvent] = []
    /// A model was applied or switched while it was on its way: what it
    /// read of the session may predate that.
    var modelChanged = false
    /// A revert was staged, redone, or committed while it was on its way:
    /// what it read of the session may predate that.
    var revertChanged = false
    /// The session moved folders while it was on its way.
    var directoryChanged = false
  }
}

