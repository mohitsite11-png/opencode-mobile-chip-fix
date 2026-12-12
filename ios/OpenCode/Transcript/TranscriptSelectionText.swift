import SwiftUI

/// One selectable text in an assistant reply: a paragraph, heading, quote,
/// list item, code block, display formula, or one table cell (`part`).
nonisolated struct TranscriptSelectionLeafKey: Hashable, Sendable {
  var itemID: String
  var blockID: Int
  var part: Int = 0
}

/// A leaf's text as selection reads it, and how it maps onto the string
/// SwiftUI laid out (`Text.Layout`'s character indices). The two differ only
/// where the drawn text holds an image: a Link Icon's slot (two drawn
/// characters, nothing read) or a typeset formula (one drawn character read
/// as its `$…$` source). Selection never splits either.
struct TranscriptSelectionLeaf: Equatable {
  enum Role: Equatable, Sendable {
    case prose
    case heading
    case quote
    /// The Markdown prefix a copy of the whole item starts with (`- `, `1. `, `- [x] `).
    case listItem(prefix: String)
    case code(language: String?)
    case tableCell(row: Int, column: Int)
    case math
  }

  /// A stretch of the drawn string and the text it reads as. Plain stretches
  /// map one to one; atomic ones are selected whole.
  struct Segment: Equatable, Sendable {
    var drawn: Range<Int>
    var text: Range<Int>
    var isAtomic: Bool
  }

  var key: TranscriptSelectionLeafKey
  var role: Role
  /// Its block's place in the reply, so table cells and list items join right.
  var blockIndex: Int
  /// UTF-16, as `UITextInput` counts.
  var text: NSString
  var segments: [Segment]
  /// Link runs, in `text` offsets: a hold there opens the link's menu instead.
  var links: [Range<Int>] = []
  /// The drawn string's paragraphs, split at its newlines (`Text.Layout`
  /// counts characters from each one's start).
  var drawnParagraphs: [Range<Int>] = []

  var length: Int { text.length }
  var drawnLength: Int { segments.last?.drawn.upperBound ?? 0 }

  /// The text offset nearest a drawn character boundary.
  func textOffset(forDrawn drawn: Int) -> Int {
    guard let segment = segments.first(where: { drawn < $0.drawn.upperBound }) ?? segments.last else { return 0 }
    let local = min(max(drawn - segment.drawn.lowerBound, 0), segment.drawn.count)
    if segment.isAtomic {
      return local * 2 < segment.drawn.count ? segment.text.lowerBound : segment.text.upperBound
    }
    return segment.text.lowerBound + min(local, segment.text.count)
  }

  /// The drawn character boundary for a text offset; inside an atomic
  /// stretch, its nearer end.
  func drawnOffset(forText offset: Int) -> Int {
    guard let segment = segments.first(where: { offset < $0.text.upperBound }) ?? segments.last else { return 0 }
    let local = min(max(offset - segment.text.lowerBound, 0), segment.text.count)
    if segment.isAtomic {
      return local * 2 < segment.text.count ? segment.drawn.lowerBound : segment.drawn.upperBound
    }
    return segment.drawn.lowerBound + local
  }

  /// Whether `offset` sits inside a link's text.
  func isLink(at offset: Int) -> Bool {
    links.contains { $0.contains(offset) }
  }
}

/// Builds leaves from the same presentation the views draw.
enum TranscriptSelectionText {
  /// A reply block's text as drawn (`MarkdownBlockView.present`): session IDs
  /// as their chips' titles, then Link Icons' bare URLs and slots.
  static func presented(
    _ styled: AttributedString,
    sessionTargets: [String: SessionLinkTarget],
    linkStyle: InlineLinkStyle,
    isGrowingTail: Bool,
    decoratesLinks: Bool = true
  ) -> (text: AttributedString, hasIcons: Bool) {
    let text = SessionLinkText.present(styled, targets: sessionTargets)?.text ?? styled
    guard decoratesLinks, linkStyle != .today, !InlineMath.contains(text),
          let decorated = InlineLinkText.decorate(text, style: linkStyle, isGrowing: isGrowingTail)
    else { return (text, false) }
    return (decorated.text, true)
  }

