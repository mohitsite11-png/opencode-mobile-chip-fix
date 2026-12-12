import ComposableArchitecture
import Foundation

/// The directory a call's delegator session lives in, read from the server.
nonisolated struct ClientToolsLocation: Equatable, Sendable {
  var sessionID: String
  var directory: String
}

extension AppFeature.State {
  /// The phone's tools' socket: Home's server, in the call's directory,
  /// from the call's start until it ends, foreground or not. Every tool
  /// refuses outside a live call, so an open session alone gets none.
  var clientToolsTarget: ClientToolsTarget? {
    // Keep the reply's socket through retargeting and until reply() completes.
    if voiceOpenSession.inFlight { return clientTools.target }
    let tools = offeredClientTools
    guard !tools.isEmpty, let home, let voice = home.sessionDetail?.voice, !voice.phase.isTerminal else { return nil }
    return ClientToolsTarget(server: home.server, directory: voice.target.directory, tools: tools)
  }

  /// The session a live call's delegator steers in another directory (the
  /// Automatic "Voice" session usually lives in the server's default one).
  /// The server lists client tools per location, so it gets its own socket.
  var voiceDelegatorSessionID: String? {
    guard !offeredClientTools.isEmpty else { return nil }
    return home?.sessionDetail?.voice?.sessionDelegatorElsewhereID
  }

  /// The second socket, while the delegator's session is known to live
  /// outside the call's directory; it closes with the call. It offers the
  /// same tools: the delegator is what plays audio on the call.
  var delegatorClientToolsTarget: ClientToolsTarget? {
    if voiceOpenSession.inFlight { return delegatorClientTools.target }
    guard let home, let id = voiceDelegatorSessionID, let location = voiceDelegatorLocation,
          location.sessionID == id, location.directory != clientToolsTarget?.directory
    else { return nil }
    return ClientToolsTarget(server: home.server, directory: location.directory, tools: offeredClientTools)
  }

  var offeredClientTools: Set<ClientTool> {
    var tools = clientTools.tools
    if let voice = home?.sessionDetail?.voice, voice.phase == .live, voice.usesSessionDelegator {
      tools.insert(.voiceOpenSession)
    }
    return tools
  }

  var openSessionEnvironment: VoiceOpenSessionFeature.Environment {
    let voice = home?.sessionDetail?.voice
    let slot: ClientToolsFeature.State? = if let elsewhere = voice?.sessionDelegatorElsewhereID {
      voiceDelegatorLocation?.sessionID == elsewhere
        ? (voiceDelegatorLocation?.directory == clientTools.target?.directory ? clientTools : delegatorClientTools)
        : nil
    } else { clientTools }
    return .init(screen: .init(
      sessionID: home?.topDetail?.session?.id,
      visible: clientToolScreenBlock(includingRequestDock: false) == nil,
      live: voice?.phase == .live
    ), foreground: isInForeground,
      attached: slot?.status == .attached && slot?.connection != nil && slot?.target?.tools.contains(.voiceOpenSession) == true,
      navigation: home.map { .init(rootGeneration: $0.detailGeneration,
        stack: [$0.sessionDetail?.navigationID].compactMap { $0 } + $0.subagentStack.map(\.navigationID),
        sessionID: $0.topDetail?.session?.id, browserID: $0.topDetail?.browser.pageID, catchUp: $0.catchUp != nil,
        settings: $0.isSettingsShown, whatsNew: $0.whatsNew.isPresented, deletion: $0.pendingDeletion?.id,
        presentations: ([$0.sessionDetail].compactMap { $0 } + Array($0.subagentStack)).map {
          .init(picker: $0.activePicker?.rawValue, folder: $0.folderBrowser != nil, shell: $0.shellOutput?.id)
        }) }, callID: voice?.callLogID)
  }

  /// Why a screen request can't be put to the person now, or nil when its
  /// card would show above the call's composer. A card nobody can see is
  /// refused at once rather than left to time out.
  var screenRequestRefusal: String? {
    typealias Refusal = VoiceScreenRequestFeature.Refusal
    return switch clientToolCardBlock {
    case .noCall: Refusal.noCall
    case .background: Refusal.background
    case .covered: Refusal.covered
    // Its own card refuses a second request itself; the other's here.
    case nil: home?.sessionDetail?.voice?.openLink.pending != nil ? Refusal.otherRequest : nil
    }
  }

  /// Why a link can't be put to the person now, or nil when its card would
  /// show above the call's composer. iOS opens nothing from the background,
  /// so a locked or backgrounded phone refuses at once.
  var openLinkRefusal: String? {
    typealias Refusal = VoiceOpenLinkFeature.Refusal
    return switch clientToolCardBlock {
    case .noCall: Refusal.noCall
    case .background: Refusal.background
    case .covered: Refusal.covered
    case nil:
      // Nor while a shared screen is being captured: the card would be in it.
      home?.sessionDetail?.voice.map { $0.screenRequest.pending != nil || $0.screenRequest.capturing != nil } == true
        ? Refusal.busy : nil
    }
  }

