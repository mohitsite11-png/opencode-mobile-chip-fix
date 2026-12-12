import ComposableArchitecture
import Foundation

/// The Working line's manual Move to Background action (and its VoiceOver
/// action). Off for now: a steer moves blocking work on its own (Move to
/// Background When Steering), so offering it too adds nothing.
enum MoveToBackground {
  static let showsManualAction = false
}

@Reducer
struct SessionFeature {
  static let initialFetchLimit = 30
  /// The window fetched before the first frame. Small enough to paint in one
  /// round-trip on cellular; `firstContentFrameRendered` fills to
  /// `initialFetchLimit` right after (see perf/responsiveness.md, H2).
  static let firstFrameFetchLimit = 12
  /// The rows a session opens with, and the least a reader back at the end keeps.
  static let baseVisibleLimit = 20
  /// A reader back at the end keeps at least this many rows (entries) above
  /// it: more than a 13" iPad's screen even when every row is one line.
  static let settledWindowEntries = 45
  /// The most rows a settled window reaches back to keep a turn whole.
  static let settledWindowCap = 120
  /// How long after a browsing reader returns to the end the window lets go
  /// of the rows above: after Jump to latest's glide, however far it went.
  static let windowResetDelay: Duration = .seconds(2)

  @ObservableState
  struct State: Equatable, Identifiable {
    /// Home assigns a fresh value per opened detail. TCA cancels a presented
    /// child's effects only when its identity changes, so without this a
    /// drawer switch that swaps one session for another in place would leave
    /// the old session's polls and dictation running.
    var navigationID = 0
    /// Home assigns a fresh value per screen move (`detailGeneration`), even
    /// when a live call or carried recording keeps `navigationID` unchanged.
    var visit = 0
    var isVisible = false
    /// What was on screen when the reader last left (the drawer, another
    /// session, the app), until the read after their return settles it.
    var newMessagesBaseline: Set<String>?
    /// Server-side viewed timestamp (ms) when an unread session opens without
    /// a phone-local seen snapshot, until the read after opening settles it.
    var newMessagesBaselineTimestamp: Int64?
    /// Whether the session opened unread, so an empty baseline marks the
    /// unread turn when no item IDs or timestamps match.
    var newMessagesUnread = false
    /// Unseen baseline retained while the mark sits at the top of a paged
    /// window (`earlierHistory != .exhausted`), so loading an earlier page
    /// moves the divider to the true first unseen row.
    @ObservationStateIgnored var newMessagesEarlierBaseline: NewMessagesEarlierBaseline?
    /// Rows that streamed in while the reader watched, before that read
    /// settled: seen, though rows the read brings above them may not be.
    var newMessagesWatched: Set<String> = []
    /// What a Catch Up card's reader had seen as it opened: kept unread,
    /// it's what they've seen next time too.
    var catchUpOpeningSeen: Set<String>?
    /// The New divider: above the first row that arrived while they were away.
    var newMessages: NewMessagesMark?
    var newMessagesGeneration = 0
    /// The last row of a mark that fit on screen, so the list showed it at
    /// the bottom without the divider: seen once the reader is in front of it.
    var newMessagesFitThrough: String?
    /// The last span of new rows found folded into a group already on screen,
    /// so deltas that add no row don't rebuild its turn to find that again.
    @ObservationStateIgnored var newMessagesFolded: NewMessagesFold?
    /// False for a catch-up card: the reader's swipe decides whether it was read.
    var readsOnView = true
    /// Whether a pending-request snapshot has arrived for this screen yet.
    var hasLoadedPendingRequests = false
    var viewedIdle: [String: Int64] = [:]
    var server: OpenCodeServer
    /// nil while drafting a new session; set once the first message creates it.
    var session: OpenCodeSession?
    var draftProject: OpenCodeProject?
    var projects: [OpenCodeProject] = []
    /// Prompts offered above an empty draft (the first computer's session).
    var starterPrompts: [String] = []
    var items: [OpenCodeTranscriptItem] {
      didSet { itemsRevision = TranscriptItemsRevision() }
    }
    /// Names `items` up to its last row: any change to it mints a new one,
    /// except `replaceItem(at:with:)` streaming into the last row, so the
    /// transcript's projection knows the rows above are as it last saw them
    /// without comparing them.
    @ObservationStateIgnored var itemsRevision = TranscriptItemsRevision()
    var isLoading: Bool
    var initialTranscriptRequestIsExternal = false
    var initialTranscriptIsFresh = false
    /// `PerfTimeline`'s revision of the last REST window applied, carried to
    /// the transcript so it can report that window rendered. Always nil
    /// unless measuring.
    var perfSnapshotRevision: Int?
    var hasRenderedFirstContentFrame = false
    var nextRefreshID = 0
    var refresh: Refresh?
    var streamIsHealthy = false
    /// The cadence of the running pending-work poll; nil while it is stopped.
    var pendingWorkPollSeconds: Int?
    var watchdogSchedule: WatchdogSchedule?
    /// When the watchdog would have read had a cover not paused it (nil: none
    /// was armed); the uncover reads the transcript only once that's passed
    /// (`pollingPauseChanged`).
    var pausedWatchdogDeadline: AnyClock<Duration>.Instant?
    var watchdogGeneration = 0
    var streamSupportsProjection = false
    /// Raw live text is retained separately from rendered markdown so batches
    /// append exactly once and `text.ended` can replace the complete value.
    var liveText: [String: String] = [:]
    var projectedMessageIDs: Set<String> = []
    var lastProjectedMessageID: String?
    var resync: ResyncState?
    var refreshFailed = false
    var loadError: String?
    var visibleLimit = SessionFeature.baseVisibleLimit
    /// The leading edge of the window when the reader leaves the live tail.
    /// Appends may grow that window, but cannot evict the rows being read.
    var browsingWindowStartID: String?
    var earlierHistory: EarlierHistory = .unknownEdge
    var earlierHistoryError: String?
    /// An automatic page failed because the server was unreachable; page
    /// again quietly once the connection is back instead of showing an error.
    var earlierHistoryRetriesOnReconnect = false
    var historyGeneration = 0
    /// Invalidates cursor reads independently of the transcript visit. A gap
    /// repair must not reset UIKit's reading position or disclosure state.
    var earlierHistoryGeneration = 0
    /// The leading row of the last cursor page. Retained older windows can
    /// precede it when a refresh skipped an interval, so the next page inserts
    /// here rather than blindly before the entire transcript.
    var earlierHistoryInsertionID: String?
    /// Identifies the optimistic row most recently appended by an explicit
    /// send. UIKit uses the generation as an edge-trigger for choreography.
    var lastSentItemID: String?
    var sendGeneration = 0
    var draft = "" {
      didSet {
        if nonSendNewlineDraft != draft {
          nonSendNewlineDraft = nil
        }
        let shape = DraftShape(draft)
        if draftShape != shape { draftShape = shape }
      }
    }
    /// Whether `draft` is empty or blank, kept beside it: views that only
    /// care about that observe this, so a keystroke doesn't redraw them.
    private(set) var draftShape = DraftShape()
    /// The draft produced by `⇧↩` or a single-newline paste (`nonSendNewlineInserted`),
    /// so `.binding(\.draft)` and `.onChange(of: store.draft)` treat its trailing
    /// newline as an edit rather than Return-to-send.
    var nonSendNewlineDraft: String?
    var autocomplete = ComposerAutocompleteState()
    var isAwaitingReply = false
    var isInterrupting = false
    /// Names the run-state work in flight: a Stop's retries and reads, the
    /// read after a run's end, and Send Now's wake. Anything that moves the
    /// session on (a new run, a send, a delivered steering message, a switch,
    /// leaving the app) supersedes it (`supersedeRunWork`), and its effects'
    /// actions, carrying an older generation, do nothing.
    var runWorkGeneration = 0
    var stopAttempt: StopAttempt?
    /// In the background, Stop's request carries on under a background task,
    /// but reads wait for the return.
    var isBackgrounded = false
    /// The Working line's run, for its orb and finale; purely visual.
    var workingRun = WorkingRun()
    var dictation = DictationFeature.State()
    /// The scene is active. A held mic's touch that ends while it isn't (the
    /// app leaving, Control Center) was taken by the system, not let go.
    var isSceneActive = true
    /// Control Center or a system alert hid the screen (the scene went
    /// inactive, not to the background): what it was reading carries on,
    /// and the return restarts nothing. Going on into the background leaves.
    var isHiddenForGlance = false
    /// The receipt a read accepted during the glance owes, sent on return.
    var glanceReceipt: ViewReceipt?
    /// Home swapped this detail in place under a live call or recording, so
    /// the previous session's loops still run under this identity until
    /// `.task` stops them.
    var inheritsLiveWork = false
    /// The server is running this session (any client or agent) — driven by
    /// live execution events. Shows the working indicator for external runs.
    var isExternallyActive = false
    /// Admitted-but-unpromoted work: what you (or another client) sent while a
    /// run was in flight. Projected history omits it, so without this the
    /// message vanishes until the runner promotes it.
    var queuedInputs: [OpenCodePendingInput] = []
    /// Placement for prompts first seen on this screen, including voice and
    /// other clients. Kept until a transcript echo or explicit cancellation.
    var pendingPromptPositions: [String: PendingPromptPosition] = [:]
    /// Withdrawn here; hidden from inbox reads that started before the cancel.
    var cancelledInputIDs: Set<String> = []
    /// The delivery each mid-run send's POST carried, until it's admitted:
    /// a change made while it's in flight goes to the server once it is.
    var sentDeliveries: [String: OpenCodeDelivery] = [:]
    /// Deliveries changed here (Send Now, Move to Queue) that the server
    /// hasn't confirmed yet. Inbox reads keep these until they list them,
    /// so an older read never bounces a message back.
    var deliveryOverrides: [String: OpenCodeDelivery] = [:]
    /// Sends the server never took, in the order they failed. Each keeps its
    /// bubble in the transcript, dimmed, until Retry, Edit, or Delete, or
    /// until the server turns out to have it after all.
    var failedSends: IdentifiedArrayOf<FailedSend> = []
    /// The failed send whose Move to is on its way; Move to and Retry wait.
    var movingFailedSendID: String?
    /// Prompt IDs whose client-rendered transcript parts have not appeared in
    /// an authoritative history window yet.
    var optimisticPromptIDs: Set<String> = []
    /// Durable per-message echoes waiting for a page that includes them. They
    /// keep their history position, unlike an undelivered optimistic tail.
    var echoedPromptIDs: Set<String> = []
    /// Notices (a subagent or shell finishing) placed in `items` from the
    /// inbox and not yet seen in history. Like the desktop's compact
    /// timeline, each rides at the end of the turn it arrived in, so it folds
    /// into that turn's Used N group; delivery keeps its ID and its place.
    var pendingNoticeIDs: Set<String> = []
    /// Prompts sent from this screen that have not reached the transcript.
    var promptStates: [String: PromptState] = [:]
    var nextPromptRequestEpoch = 0
    /// Sends the outbox is trying again after a failure that may pass.
    /// A draft's outbox lane, named by its first send, so every send made
    /// before the session exists goes to the session that send creates.
    var outboxDraftID: String?
    /// The empty session a call started on this draft is creating in its
    /// project (a client-minted ID), until it lands or fails.
    var callSessionID: String?
    /// The session this screen's draft became: its transcript carries on
    /// from the draft's rather than starting over.
    var draftBecameSessionID: String?
    /// Short tombstone window rejecting inbox responses that raced a prompt's
    /// or a notice's authoritative transcript promotion.
    var promotedPromptIDs: [String] = []
    /// Local-only image presentation keyed by the authoritative prompt ID.
    var queuedInputImages: [String: [OpenCodeImageAttachment]] = [:]
    var models: [OpenCodeModel] = [] {
      didSet { if models != oldValue { modelsRevision &+= 1 } }
    }
    /// Bumped whenever `models` changes: a cheap key for what's built from
    /// them (One Picker's catalog) instead of comparing the whole catalog.
    private(set) var modelsRevision = 0
    var isLoadingModels = false
    var modelsLoadError: String?
    var modelFilter = ""
    /// Show All in the picker (Hide Unused Models): lists hidden models too
    /// until the picker closes.
    var showsAllModels = false
    /// The composer's model: the one the model button shows and sends use.
    var currentModel: OpenCodeModelRef?
    /// A draft's: the model of the person's last session on this server
    /// (Home's list), which it starts on when nothing better is known
    /// (`OpenCodeModelCatalog.newSessionModel`).
    var lastSessionModel: OpenCodeModelRef?
    /// The model a draft chose by itself, while it's still the one shown: a
    /// later catalog read (a cold server's providers arriving) chooses again,
    /// and a pick replaces it for good.
    var automaticModel: OpenCodeModelRef?
    /// A model picked in this session that the server may not have yet. As
    /// in the TUI, a pick only changes the composer: every send (typed or a
    /// call's delegation) and compaction applies it just before its request,
    /// until one the server admitted clears it (`modelApplied`). Until then
    /// it's applied again, which the server ignores when unchanged.
    var pendingModel: OpenCodeModelRef?
    /// Picks still waiting in this family's other sessions, kept while
    /// another is on screen.
    var familyPendingModels: [String: OpenCodeModelRef] = [:]
    /// The pick each queued send was sent with. Like the desktop app, a
    /// queued send never switches the run it waits behind: its pick waits
    /// until the message starts (its transcript echo), or Send Now makes it
    /// a steer, and is then applied if it's still the waiting pick.
    var queuedPicks: [String: OpenCodeModelRef] = [:]
    /// A queued send's pick whose message just started, for the effect that
    /// applies it (`applyQueuedPick`).
    var queuedPickDue: OpenCodeModelRef?
    var agentSelection = AgentSelectionState()
    var projectFilter = ""
    var composerAttachments = ComposerAttachmentsFeature.State()
    /// Bumped when something asks for the keyboard in this composer (a
    /// share continued in the app); the view focuses the field on a change.
    var composerFocusRequest = 0
    /// A Send Later share the composer took while empty: Home sends it
    /// (`sharedSendRequested`) once it lands here.
    var sharedSend: SharedComposerDraft.Send?
    /// The IDs the shared send goes under: the ones the share sheet already
    /// tried (its message, and a New Session it may have created), so a try
    /// that reached the server can't land twice. Only that send takes them:
    /// they're forgotten whenever it doesn't go (`forgetSharedSend`).
    var sharedMessageID: String?
    var sharedSessionID: String?
    var requestDock = RequestDockFeature.State()
    var familySessions: [OpenCodeSession] = []
    var familyReadAt: Date?
    /// The family read in flight, and whether another waits behind it.
    @ObservationStateIgnored var familyRead = CoalescedRead()
    var familyRootID: String?
    var activeFamilySessionIDs: Set<String> = []
    /// Runs that started or ended since the latest family read began,
    /// re-applied over its older active status.
    var familyRunChanges: [String: Bool] = [:]
    var familyTranscriptCache: [String: [OpenCodeTranscriptItem]] = [:]
    var catchUpFamilyDrafts: [String: DraftState] = [:]
    /// Mutually exclusive sheets: an optional enum can never present both.
    var activePicker: ActivePicker?
    /// Edit's undo is on its way (`stageRevert`).
    var isUndoingLastMessage = false
    /// A voice call that starts on this session and can retarget across sessions.
    @Presents var voice: VoiceFeature.State?
    /// A subagent pushed over its parent: its calls start on the session at
    /// the bottom of the stack, which owns them (`Delegate.callRequested`),
    /// and follow whichever screen is on top.
    var callsFromRoot = false
    /// A pushed subagent covers this screen: it keeps reading, but only the
    /// screen on top announces a request's arrival.
    var isCovered = false
    /// Something sits over the transcript (a pushed subagent, its browser,
    /// Settings): what arrives isn't in front of the reader.
    var isTranscriptCovered = false
    /// Covered, with no call on it and no Ask answering in its browser: the
    /// timed reads wait until it's back (`HomeFeature.State.syncPollingPause`).
    var isPollingPaused = false
    /// The in-app browser over this session (Experimental).
    var browser = BrowserFeature.State()
    /// A link tap waiting on the system to say whether an app claims it
    /// (Open Links in Apps). Only its own answer opens the fallback; any later
    /// navigation drops it, and a switch builds a fresh state without it.
    var linkProbe: LinkProbe?
    /// What the session IDs linked in this transcript name (`SessionLink`),
    /// filled from the family, then by Home from its list and one fetch each.
    var sessionLinks: [String: SessionLinkTarget] = [:]
    @Shared(.favoriteModelIDs) var favoriteModelIDs: Set<String>
    @Shared(.modelVisibilityByServer) var modelVisibilityByServer: [String: ModelVisibility]
    @Shared(.experimental(.hideModels)) var hideModelsExperiment = false
    @Shared(.recentModelIDs) var recentModelIDs: [String] = []
    @Shared(.modelVariants) var modelVariants: [String: String] = [:]
    @Shared(.modelDisplayNamesByServer) var modelDisplayNamesByServer: [String: ModelDisplayNames] = [:]
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    @Shared(.xaiAPIKey) var xaiAPIKey: String?
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var serverVoiceSupportByServer: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var voiceModelsByServer: [String: ServerVoiceModelsAnswer]
    @Shared(.uploadUnsupportedServerIDs) var uploadUnsupportedServerIDs: Set<String>
    @Shared(.returnKeySends) var returnKeySends = false

