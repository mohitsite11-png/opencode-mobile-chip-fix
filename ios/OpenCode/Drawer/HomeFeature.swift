import ComposableArchitecture
import Foundation

@Reducer
struct HomeFeature {
  @ObservableState
  struct State: Equatable, Identifiable {
    var connection: HomeConnectionFeature.State
    var voicePreferences = VoiceRoutePreferences()
    var server: OpenCodeServer {
      get { connection.server }
      set { connection.server = newValue }
    }
    /// Settings effects use the live server without maintaining a second copy.
    var settings: HomeSettingsFeature.State {
      get { HomeSettingsFeature.State(server: server, isSidebarShown: $isSidebarShown) }
      set { server = newValue.server }
    }
    var notificationState = HomeNotificationsFeature.Status()
    var notifications: HomeNotificationsFeature.State {
      get { HomeNotificationsFeature.State(server: server, status: notificationState) }
      set { notificationState = newValue.status }
    }
    /// One server's Home: replacing it with another server's (a switch from
    /// the drawer) ends this one's effects, as clearing it does.
    var id: String { server.persistenceID }
    /// The server being connected to from the drawer, while this Home stays
    /// up until that server's Home replaces it.
    var switchingTo: OpenCodeServer?
    /// Server Flow: a switch that went back on its own, and why.
    var serverSwitchNote: ServerSwitchNote?
    /// Server Flow: servers last given up on, by persistence ID.
    var serverReachability: [String: ServerReachability] = [:]
    var projects: [OpenCodeProject]
    /// The folder the server was started in, once it has said
    /// (`OpenCodeHomeSnapshot.defaultDirectory`).
    var defaultDirectory: String?
    var sessions: [OpenCodeSession] {
      didSet { syncObservedBusyTopIDs() }
    }
    @ObservationStateIgnored var activeSessionIDs: Set<String> {
      didSet {
        syncObservedBusyTopIDs()
        syncObservedCatchUpPreview(bumpRevision: true)
      }
    }
    /// Known `childID → parentID` links. A parent never changes, so links
    /// are merged in from snapshots, `session.created` and the families this
    /// Home has read, never replaced.
    @ObservationStateIgnored var activeSessionParents: [String: String] = [:] {
      didSet { syncObservedBusyTopIDs() }
    }
    /// Top-most busy ancestors and busy listed sessions derived from
    /// `activeSessionIDs` and `knownParents`. Observed by `busySessionIDs` so
    /// unlisted subagent creation or start/stop under an already-busy root
    /// session never invalidates `HomeView` or the drawer `List`, while every
    /// listed row and root ancestor updates.
    private var observedBusyTopIDs: Set<String> = []

    mutating func syncObservedBusyTopIDs() {
      let next: Set<String>
      if activeSessionIDs.isEmpty {
        next = []
      } else {
        let parents = knownParents
        let listedIDs = Set(sessions.map(\.id))
        next = SessionActivity.ancestors(of: activeSessionIDs, parents: parents)
          .filter { parents[$0] == nil || listedIDs.contains($0) }
      }
      if observedBusyTopIDs != next {
        observedBusyTopIDs = next
      }
    }

    /// Merges the open session family's links into `activeSessionParents`, so
    /// a busy root stays lit after a switch away (`recordActiveAncestry`).
    mutating func syncBusyAncestryFromFamily(deletedSessionID: String? = nil) {
      let removed = deletedSessionID.map { activeSessionParents.removeValue(forKey: $0) != nil } ?? false
      let recorded = recordActiveAncestry(of: activeSessionIDs)
      if removed || recorded || (deletedSessionID != nil && !activeSessionIDs.isEmpty) {
        syncObservedBusyTopIDs()
      }
    }

    struct CatchUpPreviewSlice: Equatable {
      var sessionID: String
      var items: [OpenCodeTranscriptItem]?
      var isRunning: Bool
      var snapshot: SessionFeature.SwitchSnapshot?
      var activeFamilyIDs: Set<String>
    }

    @ObservationStateIgnored private var observedCatchUpPreview: CatchUpPreviewSlice?
    /// Observed revision that bumps only when cached transcript, active run
    /// state, or snapshot state changes for the Catch Up preview session
    /// (`catchUp?.queue.dropFirst().first`).
    var previewRevision = 0

    var catchUpPreviewID: String? {
      catchUp?.queue.dropFirst().first
    }

    mutating func syncObservedCatchUpPreview(bumpRevision: Bool) {
      guard let previewID = catchUpPreviewID else {
        observedCatchUpPreview = nil
        return
      }
      let snapshot = sessionSnapshots[previewID]
      let familyIDs = snapshot.map { Set($0.family.map(\.id)) } ?? [previewID]
      let next = CatchUpPreviewSlice(
        sessionID: previewID,
        items: transcriptCache[previewID],
        isRunning: activeSessionIDs.contains(previewID),
        snapshot: snapshot,
        activeFamilyIDs: activeSessionIDs.isEmpty ? [] : activeSessionIDs.intersection(familyIDs)
      )
      guard observedCatchUpPreview != next else { return }
      let changedSamePreview = observedCatchUpPreview?.sessionID == previewID
      observedCatchUpPreview = next
      if bumpRevision, changedSamePreview {
        previewRevision &+= 1
      }
    }

    /// Like the TUI and the desktop app, a root is busy while it or anything
    /// in its family runs: each subagent runs its own session. Shells don't count.
    var busySessionIDs: Set<String> {
      _ = observedBusyTopIDs
      guard !activeSessionIDs.isEmpty else { return [] }
      return parentSources.busy(activeSessionIDs)
    }