  private enum ClientToolCardBlock { case noCall, background, covered }

  /// What stops a client tool's card showing above the call's composer.
  private var clientToolCardBlock: ClientToolCardBlock? {
    clientToolScreenBlock(includingRequestDock: true)
  }

  /// The dock is part of the session, but covers the slot for consent cards.
  private func clientToolScreenBlock(includingRequestDock: Bool) -> ClientToolCardBlock? {
    guard let home, let detail = home.sessionDetail, let voice = detail.voice, voice.phase == .live else {
      return .noCall
    }
    guard isInForeground else { return .background }
    // Not `presentsOverHome`: a pushed subagent shows the call's card too.
    let coversHome = home.catchUp != nil || home.isSettingsShown || home.whatsNew.isPresented
      || home.onboardingPlayground != nil || home.welcome != nil || home.pendingDeletion != nil
      || home.isDrawerOpen
    // Not `presentsOverSession`: the call itself counts there.
    let top = home.topDetail ?? detail
    let stack = [detail] + Array(home.subagentStack)
    let coversSession = stack.contains { $0.activePicker != nil || $0.folderBrowser != nil || $0.shellOutput != nil }
      || top.browser.isOpen || (includingRequestDock && top.requestDock.isAnswering)
    guard !presentsOverApp, !coversHome, !coversSession else { return .covered }
    return nil
  }
}

extension AppFeature {
  /// The phone's tools around Home: the socket follows
  /// `clientToolsTarget` (watched over Home and the foreground switch, which
  /// move it), a second follows `delegatorClientToolsTarget`, and a tool call
  /// on either goes to the call on screen, or is refused when there's none.
  func sharingScreenWithAgents<Base: Reducer<State, Action>>(_ base: Base) -> some Reducer<State, Action> {
    CombineReducers {
      // A lookup can arrive before a queued observation action. Always give
      // the coordinator the current screen before it handles that lookup.
      Reduce { state, action in
        let startsOpen: Bool = switch action {
        case .voiceOpenSession(.requested), .voiceOpenSession(.fallback): true
        default: false
        }
        if startsOpen || state.voiceOpenSession.inFlight {
          state.voiceOpenSession.observe(state.openSessionEnvironment)
        }
        let operation = state.voiceOpenSession.active
        let requestedID: String? = if case let .home(.sessionDetail(.presented(.delegate(.openSession(_, id))))) = action { id } else { nil }
        let permitted = operation?.authorized == true
          && operation?.id == requestedID
          && operation?.generation == state.voiceOpenSession.generation
          && state.openSessionEnvironment.screen.live && state.isInForeground ? operation?.id : nil
        // Nearly always nil already: an unguarded write notified Home's
        // observers on every action.
        if state.home?.voiceNavigationToolID != permitted { state.home?.voiceNavigationToolID = permitted }
        return .none
      }
      Scope(state: \.clientTools, action: \.clientTools) { ClientToolsFeature() }
      Scope(state: \.delegatorClientTools, action: \.delegatorClientTools) { ClientToolsFeature() }
      Scope(state: \.voiceOpenSession, action: \.voiceOpenSession) { VoiceOpenSessionFeature() }
      base
      Reduce { state, action in
        if state.voiceOpenSession.inFlight {
          state.voiceOpenSession.observe(state.openSessionEnvironment)
        }
        switch action {
        case let .voiceOpenSession(.delegate(id, session)):
          guard let active = state.voiceOpenSession.active, active.id == id,
                active.stage == .navigating, active.generation == state.voiceOpenSession.generation,
                state.openSessionEnvironment.screen.live, state.isInForeground
          else { return .send(.voiceOpenSession(.environmentChanged)) }
          state.voiceOpenSession.active?.authorized = true
          return .send(.home(.sessionDetail(.presented(.delegate(.openSession(session, toolID: id))))))
        case let .home(.sessionDetail(.presented(.delegate(.openSession(_, toolID))))):
          guard let toolID, state.home?.voiceNavigationToolID == toolID,
                state.voiceOpenSession.active?.id == toolID else { return .none }
          state.voiceOpenSession.active?.committed = true
          let generation = state.voiceOpenSession.generation
          state.voiceOpenSession.active?.generation = generation
          return .send(.voiceOpenSession(.environmentChanged))
        case let .home(.sessionDetail(.presented(.voice(.presented(.delegate(.openSessionRequested(id, targetID))))))):
          guard let server = state.home?.server else { return .none }
          return .send(.voiceOpenSession(.fallback(toolID: id, targetID: targetID, server: server)))
        case let .clientTools(.delegate(delegate)):
          return Self.route(delegate, state: state) { .clientTools(.refuse($0, $1)) }
        case let .delegatorClientTools(.delegate(delegate)):
          return Self.route(delegate, state: state) { .delegatorClientTools(.refuse($0, $1)) }
        case let .voiceDelegatorLocated(location):
          guard location.sessionID == state.voiceDelegatorSessionID else { return .none }
          state.voiceDelegatorLocation = location
          return .none
        default:
          return .none
        }
      }
    }
    .onChange(of: \.voiceOpenSession.observation) { _, state in
      guard state.voiceOpenSession.active != nil else { return .none }
      return .send(.voiceOpenSession(.environmentChanged))
    }
    .onChange(of: \.clientToolsTarget) { _, state in
      .send(.clientTools(.targetChanged(state.clientToolsTarget)))
    }
    .onChange(of: \.voiceDelegatorSessionID) { _, state in
      locateVoiceDelegator(&state)
    }
    .onChange(of: \.delegatorClientToolsTarget) { _, state in
      .send(.delegatorClientTools(.targetChanged(state.delegatorClientToolsTarget)))
    }
  }

