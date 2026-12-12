import SwiftUI

/// Always equal: a surface's handler always does the same thing (quote into
/// its composer), and a new closure on every reconfigured cell (each streamed
/// delta) must not redraw every Markdown block that reads it.
struct QuoteTextHandler: Equatable {
  var quote: (String) -> Void = { _ in }

  static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
  @Entry var quoteText: QuoteTextHandler?
}

extension View {
  @ViewBuilder
  func quoteSelectionSource(
    for kind: OpenCodeMarkdownBlock.Kind,
    handler: QuoteTextHandler?
  ) -> some View {
    if let handler, let source = QuoteSelectionBlockSource(kind: kind) {
      self
        .accessibilityAction(named: Text("Quote")) {
          if let text = source.fullBlockQuoteText() {
            handler.quote(text)
          }
        }
    } else {
      self
    }
  }
}

/// A block's whole text for VoiceOver's Quote action. Selections quote
/// through the reply's selection (`TranscriptReplySelectionView`).
struct QuoteSelectionBlockSource {
  private let kind: OpenCodeMarkdownBlock.Kind

  init?(kind: OpenCodeMarkdownBlock.Kind) {
    switch kind {
    case let .paragraph(attributed),
         let .blockquote(attributed),
         let .heading(_, attributed),
         let .numberedItem(_, attributed),
         let .listItem(_, _, attributed):
      guard Self.hasNonWhitespace(attributed.characters) else { return nil }
      self.kind = kind
    case let .code(code):
      guard Self.hasNonWhitespace(code.source) else { return nil }
      self.kind = kind
    case .divider, .pullRequest, .files, .image, .table, .math, .mermaid:
      return nil
    }
  }

  func fullBlockQuoteText() -> String? {
    switch kind {
    case let .paragraph(attributed),
         let .blockquote(attributed),
         let .heading(_, attributed):
      let text = String(attributed.characters)
      return MarkdownQuote.blockquote(from: text) != nil ? text : nil
    case let .numberedItem(marker, attributed):
      let itemText = String(attributed.characters)
      guard MarkdownQuote.blockquote(from: itemText) != nil else { return nil }
      return "\(marker) \(itemText)"
    case let .listItem(marker, _, attributed):
      let itemText = String(attributed.characters)
      guard MarkdownQuote.blockquote(from: itemText) != nil else { return nil }
      let prefix: String = switch marker {
      case OpenCodeMarkdownBlock.doneTask: "- [x]"
      case OpenCodeMarkdownBlock.activeTask: "- [~]"
      case OpenCodeMarkdownBlock.openTask: "- [ ]"
      default: "-"
      }
      return "\(prefix) \(itemText)"
    case let .code(code):
      guard MarkdownQuote.blockquote(from: code.source) != nil else { return nil }
      return MarkdownQuote.fencedCode(code.source, language: code.language)
    case .divider, .pullRequest, .files, .image, .table, .math, .mermaid:
      return nil
    }
  }

  private static func hasNonWhitespace<S: Sequence>(_ characters: S) -> Bool where S.Element == Character {
    characters.contains { !$0.isWhitespace }
  }
}