    /// Every parent link Home knows, including the open and remembered
    /// sessions' families, which outlive a switch to another session.
    var knownParents: [String: String] { parentSources.knownParents }

    /// What `knownParents` merges, without merging it: while nothing changed
    /// it compares in O(1) (each collection by its buffer), so per-action
    /// change detection never rebuilds the links.
    var parentSources: ParentSources {
      ParentSources(
        activeSessionParents: activeSessionParents,
        sessionSnapshots: sessionSnapshots,
        family: _sessionDetail.wrappedValue?.familySessions ?? []
      )
    }

    struct ParentSources: Equatable {
      var activeSessionParents: [String: String]
      var sessionSnapshots: [String: SessionFeature.SwitchSnapshot]
      var family: [OpenCodeSession]

      static let empty = Self(activeSessionParents: [:], sessionSnapshots: [:], family: [])

      var knownParents: [String: String] {
        var parents = activeSessionParents
        for snapshot in sessionSnapshots.values {
          for session in snapshot.family {
            if let parent = session.parentID, parents[session.id] != parent { parents[session.id] = parent }
          }
        }
        for session in family {
          if let parent = session.parentID, parents[session.id] != parent { parents[session.id] = parent }
        }
        return parents
      }

      /// The running sessions and every ancestor they keep busy.
      func busy(_ activeSessionIDs: Set<String>) -> Set<String> {
        guard !activeSessionIDs.isEmpty else { return [] }
        return SessionActivity.ancestors(of: activeSessionIDs, parents: knownParents)
      }
    }

    /// Whether a running session's ancestry reaches a listed root (or it is
    /// one). `parents` is `knownParents`, read once for a loop of checks.
    func isAttributed(_ sessionID: String, parents: [String: String]? = nil) -> Bool {
      let parents = parents ?? knownParents
      var id = sessionID
      var seen: Set<String> = [id]
      while let parent = parents[id], seen.insert(parent).inserted { id = parent }
      return sessions.contains { $0.id == id }
    }

