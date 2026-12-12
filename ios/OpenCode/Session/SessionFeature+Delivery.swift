import ComposableArchitecture
import Foundation
extension SessionFeature {
  nonisolated enum DeliveryOutcome: Sendable {
    /// `appliedModel` / `appliedAgent`: the model and agent this delivery
    /// applied before its prompt.
    case sent(sessionID: String, created: OpenCodeSession?, appliedModel: OpenCodeModelRef? = nil, appliedAgent: String? = nil)
    case failed(sessionID: String?, created: OpenCodeSession?, OpenCodeClientError)
    /// Stopped for what the reader asked: deleted (never posted, or taken
    /// back once admitted) or held by Stop before it was posted.
    case withdrawn(sessionID: String?, created: OpenCodeSession?)
  }

  /// A message whose send failed. Retry reuses its ID, which the server
  /// admits at most once, so a send that did land is never duplicated.
  nonisolated struct FailedSend: Equatable, Sendable, Identifiable {
    static let moveFailedReason = "Couldn’t move session"
    var pending: PendingPrompt
    var reason: String
    var id: String { pending.messageID }
    /// The session's folder no longer exists on the computer, so every
    /// retry fails the same way until the session moves somewhere that does.
    var isFolderGone: Bool { reason == OpenCodeClientError.folderGoneMessage || reason == Self.moveFailedReason }
  }

  /// Why a send hasn't reached the server yet, when the reader needs to know.
  nonisolated enum DeliveryNote: Equatable, Sendable {
    /// An earlier send failed, and this one waits behind it.
    case waiting

    var label: String {
      switch self {
      case .waiting: "Waiting to send"
      }
    }
  }