    /// Plain optional, not `@Presents`: the Session sheet's state outlives the sheet
    /// (`activePicker == .session`) so the header's `…` menu (`sessionMenu`) can
    /// run rename, auto-rename, compact, fork, export, and delete confirmations
    /// without opening the sheet, and switching from the sheet to the Model
    /// picker (`activePicker == .model`) or dismissing while a fork/export is
    /// in flight does not cancel its effects.
    var sessionSheet: SessionSheetFeature.State?
    /// The server's folders, browsed from the Project sheet; open with it.
    @Presents var folderBrowser: FolderBrowserFeature.State?
    /// Session Media: what the session shared, open with its sheet
    /// (`activePicker == .media`).
    @Presents var sessionMedia: SessionMediaFeature.State?
    /// What the latest reply filled; nil when unknown or nothing fills it.
    var contextUsage: OpenCodeContextUsage?
    /// A step ended since the last context read, so the next refresh reads it.
    var contextNeedsRead = false

    init(
      server: OpenCodeServer,
      session: OpenCodeSession,
      projects: [OpenCodeProject] = [],
      cachedItems: [OpenCodeTranscriptItem]? = nil,
      initialTranscriptRequestIsExternal: Bool = false,
      isRunning: Bool = false,
      navigationID: Int = 0,
      visit: Int? = nil
    ) {
      self.navigationID = navigationID
      self.visit = visit ?? navigationID
      self.server = server
      self.session = session
      self.projects = projects
      familySessions = [session]
      familyRootID = session.id
      activeFamilySessionIDs = isRunning ? [session.id] : []
      let initialItems = cachedItems ?? []
      items = initialItems
      shellToolStatuses = Self.shellToolStatuses(in: initialItems)
      scriptLabels = Self.scriptLabels(in: initialItems)
      subagentToolSessionIDs = Self.subagentToolSessionIDs(in: initialItems)
      isLoading = cachedItems == nil
      self.initialTranscriptRequestIsExternal = initialTranscriptRequestIsExternal
      currentModel = session.model
      isExternallyActive = isRunning
    }