    /// Running sessions whose known parent chain does not yet reach a listed root.
    var unattributedActiveSessionIDs: Set<String> {
      guard !activeSessionIDs.isEmpty else { return [] }
      let parents = knownParents
      return activeSessionIDs.filter { !isAttributed($0, parents: parents) }
    }
    typealias ConnectionStatus = HomeConnectionFeature.State.ConnectionStatus
    /// Writes through to `connection` only on a change: any write into it
    /// notifies everything reading the connection, the same value included.
    private mutating func setConnection<Value: Equatable>(
      _ keyPath: WritableKeyPath<HomeConnectionFeature.State, Value>, _ value: Value
    ) {
      if connection[keyPath: keyPath] != value { connection[keyPath: keyPath] = value }
    }
    static let credentialsRejectedStatus = 401
    var credentialsRejected: Bool {
      get { connection.credentialsRejected }
      set { setConnection(\.credentialsRejected, newValue) }
    }
    var isConnected: Bool { connection.isConnected }
    var connectionStatus: ConnectionStatus {
      get { connection.connectionStatus }
      set { setConnection(\.connectionStatus, newValue) }
    }
    var connectionErrorMessage: String? {
      get { connection.connectionErrorMessage }
      set { setConnection(\.connectionErrorMessage, newValue) }
    }
    var hasConnected: Bool {
      get { connection.hasConnected }
      set { setConnection(\.hasConnected, newValue) }
    }
    var isStreaming: Bool {
      get { connection.isStreaming }
      set { setConnection(\.isStreaming, newValue) }
    }
    var isEventStreamLive: Bool {
      get { connection.isEventStreamLive }
      set { setConnection(\.isEventStreamLive, newValue) }
    }
    var snapshotFailures: Int {
      get { connection.snapshotFailures }
      set { setConnection(\.snapshotFailures, newValue) }
    }
    var lastKnownActivityDeadline: Date? {
      get { connection.lastKnownActivityDeadline }
      set { setConnection(\.lastKnownActivityDeadline, newValue) }
    }
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots: [String: CachedHomeSnapshot]
    var cachedHomeSnapshot: CachedHomeSnapshot? { cachedHomeSnapshots[server.persistenceID] }
    var search = ""
    /// Older pages and the server's search results (`HomeFeature+SessionPages`).
    var sessionPages = SessionPages()
    @ObservationStateIgnored var transcriptCache: [String: [OpenCodeTranscriptItem]] = [:] {
      didSet { syncObservedCatchUpPreview(bumpRevision: true) }
    }
    /// Cached transcripts being read again (`refreshCachedTranscript`), and
    /// when each was last read, so a session already fresh isn't read again.
    @ObservationStateIgnored var refreshingTranscripts: Set<String> = []
    /// Those of `refreshingTranscripts` sent at once rather than after a
    /// delay: already on the wire, so a read wanted now joins them.
    @ObservationStateIgnored var fetchingTranscripts: Set<String> = []
    static let dirtyCachedTranscriptLimit = 16
    /// Cached sessions whose background refresh was cancelled or skipped while
    /// a foreground transcript read had the connection, oldest first and
    /// bounded to `dirtyCachedTranscriptLimit`. Drained once when foreground
    /// loading settles.
    @ObservationStateIgnored var dirtyCachedTranscriptIDs: [String] = []
    @ObservationStateIgnored var transcriptReadAt: [String: Date] = [:]
    /// The copy a session would have opened with before a background read
    /// replaced it, for sessions not opened yet this run: opening compares
    /// with it whether the read or the tap came first.
    @ObservationStateIgnored var unopenedSeen: [String: Set<String>] = [:]
    /// An uncached session's transcript being read for the tap that opened
    /// it (`CancelID.selectedTranscript`), with the detail it belongs to: the
    /// one on screen at the tap, then the one the tap opened. Any other
    /// navigation cancels it, so its reads and retries stop and a late
    /// answer never lands on where the reader went instead.
    var selectedTranscriptFetch: SelectedTranscriptFetch?
    /// Last-known chrome for the last few visited sessions, scoped to this
    /// server. No effects, presented sheets, or speculative location reads.
    @ObservationStateIgnored var sessionSnapshots: [String: SessionFeature.SwitchSnapshot] = [:] {
      didSet {
        syncObservedBusyTopIDs()
        syncObservedCatchUpPreview(bumpRevision: true)
      }
    }
    /// Model picks waiting for the next send into a session not on screen
    /// yet (a session the voice delegator created whose model was refused,
    /// heard before its screen opened): its screen starts with the pick.
    @ObservationStateIgnored var waitingPicks: [String: OpenCodeModelRef] = [:]
    @ObservationStateIgnored var sessionSnapshotOrder: [String] = []
    @Shared(.cachedTranscriptSnapshots) var cachedTranscriptSnapshots: CachedTranscriptSnapshots
    var attentionSessionIDs: Set<String> = []
    /// Runs that started (true) or ended (false) since the last snapshot
    /// landed, re-applied over the next one, whose `/api/session/active` may
    /// have been read before they happened. Like the desktop client's
    /// hydration, events supersede the snapshot. Kept across re-requests, so
    /// a burst that cancels one request can't drop them; a new stream clears
    /// them, since it may have missed events.
    @ObservationStateIgnored var runChangesDuringRefresh: [String: Bool] = [:]
    @Shared(.pinnedSessionKeys) var pinnedSessionKeys: [String]
    @Shared(.lastViewedSessionIDs) var lastViewedSessionIDs: [String: String]
    @Shared(.openAtLaunchChoices) var openAtLaunchChoices: [String: OpenAtLaunch]
    @Shared(.openAtLaunchSessionIDs) var openAtLaunchSessionIDs: [String: String]
    @Shared(.appLeftAt) var appLeftAt: Date?
    /// `detailGeneration` when the app left: anything opened since (a
    /// notification, a link) wins over the new session a long absence opens.
    @ObservationStateIgnored var detailGenerationWhenLeft: Int?
    @Shared(.sessionReadDates) var sessionReadDates: [String: Date]
    @Shared(.sessionSeenWatermarks) var sessionSeenWatermarks: SessionSeenWatermarks
    @Shared(.manuallyUnreadSessionKeys) var manuallyUnreadSessionKeys: Set<String>
    @Shared(.mutedSessionKeys) var mutedSessionKeys: Set<String>
    @Shared(.hiddenSessionKeys) var hiddenSessionKeys: Set<String>
    struct PendingOpenReadState: Equatable, Sendable {
      var viewedMilliseconds: Int64?
      var wasUnread: Bool
    }
    @ObservationStateIgnored var pendingOpenReadState: [String: PendingOpenReadState] = [:]
    /// Beside an iPad's sidebar, whether it shows. A further window
    /// (Multiple Windows) keeps its own in memory.
    @Shared(.sidebarShown) var isSidebarShown
    /// Device-local read receipts that have not appeared in an authoritative
    /// session snapshot yet. A stale list response must not resurrect unread.
    @ObservationStateIgnored var locallyViewedMilliseconds: [String: Int64] = [:]
    /// Inbox Sidebar (experimental): sessions archived from it.
    var inboxSidebarStatus = InboxSidebarFeature.Status()
    var catchUpState = CatchUpFeature.State() {
      didSet { syncObservedCatchUpPreview(bumpRevision: false) }
    }
    /// Mark All as Read receipts in flight, with what each session looked
    /// like before, so a failed receipt can put its unread state back.
    var markAllReceipts: [String: ReadBackup] {
      get { catchUpState.markAllReceipts }
      set { catchUpState.markAllReceipts = newValue }
    }
    /// Sends the server's session list has not reflected yet.
    @ObservationStateIgnored var localActivity: [String: LocalActivity] = [:]
    struct LocalActivity: Equatable {
      /// The server's `updatedAt` before the send. Any newer server time
      /// means it has seen the send, whatever the phone's clock says.
      var serverUpdatedAt: Date
      var sentAt: Date
    }
    @Shared(.initializedInboxServerIDs) var initializedInboxServerIDs: Set<String>
    typealias NotifyPluginCheck = HomeNotificationsFeature.NotifyPluginCheck
    var notificationPermission: NotificationPermission? {
      get { notificationState.notificationPermission }
      set { notificationState.notificationPermission = newValue }
    }
    var isRequestingNotifications: Bool {
      get { notificationState.isRequestingNotifications }
      set { notificationState.isRequestingNotifications = newValue }
    }
    var notificationSetupError: String? {
      get { notificationState.notificationSetupError }
      set { notificationState.notificationSetupError = newValue }
    }
    var notifyPlugin: NotifyPluginCheck? {
      get { notificationState.notifyPlugin }
      set { notificationState.notifyPlugin = newValue }
    }
    var pendingDeletion: OpenCodeSession?
    var deletionError: String?
    var recentlyDeletedIDs: Set<String> = []
    /// Settings, pushed full screen over the drawer and the session; Back
    /// returns to whichever was showing.
    var isSettingsShown = false
    /// The Voice page Settings opens at, from a failed call's card.
    var settingsVoicePage: VoiceSettingsPage?
    @Presents var sessionDetail: SessionFeature.State?
    /// Settings → Experimental → Onboarding Playground, full screen over Settings.
    @Presents var onboardingPlayground: OnboardingPlaygroundFeature.State?
    /// Settings → Experimental → Show Welcome: the first-run welcome over
    /// the paired app, closed back to it with nothing unpaired.
    @Presents var welcome: WelcomeFeature.State?
    /// A subagent waiting for its parent to open under it (`sessionTapped`).
    var pendingSubagentPush: OpenCodeSession?
    /// Subagents pushed over `sessionDetail`, bottom first. Each is a screen
    /// of its own, so the one beneath keeps its place, draft and live run
    /// while covered, and going back is instant. The root still owns the
    /// call, the drawer's dot and In-App Notices; a drawer switch empties it.
    var subagentStack: IdentifiedArrayOf<SessionFeature.State> = []
    /// Sessions looked up for links in transcripts (`SessionLink`), by ID,
    /// and IDs this server has no session for.
    var linkedSessions: [String: OpenCodeSession] = [:]
    var missingLinkedSessionIDs: Set<String> = []
    /// Linked IDs being fetched (at most `linkedSessionFetchLimit`), and those
    /// waiting their turn, oldest first.
    var linkedSessionFetches: Set<String> = []
    var linkedSessionQueue: [String] = []
    /// A tapped link being looked up, and the screen it was tapped on: it
    /// opens only while that screen is still on top.
    var pendingLinkedSessionOpen: PendingLinkedSessionOpen?
    /// Slack-style catch-up: unread and waiting sessions as a card stack.
    var catchUp: CatchUp? {
      get { catchUpState.stack }
      set { catchUpState.stack = newValue }
    }
    var whatsNew = WhatsNewFeature.State()
    /// Bumped when an action takes the screen to the session from over the
    /// open drawer (What’s New’s Try It); the drawer closes as it changes.
    var drawerCloseRequests = 0
    /// A computer just paired: the drawer opens on its sessions for the
    /// person to choose one, the way the drawer button opens it. Holds the
    /// `detailGeneration` it was asked on; any move off that draft drops it.
    var drawerOpenRequest: Int?

