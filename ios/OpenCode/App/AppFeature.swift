import ComposableArchitecture
import Foundation

@Reducer
struct AppFeature {
  @ObservableState
  struct State: Equatable {
    var serverURL = ""
    var username = "opencode"
    var password = developmentServicePassword
    /// Blank shows the server's default name.
    var serverName = ""
    /// The form's header rows, blank ones included while being typed.
    var headers: [OpenCodeServer.Header] = []
    /// The last manual entry that failed, restored when the form reopens so a
    /// retry starts from what the user typed rather than a blank form.
    var manualEntryDraft: OpenCodeServer?
    /// The server that was open when the user left it to pick another, so the
    /// server list can offer a way back without choosing anything.
    var returnServer: OpenCodeServer?
    /// Why the welcome's Paste didn't pair, shown beside it.
    var pasteError: String?
    /// The first-run welcome, with no saved server (Welcome Preview).
    var welcome = WelcomeFeature.State()
    /// Share Screen with Agents' socket (experimental).
    var clientTools = ClientToolsFeature.State()
    /// Its second socket, for a call's delegator session in another directory.
    var delegatorClientTools = ClientToolsFeature.State(slot: .delegator)
    /// Where that delegator session lives, once read.
    var voiceDelegatorLocation: ClientToolsLocation?
    var voiceOpenSession = VoiceOpenSessionFeature.State()
    var connection = Connection.idle
    var connectionGeneration = 0
    var connectionAttempt: ConnectionAttempt?
    /// Live on-device network diagnosis for the latest pairing or connection failure.
    var diagnosis: ConnectionDiagnosis?
    var isDiagnosingConnection = false
    var home: HomeFeature.State?
    /// A tapped notification's session, opened once its server's home loads.
    var pendingNotification: NotificationDestination?
    var notificationError: String?
    /// An intent, quick action, Spotlight tap or link, waiting for its
    /// server's home to load.
    var pendingSystemAction: SystemAction?
    var systemActionError: String?
    /// Share-extension items whose server is still connecting.
    var pendingShares: [ReceivedShare] = []
    var shareError: String?
    /// Not in the background: the scene is active or briefly inactive.
    var isInForeground = true
    /// Manual entry is opt-in; first launch presents the pairing action.
    var isEditingServer = false
    /// The saved entry being edited, replaced only once the edited target loads.
    var editingSavedServer: OpenCodeServer?
    @Shared(.savedServer) var savedServer: OpenCodeServer?
    @Shared(.savedServers) var savedServers: [OpenCodeServer]
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots: [String: CachedHomeSnapshot]
    @Shared(.cachedTranscriptSnapshots) var cachedTranscriptSnapshots: CachedTranscriptSnapshots
    @Shared(.lastViewedSessionIDs) var lastViewedSessionIDs: [String: String]

    /// A call that is connecting or connected keeps the screen on, but only
    /// while the app is in the foreground.
    var keepsScreenAwake: Bool {
      isInForeground && home?.sessionDetail?.voice?.phase.isTerminal == false
    }

    /// A call is on while the app is in the background, where nobody sees it.
    var callIsOutOfSight: Bool {
      !isInForeground && home?.sessionDetail?.voice != nil
    }

    var isColdLaunchContentReady: Bool {
      guard let home else { return true }
      if let detail = home.sessionDetail {
        guard detail.session != nil else { return true }
        return !detail.items.isEmpty || detail.hasRenderedFirstContentFrame
      }
      return home.snapshotLoaded
    }

    init() {
#if DEBUG || PERF
      // XCUITest makes swift-sharing storage process-local. The gauntlet passes
      // an encoded production snapshot so cold-process measurements still use
      // the same synchronous restore path as a saved phone launch.
      if let address = ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] {
        let environment = ProcessInfo.processInfo.environment
        var server = OpenCodeServer(url: address, username: "opencode", password: developmentServicePassword)
        server.name = environment["OPENCODE_LAB_SERVER_NAME"]
        // More saved servers (comma-separated addresses), for the drawer's title menu.
        var others = (environment["OPENCODE_LAB_EXTRA_SERVERS"] ?? "").split(separator: ",").map {
          OpenCodeServer(url: String($0), username: "opencode", password: "")
        }
        $savedServer.withLock { $0 = server }
        $savedServers.withLock { $0 = [server] + others }
        if let raw = ProcessInfo.processInfo.environment["OPENCODE_LAB_CACHED_HOME_SNAPSHOT"],
           let data = raw.data(using: .utf8),
           var cache = try? JSONDecoder().decode(CachedHomeSnapshot.self, from: data) {
          cache.serverID = server.persistenceID
          $cachedHomeSnapshots.withLock { $0[server.persistenceID] = cache }
        }
        if let sessionID = ProcessInfo.processInfo.environment["OPENCODE_LAB_LAST_SESSION_ID"] {
          $lastViewedSessionIDs.withLock {
            $0[server.persistenceID] = sessionID == "-" ? nil : sessionID
          }
        }
      }
#endif
      migrateBeforeRestore()
      guard let saved = savedServer else { return }
      let cache = cachedHomeSnapshots[saved.persistenceID]
      load(saved)
      home = HomeFeature.State(
        server: saved,
        snapshot: cache?.snapshot ?? .init(projects: [], sessions: [], activeSessionIDs: []),
        loaded: cache != nil
      )
      home?.connectionStatus = .reconnecting
      @Dependency(\.homeSnapshotDate) var snapshotDate
      home?.lastKnownActivityDeadline = HomeFeature.lastKnownActivityDeadline(capturedAt: cache?.capturedAt, now: snapshotDate.now)
      // The restored session must not report request-load failures before
      // Home has heard from the server once; its first snapshot re-enables them.
      home?.sessionDetail?.requestsConnectionIsAvailable = false
    }

