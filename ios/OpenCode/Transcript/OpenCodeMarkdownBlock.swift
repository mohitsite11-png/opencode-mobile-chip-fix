import Foundation

nonisolated struct OpenCodeMarkdownBlock: Equatable, Codable, Identifiable, Sendable {
  enum Kind: Equatable, Codable, Sendable {
    case paragraph(AttributedString)
    case numberedItem(marker: String, AttributedString)
    /// A bullet (`•`) or a nested numbered item; `level` 0 is top level.
    case listItem(marker: String, level: Int, AttributedString)
    case blockquote(AttributedString)
    case heading(level: Int, AttributedString)
    case code(HighlightedCode)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case image(alt: String, source: String)
    case pullRequest(title: String, url: URL)
    /// A thematic break (`---`, `***`, `___`).
    case divider
    /// Cards for media and documents the agent pointed at.
    case files([AgentFileReference])
    /// Display math (`$$…$$`, `\[…\]`), typeset natively.
    case math(MathBlock)
    /// A finished ```` ```mermaid ```` fence, drawn as a diagram. While its
    /// fence is still open it streams as code.
    case mermaid(String)
  }

  struct MathBlock: Equatable, Codable, Sendable {
    let source: String
    /// The lines as written, delimiters included, for copying.
    let raw: String
  }

  /// A fenced block with its highlighted text. Only the source and language
  /// are persisted: the highlighter's colours are dynamic (light/dark), and
  /// an encoded `Color` freezes whichever appearance was active at the time.
  struct HighlightedCode: Equatable, Codable, Sendable {
    let source: String
    let language: String?
    let text: AttributedString
    let safePrefixUTF8Count: Int
    let safePrefixText: AttributedString

    init(source: String, language: String?, reusing previous: HighlightedCode? = nil) {
      self.source = source
      self.language = language
      let result = SyntaxHighlighter.highlightIncremental(
        source,
        language: language,
        reusing: previous.flatMap { prev in
          prev.language == language ? (prev.source, prev.safePrefixUTF8Count, prev.safePrefixText) : nil
        }
      )
      self.text = result.text
      self.safePrefixUTF8Count = result.safePrefixUTF8Count
      self.safePrefixText = result.safePrefixText
    }

    /// `text` is derived from the source and language; comparing its
    /// attributes would only repeat that work.
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.source == rhs.source && lhs.language == rhs.language
    }

    private enum CodingKeys: String, CodingKey { case source, language }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        source: try container.decode(String.self, forKey: .source),
        language: try container.decodeIfPresent(String.self, forKey: .language)
      )
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(source, forKey: .source)
      try container.encodeIfPresent(language, forKey: .language)
    }
  }

  var id: Int
  var kind: Kind

  /// List markers of open, in-progress, and done task items.
  static let openTask = "[ ]", activeTask = "[~]", doneTask = "[x]"
  static let taskMarkers = [openTask, activeTask, doneTask]

  /// The blocks back as Markdown, for copying a reply.
  static func markdown(from blocks: [OpenCodeMarkdownBlock]) -> String {
    var result = ""
    var previousIsListItem = false
    for block in blocks {
      guard let markdown = block.markdown else { continue }
      let isListItem = switch block.kind {
      case .numberedItem, .listItem: true
      default: false
      }
      if !result.isEmpty { result += previousIsListItem && isListItem ? "\n" : "\n\n" }
      result += markdown
      previousIsListItem = isListItem
    }
    return result
  }

  var markdown: String? {
    switch kind {
    case let .paragraph(text): Self.markdown(inline: text)
    case let .numberedItem(marker, text): "\(marker) \(Self.markdown(inline: text))"
    case let .listItem(marker, level, text):
      String(repeating: "  ", count: level) + (marker == "•" ? "-" : Self.taskMarkers.contains(marker) ? "- \(marker)" : marker)
        + " " + Self.markdown(inline: text)
    case let .blockquote(text):
      Self.markdown(inline: text).split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
    case let .heading(level, text): String(repeating: "#", count: level) + " " + Self.markdown(inline: text)
    case let .code(code): "```\(code.language ?? "")\n\(code.source)\n```"
    case let .table(header, rows):
      ([header.map { Self.markdown(inline: $0) }, header.map { _ in "---" }] + rows.map { $0.map { Self.markdown(inline: $0) } })
        .map { "| " + $0.joined(separator: " | ") + " |" }
        .joined(separator: "\n")
    case let .image(alt, source): "![\(alt)](\(source))"
    case .divider: "---"
    case let .math(math): math.raw
    case let .mermaid(source): "```mermaid\n\(source)\n```"
    // Derived from text that is already in the reply.
    case .pullRequest, .files: nil
    }
  }

  /// Inline formatting back as Markdown: bold, italic, code, and links.
  static func markdown(inline text: AttributedString) -> String {
    var result = ""
    for run in text.runs {
      var piece = String(text[run.range].characters)
      let intent = run.inlinePresentationIntent ?? []
      let math = MathSyntax.Delimiter(languageIdentifier: run.languageIdentifier)
      if let math {
        piece = math.open + piece + math.close
      }
      if intent.contains(.code), math == nil {
        piece = "`\(piece)`"
      } else {
        if intent.contains(.emphasized) { piece = "*\(piece)*" }
        if intent.contains(.stronglyEmphasized) { piece = "**\(piece)**" }
      }
      if let link = run.link, AgentFileReference(linkURL: link) == nil, SessionLink.id(from: link) == nil { piece = "[\(piece)](\(link.absoluteString))" }
      result += piece
    }
    return result
  }

  static func blocks(
    from text: String,
    inlineCache: InlineCache? = InlineCache.shared,
    reusing previous: [OpenCodeMarkdownBlock] = []
  ) -> [OpenCodeMarkdownBlock] {
    // The previous row already owns these values. No growing code cache or
    // incremental grammar state survives a stream or a navigation change.
    var previousCodes: [HighlightedCode] = []
    for block in previous {
      if case let .code(code) = block.kind {
        previousCodes.append(code)
      }
    }
    var codeOrdinal = 0
    var blocks: [OpenCodeMarkdownBlock] = []
    var seenFiles = Set<String>()
    let segments = codeFenceSegments(in: text)
    for (index, segment) in segments.enumerated() {
      if index.isMultiple(of: 2) {
        let items: [InlineCache.SegmentItem] = if index + 1 < segments.count, let inlineCache {
          inlineCache.parseCompletedSegment(segment)
        } else {
          parseTextSegment(from: segment, cache: inlineCache)
        }
        appendSegmentItems(items, into: &blocks, seenFiles: &seenFiles)
      } else {
        let (language, code) = fence(segment)
        guard !code.isEmpty else { continue }
        // Only a closed fence is drawn; an open one is still streaming.
        if index + 1 < segments.count, language?.lowercased() == "mermaid" {
          MermaidLayout.warm(code)
          blocks.append(OpenCodeMarkdownBlock(id: blocks.count, kind: .mermaid(code)))
          continue
        }
        let currentOrdinal = codeOrdinal
        codeOrdinal += 1
        let candidate: HighlightedCode? = if currentOrdinal < previousCodes.count,
          previousCodes[currentOrdinal].language == language,
          (previousCodes[currentOrdinal].source.utf8.elementsEqual(code.utf8)
            || (previousCodes[currentOrdinal].safePrefixUTF8Count > 0
              && code.utf8.count >= previousCodes[currentOrdinal].safePrefixUTF8Count
              && code.utf8.prefix(previousCodes[currentOrdinal].safePrefixUTF8Count).elementsEqual(
                previousCodes[currentOrdinal].source.utf8.prefix(previousCodes[currentOrdinal].safePrefixUTF8Count)
              ))) {
          previousCodes[currentOrdinal]
        } else {
          previousCodes.first {
            $0.language == language && $0.source.utf8.elementsEqual(code.utf8)
          } ?? previousCodes.last {
            $0.language == language && $0.safePrefixUTF8Count > 0
              && code.utf8.count >= $0.safePrefixUTF8Count
              && code.utf8.prefix($0.safePrefixUTF8Count).elementsEqual($0.source.utf8.prefix($0.safePrefixUTF8Count))
          }
        }
        let highlighted: HighlightedCode
        if let candidate, candidate.source.utf8.elementsEqual(code.utf8) {
          highlighted = candidate
        } else {
          highlighted = HighlightedCode(source: code, language: language, reusing: candidate)
        }
        blocks.append(OpenCodeMarkdownBlock(
          id: blocks.count,
          kind: .code(highlighted)
        ))
      }
    }
    return blocks
  }

  /// A fenced segment's language hint and trimmed source.
  static func fence(_ segment: String) -> (language: String?, code: String) {
    var language: String?
    let body: Substring
    if let newline = segment.firstIndex(of: "\n") {
      let hint = segment[..<newline].trimmingCharacters(in: .whitespaces)
      language = hint.isEmpty ? nil : hint
      body = segment[segment.index(after: newline)...]
    } else {
      body = segment[...]
    }
    return (language, body.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  static func codeFenceSegments(in text: String) -> [String] {
    // Fast single-pass UTF-8 scan whenever no backtick touches a non-ASCII
    // byte (combining marks, joiners, or canonically equivalent accents like
    // U+1FEF). Falls back to String's Character-boundary splitter otherwise.
    if let fast = text.utf8.withContiguousStorageIfAvailable({ buffer -> [String]? in
      let n = buffer.count
      var segments: [String] = []
      var segmentStart = 0
      var i = 0
      while i < n {
        if buffer[i] == 0x60 {
          if (i > 0 && buffer[i - 1] >= 0x80) || (i + 1 < n && buffer[i + 1] >= 0x80) {
            return nil
          }
          if i + 2 < n, buffer[i + 1] == 0x60, buffer[i + 2] == 0x60 {
            if i + 3 < n, buffer[i + 3] >= 0x80 {
              return nil
            }
            segments.append(String(decoding: buffer[segmentStart..<i], as: UTF8.self))
            segmentStart = i + 3
            i += 3
            continue
          }
        } else if buffer[i] == 0xE1, i + 2 < n, buffer[i + 1] == 0xBF, buffer[i + 2] == 0xAF {
          // U+1FEF GREEK VARIA is canonically equivalent to "`" in Swift String.
          return nil
        }
        i += 1
      }
      if segmentStart == 0 { return [text] }
      segments.append(String(decoding: buffer[segmentStart..<n], as: UTF8.self))
      return segments
    }), let segments = fast {
      return segments
    }
    return text.components(separatedBy: "```")
  }

  static func appendSegmentItems(
    _ items: [InlineCache.SegmentItem],
    into blocks: inout [OpenCodeMarkdownBlock],
    seenFiles: inout Set<String>
  ) {
    for item in items {
      let cardFiles: [AgentFileReference]
      switch item {
      case let .block(kind, files):
        blocks.append(OpenCodeMarkdownBlock(id: blocks.count, kind: kind))
        cardFiles = files
      case let .cardFiles(files):
        cardFiles = files
      }
      let unseen = cardFiles.filter { seenFiles.insert($0.path).inserted }
      if !unseen.isEmpty {
        blocks.append(OpenCodeMarkdownBlock(id: blocks.count, kind: .files(unseen)))
      }
    }
  }

  static func parseTextSegment(
    from segment: String,
    cache: InlineCache?
  ) -> [InlineCache.SegmentItem] {
    var items: [InlineCache.SegmentItem] = []
    var paragraph: [String] = []
    var listMarker: String?
    var listLevel = 0
    // Indents of the open list's levels, so `-` under `2.` nests whether
    // the author indented two, three, or four spaces.
    var listIndents: [Int] = []

    func flushParagraph() {
      var text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      paragraph.removeAll()
      defer { listMarker = nil }
      guard !text.isEmpty else { return }
      // A task item (`- [ ] ...`, `- [~] ...`, `- [x] ...`) takes its box as the marker.
      if listMarker == "•", let box = OpenCodeMarkdownBlock.taskMarkers.first(where: { text.lowercased().hasPrefix($0 + " ") }) {
        listMarker = box
        text = String(text.dropFirst(box.count)).trimmingCharacters(in: .whitespaces)
      }
      let parsed = inlineEntry(text, cache: cache)
      let kind: OpenCodeMarkdownBlock.Kind = switch listMarker {
      case let marker? where marker != "•" && !OpenCodeMarkdownBlock.taskMarkers.contains(marker) && listLevel == 0:
        .numberedItem(marker: marker, parsed.attributed)
      case let marker?: .listItem(marker: marker, level: listLevel, parsed.attributed)
      case nil: .paragraph(parsed.attributed)
      }
      items.append(.block(kind, cardFiles: parsed.cardFiles))
      appendPullRequests(in: text, into: &items)
    }

    let lines = segment.split(separator: "\n", omittingEmptySubsequences: false)
    var index = 0
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespaces)

      // Blank lines end the current paragraph so real paragraph gaps render.
      if trimmed.isEmpty {
        flushParagraph()
        index += 1
        continue
      }

      if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\["),
         let math = MathSyntax.display(in: lines, at: index) {
        flushParagraph()
        items.append(.block(.math(MathBlock(source: math.source, raw: math.raw)), cardFiles: []))
        index = math.end
        continue
      }

      if let image = markdownImage(trimmed) {
        flushParagraph()
        if case let .files(files) = image {
          items.append(.cardFiles(files))
        } else {
          items.append(.block(image, cardFiles: []))
        }
        index += 1
        continue
      }

      if trimmed.hasPrefix(">") {
        flushParagraph()
        var quote: [String] = []
        while index < lines.count {
          let line = lines[index].trimmingCharacters(in: .whitespaces)
          guard line.hasPrefix(">") else { break }
          var content = line.dropFirst()
          if content.first == " " { content = content.dropFirst() }
          quote.append(String(content))
          index += 1
        }
        let parsed = inlineEntry(quote.joined(separator: "\n"), cache: cache)
        items.append(.block(.blockquote(parsed.attributed), cardFiles: parsed.cardFiles))
        continue
      }

      // Checked before list items: `- - -` is a break, not a bullet.
      if isThematicBreak(trimmed) {
        flushParagraph()
        items.append(.block(.divider, cardFiles: []))
        index += 1
        continue
      }

      // Each top-level list item becomes its own block for breathing room.
      if isListItem(trimmed) {
        flushParagraph()
        let indent = lines[index].prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        while let last = listIndents.last, last > indent { listIndents.removeLast() }
        if listIndents.last != indent { listIndents.append(indent) }
        listLevel = min(listIndents.count - 1, 3)
        if trimmed.first?.isNumber == true, let space = trimmed.firstIndex(of: " ") {
          listMarker = String(trimmed[..<space])
          paragraph.append(String(trimmed[trimmed.index(after: space)...]))
        } else {
          listMarker = "•"
          paragraph.append(String(trimmed.dropFirst(2)))
        }
        index += 1
        continue
      }
      // Anything but an item or its indented continuation ends the list.
      if lines[index].first != " ", lines[index].first != "\t" { listIndents.removeAll() }

      if trimmed.hasPrefix("|"),
         index + 1 < lines.count,
         isTableSeparator(lines[index + 1].trimmingCharacters(in: .whitespaces)) {
        flushParagraph()
        var tableCardFiles: [AgentFileReference] = []
        let header = tableCells(trimmed, cache: cache, cardFiles: &tableCardFiles)
        var rows: [[AttributedString]] = []
        var next = index + 2
        while next < lines.count {
          let rowLine = lines[next].trimmingCharacters(in: .whitespaces)
          guard rowLine.hasPrefix("|") else { break }
          rows.append(tableCells(rowLine, cache: cache, cardFiles: &tableCardFiles))
          next += 1
        }
        items.append(.block(.table(header: header, rows: rows), cardFiles: tableCardFiles))
        index = next
        continue
      }

      if trimmed.hasPrefix("#") {
        let level = trimmed.prefix(while: { $0 == "#" }).count
        let rest = trimmed.drop(while: { $0 == "#" })
        let heading = rest.trimmingCharacters(in: .whitespaces)
        // A heading's hashes are followed by a space, so "#114 merged" or
        // "#hashtag" stays prose rather than a title (CommonMark ATX).
        if !heading.isEmpty, level <= 6, rest.first == " " || rest.first == "\t" {
          flushParagraph()
          let parsed = inlineEntry(heading, cache: cache)
          items.append(.block(.heading(level: level, parsed.attributed), cardFiles: parsed.cardFiles))
          index += 1
          continue
        }
      }

      paragraph.append(String(lines[index]))
      index += 1
    }
    flushParagraph()
    return items
  }

  /// Three or more of the same `-`, `*` or `_`, optionally spaced.
  static func isThematicBreak(_ line: String) -> Bool {
    guard let mark = line.first, "-*_".contains(mark) else { return false }
    let marks = line.filter { $0 != " " && $0 != "\t" }
    return marks.count >= 3 && marks.allSatisfy { $0 == mark }
  }

  private static func isTableSeparator(_ line: String) -> Bool {
    guard line.hasPrefix("|"), line.contains("-") else { return false }
    return line.allSatisfy { "|-: ".contains($0) }
  }

  private static func tableCells(
    _ line: String,
    cache: InlineCache?,
    cardFiles: inout [AgentFileReference]
  ) -> [AttributedString] {
    let row = cache?.parseTableRow(line) ?? uncachedTableRow(line, cache: nil)
    if !row.cardFiles.isEmpty { cardFiles.append(contentsOf: row.cardFiles) }
    return row.cells
  }

  static func uncachedTableRow(_ line: String, cache: InlineCache?) -> InlineCache.TableRowEntry {
    var body = line
    if body.hasPrefix("|") { body.removeFirst() }
    if body.hasSuffix("|") { body.removeLast() }
    var cardFiles: [AgentFileReference] = []
    let cells = body
      .split(separator: "|", omittingEmptySubsequences: false)
      .map { cell in
        let parsed = inlineEntry(cell.trimmingCharacters(in: .whitespaces), cache: cache)
        if !parsed.cardFiles.isEmpty { cardFiles.append(contentsOf: parsed.cardFiles) }
        return parsed.attributed
      }
    return InlineCache.TableRowEntry(cells: cells, cardFiles: cardFiles)
  }

  private static func inlineEntry(_ text: String, cache: InlineCache?) -> InlineCache.Entry {
    cache?.parse(text) ?? uncachedInlineEntry(text)
  }

  static func uncachedInlineEntry(_ text: String) -> InlineCache.Entry {
    // Math is lifted out first, so Markdown never reads its `*`, `_` or `\`.
    let (masked, math) = MathSyntax.extractInline(text)
    var attributed = (try? AttributedString(
      markdown: masked,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )) ?? AttributedString(masked)
    SessionLink.mark(&attributed, markdown: masked)

    var cardCandidates: [(AttributedString.Index, AgentFileReference)] = []

    // Inline code: monospaced, one text style smaller (mono reads optically
    // larger), dimmed instead of boxed — it should read as text, not a chip.
    let codeRanges = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
      guard let intent = run.inlinePresentationIntent, intent.contains(.code) else { return nil }
      return run.range
    }
    for range in codeRanges {
      attributed[range].font = .system(.subheadline, design: .monospaced)
      // A file path opens in the viewer; it takes the link tint instead.
      if attributed[range].link == nil,
         let file = AgentFileReference.fromInlineCode(String(attributed[range].characters)) {
        attributed[range].link = file.linkURL
        if file.kind.showsCard { cardCandidates.append((range.lowerBound, file)) }
      } else {
        attributed[range].foregroundColor = .secondary
      }
    }

    // Links to local files (`[spec](docs/spec.pdf)`, `file://…`) open in the
    // viewer too; web links keep opening in the browser.
    let localLinks = attributed.runs.compactMap { run -> (Range<AttributedString.Index>, AgentFileReference, Bool)? in
      guard let url = run.link else { return nil }
      if url.scheme == AgentFileReference.linkScheme {
        guard let file = AgentFileReference(linkURL: url) else { return nil }
        return (run.range, file, false)
      }
      guard let file = AgentFileReference.fromLink(url.absoluteString) else { return nil }
      return (run.range, file, true)
    }
    for (range, file, needsRewrite) in localLinks {
      if needsRewrite { attributed[range].link = file.linkURL }
      if file.kind.showsCard { cardCandidates.append((range.lowerBound, file)) }
    }
    for (index, span) in math.enumerated().reversed() {
      guard let range = attributed.range(of: MathSyntax.placeholder(index)) else { continue }
      // Styled as inline code, which is how anything that doesn't typeset
      // math (previews, peeks) shows it.
      var source = AttributedString(span.source, attributes: attributed[range].runs.first?.attributes ?? AttributeContainer())
      source.inlinePresentationIntent = (source.inlinePresentationIntent ?? []).union(.code)
      source.languageIdentifier = span.delimiter.languageIdentifier
      source.link = nil
      source.font = .system(.subheadline, design: .monospaced)
      source.foregroundColor = .secondary
      attributed.replaceSubrange(range, with: source)
    }

    let cardFiles: [AgentFileReference]
    if cardCandidates.isEmpty {
      cardFiles = []
    } else if math.isEmpty {
      if cardCandidates.count == 1 {
        cardFiles = [cardCandidates[0].1]
      } else {
        cardFiles = cardCandidates.sorted { $0.0 < $1.0 }.map(\.1)
      }
    } else {
      cardFiles = attributed.runs.compactMap { run in
        run.link.flatMap(AgentFileReference.init(linkURL:))
      }.filter(\.kind.showsCard)
    }
    return InlineCache.Entry(attributed: attributed, cardFiles: cardFiles)
  }

  /// Agent-authored images are normally their own Markdown block. Keeping the
  /// original source string lets the view resolve public URLs, data URIs and
  /// project-relative files through the authenticated filesystem endpoint.
  private static func markdownImage(_ line: String) -> Kind? {
    guard line.hasPrefix("!["), let separator = line.firstRange(of: "]("), line.hasSuffix(")") else { return nil }
    let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<separator.lowerBound])
    var source = String(line[separator.upperBound..<line.index(before: line.endIndex)])
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if source.hasPrefix("<"), source.hasSuffix(">") {
      source = String(source.dropFirst().dropLast())
    } else if let title = source.range(of: " \"") {
      source = String(source[..<title.lowerBound])
    }
    guard !source.isEmpty else { return nil }
    // `![demo](demo.mp4)` names a video, not an image: give it a card.
    if let file = AgentFileReference.fromLink(source), file.kind != .image, file.kind.showsCard {
      return .files([file])
    }
    return .image(alt: alt, source: source)
  }

  /// Streaming text without a last line that holds only the start of a
  /// block (`-`, `##`, `1.`, `>`, a fence's first backticks). That line
  /// waits for its first word: drawn now, it would show as a paragraph and
  /// then turn into a list item, heading or quote, reflowing the row and
  /// changing its height. The ended text is shown whole.
  static func holdingPendingMarker(_ text: String) -> String {
    let lineStart = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
    let line = text[lineStart...].trimmingCharacters(in: .whitespaces)
    guard !line.isEmpty, isPendingMarker(line) else { return text }
    return String(text[..<lineStart])
  }

  private static func isPendingMarker(_ line: String) -> Bool {
    guard let first = line.first, line.count <= 10 else { return false }
    if "#`~".contains(first) || "-*_".contains(first) {
      return line.allSatisfy { $0 == first } && line.count <= (first == "#" ? 6 : 2)
    }
    if line == "+" || line == "•" || line == ">" { return true }
    let digits = line.prefix(while: \.isNumber)
    guard !digits.isEmpty else { return false }
    let rest = line.dropFirst(digits.count)
    return rest.isEmpty || rest == "." || rest == ")"
  }

  static func isListItem(_ line: String) -> Bool {
    if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") { return true }
    let digits = line.prefix(while: \.isNumber)
    return !digits.isEmpty && line.dropFirst(digits.count).hasPrefix(". ")
  }

  private static func appendPullRequests(in text: String, into items: inout [InlineCache.SegmentItem]) {
    guard text.contains("github.com/") else { return }
    let pattern = /https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/(\d+)/
    for match in text.matches(of: pattern) {
      guard let url = URL(string: String(match.0)) else { continue }
      items.append(.block(.pullRequest(title: "\(match.1)/\(match.2) #\(match.3)", url: url), cardFiles: []))
    }
  }
}
