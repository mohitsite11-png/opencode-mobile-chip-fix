import Foundation

/// The recorder's events, oldest first, kept in fixed-size chunks so that
/// dropping the oldest never shifts the rest. A flat array's `removeFirst`
/// moved every remaining event (about 2.7 MB at the 5,000 cap) on each new
/// one once the recorder was full. Here an append writes one slot, dropping
/// the oldest advances an offset, and a spent chunk goes as one pointer.
/// Copying it is cheap too: a snapshot shares the chunks, and the next append
/// copies at most the last one.
nonisolated struct DiagnosticsTimeline: Sendable {
  static let chunkSize = 256

  private var chunks: [[DiagnosticsEvent]] = []
  /// Index of the oldest kept event in `chunks[0]`.
  private var start = 0
  private(set) var count = 0

  var isEmpty: Bool { count == 0 }
  var first: DiagnosticsEvent? { isEmpty ? nil : chunks[0][start] }

  /// Events held, kept or already dropped from the first chunk: never more
  /// than `count` plus one chunk.
  var storedCount: Int { chunks.reduce(0) { $0 + $1.count } }

  mutating func append(_ event: DiagnosticsEvent) {
    if let last = chunks.indices.last, chunks[last].count < Self.chunkSize {
      chunks[last].append(event)
    } else {
      var chunk: [DiagnosticsEvent] = []
      chunk.reserveCapacity(Self.chunkSize)
      chunk.append(event)
      chunks.append(chunk)
    }
    count += 1
  }

  mutating func removeFirst(_ k: Int) {
    var k = min(max(0, k), count)
    count -= k
    while k > 0 {
      let left = chunks[0].count - start
      if k < left {
        start += k
        return
      }
      chunks.removeFirst()
      start = 0
      k -= left
    }
  }

  /// Drops the oldest events while `predicate` holds for them.
  mutating func removeFirst(while predicate: (DiagnosticsEvent) -> Bool) {
    while let first, predicate(first) { removeFirst(1) }
  }

  mutating func removeAll() { self = .init() }

  mutating func removeExcerpts() {
    for chunk in chunks.indices {
      for index in chunks[chunk].indices where chunks[chunk][index].excerpt != nil {
        chunks[chunk][index].excerpt = nil
      }
    }
  }

  /// The kept events as one array, oldest first.
  var events: [DiagnosticsEvent] {
    guard let head = chunks.first else { return [] }
    var events: [DiagnosticsEvent] = []
    events.reserveCapacity(count)
    events.append(contentsOf: head[start...])
    for chunk in chunks.dropFirst() { events.append(contentsOf: chunk) }
    return events
  }
}