    enum Connection: Equatable {
      case idle
      /// Redeeming a one-time `opencode pair` link for a session token.
      case pairing
      case connecting
      case loadingHome(OpenCodeServer)
      case connected
      case failed(message: String, phase: FailureContext.Phase = .connect, context: FailureContext? = nil)
      /// Left the session list on purpose to pick a server; unlike `idle` this
      /// must not auto-reconnect when the view's task re-runs.
      case picking
    }

    /// Whether Home can stay up while another server connects: it shows the
    /// switch in the drawer, and that server's Home replaces it when ready.
    /// Not for the server in use (a reconnect, or an edit of it: a new
    /// address or port has a new persistence ID, but it's still this Home's
    /// server), nor during a call or a recording, which belong to this Home
    /// and end when it does.
    mutating func keepsHome(switchingTo server: OpenCodeServer) -> Bool {
      guard let home, home.server.persistenceID != server.persistenceID,
            editingSavedServer?.persistenceID != home.server.persistenceID,
            home.voiceCallActivity == nil, home.dictationActivity == nil
      else { return false }
      self.home?.switchingTo = server
      return true
    }

    var knownServers: [OpenCodeServer] {
      savedServers + [savedServer].compactMap { $0 }
    }

    /// Addresses discovered from a pairing code, tried alongside `serverURL`.
    var alternateURLs: [String] = []

    /// A blank username field means the server's default user, like the web app.
    var server: OpenCodeServer {
      let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
      return OpenCodeServer(
        url: serverURL,
        username: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "opencode" : username,
        password: password,
        alternateURLs: alternateURLs,
        name: name.isEmpty ? nil : name,
        headers: headers.compactMap { header in
          let name = header.name.trimmingCharacters(in: .whitespaces)
          return name.isEmpty ? nil : .init(name: name, value: header.value.trimmingCharacters(in: .whitespaces))
        }
      )
    }

    /// Why the form's headers can't be sent, if they can't.
    var headerProblem: String? {
      if let header = server.headers.first(where: { !$0.hasValidName }) {
        return "“\(header.name)” isn’t a valid header name"
      }
      if let header = server.headers.first(where: { !$0.hasValidValue }) {
        return "The value of \(header.name) can’t contain a line break"
      }
      return nil
    }

    /// Placeholder for the manual-entry Name field: the address's friendly
    /// name once typed, or "Optional" while blank.
    var credentialNamePrompt: String {
      let address = AppFeature.withDefaultScheme(serverURL.trimmingCharacters(in: .whitespacesAndNewlines))
      guard !address.isEmpty else { return "Optional" }
      var target = server
      target.name = nil
      target.url = address
      if let original = editingSavedServer, address != original.url {
        target.alternateURLs = []
      }
      return target.friendlyName
    }

    /// Fills the connection form with a complete target.
    mutating func load(_ server: OpenCodeServer) {
      serverURL = server.url
      username = server.username
      password = server.password
      alternateURLs = server.alternateURLs
      serverName = server.name ?? ""
      headers = server.headers
    }

    var connectingServerID: String? {
      switch connection {
      case .pairing, .connecting: connectionAttempt?.server.id
      case let .loadingHome(server): server.id
      default: nil
      }
    }

    var connectionProgressLabel: String? {
      switch connection {
      case .pairing: "Pairing"
      case .connecting: "Connecting"
      case .loadingHome: "Loading sessions"
      default: nil
      }
    }

    var isScanningPairingCode = false
    var pendingPairing: PendingPairing?
    var ignoredPendingPairingCount = 0
    var pairingError: String?

    /// Anything shown over Home, from the app or from Home and its session:
    /// the servers, server setup and scanner sheets, the pairing confirmation,
    /// the share, notification, system action and pairing error alerts, and
    /// `HomeFeature.State.presentsOverHome` / `presentsOverSession`.
    var isPresentingAnything: Bool {
      presentsOverApp
        || home?.presentsOverHome == true
        || home?.sessionDetail?.presentsOverSession == true
    }

    /// Anything the app itself shows over Home: the servers and setup sheets, the
    /// pairing scan and confirmation, and the share, notification and system
    /// action alerts. Read by what must not appear beneath it (the drawer, a
    /// client tool's consent card).
    var presentsOverApp: Bool {
      isEditingServer || isScanningPairingCode
        || pendingPairing != nil || pairingError != nil
        || shareError != nil || notificationError != nil || systemActionError != nil
    }

    var errorMessage: String? {
      guard case let .failed(message, _, _) = connection else { return nil }
      return message
    }

    var errorContext: FailureContext? {
      guard case let .failed(_, _, context) = connection else { return nil }
      return context
    }

    var errorPhase: FailureContext.Phase? {
      guard case let .failed(_, phase, context) = connection else { return nil }
      return context?.phase ?? phase
    }

