import ComposableArchitecture
import Foundation

extension HomeFeature {
  /// Asks the user's own OpenCode to install the plugin; they review it before sending.
  static let notifyPluginSetUpPrompt = """
    Set up OpenCode iOS notifications on this server. Run `opencode plugin add \
    \(OpenCodeNotifyPluginStatus.packageEntry)`, which installs the plugin and adds it to my global OpenCode \
    config. If that command isn't available, add "\(OpenCodeNotifyPluginStatus.packageEntry)" to the "plugins" \
    array of ~/.config/opencode/opencode.json (or opencode.jsonc, whichever exists), keeping every other entry \
    and any comments. If the config lists "\(OpenCodeNotifyPluginStatus.legacyPackageEntry)", remove that entry. \
    Don't restart the server: OpenCode reloads config changes on its own. Then confirm a plugin with ID \
    "\(OpenCodeNotifyPluginStatus.pluginID)" is active (`opencode api get /api/plugin`). If it's listed but not \
    active, tell me why (the server log says) before changing anything else. Tell me if anything went wrong.
    """

  func reduceNotifications(into state: inout State, action: Action) -> Effect<Action> {
    switch action {
    case let .notificationPermissionLoaded(permission):
      let changed = state.notificationPermission != permission
      // Share credentials and the app badge belong to Home's cross-feature publication.
      let credentials = changed && state.hasConnected ? publishShareCredentials(state.server) : .none
      return .merge(credentials, changed && permission == .enabled ? publishAppBadge(state) : .none)

    case .notifyPluginSetUpTapped:
      // Try It's path: onto the new-session draft, keeping anything already typed there.
      return tryWhatsNew(.prompt(HomeFeature.notifyPluginSetUpPrompt), from: "notification-plugin-setup", &state)


    default:
      return .none
    }
  }

  /// Shows Catch Up's count on the icon, once it can be trusted.
  func publishAppBadge(_ state: State, ledger: AppBadgeLedger? = nil) -> Effect<Action> {
    guard let ledger = ledger ?? state.appBadgeLedger else { return .none }
    let appIconBadge = appIconBadge
    let persistenceID = state.server.persistenceID
    return .run { _ in await appIconBadge.publish(ledger, persistenceID) }
  }

  /// Cheap COW input key for In-App Notices `.onChange` so high-frequency
  /// transcript actions short-circuit by buffer pointer without building a
  /// 50–500 entry `[String: InAppNoticeSignal.Session]` dictionary on every action.
  struct InAppNoticeInput: Equatable {
    var mode: InAppNoticeMode
    var isLive: Bool
    var server: OpenCodeServer?
    var sessions: [OpenCodeSession]
    var activeSessionIDs: Set<String>
    var parents: State.ParentSources
    var attentionSessionIDs: Set<String>
    var sessionReadDates: [String: Date]
    var manuallyUnreadSessionKeys: Set<String>
    var mutedSessionKeys: Set<String>

    static let off = Self(
      mode: .off, isLive: false, server: nil, sessions: [], activeSessionIDs: [],
      parents: .empty, attentionSessionIDs: [],
      sessionReadDates: [:], manuallyUnreadSessionKeys: [], mutedSessionKeys: []
    )

    var signal: InAppNoticeSignal {
      guard mode != .off, isLive, let server else { return .none }
      let status = State.StatusSnapshot(
        serverID: server.persistenceID,
        showsActivity: true,
        busy: parents.busy(activeSessionIDs),
        attention: attentionSessionIDs,
        mutedKeys: mutedSessionKeys,
        manuallyUnreadKeys: manuallyUnreadSessionKeys,
        readDates: sessionReadDates
      )
      var signals: [String: InAppNoticeSignal.Session] = [:]
      signals.reserveCapacity(sessions.count)
      for session in sessions where session.parentID == nil && !status.isMuted(session.id) {
        let indicator = status.indicator(for: session)
        signals[session.id] = .init(
          title: session.title,
          needsInput: indicator == .attention,
          unread: indicator == .unread,
          idle: session.idleMilliseconds
        )
      }
      return InAppNoticeSignal(isLive: true, sessions: signals)
    }
  }

