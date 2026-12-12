import ComposableArchitecture
import Foundation
extension SessionFeature {

  /// Steering and queued messages, and the server's run state.
  func reducePendingInputs(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .inputQueueChanged(deliveredID):
      // Admission adds queued work; promotion moves it into history. Both
      // land with one refresh each — the transcript guard absorbs no-ops.
      guard let session = state.session else { return .none }
      if let deliveredID { promoteDelivered(deliveredID, in: &state) }
      return .merge(
        fetchQueuedInputs(server: state.server, sessionID: session.id),
        .send(.refreshRequested(.invalidation))
      )

    case let .inputEnqueued(input):
      guard let session = state.session else { return .none }
      if let input { showEnqueued(input, in: &state) }
      return fetchQueuedInputs(server: state.server, sessionID: session.id)

    case let .pendingInputsRequested(sessionID):
      guard state.session?.id == sessionID else { return .none }
      return fetchQueuedInputs(server: state.server, sessionID: sessionID)

    case let .inputCancelled(id):
      if state.pendingNoticeIDs.remove(id) != nil { state.items.removeAll { $0.id == id } }
      // Shown as delivered from its admission into an idle session, then
      // withdrawn before the run took it.
      if state.echoedPromptIDs.remove(id) != nil { state.items.removeAll { TranscriptEntry.promptID(for: $0) == id } }
      removeQueuedInput(id, from: &state)
      state.promptStates[id] = nil
      state.optimisticPromptIDs.remove(id)
      state.cancelledInputIDs.insert(id)
      if !state.isExternallyActive && !state.hasPendingLocalPrompt {
        state.isAwaitingReply = false
        if !state.isRunning { state.resetLiveProjection() }
      }
      return .none

    case let .pendingInputSendNowTapped(id):
      guard let session = state.session,
            let index = state.queuedInputs.firstIndex(where: { $0.id == id }) else { return .none }
      if state.queuedInputs[index].delivery == .steer {
        // A steering message left behind when its run ended: it wakes the
        // session now.
        guard !state.isRunning, state.promptStates[id]?.admission != .sent else { return .none }
        state.isAwaitingReply = true
        state.deliveryOverrides[id] = .steer
        haptics.play(.tap)
        state.supersedeRunWork()
        return .merge(.cancel(id: CancelID.inboxFetch), sendStrandedSteer(id, sessionID: session.id, generation: state.runWorkGeneration, server: state.server))
      }
      guard state.queuedInputs[index].delivery == .queue else { return .none }
      // It leaves the pill for a dim steering row in the transcript now; the
      // inbox refetch confirms the server's mode.
      state.queuedInputs[index].delivery = .steer
      haptics.play(.tap)
      let precedingIDs = pendingPredecessors(state)
      state.pendingPromptPositions[id]?.precedingPromptIDs.formUnion(precedingIDs)
      let precedingMessages = Self.windowMessageIDs(in: state.items)
      state.pendingPromptPositions[id]?.precedingMessageIDs.formUnion(precedingMessages)
      state.pendingPromptPositions[id]?.isBeforeWindow = false
      recordSteeringPredecessor(id, in: &state)
      // A steer applies its pick now, whether its post is waiting, on its
      // way, or done (the server ignores the outbox applying it again).
      let pick = state.queuedPicks.removeValue(forKey: id)
      let agentPick = state.queuedAgentPicks.removeValue(forKey: id)
      let change: Effect<Action>
      if !state.isRunning, state.promptStates[id]?.admission != .sent {
        // Parked with nothing running: steering it wakes the session, so
        // it's Working at once, and the server's word follows. Mid-run it
        // joins that run, and Stop or a run-end read carry on.
        state.supersedeRunWork()
        state.isAwaitingReply = true
        state.deliveryOverrides[id] = .steer
        change = .merge(
          .cancel(id: CancelID.inboxFetch),
          sendStrandedSteer(id, sessionID: session.id, generation: state.runWorkGeneration, fromQueue: true, server: state.server)
        )
      } else {
        change = changeDelivery(id, to: .steer, from: .queue, sessionID: session.id, in: &state)
      }
      var effects = [change]
      if let pick, pick == state.pendingModel { effects.append(applyQueuedPick(pick, sessionID: session.id, server: state.server)) }
      if let agentPick, agentPick == state.sendAgent {
        effects.append(applyQueuedAgentPick(agentPick, sessionID: session.id, server: state.server))
      }
      return .merge(effects)

    case let .pendingInputMoveToQueueTapped(id):
      guard let session = state.session,
            let index = state.queuedInputs.firstIndex(where: { $0.id == id }),
            state.queuedInputs[index].delivery == .steer else { return .none }
      // It leaves the transcript for the queued pill now; the inbox refetch
      // confirms the server's mode. Queued, it may be overtaken by steering
      // messages sent after it.
      state.queuedInputs[index].delivery = .queue
      for later in state.queuedInputs[(index + 1)...]
      where later.delivery == .steer && !later.isCompaction && later.notice == nil {
        state.pendingPromptPositions[id]?.precedingPromptIDs.insert(later.id)
      }
      haptics.play(.tap)
      // Queued, it no longer switches the run; a waiting pick waits with it.
      if let pick = state.pendingModel { state.queuedPicks[id] = pick }
      if let agent = waitingAgent(state) { state.queuedAgentPicks[id] = agent }
      return changeDelivery(id, to: .queue, from: .steer, sessionID: session.id, in: &state)

    case let .pendingInputCancelTapped(id):
      guard let session = state.session,
            state.queuedInputs.contains(where: { $0.id == id }) else { return .none }
      haptics.play(.tap)
      // Deleted, it leaves the inbox without a next run taking it.
      state.stopAttempt?.steering.remove(id)
      // Still being sent: the row goes now, and the server's copy is
      // cancelled once the send is admitted (or the failure is dropped).
      // One still waiting in the outbox is simply never posted.
      let unsent = state.promptStates[id]?.admission == .sent
      let withdrawn = unsent && promptOutbox.withdraw(id)
      let inFlight = unsent && !withdrawn
      if withdrawn { releaseAutoBackgroundClaim(id, in: &state) }
      removeQueuedInput(id, from: &state)
      if !inFlight {
        state.promptStates[id] = nil
        state.sentDeliveries[id] = nil
      }
      state.deliveryOverrides[id] = nil
      state.optimisticPromptIDs.remove(id)
      state.echoedPromptIDs.remove(id)
      state.cancelledInputIDs.insert(id)
      if !state.isExternallyActive && !state.hasPendingLocalPrompt {
        state.isAwaitingReply = false
        if !state.isRunning { state.resetLiveProjection() }
      }
      guard !inFlight, !withdrawn else { return .cancel(id: CancelID.inboxFetch) }
      return .merge(.cancel(id: CancelID.inboxFetch), cancelOnServer(id, sessionID: session.id, server: state.server))

    case let .strandedSteerSendFailed(sessionID, generation, inputID, error, restoring):
      guard state.session?.id == sessionID else { return .none }
      state.deliveryOverrides[inputID] = nil
      // A queued message sent now goes back to the pill until the inbox
      // read says otherwise.
      if let restoring { restorePendingInputDelivery(restoring, for: inputID, in: &state) }
      if generation == state.runWorkGeneration, !state.isExternallyActive, !(state.isSubmittingPrompt && state.failedSends.isEmpty) {
        state.isAwaitingReply = false
      }
      haptics.play(.error)
      appendInfo(&state, "Couldn’t send the pending message now: \(error.message)")
      return fetchQueuedInputs(server: state.server, sessionID: sessionID)

    case let .pendingInputUpdateFailed(sessionID, inputID, restoring, error):
      guard state.session?.id == sessionID else { return .none }
      // Undo the optimistic change; a cancelled row returns with the next inbox read.
      state.deliveryOverrides[inputID] = nil
      if let restoring {
        restorePendingInputDelivery(restoring, for: inputID, in: &state)
      } else {
        state.cancelledInputIDs.remove(inputID)
      }
      let message = switch restoring {
      case nil: "Couldn’t cancel the pending message"
      case .queue: "Couldn’t send the pending message now"
      case .steer: "Couldn’t queue the pending message"
      }
      haptics.play(.error)
      appendInfo(&state, "\(message): \(error.message)")
      return .none

    case .requestsChanged:
      // The pending-work poll slows to 12 s once the stream is healthy, so
      // requests answered elsewhere must not wait for it.
      return refreshRequests(state)

    case let .pendingInputsResponse(sessionID, inputs):
      guard state.session?.id == sessionID else { return .none }
      // The usual poll: nothing waits here or there, so there's nothing to
      // place or settle, and no reason to read the transcript.
      if inputs.isEmpty, state.queuedInputs.isEmpty, state.queuedInputImages.isEmpty {
        return .cancel(id: CancelID.promptEcho)
      }
      settleFailedSends(Set(inputs.map(\.id)), in: &state)
      // A message already in the transcript, delivered or shown as a bubble
      // ahead of its echo (a send, a retry, a failure the server had after
      // all), stays there: it never also becomes a pending row. Notices
      // admitted below are no prompts, so these hold after them too.
      TranscriptScan.record(state.items.count)
      let transcriptPromptIDs = Self.promptIDs(in: state.items)
      let promoted: Set<String> = Set(state.promotedPromptIDs).union(transcriptPromptIDs)
      let admitted = inputs.filter { !promoted.contains($0.id) && !state.cancelledInputIDs.contains($0.id) }
      admitPendingNotices(admitted.compactMap(\.notice), in: &state)
      let inputs = admitted.filter { $0.notice == nil }
      let serverIDs = Set(inputs.map(\.id))
      let userInputs = inputs.filter { !$0.isCompaction }
      var precedingIDs = transcriptPromptIDs
      let precedingMessages = userInputs.isEmpty ? [] : Self.windowMessageIDs(in: state.items)
      for input in userInputs {
        precedingIDs.insert(input.id)
        if state.pendingPromptPositions[input.id] == nil {
          state.nextPromptRequestEpoch += 1
          state.pendingPromptPositions[input.id] = .init(
            precedingPromptIDs: precedingIDs,
            precedingMessageIDs: precedingMessages,
            requestEpoch: state.promptStates[input.id]?.requestEpoch ?? state.nextPromptRequestEpoch
          )
        } else {
          // A prompt still listed in the inbox may follow any prompt that
          // has reached the transcript since we first saw it.
          state.pendingPromptPositions[input.id]?.precedingPromptIDs.formUnion(precedingIDs)
          state.pendingPromptPositions[input.id]?.precedingMessageIDs.formUnion(precedingMessages)
          state.pendingPromptPositions[input.id]?.isBeforeWindow = false
        }
      }
      // Inbox reads can complete out of order with prompt admission and
      // promotion. Keep every displayed user prompt until the transcript
      // echoes it; if it leaves inbox first, the queued→transcript
      // presentation remains one atomic reducer update rather than a
      // disappearance. Compactions follow the inbox directly; notices are
      // transcript items (see `admitPendingNotices`).
      let pendingLocal = state.queuedInputs.filter {
        !serverIDs.contains($0.id) && (state.promptStates[$0.id] != nil || state.pendingPromptPositions[$0.id] != nil)
      }
      let byID = Dictionary(inputs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
      let previousIDs = Set(state.queuedInputs.map(\.id))
      let retainedIDs = Set(pendingLocal.map(\.id))
      state.queuedInputs = state.queuedInputs.compactMap { byID[$0.id] ?? (retainedIDs.contains($0.id) ? $0 : nil) }
        + inputs.filter { !previousIDs.contains($0.id) }
      // A delivery changed here holds until the server lists it.
      for (id, delivery) in state.deliveryOverrides {
        if byID[id]?.delivery == delivery { state.deliveryOverrides[id] = nil }
        if let index = state.queuedInputs.firstIndex(where: { $0.id == id }) { state.queuedInputs[index].delivery = delivery }
      }
      // Only queued prompts may be overtaken by later steering prompts.
      for input in userInputs where input.delivery == .steer {
        recordSteeringPredecessor(input.id, in: &state)
      }
      let queuedIDs = Set(state.queuedInputs.map(\.id))
      state.queuedInputImages = state.queuedInputImages.filter { queuedIDs.contains($0.key) }
      // A busy session can move past a prompt before the newest-page read
      // ever sees it. Confirm missing admitted prompts by ID instead of
      // keeping their dim queue rows forever. Never infer delivery from an
      // empty inbox alone (a pre-admission poll can arrive late).
      let missing = pendingLocal.compactMap { input -> (String, Int)? in
        if let prompt = state.promptStates[input.id] {
          return prompt.admission == .admitted ? (input.id, prompt.requestEpoch) : nil
        }
        return state.pendingPromptPositions[input.id].map { (input.id, $0.requestEpoch) }
      }
      guard !missing.isEmpty else { return .cancel(id: CancelID.promptEcho) }
      let localIDs = Set(state.promptStates.keys)
      let server = state.server
      return .run { send in
        for (id, epoch) in missing.prefix(4) {
          guard !Task.isCancelled else { return }
          do throws(OpenCodeClientError) {
            let items = try await openCodeClient.message(server, sessionID, id)
            guard !Task.isCancelled else { return }
            await send(.promptEchoResponse(sessionID: sessionID, messageID: id, requestEpoch: epoch, items: items))
          } catch {
            // A remote cancellation may have happened while disconnected.
            // Only an authoritative absence settles it, never a read failure
            // or a local send whose admission may still be racing this poll.
            if !Task.isCancelled, !localIDs.contains(id), error.statusCode == 404 {
              await send(.remotePromptMissing(sessionID: sessionID, messageID: id, requestEpoch: epoch))
            }
          }
        }
      }
      .cancellable(id: CancelID.promptEcho, cancelInFlight: true)

    case let .remotePromptMissing(sessionID, messageID, requestEpoch):
      guard state.session?.id == sessionID, state.promptStates[messageID] == nil,
            state.pendingPromptPositions[messageID]?.requestEpoch == requestEpoch else { return .none }
      // A missing message can be a stale inbox read, not a cancellation.
      // Retire this observation without poisoning later authoritative reads.
      removeQueuedInput(messageID, from: &state)
      return .none

    case let .promptEchoResponse(sessionID, messageID, requestEpoch, items):
      guard state.session?.id == sessionID,
            (state.promptStates[messageID]?.requestEpoch ?? state.pendingPromptPositions[messageID]?.requestEpoch) == requestEpoch,
            Self.promptIDs(in: items).contains(messageID) else { return .none }
      // The per-message read can beat the newest window. Promote a prompt
      // seen at this tail atomically rather than removing its only row.
      // If newer user messages have passed it, it belongs to paged history.
      let position = state.pendingPromptPositions[messageID]
      let canAppend = position.map {
        !$0.isBeforeWindow && Self.promptIDs(in: state.items).isSubset(of: $0.precedingPromptIDs)
      } ?? false
      let appendEcho = canAppend && !Self.containsMessage(messageID, in: state.items)
      if appendEcho {
        let previousFirstID = state.visibleItems.first?.id
        state.items.append(contentsOf: items)
        state.retainRenderedWindowStart(previousFirstID: previousFirstID)
      }
      applyAuthoritativeMessage(items, messageID: messageID, to: &state)
      reconcilePromptEchoes(in: items, state: &state)
      // Retain this row through a window response captured before delivery.
      if appendEcho { state.echoedPromptIDs.insert(messageID) }
      settleFailedSends(Self.promptIDs(in: items), in: &state)
      if !state.isExternallyActive && !state.hasPendingLocalPrompt {
        state.isAwaitingReply = false
        if !state.isRunning && state.refresh?.followup != .runState { state.resetLiveProjection() }
      }
      return .none

    case let .externalRunStateChanged(isRunning):
      // Execution boundaries reconcile once and retune the loss-recovery
      // watchdog; content between them arrives through projection batches.
      let wasRunning = state.isRunning
      let wasActive = state.isExternallyActive
      state.isExternallyActive = isRunning
      guard state.session != nil else { return .none }
      if isRunning {
        // A run started: whatever Stop or a read was doing is about an
        // earlier one, and must never touch this run.
        if !wasActive { state.supersedeRunWork() }
        return .merge(.send(.refreshRequested(.runState)), watchdog(&state))
      }
      // A message from here waiting in the inbox keeps Working up while the
      // next run takes it. After Stop only a steering message does: Stop
      // leaves queued ones parked, so the stopped state shows at once.
      if !(state.isInterrupting ? state.hasSteerOnItsWay : state.hasPendingLocalPrompt) {
        state.isAwaitingReply = false
      }
      // Protect R1 before the effect queues its terminal read: R1's response
      // can arrive between this action and refreshRequested below.
      let needsRefresh = wasRunning || state.refresh?.reason != .runState
      if needsRefresh { state.refresh?.followup = .runState }
      state.supersedeRunWork()
      return .merge(
        needsRefresh ? .send(.refreshRequested(.runState)) : .none,
        watchdog(&state),
        // A message from here waiting in the inbox keeps Working up while
        // the next run takes it. If none does (a queued message after Stop,
        // a steering one left behind), the server's word lets it go.
        state.isAwaitingReply && !state.isSubmittingPrompt ? confirmRunState(state, after: Self.runEndCheckDelay) : .none
      )

    case let .runStateRead(sessionID, generation, isActive):
      guard state.session?.id == sessionID, generation == state.runWorkGeneration else { return .none }
      if isActive {
        // A run the stream didn't announce. Stop, if it's on its way, carries on.
        return state.isExternallyActive ? .none : .send(.externalRunStateChanged(isRunning: true))
      }
      // Nothing runs: what waits in the inbox (a queued message, a steering
      // one left behind) waits for the reader. Only a send still on its way
      // keeps the session working. All in this one action, so a run Stop
      // ended leaves the Working line at once, as the stream's end does.
      state.supersedeRunWork()
      state.isExternallyActive = false
      if !(state.isSubmittingPrompt && state.failedSends.isEmpty) { state.isAwaitingReply = false }
      return .merge(
        .send(.externalRunStateChanged(isRunning: false)),
        fetchQueuedInputs(server: state.server, sessionID: sessionID)
      )

    default:
      passes = true
      return .none
    }
  }

