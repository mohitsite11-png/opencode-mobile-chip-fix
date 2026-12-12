import SwiftUI

/// A session ID in a reply's Markdown, as the desktop app links them
/// (`@opencode/util/session-mention`, `markdown-session-links.ts`): a complete
/// generated ID (`ses_` and 26 letters or digits), optionally written
/// `@session:ses_…`, as a whole inline code span or inside plain text. Never in
/// a fenced block, a link, or a longer identifier or path (`/` or `\`). Parsing marks it
/// with a private `opencode-session://` link; the row shows the session's
/// title in its place and a tap opens the session.
nonisolated enum SessionLink {
  static let scheme = "opencode-session"

  // Lookbehind needs NSRegularExpression (Swift Regex has none). Matching is thread-safe.
  private nonisolated(unsafe) static let pattern = try! NSRegularExpression(
    pattern: #"(?<![\w/\\:@-])(?:@session:)?(ses_[A-Za-z0-9]{26})(?![\w/\\-])"#
  )

  struct Mention: Equatable {
    var id: String
    /// The whole mention, `@session:` included.
    var range: Range<String.Index>
  }

  static func mentions(in text: String) -> [Mention] {
    guard text.contains("ses_") else { return [] }
    let whole = NSRange(text.startIndex..., in: text)
    return pattern.matches(in: text, range: whole).compactMap { match in
      guard let range = Range(match.range, in: text), let id = Range(match.range(at: 1), in: text) else { return nil }
      return Mention(id: String(text[id]), range: range)
    }
  }

  /// The ID when `text` is exactly one mention (an inline code span).
  static func exactID(_ text: String) -> String? {
    guard let mention = mentions(in: text).first, mention.range == text.startIndex..<text.endIndex else { return nil }
    return mention.id
  }

  /// The private link the rendered text carries. `title` rides along for the
  /// hold menu's preview.
  static func url(id: String, title: String? = nil) -> URL {
    var components = URLComponents()
    components.scheme = scheme
    components.host = "open"
    components.queryItems = [URLQueryItem(name: "id", value: id)] + (title.map { [URLQueryItem(name: "title", value: $0)] } ?? [])
    return components.url!
  }

  static func id(from url: URL) -> String? {
    guard url.scheme == scheme else { return nil }
    return query(url, "id").flatMap(exactID)
  }

  static func title(from url: URL) -> String? {
    guard url.scheme == scheme else { return nil }
    return query(url, "title")
  }

  private static func query(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
  }

  /// What a link shows until its title is known, or when it never is:
  /// `ses_ea0c…KB2l`.
  static func shortID(_ id: String) -> String {
    guard id.count > 16 else { return id }
    return "\(id.prefix(8))…\(id.suffix(4))"
  }

  /// Marks the session IDs in inline Markdown freshly parsed from `markdown`.
  /// Text whose source can't render an ID returns before copying anything.
  static func mark(_ attributed: inout AttributedString, markdown: String) {
    guard mayRenderID(markdown) else { return }
    markRuns(&attributed)
  }

  /// Whether Markdown `source` could render an ID, which always shows `s_`.
  /// Only entities (`&`) and escapes (`\`) render a character the source
  /// doesn't hold, so otherwise that `s` and `_` are literal, with nothing
  /// shown between them: the source holds `s_`, or `s` then markup Markdown
  /// drops (HTML, emphasis, code span, link or image syntax), which starts
  /// with one of `joinsAfterS`.
  static func mayRenderID(_ source: String) -> Bool {
    var afterS = false
    for scalar in source.unicodeScalars {
      if scalar == "&" || scalar == "\\" || (afterS && joinsAfterS.contains(scalar)) { return true }
      afterS = scalar == "s"
    }
    return false
  }

  private static let joinsAfterS: Set<Unicode.Scalar> = ["_", "*", "~", "`", "<", "[", "]", "!"]

  /// The full scan: links every ID the rendered runs show.
  static func markRuns(_ attributed: inout AttributedString) {
    var marks: [(Range<AttributedString.Index>, String)] = []
    for run in attributed.runs {
      guard run.link == nil else { continue }
      let characters = attributed[run.range].characters
      let text = String(characters)
      if run.inlinePresentationIntent?.contains(.code) == true {
        if run.languageIdentifier == nil, let id = exactID(text) { marks.append((run.range, id)) }
        continue
      }
      for mention in mentions(in: text) {
        let start = attributed.characters.index(
          run.range.lowerBound, offsetBy: text.distance(from: text.startIndex, to: mention.range.lowerBound)
        )
        let end = attributed.characters.index(start, offsetBy: text[mention.range].count)
        marks.append((start..<end, mention.id))
      }
    }
    for (range, id) in marks {
      attributed[range].link = url(id: id)
    }
  }

  /// A user message's plain text with its session IDs marked (desktop's
  /// `sessionReferenceText`), or nil when it mentions none.
  static func marked(plain text: String) -> AttributedString? {
    let found = mentions(in: text)
    guard !found.isEmpty else { return nil }
    var attributed = AttributedString(text)
    for mention in found {
      let start = attributed.characters.index(
        attributed.startIndex, offsetBy: text.distance(from: text.startIndex, to: mention.range.lowerBound)
      )
      let end = attributed.characters.index(start, offsetBy: text[mention.range].count)
      attributed[start..<end].link = url(id: mention.id)
    }
    return attributed
  }

  /// The session IDs linked in `text`, once each, in order.
  static func ids(in text: AttributedString) -> [String] {
    var seen = Set<String>()
    return text.runs[\.link].compactMap { link, _ in
      guard let link, let id = id(from: link), seen.insert(id).inserted else { return nil }
      return id
    }
  }
}

