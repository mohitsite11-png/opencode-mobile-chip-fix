import ComposableArchitecture
import Foundation

extension VoiceFeature.State {
  mutating func setActiveRoute(
    _ route: VoiceRoute,
    usesDelegator: Bool,
    usesSessionDelegator: Bool = false
  ) {
    activeRoute = route
    self.usesDelegator = usesDelegator
    self.usesSessionDelegator = usesSessionDelegator
  }
}

/// Starting a call on its route: Server Voice's probe, the phone key's
/// preflight, then the session.
extension VoiceFeature {
  func startCall(_ state: inout State) -> Effect<Action> {
    let target = state.target
    let selectedEngine = state.resolvedEngine
    let openAIKey = state.callAPIKey(for: .gptLive)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let xaiKey = state.callAPIKey(for: .grok)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if state.voiceServer == .connected {
      state.$voiceServer.withLock { $0 = $0.pinningConnected(to: target.server) }
    }
    let saved = Self.savedServers
    let (broker, readiness) = VoiceBroker.resolve(
      choice: state.voiceServer, provider: state.serverVoiceProvider,
      connected: target.server, saved: saved,
      answers: state.voiceModelsByServer, support: state.serverVoiceSupportByServer,
      hasOpenAIKey: !openAIKey.isEmpty, engine: selectedEngine
    )
    let serverVoiceEnabled = broker.isEnabled
    // Only the broker moves; the call's session, context and tools stay on its own server.
    let brokerServer = broker.server ?? target.server
    if serverVoiceEnabled, brokerServer.persistenceID != state.supportServer.persistenceID {
      // What the call knew of another server's support says nothing of this one's.
      state.serverVoiceBroker = brokerServer.persistenceID == target.server.persistenceID ? nil : brokerServer
      state.serverVoiceSupport = .unknown
    }
    let previousSupport = state.serverVoiceSupport
    let previousCached = state.serverVoiceSupportByServer[brokerServer.persistenceID]
    let initialSupport = previousSupport != .unknown
      ? previousSupport
      : (previousCached ?? .unknown)
    // Unknown isn't “no key”: a broker that hasn't said what it holds (since
    // launch or its last reconnect, or it didn't answer) is asked once first.
    let modelsServer = brokerServer
    let asksModels = serverVoiceEnabled && selectedEngine != .grok
      && [nil, .noAnswer].contains(state.voiceModelsByServer[modelsServer.persistenceID])
    let modelsEpoch = VoiceModelsCache.epoch(of: modelsServer.persistenceID)
    let resolve: @Sendable (VoiceBroker, ServerVoiceSupport) -> VoiceRoute = { broker, support in
      broker.route(engine: selectedEngine, support: support, hasOpenAIKey: !openAIKey.isEmpty, hasXAIKey: !xaiKey.isEmpty)
    }
    /// Automatic, once `server` turns out to have no voice routes: the next
    /// provider that can place the call. A pick never moves.
    let movedOn: @Sendable (OpenCodeServer, VoiceReadiness) -> VoiceBroker? = { server, readiness in
      guard broker.isAutomatic else { return nil }
      var readiness = readiness
      readiness.support[server.persistenceID] = .unsupported
      return VoiceBroker(choice: .automatic, connected: target.server, saved: saved, readiness: readiness)
    }
    /// Automatic, once its server's models list no key for the call: the
    /// next provider that can. A pick never moves.
    let repicked: @Sendable (VoiceReadiness) -> VoiceBroker? = { readiness in
      guard broker.isAutomatic else { return nil }
      return VoiceBroker(choice: .automatic, connected: target.server, saved: saved, readiness: readiness)
    }
    let place: @Sendable (VoiceBroker, VoiceReadiness) -> VoiceCallPlace? = { broker, readiness in
      guard let server = broker.server, selectedEngine != .grok else { return nil }
      return VoiceCallPlace(name: server.friendlyName, brand: readiness.brand(of: server, provider: broker.provider))
    }
    let route = resolve(broker, initialSupport)
    state.diagnosesFailure = selectedEngine != .grok
    state.callPlace = nil
    let shouldProbe = serverVoiceEnabled && selectedEngine != .grok && initialSupport != .supported
    if case let .unavailable(reason) = route, !shouldProbe {
      state.setActiveRoute(route, usesDelegator: false)
      state.callPlace = place(broker, readiness)
      state.phase = .failed(reason.message)
      return .none
    }
#if APP_STORE
    // Before a provider first hears the microphone, the person says it may.
    if !VoiceAIConsent.isGiven(broker.provider) {
      state.pendingAIConsent = broker.provider
      return .none
    }
#endif
    let key = selectedEngine == .grok ? xaiKey : openAIKey
    haptics.voice(.callStarted)
    state.callLogID = voiceCallLog.recorder == nil ? nil : uuid()
    state.phase = .connecting
    AppLog.voice.notice("Call starting")
    // Every call opens a fresh, unmuted microphone.
    state.isMuted = false
    state.isAudioInterrupted = false
    state.isReconnecting = false
    state.isAssistantSpeaking = false
    state.connectedAt = nil
    state.callNote = nil
    state.clearLiveReply()
    state.adoptedDraftSessionID = nil
    // A new call explains itself to each session again.
    state.handoffs = [:]
    state.sessionDelegator.resetForCallStart()
    // What this conversation said so far is an earlier call's now.
    state.previousCallTail = state.tail.lines
    // Call Memory: what this call knows of earlier ones, fixed for the call.
    state.callMemory = experimentalFeatures(.voiceCallMemory)
      ? VoiceCallMemory.recall(records: state.transcripts, serverID: target.server.id, key: state.transcriptKey, now: now)
      : nil
    state.visitedSessionIDs = []
    state.lastMove = nil
    // What the user said about looking held for that call only: a new call
    // assumes they aren't looking.
    state.userLooking = false
    state.startedTarget = target
    state.startedViewing = state.viewing
    let delegatorEnabled = voiceDelegator.isEnabled && key != "lab"
    let sessionDelegatorEligible = experimentalFeatures(.voiceSessionDelegator)
      && state.voiceDelegatorChoice.usesOpenCodeSession
      && key != "lab"
    let usesSessionDelegatorForRoute: @Sendable (VoiceRoute) -> Bool = { resolvedRoute in
      sessionDelegatorEligible && resolvedRoute.engine == .gptLive
    }
    let usesBuiltInDelegatorForRoute: @Sendable (VoiceRoute) -> Bool = { resolvedRoute in
      !usesSessionDelegatorForRoute(resolvedRoute) && resolvedRoute.engine == .gptLive && delegatorEnabled
    }
    state.setActiveRoute(
      route,
      usesDelegator: usesBuiltInDelegatorForRoute(route),
      usesSessionDelegator: usesSessionDelegatorForRoute(route)
    )
    state.callPlace = route.isServer ? place(broker, readiness) : nil
    let initialPlace = state.callPlace
    let voice = state.callVoice.resolved(for: selectedEngine)
    state.activeVoice = voice
    // On Server Voice with Built-in, OpenAI runs the delegator on the server's
    // key (Responses delegation); with OpenCode Session or a phone key, the
    // phone runs client delegation.
    state.delegatorResponseID = nil
    let context = state.instructionsContext
    let responsesDelegation: LiveDelegation? = selectedEngine == .gptLive && key != "lab"
      ? .responses(VoiceDelegator.responsesDelegation(context: delegatorContext(state, otherRequests: 0)))
      : nil
    state.atEarBox.current = state.isAtEar
    let atEarBox = state.atEarBox
    // A key Settings already verified for this model skips the preflight
    // (a ~0.7 s round trip, measured); a new one is still checked first.
    let verified = !key.isEmpty && state.verifiedKeyFingerprint == VoiceKeyFingerprint.make(key: key, model: selectedEngine.modelID)
    let startsAtEar = state.isAtEar
    return .run { send in
      // The call's audio starts with the tap, alongside the probe, the
      // preflight, and the context below; the call adopts it once set up.
      let preparedAudio = await voiceAudio.prepare(startsAtEar)
      var context = context
      var route = route
      var brokerServer = brokerServer
      var readiness = readiness
      async let modelsAnswer: ServerVoiceModelsAnswer? = asksModels
        ? (await serverVoice.models(modelsServer)).map(ServerVoiceModelsAnswer.listed) ?? .noAnswer
        : nil
      /// Moves the call to `next`, another ready server.
      func follow(_ next: VoiceBroker, to nextServer: OpenCodeServer) async {
        brokerServer = nextServer
        route = resolve(next, readiness.support[nextServer.persistenceID] ?? .unknown)
        await send(.callBrokerMoved(nextServer.persistenceID == target.server.persistenceID ? nil : nextServer, place(next, readiness)))
      }
      /// Automatic moves on from a server without the voice routes: to the
      /// next ready server, else the phone's key.
      func moveOn(from server: OpenCodeServer) async {
        guard let next = movedOn(server, readiness), next.isEnabled, let nextServer = next.server,
          nextServer.persistenceID != server.persistenceID
        else {
          // This iPhone's key, else nothing can: the server's own failure says why.
          route = resolve(broker, .unsupported)
          if case .phoneKey = route {
            await send(.callPlaceChanged(nil))
          } else {
            route = .unavailable(.serverUnsupported)
          }
          return
        }
        await follow(next, to: nextServer)
      }
      /// Ends a start that never reached the session.
      func fail(_ message: String) async {
        await voiceAudio.discardPrepared(preparedAudio)
        if !Task.isCancelled { await haptics.cancelPendingVoiceStart() }
        await send(.callEnded(errorMessage: message))
      }
      if shouldProbe {
        let probed = await serverVoice.checkSupport(brokerServer)
        guard !Task.isCancelled else {
          await voiceAudio.discardPrepared(preparedAudio)
          return
        }
        if (probed == .supported || probed == .unsupported),
           (previousSupport != probed || previousCached != probed) {
          await send(.serverVoiceSupportUpdated(probed))
        }
        route = resolve(broker, probed)
        if probed == .unsupported, broker.isAutomatic { await moveOn(from: brokerServer) }
        let useBuiltIn = usesBuiltInDelegatorForRoute(route)
        let useSession = usesSessionDelegatorForRoute(route)
        await send(.callRouteResolved(route, usesDelegator: useBuiltIn, usesSessionDelegator: useSession))
        context.managesSessions = useBuiltIn || useSession
      }
      // Asked only while the call still goes through that server (a probe
      // may have moved it on).
      if route.isServer, brokerServer.persistenceID == modelsServer.persistenceID, let answer = await modelsAnswer {
        guard !Task.isCancelled else {
          await voiceAudio.discardPrepared(preparedAudio)
          return
        }
        await send(.callModelsLoaded(serverID: modelsServer.persistenceID, asked: modelsEpoch, answer))
        readiness.answers[modelsServer.persistenceID] = answer
        let known = readiness.state(of: modelsServer, provider: broker.provider)
        switch known {
        case .noKey:
          // Only a list that names the call's model without a key says so.
          // Automatic moves on as it would have, had it known.
          guard let next = repicked(readiness),
            next.server?.persistenceID != modelsServer.persistenceID
          else {
            AppLog.voice.notice("Server voice models: no key; call not started")
            await fail(ServerVoiceError.missingKeyNotice)
            return
          }
          if let nextServer = next.server {
            await follow(next, to: nextServer)
          } else {
            route = next.route(engine: selectedEngine, support: .unknown, hasOpenAIKey: !openAIKey.isEmpty, hasXAIKey: !xaiKey.isEmpty)
            await send(.callPlaceChanged(nil))
          }
          let useBuiltIn = usesBuiltInDelegatorForRoute(route)
          let useSession = usesSessionDelegatorForRoute(route)
          await send(.callRouteResolved(route, usesDelegator: useBuiltIn, usesSessionDelegator: useSession))
          context.managesSessions = useBuiltIn || useSession
        case .offline:
          // No answer (slow, an error, a body it can't read) says nothing of
          // its keys: the session is tried as before the call asked, and its
          // own failure, if any, says why.
          AppLog.voice.notice("Server voice models: no answer; trying the session")
        case .ready, .unknown, .needsUpdate:
          // Now that its models are known, the tile shows who runs the call.
          let knownPlace = place(broker, readiness)
          if knownPlace != initialPlace { await send(.callPlaceChanged(knownPlace)) }
        }
      }

      @Sendable func startWithPhoneKey(_ context: VoiceInstructions.Context) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
#if APP_STORE
        // No phone-key calls in the App Store build: only Server Voice places them.
        throw RealtimePreflightError.service(VoiceRoute.Reason.missingPhoneKey(selectedEngine).message)
#else
        guard !key.isEmpty else {
          throw RealtimePreflightError.service(VoiceRoute.Reason.missingPhoneKey(selectedEngine).message)
        }
        if !verified {
          try await realtimePreflight.verify(key, selectedEngine.modelID)
        }
        try Task.checkCancellation()
        let phoneRoute = VoiceRoute.phoneKey(selectedEngine)
        let config = phoneRoute.sessionConfig(
          voice: voice, context: context, isAtEar: atEarBox.current, server: target.server,
          unboundSpeechUsesInstructions: usesSessionDelegatorForRoute(phoneRoute)
        )
        return try await voiceCall.start(key, config)
#endif
      }

      @Sendable func startOnServer(
        route: VoiceRoute,
        brokerServer: OpenCodeServer,
        readiness: VoiceReadiness,
        context: inout VoiceInstructions.Context
      ) async throws -> AsyncThrowingStream<VoiceCallEvent, any Error> {
        let useSession = usesSessionDelegatorForRoute(route)
        let delegation: LiveDelegation = (!useSession && usesBuiltInDelegatorForRoute(route))
          ? (responsesDelegation ?? .client)
          : .client
        let config = route.sessionConfig(
          voice: voice, context: context, isAtEar: atEarBox.current,
          server: brokerServer, delegation: delegation,
          unboundSpeechUsesInstructions: useSession
        )
        do {
          return try await voiceCall.start("", config)
        } catch {
          try Task.checkCancellation()
          if error is CancellationError { throw error }
          let hostedByOpenCode = readiness.brand(of: brokerServer, provider: route.provider) == .openCode
          guard useSession,
                route == .server(.openAI(.gptLive)),
                let fallbackDelegation = responsesDelegation,
                Self.shouldFallBackFromClientDelegation(error, hostedByOpenCode: hostedByOpenCode)
          else { throw error }
          AppLog.voice.notice("Server voice rejected client delegation; falling back to built-in delegator for this call")
          await send(
            .callRouteResolved(
              route,
              usesDelegator: true,
              usesSessionDelegator: false,
              note: Self.builtInFallbackNote
            )
          )
          context.managesSessions = true
          let fallbackConfig = route.sessionConfig(
            voice: voice, context: context, isAtEar: atEarBox.current,
            server: brokerServer, delegation: fallbackDelegation,
            unboundSpeechUsesInstructions: false
          )
          return try await voiceCall.start("", fallbackConfig)
        }
      }

      // In parallel when using a phone key: the preflight, and the session's
      // recent messages, which wait at most 0.6 s rather than hold the call back.
      let needsPreflight = route == .phoneKey(selectedEngine) && !verified
      async let preflight: (any Error)? = needsPreflight ? {
        do { try await realtimePreflight.verify(key, selectedEngine.modelID); return nil } catch { return error }
      }() : nil
      context.recentMessages = await fetchRecentMessages(for: target)
      let events: AsyncThrowingStream<VoiceCallEvent, any Error>
      do {
        try Task.checkCancellation()
        switch route {
        case .server:
          do {
            events = try await startOnServer(route: route, brokerServer: brokerServer, readiness: readiness, context: &context)
          } catch {
            guard route.provider == .openAI, broker.isAutomatic,
              error.localizedDescription == ServerVoiceError.unsupportedServerNotice
            else { throw error }
            await send(.serverVoiceSupportUpdated(.unsupported))
            await moveOn(from: brokerServer)
            let useBuiltIn = usesBuiltInDelegatorForRoute(route)
            let useSession = usesSessionDelegatorForRoute(route)
            await send(.callRouteResolved(route, usesDelegator: useBuiltIn, usesSessionDelegator: useSession))
            context.managesSessions = useBuiltIn || useSession
            switch route {
            case .server:
              events = try await startOnServer(route: route, brokerServer: brokerServer, readiness: readiness, context: &context)
            case .phoneKey:
              events = try await startWithPhoneKey(context)
            case let .unavailable(reason):
              throw RealtimePreflightError.service(reason.message)
            }
          }
        case .phoneKey:
          if let error = await preflight { throw error }
          try Task.checkCancellation()
          let config = route.sessionConfig(
            voice: voice, context: context, isAtEar: atEarBox.current, server: target.server,
            unboundSpeechUsesInstructions: usesSessionDelegatorForRoute(route)
          )
          events = try await voiceCall.start(key, config)
        case let .unavailable(reason):
          throw RealtimePreflightError.service(reason.message)
        }
      } catch {
        await voiceAudio.discardPrepared(preparedAudio)
        // Cancelled by a hang-up, which ends it, or by a newer start whose tap must stay.
        if !Task.isCancelled { await haptics.cancelPendingVoiceStart() }
        await send(.callEnded(errorMessage: error.localizedDescription))
        return
      }
      // Adopted by the call; anything left wasn't (a scripted call).
      await voiceAudio.discardPrepared(preparedAudio)
      do {
        for try await event in events {
          await send(.callEvent(event))
        }
        await send(.callEnded(errorMessage: nil))
      } catch RealtimeClientError.dropped {
        await send(.callDropped)
      } catch {
        await send(.callEnded(errorMessage: error.localizedDescription))
      }
    }
    .cancellable(id: CancelID.call, cancelInFlight: true)
  }

  /// Call Memory: a GPT-Live call back soon after the last call opens by
  /// saying where it left off. Only on the first connect, never a reconnect.
  func callMemoryOpening(_ state: State) -> Effect<Action> {
    guard state.activeEngine == .gptLive, let notice = VoiceCallMemory.openingNotice(state.callMemory) else { return .none }
    return .run { _ in await voiceCall.announce(notice) }
  }

  /// Whether a failed Server Voice GPT-Live start with `delegation: .client`
  /// was rejected for client delegation (such as an OpenCode Console proxy that
  /// only accepts `responses` delegation) rather than an auth, billing, missing
  /// key, or network failure.
  nonisolated static func shouldFallBackFromClientDelegation(
    _ error: any Error,
    hostedByOpenCode: Bool
  ) -> Bool {
    if error is CancellationError { return false }
    if (error as NSError).domain == NSURLErrorDomain { return false }
    let message = error.localizedDescription
    if message == ServerVoiceError.unsupportedServerNotice { return false }
    if message.localizedCaseInsensitiveContains("delegation") {
      return true
    }
    guard hostedByOpenCode else { return false }
    let nonSchemaTokens = [
      "api key", "401", "402", "403", "429", "503",
      "unauthorized", "forbidden", "rate limit", "quota", "billing", "credit",
      "offline", "timed out", "network connection",
    ]
    for token in nonSchemaTokens where message.localizedCaseInsensitiveContains(token) {
      return false
    }
    let schemaTokens = [
      "invalid", "unsupported", "unrecognized", "validation",
      "schema", "bad request", "unprocessable", "http 400", "http 422",
    ]
    return schemaTokens.contains { message.localizedCaseInsensitiveContains($0) }
  }
}