    init(
      server: OpenCodeServer,
      draftProject: OpenCodeProject?,
      projects: [OpenCodeProject],
      lastSessionModel: OpenCodeModelRef? = nil,
      navigationID: Int = 0,
      visit: Int? = nil
    ) {
      self.navigationID = navigationID
      self.visit = visit ?? navigationID
      self.server = server
      session = nil
      self.draftProject = draftProject
      self.projects = projects
      self.lastSessionModel = lastSessionModel
      items = []
      isLoading = false
      // A draft has no history to page; the flag stays true once created.
      earlierHistory = .exhausted
      // The model comes with the catalog: the configured one, else the last
      // one picked, else the last session's (`OpenCodeModelCatalog.newSessionModel`).
    }

    /// Running shells of the selected session; reset when the selection changes.
    var shells: [OpenCodeShell] = []
    /// Restored live arrivals predate the next list and must be removable by
    /// it; only newly arriving events can race that read.
    var restoredShellIDs: Set<String> = []
    /// An exit can beat the list response that still reports the shell.
    var endedShellIDs: Set<String> = []
    /// Running background jobs in the selected session's tree: listed when
    /// it opens or the stream reconnects, then kept by `jobUpdated`.
    var jobs: [String: OpenCodeJob] = [:]
    /// Job updates since the last jobs read started (nil: it settled),
    /// re-applied over that read's older list, like `familyRunChanges`.
    var jobChangesDuringRefresh: [String: OpenCodeJob?] = [:]
    /// Scripts (job IDs) and subagents (session IDs) whose Stop is on its way.
    var stoppingIDs: Set<String> = []
    /// Each backgrounded script's first line, by job ID, from the
    /// `execute` call that moved it (`metadata.jobID`).
    var scriptLabels: [String: String] = [:]
    /// Status of the latest tool call for each shell ID in `items`, kept as a
    /// small `Equatable` map so `backgroundShells` does not observe `items`.
    var shellToolStatuses: [String: OpenCodeToolCall.Status] = [:]
    /// Session IDs referenced by `subagent` or `task` tool calls in `items`,
    /// kept alongside `shellToolStatuses` so `transcriptSubagents` does not
    /// scan `items`.
    var subagentToolSessionIDs: Set<String> = []