    /// Whether the pairing's drawer open still applies: Home is still on the
    /// draft it was asked over, with nothing opened, pushed or shown on top.
    var opensDrawerForPairing: Bool {
      drawerOpenRequest == detailGeneration
        && sessionDetail?.isDraft != false
        && sessionDetail?.presentsOverSession != true
        && !presentsOverHome
    }

    /// Home has moved toward another screen, or shows something over the
    /// session: Catch Up, Settings, What’s New, a push, a pending open, or a
    /// confirmation.
    var presentsOverHome: Bool {
      catchUp != nil
        || isSettingsShown
        || whatsNew.isPresented
        || onboardingPlayground != nil
        || welcome != nil
        || pendingDeletion != nil
        || inboxSidebarStatus.selection?.isConfirmingDelete == true
        || selectedTranscriptFetch != nil
        || pendingSubagentPush != nil
        || pendingLinkedSessionOpen != nil
        || !subagentStack.isEmpty
    }

    /// Settings pushed as Settings, never as What’s New (a call needing Voice
    /// set up, Check API Key, the cog): the push shows its Settings root even
    /// if What’s New was the page up (`SettingsPresentation` swaps to it).
    mutating func showSettings(at voicePage: VoiceSettingsPage? = nil) {
      whatsNew.isPresented = false
      settingsVoicePage = voicePage
      isSettingsShown = true
    }

    /// The push closed with What’s New open or read in it.
    var closesWhatsNew: Bool {
      !isSettingsShown && (whatsNew.isPresented || whatsNew.wasViewed)
    }
    /// Where arriving shares are taking the screen: until it's there, the
    /// composer on screen (about to be replaced) takes none of them.
    var shareNavigationTarget: SharedDraftTarget?
    /// What the voice call's Live Activity last showed.
    var voiceCallActivity: VoiceCallActivityAttributes.ContentState?
    /// What the recording's Live Activity last showed.
    var dictationActivity: DictationActivityAttributes.ContentState?
    /// The run a send from this phone started, as its Live Activity follows
    /// it (Session Live Activity, Experimental).
    var sessionActivity: SessionLiveActivity.Tracked?
#if !APP_STORE
    var traces = TraceUploadsFeature.State()
#endif
    /// Send Feedback's form, from Settings or a session's menu.
    var feedback = FeedbackFeature.State()
    /// False while a cold launch without a cached list waits for its first
    /// snapshot: nothing is published to the system from a list that hasn't
    /// loaded, and system actions wait for it.
    var snapshotLoaded = true
    /// Whether Voice is set up, as last observed, for the Start Call quick
    /// action. A plain copy: `@Shared` reads can't be compared over time.
    var systemVoiceAvailable = false
    /// In-App Notices (Experimental): the drawer button's label for another
    /// session's update, while it shows.
    var inAppNotice: InAppNotice?
    var inAppNoticeGeneration = 0
    /// Events already shown or passed over, newest last, so a repeat never
    /// shows again.
    @ObservationStateIgnored var noticedEvents: [String] = []
    /// Whether the drawer last arrived open.
    var isDrawerOpen = false

    /// Whether the drawer button can show its label: not beside an iPad's
    /// sidebar. Without it, In-App Notices acts as Off.
    var showsDrawerLabel = true
    /// How far this connection (or return to the app) has read Home: In-App
    /// Notices count only changes after both the list and the attention read
    /// that follows it have landed, so what was already waiting isn't news.
    var noticeReadiness = NoticeReadiness.unsettled
    enum NoticeReadiness: Equatable { case unsettled, listed, settled }