  private static func route(
    _ delegate: ClientToolsFeature.Action.Delegate,
    state: State,
    refuse: (ClientToolCall, String) -> Action
  ) -> Effect<Action> {
    switch delegate {
    case let .disconnected(connection):
      guard state.home?.sessionDetail?.voice != nil else { return .none }
      return .concatenate(
        state.voiceOpenSession.inFlight ? .send(.voiceOpenSession(.connectionClosed(connection))) : .none,
        .send(.home(.sessionDetail(.presented(.voice(.presented(.screenRequest(.connectionClosed(connection)))))))),
        .send(.home(.sessionDetail(.presented(.voice(.presented(.openLink(.connectionClosed(connection))))))))
      )
    case let .toolCalled(call):
      let isLive = state.home?.sessionDetail?.voice?.phase == .live
      switch call.tool {
      case .voiceOpenSession:
        guard let home = state.home else { return .send(.voiceOpenSession(.refused(call, "call_ended"))) }
        return .send(.voiceOpenSession(.requested(call, home.server)))
#if !APP_STORE
      case .voiceRequestScreen:
        if let refusal = state.screenRequestRefusal {
          return .send(refuse(call, refusal))
        }
        return .send(.home(.sessionDetail(.presented(.voice(.presented(.screenRequest(.requested(call))))))))
#endif
      case .voiceOpenURL:
        // A bad link is refused for what it is, wherever the person is.
        if case let .failure(failure) = VoiceOpenLinkFeature.link(for: call) {
          return .send(refuse(call, failure.message))
        }
        if let refusal = state.openLinkRefusal {
          return .send(refuse(call, refusal))
        }
        return .send(.home(.sessionDetail(.presented(.voice(.presented(.openLink(.requested(call))))))))
      // Not refused in the background or under a sheet like a screen
      // request: nothing waits on the person, and music on a call with the
      // phone locked is normal.
      case .voicePlayAudio:
        guard isLive else { return .send(refuse(call, CallAudioFailure.noCall.message)) }
        return .send(.home(.sessionDetail(.presented(.voice(.presented(.callAudio(.playRequested(call))))))))
      case .voiceAudioControl:
        guard isLive else { return .send(refuse(call, CallAudioFailure.noCall.message)) }
        return .send(.home(.sessionDetail(.presented(.voice(.presented(.callAudio(.controlRequested(call))))))))
      }
    }
  }

  /// Reads where the delegator's session lives (one GET per session per
  /// call); its socket opens once the answer comes.
  private func locateVoiceDelegator(_ state: inout State) -> Effect<Action> {
    guard let id = state.voiceDelegatorSessionID, let server = state.home?.server else {
      state.voiceDelegatorLocation = nil
      return .cancel(id: ClientToolsLocateID.locate)
    }
    guard state.voiceDelegatorLocation?.sessionID != id else { return .none }
    let openCodeClient = openCodeClient
    return .run { send in
      do throws(OpenCodeClientError) {
        let session = try await openCodeClient.getSession(server, id)
        await send(.voiceDelegatorLocated(ClientToolsLocation(sessionID: id, directory: session.directory)))
      } catch {
        AppLog.network.notice("client tools (delegator): couldn't read its session (\(error.logSummary))")
      }
    }
    .cancellable(id: ClientToolsLocateID.locate, cancelInFlight: true)
  }
}

private nonisolated enum ClientToolsLocateID { case locate }