  /// The leaf for text drawn as `presented` (with Link Icons' slots when
  /// `hasIcons`), typesetting inline math the way `InlineMath.text` does.
  static func leaf(
    key: TranscriptSelectionLeafKey,
    role: TranscriptSelectionLeaf.Role,
    blockIndex: Int,
    presented: AttributedString,
    hasIcons: Bool
  ) -> TranscriptSelectionLeaf {
    var builder = Builder()
    let hasMath = InlineMath.contains(presented)
    for run in presented.runs {
      let piece = String(presented[run.range].characters)
      let isLink = run.link != nil
      if hasMath, let delimiter = MathSyntax.Delimiter(languageIdentifier: run.languageIdentifier) {
        let written = delimiter.open + piece + delimiter.close
        if MathRenderer.typesets(piece, display: delimiter == .doubleDollar) {
          builder.atomic(drawn: 1, text: written, isLink: isLink)
        } else {
          builder.plain(written, isLink: isLink)
        }
        continue
      }
      if hasIcons, !hasMath, run[InlineLinkSlotKey.self] != nil {
        // `InlineLinkIconRenderer`: an image and a word joiner before the link.
        builder.atomic(drawn: 2, text: "", isLink: false)
      }
      builder.plain(piece, isLink: isLink)
    }
    return builder.leaf(key: key, role: role, blockIndex: blockIndex)
  }

  /// A leaf whose drawn string is its text (code), or a single image read
  /// as `text` (a typeset display formula).
  static func leaf(
    key: TranscriptSelectionLeafKey,
    role: TranscriptSelectionLeaf.Role,
    blockIndex: Int,
    plain text: String,
    isImage: Bool = false
  ) -> TranscriptSelectionLeaf {
    var builder = Builder()
    if isImage { builder.atomic(drawn: 1, text: text, isLink: false) } else { builder.plain(text, isLink: false) }
    return builder.leaf(key: key, role: role, blockIndex: blockIndex)
  }

  private struct Builder {
    var text = ""
    var drawn = 0
    var length = 0
    var segments: [TranscriptSelectionLeaf.Segment] = []
    var links: [Range<Int>] = []
    var newlines: [Int] = []

    mutating func plain(_ piece: String, isLink: Bool) {
      let count = piece.utf16.count
      guard count > 0 else { return }
      for (offset, unit) in piece.utf16.enumerated() where unit == 0x0A { newlines.append(drawn + offset) }
      if isLink { addLink(length..<length + count) }
      if let last = segments.last, !last.isAtomic {
        segments[segments.count - 1].drawn = last.drawn.lowerBound..<drawn + count
        segments[segments.count - 1].text = last.text.lowerBound..<length + count
      } else {
        segments.append(.init(drawn: drawn..<drawn + count, text: length..<length + count, isAtomic: false))
      }
      text += piece
      drawn += count
      length += count
    }

    mutating func atomic(drawn count: Int, text piece: String, isLink: Bool) {
      let read = piece.utf16.count
      if isLink, read > 0 { addLink(length..<length + read) }
      segments.append(.init(drawn: drawn..<drawn + count, text: length..<length + read, isAtomic: true))
      text += piece
      drawn += count
      length += read
    }

    private mutating func addLink(_ range: Range<Int>) {
      if let last = links.last, last.upperBound == range.lowerBound {
        links[links.count - 1] = last.lowerBound..<range.upperBound
      } else {
        links.append(range)
      }
    }

    func leaf(key: TranscriptSelectionLeafKey, role: TranscriptSelectionLeaf.Role, blockIndex: Int) -> TranscriptSelectionLeaf {
      TranscriptSelectionLeaf(
        key: key, role: role, blockIndex: blockIndex, text: text as NSString,
        segments: segments.isEmpty ? [.init(drawn: 0..<0, text: 0..<0, isAtomic: false)] : segments,
        links: links,
        drawnParagraphs: zip([0] + newlines.map { $0 + 1 }, newlines + [drawn]).map { $0..<$1 }
      )
    }
  }
}

/// Presentation inputs a reply's leaves depend on: what the rows were given.
struct TranscriptSelectionContext {
  var sessionTargets: [String: SessionLinkTarget] = [:]
  var linkStyle: InlineLinkStyle = .today
  /// Whether a row's reply can still grow (its last block's open link keeps its URL).
  var isGrowing: (String) -> Bool = { _ in false }
}

/// One assistant reply as a single selectable document: every leaf of every
/// reply row in the turn (prose split by tool groups or reasoning included),
/// in reading order, one `\n` between leaves.
struct TranscriptSelectionDocument: Equatable {
  var leaves: [TranscriptSelectionLeaf]
  /// Each leaf's first offset in `string`.
  var starts: [Int]
  var string: NSString

  init(leaves: [TranscriptSelectionLeaf]) {
    self.leaves = leaves
    var starts: [Int] = []
    let joined = NSMutableString()
    for (index, leaf) in leaves.enumerated() {
      if index > 0 { joined.append("\n") }
      starts.append(joined.length)
      joined.append(leaf.text as String)
    }
    self.starts = starts
    self.string = joined
  }