    /// A reconnect, a server's first connection, or a return to the app:
    /// the next list and attention read set the baseline quietly.
    mutating func unsettleNotices() {
      noticeReadiness = .unsettled
    }

    /// The screen whose recording the Live Activity shows: a pushed one
    /// keeps its own while it stays.
    var recordingDetail: SessionFeature.State? {
      subagentStack.last(where: \.hasLiveDictation) ?? sessionDetail
    }

    /// The screen on top: the last pushed subagent, else the session.
    var topDetail: SessionFeature.State? { subagentStack.last ?? sessionDetail }

    /// Whether an initial or foreground transcript request (`selectedTranscript`
    /// or the top screen's `.open`/`.resume`/`.reconnect` refresh) is in flight.
    var isInitialTranscriptInFlight: Bool {
      if let fetch = selectedTranscriptFetch, fetch.transition == detailGeneration {
        return true
      }
      if let refresh = topDetail?.refresh {
        return [.open, .resume, .reconnect].contains(refresh.reason)
          || refresh.followup.map([.open, .resume, .reconnect].contains) == true
      }
      return false
    }

    /// What the reader is looking at: the screen on top, the session it
    /// shows, and Catch Up's card.
    var visibleScreen: VisibleScreen {
      VisibleScreen(
        navigationID: topDetail?.navigationID,
        sessionID: topDetail?.session?.id,
        stackDepth: subagentStack.count,
        catchUpCard: catchUp.map { $0.queue.first }
      )
    }

    /// Moves shared items into the open composer when it is their target.
    /// Catch Up cards are left alone: their composers are not kept.
    mutating func absorbSharedDrafts() {
      guard !sharedDrafts.isEmpty, catchUp == nil else { return }
      for id in subagentStack.ids {
        guard let key = subagentStack[id: id]?.session.map({ SharedDraftTarget(sessionID: $0.id) }),
              let shared = sharedDrafts.removeValue(forKey: key) else { continue }
        subagentStack[id: id]?.absorb(shared)
        if let child = subagentStack[id: id] { syncAbsorbedDraft(for: child) }
      }
      guard let detail = sessionDetail else { return }
      let key = SharedDraftTarget(sessionID: detail.session?.id)
      if let target = shareNavigationTarget {
        guard key == target, detail.isDraft == (target == .newSession) else { return }
        shareNavigationTarget = nil
      }
      guard let shared = sharedDrafts.removeValue(forKey: key) else { return }
      if detail.isDraft, let projectID = shared.projectID,
         let project = detail.projects.first(where: { $0.id == projectID }) ?? projects.first(where: { $0.id == projectID }) {
        sessionDetail?.draftProject = project
      }
      sessionDetail?.absorb(shared)
      if let updated = sessionDetail { syncAbsorbedDraft(for: updated) }
    }

    /// Projects ordered by the newest session they contain.
    var projectsByRecency: [OpenCodeProject] {
      guard projects.count > 1 else { return projects }
      var lastUsed: [String: Date] = [:]
      lastUsed.reserveCapacity(projects.count)
      for session in sessions {
        let projectID = session.projectID
        if let existing = lastUsed[projectID], existing >= session.updatedAt { continue }
        lastUsed[projectID] = session.updatedAt
      }
      return projects.sorted {
        (lastUsed[$0.id] ?? .distantPast) > (lastUsed[$1.id] ?? .distantPast)
      }
    }

    init(server: OpenCodeServer, snapshot: OpenCodeHomeSnapshot, loaded: Bool = true) {
      self.connection = HomeConnectionFeature.State(server: server)
      snapshotLoaded = loaded
      projects = snapshot.projects
      defaultDirectory = snapshot.defaultDirectory
      sessions = snapshot.sessions
      activeSessionIDs = snapshot.activeSessionIDs
      activeSessionParents = snapshot.activeSessionParents ?? [:]
      sessionPages.older.next = snapshot.nextCursor
      syncObservedBusyTopIDs()
      restoreTranscriptCache()
      restoreInitialSession()
    }

    mutating func restoreInitialSession() {
      @Dependency(\.appAwayDate) var appAwayDate
      let awayLong = wasAwayLongEnoughForNewSession(now: appAwayDate.now)
      if awayLong, let chosen = openAtLaunchDetail(reason: "you came back after a while") {
        sessionDetail = chosen
      } else if awayLong, openAtLaunch == .newSession {
        // Open at Launch's New Session; Last Session restores below.
        sessionDetail = makeDraft(reason: "you came back after a while")
      } else if let rememberedID = lastViewedSessionIDs[server.persistenceID],
         let session = sessions.first(where: { $0.id == rememberedID }) {
        markReadLocally(session)
        sessionDetail = makeDetail(for: session, cachedItems: cachedTranscriptItems(for: session), reason: "the app restored it")
      } else {
        // An unloaded list can't say the session is gone.
        if snapshotLoaded, lastViewedSessionIDs[server.persistenceID] != nil {
          $lastViewedSessionIDs.withLock { $0[server.persistenceID] = nil }
        }
        sessionDetail = openAtLaunchDetail(reason: "the app opened it at launch")
          ?? makeDraft(reason: "the app restored a draft")
      }
    }

    /// Counts opened details so each presented `SessionFeature.State` has its
    /// own identity; the value is deterministic for tests.
    var detailGeneration = 0
    /// App refreshes this from the shared open-session operation before Home
    /// handles an action. A queued navigation cannot outlive its authorization.
    var voiceNavigationToolID: String?

    mutating func nextDetailID() -> Int {
      detailGeneration += 1
      return detailGeneration
    }