  /// Home's live state as In-App Notices reads it; nothing while it's off.
  func noticeInput(_ state: State) -> InAppNoticeInput {
    let mode = noticeMode(state)
    guard mode != .off else { return .off }
    let isLive = state.isConnected && state.hasConnected && state.snapshotLoaded && state.noticeReadiness == .settled
    guard isLive else {
      return InAppNoticeInput(
        mode: mode, isLive: false, server: state.server,
        sessions: [], activeSessionIDs: [], parents: .empty,
        attentionSessionIDs: [], sessionReadDates: [:], manuallyUnreadSessionKeys: [], mutedSessionKeys: []
      )
    }
    return InAppNoticeInput(
      mode: mode,
      isLive: true,
      server: state.server,
      sessions: state.sessions,
      activeSessionIDs: state.activeSessionIDs,
      parents: state.parentSources,
      attentionSessionIDs: state.attentionSessionIDs,
      sessionReadDates: state.sessionReadDates,
      manuallyUnreadSessionKeys: state.manuallyUnreadSessionKeys,
      mutedSessionKeys: state.mutedSessionKeys
    )
  }

  /// Off wherever the drawer button can't show the label.
  func noticeMode(_ state: State) -> InAppNoticeMode {
    inAppNoticeSettings.mode().effective(showsDrawerLabel: state.showsDrawerLabel)
  }

  /// Most a session's events are remembered for, so repeats stay quiet.
  static let noticedEventLimit = 200

  func inAppNoticeSignalChanged(from oldInput: InAppNoticeInput, to newInput: InAppNoticeInput, state: inout State) -> Effect<Action> {
    let mode = newInput.mode
    let old = oldInput.signal
    let new = newInput.signal
    // Turned off, or answered and read anywhere: what it named goes.
    var cleared = false
    if var notice = state.inAppNotice, mode == .off || new.isLive {
      notice.events.removeAll { mode == .off || !new.stillHolds($0) }
      if notice.events.isEmpty {
        state.inAppNotice = nil
        cleared = true
      } else {
        state.inAppNotice = notice
      }
    }
    if new.isLive {
      // A request answered may come back later as a new one.
      state.noticedEvents.removeAll { key in
        key.hasPrefix("input|") && new.sessions[String(key.dropFirst("input|".count))]?.needsInput != true
      }
    }

    let openIDs = state.openSessionIDs
    let canShow = state.canShowInAppNotice
    var fresh: [InAppNotice.Event] = []
    for (event, key) in InAppNoticeSignal.events(from: old, to: new) where !state.noticedEvents.contains(key) {
      // Passed over now (the drawer open, the session on screen) is passed
      // over for good: it never turns up late.
      state.noticedEvents.append(key)
      guard mode.shows(event.kind), !openIDs.contains(event.sessionID), canShow else { continue }
      fresh.append(event)
    }
    if state.noticedEvents.count > Self.noticedEventLimit {
      state.noticedEvents.removeFirst(state.noticedEvents.count - Self.noticedEventLimit)
    }
    // A new notice's timer replaces the old one in flight.
    guard !fresh.isEmpty else { return cleared ? .cancel(id: CancelID.inAppNotice) : .none }

    var notice = state.inAppNotice ?? {
      state.inAppNoticeGeneration += 1
      return InAppNotice(id: state.inAppNoticeGeneration, events: [])
    }()
    let added = notice.merge(fresh)
    state.inAppNotice = notice
    guard !added.isEmpty else { return .none }
    let urgent = added.contains { $0.kind == .needsInput }
    // A call has its own sounds.
    let inCall = state.sessionDetail?.voice.map { !$0.phase.isTerminal } ?? false
    // With several windows (Multiple Windows), only the one in use speaks up.
    if sceneWindow.isFront {
      if urgent, !inCall { haptics.play(.attention) }
      if !inCall, experimentalFeatures(.soundEffects) { soundEffects.play(urgent ? .needsInput : .replyDone) }
      accessibilityAnnouncer.announce(notice.announcement, urgent)
    }
    let id = notice.id, hold = notice.hold
    return .run { send in
      try await clock.sleep(for: hold)
      await send(.inAppNoticeExpired(id: id))
    }
    .cancellable(id: CancelID.inAppNotice, cancelInFlight: true)
  }
}