  /// Delivers one prompt, creating the session (and applying a pre-picked
  /// model) first unless an earlier send in its lane already did. A retry
  /// first looks for the message by ID, in case the failed attempt landed
  /// after all. Offline, a timeout, a 408/429/502/503/504 is tried again
  /// with the send's backoff (a Retry-After respected), under the same IDs,
  /// which the server admits once. This loop is the send's only retry
  /// layer: the client calls inside it are each sent once. Each attempt
  /// posts the send as it stands then; what the reader asked while it was
  /// being posted reaches the server once it's admitted.
  nonisolated static func deliveryJob(
    to target: SendTarget,
    server: OpenCodeServer,
    reconcileFirst: Bool,
    client openCodeClient: OpenCodeClient,
    clock: any Clock<Duration>,
    networkPath: NetworkPathClient,
    undeliveredPrompts: UndeliveredPrompts,
    sessionNotifications: SessionNotificationsClient,
    pageReader: PageReaderClient
  ) -> PromptOutbox.Job {
    let deliver: PromptOutbox.Job = { handle in
      var schedule = RetrySchedule(sendRetryPolicy, clock: clock, environment: networkPath.retryEnvironment)
      let log = AppLog.send
      let sendID = handle.current().messageID
      let started = ContinuousClock.now
      var attempts = 0
      // Watched for the job's life, so one that comes mid-attempt counts.
      let signals = RetrySignals(networkPath: networkPath, server: server.persistenceID)
      defer { signals.cancel() }
      var atAttempt = signals.counts
      // Entering the background or coming back starts the window over.
      func epoch(_ counts: RetrySignals.Counts) -> Int { counts.backgrounds + counts.activations }
      var windowEpoch = epoch(atAttempt)
      var skippedLastWait = false
      func attemptStarting() {
        handle.networkOperation.started()
        attempts += 1
        atAttempt = signals.counts
      }
      func failedForGood(_ reason: String) {
        let tries = attempts == 1 ? "1 attempt" : "\(attempts) attempts"
        log.error("\(sendID) failed after \(tries) in \((ContinuousClock.now - started).logSummary): \(reason)")
      }
      // After Stop, an attempt that fails isn't tried again. A prompt and a
      // session created with a client ID are idempotent on the server. A
      // wait after a connection failure ends as soon as the server answers,
      // the route changes, or the app becomes active; if the server answered
      // while the attempt was out, it goes again at once (never twice in a
      // row, so a server that answers reads but drops this request can't
      // spin it). Time in the background doesn't count: the window starts
      // over when the app leaves and when it comes back. A wait that runs
      // out (offline past the window) ends the retries. Delete or Stop cut a
      // wait short too: the next `begin` says which.
      func waitToRetry(_ error: OpenCodeClientError) async -> Bool {
        guard !handle.intent().stopped else {
          log.notice("\(sendID) attempt \(attempts) failed after Stop: \(error.logSummary)")
          return false
        }
        let verdict = error.retryVerdict(.idempotent)
        let isConnectionFailure = error.transport != nil
        while true {
          if epoch(signals.counts) != windowEpoch {
            windowEpoch = epoch(signals.counts)
            schedule.reset()
            log.info("\(sendID) retry window starts over: the app left or came back")
          }
          let seen = signals.counts
          if isConnectionFailure, !skippedLastWait, seen.reconnects != atAttempt.reconnects {
            guard schedule.retryNow(after: verdict) else {
              failedForGood("\(error.logSummary) (\(verdict.logSummary))")
              return false
            }
            skippedLastWait = true
            log.notice("\(sendID) attempt \(attempts) failed: \(error.logSummary); the server answered meanwhile, retrying now")
            _ = await handle.wait { true }
            return true
          }
          guard let pause = schedule.next(after: verdict) else {
            failedForGood("\(error.logSummary) (\(verdict.logSummary))")
            return false
          }
          skippedLastWait = false
          log.notice("\(sendID) attempt \(attempts) failed: \(error.logSummary); \(pause.kind.logSummary)")
          let wake: (@Sendable () async -> Void)? = if isConnectionFailure {
            { @Sendable in await signals.next(onReconnect: true, since: seen) }
          } else {
            nil
          }
          let expired = LockIsolated(false)
          if await handle.wait({
            let resumed = await pause.run(wake: wake)
            if !resumed, !Task.isCancelled { expired.setValue(true) }
            return resumed
          }) { return true }
          guard expired.value else { return true }
          // Offline past the window, unless the app left or came back during
          // it: then it waits again with a fresh one.
          guard epoch(signals.counts) != windowEpoch else {
            failedForGood("still offline (\(error.logSummary))")
            return false
          }
        }
      }
      // Kept until Retry, Edit, or Delete: if this screen is gone, reopening
      // the session (or the next new draft) shows it again.
      func failed(_ sessionID: String?, _ created: OpenCodeSession?, _ error: OpenCodeClientError) -> DeliveryOutcome {
        if handle.intent().cancelled { return .withdrawn(sessionID: sessionID, created: created) }
        undeliveredPrompts.keep(handle.current(), reason: error.message, serverKey: server.persistenceID, sessionID: sessionID ?? created?.id)
        return .failed(sessionID: sessionID, created: created, error)
      }
      func moveBackgroundWorkIfNeeded(_ sessionID: String) async {
        guard let key = handle.takeBackgroundKey() else { return }
        do throws(OpenCodeClientError) {
          try await openCodeClient.moveToBackground(server, sessionID)
          handle.report(.backgroundMoved(sessionID: sessionID, key: key, nil))
        } catch {
          handle.report(.backgroundMoved(sessionID: sessionID, key: key, error))
        }
      }
      // The agent this delivery switched the session to, for `.sent`.
      var agentApplied: String?
      // The server has it: what was asked meanwhile reaches it now. A change
      // the server refused leaves the send as the server has it: still
      // there (a refused DELETE) or as it was posted (a refused PATCH).
      func admissionOutcome(_ sessionID: String, _ created: OpenCodeSession?, appliedModel: OpenCodeModelRef? = nil) async -> DeliveryOutcome {
        let intent = handle.intent()
        let id = handle.current().messageID
        if intent.cancelled {
          do throws(OpenCodeClientError) {
            try await openCodeClient.cancelPendingInput(server, sessionID, id)
            return .withdrawn(sessionID: sessionID, created: created)
          } catch {
            handle.report(.updateFailed(sessionID: sessionID, restoring: nil, error))
            return .sent(sessionID: sessionID, created: created, appliedModel: appliedModel, appliedAgent: agentApplied)
          }
        }
        if let wanted = intent.changedDelivery {
          if wanted == .steer {
            await moveBackgroundWorkIfNeeded(sessionID)
          }
          do throws(OpenCodeClientError) {
            try await openCodeClient.setPendingInputDelivery(server, sessionID, id, wanted)
          } catch {
            handle.report(.updateFailed(sessionID: sessionID, restoring: intent.postedDelivery, error))
          }
        }
        // Stopped while it was on its way, it's delivered all the same: Stop
        // never interrupts again on its own, which could end a run the
        // reader started since.
        return .sent(sessionID: sessionID, created: created, appliedModel: appliedModel, appliedAgent: agentApplied)
      }
      // These are later user intents, not another attempt of the admitted send.
      func admitted(_ sessionID: String, _ created: OpenCodeSession?, appliedModel: OpenCodeModelRef? = nil) async -> DeliveryOutcome {
        await NetworkRetry.$manualOperation.withValue(nil) {
          await admissionOutcome(sessionID, created, appliedModel: appliedModel)
        }
      }

      let sessionID: String
      var created: OpenCodeSession?
      switch (handle.createdSessionID, target) {
      case let (id?, _), let (nil, .existing(id)):
        sessionID = id
      case let (nil, .newSession(directory)):
        creating: while true {
          switch handle.begin() {
          case .cancelled, .superseded: return .withdrawn(sessionID: nil, created: nil)
          case .stopped:
            log.info("\(sendID) stopped before it was sent")
            return failed(nil, nil, OpenCodeClientError(message: stoppedReason))
          case .post: break
          }
          attemptStarting()
          log.info("\(sendID) creating \(handle.newSessionID), attempt \(attempts)")
          do throws(OpenCodeClientError) {
            let session = try await openCodeClient.createSession(server, directory, handle.newSessionID)
            created = session
            handle.created(session)
            skippedLastWait = false
            break creating
          } catch {
            guard await waitToRetry(error) else { return failed(nil, nil, error) }
            handle.networkOperation.retried()
          }
        }
        guard let session = created else { return failed(nil, nil, OpenCodeClientError(message: "Couldn’t create the session.")) }
        sessionID = session.id
      }
      let messageID = handle.current().messageID
      if reconcileFirst, await serverHas(messageID, sessionID: sessionID, server: server, client: openCodeClient) {
        // It landed after all, so nothing applied the model it carries (a
        // pick made since it failed, or the one it failed with): apply it
        // now, once, as its post would have. A failure leaves it waiting.
        // Its agent too: a refusal leaves the pick waiting for the next send.
        if let agent = handle.current().agent, !handle.current().waitsBehindRun,
           (try? await openCodeClient.switchAgent(server, sessionID, agent)) != nil {
          agentApplied = agent
        }
        var applied: OpenCodeModelRef?
        if let model = handle.current().model, !handle.current().waitsBehindRun,
           (try? await openCodeClient.switchModel(server, sessionID, model)) != nil {
          applied = model
        }
        log.info("\(sendID) already on the server")
        return await admitted(sessionID, created, appliedModel: applied)
      }
      // Only sends from this phone carry a callback: the run that follows
      // notifies this phone when it ends, through the server's notify plugin.
      let callbackURL = await sessionNotifications.callbackURL(server)
      // The page is read now, once: never while browsing, never for a
      // message that didn't come from it.
      let first = handle.current()
      let attachments = first.attachments
      let page = if let request = first.page {
        await pageReader.read(request)
      } else {
        OpenCodePageContext?.none
      }
      var appliedModel = false
      while true {
        // Each attempt posts the send as it stands now (Move to Queue, Send
        // Now), unless it was deleted or stopped meanwhile.
        let pending: PendingPrompt
        switch handle.begin() {
        case let .post(current): pending = current
        case .cancelled, .superseded: return .withdrawn(sessionID: sessionID, created: created)
        case .stopped:
          log.info("\(sendID) stopped before it was sent")
          return failed(sessionID, created, OpenCodeClientError(message: stoppedReason))
        }
        // Like the TUI, the composer's model is applied just before the
        // prompt, never when it's picked; the server ignores an unchanged one.
        // A queued send waits behind the run, which its model mustn't switch
        // (`queuedPicks` applies it when the message starts).
        // Agent Selection: the chosen agent goes first, the same way. A
        // refused switch fails the send rather than posting it to the old agent.
        if let agent = pending.agent, agentApplied != agent, !pending.waitsBehindRun {
          handle.networkOperation.started()
          atAttempt = signals.counts
          do throws(OpenCodeClientError) {
            try await openCodeClient.switchAgent(server, sessionID, agent)
            agentApplied = agent
            skippedLastWait = false
          } catch {
            attempts += 1
            log.notice("\(sendID) couldn’t apply its agent to \(sessionID): \(error.logSummary)")
            var error = error
            if !error.isLocationMissing { error.message = "Couldn’t switch agent: \(error.message)" }
            guard await waitToRetry(error) else { return failed(sessionID, created, error) }
            handle.networkOperation.retried()
            continue
          }
        }
        if let model = pending.model, !appliedModel, !pending.waitsBehindRun {
          handle.networkOperation.started()
          atAttempt = signals.counts
          do throws(OpenCodeClientError) {
            try await openCodeClient.switchModel(server, sessionID, model)
            appliedModel = true
            skippedLastWait = false
          } catch {
            // A failed switch is a failed attempt of the send.
            attempts += 1
            log.notice("\(sendID) couldn’t apply its model to \(sessionID): \(error.logSummary)")
            var error = error
            if !error.isLocationMissing { error.message = "Couldn’t switch model: \(error.message)" }
            guard await waitToRetry(error) else { return failed(sessionID, created, error) }
            handle.networkOperation.retried()
            continue
          }
        }
        await moveBackgroundWorkIfNeeded(sessionID)
        attemptStarting()
        log.info("\(sendID) posting to \(sessionID), attempt \(attempts), \(pending.delivery.rawValue)")
        let posted: Result<Void, OpenCodeClientError> = await PromptNotification.$callbackURL.withValue(callbackURL) {
          await PromptPageContext.$current.withValue(page) {
            await PromptAutocompleteMentions.$current.withValue(pending.mentions) {
              do throws(OpenCodeClientError) {
                try await openCodeClient.sendPrompt(server, sessionID, pending.text, attachments, pending.files.compactMap(\.reference), pending.messageID, pending.delivery)
                return .success(())
              } catch {
                return .failure(error)
              }
            }
          }
        }
        let applied = appliedModel ? pending.model : nil
        guard case let .failure(error) = posted else {
          log.info("\(sendID) admitted on attempt \(attempts) in \((ContinuousClock.now - started).logSummary)")
          return await admitted(sessionID, created, appliedModel: applied)
        }
        // The POST may have been accepted even when its response was lost.
        // Reconcile the same client ID before trying again or offering a
        // retry. When no connection was made, the read can't get through either.
        if error.transport != .notSent,
           await serverHas(pending.messageID, sessionID: sessionID, server: server, client: openCodeClient) {
          log.info("\(sendID) found on the server after attempt \(attempts) failed (\(error.logSummary))")
          return await admitted(sessionID, created, appliedModel: applied)
        }
        guard await waitToRetry(error) else { return failed(sessionID, created, error) }
        handle.networkOperation.retried()
      }
    }
    return { handle in
      await NetworkRetry.$manualOperation.withValue(handle.networkOperation) {
        await NetworkRetry.$policy.withValue(.once) { await deliver(handle) }
      }
    }
  }

  /// Whether the session holds this message, delivered or still in its inbox.
  /// A failed read answers no: only a successful POST or a sighting settles it.
  nonisolated private static func serverHas(
    _ messageID: String,
    sessionID: String,
    server: OpenCodeServer,
    client: OpenCodeClient
  ) async -> Bool {
    if (try? await client.message(server, sessionID, messageID)) != nil { return true }
    let inbox = try? await client.pendingInputs(server, sessionID)
    return inbox?.contains { $0.id == messageID } == true
  }
}