/// What a linked session ID resolved to.
nonisolated enum SessionLinkTarget: Equatable, Sendable {
  /// Asked for, not answered yet: shows the short ID.
  case resolving
  case session(title: String, parentID: String?)
  /// No such session on this server: stays the short ID.
  case missing

  init(_ session: OpenCodeSession) {
    self = .session(title: session.title, parentID: session.parentID)
  }

  /// The chip's label: the title, or the short ID.
  func label(for id: String) -> String {
    guard case let .session(title, _) = self else { return SessionLink.shortID(id) }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "New Session" }
    return trimmed.count > Self.maximumTitle ? String(trimmed.prefix(Self.maximumTitle - 1)) + "…" : trimmed
  }

  var title: String? {
    guard case .session = self else { return nil }
    return label(for: "")
  }

  static let maximumTitle = 40
}

/// A reply text with its session links showing their titles (or short IDs).
/// Offsets of streamed arrivals map through `edits`, as with link icons.
struct SessionLinkText: Equatable {
  var text: AttributedString
  var edits: [InlineLinkText.Edit]
  var ids: [String]

  func offset(_ original: Int) -> Int {
    InlineLinkText(text: text, edits: edits, slots: []).offset(original)
  }

  func arrivals(_ arrivals: [TranscriptTextReveal.Arrival]) -> [TranscriptTextReveal.Arrival] {
    guard !edits.isEmpty else { return arrivals }
    return arrivals.map { arrival in
      var mapped = arrival
      mapped.offset = offset(arrival.offset)
      return mapped
    }
  }

  func knownLength(_ length: Int?) -> Int? {
    edits.isEmpty ? length : nil
  }

  /// Nil when `text` links no session. Each link becomes a chip
  /// (`SessionChipKey`, drawn by `SessionChipRenderer`): its
  /// title in the surrounding font, or the short ID muted in code.
  static func present(
    _ text: AttributedString,
    targets: [String: SessionLinkTarget]
  ) -> Self? {
    var groups: [(range: Range<AttributedString.Index>, id: String)] = []
    for (link, range) in text.runs[\.link] {
      guard let link, let id = SessionLink.id(from: link), !range.isEmpty else { continue }
      groups.append((range, id))
    }
    guard !groups.isEmpty else { return nil }
    var result = AttributedString()
    var edits: [InlineLinkText.Edit] = []
    var ids: [String] = []
    var cursor = text.startIndex
    var offset = 0
    for group in groups {
      let before = text[cursor..<group.range.lowerBound]
      offset += before.characters.count
      result.append(before)
      let length = text[group.range].characters.count
      let target = targets[group.id] ?? .resolving
      var piece = chip(group.id, target: target, attributes: text[group.range].runs.first?.attributes ?? AttributeContainer())
      piece.link = SessionLink.url(id: group.id, title: target.title)
      edits.append(InlineLinkText.Edit(start: offset, removed: length, inserted: piece.characters.count))
      if !ids.contains(group.id) { ids.append(group.id) }
      result.append(piece)
      offset += length
      cursor = group.range.upperBound
    }
    result.append(text[cursor...])
    return Self(text: result, edits: edits, ids: ids)
  }

