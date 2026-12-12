import Foundation

/// Priority and channel-hold role for an outbound GPT-Live frame.
nonisolated enum LiveOutboundRole: Equatable, Sendable {
  /// A delegation's own answer: ordered ahead of announcements and context,
  /// waits only on active speech, and protects its speech once delivered.
  case answer(readyAt: ContinuousClock.Instant, delegatedAt: ContinuousClock.Instant?)
  /// Spoken news nobody is waiting on in this turn (`announce` or unbound
  /// non-answer commentary).
  case announcement(id: String?, sessionID: String?, promptIDs: [String], enqueuedAt: ContinuousClock.Instant)
  /// Session context (`session.instructions.append`), coalesced on retarget.
  case context
  /// Ephemeral progress line (`VoiceProgressLine`), never stored in the queue.
  case progress
}

/// Distinguishes inert context instructions from unbound results/notices that
/// must be spoken aloud when `unboundSpeechUsesInstructions` rewrites them onto
/// `session.instructions.append`.
nonisolated enum LiveInstructionIntent: Equatable, Sendable {
  case silentContext
  case spokenDirective
}

nonisolated struct LiveOutboundItem: Equatable, Sendable {
  struct Answer: Equatable, Sendable {
    var readyAt: ContinuousClock.Instant
    var delegatedAt: ContinuousClock.Instant?
  }

  var role: LiveOutboundRole
  var kind: LiveAppendKind
  var delegationID: String?
  var content: String
  var enqueuedAt: ContinuousClock.Instant? = nil
  /// Set on ephemeral progress lines so `VoiceResultRecord` ignores them.
  var origin: String? = nil
  /// The socket `delegationID` belongs to; cleared if sent on another socket.
  var socketID: Int? = nil
  /// Queued while disconnected/attaching or requeued from a failed send.
  var fromEarlierSocket = false
  /// Prevents immediate retry on the same broken socket before it closes.
  var afterSocketID: Int? = nil

  var instructionIntent: LiveInstructionIntent {
    kind == .commentary ? .spokenDirective : .silentContext
  }

  var answer: Answer? {
    if case let .answer(readyAt, delegatedAt) = role {
      return Answer(readyAt: readyAt, delegatedAt: delegatedAt)
    }
    return nil
  }

  var isAnswer: Bool { answer != nil }
}

/// Single outbound queue for GPT-Live appends across quiet holds, background
/// announcements, and socket reconnects. Answers sit ahead of announcements,
/// context, and wire closures while preserving chunk order within each role.
nonisolated struct LiveOutboundQueue: Equatable, Sendable {
  private(set) var items: [LiveOutboundItem] = []

  var isEmpty: Bool { items.isEmpty }
  var count: Int { items.count }

  var oldestAnnouncementAt: ContinuousClock.Instant? {
    items.lazy.compactMap { item -> ContinuousClock.Instant? in
      if case let .announcement(_, _, _, enqueuedAt) = item.role { return enqueuedAt }
      return nil
    }.min()
  }

  /// Earliest timestamp among queued answers and announcements, so a freshly
  /// completed answer never waits longer on chatter than an older result.
  var oldestResultAt: ContinuousClock.Instant? {
    items.lazy.compactMap { item -> ContinuousClock.Instant? in
      switch item.role {
      case let .answer(readyAt, _): readyAt
      case let .announcement(_, _, _, enqueuedAt): enqueuedAt
      case .context, .progress: nil
      }
    }.min()
  }

  func hasAnswers(forSocket socketID: Int?) -> Bool {
    items.contains { $0.afterSocketID != socketID && $0.isAnswer }
  }

  func hasEligibleItems(forSocket socketID: Int?) -> Bool {
    items.contains { $0.afterSocketID != socketID }
  }

  mutating func enqueue(_ newItems: [LiveOutboundItem], at now: ContinuousClock.Instant? = nil) {
    for var item in newItems {
      if item.enqueuedAt == nil, let now { item.enqueuedAt = now }
      if item.isAnswer {
        let index = items.firstIndex { !$0.isAnswer } ?? items.endIndex
        items.insert(item, at: index)
      } else {
        items.append(item)
      }
    }
  }

  mutating func requeueFront(_ rest: [LiveOutboundItem]) {
    guard !rest.isEmpty else { return }
    if rest[0].isAnswer {
      items.insert(contentsOf: rest, at: 0)
    } else {
      let index = items.firstIndex { !$0.isAnswer } ?? items.endIndex
      items.insert(contentsOf: rest, at: index)
    }
  }

  /// Roles that determine when the flush timer next wakes on `socketID`.
  /// When an eligible answer is queued, nothing lower-priority may pass it.
  func candidateRoles(forSocket socketID: Int) -> [LiveOutboundRole] {
    if let firstAnswer = items.first(where: { $0.afterSocketID != socketID && $0.isAnswer }) {
      return [firstAnswer.role]
    }
    return items.lazy.filter { $0.afterSocketID != socketID }.map(\.role)
  }

  /// Pops the next ready batch for `socketID`: either one whole answer's
  /// chunks (stopping so `answerProtection` takes effect before trailing
  /// notices), or all ready non-answer items in FIFO order.
  mutating func popReadyBatch(
    forSocket socketID: Int,
    isReady: (LiveOutboundRole) -> Bool
  ) -> [LiveOutboundItem] {
    if let firstIndex = items.firstIndex(where: { $0.afterSocketID != socketID && $0.isAnswer }) {
      let target = items[firstIndex].answer
      guard isReady(items[firstIndex].role) else { return [] }
      var batch: [LiveOutboundItem] = []
      var index = firstIndex
      while index < items.count {
        let item = items[index]
        if item.afterSocketID != socketID, item.answer == target {
          batch.append(items.remove(at: index))
        } else if item.isAnswer {
          break
        } else {
          break
        }
      }
      return batch
    }

    var batch: [LiveOutboundItem] = []
    var index = 0
    while index < items.count {
      let item = items[index]
      if item.afterSocketID != socketID, isReady(item.role) {
        batch.append(items.remove(at: index))
      } else {
        index += 1
      }
    }
    return batch
  }

  mutating func cancelAnnouncements(promptIDs answered: Set<String>) -> Int {
    let before = items.count
    items.removeAll { item in
      guard case let .announcement(_, _, ids, _) = item.role else { return false }
      return !ids.isEmpty && ids.allSatisfy(answered.contains)
    }
    return before - items.count
  }

  /// Deduped result summaries queued in `outbound` that have not yet been
  /// delivered to a live socket, for seeding a replacement session.
  var unreadResultEntries: [String] {
    var seen: Set<String> = []
    var entries: [String] = []
    for item in items where item.kind == .commentary && item.origin == nil {
      let entry = VoiceResultRecord.entry(from: item.content)
      if !entry.isEmpty, seen.insert(entry).inserted {
        entries.append(entry)
      }
    }
    return entries
  }

  mutating func detachFromRetiredSocket(activeSocketID: Int?) {
    for index in items.indices {
      if let socketID = items[index].socketID, socketID != activeSocketID {
        items[index].delegationID = nil
        items[index].fromEarlierSocket = true
      }
    }
  }
  mutating func dropContext() -> Int {
    let before = items.count
    items.removeAll { $0.role == .context }
    return before - items.count
  }

  mutating func removeAll() {
    items.removeAll()
  }
}