  var length: Int { string.length }
  var itemIDs: [String] {
    var seen = Set<String>()
    return leaves.compactMap { seen.insert($0.key.itemID).inserted ? $0.key.itemID : nil }
  }

  func index(of key: TranscriptSelectionLeafKey) -> Int? {
    leaves.firstIndex { $0.key == key }
  }

  /// The leaf holding `offset` (the one before, on a separator) and the offset within it.
  func locate(_ offset: Int) -> (leaf: Int, local: Int)? {
    guard !leaves.isEmpty else { return nil }
    var low = 0, high = leaves.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if starts[mid] <= offset { low = mid } else { high = mid - 1 }
    }
    return (low, min(max(offset - starts[low], 0), leaves[low].length))
  }

  func offset(leaf: Int, local: Int) -> Int {
    starts[leaf] + min(max(local, 0), leaves[leaf].length)
  }

  /// `range` widened to whole composed characters (an emoji, a letter and its accents).
  func composed(_ range: NSRange) -> NSRange {
    guard length > 0, range.location < length else { return NSRange(location: min(range.location, length), length: 0) }
    return string.rangeOfComposedCharacterSequences(for: NSRange(location: range.location, length: min(range.length, length - range.location)))
  }

  /// The word around `offset`, or the character there when it isn't in one.
  func wordRange(at offset: Int) -> NSRange {
    guard let (leaf, local) = locate(offset) else { return NSRange(location: 0, length: 0) }
    let text = leaves[leaf].text
    let start = starts[leaf]
    guard text.length > 0 else { return NSRange(location: start, length: 0) }
    let at = min(local, text.length - 1)
    // A typeset formula or a slot is one piece.
    if let atomic = leaves[leaf].segments.first(where: { $0.isAtomic && $0.text.contains(at) }) {
      return NSRange(location: start + atomic.text.lowerBound, length: atomic.text.count)
    }
    var found: NSRange?
    text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byWords) { _, range, _, stop in
      if range.location > at { stop.pointee = true; return }
      if NSLocationInRange(at, range) { found = range; stop.pointee = true }
    }
    if let found { return NSRange(location: start + found.location, length: found.length) }
    let composed = text.rangeOfComposedCharacterSequence(at: at)
    return NSRange(location: start + composed.location, length: composed.length)
  }

  /// What Copy puts on the pasteboard: each leaf's selected text, list items
  /// with their Markdown prefix when the selection covers more than one
  /// block, table cells by tab and row, blocks by a blank line.
  func copiedText(in range: NSRange) -> String {
    joined(range, quoting: false)
  }

  /// What Quote hands the composer: as Copy, with code in its fence.
  func quotedText(in range: NSRange) -> String {
    joined(range, quoting: true)
  }

  private func joined(_ range: NSRange, quoting: Bool) -> String {
    let pieces = self.pieces(in: range)
    let spansBlocks = Set(pieces.map { leaves[$0.leaf].blockIndex }).count > 1
    var result = ""
    var previous: TranscriptSelectionLeaf?
    for piece in pieces {
      let leaf = leaves[piece.leaf]
      var text = leaf.text.substring(with: piece.range)
      if case .code = leaf.role {} else { text = Self.readable(text) }
      switch leaf.role {
      case let .listItem(prefix) where spansBlocks && piece.range.location == 0:
        text = prefix + text
      case let .code(language) where quoting:
        text = MarkdownQuote.fencedCode(text, language: language)
      default:
        break
      }
      if let previous {
        result += Self.separator(between: previous, and: leaf)
      }
      result += text
      previous = leaf
    }
    return result
  }

  /// Drawing-only characters out (never from code, which copies exactly): a session chip's padding, the word
  /// joiners that keep a compact link on one line, no-break spaces.
  static func readable(_ text: String) -> String {
    text
      .replacingOccurrences(of: SessionChipLayout.leadingPad, with: "")
      .replacingOccurrences(of: SessionChipLayout.trailingPad, with: "")
      .replacingOccurrences(of: "\u{2060}", with: "")
      .replacingOccurrences(of: "\u{00A0}", with: " ")
  }

  private static func separator(between first: TranscriptSelectionLeaf, and second: TranscriptSelectionLeaf) -> String {
    if first.blockIndex == second.blockIndex, case let .tableCell(row, _) = first.role, case let .tableCell(next, _) = second.role {
      return row == next ? "\t" : "\n"
    }
    if case .listItem = first.role, case .listItem = second.role { return "\n" }
    return "\n\n"
  }

  /// The selected stretch of each leaf `range` touches, in order.
  func pieces(in range: NSRange) -> [(leaf: Int, range: NSRange)] {
    guard range.length > 0, let first = locate(range.location), let last = locate(NSMaxRange(range)) else { return [] }
    var pieces: [(Int, NSRange)] = []
    for index in first.leaf...last.leaf {
      let lower = index == first.leaf ? first.local : 0
      let upper = index == last.leaf ? last.local : leaves[index].length
      guard upper > lower else { continue }
      pieces.append((index, NSRange(location: lower, length: upper - lower)))
    }
    return pieces
  }
}

