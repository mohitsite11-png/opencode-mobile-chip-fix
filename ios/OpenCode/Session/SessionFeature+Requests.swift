import ComposableArchitecture
import Foundation

/// A permission or form awaiting an answer from some session.
nonisolated protocol PendingRequest: Equatable {
  var id: String { get }
  var sessionID: String { get }
}

extension OpenCodePermissionRequest: PendingRequest {}
extension OpenCodeFormRequest: PendingRequest {}

extension SessionFeature {

  /// Pending requests.
  func reduceRequests(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .pendingRequestsResponse(sessionID, .success(requests)):
      guard state.session?.id == sessionID else { return .none }
      state.requestLoadAttempt = nil
      state.requestFailureAwaitingReconnect = false
      let oldIDs = Set(state.reviewRequestIDs)
      let docked = state.dockRequestID
      let completedIDs = state.completedRequestIDs
      // A request whose error shows stays, a settled one included, until ×.
      let protectedIDs = state.respondingRequestIDs.union(state.requestErrors.keys)
      let coveredOwners = Set(state.familySessions.map(\.id)).union(["global"])
      func reconcile<Request: PendingRequest>(_ fetched: [Request], into requests: inout [Request]) {
        let fetched = fetched.filter { !completedIDs.contains($0.id) }
        let reconciled = fetched + requests.filter { previous in
          (protectedIDs.contains(previous.id) || !coveredOwners.contains(previous.sessionID))
            && !fetched.contains(where: { $0.id == previous.id })
        }
        if requests != reconciled { requests = reconciled }
      }
      reconcile(requests.permissions, into: &state.permissionRequests)
      reconcile(requests.forms, into: &state.formRequests)
      state.requestLoadError = nil
      restorePersistedAnswers(&state)
      for form in state.formRequests where state.formAnswers[form.id] == nil {
        state.formAnswers[form.id] = form.defaultAnswers
      }
      // Answered elsewhere or interrupted: the dock moves on.
      state.pruneRequests(keepingSelection: state.respondingRequestIDs)
      let liveReviewIDs = Set(state.reviewRequestIDs)
      // What's docked stays until it's answered or the reader picks
      // another; newer requests queue behind it.
      if let docked, liveReviewIDs.contains(docked), state.dockRequestID != docked {
        state.selectedRequestID = docked
      }
      // Requests dock in the composer's place; nothing opens on its own.
      // A catch-up card's waiting requests were already there.
      let announcesArrivals = state.readsOnView || state.hasLoadedPendingRequests
      if !state.readsOnView { state.hasLoadedPendingRequests = true }
      let arrivedLive = state.requestArrivalsAreLive
      if !arrivedLive { state.requestArrivalsAreLive = true }
      // A call's bar takes the dock's place and has its own cues.
      if announcesArrivals, !state.callOwnsAudio, !state.isCovered, sceneWindow.isFront, !liveReviewIDs.subtracting(oldIDs).isEmpty {
        haptics.play(.attention)
        // Never for what was already waiting when the screen opened or reconnected.
        if arrivedLive, experimentalFeatures(.soundEffects) { soundEffects.play(.needsInput) }
      }
      return .none

    case let .pendingRequestsResponse(sessionID, .failure(error)):
      guard state.session?.id == sessionID else { return .none }
      let attempt = state.requestLoadAttempt
      state.requestLoadAttempt = nil
      guard state.requestsConnectionIsAvailable else { return .none }
      switch attempt {
      case .initial:
        // A first failure while connected may be a warm-up hiccup. Retry once
        // before treating it as settled; a reconnect also retries (below).
        state.requestFailureAwaitingReconnect = true
        guard sessionTimers.requestRetry else { return .none }
        return .run { send in
          try await clock.sleep(for: .seconds(2))
          await send(.requestsAutoRetry)
        }
        .cancellable(id: CancelID.requestsRetry, cancelInFlight: true)
      case .reconnect, .manual:
        state.requestFailureAwaitingReconnect = true
        state.requestLoadError = error.message
      case nil:
        // Periodic projection failures stay quiet. Keep a previously settled
        // failure visible until a successful authoritative snapshot lands.
        break
      }
      return .none

    case let .requestsConnectionChanged(isAvailable):
      // A catalogue failure can land after SSE connected. Even a repeated
      // healthy snapshot earns one retry; the loading guard coalesces it.
      let models = isAvailable && state.modelsLoadError != nil ? loadModelsIfNeeded(&state) : .none
      guard state.requestsConnectionIsAvailable != isAvailable else { return models }
      state.requestsConnectionIsAvailable = isAvailable
      state.streamIsHealthy = isAvailable && state.streamIsHealthy
      state.requestLoadError = nil
      if !isAvailable {
        state.requestLoadAttempt = nil
        state.requestArrivalsAreLive = false
        state.requestFailureAwaitingReconnect = true
        state.pendingWorkPollSeconds = nil
        // This read may predate the gap (including a local buffer overflow).
        // Do not let reconnect join it or replay its pre-gap deltas over REST.
        state.liveText.removeAll(keepingCapacity: true)
        let abandon = abandonRefresh(&state)
        // Nothing here asks a server that isn't answering: retrying reads
        // into a dead route can stall a VPN tunnel (tailscale/tailscale#21773).
        // Home's connection loop finds it again, and the reconnect re-reads.
        return .merge(abandon, quietServerPolling(&state))
      }
      let attempt: State.RequestLoadAttempt = state.requestFailureAwaitingReconnect ? .reconnect : .initial
      // Whatever failed for lack of a server gets one quiet second chance
      // now that Home has heard from it again.
      var recovery: [Effect<Action>] = []
      if state.earlierHistoryRetriesOnReconnect {
        state.earlierHistoryRetriesOnReconnect = false
        recovery.append(.send(.showEarlierTapped))
      }
      if state.loadError != nil, state.items.isEmpty, state.session != nil {
        state.loadError = nil
        state.isLoading = true
        recovery.append(.send(.refreshRequested(.reconnect)))
      }
      return .merge([models, startPendingWork(&state, attempt: attempt), watchdog(&state)] + recovery)

    case .requestDock(.reviewRequestSelected),
         .requestDock(.questionPageChanged),
         .requestDock(.collapseChanged),
         .requestDock(.formValueChanged):
      return .none

    case let .requestDock(.sheetTapped(id)):
      guard state.formRequests.contains(where: { $0.id == id }) else { return .none }
      state.selectedRequestID = id
      state.activePicker = .requests
      return .none

    case .requestDock(.refreshTapped):
      state.requestLoadAttempt = .manual
      state.requestLoadError = nil
      return refreshRequests(state)

    case .requestDock(.autoRetry):
      guard state.requestsConnectionIsAvailable, state.requestLoadAttempt == nil, state.requestFailureAwaitingReconnect else { return .none }
      return startPendingWork(&state, attempt: .reconnect)

    case let .requestDock(.permissionReplyTapped(id, reply, message)):
      return replyPermission(id: id, reply: reply, message: message, in: &state)

    case let .requestDock(.formSubmitTapped(id)):
      return submitForm(id: id, in: &state)

    case let .requestDock(.formCancelTapped(id, message)):
      return cancelForm(id: id, message: message, in: &state)

    case .requestDock(.dismissTapped):
      return dismissRequest(&state)

    case let .requestDock(.barSent(requestID)):
      guard state.isAnsweringRequest, state.dockRequestID == requestID else { return .none }
      return sendRequestBar(&state)

    case .requestDock(.customMarkTapped):
      // A choice changed: your own words became the answer, or were set aside.
      if state.toggleCustomAnswer() { haptics.play(.selection) }
      return .none

    case let .requestDock(.responseFinished(sessionID, id, error, dismissal)):
      let wasResponding = state.respondingRequestIDs.remove(id) != nil
      let requestIsKnown = state.permissionRequests.contains { $0.id == id && $0.sessionID == sessionID }
        || state.formRequests.contains { $0.id == id && $0.sessionID == sessionID }
      guard wasResponding || requestIsKnown
        || sessionID == "global"
        || state.familySessions.contains(where: { $0.id == sessionID })
      else { return .none }
      if error == nil { haptics.play(.success) } else { haptics.play(.error) }
      if let error {
        state.requestErrors[id] = error.message
        state.requestDock.requestFailures[id] = switch (error.requestSettled, dismissal) {
        case (true, true): .settledDismissal
        case (true, false): .settled
        case (false, true): .dismissal
        case (false, false): .reply
        }
        // A folded question opens to show what went wrong.
        state.requestDock.collapsedRequestIDs.remove(id)
      } else {
        state.completedRequestIDs.insert(id)
        state.pruneRequests(removing: { $0.id == id }, keepingSelection: state.respondingRequestIDs)
      }
      return refreshRequests(state)

    default:
      passes = true
      return .none
    }
  }

  private func canRespond(to id: String, in state: State) -> Bool {
    !state.completedRequestIDs.contains(id) && !state.respondingRequestIDs.contains(id)
  }

  private func replyPermission(
    id: String,
    reply: OpenCodePermissionReply,
    message: String?,
    in state: inout State
  ) -> Effect<Action> {
    guard let request = state.permissionRequests.first(where: { $0.id == id }),
          canRespond(to: id, in: state),
          reply != .always || request.save?.isEmpty == false else { return .none }
    // Only a denial carries a reason.
    let reason = reply == .reject ? message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty : nil
    return respond(to: id, sessionID: request.sessionID, in: &state) { server throws(OpenCodeClientError) in
      try await openCodeClient.replyPermission(server, request.sessionID, id, reply, reason)
    }
  }

  private func submitForm(id: String, in state: inout State) -> Effect<Action> {
    // Settled on the server already: sending again can't take (× clears it).
    guard let form = state.formRequests.first(where: { $0.id == id }),
          canRespond(to: id, in: state),
          state.requestDock.requestFailures[id]?.isSettled != true else { return .none }
    switch form.validatedAnswer(state.formAnswers[id] ?? [:]) {
    case let .failure(error):
      state.requestErrors[id] = error.message
      state.questionPageIndices[id] = error.fieldIndex
      state.requestDock.collapsedRequestIDs.remove(id)
      haptics.play(.error)
      return .none
    case let .success(answer):
      let directory = state.effectiveDirectory
      return respond(to: id, sessionID: form.sessionID, in: &state) { server throws(OpenCodeClientError) in
        try await openCodeClient.replyForm(server, form.sessionID, id, answer, directory: directory)
      }
    }
  }

  private func cancelForm(id: String, message: String?, in state: inout State) -> Effect<Action> {
    guard let form = state.formRequests.first(where: { $0.id == id }),
          canRespond(to: id, in: state) else { return .none }
    // Settled or gone on the server: × only clears it here.
    if state.requestDock.requestFailures[id]?.isSettled == true {
      state.completedRequestIDs.insert(id)
      state.pruneRequests(removing: { $0.id == id }, keepingSelection: state.respondingRequestIDs)
      return .none
    }
    let reason = message?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    let directory = state.effectiveDirectory
    return respond(to: id, sessionID: form.sessionID, dismissal: true, in: &state) { server throws(OpenCodeClientError) in
      try await openCodeClient.cancelForm(server, form.sessionID, id, reason, directory: directory)
    }
  }

  private func dismissRequest(_ state: inout State) -> Effect<Action> {
    guard let id = state.dockRequestID, state.respondingRequestIDs.isEmpty else { return .none }
    // A held mic's words are in its bar until it stops.
    let reason = state.isAnsweringRequest ? (state.dictationHold?.text ?? state.draft) : nil
    let stop = state.isAnsweringRequest && state.hasLiveDictation ? stopDictation(&state) : .none
    if state.formRequests.contains(where: { $0.id == id }) {
      return .merge(stop, cancelForm(id: id, message: reason, in: &state))
    }
    return .merge(stop, replyPermission(id: id, reply: .reject, message: reason, in: &state))
  }

  /// Sends the bar while it answers a request: the next page, the
  /// answer, or Deny/Dismiss with its words as what to do instead.
  func sendRequestBar(_ state: inout State) -> Effect<Action> {
    guard let id = state.dockRequestID, let bar = state.requestBar, state.respondingRequestIDs.isEmpty else { return .none }
    switch bar {
    case .decline:
      return dismissRequest(&state)
    case .answer, .choose:
      guard bar.isReady else { return .none }
      if !bar.isLast, let page = state.dockedFormPage {
        state.requestDock.changeQuestionPage(requestID: id, index: page.page + 1)
        return .none
      }
      return submitForm(id: id, in: &state)
    }
  }

  /// Takes the composer for a request, moves the bar's words between pages
  /// and requests, and gives the composer back. A recording into an answer
  /// never outlives it: it ends with the page or request it was for.
  func reconcileAnswering(from old: State.AnswerContext, in state: inout State) -> Effect<Action> {
    let new = state.answerContext
    if new.wants, !state.isAnsweringRequest {
      state.beginAnswering()
      return .none
    }
    guard state.isAnsweringRequest else { return .none }
    if !new.wants {
      let stop = state.hasLiveDictation ? stopDictation(&state) : .none
      state.endAnswering()
      // A message that was waiting on its uploads goes now, if they're done.
      return .merge(stop, sendIfUploadsFinished(&state))
    }
    // Compared with what the bar shows, not the last context: a reduce
    // nested in another sees the same change twice.
    guard state.answerShownTarget != new.target else { return .none }
    // A hands-free recording's words so far stay with the page they were said on.
    if let hold = state.dictationHold, hold.isLocked { state.draft = hold.text }
    let stop = state.hasLiveDictation ? stopDictation(&state) : .none
    state.moveAnswer()
    return stop
  }

  struct VoiceSessionName: Equatable {
    var sessionID: String?
    var title: String?
  }

  /// Marks a request as being answered, then reports how the reply settled.
  /// Callers own validation; `requestResponseFinished` owns the outcome.
  private func respond(
    to requestID: String,
    sessionID: String,
    dismissal: Bool = false,
    in state: inout State,
    reply: @escaping @Sendable (OpenCodeServer) async throws(OpenCodeClientError) -> Void
  ) -> Effect<Action> {
    state.requestDock.clearReplyFailure(requestID)
    state.respondingRequestIDs.insert(requestID)
    let server = state.server
    return .run { send in
      do throws(OpenCodeClientError) {
        try await reply(server)
        await send(.requestResponseFinished(sessionID: sessionID, requestID: requestID, nil, dismissal: dismissal))
      } catch {
        await send(.requestResponseFinished(sessionID: sessionID, requestID: requestID, error, dismissal: dismissal))
      }
    }
  }
}