    /// Pushed subagents' identities, counted apart (and negative, so they
    /// never meet the root's): a push doesn't replace the root detail, so it
    /// mustn't end the root's transcript read (`SelectedTranscriptFetch`).
    var pushedDetailCount = 0

    mutating func nextPushedDetailID() -> Int {
      pushedDetailCount += 1
      return -pushedDetailCount
    }

    /// Why the next screen change happens, when the action that asks for it
    /// isn't the one that makes it (the voice agent's switch goes through
    /// `sessionTapped`). A live call's log records it with the move.
    var nextMoveReason: String?

    /// The server has `model` for `sessionID`: the list's copy says so.
    /// Its snapshot (a session visited before) and a pick waiting for its
    /// screen follow: a pick it matches no longer waits, and an explicit
    /// switch (`replacesPick`, the voice delegator's) replaces any.
    mutating func noteModel(_ model: OpenCodeModelRef, sessionID: String, replacesPick: Bool = false) {
      if let index = sessions.firstIndex(where: { $0.id == sessionID }) { sessions[index].model = model }
      if replacesPick || waitingPicks[sessionID] == model { waitingPicks[sessionID] = nil }
      for id in subagentStack.ids {
        if replacesPick, subagentStack[id: id]?.session?.id == sessionID {
          subagentStack[id: id]?.currentModel = model
          subagentStack[id: id]?.pendingModel = nil
        }
        subagentStack[id: id]?.modelApplied(model, sessionID: sessionID)
      }
      guard var snapshot = sessionSnapshots[sessionID] else { return }
      snapshot.session.model = model
      if let index = snapshot.family.firstIndex(where: { $0.id == sessionID }) { snapshot.family[index].model = model }
      if replacesPick || snapshot.pendingModel == model { snapshot.pendingModel = nil }
      if snapshot.pendingModel == nil { snapshot.currentModel = model }
      sessionSnapshots[sessionID] = snapshot
    }

    /// `now` stamps the running state only while it is live; otherwise the
    /// last live stamp is kept.
  }

  /// The row a pending deletion hid. Phone-local data (pins, read state,
  /// cached transcripts) is untouched until the server confirms, so a failure
  /// only needs to put the row back.
  struct SelectedTranscriptFetch: Equatable, Sendable {
    var sessionID: String
    /// The detail move it belongs to (`detailGeneration`): the one on
    /// screen at the tap, then the one the tap opened. Counted rather than
    /// read from `navigationID`, which a live call keeps across moves.
    var transition: Int
  }

  struct DeletionBackup: Equatable, Sendable {
    var session: OpenCodeSession
    var sessionIndex: Int
    var wasActive: Bool
    var neededAttention: Bool
    var runChangeDuringRefresh: Bool?
    /// The draft that replaced the open session, if it was open.
    var replacementDraftID: Int?
    var openItems: [OpenCodeTranscriptItem]
  }

  struct VisibleScreen: Equatable {
    var navigationID: Int?
    var sessionID: String?
    var stackDepth: Int
    /// Catch Up's open card (`.some(nil)` once it has run out), or nil outside it.
    var catchUpCard: String??
  }

  typealias CatchUp = CatchUpFeature.Stack
  typealias CatchUpDisposition = CatchUpFeature.Disposition
  typealias ReadBackup = CatchUpFeature.ReadBackup

