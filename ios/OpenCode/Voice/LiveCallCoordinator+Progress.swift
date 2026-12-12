import Foundation

/// The spoken "still working" line (`VoiceProgressLine`): once a delegation
/// has been out `liveProgress.firstAfter` with nobody speaking for
/// `liveProgress.quiet`, the voice agent says what the work is doing. Once,
/// then once more after `liveProgress.again`. It goes as commentary on the
/// delegation (the Live docs' "still working" update).
///
/// A line never waits in a queue: it goes out only when the channel is free
/// (nobody speaking, nothing held or sending ahead of it), straight from the
/// send slot, and otherwise waits on its own timer and is built afresh. If
/// it can't go, it's dropped: a stale line is fine to lose, never to speak
/// after the result.
extension LiveCallCoordinator {
  /// A delegation's request settled: its line is due from now.
  func startProgressLine(_ id: String, at now: ContinuousClock.Instant) {
    guard timing.liveProgress.firstAfter > .zero, !finished else { return }
    progressLines[id] = VoiceProgressLine.Tracker(delegatedAt: now)
    scheduleProgressLine(id)
  }

  /// What the work is doing now, from its running tools (nil: nothing named).
  func noteProgressActivity(callID: String, activity: String?) {
    guard progressLines[callID] != nil else { return }
    progressLines[callID]?.activity = activity
  }

  /// The result landed, the work was dropped, or the delegator spoke its own
  /// status (`ios_voice_say`): no line is due.
  func stopProgressLine(_ id: String) {
    progressTasks.removeValue(forKey: id)?.cancel()
    progressLines.removeValue(forKey: id)
  }

  /// When anyone last spoke: now while the voice agent is speaking. A
  /// commentary append just sent (a result, a notice, another line) is
  /// speech about to start.
  private var progressSpeechAt: ContinuousClock.Instant? {
    if quietGate.assistantSpeaking || assistantAudioPlaying { return clock.now() }
    let lines = progressLines.values.compactMap(\.lastLineAt)
    return ([quietGate.lastAssistantSpeechAt, quietGate.lastUserSpeechAt, quietGate.lastUserVoiceAt, lastCommentarySentAt] + lines)
      .compactMap(\.self).max()
  }

  private func scheduleProgressLine(_ id: String, at deadline: ContinuousClock.Instant? = nil) {
    progressTasks.removeValue(forKey: id)?.cancel()
    guard !finished, let tracker = progressLines[id],
          let due = deadline ?? VoiceProgressLine.due(tracker, lastSpeechAt: progressSpeechAt, timing: timing.liveProgress)
    else { return }
    progressTasks[id] = Task { [weak self, clock] in
      try? await clock.sleep(until: due)
      guard !Task.isCancelled else { return }
      await self?.progressLineDue(id)
    }
  }

  private func progressLineDue(_ id: String) async {
    progressTasks.removeValue(forKey: id)
    guard !finished, let tracker = progressLines[id],
          let due = VoiceProgressLine.due(tracker, lastSpeechAt: progressSpeechAt, timing: timing.liveProgress)
    else { return }
    let now = clock.now()
    // Someone spoke while it waited: it waits for the quiet again.
    guard due <= now else {
      scheduleProgressLine(id)
      return
    }
    // Something else has the channel: look again once it's free, without
    // counting a line or keeping what it would have said.
    if let wait = channelDelay(for: .progress, at: now) {
      scheduleProgressLine(id, at: now + wait)
      return
    }
    guard await acquireSendSlot() else { return }
    defer { releaseSendSlot() }
    // Waiting for the slot, the result may have landed or someone spoken.
    let sendAt = clock.now()
    guard !finished, var current = progressLines[id] else { return }
    if let due = VoiceProgressLine.due(current, lastSpeechAt: progressSpeechAt, timing: timing.liveProgress), due > sendAt {
      scheduleProgressLine(id)
      return
    }
    if let wait = channelDelay(for: .progress, at: sendAt, holdingSlot: true) {
      scheduleProgressLine(id, at: sendAt + wait)
      return
    }
    guard let socket = active else { return }
    current.spoken += 1
    current.lastLineAt = sendAt
    progressLines[id] = current
    let out = ReplyWatch.milliseconds(sendAt - current.delegatedAt)
    // Bound to its open client delegation when GPT-Live knows it; a
    // Responses delegation, a reconnect's orphan, or a delegation the call
    // made for a claim takes no ID.
    let append = PendingAppend(
      role: .progress,
      kind: .commentary,
      delegationID: openDelegations.contains(id) ? id : nil,
      content: VoiceProgressLine.instruction(activity: current.activity),
      origin: id,
      socketID: socket.id
    )
    do {
      try await sendAppendThrowing(append, on: socket.connection)
      droppingAssistantSpeech = false
      voiceLog.info("Progress line \(current.spoken) after \(out)ms")
      callLogMarker("Progress line \(current.spoken), \(out)ms into the delegation: \(current.activity ?? "no named tool running")")
      voiceCallLog.noteCurrent(.injected, append.content)
    } catch {
      voiceLog.notice("Progress line \(current.spoken) dropped: its send failed")
    }
    scheduleProgressLine(id)
  }
}
