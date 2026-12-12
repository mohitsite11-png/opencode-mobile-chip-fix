import ComposableArchitecture
import Foundation

extension VoiceFeature {
  /// One delegation: the user's own words since the previous one are the
  /// request; the voice agent's `framing` (Realtime's `delegate` text,
  /// GPT-Live's spoken acknowledgement) is what the session shows.
  func delegateWork(_ state: inout State, callID: String, framing rawFraming: String?) -> Effect<Action> {
    if state.usesSessionDelegator {
      return delegateToSessionDelegator(&state, callID: callID, rawFraming: rawFraming)
    }
    if state.usesDelegator {
      return delegateToDelegator(&state, callID: callID, rawFraming: rawFraming)
    }
    let isClientDelegation = state.activeEngine == .gptLive
    // One request creates a draft's session; a second one spoken while it is
    // being created would make another.
    if state.isOnDraft, state.pendingWork.contains(where: state.isHere) {
      return completeFunction(
        callID: callID,
        output: VoiceHandoff.failure("The new session is still starting. Say that again in a moment.")
      )
    }
    let capture = callID.hasPrefix("client_verify_") ? .empty : state.tail.capture()
    var framing = VoiceHandoff.framing(rawFraming)
    // Nothing new was said (the voice agent delegated again on its own): its
    // framing is the request.
    var resolvedInstruction = capture.userText
    if resolvedInstruction.isEmpty {
      resolvedInstruction = framing ?? ""
    }
    if resolvedInstruction.isEmpty {
      resolvedInstruction = state.captions.last(where: { $0.role == .user })?.text
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    guard !resolvedInstruction.isEmpty else {
      state.tail.release(capture)
      return completeFunction(
        callID: callID,
        output: VoiceHandoff.failure("No spoken request was available. Call delegate again with the exact request text.")
      )
    }
    if framing == resolvedInstruction { framing = nil }
    let explainsHeader = needsHeader(&state)
    state.pendingWork.append(State.PendingWork(callID: callID, capture: capture, explainsHeader: explainsHeader, target: state.target, move: state.moves))
    let text = VoiceHandoff.format(
      instruction: resolvedInstruction,
      transcriptDelta: capture.lines,
      context: isClientDelegation ? state.appContextSummary : nil,
      framing: framing,
      header: explainsHeader ? .full : .continued
    )
    var submission = state.target
    submission.model = state.pendingModel
    submission.newSessionID = state.isOnDraft ? state.draftSessionID : nil
    let target = submission
    let outbox = promptOutbox
    return .run { send in
      let admission: VoiceWorkAdmission
      do throws(OpenCodeClientError) {
        admission = try await voiceWork.submit(target, text)
      } catch {
        guard !Task.isCancelled else { return }
        await send(.workFailed(callID: callID, message: error.message))
        return
      }
      if let promptID = admission.promptID, let sessionID = admission.createdSession?.id ?? target.sessionID {
        await Self.recordAdmission(
          SessionFeature.PendingPrompt(messageID: promptID, text: text, attachments: [], requestEpoch: 0),
          sessionID: sessionID,
          serverKey: target.server.persistenceID, outbox: outbox, send: send
        )
      }
      // A call that ended or moved during admission leaves the prompt with
      // the session; nothing is left to adopt, wait for, or speak.
      guard !Task.isCancelled else { return }
      if let created = admission.createdSession { await send(.sessionStarted(callID: callID, created)) }
      // Refused, the model stays waiting on the session (a draft's, on the
      // one it just created) and nothing was sent.
      if let error = admission.modelError {
        await send(.workFailed(callID: callID, message: "Couldn’t switch model: \(error.message)"))
        return
      }
      if let model = target.model, let sessionID = admission.createdSession?.id ?? target.sessionID {
        await send(.pendingModelApplied(sessionID: sessionID, model))
      }
      guard !Task.isCancelled, (admission.createdSession?.id ?? target.sessionID) != nil, let promptID = admission.promptID else { return }
      await send(.workAdmitted(callID: callID, promptID: promptID))
    }
    .cancellable(id: CancelID.workAdmission(callID), cancelInFlight: true)
  }

  /// GPT-Live with the delegator: the request goes to an invisible agent that
  /// works across sessions, moving the screen and sending Voice messages.
  ///
  /// `onCall`: Server Voice, where GPT-Live already handed the request to
  /// the delegator on its Responses backend; the phone runs its tools.
  func delegateToDelegator(
    _ state: inout State,
    callID: String,
    onCall: Bool = false,
    rawFraming: String? = nil
  ) -> Effect<Action> {
    let apiKey = state.activeEngine.flatMap { state.callAPIKey(for: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard onCall || !apiKey.isEmpty else {
      return completeFunction(callID: callID, output: VoiceHandoff.failure("No OpenAI API key."))
    }
    let isVerify = callID.hasPrefix("client_verify_")
    let capture = isVerify ? .empty : state.tail.capture()
    // Only the user's own words are a request, except on a client_claim_N / client_verify_N backstop.
    let promisedClaim = callID.hasPrefix("client_claim_") ? VoiceHandoff.framing(rawFraming) : nil
    let userRequest = capture.userText.trimmingCharacters(in: .whitespacesAndNewlines)
    let request = isVerify ? (rawFraming?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
      : (userRequest.isEmpty ? (promisedClaim.map { "Voice promised: \"\($0)\"" } ?? "") : userRequest)
    guard onCall || !request.isEmpty else {
      state.tail.release(capture)
      return completeFunction(
        callID: callID,
        output: VoiceHandoff.failure(VoiceHandoff.nothingNewToSend)
      )
    }
    // The delegator has it now; later words travel with the next request.
    state.tail.accept(capture)
    // Its prompts count from now, the delegation; one for a turn GPT-Live
    // held back counts from that turn once it's unambiguous (`heldBackTurns`).
    let saidTurns = capture.userWords.filter { $0 != VoiceTranscriptTail.omittedNote }
    let turnNow = state.replyWatch.userTurns
    state.delegatorWork.append(callID)
    _ = state.replyWatch.step(.delegatorStarted(requestID: callID))
    let viewing = state.viewingSession(at: now)
    let explained = state.explainedSessionIDs(at: now)
    let recorder = voiceCallLog.recorder
    let log = state.callLogID
    // Resolved prompts too: their results may still be waiting to be spoken,
    // and a read of the session cancels them.
    let watchedPromptIDs = Dictionary(
      (state.replyWatch.completed.map { ($0.sessionID, [$0.promptID]) } + state.replyWatch.watched.map { ($0.sessionID, [$0.promptID]) }),
      uniquingKeysWith: { earlier, later in earlier + later.filter { !earlier.contains($0) } }
    )
    let serverID = state.target.server.persistenceID
    let pinnedOrder = VoiceDelegatorWorkspace.pins(state.pinnedSessionKeys, on: state.target.server)
    let developerMode = DeveloperMode.isEnabled
    @Dependency(\.voiceScreenshot) var voiceScreenshot
    @Dependency(\.diagnostics) var diagnostics
    @Dependency(\.voiceCallCues) var voiceCallCues
    let start = VoiceDelegatorWorkspace.Start(
      server: state.target.server,
      viewing: viewing,
      draftDirectory: state.target.directory,
      draftModel: state.isOnDraft ? state.pendingModel : nil,
      draftSessionID: state.isOnDraft ? state.draftSessionID : nil,
      viewingModel: state.isOnDraft ? nil : state.pendingModel,
      transcriptDelta: capture.lines,
      explained: explained,
      pinned: Set(pinnedOrder),
      pinnedOrder: pinnedOrder,
      servers: Self.savedServers,
      pinnedSessionKeys: state.pinnedSessionKeys,
      board: { [voiceSessionBoard] in voiceSessionBoard.current(serverID) },
      viewingNeedsInput: state.targetNeedsInput,
      watchedPromptIDs: watchedPromptIDs,
      callLogSnapshot: {
        guard let recorder, let log else { return nil }
        return recorder.snapshot(log)
      },
      developerMode: developerMode,
      callMemory: state.callMemory == nil ? nil : VoiceCallMemory.Snapshot(
        entries: VoiceCallMemory.entries(records: state.transcripts, serverID: state.target.server.id),
        at: now
      ),
      appState: developerMode ? VoiceAppState(
        state,
        experiments: ExperimentalFeature.allCases.filter { experimentalFeatures($0) }.map(\.rawValue),
        developerMode: true
      ) : nil,
      captureScreenshot: voiceScreenshot.capture,
      appLog: diagnostics.appLog,
      favoriteModelIDs: state.favoriteModelIDs,
      modelVariants: state.modelVariants,
      recentModelIDs: state.recentModelIDs
    )
    let viewingText = delegatorContext(state, otherRequests: max(0, state.delegatorWork.count - 1))
    let text = VoiceDelegator.requestText(viewing: viewingText, conversation: state.tail.lines, request: request)
    let previous = state.delegatorResponseID
    if let recorder, let log { recorder.note(log, .received, text) }
    let client = openCodeClient
    let delegator = voiceDelegator
    let voiceCall = voiceCall
    let work = voiceWork
    let outbox = promptOutbox
    let serverKey = state.target.server.persistenceID
    return .run { send in
      let tracked = LockIsolated<[VoiceDelegator.SentPrompt]>([])
      // Its running tools, newest last, for the spoken "still working" line.
      let running = LockIsolated<[(id: String, activity: String?)]>([])
      // Its tools send from inside their retry budget; what those actions
      // start (a session opening, its reads) runs on the default policy.
      let send = await send.leavingRetryScope
      let workspace = VoiceDelegatorWorkspace(client: client, start: start, effects: .init(
        open: { session in await send(.delegatorOpened(session)) },
        setPinned: { session, pinned in await send(.delegatorPinned(session, pinned)) },
        openDraft: { directory in await send(.delegatorOpenedDraft(directory)) },
        switchedModel: { sessionID, model in await send(.delegatorSwitchedModel(sessionID: sessionID, model)) },
        appliedPick: { sessionID, model in await send(.pendingModelApplied(sessionID: sessionID, model)) },
        keptPick: { sessionID, model in await send(.delegatorKeptPick(sessionID: sessionID, model)) },
        settledRequest: { sessionID in await send(.delegatorSettledRequest(sessionID: sessionID)) },
        endCall: { await send(.delegatorRequestedEnd) },
        setUserLooking: { looking in await send(.delegatorNotedLooking(looking)) },
        explained: { sessionID in await send(.delegatorExplained(sessionID: sessionID)) },
        sent: { sessionID, prompt in
          await Self.recordAdmission(prompt, sessionID: sessionID, serverKey: serverKey, outbox: outbox, send: send)
        },
        answered: { sessionID, reply, promptIDs in
          await send(.replyWatch(.delegatorAnswered(sessionID: sessionID, reply: reply, promptIDs: promptIDs, requestID: callID)))
        },
        tracked: { prompt in
          tracked.withValue { $0.append(prompt) }
          await send(.replyWatch(.sent([ReplyWatch.Prompt(prompt, saidTurn: turnNow)])))
        },
        waiting: { sessionID, isWaiting in
          await send(.replyWatch(.delegatorWaiting(sessionID: sessionID, requestID: callID, isWaiting: isWaiting)))
        },
        userSpoke: { await voiceCall.nextUserWords() },
        awaitIdle: work.awaitIdle,
        // The call log only: any append mid-turn makes GPT-Live start talking
        // from half the picture, and the delegator's answer then waits behind it.
        note: { note in
          if let recorder, let log { recorder.note(log, .marker, note) }
        },
        trace: { trace in
          if !isVerify, case let .toolStarted(_, name, arguments) = trace { voiceCallCues.toolCalled(name, arguments) }
          let activity: String??
          switch trace {
          case let .toolStarted(id, name, _):
            activity = running.withValue {
              $0.append((id, VoiceProgressLine.activity(delegatorTool: name)))
              return .some($0.last?.activity ?? nil)
            }
          case let .toolEnded(id, _):
            activity = running.withValue {
              $0.removeAll { $0.id == id }
              return .some($0.last?.activity ?? nil)
            }
          case .roundStarted, .roundEnded:
            activity = nil
          }
          // A tool finishing after the call ended tells no later call.
          if let activity, !Task.isCancelled { await voiceCall.noteProgressActivity(callID, activity) }
          guard let recorder, let log else { return }
          switch trace {
          case let .roundStarted(round):
            recorder.span(log, track: .delegator, spanID: "\(callID)-r\(round)", label: round == 0 ? "Thinking" : "Thinking (after tools)")
          case let .roundEnded(round, label, detail, failed):
            recorder.span(log, track: .delegator, spanID: "\(callID)-r\(round)", label: label, detail: detail, end: true, failed: failed)
          case let .toolStarted(id, name, arguments):
            recorder.span(log, track: .tool, spanID: id, label: name, detail: arguments)
          case let .toolEnded(id, result):
            recorder.span(log, track: .tool, spanID: id, detail: result, end: true, failed: result.hasPrefix("{\"error\""))
          }
        }
      ))
      let result: Result<VoiceDelegator.Outcome, OpenCodeClientError>
      do throws(OpenCodeClientError) {
        result = .success(onCall
          ? try await delegator.runOnCall(delegationID: callID, rounds: voiceCall.delegatorRounds, tools: workspace.tools)
          : try await delegator.run(apiKey: apiKey, request: text, previousResponseID: previous, tools: workspace.tools))
      } catch {
        result = .failure(error)
      }
      guard !Task.isCancelled else { return }
      // Before its answer releases the results held for it.
      let heldBack = ReplyWatch.heldBackTurns(tracked.value.map { ($0.promptID, $0.topic) }, among: saidTurns, now: turnNow)
      if !heldBack.isEmpty { await send(.replyWatch(.heldBack(heldBack))) }
      await send(.delegatorFinished(callID: callID, result))
    }
    .cancellable(id: CancelID.workCall(callID), cancelInFlight: true)
  }

  /// A delegator's answer, then the results it released out loud: they reach
  /// the call after it, so they wait briefly for it to be spoken and never
  /// cut it off. Only that speech waits behind the answer, in one task scoped
  /// to the call: ending the call stops it before any result goes out, so
  /// none reaches a call started later on the same host. The reply watch's
  /// bookkeeping (watches, timers and their cancellations) runs at once, so
  /// none of it is left behind.
  func answerThenRelease(
    callID: String,
    output: String,
    _ watchEffects: [ReplyWatch.Effect],
    state: State
  ) -> Effect<Action> {
    var announcements: [(sessionID: String, promptIDs: [String], text: String)] = []
    var bookkeeping: [ReplyWatch.Effect] = []
    for effect in watchEffects {
      if case let .announce(sessionID, promptIDs, text) = effect {
        announcements.append((sessionID, promptIDs, text))
      } else {
        bookkeeping.append(effect)
      }
    }
    let speech: Effect<Action> = .run { [announcements] _ in
      guard !Task.isCancelled else { return }
      await voiceCall.completeFunction(callID, output)
      for announcement in announcements {
        guard !Task.isCancelled else { return }
        await voiceCall.announce(sessionID: announcement.sessionID, promptIDs: announcement.promptIDs, announcement.text)
      }
    }
    return .merge(runReplyWatch(bookkeeping, state: state), speech.cancellable(id: CancelID.callScope))
  }

  func runReplyWatch(_ effects: [ReplyWatch.Effect], state: State) -> Effect<Action> {
    guard !effects.isEmpty else { return .none }
    let server = state.target.server
    var tcaEffects: [Effect<Action>] = []
    for effect in effects {
      switch effect {
      case let .startWait(prompt):
        tcaEffects.append(watchPrompt(prompt, server: server, delaySeconds: nil, settledOnly: false, usesSessionDelegator: state.usesSessionDelegator))
      case let .retryWait(prompt, delaySeconds):
        tcaEffects.append(watchPrompt(prompt, server: server, delaySeconds: delaySeconds, settledOnly: prompt.isFetchingSettledReply, usesSessionDelegator: state.usesSessionDelegator))
      case let .fetchSettledReply(prompt, _):
        tcaEffects.append(watchPrompt(prompt, server: server, delaySeconds: nil, settledOnly: true, usesSessionDelegator: state.usesSessionDelegator))
      case let .probeStepEnded(prompt):
        tcaEffects.append(probeWatchedStep(prompt, server: server))
      case let .cancelWatch(promptID):
        tcaEffects.append(.merge(
          .cancel(id: CancelID.replyWatch(promptID)),
          .cancel(id: CancelID.replyStepProbe(promptID))
        ))
      case let .refreshActiveSessions(source):
        tcaEffects.append(
          .run { send in
            guard let ids = try? await voiceWork.activeSessionIDs(server), !Task.isCancelled else { return }
            await send(.replyWatch(.activeSessionsSnapshot(ids, source: source)))
          }
          .cancellable(id: CancelID.replyActiveRefresh, cancelInFlight: true)
        )
      case let .announce(sessionID, promptIDs, text):
        tcaEffects.append(.run { _ in
          guard !Task.isCancelled else { return }
          await voiceCall.announce(sessionID: sessionID, promptIDs: promptIDs, text)
        })
      case let .cancelWireAnnouncements(promptIDs):
        tcaEffects.append(.run { _ in await voiceCall.cancelPendingAnnouncements(promptIDs) })
      case let .expireDeferral(key, after):
        tcaEffects.append(
          .run { send in
            try await clock.sleep(for: after)
            await send(.replyWatch(.deferralExpired(key: key)))
          }
          .cancellable(id: CancelID.replyDeferral(key), cancelInFlight: true)
        )
      case let .cancelDeferralExpiry(key):
        tcaEffects.append(.cancel(id: CancelID.replyDeferral(key)))
      case let .findBackgroundWork(sessionID, promptID, title, turn, reply):
        tcaEffects.append(
          .run { send in
            guard let found = try? await voiceWork.backgroundWork(server, sessionID, promptID, reply),
                  !found.isEmpty, !Task.isCancelled else { return }
            await send(.replyWatch(.sent(found.map { ReplyWatch.Prompt($0, title: title, saidTurn: turn) })))
          }
          .cancellable(id: CancelID.callScope)
        )
      case let .log(entry):
        recordReplyWatchLog(entry, state: state)
      }
    }
    return tcaEffects.isEmpty ? .none : .merge(tcaEffects)
  }

  private func watchPrompt(
    _ prompt: ReplyWatch.Prompt,
    server: OpenCodeServer,
    delaySeconds: Int?,
    settledOnly: Bool,
    usesSessionDelegator: Bool
  ) -> Effect<Action> {
    Self.ownsRetries { send in
      if let delaySeconds, delaySeconds > 0 {
        do { try await clock.sleep(for: .seconds(delaySeconds)) } catch { return }
      }
      guard !Task.isCancelled else { return }
      do throws(OpenCodeClientError) {
        if let work = prompt.background, usesSessionDelegator {
          // Under the session delegator, the parent Voice session receives the
          // `<subagent>` synthetic and relays a call-aware correction; never
          // announce the child's raw text or repeat a reply a delegation turn covers.
          if !settledOnly { try await voiceWork.awaitIdle(server, work.sessionID) }
          let relayed = try await voiceWork.relayedBackgroundReply(server, work.parentSessionID, work.sessionID)
          guard !Task.isCancelled else { return }
          let cleaned = relayed.map(VoiceSessionDelegator.spokenReply(from:))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          if !cleaned.isEmpty {
            await send(.replyWatch(.waitSucceeded(promptID: prompt.promptID, reply: cleaned)))
          } else {
            await send(.replyWatch(.superseded(promptID: prompt.promptID)))
          }
          return
        }
        if prompt.background != nil || prompt.readsLatestSessionReply {
          // Background work or an `ios_voice_watch_session` watch has no prompt
          // ID sent from the phone: its result is the session's final reply.
          if !settledOnly { try await voiceWork.awaitIdle(server, prompt.sessionID) }
          let reply = try await voiceWork.backgroundReply(server, prompt.sessionID)
          guard !Task.isCancelled else { return }
          await send(.replyWatch(.waitSucceeded(promptID: prompt.promptID, reply: reply)))
          return
        }
        var reply = settledOnly
          ? try await voiceWork.fetchReply(server, prompt.sessionID, prompt.promptID)
          : try await voiceWork.awaitReply(server, prompt.sessionID, prompt.promptID)
        if reply == nil {
          // Steered into a run another delegation joined before any text: its
          // reply is the run's.
          reply = try await voiceWork.fetchRunReply(server, prompt.sessionID, prompt.promptID)
        }
        guard !Task.isCancelled else { return }
        await send(.replyWatch(.waitSucceeded(promptID: prompt.promptID, reply: reply)))
      } catch {
        guard !Task.isCancelled else { return }
        let waitError = ReplyWatch.WaitError(error)
        let stillActive: Bool? = if case .retryable = waitError, !settledOnly {
          await voiceWork.checkSessionActive(server, prompt.sessionID)
        } else {
          nil
        }
        guard !Task.isCancelled else { return }
        await send(.replyWatch(.waitFailed(promptID: prompt.promptID, waitError, sessionStillActive: stillActive)))
      }
    }
    .cancellable(id: CancelID.replyWatch(prompt.promptID), cancelInFlight: true)
  }

  private func probeWatchedStep(_ prompt: ReplyWatch.Prompt, server: OpenCodeServer) -> Effect<Action> {
    .run { send in
      guard await voiceWork.checkSessionActive(server, prompt.sessionID) == false,
            !Task.isCancelled else { return }
      await send(.replyWatch(.sseExecutionEnded(sessionID: prompt.sessionID, source: .stepEnded)))
    }
    .cancellable(id: CancelID.replyStepProbe(prompt.promptID), cancelInFlight: true)
  }

  private func recordReplyWatchLog(_ entry: ReplyWatch.LogEntry, state: State) {
    guard let recorder = voiceCallLog.recorder, let log = state.callLogID else { return }
    switch entry {
    case let .watchStarted(promptID, sessionID, title):
      recorder.span(log, track: .delegator, spanID: "watch-\(promptID)", label: "Waiting on “\(title)”", detail: "\(sessionID) · \(promptID)")
      recorder.note(log, .marker, "Watching “\(title)” (\(promptID))")
    case let .settled(promptID, title, source):
      recorder.note(log, .marker, "“\(title)” settled via \(source.rawValue) (\(promptID))")
    case let .retry(_, title, attempt, error):
      recorder.note(log, .marker, "Wait retry #\(attempt) for “\(title)”: \(error)")
    case let .resolved(promptID, title, outcome):
      recorder.span(log, track: .delegator, spanID: "watch-\(promptID)", detail: outcome.contextSummary, end: true, failed: outcome.isFailure)
      recorder.note(log, .marker, outcome.logMarker(for: title, promptID: promptID))
    case let .noticeSuppressed(title):
      recorder.note(log, .marker, "Suppressed held notice for “\(title)” (answered by delegator)")
    case let .noticeDropped(title, phase):
      recorder.note(log, .marker, "Dropped notice for “\(title)” (phase: \(phase.rawValue))")
    }
  }

  /// A reply wait's loop is its only retry layer (`ReplyWatch`, the work
  /// call's loop): the reads and waits inside go once each, so a failing
  /// connection costs one attempt per pass, not a request policy's window
  /// at every layer. A long poll that times out while the run goes on still
  /// re-arms inside `waitForIdle`.
  nonisolated static func ownsRetries(_ operation: @escaping @Sendable (Send<Action>) async -> Void) -> Effect<Action> {
    .runOwningRetries(operation)
  }

  nonisolated static let maxWaitAttempts = 4
  nonisolated static let maxActiveWaitRetries = 30

  /// Keep every voice engine's accepted sends visible both now and on entry.
  nonisolated static func recordAdmission(
    _ prompt: SessionFeature.PendingPrompt,
    sessionID: String,
    serverKey: String,
    outbox: PromptOutbox,
    send: Send<Action>
  ) async {
    // Even a call cancelled during submission leaves its accepted prompt.
    outbox.recordAdmitted(prompt, sessionID: sessionID, serverKey: serverKey)
    guard !Task.isCancelled else { return }
    await send(.delegate(.promptAdmitted(sessionID: sessionID)))
  }

  /// D4a: the long header goes with a call's first delegation into a session,
  /// and again once the session has compacted (the summary drops it) or
  /// after `VoiceHandoff.headerLapse` without a delegation. Records this one.
  private func needsHeader(_ state: inout State) -> Bool {
    // A draft's first request creates its session: always explained.
    guard let sessionID = state.target.sessionID else { return true }
    let needs = !state.isSessionExplained(sessionID, at: now)
    state.recordHandoff(sessionID: sessionID, at: now)
    return needs
  }

  func waitForWorkReply(
    callID: String,
    server: OpenCodeServer,
    sessionID: String,
    promptID: String
  ) -> Effect<Action> {
    Self.ownsRetries { send in
      var attempts = 0
      var activeRetries = 0
      while true {
        do throws(OpenCodeClientError) {
          let reply = try await voiceWork.awaitReply(server, sessionID, promptID)
          await send(.workReplied(callID: callID, reply: reply))
          return
        } catch {
          guard !Task.isCancelled else { return }
          guard error.isRetryableWaitError else {
            await send(.workFailed(callID: callID, message: error.message))
            return
          }
          let delay: Int
          if await voiceWork.checkSessionActive(server, sessionID) == true {
            guard !Task.isCancelled else { return }
            activeRetries += 1
            guard activeRetries < Self.maxActiveWaitRetries else {
              await send(.workFailed(callID: callID, message: error.message))
              return
            }
            attempts = 0
            delay = Int(RetryPolicy.sessionWait.ceiling(beforeRetry: activeRetries).components.seconds)
          } else {
            guard !Task.isCancelled else { return }
            attempts += 1
            guard attempts < Self.maxWaitAttempts else {
              await send(.workFailed(callID: callID, message: error.message))
              return
            }
            delay = Int(RetryPolicy.request.ceiling(beforeRetry: attempts).components.seconds)
          }
          do { try await clock.sleep(for: .seconds(delay)) } catch { return }
        }
      }
    }
    .cancellable(id: CancelID.workCall(callID), cancelInFlight: true)
  }
}

nonisolated extension Effect {
  /// A loop that is its own retry layer: the client calls inside go once
  /// each (`NetworkRetry.policy` is `.once`). The actions it sends start
  /// effects of their own, which run outside that scope: a task-local
  /// policy would otherwise pass to every effect they start, and their
  /// requests would never be retried.
  static func runOwningRetries(_ operation: @escaping @Sendable (Send<Action>) async -> Void) -> Self {
    .run { send in
      let send = await send.leavingRetryScope
      await NetworkRetry.$policy.withValue(.once) { await operation(send) }
    }
  }
}

nonisolated extension Send {
  /// Sends with no retry scope, so the effects an action starts never
  /// inherit the sender's `.once` or budget (`NetworkRetry.outsideScope`).
  @MainActor var leavingRetryScope: Send<Action> {
    Send { action in NetworkRetry.outsideScope { self(action) } }
  }
}

/// Answering the model's function calls, and hanging up after its goodbye.
extension VoiceFeature {
  func completeFunction(callID: String, output: String) -> Effect<Action> {
    .run { _ in
      guard !Task.isCancelled else { return }
      await voiceCall.completeFunction(callID, output)
    }
  }

  func beginEndingAfterGoodbye(_ state: inout State, timeout: Duration) -> Effect<Action> {
    state.phase = .endingAfterGoodbye(spoken: false)
    return .run { send in
      try await clock.sleep(for: timeout)
      await send(.endTapped)
    }
    .cancellable(id: CancelID.goodbye, cancelInFlight: true)
  }
}
