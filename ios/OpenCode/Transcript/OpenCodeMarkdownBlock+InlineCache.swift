import Foundation
import Synchronization

nonisolated extension OpenCodeMarkdownBlock {
  /// Inline parsing is a pure function of its source. Share only those results,
  /// not block structure: a later character can still turn prose into a table.
  /// Each table is bounded by entries and source bytes (its values grow with
  /// their source), and a memory warning empties all three.
  final class InlineCache: Sendable {
    static let shared = InlineCache()

    struct Entry: Sendable {
      var attributed: AttributedString
      var cardFiles: [AgentFileReference]
    }

    enum SegmentItem: Sendable {
      case block(Kind, cardFiles: [AgentFileReference])
      case cardFiles([AgentFileReference])
    }

    struct TableRowEntry: Sendable {
      var cells: [AttributedString]
      var cardFiles: [AgentFileReference]
    }

    private struct Table<Value: Sendable>: Sendable {
      var values: [Data: Value] = [:]
      var order: [Data] = []
      var bytes = 0


      mutating func insert(_ value: Value, for key: Data, maximumEntries: Int, maximumBytes: Int) {
        guard values[key] == nil else { return }
        while values.count >= maximumEntries || bytes + key.count > maximumBytes {
          let evicted = order.removeFirst()
          values[evicted] = nil
          bytes -= evicted.count
        }
        values[key] = value
        order.append(key)
        bytes += key.count
      }
    }

    private struct Storage {
      // Swift String equality folds canonically equivalent Unicode. File-link
      // URLs and copied text must keep the actual source encoding instead.
      var inlines = Table<Entry>()
      var segments = Table<[SegmentItem]>()
      var tableRows = Table<TableRowEntry>()
    }

    private let storage = Mutex(Storage())
    private let maximumEntries: Int
    private let maximumSourceBytes: Int
    private let memoryWarning = MemoryWarningObserver()

    init(maximumEntries: Int = 512, maximumSourceBytes: Int = 128 * 1024, notificationCenter: NotificationCenter = .default) {
      precondition(maximumEntries >= 0 && maximumSourceBytes >= 0)
      self.maximumEntries = maximumEntries
      self.maximumSourceBytes = maximumSourceBytes
      memoryWarning.start(center: notificationCenter) { [weak self] in self?.clear() }
    }

#if DEBUG
    var entryCount: Int { storage.withLock { $0.inlines.values.count } }
    var retainedSourceBytes: Int { storage.withLock { $0.inlines.bytes } }
    /// Entries across all three tables.
    var allEntryCount: Int { storage.withLock { $0.inlines.values.count + $0.segments.values.count + $0.tableRows.values.count } }
#endif

    /// Every table goes, capacity too: a cleared cache holds nothing.
    func clear() {
      storage.withLock { $0 = Storage() }
    }

    func parse(_ text: String) -> Entry {
      let bytes = text.utf8.count
      guard maximumEntries > 0, bytes <= maximumSourceBytes else { return uncachedInlineEntry(text) }
      let key = Data(text.utf8)
      if let hit = storage.withLock({ $0.inlines.values[key] }) { return hit }
      // REST decoding and live projection can miss simultaneously. Neither
      // holds the lock while parsing; a duplicate miss is harmless.
      let parsed = uncachedInlineEntry(text)
      storage.withLock { $0.inlines.insert(parsed, for: key, maximumEntries: maximumEntries, maximumBytes: maximumSourceBytes) }
      return parsed
    }

    func parseCompletedSegment(_ segment: String) -> [SegmentItem] {
      let bytes = segment.utf8.count
      guard maximumEntries > 0, bytes <= maximumSourceBytes else {
        return OpenCodeMarkdownBlock.parseTextSegment(from: segment, cache: self)
      }
      let key = Data(segment.utf8)
      if let hit = storage.withLock({ $0.segments.values[key] }) { return hit }
      let parsed = OpenCodeMarkdownBlock.parseTextSegment(from: segment, cache: self)
      storage.withLock { $0.segments.insert(parsed, for: key, maximumEntries: maximumEntries, maximumBytes: maximumSourceBytes) }
      return parsed
    }

    func parseTableRow(_ line: String) -> TableRowEntry {
      let bytes = line.utf8.count
      guard maximumEntries > 0, bytes <= maximumSourceBytes else {
        return OpenCodeMarkdownBlock.uncachedTableRow(line, cache: self)
      }
      let key = Data(line.utf8)
      if let hit = storage.withLock({ $0.tableRows.values[key] }) { return hit }
      let parsed = OpenCodeMarkdownBlock.uncachedTableRow(line, cache: self)
      storage.withLock { $0.tableRows.insert(parsed, for: key, maximumEntries: maximumEntries, maximumBytes: maximumSourceBytes) }
      return parsed
    }
  }
}