extension TranscriptSelectionDocument {
  /// The reply rows (item ID, blocks) of the turn holding `itemID`: every
  /// assistant reply row from the turn's start to its end (a prompt, the
  /// reply's end, a compaction or a model switch), across tool groups.
  static func replyRows(containing itemID: String, in entries: [TranscriptEntry]) -> [(itemID: String, blocks: [OpenCodeMarkdownBlock])] {
    var turn: [(String, [OpenCodeMarkdownBlock])] = []
    var holds = false
    for entry in entries {
      switch entry {
      case let .single(.assistantMarkdown(id, blocks, _)):
        turn.append((id, blocks))
        if id == itemID { holds = true }
      case .userGroup, .replyEnd, .single(.compaction), .single(.modelSwitch), .single(.undone):
        if holds { return turn }
        turn = []
      default:
        continue
      }
    }
    return holds ? turn : []
  }

  /// The leaves `MarkdownBlocksView` draws for these rows, in order.
  @MainActor
  static func make(rows: [(itemID: String, blocks: [OpenCodeMarkdownBlock])], context: TranscriptSelectionContext) -> Self {
    var leaves: [TranscriptSelectionLeaf] = []
    var blockIndex = 0
    for row in rows {
      let growing = context.isGrowing(row.itemID)
      let blocks = row.blocks.filter { if case .pullRequest = $0.kind { false } else { true } }
      for (index, block) in blocks.enumerated() {
        defer { blockIndex += 1 }
        let tail = growing && index == blocks.count - 1
        let key = TranscriptSelectionLeafKey(itemID: row.itemID, blockID: block.id)
        func prose(_ text: AttributedString, _ role: TranscriptSelectionLeaf.Role) -> TranscriptSelectionLeaf {
          let shown = TranscriptSelectionText.presented(
            text, sessionTargets: context.sessionTargets, linkStyle: context.linkStyle, isGrowingTail: tail
          )
          return TranscriptSelectionText.leaf(key: key, role: role, blockIndex: blockIndex, presented: shown.text, hasIcons: shown.hasIcons)
        }
        switch block.kind {
        case let .paragraph(text):
          leaves.append(prose(text, .prose))
        case let .heading(_, text):
          leaves.append(prose(text, .heading))
        case let .blockquote(text):
          leaves.append(prose(text, .quote))
        case let .numberedItem(marker, text):
          leaves.append(prose(text, .listItem(prefix: "\(marker) ")))
        case let .listItem(marker, level, text):
          let bullet: String = switch marker {
          case OpenCodeMarkdownBlock.doneTask: "- [x] "
          case OpenCodeMarkdownBlock.activeTask: "- [~] "
          case OpenCodeMarkdownBlock.openTask: "- [ ] "
          case "•": "- "
          default: "\(marker) "
          }
          leaves.append(prose(text, .listItem(prefix: String(repeating: "  ", count: level) + bullet)))
        case let .code(code):
          leaves.append(TranscriptSelectionText.leaf(
            key: key, role: .code(language: code.language), blockIndex: blockIndex, plain: String(code.text.characters)
          ))
        case let .math(math):
          leaves.append(TranscriptSelectionText.leaf(
            key: key, role: .math, blockIndex: blockIndex, plain: math.raw,
            isImage: MathRenderer.typesets(math.source, display: true)
          ))
        case let .table(header, rows):
          for (rowIndex, cells) in ([header] + rows).enumerated() {
            for (column, cell) in cells.enumerated() {
              let cellKey = TranscriptSelectionLeafKey(itemID: row.itemID, blockID: block.id, part: MarkdownTable.part(row: rowIndex, column: column))
              let shown = TranscriptSelectionText.presented(
                cell, sessionTargets: context.sessionTargets, linkStyle: context.linkStyle, isGrowingTail: false, decoratesLinks: false
              )
              leaves.append(TranscriptSelectionText.leaf(
                key: cellKey, role: .tableCell(row: rowIndex, column: column), blockIndex: blockIndex,
                presented: shown.text, hasIcons: false
              ))
            }
          }
        case .divider, .pullRequest, .files, .image, .mermaid:
          continue
        }
      }
    }
    return Self(leaves: leaves)
  }
}
