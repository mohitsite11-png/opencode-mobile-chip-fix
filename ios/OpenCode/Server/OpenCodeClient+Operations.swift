import Foundation
import Synchronization

nonisolated extension OpenCodeClient {
  /// A voice call's steer moves the session's blocking shells to
  /// the background first, so the agent reads it next. Silent and tried once;
  /// the steer goes either way, and an idle session makes it a no-op. Once
  /// really means once: under the request policy a move that never left would
  /// be tried again for 30 s, holding the steer back that long.
  func moveToBackgroundBeforeSteer(_ server: OpenCodeServer, _ sessionID: String) async {
    await NetworkRetry.$policy.withValue(.once) { _ = try? await moveToBackground(server, sessionID) }
  }

  /// Whether the session holds this prompt, delivered or still in its
  /// inbox. Throws when it couldn't be read.
  func holdsPrompt(_ server: OpenCodeServer, _ sessionID: String, _ messageID: String) async throws(OpenCodeClientError) -> Bool {
    if (try? await message(server, sessionID, messageID)) != nil { return true }
    return try await pendingInputs(server, sessionID).contains { $0.id == messageID }
  }

  /// Sends a prompt under one ID for every attempt and, when its sending
  /// ends in doubt (the connection broke or timed out after it went out, on
  /// any attempt), reads it back by that ID, once and briefly, before calling
  /// it a failure, as the outbox does. Unseen, the error names the prompt
  /// (`unconfirmedPromptID`) and says it may have arrived: sending it again
  /// would make a second copy. A caller that may send the same prompt again
  /// passes its own stable `messageID`, which the server admits once. Returns
  /// the prompt's ID.
  func sendPromptConfirming(
    _ server: OpenCodeServer,
    _ sessionID: String,
    _ text: String,
    _ delivery: OpenCodeDelivery,
    files: [OpenCodeFileReference] = [],
    attachments: [OpenCodeOutgoingAttachment] = [],
    readBack: Duration = .milliseconds(1500),
    messageID: String? = nil
  ) async throws(OpenCodeClientError) -> String {
    let messageID = messageID ?? ServerIDClient.currentMessageID()
    let sent: Result<String, OpenCodeClientError> = await PromptMessageID.$current.withValue(messageID) {
      do throws(OpenCodeClientError) {
        if files.isEmpty, attachments.isEmpty { return .success(try await sendDeliveredPrompt(server, sessionID, text, delivery)) }
        try await sendPrompt(server, sessionID, text, attachments, files, messageID, delivery)
        return .success(messageID)
      } catch {
        return .failure(error)
      }
    }
    guard case var .failure(error) = sent else { return try sent.get() }
    guard error.mayHaveReachedServer else { throw error }
    let held = await RetryBudget.bounded(readBack) {
      await NetworkRetry.$policy.withValue(.once) { try? await holdsPrompt(server, sessionID, messageID) }
    } ?? nil
    if held == true { return messageID }
    // Not seen yet isn't proof it won't land: the server may still be
    // admitting it.
    error.unconfirmedPromptID = messageID
    error.message = "The connection dropped after the message was sent, so it may have arrived."
    throw error
  }

  /// Fetches a server's Home snapshot and resolves any unattributed active
  /// session parent chains before returning, preserving the single-step
  /// attributed snapshot contract for other-server drawer lists and voice
  /// session listings while the active `HomeFeature` uses the fast
  /// publish-first `homeSnapshot`.
  func completeHomeSnapshot(
    _ server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot {
    var snapshot = try await homeSnapshot(server)
    let roots = Set(snapshot.sessions.map(\.id))
    let knownParents = snapshot.activeSessionParents ?? [:]
    let hasUnattributedActive = snapshot.activeSessionIDs.contains {
      !roots.contains(SessionActivity.root(of: $0, parents: knownParents))
    }
    guard hasUnattributedActive else { return snapshot }
    let resolved = try await activeSessionParents(server, snapshot.activeSessionIDs, snapshot.sessions.map(\.id))
    if !resolved.isEmpty {
      var merged = knownParents
      for (child, parent) in resolved { merged[child] = parent }
      snapshot.activeSessionParents = merged
    }
    return snapshot
  }

  /// Fetches a session's transcript window and derives its context usage from
  /// the first 8 messages of the same `/api/session/{id}/message` response so
  /// page refreshes never issue a second parallel message fetch. When a test
  /// stubs `transcript` without decoding a wire payload, falls back to
  /// `contextUsage`.
  func transcriptWithContextUsageAndCursor(
    _ server: OpenCodeServer,
    _ sessionID: String,
    _ limit: Int
  ) async throws(OpenCodeClientError) -> (
    items: [OpenCodeTranscriptItem],
    context: OpenCodeContextReading,
    pageCursor: SessionFeature.AuthoritativeRefresh.PageCursor?
  ) {
    let capture = TranscriptContextCapture()
    let fetched: Result<[OpenCodeTranscriptItem], OpenCodeClientError> = await TranscriptContextCapture.$current.withValue(capture) {
      do throws(OpenCodeClientError) {
        return .success(try await transcript(server, sessionID, limit))
      } catch {
        return .failure(error)
      }
    }
    let items = try fetched.get()
    if let captured = capture.take() {
      return (items, captured.reading, captured.pageCursor)
    }
    let fallback = (try? await contextUsage(server, sessionID)) ?? .inconclusive
    return (items, fallback, nil)
  }

  func replyForm(
    _ server: OpenCodeServer,
    _ sessionID: String,
    _ formID: String,
    _ answer: [String: OpenCodeFormValue],
    directory: String?
  ) async throws(OpenCodeClientError) {
    let outcome: Result<Void, OpenCodeClientError> = await FormLocationDirectory.$current.withValue(directory) {
      do throws(OpenCodeClientError) {
        try await replyForm(server, sessionID, formID, answer)
        return .success(())
      } catch {
        return .failure(error)
      }
    }
    try outcome.get()
  }

  func cancelForm(
    _ server: OpenCodeServer,
    _ sessionID: String,
    _ formID: String,
    _ message: String?,
    directory: String?
  ) async throws(OpenCodeClientError) {
    let outcome: Result<Void, OpenCodeClientError> = await FormLocationDirectory.$current.withValue(directory) {
      do throws(OpenCodeClientError) {
        try await cancelForm(server, sessionID, formID, message)
        return .success(())
      } catch {
        return .failure(error)
      }
    }
    try outcome.get()
  }
}

/// The directory a `"global"` (MCP elicitation) form reply or cancellation
/// targets, since the server routes `"global"` forms by `location[directory]`
/// rather than a session record.
nonisolated enum FormLocationDirectory {
  @TaskLocal static var current: String?
}

nonisolated final class TranscriptContextCapture: Sendable {
  @TaskLocal static var current: TranscriptContextCapture?
  struct Captured: Sendable {
    var reading: OpenCodeContextReading
    var pageCursor: SessionFeature.AuthoritativeRefresh.PageCursor
  }
  private let captured = Mutex<Captured?>(nil)

  func record(_ value: OpenCodeContextReading, nextCursor: String?) {
    captured.withLock {
      $0 = Captured(reading: value, pageCursor: .init(next: nextCursor))
    }
  }

  func take() -> Captured? {
    captured.withLock { $0 }
  }
}

/// The ID a prompt sent with `sendDeliveredPrompt` is admitted under, when
/// the caller needs to know it before the answer (to read it back after a
/// lost response). Unset, each call makes a fresh one.
nonisolated enum PromptMessageID {
  @TaskLocal static var current: String?
}