    mutating func syncShellToolStatuses() {
      let next = Self.shellToolStatuses(in: items)
      if shellToolStatuses != next { shellToolStatuses = next }
      let nextSubagents = Self.subagentToolSessionIDs(in: items)
      if subagentToolSessionIDs != nextSubagents { subagentToolSessionIDs = nextSubagents }
      let nextScripts = Self.scriptLabels(in: items)
      if scriptLabels != nextScripts { scriptLabels = nextScripts }
    }

    nonisolated static func scriptLabels(in items: [OpenCodeTranscriptItem]) -> [String: String] {
      var labels: [String: String] = [:]
      for item in items {
        guard case let .tool(_, call) = item, let script = scriptLabel(call) else { continue }
        labels[script.jobID] = script.label
      }
      return labels
    }

    /// A script moved to the background ends its `execute` call with the
    /// job's ID; its first non-blank line names it.
    nonisolated static func scriptLabel(_ call: OpenCodeToolCall) -> (jobID: String, label: String)? {
      guard call.name == "execute", call.status == .completed,
            let jobID = call.metadata["jobID"]?.string, !jobID.isEmpty,
            let line = call.input.object?["code"]?.string?
              .split(whereSeparator: \.isNewline).lazy
              .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty })
      else { return nil }
      return (jobID, line)
    }

    nonisolated private static func shellToolStatuses(
      in items: [OpenCodeTranscriptItem]
    ) -> [String: OpenCodeToolCall.Status] {
      var statuses: [String: OpenCodeToolCall.Status] = [:]
      for item in items {
        guard case let .tool(_, call) = item,
              let shellID = call.metadata["shellID"]?.string
        else { continue }
        statuses[shellID] = call.status
      }
      return statuses
    }

    nonisolated private static func subagentToolSessionIDs(
      in items: [OpenCodeTranscriptItem]
    ) -> Set<String> {
      var ids: Set<String> = []
      for item in items {
        guard case let .tool(_, call) = item,
              call.name == "subagent" || call.name == "task",
              let sessionID = call.metadata["sessionID"]?.string,
              !sessionID.isEmpty
        else { continue }
        ids.insert(sessionID)
      }
      return ids
    }

    /// Shells that outlive their tool call, matching the TUI's shell count
    /// minus commands the agent is still waiting on in the foreground. A
    /// live-started shell counts only once its tool call returns, so a short
    /// command never flashes the indicator before its progress event lands.
    var backgroundShells: [OpenCodeShell] {
      guard let sessionID = session?.id, !shells.isEmpty else { return [] }
      return shells.filter { shell in
        guard shell.sessionID == sessionID else { return false }
        if shell.isUserCommand { return true }
        guard let status = shellToolStatuses[shell.id] else { return shell.isListed }
        return status == .completed || status == .error
      }
    }

    /// The live output sheet for one shell.
    @Presents var shellOutput: ShellOutputFeature.State?

    /// Something the person opened over this session: a picker or sheet
    /// (model, project, requests, session), a call, folders, a shell's
    /// output, the in-app browser, or an answer to a request.
    var presentsOverSession: Bool {
      activePicker != nil || voice != nil || folderBrowser != nil || shellOutput != nil
        || browser.isOpen || requestDock.isAnswering
    }

    /// Only the transcript's tail can hold the run's current tool.
    var foregroundWork: ForegroundWork? {
      guard isRunning, session != nil else { return nil }
      for item in items.suffix(64).reversed() {
        guard case let .tool(id, call) = item, call.messageID != nil, call.status == .running,
              call.isShell else { continue }
        return ForegroundWork(key: id, startedAt: call.startedAt)
      }
      return nil
    }

    /// Whether the Working line offers Move to Background at all.
    var offersManualMoveToBackground = MoveToBackground.showsManualAction
    /// The foreground work that has blocked the run long enough to offer moving it.
    var movableWorkKey: String?
    /// Work already moved (or being moved) from here; never offered again.
    var movedWorkKeys: Set<String> = []
    /// Work a steering send has claimed to move before it's posted, by the
    /// send's message ID. A claim the send never acts on (moved to the queue,
    /// deleted, stopped) is released, so the work can be moved again.
    var autoBackgroundClaims: [String: String] = [:]

    /// A quiet line under a send waiting behind one that failed. A send
    /// being tried again shows nothing: it reads as sent until it fails for
    /// good (its retries are in the app log).
    var deliveryNotes: [String: DeliveryNote] {
      guard !failedSends.isEmpty else { return [:] }
      var notes: [String: DeliveryNote] = [:]
      for (id, prompt) in promptStates where prompt.admission == .sent { notes[id] = .waiting }
      return notes
    }

    /// The newest finished compaction in this screen's session.
    var completedCompactionMark: VoiceFeature.State.CompactionMark? {
      guard let session else { return nil }
      for item in items.reversed() {
        if case let .compaction(id, info) = item, (info?.status ?? .completed) == .completed {
          return VoiceFeature.State.CompactionMark(sessionID: session.id, compactionID: id)
        }
      }
      return nil
    }

    func items(excluding promptIDs: Set<String>) -> [OpenCodeTranscriptItem] {
      guard !promptIDs.isEmpty else { return items }
      return items.filter { TranscriptEntry.promptID(for: $0).map { !promptIDs.contains($0) } ?? true }
    }

    var browsingStartIndex: Int? {
      browsingWindowStartID.flatMap { id in
        if items.first?.id == id { return 0 }
        return index(ofItemID: id, near: latestWindowStart)
          ?? items.firstIndex(where: {
            let messageID = SessionFeature.messageID(for: $0)
            return messageID == id || id.hasPrefix(messageID + "-")
          })
      }
    }

  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case task
    case firstContentFrameRendered
    case previewStateReplaced(State)
    /// The Working line drew a run's Starting Up or finale for as long as it lasts.
    case workingRunElapsed(Int)
    case visibilityChanged(Bool)
    case resyncDelayElapsed(refreshID: Int)
    case resyncMinimumElapsed
    case viewAcknowledged(sessionID: String, idle: Int64)
    case refreshRequested(RefreshReason)
    case watchdogElapsed(generation: Int)
    case refreshResponse(sessionID: String, requestID: Int, Result<AuthoritativeRefresh, OpenCodeClientError>)
    case acceptedTranscriptUpdated(sessionID: String, items: [OpenCodeTranscriptItem])
    case eventStreamConnected(OpenCodeServer)
    case contentBatch(sessionID: String, events: [OpenCodeLiveContentEvent])
    case messageInvalidated(sessionID: String)
    case externalRunStateChanged(isRunning: Bool)
    case transcriptBrowsingChanged(Bool)
    /// The reader has been back at the end for `windowResetDelay`.
    case renderedWindowSettled
    /// The reader reached the end with the New divider scrolled out of view.
    case newMessagesPassed(generation: Int)
    /// Everything the mark covered fit on screen: the list showed it at the
    /// bottom, without the divider.
    case newMessagesFit(generation: Int)
    case showEarlierTapped
    case fillEarlierHistory
    case earlierHistoryResponse(sessionID: String, generation: Int, cursor: String?, Result<OpenCodeTranscriptPage, OpenCodeClientError>)
    case sendTapped
    /// Sends the Send Later share the composer took (`sharedSend`).
    case sharedSendRequested
    case queueTapped
    case returnKeyTapped
    case commandReturnTapped
    case nonSendNewlineInserted(String)
    case dictation(DictationFeature.Action)
    /// The scene became active, or stopped being active (inactive or background).
    case sceneActiveChanged(Bool)
    /// The scene went to the background (not merely inactive).
    case sceneEnteredBackground
    /// Home paused or resumed this screen's timed reads (`isPollingPaused`).
    case pollingPauseChanged(Bool)
    case voiceTapped
    /// Dictation let go of the audio session: the call it waited for starts.
    case callAudioYielded(atEar: Bool)
    /// Raise to Talk: the phone came up to the user's ear.
    case raisedToEar
    /// Raise to Talk: the phone is at the ear, or left it.
    case atEarChanged(Bool)
    case copyTextTapped(String)
    /// Selected text in an assistant reply quoted into the composer draft.
    case quoteTextTapped(String)
    case voiceExitFinished
    case voice(PresentationAction<VoiceFeature.Action>)
    case browser(BrowserFeature.Action)
    /// A choice from a reply link's menu. Share is presented by the view.
    case linkMenu(LinkMenuAction, URL)
    /// A public web link tapped in a reply with Open Links in Apps on: the
    /// app that claims it opens it, else it opens as it would without.
    case linkTapped(URL)
    /// The system's answer for the probe `id`.
    case universalLinkResponse(id: UUID, openedInApp: Bool)
    /// Session IDs a reply shows (`SessionLink`); Home resolves their titles.
    case sessionLinksAppeared([String])
    /// Home: what's on screen changed (another session, a subagent pushed
    /// or popped, a family switch, a Catch Up card): a link tap still
    /// waiting here opens nothing.
    case visibleScreenChanged
    /// A send asked for earlier, once its last words or uploads landed.
    case deferredSendReady(OpenCodeDelivery)
    case interruptTapped
    /// The server took Stop: `interrupted` is false when nothing was running.
    case interruptAcknowledged(sessionID: String, generation: Int, interrupted: Bool)
    /// Stop didn't take: its request failed through every retry, or the run
    /// was still going when the reads ran out.
    case interruptFailed(sessionID: String, generation: Int)
    /// A next run took the steering messages waiting at Stop: it took.
    case interruptResumed(sessionID: String, generation: Int)
    /// The server's own word on whether the session runs, read where the
    /// event stream may have missed a run's end or start.
    case runStateRead(sessionID: String, generation: Int, isActive: Bool)
    /// Send Now couldn't wake the session with a steering message left behind.
    case strandedSteerSendFailed(sessionID: String, generation: Int, inputID: String, OpenCodeClientError, restoring: OpenCodeDelivery? = nil)
    case sessionCreated(OpenCodeSession)
    /// The empty session a call started on a draft asked for.
    case callSessionResponse(Result<OpenCodeSession, OpenCodeClientError>)
    case promptFailed(sessionID: String?, OpenCodeClientError, PendingPrompt)
    case promptAdmitted(sessionID: String, messageID: String, requestEpoch: Int)
    /// The outbox is trying a send again after a failure that may pass.
    case promptEchoResponse(sessionID: String, messageID: String, requestEpoch: Int, items: [OpenCodeTranscriptItem])
    case remotePromptMissing(sessionID: String, messageID: String, requestEpoch: Int)
    case replyCompleted(sessionID: String)
    case transcriptResponse(sessionID: String, Result<[OpenCodeTranscriptItem], OpenCodeClientError>, pageCursor: AuthoritativeRefresh.PageCursor? = nil)
    case voicePromptAdmitted(sessionID: String)
    case modelButtonTapped
    /// The composer grew into the model list (no sheet): refresh the catalog.
    /// Never touches the search: it arrives after the glass has grown, and
    /// a query may already be typed by then.
    case modelListOpened
    /// The model list has gone (folded back into the composer, or its sheet
    /// dismissed): its search is cleared.
    case modelListClosed
    case modelsResponse(Result<OpenCodeModelCatalog, OpenCodeClientError>)
    /// The server's model or agent catalog changed in this screen's folder
    /// (`model.updated`, `provider.updated`, `agent.updated`).
    case catalogChanged(OpenCodeCatalogKind)
    case modelPicked(OpenCodeModel)
    /// Picks a model and reasoning level together in the Fused + Stack picker,
    /// recording the model in `recentModelIDs` and its level in `modelVariants`.
    /// `ticked`: a level drag or scrub already played a selection per stop.
    case modelPickedWithLevel(OpenCodeModel, String?, ticked: Bool = false)
    /// A level chosen from a row's menu in the New Model Picker's sheet:
    /// picks the model at that level, and the sheet stays open.
    case modelLevelPicked(OpenCodeModel, String?)
    /// Scrubs or adjusts a model's remembered reasoning level in place.
    case modelRowLevelChanged(OpenCodeModel, String?)
    /// A reasoning variant for the current model; nil is its default.
    case variantPicked(String?)
    case toggleFavoriteModel(OpenCodeModel)
    /// Show All or Show Fewer at the foot of the picker (Hide Unused Models).
    case showAllModelsToggled
    /// A send the server admitted applied this model first.
    case modelApplied(sessionID: String, OpenCodeModelRef)
    /// Agent Selection (`SessionFeature+Agents.swift`).
    case agentApplied(sessionID: String, String)
    case agentsRequested
    case agentsResponse(Result<[OpenCodeAutocompleteAgent], OpenCodeClientError>)
    case agentPicked(String)
    case projectButtonTapped
    /// The Project sheet finished sliding away.
    case projectPickerDismissed
    case projectPicked(OpenCodeProject)
    /// A recent project above a draft's composer was tapped.
    case draftProjectTapped(OpenCodeProject)
    case starterPromptTapped(String)
    /// Swaps the family member on screen in place (Catch Up, a member that
    /// went away). Opening a subagent from its card pushes it instead.
    case familyPicked(String)
    /// A subagent's card or row was tapped: Home pushes it over this screen.
    case subagentTapped(String)
    case familyRefreshRequested
    case familyResponse(Result<OpenCodeSessionFamily, OpenCodeClientError>)
    case sessionSnapshotUpdated(OpenCodeSession)
    case familyRunStateChanged(sessionID: String, isRunning: Bool)
    /// Home's list read says which sessions are running now.
    case activeSessionsRead(Set<String>)
    case familySessionRenamed(sessionID: String, title: String)
    case familySessionDeleted(String)
    case shellsResponse(sessionID: String, Result<[OpenCodeShell], OpenCodeClientError>)
    case shellStarted(OpenCodeShell)
    case shellEnded(String)
    case jobsResponse(sessionID: String, Result<[OpenCodeJob], OpenCodeClientError>)
    case jobUpdated(OpenCodeJob)
    /// Cancels a backgrounded script's job.
    case stopScriptTapped(String)
    /// Interrupts a running subagent and cancels every running job in its tree.
    case stopSubagentTapped(String)
    /// A script's or subagent's Stop landed; `failure` says what couldn't stop.
    case stopFinished(id: String, failure: String?)
    case shellOutputTapped(String)
    case shellOutput(PresentationAction<ShellOutputFeature.Action>)
    case backgroundHintElapsed(String)
    case moveToBackgroundTapped
    case moveToBackgroundFinished(sessionID: String, key: String, OpenCodeClientError?, isAutomatic: Bool = false)
    /// A send's delivery ended: its claim, if it never moved the work, lapses.
    case autoBackgroundClaimLapsed(messageID: String, requestEpoch: Int)
    case composerAttachments(ComposerAttachmentsFeature.Action)
    /// An upward swipe on the unfocused composer asks for the keyboard.
    case composerSwipedUp
    /// Send a failed message again, with its ID and delivery.
    case failedSendRetryTapped(String)
    /// Put a failed message's text and attachments back in the composer.
    case failedSendEditTapped(String)
    case failedSendDeleteTapped(String)
    /// Folder gone: move to `missingFolderMoveTarget`, then send again.
    case failedSendMoveTapped(String)
    case missingFolderMoved(sessionID: String, messageID: String, directory: String), missingFolderMoveFailed(sessionID: String, messageID: String, OpenCodeClientError)
    /// A family session now lives in `directory` (this phone's move or `session.moved`).
    case sessionMoved(sessionID: String, directory: String)
    /// A run error's action (`RunErrorRow`): Try Again, Edit, Compact, or Switch Model.
    case runErrorActionTapped(OpenCodeRunError.Action)
    /// Edit's undo landed (or failed): the message's words go back to the composer.
    case lastMessageUndone(sessionID: String, messageID: String, text: String, OpenCodeClientError?)
    /// Revert the session to just before one of the reader's messages and put
    /// its text and attachments back in the composer.
    case revertToHereTapped(String)
    /// A staged revert from a message's context menu landed (or failed).
    case messageReverted(sessionID: String, messageID: String, restored: PendingPrompt, OpenCodeClientError?)
    /// Redo brings back what an undo hid.
    case redoTapped
    case redone(sessionID: String, OpenCodeClientError?)
    /// The server staged an undo, redid it, or made it final (any client's).
    case revertChanged(sessionID: String, messageID: String?, committed: Bool)
    case pendingRequestsResponse(sessionID: String, Result<OpenCodePendingRequests, OpenCodeClientError>)
    case requestsConnectionChanged(Bool)
    case pendingInputsResponse(sessionID: String, [OpenCodePendingInput])
    case pendingInputsRequested(sessionID: String)
    /// A live `session.inbox.delivered` for this session, with the message
    /// it moved into history when the event names it.
    case inputQueueChanged(deliveredID: String?)
    case pendingInputSendNowTapped(String)
    /// A steering message waits for the response to finish instead.
    case pendingInputMoveToQueueTapped(String)
    case pendingInputCancelTapped(String)
    /// `restoring` puts back the delivery an optimistic switch replaced; nil
    /// for a cancellation.
    case pendingInputUpdateFailed(sessionID: String, inputID: String, restoring: OpenCodeDelivery?, OpenCodeClientError)
    /// A live `session.inbox.enqueued` (or delivery change), with the
    /// admitted message when the event carries one.
    case inputEnqueued(OpenCodePendingInput?)
    case inputCancelled(String)
    /// A live permission/question/form event; the request list is stale.
    case requestsChanged
    case requestDock(RequestDockFeature.Action)
    case sessionInfoTapped
    case reportProblemTapped
    case sendFeedbackTapped
    /// A header-menu item: the Session sheet's action without opening it.
    case sessionMenu(SessionSheetFeature.Action)
    case sessionSheet(SessionSheetFeature.Action)
    case folderBrowser(PresentationAction<FolderBrowserFeature.Action>)
    /// Opens Session Media, from the Session sheet or the header's `…` menu.
    case sessionMediaTapped
    case sessionMedia(PresentationAction<SessionMediaFeature.Action>)
    case autocomplete(ComposerAutocompleteAction)
    case delegate(Delegate)

    /// List-level changes Home owns.
    @CasePathable
    enum Delegate: Equatable {
      case openSession(OpenCodeSession, toolID: String? = nil)
      /// Push a subagent of this session's family over this screen.
      case openSubagent(OpenCodeSession)
      /// Titles for linked session IDs the family doesn't hold.
      case resolveSessionLinks([String])
      /// A linked session ID was tapped: open it on this server.
      case openSessionLink(String)
      /// A pushed subagent's call button: the root starts the call here.
      case callRequested
      case togglePin(String)
      /// From the voice agent: pin or unpin, not toggle.
      case setPinned(OpenCodeSession, Bool)
      /// From the voice agent: a new session's draft, in a project when given.
      case openDraft(String?)
      case toggleRead(String)
      case toggleMute(String)
      case toggleOpenAtLaunch(String)
      /// Archive on the server; Home's lists let it go.
      case archiveSession(String)
      case deleteSession(String)
      /// A recording's words for another session's composer, unsent.
      case keepDraft(SharedDraftTarget, SharedComposerDraft)
      case reportProblem
      /// Send Feedback, from the header's menu: Home opens the form.
      case sendFeedback
    }

    static var micTapped: Self { .dictation(.micTapped) }
    static var micPressBegan: Self { .dictation(.micPressBegan) }
    static func micPressArmed(_ arm: State.DictationHold.Arm?) -> Self { .dictation(.micPressArmed(arm)) }
    static var micPressReleased: Self { .dictation(.micPressReleased) }
    static var micPressLocked: Self { .dictation(.micPressLocked) }
    static var micPressInterrupted: Self { .dictation(.micPressInterrupted) }
    static var micPressCancelled: Self { .dictation(.micPressCancelled) }
    static var dictationInsertTapped: Self { .dictation(.insertTapped) }
    static var dictationSendTapped: Self { .dictation(.sendTapped) }
    static var dictationQueueTapped: Self { .dictation(.queueTapped) }
    static var dictationStopRequested: Self { .dictation(.stopRequested) }
    static var dictationReady: Self { .dictation(.ready) }
    static func dictationUpdated(_ transcript: String, recording: Int = 0) -> Self {
      .dictation(.updated(transcript, recording: recording))
    }
    static func dictationStopped(errorMessage: String?, recording: Int = 0) -> Self {
      .dictation(.stopped(errorMessage: errorMessage, recording: recording))
    }

    static func permissionReplyTapped(_ id: String, _ reply: OpenCodePermissionReply, message: String? = nil) -> Self {
      .requestDock(.permissionReplyTapped(id, reply, message: message))
    }
    static func requestResponseFinished(
      sessionID: String,
      requestID: String,
      _ error: OpenCodeClientError?,
      dismissal: Bool = false
    ) -> Self {
      .requestDock(.responseFinished(sessionID: sessionID, requestID: requestID, error, dismissal: dismissal))
    }
    static func reviewRequestSelected(_ id: String) -> Self { .requestDock(.reviewRequestSelected(id)) }
    static func requestSheetTapped(_ id: String) -> Self { .requestDock(.sheetTapped(id)) }
    static var refreshRequestsTapped: Self { .requestDock(.refreshTapped) }
    static var requestsAutoRetry: Self { .requestDock(.autoRetry) }
    static func questionPageChanged(requestID: String, index: Int) -> Self {
      .requestDock(.questionPageChanged(requestID: requestID, index: index))
    }
    static func requestCollapseChanged(requestID: String, collapsed: Bool) -> Self {
      .requestDock(.collapseChanged(requestID: requestID, collapsed: collapsed))
    }
    static func formValueChanged(formID: String, key: String, value: OpenCodeFormValue?) -> Self {
      .requestDock(.formValueChanged(formID: formID, key: key, value: value))
    }
    static func formSubmitTapped(_ id: String) -> Self { .requestDock(.formSubmitTapped(id)) }
    static func formCancelTapped(_ id: String, message: String? = nil) -> Self {
      .requestDock(.formCancelTapped(id, message: message))
    }
    static var requestDismissTapped: Self { .requestDock(.dismissTapped) }
    static var requestCustomMarkTapped: Self { .requestDock(.customMarkTapped) }
    static func requestBarSent(requestID: String) -> Self { .requestDock(.barSent(requestID: requestID)) }

    static func attachmentAdded(_ attachment: OpenCodeOutgoingAttachment) -> Self {
      .composerAttachments(.attachmentAdded(attachment))
    }
    static func attachmentRemoved(_ index: Int) -> Self { .composerAttachments(.attachmentRemoved(index)) }
    static func filesStaged(_ files: [ComposerStagedFile]) -> Self { .composerAttachments(.filesStaged(files)) }
    static func fileUploadProgress(id: UUID, sent: Int64) -> Self {
      .composerAttachments(.fileUploadProgress(id: id, sent: sent))
    }
    static func fileUploadFinished(id: UUID, _ result: Result<String, OpenCodeClientError>) -> Self {
      .composerAttachments(.fileUploadFinished(id: id, result))
    }
    static func fileRetryTapped(_ id: UUID) -> Self { .composerAttachments(.fileRetryTapped(id)) }
    static func fileRemoved(_ id: UUID) -> Self { .composerAttachments(.fileRemoved(id)) }
    static var locationTapped: Self { .composerAttachments(.locationTapped) }
    static func locationResponse(_ result: Result<SharedLocation, LocationClientError>) -> Self {
      .composerAttachments(.locationResponse(result))
    }
    static var locationRemoved: Self { .composerAttachments(.locationRemoved) }
    static var locationErrorDismissed: Self { .composerAttachments(.locationErrorDismissed) }
    static var locationSettingsTapped: Self { .composerAttachments(.locationSettingsTapped) }
    static var queuedUploadsStarted: Self { .composerAttachments(.queuedUploadsStarted) }
  }

  /// What Try Again sends after a run error: V2 has no retry of its own.
  static let tryAgainPrompt = "Continue"

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.continuousClock) var clock
  let watchdogClock: AnyClock<Duration>?
  @Dependency(\.uuid) var uuid
  @Dependency(\.serverID) var serverID
  @Dependency(\.composerPersistence) var composerPersistence
  @Dependency(\.undeliveredPrompts) var undeliveredPrompts
  @Dependency(\.promptOutbox) var promptOutbox
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.haptics) var haptics
  @Dependency(\.soundEffects) var soundEffects
  @Dependency(\.sceneWindow) var sceneWindow
  @Dependency(\.markdownStream) var markdownStream
  @Dependency(\.dictation) var dictation
  @Dependency(\.date) var date
  @Dependency(\.pageReader) var pageReader
  @Dependency(\.networkPath) var networkPath
  @Dependency(\.backgroundTask) var backgroundTask
  @Dependency(\.openURL) var openURL
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.universalLinks) var universalLinks
  @Dependency(\.experimentalFeatures) var experimentalFeatures
  @Dependency(\.mediaReferenceClient) var mediaReferences
  @Dependency(\.sessionTimers) var sessionTimers


  let bodyCache: BodyCache

  init(bodyCache: BodyCache = BodyCache()) {
    self.bodyCache = bodyCache
    @Dependency(\.sessionTimers) var timers
    if timers.watchdog {
      @Dependency(\.continuousClock) var clock
      self.watchdogClock = AnyClock(clock)
    } else {
      self.watchdogClock = nil
    }
  }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      if let reduce = bodyCache.reduce {
        return reduce(&state, action)
      }
      let built = builtBody
      let reduce: (inout State, Action) -> Effect<Action> = { state, action in
        built._reduce(into: &state, action: action)
      }
      bodyCache.reduce = reduce
      return reduce(&state, action)
    }
  }

}