  typealias SettingsAction = HomeSettingsFeature.Action

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case catchUp(CatchUpFeature.Action)
    case whatsNew(WhatsNewFeature.Action)
    case settings(SettingsAction)
    case task
    case transcriptCacheFlushRequested
    case connectionLost
    case eventStreamFailed(OpenCodeClientError)
    case serverConnected(OpenCodeServer)
    case snapshotFailed
    /// A failed snapshot's backoff elapsed while the stream stayed live.
    case snapshotRetryRequested
    /// Last-known running state is too old to show while reconnecting.
    case lastKnownActivityExpired
    case retryConnectionTapped
    /// Grace timers and scene activation: see `HomeConnectionFeature.Action`.
    case sceneBecameActive, reconnectingGraceElapsed, offlineGraceElapsed(pathDown: Bool)
    /// Server Flow: the note's Try Again or Pair Again.
    case serverSwitchNoteActionTapped
    /// The network path came back or moved to another interface.
    case networkRerouted
    case serverEvent(OpenCodeServerEvent)
    // Handled by AppFeature, from the drawer's server list and Settings:
    /// Connects to another saved server.
    case serverSwitchTapped(OpenCodeServer)
    /// Renames a saved server in place, without reconnecting.
    case serverRenamed(OpenCodeServer, String)
    /// Opens a saved server's address, credentials and headers for editing.
    case editServerRequested(OpenCodeServer)
    /// Forgets a saved server other than the one in use.
    case serverRemovalConfirmed(OpenCodeServer)
    /// Opens the scanner for another server's pairing code.
    case pairServerRequested
    /// Opens the form for a server entered by address.
    case addServerRequested
    /// Opens this app's iOS Settings page (e.g. for Local Network permission).
    case openIOSSettingsRequested
    case notificationSettingsRequested
    case notificationPermissionLoaded(NotificationPermission)
    case enableNotificationsTapped
    case notificationPermissionRequested(NotificationPermission)
    case notificationSettingsOpened(Bool)
    case notifyPluginCheckRequested
    case notifyPluginChecked(OpenCodeNotifyPluginStatus?)
    /// Opens a draft whose prompt asks OpenCode to install the plugin.
    case notifyPluginSetUpTapped
    case settingsTapped
    /// The drawer visually reached the other edge: its haptic.
    case sessionDrawerArrived(isOpen: Bool)
    case newSessionTapped
    /// The drawer's call button: a call on the session behind the drawer.
    case drawerCallTapped
    /// A computer paired for the first time: open the drawer on its sessions.
    case pairedComputerOpened
    /// The install's first computer paired: a ready session in its latest project.
    case firstComputerPaired
    /// The view opened the drawer `drawerOpenRequest` asked for.
    case drawerOpenRequestHandled
    case sessionTapped(String)
    case togglePin(String)
    case toggleMute(String)
    case toggleHidden(String)
    /// Open at Launch: the session opens where a new one would; again clears it.
    case toggleOpenAtLaunch(String)
    case movePinUp(String)
    case movePinDown(String)
    case drawerPinZoneCrossed(entered: Bool)
    case drawerPinSlotChanged
    case drawerRowDropReleased(sessionID: String, pinnedIndex: Int?)
    case drawerRowDropped(sessionID: String, pinnedIndex: Int?)
    case deleteSessionTapped(String)
    case deleteSessionCancelled
    case deleteSessionConfirmed
    case deleteSessionResponse(sessionID: String, backup: DeletionBackup, error: OpenCodeClientError?)
    case clearDeletionError
    case markRead(String)
    case viewAcknowledged(sessionID: String, idle: Int64)
    case markUnread(String)
    case snapshotRefreshed(OpenCodeHomeSnapshot)
    /// The folder the server was started in (`GET /api/location`).
    case defaultDirectoryLoaded(String)
    case activeAncestryResolved([String: String])
    case attentionRefreshed(Set<String>)
    case sessionDetail(PresentationAction<SessionFeature.Action>)
    case onboardingPlayground(PresentationAction<OnboardingPlaygroundFeature.Action>)
    case welcome(PresentationAction<WelcomeFeature.Action>)
    case subagentStack(IdentifiedActionOf<SessionFeature>)
    /// The screen went back (the back swipe, its button, VoiceOver's
    /// escape) until `depth` subagents remain pushed.
    case subagentsPopped(toDepth: Int)
    /// A linked session ID looked up for its title.
    case linkedSessionFetched(String, Result<OpenCodeSession, OpenCodeClientError>)
    /// A tapped session link the list didn't hold, looked up to open it.
    case linkedSessionOpened(String, Result<OpenCodeSession, OpenCodeClientError>)
    /// Items from the share extension, oldest first, all for this server.
    case sharesReceived([ReceivedShare])
    case transcriptPrefetched(sessionID: String, items: [OpenCodeTranscriptItem])
    /// A cached transcript read again, so it opens up to date.
    case cachedTranscriptRefreshed(sessionID: String, items: [OpenCodeTranscriptItem]?)
    /// A finger came down on a drawer row: its tap may follow.
    case drawerRowPressed(String)
    /// The app left the screen: the stream stays live a little longer.
    case sceneEnteredBackground
    /// On the way back from the background, before the app's first frame
    /// and before `sceneBecameActive`: the 30-minute rule decides here, so
    /// the screen comes back already showing what it chose.
    case sceneWillEnterForeground
    case sessionNavigationReady(String)
    case selectedTranscriptResponse(sessionID: String, Result<[OpenCodeTranscriptItem], OpenCodeClientError>, pageCursor: SessionFeature.AuthoritativeRefresh.PageCursor? = nil)
    case voiceCallCommand(VoiceCallCommand)
    case dictationCommand(DictationCommand)
    /// The background wait found the followed run's session idle, and read its last items.
    case sessionActivitySettled(sessionID: String, items: [OpenCodeTranscriptItem])
#if !APP_STORE
    case traces(TraceUploadsFeature.Action)
#endif
    case feedback(FeedbackFeature.Action)
    case inboxSidebar(InboxSidebarFeature.Action)
    case sessionPages(SessionPagesAction)
    /// Siri, Shortcuts, a quick action, Spotlight or a link, for this server;
    /// AppFeature has fetched any session the list lacked.
    case systemActionOpened(SystemAction.Destination, startsCall: Bool, inBackground: Bool = false, origin: SystemAction.Origin = .other)
    /// From the view, on appearing and whenever Voice is set up or not:
    /// publishes to the system.
    case systemPublishRequested(voiceAvailable: Bool)
    /// The drawer button's label held its time and folds back.
    case inAppNoticeExpired(id: Int)
    /// The label: opens its session, or (for several) the view opens the drawer.
    case inAppNoticeTapped
    /// From the view: whether the drawer button can show the label (not
    /// beside an iPad's sidebar).
    case drawerLabelAvailabilityChanged(Bool)
    /// Used by the in-app tuning playgrounds to swap fixture states in place.
    case playgroundSetSessionDetail(SessionFeature.State)
    case playgroundReplaceState(State)

