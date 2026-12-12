import Foundation

/// Streaming Markdown that parses each completed block once (the desktop
/// app's `markdown-stream` design, ported to `OpenCodeMarkdownBlock`'s
/// grammar). The text splits into units at points where the parser's state
/// is clean: a closed code fence, or a blank line followed by a line that
/// resets every open list. A unit is committed only once the bytes after it
/// prove its boundary, then parsed once and kept; an update reuses every
/// committed unit whose proof the new text still shares and re-parses only
/// the live tail, healing its last block (`MarkdownTailHeal`) while it streams.
/// Display math and code fences never span a boundary, so they're never cut.
///
/// The result always equals `OpenCodeMarkdownBlock.blocks(from:)` of the same
/// text when it isn't streaming (`MarkdownStreamTests`).
nonisolated struct MarkdownStream: Sendable {
  typealias Item = OpenCodeMarkdownBlock.InlineCache.SegmentItem

  /// What the last update parsed: the guard tests' and nightly metric's evidence.
  struct Cost: Equatable, Sendable {
    /// Units committed (and parsed) by this update, as UTF-8 ranges.
    var committed: [Range<Int>] = []
    /// The live tail re-parsed by this update.
    var tail: Range<Int> = 0..<0
    /// UTF-8 bytes handed to the parser: new units plus the tail.
    var parsedUTF8 = 0
    /// Where this update's own work began: the end of the reused units.
    var reusedUTF8 = 0
  }

  private struct Unit: Sendable {
    var range: Range<Int>
    /// The bytes before this offset decided the boundary.
    var proofEnd: Int
    var items: [Item]
  }

  private let inlineCache: OpenCodeMarkdownBlock.InlineCache?
  private let parseUnit: @Sendable (String) -> [Item]
  private var source = ""
  private var units: [Unit] = []
  private var committedBlocks: [OpenCodeMarkdownBlock] = []
  private var committedFiles = Set<String>()
  /// The open fence's highlight, reused as it grows and when it closes.
  private var liveCode: OpenCodeMarkdownBlock.HighlightedCode?
  private(set) var cost = Cost()

  /// `parseUnit` parses one completed unit; tests count its calls.
  init(
    inlineCache: OpenCodeMarkdownBlock.InlineCache? = .shared,
    parseUnit: (@Sendable (String) -> [Item])? = nil
  ) {
    self.inlineCache = inlineCache
    self.parseUnit = parseUnit ?? { text in
      inlineCache?.parseCompletedSegment(text) ?? OpenCodeMarkdownBlock.parseTextSegment(from: text, cache: nil)
    }
  }

  /// The UTF-8 length of the committed prefix.
  var committedUTF8: Int { units.last?.range.upperBound ?? 0 }
  /// The text of the last update.
  var text: String { source }
#if DEBUG
  /// How many leading blocks come from committed units.
  var committedBlockCount: Int { committedBlocks.count }
#endif

  /// How much of the last text `text` shares, and how many committed bytes
  /// an update to it would keep.
  func reuse(for text: String) -> (shared: Int, committed: Int) {
    let shared = Self.commonUTF8Prefix(source, text)
    return (shared, units.last(where: { $0.proofEnd <= shared })?.range.upperBound ?? 0)
  }

  /// The blocks of `text`. `streaming` heals the live tail's last block.
  mutating func update(_ text: String, streaming: Bool) -> [OpenCodeMarkdownBlock] {
    var text = text
    text.makeContiguousUTF8()
    cost = Cost()
    let shared = Self.commonUTF8Prefix(source, text)
    var keep = units.count
    while keep > 0, units[keep - 1].proofEnd > shared { keep -= 1 }
    if keep < units.count {
      units.removeSubrange(keep...)
      committedBlocks.removeAll(keepingCapacity: true)
      committedFiles.removeAll()
      for unit in units {
        OpenCodeMarkdownBlock.appendSegmentItems(unit.items, into: &committedBlocks, seenFiles: &committedFiles)
      }
    }
    source = text
    cost.reusedUTF8 = committedUTF8
    let tail: String = text.utf8.withContiguousStorageIfAvailable { bytes in
      commit(bytes)
      return String(decoding: bytes[committedUTF8...], as: UTF8.self)
    } ?? String(text.utf8.dropFirst(committedUTF8))!
    cost.tail = committedUTF8..<text.utf8.count
    var blocks = committedBlocks
    var files = committedFiles
    OpenCodeMarkdownBlock.appendSegmentItems(parseTail(tail, streaming: streaming), into: &blocks, seenFiles: &files)
    return blocks
  }

  // MARK: Committing

  /// Commits every unit after the committed prefix whose boundary the bytes prove.
  private mutating func commit(_ bytes: UnsafeBufferPointer<UInt8>) {
    var position = committedUTF8
    while position < bytes.count {
      let fence = Self.nextFence(in: bytes, from: position)
      let limit: Int = switch fence {
      case let .fence(start, _)?: start
      case let .unsafe(start)?: start
      case nil: bytes.count
      }
      position = commitChunks(bytes, from: position, before: limit)
      // The segment ends at a fence only when the run is whole: a later byte
      // could still lengthen it, or join it to a combining mark.
      guard case let .fence(start, runEnd)? = fence, runEnd < bytes.count else { return }
      if start > position {
        append(Unit(range: position..<start, proofEnd: runEnd + 1, items: parse(bytes, position..<start)))
        position = start
      }
      // An open fence stays in the tail, which starts at its backticks.
      guard case let .fence(close, closeRunEnd)? = Self.nextFence(in: bytes, from: start + 3),
            closeRunEnd < bytes.count else { return }
      let segment = String(decoding: bytes[(start + 3)..<close], as: UTF8.self)
      append(Unit(range: start..<(close + 3), proofEnd: closeRunEnd + 1, items: codeItems(segment, closed: true)))
      cost.parsedUTF8 += close - start - 3
      position = close + 3
    }
  }

  /// Commits the chunks of the text segment from `start` that end at a
  /// boundary line wholly before `limit`; returns where the next one starts.
  private mutating func commitChunks(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, before limit: Int) -> Int {
    var chunkStart = start
    var lineStart = start
    var previousBlank = false
    // A display-math opener since the last blank line: the lines after it
    // may still belong to it (`MathSyntax.display`).
    var mathOpen = false
    var index = start
    while index < limit {
      // `split(separator: "\n")` splits on the Character "\n": never inside "\r\n".
      guard bytes[index] == 0x0A, index == 0 || bytes[index - 1] != 0x0D else {
        index += 1
        continue
      }
      let line = lineStart..<index
      let blank = Self.isBlank(bytes, line)
      if lineStart > chunkStart, !blank, !mathOpen,
         Self.startsCleanly(bytes, line, afterBlank: previousBlank) {
        append(Unit(range: chunkStart..<lineStart, proofEnd: index + 1, items: parse(bytes, chunkStart..<lineStart)))
        chunkStart = lineStart
      }
      if blank {
        mathOpen = false
      } else if Self.opensMath(bytes, line) {
        mathOpen = true
      }
      previousBlank = blank
      index += 1
      lineStart = index
    }
    return chunkStart
  }

  private mutating func append(_ unit: Unit) {
    var unit = unit
    unit.proofEnd = max(unit.proofEnd, units.last?.proofEnd ?? 0)
    units.append(unit)
    cost.committed.append(unit.range)
    OpenCodeMarkdownBlock.appendSegmentItems(unit.items, into: &committedBlocks, seenFiles: &committedFiles)
  }

  private mutating func parse(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> [Item] {
    cost.parsedUTF8 += range.count
    return parseUnit(String(decoding: bytes[range], as: UTF8.self))
  }

  // MARK: The tail

  /// The tail starts where the parser's state is clean, so it parses exactly
  /// as `OpenCodeMarkdownBlock.blocks(from:)` would parse it alone.
  private mutating func parseTail(_ tail: String, streaming: Bool) -> [Item] {
    let segments = OpenCodeMarkdownBlock.codeFenceSegments(in: tail)
    var items: [Item] = []
    for (index, segment) in segments.enumerated() {
      let closed = index + 1 < segments.count
      if index.isMultiple(of: 2) {
        let source = streaming && !closed ? MarkdownTailHeal.healLastBlock(segment) : segment
        cost.parsedUTF8 += source.utf8.count
        items += OpenCodeMarkdownBlock.parseTextSegment(from: source, cache: inlineCache)
      } else {
        cost.parsedUTF8 += segment.utf8.count
        items += codeItems(segment, closed: closed)
      }
    }
    return items
  }

  private mutating func codeItems(_ segment: String, closed: Bool) -> [Item] {
    let (language, code) = OpenCodeMarkdownBlock.fence(segment)
    guard !code.isEmpty else { return [] }
    if closed, language?.lowercased() == "mermaid" {
      MermaidLayout.warm(code)
      return [.block(.mermaid(code), cardFiles: [])]
    }
    let highlighted: OpenCodeMarkdownBlock.HighlightedCode
    if let live = liveCode, live.language == language, live.source.utf8.elementsEqual(code.utf8) {
      highlighted = live
    } else if let live = liveCode, live.language == language, live.safePrefixUTF8Count > 0,
              code.utf8.count >= live.safePrefixUTF8Count,
              code.utf8.prefix(live.safePrefixUTF8Count).elementsEqual(live.source.utf8.prefix(live.safePrefixUTF8Count)) {
      highlighted = OpenCodeMarkdownBlock.HighlightedCode(source: code, language: language, reusing: live)
    } else {
      highlighted = OpenCodeMarkdownBlock.HighlightedCode(source: code, language: language)
    }
    if !closed { liveCode = highlighted }
    return [.block(.code(highlighted), cardFiles: [])]
  }

  // MARK: Scanning

  private enum Fence {
    /// Three backticks at `start`, in a run ending at `runEnd`.
    case fence(start: Int, runEnd: Int)
    /// A backtick run whose meaning depends on Unicode rules this byte scan
    /// doesn't model (`codeFenceSegments` falls back to Foundation there).
    case unsafe(start: Int)
  }

  /// The first fence at or after `start`, as `codeFenceSegments` would split.
  private static func nextFence(in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Fence? {
    let n = bytes.count
    var index = start
    while index < n {
      let byte = bytes[index]
      if byte == 0xE1, index + 2 >= n || (bytes[index + 1] == 0xBF && bytes[index + 2] == 0xAF) {
        // U+1FEF GREEK VARIA is canonically equivalent to "`".
        return .unsafe(start: index)
      }
      guard byte == 0x60 else {
        index += 1
        continue
      }
      var end = index
      while end < n, bytes[end] == 0x60 { end += 1 }
      if end - index >= 3 {
        let before = index > 0 ? bytes[index - 1] : 0
        let after = end < n ? bytes[end] : 0
        return before >= 0x80 || after >= 0x80 ? .unsafe(start: index) : .fence(start: index, runEnd: end)
      }
      index = end
    }
    return nil
  }

  /// `trimmingCharacters(in: .whitespaces).isEmpty`, without decoding ASCII.
  private static func isBlank(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Bool {
    var ascii = true
    for index in range {
      let byte = bytes[index]
      if byte == 0x20 || byte == 0x09 { continue }
      if byte < 0x80 { return false }
      ascii = false
    }
    return ascii || Self.line(bytes, range).trimmingCharacters(in: .whitespaces).isEmpty
  }

  /// Whether `parseTextSegment` reaches this line with nothing before it
  /// still open and leaves the same state as a fresh parse would, so a unit
  /// can start here. After a blank line: any unindented line that clears the
  /// list nesting (not math, an image, a quote or a break), or a top-level
  /// list item. Otherwise: a top-level list item or a heading, which flush
  /// the paragraph above and reset the nesting themselves.
  private static func startsCleanly(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, afterBlank: Bool) -> Bool {
    let first = bytes[range.lowerBound]
    if first == 0x20 || first == 0x09 { return false }
    // Cheap rejection of prose lines: only a heading or item can start here.
    if !afterBlank, first < 0x80, first != 0x23, first != 0x2D, first != 0x2A, !(0x30...0x39).contains(first) {
      return false
    }
    let line = Self.line(bytes, range)
    guard line.first != " ", line.first != "\t" else { return false }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, !OpenCodeMarkdownBlock.isThematicBreak(trimmed) else { return false }
    if OpenCodeMarkdownBlock.isListItem(trimmed) { return true }
    if afterBlank {
      return !trimmed.hasPrefix("$$") && !trimmed.hasPrefix("\\[") && !trimmed.hasPrefix("![") && !trimmed.hasPrefix(">")
    }
    guard trimmed.hasPrefix("#") else { return false }
    let level = trimmed.prefix(while: { $0 == "#" }).count
    let rest = trimmed.drop(while: { $0 == "#" })
    return level <= 6 && (rest.first == " " || rest.first == "\t") && !rest.trimmingCharacters(in: .whitespaces).isEmpty
  }

  /// A line `parseTextSegment` would try as display math.
  private static func opensMath(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Bool {
    var index = range.lowerBound
    while index < range.upperBound, bytes[index] == 0x20 || bytes[index] == 0x09 { index += 1 }
    guard index < range.upperBound else { return false }
    let first = bytes[index]
    guard first == 0x24 || first == 0x5C || first >= 0x80 else { return false }
    let trimmed = Self.line(bytes, range).trimmingCharacters(in: .whitespaces)
    return trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[")
  }

  private static func line(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Substring {
    Substring(String(decoding: bytes[range], as: UTF8.self))
  }

  static func commonUTF8Prefix(_ a: String, _ b: String) -> Int {
    var a = a, b = b
    a.makeContiguousUTF8()
    b.makeContiguousUTF8()
    return a.utf8.withContiguousStorageIfAvailable { x in
      b.utf8.withContiguousStorageIfAvailable { y in
        let count = min(x.count, y.count)
        guard count > 0 else { return 0 }
        if memcmp(x.baseAddress!, y.baseAddress!, count) == 0 { return count }
        var index = 0
        while index < count, x[index] == y[index] { index += 1 }
        return index
      } ?? 0
    } ?? 0
  }
}