    /// Generated only when copying, using captured safe context, never form
    /// credentials or a timestamp that would make reducer state nondeterministic.
    func errorReport(appVersion: String, build: String, generatedAt: Date) -> String? {
      guard let message = errorMessage else { return nil }
      var lines = [
        "OpenCode connection error",
        "App: OpenCode \(appVersion) (\(build))",
        "Report generated at: \(generatedAt.ISO8601Format())",
      ]
      if let context = errorContext {
        lines += [
          "Phase: \(context.phase.rawValue)",
          "Server: \(context.target)",
          "Attempt: \(context.attempt)",
        ]
        if !context.details.isEmpty {
          if context.phase == .connect { lines += ["", "Couldn’t connect to \(context.friendlyName)"] }
          lines += ["", context.detailText]
        }
      }
      if let diagnosis {
        lines += ["", diagnosis.reportText]
      }
      return (lines + ["", "Message:", message]).joined(separator: "\n")
    }
  }

  enum Action: BindableAction, Equatable {
    case binding(BindingAction<State>)
    case task
    case notificationOpened(NotificationDestination)
    case notificationSessionLoaded(NotificationDestination, Result<OpenCodeSession, OpenCodeClientError>)
    /// Listens for intents and quick actions for as long as the app runs.
    case systemActionsTask
    /// From Siri, Shortcuts, the Action button, Control Center, a quick
    /// action, Spotlight or an `opencode://` link.
    case systemActionReceived(SystemAction)
    /// A session the action names that the list doesn't have.
    case systemSessionLoaded(SystemAction, sessionID: String, Result<OpenCodeSession, OpenCodeClientError>)
    /// Launch or return to the foreground: collect share-extension items.
    case pendingSharesRequested
    case foregroundChanged(Bool)
    case sharesReceived([ReceivedShare])
    case connectButtonTapped
    case addServerTapped
    case editServerTapped(OpenCodeServer)
    case cancelEditingTapped
    case serverTapped(OpenCodeServer)
    case returnToServerTapped
    case serverDeleted(OpenCodeServer)
    case scanPairingCodeTapped
    case scannerDismissed
    case pastePairingCodeTapped
    case pairingCodeScanned(String)
    case pairingURLOpened(URL)
    case pairingConfirmed(id: UUID)
    case pairingCancelled(id: UUID)
    case pairingErrorDismissed
    case pairingRedeemed(attemptID: Int, Result<OpenCodeServer, OpenCodeClientError>)
    case healthResponse(attemptID: Int, Result<OpenCodeServer, OpenCodeClientError>)
    case connectionDiagnosisLoaded(attemptID: Int, ConnectionDiagnosis)
    case diagnosisFixTapped(ConnectionDiagnosis.Action)
    case runActiveConnectionTestTapped
    case loadInstantDiagnosis
    case copyTextTapped(String)
    case welcome(WelcomeFeature.Action)
    case clientTools(ClientToolsFeature.Action)
    case voiceOpenSession(VoiceOpenSessionFeature.Action)
    case delegatorClientTools(ClientToolsFeature.Action)
    case voiceDelegatorLocated(ClientToolsLocation)
    case home(HomeFeature.Action)
    case homeResponse(attemptID: Int, Result<OpenCodeHomeSnapshot, OpenCodeClientError>)
    /// Server Flow: the switch's server didn't answer in time.
    case serverSwitchTimedOut(attemptID: Int)
  }

  /// Form edits cannot change the target of work already in flight. A new ID
  /// also distinguishes retries of the same address with different credentials.
  nonisolated struct ConnectionAttempt: Equatable, Sendable {
    let id: Int
    let server: OpenCodeServer
    /// A pairing: where its Home lands, and its handshake (`landPairing`).
    var pairing: PairingArrival?
    /// Server Flow: a drawer switch, which goes back to the Home it left on failure.
    var switchesBack = false
  }

  /// Safe to display or copy: no full URL, credentials, or raw network payload.
  nonisolated struct FailureContext: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
      case pair = "Pair"
      case connect = "Connect"
      case loadSessions = "Load sessions"
    }

    let phase: Phase
    let target: String
    let attempt: Int
    /// The server's name, when it says more than the address does.
    let name: String?
    let details: [ConnectionFailureDetail]
    let friendlyName: String

    var detailText: String {
      details.enumerated().map { index, detail in
        (details.count > 1 ? "Candidate \(index + 1): " : "") + detail.text
      }.joined(separator: "\n\n")
    }

    init(server: OpenCodeServer, phase: Phase, attempt: Int, details: [ConnectionFailureDetail] = []) {
      self.phase = phase
      self.target = Self.safeTarget(server.url)
      self.attempt = attempt
      let chosen = server.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let valid = target != "Unavailable (invalid address)"
      let name = !chosen.isEmpty ? chosen : (valid ? server.displayName : "server")
      self.name = name == OpenCodeServer.machineName(target) ? nil : name
      self.details = details.sorted { $0.endpoint < $1.endpoint }
      self.friendlyName = !chosen.isEmpty ? chosen
        : (valid ? server.friendlyName : "server")
    }

    /// For the error card: the name with the address, or just the address.
    var serverLabel: String {
      name.map { "\($0) (\(target))" } ?? target
    }

    private static func safeTarget(_ address: String) -> String {
      let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:[]"))
      guard let components = URLComponents(string: address),
            ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
            components.url != nil,
            let host = components.host, !host.isEmpty,
            host.unicodeScalars.allSatisfy({ allowed.contains($0) }),
            components.port.map({ (1...65535).contains($0) }) ?? true
      else { return "Unavailable (invalid address)" }
      let hostname = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
      return components.port.map { "\(hostname):\($0)" } ?? hostname
    }
  }

  nonisolated enum CancelID { case health, home, notification, systemActions, systemSession, switchTimeout, diagnosis }

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.serverLink) var serverLink
  @Dependency(\.connectionDoctor) var connectionDoctor
  @Dependency(\.homeSnapshotDate) var homeSnapshotDate
  @Dependency(\.defaultAppStorage) var defaultAppStorage
  @Dependency(\.composerPersistence) var composerPersistence
  @Dependency(\.shareInbox) var shareInbox
  @Dependency(\.sessionNotifications) var sessionNotifications
  @Dependency(\.appIconBadge) var appIconBadge
  @Dependency(\.voiceLiveActivity) var voiceLiveActivity
  @Dependency(\.voiceCallLog) var voiceCallLog
  @Dependency(\.dictationLiveActivity) var dictationLiveActivity
  @Dependency(\.sessionLiveActivity) var sessionLiveActivity
  @Dependency(\.screenAwake) var screenAwake
  @Dependency(\.systemIntegration) var systemIntegration
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.haptics) var haptics
  @Dependency(\.soundEffects) var soundEffects
  @Dependency(\.uuid) var uuid
  @Dependency(\.continuousClock) var clock
  @Dependency(\.experimentalFeatures) var experimentalFeatures

  final class BodyCache: @unchecked Sendable {
    var reduce: ((inout State, Action) -> Effect<Action>)?
    let home = HomeFeature.BodyCache()
    private(set) var buildCount = 0

    func noteBuilt() {
      buildCount += 1
    }
  }

  let bodyCache = BodyCache()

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

  private var builtBody: some Reducer<State, Action> {
    bodyCache.noteBuilt()
    let home = homeChain
    let full = fullBody(home: home)
    return Reduce { state, action in
      switch action {
      case .home(.serverEvent(.contentBatch)),
           .home(.serverEvent(.messageInvalidated)),
           .home(.transcriptPrefetched),
           .home(.cachedTranscriptRefreshed),
           .home(.sessionDetail(.presented(.contentBatch))),
           .home(.sessionDetail(.presented(.familyRunStateChanged))):
        guard state.home != nil else { return .none }
        return home._reduce(into: &state, action: action)
      default:
        return full._reduce(into: &state, action: action)
      }
    }
  }

  @ReducerBuilder<State, Action>
  private func fullBody<Home: Reducer<State, Action>>(home: Home) -> some Reducer<State, Action> {
    BindingReducer()
      .onChange(of: \.server) { _, state in
        // Dismissing the credential sheet can send unchanged field bindings.
        // Only an actual edit invalidates the in-flight connection attempt.
        guard state.connectionAttempt != nil else { return .none }
        // While connecting a manual entry, a text field flushing its final
        // value after Connect (the keyboard was still up) retries with the
        // completed entry instead of silently abandoning the attempt.
        if state.manualEntryDraft != nil {
          state.manualEntryDraft = state.server
          return connect(&state)
        }
        return cancelConnection(&state)
      }

    sharingScreenWithAgents(endingLiveActivitiesWithHome(Reduce { state, action in
      if case .home = action, state.home == nil { return .none }
      return home._reduce(into: &state, action: action)
    }))
    // Watched from here, not Home, so leaving Home mid-call lets the screen
    // sleep again too.
    .onChange(of: \.keepsScreenAwake) { _, state in
      // Set at once rather than from an effect, so a quick on-then-off (a
      // call that fails as it starts) can't land out of order.
      screenAwake.set(state.keepsScreenAwake)
      return .none
    }
    // The call's delegator hears whether the user can see the app: only on
    // a change, and for a call started in the background too.
    .onChange(of: \.callIsOutOfSight) { _, state in
      guard state.home?.sessionDetail?.voice != nil else { return .none }
      return .send(.home(.sessionDetail(.presented(.voice(.presented(.appVisibilityChanged(state.isInForeground)))))))
    }
    .keepingWhatsNewAcrossHomes()
    Scope(state: \.welcome, action: \.welcome) { WelcomeFeature() }
    welcomeRequests
    // The pairing's drawer never opens under anything the app presents.
    Reduce { state, _ in
      guard state.home?.drawerOpenRequest != nil, state.isPresentingAnything else { return .none }
      AppLog.app.info("paired computer drawer open dropped under an app presentation")
      state.home?.drawerOpenRequest = nil
      return .none
    }
  }

  private var homeChain: some Reducer<State, Action> {
    let homeFeature = HomeFeature(bodyCache: bodyCache.home)
    return Reduce { state, action in
      switch action {
      case .binding, .welcome, .clientTools, .delegatorClientTools, .voiceDelegatorLocated, .voiceOpenSession:
        return .none

      case let .copyTextTapped(text):
        guard !text.isEmpty else { return .none }
        haptics.play(.tap)
        let pasteboard = pasteboard
        return .run { _ in await pasteboard.setString(text) }

      case .task:
        migrateSettingsIfNeeded(savedServers: state.knownServers)
        if experimentalFeatures(.soundEffects) { soundEffects.prepare() }
        // Restored home owns revalidation; never replace its cached list with setup.
        guard state.connection == .idle, state.home == nil else { return .none }
        if let saved = state.savedServer {
          state.load(saved)
          return connect(&state)
        }
        // With no last-used server, wait for a scan or an explicit selection.
        return .none

      case let .notificationOpened(destination):
        LaunchBloomController.completeColdLaunch()
        guard destination.isValid else { return .none }
        guard let server = state.knownServers
          .first(where: { $0.persistenceID == destination.serverKey }) else {
          state.notificationError = serverNoLongerSavedMessage
          return .none
        }
        state.notificationError = nil
        state.pendingNotification = destination
        // A home for this server opens the session itself, even while it is
        // still reconnecting after a cold launch: rebuilding it from the
        // connection screen would flash "Connecting…" over the restored transcript.
        if let home = state.home, home.server.persistenceID == destination.serverKey {
          if home.sessions.contains(where: { $0.id == destination.sessionID }) {
            state.pendingNotification = nil
            return .send(.home(.sessionTapped(destination.sessionID)))
          }
          return loadNotificationSession(destination, server: home.server)
        }
        return selectServer(server, &state, preservingPending: true)

      case .systemActionsTask:
        let actions = systemIntegration.actions
        return .run { send in
          for await action in actions() {
            await send(.systemActionReceived(action))
          }
        }
        .cancellable(id: CancelID.systemActions, cancelInFlight: true)

      case let .systemActionReceived(action):
        LaunchBloomController.completeColdLaunch()
        let server: OpenCodeServer? = if let key = action.serverKey {
          state.knownServers.first { SessionDirectory.serverKey(for: $0.persistenceID) == key }
        } else { state.home?.server ?? state.savedServer }
        guard let server else {
          // Nothing to open before a server is paired; the app is open now.
          if action.serverKey != nil {
            state.systemActionError = serverNoLongerSavedMessage
          }
          return .none
        }
        state.systemActionError = nil
        // As with notifications, a home for this server handles it even
        // while still reconnecting after a cold launch.
        if state.home?.server.persistenceID == server.persistenceID {
          return routeSystemAction(action, &state)
        }
        var pending = action
        pending.serverKey = SessionDirectory.serverKey(for: server.persistenceID)
        state.pendingSystemAction = pending
        if state.connectingServerID == server.id { return .none }
        return selectServer(server, &state, preservingPending: true)

      case let .systemSessionLoaded(action, sessionID, result):
        guard state.home != nil else { return .none }
        switch result {
        case let .success(session) where session.id == sessionID:
          if state.home?.sessions.contains(where: { $0.id == session.id }) == false {
            state.home?.sessions.insert(session, at: 0)
          }
          return .send(.home(.systemActionOpened(.session(session.id), startsCall: action.startsCall, inBackground: action.startsInBackground, origin: action.origin)))
        default:
          // A remembered session that's gone falls back to the newest one.
          if action.destination == .lastViewed {
            return .send(.home(.systemActionOpened(.lastViewed, startsCall: action.startsCall, inBackground: action.startsInBackground, origin: action.origin)))
          }
          state.systemActionError = sessionNoLongerAvailableMessage
          return .none
        }

      case .home(.snapshotRefreshed):
        // Home has taken its first snapshot (children run first): actions
        // that waited for the list can resolve now.
        guard let action = state.pendingSystemAction, let home = state.home,
              action.serverKey == SessionDirectory.serverKey(for: home.server.persistenceID)
        else { return .none }
        return routeSystemAction(action, &state)

      case let .notificationSessionLoaded(destination, result):
        guard state.pendingNotification == destination,
              state.home?.server.persistenceID == destination.serverKey else { return .none }
        state.pendingNotification = nil
        switch result {
        case let .success(session) where session.id == destination.sessionID:
          if state.home?.sessions.contains(where: { $0.id == session.id }) == false {
            state.home?.sessions.insert(session, at: 0)
          }
          return .send(.home(.sessionTapped(session.id)))
        default:
          state.notificationError = sessionNoLongerAvailableMessage
          return .none
        }

      case let .foregroundChanged(isInForeground):
        if state.isInForeground != isInForeground {
          AppLog.app.info(isInForeground ? "Foreground" : "Background")
        }
        state.isInForeground = isInForeground
        return .none

      case .pendingSharesRequested:
        return .run { send in
          let shares = await shareInbox.consume()
          guard !shares.isEmpty else { return }
          await send(.sharesReceived(shares))
        }

      case let .sharesReceived(shares):
        return receiveShares(shares, &state)

      case .connectButtonTapped:
        // The link `opencode pair` prints (or its QR payload), pasted as a new server's address, pairs
        // rather than being taken for an address with no password.
        let typed = state.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.editingSavedServer == nil,
           OpenCodePairingLink.decode(typed) != nil || OpenCodePairingLink.isPairingEndpoint(typed) {
          state.serverURL = ""
          return .send(.pairingCodeScanned(typed))
        }
        // Opened over Home from the drawer: a failure offers the way back.
        if let current = state.home?.server { state.returnServer = current }
        state.serverURL = Self.withDefaultScheme(state.serverURL.trimmingCharacters(in: .whitespacesAndNewlines))
        if let original = state.editingSavedServer, state.serverURL != original.url {
          // A changed address replaces the old one; stale pairing alternates
          // must not silently reconnect to the address the user just edited.
          state.alternateURLs = []
        }
        state.manualEntryDraft = state.server
        // A server added from the drawer is switched to like a saved one; an
        // edit of the server in use reconnects it, which ends its Home first.
        let target = state.server
        let keepsHome = state.keepsHome(switchingTo: target)
        return connect(&state, keepingHome: keepsHome)

      case .addServerTapped:
        beginNewServer(&state)
        return cancelConnection(&state)

      case let .editServerTapped(server):
        let cancellation = cancelConnection(&state)
        state.editingSavedServer = server
        state.manualEntryDraft = nil
        state.load(server)
        state.isEditingServer = true
        return cancellation

      case .scanPairingCodeTapped:
        state.pasteError = nil
        state.isScanningPairingCode = true
        state.editingSavedServer = nil
        return cancelConnection(&state)

      case .scannerDismissed:
        state.isScanningPairingCode = false
        // Opened over Home, there's no attempt to cancel and Home carries on.
        guard state.home == nil else { return .none }
        return cancelConnection(&state)

      case .pastePairingCodeTapped:
        return pastePairingCode(&state)

      case let .pairingCodeScanned(text):
        LaunchBloomController.completeColdLaunch()
        state.pasteError = nil
        state.pendingPairing = nil
        state.ignoredPendingPairingCount = 0
        state.pairingError = nil
        state.isScanningPairingCode = false
        state.isEditingServer = false
        state.editingSavedServer = nil
        state.manualEntryDraft = nil
        leaveHome(&state)
        switch validatePairing(text) {
        case let .success(link):
          // The code was read; `.success` waits for the pairing to land.
          haptics.play(.tap)
          return redeem(link, &state)
        case let .failure(error):
          haptics.play(.error)
          return cancelConnection(&state, connection: .failed(message: error.message, phase: .pair))
        }

      case let .pairingURLOpened(url):
        LaunchBloomController.completeColdLaunch()
        return requestPairing(url.absoluteString, &state)

      case let .pairingConfirmed(id):
        guard let pending = state.pendingPairing, pending.id == id else { return .none }
        state.pendingPairing = nil
        state.ignoredPendingPairingCount = 0
        return beginPairing(pending.link, &state)

      case let .pairingCancelled(id):
        guard state.pendingPairing?.id == id else { return .none }
        state.pendingPairing = nil
        state.ignoredPendingPairingCount = 0
        return .none

      case .pairingErrorDismissed:
        state.pairingError = nil
        return .none

      case .cancelEditingTapped:
        state.isEditingServer = false
        state.editingSavedServer = nil
        guard state.home == nil else { return .none }
        return cancelConnection(&state)

      case .returnToServerTapped:
        guard let server = state.returnServer else { return .none }
        return selectServer(server, &state)

      case let .serverTapped(server):
        return selectServer(server, &state)

      case let .serverDeleted(server):
        if state.returnServer?.persistenceID == server.persistenceID { state.returnServer = nil }
        let wasEditingServer = state.editingSavedServer?.persistenceID == server.persistenceID
        if wasEditingServer {
          state.editingSavedServer = nil
          state.isEditingServer = false
        }
        state.$cachedHomeSnapshots.withLock { $0[server.persistenceID] = nil }
        state.$savedServers.withLock { $0.removeAll { $0.persistenceID == server.persistenceID } }
        if state.savedServer?.persistenceID == server.persistenceID {
          state.$savedServer.withLock { $0 = nil }
        }
        discardStagedFiles(of: state.pendingShares.filter { $0.handoff.serverID == server.persistenceID })
        state.pendingShares.removeAll { $0.handoff.serverID == server.persistenceID }
        shareInbox.removeTargets(server.persistenceID)
        let forgetNotifications = forgetIdentity(server.persistenceID, &state)
        if wasEditingServer || state.connectingServerID == server.id {
          return .merge(cancelConnection(&state), forgetNotifications)
        }
        return forgetNotifications

      case let .home(.serverSwitchTapped(server)):
        return switchServer(to: server, &state)

      case let .serverSwitchTimedOut(attemptID):
        return serverSwitchTimedOut(attemptID, &state)

      case let .home(.serverRenamed(server, name)):
        renameServer(server, name: name, state: &state)
        return .none

      case let .home(.editServerRequested(server)):
        return editServer(server, &state)

      case let .home(.serverRemovalConfirmed(server)):
        return confirmRemoval(of: server, state)

      case .home(.pairServerRequested):
        return beginScanningPairingCode(&state)

      case .home(.addServerRequested):
        beginNewServer(&state)
        return .none

      case .home(.openIOSSettingsRequested):
        return handleDiagnosisFixAction(.openIOSSettings, &state)

      case let .connectionDiagnosisLoaded(attemptID, result):
        guard attemptID == state.connectionGeneration, case .failed = state.connection else { return .none }
        state.diagnosis = result
        state.isDiagnosingConnection = false
        return .none

      case let .diagnosisFixTapped(action):
        return handleDiagnosisFixAction(action, &state)

      case .runActiveConnectionTestTapped:
        return runActiveConnectionTest(&state)

      case .loadInstantDiagnosis:
        guard state.diagnosis == nil else { return .none }
        state.diagnosis = instantDiagnosis(for: state)
        return .none

      case let .pairingRedeemed(attemptID, .success(server)):
        guard state.connectionAttempt?.id == attemptID, state.connection == .pairing else { return .none }
        @Shared(.installHistory) var history
        let arrival = PairingArrival(server, among: state.knownServers, history: history)
        state.load(server.keepingLocalSettings(of: state.knownServers))
        return connect(&state, pairing: arrival)

      case let .pairingRedeemed(attemptID, .failure(error)):
        guard let attempt = state.connectionAttempt,
              attempt.id == attemptID, state.connection == .pairing else { return .none }
        state.connectionAttempt = nil
        state.connection = .failed(
          message: error.message,
          context: .init(server: attempt.server, phase: .pair, attempt: attemptID, details: error.connectionFailures)
        )
        return .none

      case let .healthResponse(attemptID, .success(server)):
        guard state.connectionAttempt?.id == attemptID, state.connection == .connecting else { return .none }
        state.connection = .loadingHome(server)
        // Adopt the complete winning target, not a URL combined with form auth,
        // in the address order it was entered or paired with.
        let saved = server.keepingAddressOrder(of: state.connectionAttempt?.server)
        state.load(saved)
        // An edited entry is replaced only after its sessions load.
        var forgotten: [Effect<Action>] = []
        if state.editingSavedServer == nil {
          // Re-pairing can give a saved server a new identity; forget the old
          // one's now, since remembering this one drops it whatever the
          // sessions' read does.
          let superseded = Set(state.knownServers.filter { server.supersedes($0) && $0.persistenceID != server.persistenceID }.map(\.persistenceID))
          forgotten = superseded.sorted().map { forgetIdentity($0, &state) }
          saved.remember()
        }
        return .merge(forgotten + [.run { send in
          do throws(OpenCodeClientError) {
            LabMarks.mark("home_snapshot_request")
            let snapshot = try await openCodeClient.homeSnapshot(server)
            LabMarks.mark("home_snapshot_response")
            await send(.homeResponse(attemptID: attemptID, .success(snapshot)))
          } catch {
            await send(.homeResponse(attemptID: attemptID, .failure(error)))
          }
        }
        .cancellable(id: CancelID.home, cancelInFlight: true)])

      case let .healthResponse(attemptID, .failure(error)):
        guard let attempt = state.connectionAttempt,
              attempt.id == attemptID, state.connection == .connecting else { return .none }
        if attempt.switchesBack { return switchBack(&state, after: error) }
        state.connectionAttempt = nil
        // A switch kept Home up while it tried; the error needs the picker.
        state.home = nil
        state.connection = .failed(
          message: error.message,
          context: .init(server: attempt.server, phase: .connect, attempt: attemptID, details: error.connectionFailures)
        )
        return .none

      case let .homeResponse(attemptID, .success(snapshot)):
        guard state.connectionAttempt?.id == attemptID,
              case let .loadingHome(server) = state.connection else { return .none }
        // An edit is saved only now; until then the original stays saved
        // under its own identity, so a failed read keeps what it had.
        var forgotten: Effect<Action> = .cancel(id: CancelID.switchTimeout)
        if let original = state.editingSavedServer {
          if original.persistenceID != server.persistenceID {
            forgotten = .merge(forgotten, forgetIdentity(original.persistenceID, &state))
          }
          server.remember(replacing: original)
          state.editingSavedServer = nil
        }
        // A switch made from Settings stays in Settings: the connection card
        // shows the new server arrive.
        let keepsSettings = state.home?.isSettingsShown == true
          && state.home?.switchingTo?.persistenceID == server.persistenceID
        let pairing = state.connectionAttempt?.pairing
        let reachability = state.home?.serverReachability.filter { $0.key != server.persistenceID } ?? [:]
        state.home = HomeFeature.State(server: server, snapshot: snapshot)
        state.home?.isSettingsShown = keepsSettings
        state.home?.serverReachability = reachability
        state.home?.persistSnapshot(at: homeSnapshotDate.now)
        state.isEditingServer = false
        state.connection = .connected
        state.connectionAttempt = nil
        state.diagnosis = nil
        state.isDiagnosingConnection = false
        state.manualEntryDraft = nil
        state.returnServer = nil
        // Anything the person asked for on the way in wins over the drawer.
        let asked = !state.pendingShares.isEmpty || state.pendingSystemAction != nil || state.pendingNotification != nil
        let shares = deliverPendingShares(&state)
        var system: Effect<Action> = .none
        if let action = state.pendingSystemAction, action.serverKey == SessionDirectory.serverKey(for: server.persistenceID) {
          system = routeSystemAction(action, &state)
        }
        let landing = landPairing(pairing, server: server, asked: asked)
        if let destination = state.pendingNotification, destination.serverKey == server.persistenceID {
          return .merge(forgotten, shares, system, landing, loadNotificationSession(destination, server: server))
        }
        return .merge(forgotten, shares, system, landing)

      case let .homeResponse(attemptID, .failure(error)):
        guard state.connectionAttempt?.id == attemptID,
              case let .loadingHome(server) = state.connection else { return .none }
        if state.connectionAttempt?.switchesBack == true { return switchBack(&state, after: error) }
        state.connectionAttempt = nil
        state.editingSavedServer = nil
        state.home = nil
        state.connection = .failed(
          message: error.message,
          context: .init(server: server, phase: .loadSessions, attempt: attemptID)
        )
        return .none

      case let .home(.sessionDetail(.presented(.linkTapped(url)))),
           let .home(.subagentStack(.element(id: _, action: .linkTapped(url)))),
           let .home(.sessionDetail(.presented(.browser(.pairingLinkTapped(url))))),
           let .home(.subagentStack(.element(id: _, action: .browser(.pairingLinkTapped(url))))):
        guard OpenCodePairingLink.shouldHandleOpenURL(url) else { return .none }
        return requestPairing(url.absoluteString, &state)

      case .home:
        return .none
      }
    }
    .ifLet(\.home, action: \.home) {
      homeFeature
    }
  }

  /// Forgets what the system, notifications, and the icon's badge keep for
  /// a server identity that is no longer saved.
  private func forgetIdentity(_ persistenceID: String, _ state: inout State) -> Effect<Action> {
    composerPersistence.removeServer(persistenceID)
    if state.cachedTranscriptSnapshots.entries.contains(where: { $0.serverID == persistenceID }) {
      state.$cachedTranscriptSnapshots.withLock { $0.removeEntries(forServer: persistenceID) }
    }
    systemIntegration.removeServer(SessionDirectory.serverKey(for: persistenceID))
    let sessionNotifications = sessionNotifications
    let appIconBadge = appIconBadge
    return .run { _ in
      await sessionNotifications.forget(persistenceID)
      await appIconBadge.forget(persistenceID)
    }
  }

  func selectServer(
    _ server: OpenCodeServer,
    _ state: inout State,
    preservingPending: Bool = false,
    keepingHome: Bool = false
  ) -> Effect<Action> {
    state.isScanningPairingCode = false
    state.isEditingServer = false
    state.editingSavedServer = nil
    state.load(server)
    return connect(&state, preservingPending: preservingPending, keepingHome: keepingHome)
  }

  /// Hands an action to the open server's home once its list has loaded
  /// (until then it waits in `pendingSystemAction`), first fetching a
  /// session the list doesn't have: a Spotlight item older than its page,
  /// or the remembered last-viewed session.
  private func routeSystemAction(_ action: SystemAction, _ state: inout State) -> Effect<Action> {
    guard let home = state.home else { return .none }
    guard home.snapshotLoaded else {
      var pending = action
      pending.serverKey = SessionDirectory.serverKey(for: home.server.persistenceID)
      state.pendingSystemAction = pending
      return .none
    }
    state.pendingSystemAction = nil
    let sessionID: String? = switch action.destination {
    case let .session(id): id
    case .lastViewed: state.lastViewedSessionIDs[home.server.persistenceID]
    case .draft: nil
    }
    if let sessionID, !home.sessions.contains(where: { $0.id == sessionID }) {
      let server = home.server
      return .run { send in
        do throws(OpenCodeClientError) {
          let session = try await openCodeClient.getSession(server, sessionID)
          await send(.systemSessionLoaded(action, sessionID: sessionID, .success(session)))
        } catch {
          await send(.systemSessionLoaded(action, sessionID: sessionID, .failure(error)))
        }
      }
      .cancellable(id: CancelID.systemSession, cancelInFlight: true)
    }
    return .send(.home(.systemActionOpened(action.destination, startsCall: action.startsCall, inBackground: action.startsInBackground, origin: action.origin)))
  }

  private func loadNotificationSession(_ destination: NotificationDestination, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        let session = try await openCodeClient.getSession(server, destination.sessionID)
        await send(.notificationSessionLoaded(destination, .success(session)))
      } catch {
        await send(.notificationSessionLoaded(destination, .failure(error)))
      }
    }
    .cancellable(id: CancelID.notification, cancelInFlight: true)
  }

  /// Races every address at once (`ServerLinkClient.probe`): the first that
  /// answers as this server is used now, while the server is saved with the
  /// address order it was paired or entered with.
  func connect(
    _ state: inout State,
    preservingPending: Bool = false,
    keepingHome: Bool = false,
    pairing: PairingArrival? = nil
  ) -> Effect<Action> {
    if !preservingPending {
      state.pendingNotification = nil
      state.pendingSystemAction = nil
    }
    state.connection = .connecting
    state.diagnosis = nil
    state.isDiagnosingConnection = false
    if !keepingHome { state.home = nil }
    state.connectionGeneration += 1
    let attempt = ConnectionAttempt(id: state.connectionGeneration, server: state.server, pairing: pairing)
    state.connectionAttempt = attempt
    let link = serverLink
    let health: Effect<Action> = .run { send in
      do throws(OpenCodeClientError) {
        let winner = try await link.probe(attempt.server)
        await send(.healthResponse(attemptID: attempt.id, .success(winner)))
      } catch {
        await send(.healthResponse(attemptID: attempt.id, .failure(error)))
      }
    }
    return .merge(
      .cancel(id: CancelID.notification),
      .cancel(id: CancelID.home),
      .cancel(id: CancelID.diagnosis),
      health.cancellable(id: CancelID.health, cancelInFlight: true)
    )
  }
}

let serverNoLongerSavedMessage = "This server is no longer saved on this \(ThisDevice.name). Connect to it again to open the session."
let sessionNoLongerAvailableMessage = "It may have been deleted, or the server may be unavailable."

private var developmentServicePassword: String {
  #if DEBUG || PERF
  ProcessInfo.processInfo.environment["OPENCODE_PASSWORD"] ?? ""
  #else
  ""
  #endif
}