  /// One chip: no-break padding in the surrounding font (room for the
  /// glyph first), then the label, all one `SessionChip`.
  private static func chip(
    _ id: String, target: SessionLinkTarget, attributes: AttributeContainer
  ) -> AttributedString {
    var plain = attributes
    var intent = plain.inlinePresentationIntent ?? []
    intent.remove(.code)
    plain.inlinePresentationIntent = intent.isEmpty ? nil : intent
    plain.font = nil
    plain.backgroundColor = nil
    plain.foregroundColor = nil

    var label = AttributedString(target.label(for: id).replacingOccurrences(of: " ", with: "\u{00A0}"), attributes: plain)
    if target.title == nil {
      // The short ID reads as code, muted: nothing named it yet.
      var code = intent
      code.insert(.code)
      label.inlinePresentationIntent = code
      label.font = .system(.subheadline, design: .monospaced)
      label.foregroundColor = ThemePalette.secondaryText
    }
    var piece = AttributedString(SessionChipLayout.leadingPad, attributes: plain) + label + AttributedString(SessionChipLayout.trailingPad, attributes: plain)
    if case let .session(_, parentID) = target {
      piece[SessionChipKey.self] = SessionChip(id: id, muted: false, isSubagent: parentID != nil)
    } else {
      piece[SessionChipKey.self] = SessionChip(id: id, muted: true, isSubagent: false)
    }
    return piece
  }
}

/// The row's resolved session links, and how it reports the IDs it shows
/// (the transcript resolves them in one batch, never per row).
/// Equal while its targets and row are: `appeared` is a function of the row,
/// so a reconfigured cell (each streamed delta) leaves its blocks alone.
struct SessionLinkContext: Equatable {
  var targets: [String: SessionLinkTarget] = [:]
  var row: String?
  var appeared: @MainActor ([String]) -> Void = { _ in }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.row == rhs.row && lhs.targets == rhs.targets
  }
}

extension EnvironmentValues {
  @Entry var sessionLinks = SessionLinkContext()
}

extension View {
  /// Reports the session IDs a block shows, once per set.
  @ViewBuilder
  func reportsSessionLinks(_ ids: [String], to context: SessionLinkContext) -> some View {
    if ids.isEmpty {
      self
    } else {
      task(id: ids) { context.appeared(ids) }
    }
  }
}

nonisolated extension OpenCodeMarkdownBlock {
  /// The session IDs this block links.
  var sessionLinkIDs: [String] {
    switch kind {
    case let .paragraph(text), let .numberedItem(_, text), let .listItem(_, _, text), let .blockquote(text), let .heading(_, text):
      SessionLink.ids(in: text)
    case let .table(header, rows):
      (header + rows.flatMap { $0 }).flatMap(SessionLink.ids(in:))
    default:
      []
    }
  }
}

nonisolated extension OpenCodeTranscriptItem {
  /// The session IDs a reply links, for resolving before its rows draw.
  var sessionLinkIDs: [String] {
    guard case let .assistantMarkdown(_, blocks, _) = self else { return [] }
    return blocks.flatMap(\.sessionLinkIDs)
  }
}

/// A Markdown block's text as drawn: session IDs as their titles
/// (`SessionLinkText`), then Link Icons, with streamed arrivals mapped through both.
struct PresentedMarkdownText {
  var text: AttributedString
  var arrivals: [TranscriptTextReveal.Arrival]
  var knownLength: Int?
  var links: InlineLinkPresentation?
  var sessionIDs: [String]

  static func make(
    _ styled: AttributedString,
    sessionLinks targets: [String: SessionLinkTarget],
    arrivals grown: [TranscriptTextReveal.Arrival],
    knownLength: Int?,
    linkIcons: (AttributedString) -> InlineLinkPresentation?
  ) -> Self {
    let sessions = SessionLinkText.present(styled, targets: targets)
    let text = sessions?.text ?? styled
    let arrivals = sessions?.arrivals(grown) ?? grown
    let known = sessions == nil ? knownLength : sessions?.knownLength(knownLength)
    let links = linkIcons(text)
    return Self(
      text: links?.text ?? text,
      arrivals: links?.arrivals(arrivals) ?? arrivals,
      knownLength: links?.knownLength(known) ?? known,
      links: links,
      sessionIDs: sessions?.ids ?? []
    )
  }
}