  /// Send Now and Move to Queue: the row has already moved. An admitted
  /// message is switched on the server now; one still being sent, once its
  /// send is admitted. Either way, an inbox read already under way can't
  /// move it back.
  /// Applies a queued send's pick once its message starts or becomes a
  /// steer. A refusal leaves it waiting, so the next send applies it (and
  /// fails, saying why, if it's still refused).
  func applyDueModelPick(_ state: inout State) -> Effect<Action> {
    guard let pick = state.queuedPickDue else { return .none }
    state.queuedPickDue = nil
    guard let session = state.session else { return .none }
    return applyQueuedPick(pick, sessionID: session.id, server: state.server)
  }

  func applyQueuedPick(_ model: OpenCodeModelRef, sessionID: String, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        try await openCodeClient.switchModel(server, sessionID, model)
        await send(.modelApplied(sessionID: sessionID, model))
      } catch {
        AppLog.send.notice("Queued model pick not applied: \(OpenCodeClient.logDescription(error))")
      }
    }
  }

  private func removeQueuedInput(_ id: String, from state: inout State) {
    state.queuedPicks[id] = nil
    state.queuedAgentPicks[id] = nil
    state.queuedInputs.removeAll { $0.id == id }
    state.pendingPromptPositions[id] = nil
    state.queuedInputImages[id] = nil
  }

  private func restorePendingInputDelivery(_ restoring: OpenCodeDelivery, for inputID: String, in state: inout State) {
    if let index = state.queuedInputs.firstIndex(where: { $0.id == inputID }) {
      state.queuedInputs[index].delivery = restoring
    }
    if restoring == .queue, let pick = state.pendingModel { state.queuedPicks[inputID] = pick }
    if restoring == .queue, let agent = waitingAgent(state) { state.queuedAgentPicks[inputID] = agent }
  }

  private func changeDelivery(
    _ id: String, to delivery: OpenCodeDelivery, from previous: OpenCodeDelivery, sessionID: String, in state: inout State
  ) -> Effect<Action> {
    state.deliveryOverrides[id] = delivery
    if delivery != .steer { releaseAutoBackgroundClaim(id, in: &state) }
    let backgroundKey = delivery == .steer ? claimAutoBackground(for: id, in: &state) : nil
    if state.promptStates[id]?.admission == .sent {
      // Still waiting in the outbox, it's posted the new way; already being
      // posted, the server hears about the change once it's admitted.
      if promptOutbox.setDelivery(id, to: delivery, backgroundKey: backgroundKey) { state.sentDeliveries[id] = delivery }
      return .cancel(id: CancelID.inboxFetch)
    }
    if backgroundKey != nil { state.autoBackgroundClaims[id] = nil }
    return .merge(
      .cancel(id: CancelID.inboxFetch),
      changeDeliveryOnServer(id, to: delivery, from: previous, sessionID: sessionID, backgroundKey: backgroundKey, server: state.server)
    )
  }

  func changeDeliveryOnServer(
    _ id: String,
    to delivery: OpenCodeDelivery,
    from previous: OpenCodeDelivery,
    sessionID: String,
    backgroundKey: String? = nil,
    server: OpenCodeServer
  ) -> Effect<Action> {
    .run { send in
      if let backgroundKey {
        do throws(OpenCodeClientError) {
          try await openCodeClient.moveToBackground(server, sessionID)
          await send(.moveToBackgroundFinished(sessionID: sessionID, key: backgroundKey, nil, isAutomatic: true))
        } catch {
          await send(.moveToBackgroundFinished(sessionID: sessionID, key: backgroundKey, error, isAutomatic: true))
        }
      }
      do throws(OpenCodeClientError) {
        try await openCodeClient.setPendingInputDelivery(server, sessionID, id, delivery)
      } catch {
        await send(.pendingInputUpdateFailed(sessionID: sessionID, inputID: id, restoring: previous, error))
      }
      await send(.pendingInputsRequested(sessionID: sessionID))
    }
  }

  func cancelOnServer(_ id: String, sessionID: String, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      do throws(OpenCodeClientError) {
        try await openCodeClient.cancelPendingInput(server, sessionID, id)
      } catch {
        await send(.pendingInputUpdateFailed(sessionID: sessionID, inputID: id, restoring: nil, error))
      }
      await send(.pendingInputsRequested(sessionID: sessionID))
    }
  }

  func reconcilePromptEchoes(in items: [OpenCodeTranscriptItem], state: inout State) {
    let promptIDs = Self.promptIDs(in: items)
    // A queued send's message started: its pick applies now, if it still waits.
    for id in promptIDs {
      if let pick = state.queuedPicks.removeValue(forKey: id), pick == state.pendingModel { state.queuedPickDue = pick }
      if let agent = state.queuedAgentPicks.removeValue(forKey: id), agent == state.sendAgent { state.queuedAgentPickDue = agent }
    }
    state.optimisticPromptIDs.subtract(promptIDs)
    state.echoedPromptIDs.subtract(promptIDs)
    for id in promptIDs where state.promptStates[id] != nil || state.queuedInputs.contains(where: { $0.id == id }) {
      // A pending message delivered: a run took it, so Stop is over and no
      // read about the run before it may act.
      if state.queuedInputs.contains(where: { $0.id == id }) { state.supersedeRunWork() }
      state.queuedInputs.removeAll { $0.id == id }
      state.pendingPromptPositions[id] = nil
      state.queuedInputImages[id] = nil
      state.promptStates[id] = nil
      state.sentDeliveries[id] = nil
      state.deliveryOverrides[id] = nil
      recordPromotion(id, in: &state)
    }
    guard !state.pendingNoticeIDs.isEmpty else { return }
    for case let .notice(id, _, _, _) in items {
      if state.pendingNoticeIDs.remove(id) != nil { recordPromotion(id, in: &state) }
    }
  }

  private func recordPromotion(_ id: String, in state: inout State) {
    state.promotedPromptIDs.removeAll { $0 == id }
    state.promotedPromptIDs.append(id)
    if state.promotedPromptIDs.count > 32 {
      state.promotedPromptIDs.removeFirst(state.promotedPromptIDs.count - 32)
    }
  }

  /// A notice still in the inbox joins the transcript at the end of the turn
  /// it arrives in, rather than as its own row, and stays there until
  /// history has it, even if the inbox empties first. An inbox read that
  /// lags history never adds a delivered one again.
  private func admitPendingNotices(_ notices: [OpenCodeTranscriptItem], in state: inout State) {
    guard !notices.isEmpty else { return }
    let previousFirstID = state.visibleItems.first?.id
    for notice in notices where !state.items.contains(where: { $0.id == notice.id }) {
      state.items.append(notice)
      state.pendingNoticeIDs.insert(notice.id)
    }
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    state.pinBrowsingWindowIfNeeded()
  }

  /// A message admitted from outside this screen (the voice agent, another
  /// client) shows from its own event, like a send from here. An inbox read
  /// can come back empty (a delivery at the same instant), and the page read
  /// that has it can take seconds on a heavy session, while Working shows
  /// from the run's start at once.
  private func showEnqueued(_ input: OpenCodePendingInput, in state: inout State) {
    let id = input.id
    guard !input.isCompaction, input.notice == nil, state.promptStates[id] == nil,
          !state.cancelledInputIDs.contains(id), !state.promotedPromptIDs.contains(id),
          !Self.containsMessage(id, in: state.items),
          !state.queuedInputs.contains(where: { $0.id == id }) else { return }
    // Idle, the server delivers it at once and starts its run, as it does a
    // send from here: it joins the transcript now, ahead of Working, rather
    // than waiting below Working as steering for the delivery a moment later.
    if !state.isRunning {
      appendDelivered(input, in: &state)
      return
    }
    state.queuedInputs.append(input)
    state.nextPromptRequestEpoch += 1
    state.pendingPromptPositions[id] = .init(
      precedingPromptIDs: pendingPredecessors(state),
      precedingMessageIDs: Self.windowMessageIDs(in: state.items),
      requestEpoch: state.nextPromptRequestEpoch
    )
    if input.delivery == .steer { recordSteeringPredecessor(id, in: &state) }
  }

  /// The server moved a pending message into history: it takes its place in
  /// the transcript now, ahead of the run it starts, as a page read would
  /// place it. It's kept like a per-message echo until a page has it.
  private func promoteDelivered(_ id: String, in state: inout State) {
    guard let input = state.queuedInputs.first(where: { $0.id == id }), !input.isCompaction, input.notice == nil,
          !Self.containsMessage(id, in: state.items) else { return }
    appendDelivered(input, in: &state)
  }

  /// A delivered message's rows as the server's decoder names them, at the
  /// transcript's end; kept like a per-message echo until a page has it.
  private func appendDelivered(_ input: OpenCodePendingInput, in state: inout State) {
    let id = input.id
    let localImages = state.queuedInputImages[id]
    let rows = Self.promptRows(
      messageID: id, text: input.text, source: input.source,
      images: (localImages?.isEmpty == false ? localImages : nil) ?? input.images,
      fileReferences: input.files, inlineFiles: input.inlineFiles
    )
    guard !rows.isEmpty else { return }
    let previousFirstID = state.visibleItems.first?.id
    state.items.append(contentsOf: rows)
    state.retainRenderedWindowStart(previousFirstID: previousFirstID)
    state.pinBrowsingWindowIfNeeded()
    reconcilePromptEchoes(in: rows, state: &state)
    state.echoedPromptIDs.insert(id)
  }

  func pendingPredecessors(_ state: State) -> Set<String> {
    Self.promptIDs(in: state.items).union(state.queuedInputs.compactMap {
      !$0.isCompaction && $0.notice == nil ? $0.id : nil
    })
  }

  nonisolated static func windowMessageIDs(in items: [OpenCodeTranscriptItem]) -> Set<String> {
    Set(items.compactMap {
      switch $0 {
      case .info, .sendFailure, .notice, .undone: nil
      default: messageID(for: $0)
      }
    })
  }

  func recordSteeringPredecessor(_ id: String, in state: inout State) {
    for input in state.queuedInputs where input.delivery == .queue {
      state.pendingPromptPositions[input.id]?.precedingPromptIDs.insert(id)
    }
  }

  /// Settlements are for recent messages: looked for from the end.
  nonisolated static func containsMessage(_ messageID: String, in items: [OpenCodeTranscriptItem]) -> Bool {
    let rows = MessageRows(messageID)
    return items.reversed().contains(where: rows.contains)
  }

  nonisolated static func item(_ item: OpenCodeTranscriptItem, belongsTo messageID: String) -> Bool {
    MessageRows(messageID).contains(item)
  }

  /// One message's rows, matched without building a string for every row
  /// a scan of the transcript passes.
  nonisolated struct MessageRows {
    let messageID: String
    private let prefix: String
    private let images: String
    private let files: String

    init(_ messageID: String) {
      self.messageID = messageID
      prefix = messageID + "-"
      images = messageID + "-images"
      files = messageID + "-files"
    }

    func contains(_ item: OpenCodeTranscriptItem) -> Bool {
      switch item {
      case let .userText(id, _, _), let .compaction(id, _), let .modelSwitch(id, _, _, _):
        id == messageID
      case let .userImages(id, _):
        id == images
      case let .userFiles(id, _):
        id == files
      case let .tool(id, call):
        call.messageID == messageID || id == messageID || id.hasPrefix(prefix)
      case let .assistantMarkdown(id, _, _), let .info(id, _), let .notice(id, _, _, _), let .sendFailure(id, _),
           let .runError(id, _), let .runRetry(id, _), let .undone(id, _):
        id == messageID || id.hasPrefix(prefix)
      }
    }
  }
}
