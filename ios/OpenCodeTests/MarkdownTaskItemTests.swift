import Foundation
import Testing
@testable import OpenCode

struct MarkdownTaskItemTests {
  @Test
  func activeTaskItemsParseRoundTripAndIgnoreNonTaskSyntax() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    - [ ] Open item
    - [~] Wave 2 PR 3b
    * [~] Star active item
      - [~] Nested active subitem
    - [x] Done item
    - [~]no-space stays bullet
    - [~]
    1. [~] Numbered stays numbered

    Inline foo[~]bar stays prose.

    [~] inline text stays prose.
    """)

    let summary = blocks.map { block -> String in
      switch block.kind {
      case let .listItem(marker, level, text):
        return "list(\(level),\(marker)):\(String(text.characters))"
      case let .numberedItem(marker, text):
        return "num(\(marker)):\(String(text.characters))"
      case let .paragraph(text):
        return "para:\(String(text.characters))"
      default:
        return "other"
      }
    }

    #expect(summary == [
      "list(0,[ ]):Open item",
      "list(0,[~]):Wave 2 PR 3b",
      "list(0,[~]):Star active item",
      "list(1,[~]):Nested active subitem",
      "list(0,[x]):Done item",
      "list(0,•):[~]no-space stays bullet",
      "list(0,•):[~]",
      "num(1.):[~] Numbered stays numbered",
      "para:Inline foo[~]bar stays prose.",
      "para:[~] inline text stays prose.",
    ])

    let roundTripped = OpenCodeMarkdownBlock.markdown(from: blocks)
    #expect(roundTripped == """
    - [ ] Open item
    - [~] Wave 2 PR 3b
    - [~] Star active item
      - [~] Nested active subitem
    - [x] Done item
    - [~]no-space stays bullet
    - [~]
    1. [~] Numbered stays numbered

    Inline foo[~]bar stays prose.

    [~] inline text stays prose.
    """)
  }

  @Test
  func quoteSelectionPreservesActiveTaskPrefix() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    - [ ] Open item
    - [~] Active item
      - [~] Nested active item
    - [x] Done item
    - Plain bullet
    """)

    let quotes = blocks.map { QuoteSelectionBlockSource(kind: $0.kind)?.fullBlockQuoteText() }
    #expect(quotes == [
      "- [ ] Open item",
      "- [~] Active item",
      "- [~] Nested active item",
      "- [x] Done item",
      "- Plain bullet",
    ])
  }
}