    static var catchUpTapped: Self { .catchUp(.tapped) }
    static func catchUpCardDismissed(sessionID: String, _ disposition: CatchUpDisposition) -> Self {
      .catchUp(.cardDismissed(sessionID: sessionID, disposition))
    }
    static var catchUpUndoTapped: Self { .catchUp(.undoTapped) }
    static var catchUpExitTapped: Self { .catchUp(.exitTapped) }
    static func catchUpFinished(reducedMotion: Bool) -> Self { .catchUp(.finished(reducedMotion: reducedMotion)) }
    static var catchUpOpenTapped: Self { .catchUp(.openTapped) }
    static var catchUpMarkAllReadTapped: Self { .catchUp(.markAllReadTapped) }
    static func markAllReceiptResponse(sessionID: String, idle: Int64, succeeded: Bool) -> Self {
      .catchUp(.markAllReceiptResponse(sessionID: sessionID, idle: idle, succeeded: succeeded))
    }
  }

  nonisolated enum CancelID: Hashable {
    case events, refresh, activeAncestry, attention, prefetch, selectedTranscript, deletionError, voiceCallCommands, dictationCommands
    case snapshotRetry, lastKnownActivity
    case networkPath, connectionGrace
    case inAppNotice
    case liveUpdatesAfterLeaving
    case sessionActivityWait
    case cachedTranscript(String)
    case linkedSessionOpen
    case deleteSession(String)
    case bulkDelete
    case viewReceipt(String)
    case sessionSearch, olderSessions
  }

  /// Mark All as Read receipts in flight at once.
  nonisolated static let receiptConcurrency = CatchUpFeature.receiptConcurrency

  /// How long last-known running state is shown without a live connection:
  /// long enough to ride out a reconnect or a quick relaunch.
  static let lastKnownActivityLifetime: TimeInterval = 120
  /// A cached snapshot's running state may show until this deadline, if it
  /// hasn't passed: `lastKnownActivityLifetime` after it was live.
  static func lastKnownActivityDeadline(capturedAt: Date?, now: Date) -> Date? {
    guard let capturedAt, capturedAt <= now else { return nil }
    let deadline = capturedAt.addingTimeInterval(lastKnownActivityLifetime)
    return deadline > now ? deadline : nil
  }

  /// How long the event stream stays live after the app leaves the screen,
  /// so a quick trip elsewhere comes back to what arrived meanwhile.
  static let liveUpdatesAfterLeaving: Double = 30
  /// A cached session's live events, coalesced into one read this late.
  static let cachedTranscriptRefreshDelay: Duration = .seconds(2)

  /// Parent links kept beyond those above running sessions.
  static let parentLinkLimit = 512
  /// Retry delays for a failed snapshot while the stream is live, in seconds.
  static let snapshotRetryDelays: [Int] = [1, 2, 4, 8, 16, 30]

  /// How many uncached rows to warm after each snapshot. Rows that need you
  /// or are running come first; the rest by recency.
  static let prefetchCount = 3
  /// Bounds the in-memory transcripts so long drawer browsing cannot keep an
  /// unbounded second copy of history.
  static let transcriptMemoryLimit = 8

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.serverLink) var serverLink
  @Dependency(\.continuousClock) var clock
  @Dependency(\.date.now) var now
  @Dependency(\.homeSnapshotDate) var snapshotDate
  @Dependency(\.appAwayDate) var appAwayDate
  @Dependency(\.haptics) var haptics
  @Dependency(\.soundEffects) var soundEffects
  @Dependency(\.transcriptCachePersistence) var transcriptCachePersistence
  @Dependency(\.backgroundFileWrites) var backgroundFileWrites
  @Dependency(\.composerPersistence) var composerPersistence
  @Dependency(\.shareInbox) var shareInbox
  @Dependency(\.voiceLiveActivity) var voiceLiveActivity
  @Dependency(\.dictationLiveActivity) var dictationLiveActivity
  @Dependency(\.sessionLiveActivity) var sessionLiveActivity
  @Dependency(\.backgroundTask) var backgroundTask
  @Dependency(\.voiceWork) var voiceWork
  @Dependency(\.promptOutbox) var promptOutbox
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.systemIntegration) var systemIntegration
  @Dependency(\.pageReader) var pageReader
  @Dependency(\.voiceSessionBoard) var voiceSessionBoard
  @Dependency(\.inAppNoticeSettings) var inAppNoticeSettings
  @Dependency(\.experimentalFeatures) var experimentalFeatures
  @Dependency(\.deliveredNotifications) var deliveredNotifications
  @Dependency(\.appIconBadge) var appIconBadge
  @Dependency(\.accessibilityAnnouncer) var accessibilityAnnouncer
  @Dependency(\.sceneWindow) var sceneWindow
  @Dependency(\.eventStreamFocus) var eventStreamFocus
  @Dependency(\.dictation) var dictation
  @Dependency(\.diagnostics) var diagnostics

  /// What a pushed subagent's screen leaves behind when it goes.
  struct StackLeftovers: Equatable {
    var pageID: UUID?
    var livePress: Int?

    init(_ detail: SessionFeature.State) {
      pageID = detail.browser.pageID
      livePress = detail.hasLiveDictation ? detail.dictationPress : nil
    }
  }

  func discardPage(_ id: UUID) -> Effect<Action> {
    let pageReader = pageReader
    return .run { _ in await pageReader.discard(id) }
  }

  final class BodyCache: @unchecked Sendable {
    var reduce: ((inout State, Action) -> Effect<Action>)?
    let session = SessionFeature.BodyCache()
    private(set) var buildCount = 0

    func noteBuilt() {
      buildCount += 1
    }
  }

  let bodyCache: BodyCache

  init(bodyCache: BodyCache = BodyCache()) {
    self.bodyCache = bodyCache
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

nonisolated extension DependencyValues {
  /// Stamps Home's cached snapshot and times how long last-known running
  /// state shows while reconnecting. Tests read a fixed instant unless they
  /// set one, so the stamp needn't be asserted everywhere a snapshot lands.
  var homeSnapshotDate: DateGenerator {
    get { self[HomeSnapshotDateKey.self] }
    set { self[HomeSnapshotDateKey.self] = newValue }
  }
}

nonisolated private enum HomeSnapshotDateKey: DependencyKey {
  static let liveValue = DateGenerator { Date() }
  static let testValue = DateGenerator.constant(Date(timeIntervalSince1970: 0))
}
