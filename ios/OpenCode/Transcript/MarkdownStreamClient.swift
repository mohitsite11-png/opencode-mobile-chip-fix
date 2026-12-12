import ComposableArchitecture
import Foundation
import Synchronization

/// Live assistant text as Markdown blocks, keyed by part ID. The event
/// batcher prepares each flushed text off the main thread (`prepare`), so the
/// reducer's `blocks` for the same text is a lookup. Any other text (a
/// reconnect, a refresh, a part opened mid-stream) projects incrementally
/// from the part's `MarkdownStream` without disturbing the batcher's.
nonisolated struct MarkdownStreamClient: Sendable {
  /// The blocks of `text`, already held back by `holdingPendingMarker` while streaming.
  var blocks: @Sendable (_ partID: String, _ text: String, _ streaming: Bool) -> [OpenCodeMarkdownBlock]
  /// Projects `text` ahead of the reducer asking for it.
  var prepare: @Sendable (_ partID: String, _ text: String, _ streaming: Bool) -> Void
}

nonisolated extension MarkdownStreamClient: DependencyKey {
  static let liveValue = Self(store: MarkdownStreamStore())
  /// Each test gets its own store, so one test's parts never answer another's.
  static var testValue: Self { Self(store: MarkdownStreamStore()) }
  static var previewValue: Self { Self(store: MarkdownStreamStore()) }

  init(store: MarkdownStreamStore) {
    self.init(
      blocks: { store.blocks(partID: $0, text: $1, streaming: $2) },
      prepare: { _ = store.blocks(partID: $0, text: $1, streaming: $2) }
    )
  }
}

nonisolated extension DependencyValues {
  var markdownStream: MarkdownStreamClient {
    get { self[MarkdownStreamClient.self] }
    set { self[MarkdownStreamClient.self] = newValue }
  }
}

/// The parts' streams and their latest projections. Parsing happens outside
/// the lock: a projection that loses a race is still returned, and its
/// stream is kept only when nothing newer was stored meanwhile and it
/// doesn't roll the stream back to an older text. A part keeps two streams,
/// since a session opened mid-reply accumulates only the text after it
/// opened while the batcher holds the whole reply; each text continues the
/// stream it shares the most with.
///
/// Up to `maximumParts` streams at once (40 subagents keep theirs), but only
/// the `maximumSettledParts` most recently used finished parts: past either,
/// the least recently used finished part goes first. A memory warning empties
/// it; a part's next text parses again from the start.
nonisolated final class MarkdownStreamStore: Sendable {
  private struct Projection: Sendable {
    var text: String
    var streaming: Bool
    var blocks: [OpenCodeMarkdownBlock]
  }

  private struct Slot: Sendable {
    var stream: MarkdownStream
    var generation = 0
    var lastUse = 0
  }

  private struct Part: Sendable {
    var slots: [Slot] = []
    /// Newest first. A batch can hold a part's text more than once.
    var recent: [Projection] = []
    var lastUse = 0
    /// Its latest projection isn't streaming.
    var isSettled: Bool { recent.first?.streaming == false }
  }

  private struct State: Sendable {
    var parts: [String: Part] = [:]
    var clock = 0
  }

  private let state = Mutex(State())
  private let maximumParts: Int
  private let maximumSettledParts: Int
  private let makeStream: @Sendable () -> MarkdownStream
  private let memoryWarning = MemoryWarningObserver()

  init(
    maximumParts: Int = 64,
    maximumSettledParts: Int = 16,
    notificationCenter: NotificationCenter = .default,
    makeStream: @escaping @Sendable () -> MarkdownStream = { MarkdownStream() }
  ) {
    self.maximumParts = maximumParts
    self.maximumSettledParts = maximumSettledParts
    self.makeStream = makeStream
    memoryWarning.start(center: notificationCenter) { [weak self] in self?.clear() }
  }

  var partCount: Int { state.withLock { $0.parts.count } }

  func clear() { state.withLock { $0.parts = [:] } }

  /// The parse cost of the stream that last projected `partID`, for the guard tests.
  func cost(partID: String) -> MarkdownStream.Cost? {
    state.withLock { $0.parts[partID]?.slots.max(by: { $0.lastUse < $1.lastUse })?.stream.cost }
  }

  func blocks(partID: String, text: String, streaming: Bool) -> [OpenCodeMarkdownBlock] {
    let found: (slots: [Slot], hit: [OpenCodeMarkdownBlock]?) = state.withLock { state in
      state.clock += 1
      state.parts[partID, default: Part()].lastUse = state.clock
      let part = state.parts[partID]!
      let hit = part.recent.first { $0.streaming == streaming && Self.sameUTF8($0.text, text) }
      return (part.slots, hit?.blocks)
    }
    if let hit = found.hit { return hit }
    // The stream whose committed units this text keeps, or one it extends.
    var best: Int?
    var bestScore = (committed: 0, shared: 0)
    for (index, slot) in found.slots.enumerated() {
      let reuse = slot.stream.reuse(for: text)
      guard reuse.committed > 0 || reuse.shared == slot.stream.text.utf8.count else { continue }
      if best == nil || (reuse.committed, reuse.shared) > bestScore { (best, bestScore) = (index, (reuse.committed, reuse.shared)) }
    }
    var stream = best.map { found.slots[$0].stream } ?? makeStream()
    let blocks = stream.update(text, streaming: streaming)
    state.withLock { state in
      guard var part = state.parts[partID] else { return }
      state.clock += 1
      if let best, best < part.slots.count {
        // Keep the newer stream when an older text was asked for after it.
        let stored = part.slots[best].stream.text
        let older = text.utf8.count < stored.utf8.count && MarkdownStream.commonUTF8Prefix(stored, text) == text.utf8.count
        if part.slots[best].generation == found.slots[best].generation, !older {
          part.slots[best].stream = stream
          part.slots[best].generation += 1
        }
        part.slots[best].lastUse = state.clock
      } else if best != nil {
        // The part was dropped and started again meanwhile.
      } else if part.slots.count < 2 {
        part.slots.append(Slot(stream: stream, lastUse: state.clock))
      } else if let stale = part.slots.indices.min(by: { part.slots[$0].lastUse < part.slots[$1].lastUse }) {
        part.slots[stale] = Slot(stream: stream, generation: part.slots[stale].generation + 1, lastUse: state.clock)
      }
      part.recent.insert(Projection(text: text, streaming: streaming, blocks: blocks), at: 0)
      if part.recent.count > 3 { part.recent.removeLast() }
      state.parts[partID] = part
      trim(&state)
    }
    return blocks
  }

  private func trim(_ state: inout State) {
    while true {
      let settled = state.parts.filter(\.value.isSettled)
      guard settled.count > maximumSettledParts || state.parts.count > maximumParts else { return }
      let pool = settled.isEmpty ? state.parts : settled
      guard let oldest = pool.min(by: { $0.value.lastUse < $1.value.lastUse })?.key else { return }
      state.parts[oldest] = nil
    }
  }

  private static func sameUTF8(_ a: String, _ b: String) -> Bool {
    a.utf8.count == b.utf8.count && MarkdownStream.commonUTF8Prefix(a, b) == a.utf8.count
  }
}
