import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct MarkdownBlockTests {
  /// Streamed word by word, a block's marker arrives before its first word.
  /// It waits for that word, so no prefix draws as a paragraph that then
  /// becomes a list item or heading: each block keeps its kind as it grows.
  @Test func streamingTextHoldsABlockMarkerUntilItsFirstWord() {
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n-") == "Done.\n\n")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("##") == "")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Steps:\n\n12.") == "Steps:\n\n")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n- The") == "Done.\n\n- The")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Done.\n\n---") == "Done.\n\n---")
    #expect(OpenCodeMarkdownBlock.holdingPendingMarker("Costs 5 -") == "Costs 5 -")

    let source = "## What changed\n\nThe transcript grows in place.\n\n- One item.\n- Two items.\n\n1. First\n2. Second\n\n> Quoted\n\nThe end."
    func kind(_ block: OpenCodeMarkdownBlock) -> String { String(String(describing: block.kind).prefix(while: { $0 != "(" })) }
    var kinds: [Int: String] = [:]
    for token in source.matches(of: /\s*\S+/).map({ $0.range.upperBound }) {
      let shown = OpenCodeMarkdownBlock.holdingPendingMarker(String(source[..<token]))
      for block in OpenCodeMarkdownBlock.blocks(from: shown, inlineCache: nil) {
        #expect(kinds[block.id, default: kind(block)] == kind(block), "block \(block.id) changed kind at \(shown.debugDescription)")
        kinds[block.id] = kind(block)
      }
    }
  }

  @Test func fenceScanPreservesTheOriginalUTF8Segments() {
    let boundaries = ["", "`", "``", "```", "````", "\r\n", "\0", "é", "e\u{301}", "\u{301}", "\u{200D}", "🧑🏽‍💻", "\u{1FEF}"]
    for prefix in boundaries {
      for middle in boundaries {
        for suffix in boundaries {
          let source = prefix + "```" + middle + "```" + suffix
          #expect(OpenCodeMarkdownBlock.codeFenceSegments(in: source).map { Data($0.utf8) }
            == source.components(separatedBy: "```").map { Data($0.utf8) })
        }
      }
    }
  }

  @Test func codeFencesRespectUnicodeGraphemeBoundaries() {
    let source = "let café = \"🧑🏽‍💻\""
    // A joiner on the last backtick makes it part of that grapheme rather
    // than a plain closing fence. Keep the existing parser's boundary rule.
    for suffix in ["\u{200D}", "\u{301}"] {
      let blocks = OpenCodeMarkdownBlock.blocks(from: "```swift\n\(source)\n```\(suffix)")
      guard case let .code(code)? = blocks.first?.kind else {
        Issue.record("Expected an open code fence")
        continue
      }
      #expect(code.source == source + "\n```" + suffix)
    }
    let blocks = OpenCodeMarkdownBlock.blocks(from: "```swift\n\(source)\n```\n\nTail e\u{301}")
    #expect(blocks.count == 2)
    guard case let .code(code) = blocks[0].kind else {
      Issue.record("Expected a code block")
      return
    }
    #expect(Array(code.source.utf8) == Array(source.utf8))
    #expect(blocks[1].markdown == "Tail e\u{301}")
  }

  @Test func inlineReuseMatchesFreshParsingAtEveryStreamingBoundary() {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    var previous: [OpenCodeMarkdownBlock] = []
    let documents = [
      "## Heading\n\n1. **First**\n   - `Sources/One.swift`\n\n> Quote *two*\n> still quoted\n\nAfter 🧑🏽‍💻 e\u{301}",
      "Before\n\n```swift\nlet value = \"hello\"\n```\n\n| File | State |\n|---|---|\n| [report](reports/one.pdf) | **Ready** |\n\nAfter",
      "[one](reports/one.pdf)\n\n[again](reports/one.pdf)\n\n[scheme](opencode-file://open?path=reports/two.pdf)\n\n![clip](clips/one.mp4)\n\n---\n\nhttps://github.com/example/project/pull/42",
      "Escaped \\*text\\*, &amp; entities, <https://example.com>, ~~removed~~ and `a\\b`.\n\n- _Unfinished",
      "- [ ] Open **task**\n- [~] Active *task*\n  - [x] Done `Sources/One.swift`\n- [X] Uppercase\n\nSame **task**",
    ]
    for document in documents {
      let characters = Array(document)
      // Rewind too: a refresh may replace the whole text, not just append.
      for length in Array(0...characters.count) + Array((0...characters.count).reversed()) {
        let text = String(characters.prefix(length))
        let fresh = OpenCodeMarkdownBlock.blocks(from: text, inlineCache: nil)
        previous = OpenCodeMarkdownBlock.blocks(from: text, inlineCache: cache, reusing: previous)
        #expect(previous == fresh)
        // HighlightedCode equality intentionally compares source/language;
        // also compare rendered attributes to catch a wrong-language reuse.
        #expect(highlightedCode(in: previous) == highlightedCode(in: fresh))
      }
    }
  }

  @Test func codeReuseTracksLanguageSourceAndReplacement() {
    let code = "const value = 'hello' // note"
    let documents = [
      "```swift\n\(code)\n```", "```typescript\n\(code)\n```", "```\n\(code)\n```",
      "```python\n# comment\n```", "```swift\n# comment\n```",
      "```swift\nlet café = 1\n```", "```swift\nlet cafe\u{301} = 1\n```",
      "```swift\nlet value = 1\n```\n\n```swift\nlet value = 1\n```",
      "```swift\nlet value = 2\n```", "No code remains",
    ]
    var previous: [OpenCodeMarkdownBlock] = []
    for document in documents {
      let fresh = OpenCodeMarkdownBlock.blocks(from: document, inlineCache: nil)
      previous = OpenCodeMarkdownBlock.blocks(from: document, reusing: previous)
      #expect(previous == fresh)
      #expect(highlightedCode(in: previous) == highlightedCode(in: fresh))
      #expect(Array(OpenCodeMarkdownBlock.markdown(from: previous).utf8)
        == Array(OpenCodeMarkdownBlock.markdown(from: fresh).utf8))
    }
  }

  private func highlightedCode(in blocks: [OpenCodeMarkdownBlock]) -> [AttributedString] {
    blocks.compactMap { if case let .code(code) = $0.kind { code.text } else { nil } }
  }

  @Test func inlineReuseDistinguishesCanonicallyEquivalentSourceBytes() {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    for source in ["café", "cafe\u{301}", "`café.swift`", "`cafe\u{301}.swift`"] {
      let cached = OpenCodeMarkdownBlock.blocks(from: source, inlineCache: cache)
      let fresh = OpenCodeMarkdownBlock.blocks(from: source, inlineCache: nil)
      #expect(cached == fresh)
      #expect(Array(OpenCodeMarkdownBlock.markdown(from: cached).utf8)
        == Array(OpenCodeMarkdownBlock.markdown(from: fresh).utf8))
    }
  }

  @Test func inlineReuseHasHardEntryAndUTF8SourceBounds() {
    let cache = OpenCodeMarkdownBlock.InlineCache(maximumEntries: 3, maximumSourceBytes: 64)
    for index in 0..<30 {
      let source = "**\(index)** 🧑🏽‍💻"
      #expect(OpenCodeMarkdownBlock.blocks(from: source, inlineCache: cache)
        == OpenCodeMarkdownBlock.blocks(from: source, inlineCache: nil))
      #expect(cache.entryCount <= 3)
      #expect(cache.retainedSourceBytes <= 64)
    }
    let count = cache.entryCount
    let bytes = cache.retainedSourceBytes
    let oversized = String(repeating: "😀", count: 100)
    #expect(OpenCodeMarkdownBlock.blocks(from: oversized, inlineCache: cache)
      == OpenCodeMarkdownBlock.blocks(from: oversized, inlineCache: nil))
    #expect(cache.entryCount == count)
    #expect(cache.retainedSourceBytes == bytes)
    // Evicted entries still parse normally when used again.
    #expect(OpenCodeMarkdownBlock.blocks(from: "**0** 🧑🏽‍💻", inlineCache: cache)
      == OpenCodeMarkdownBlock.blocks(from: "**0** 🧑🏽‍💻", inlineCache: nil))
    let disabled = OpenCodeMarkdownBlock.InlineCache(maximumEntries: 0)
    _ = OpenCodeMarkdownBlock.blocks(from: "No storage", inlineCache: disabled)
    #expect(disabled.entryCount == 0)
    #expect(disabled.retainedSourceBytes == 0)
  }

  @Test func concurrentInlineCacheMissesKeepResultsAndAccountingConsistent() async {
    let cache = OpenCodeMarkdownBlock.InlineCache()
    let texts = (0..<8).map { "Value **\($0)** [file](files/\($0).pdf)" }
    let expected = texts.map { OpenCodeMarkdownBlock.blocks(from: $0, inlineCache: nil) }
    let matches = await withTaskGroup(of: Bool.self) { group in
      for index in 0..<64 {
        group.addTask {
          OpenCodeMarkdownBlock.blocks(from: texts[index % 8], inlineCache: cache) == expected[index % 8]
        }
      }
      var matches = true
      for await result in group { matches = matches && result }
      return matches
    }
    #expect(matches)
    #expect(cache.entryCount == texts.count)
    #expect(cache.retainedSourceBytes == texts.reduce(0) { $0 + $1.utf8.count })
  }

  @Test func thematicBreaksRenderAsDividersNotText() {
    func kinds(_ text: String) -> [String] {
      OpenCodeMarkdownBlock.blocks(from: text).map { block in
        switch block.kind {
        case .divider: "divider"
        case .paragraph: "paragraph"
        case .table: "table"
        default: "other"
        }
      }
    }
    #expect(kinds("First answer.\n\n---\n\nSecond answer.") == ["paragraph", "divider", "paragraph"])
    #expect(kinds("A\n\n***\n\nB\n\n_ _ _\n\nC") == ["paragraph", "divider", "paragraph", "divider", "paragraph"])
    #expect(kinds("A\n\n- - -\n\nB") == ["paragraph", "divider", "paragraph"])
    // Still streaming: two dashes are not yet a break.
    #expect(kinds("A\n\n--") == ["paragraph", "paragraph"])
    #expect(kinds("| a | b |\n|---|---|\n| 1 | 2 |") == ["table"])
    // A bullet is still a bullet.
    #expect(!kinds("- item").contains("divider"))
    #expect(OpenCodeMarkdownBlock.markdown(from: OpenCodeMarkdownBlock.blocks(from: "A\n\n---\n\nB")) == "A\n\n---\n\nB")
  }

  @Test func numberedMarkersAreSeparateFromWrappedContent() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "9. A **bold** item\n   with a continuation\n10. Next item\n\nAfter")
    #expect(blocks.count == 3)
    guard case let .numberedItem(marker, content) = blocks[0].kind,
          case let .numberedItem(next, _) = blocks[1].kind,
          case .paragraph = blocks[2].kind else {
      Issue.record("Expected two numbered items followed by ordinary prose")
      return
    }
    #expect(marker == "9.")
    #expect(next == "10.")
    #expect(String(content.characters).contains("with a continuation"))
    #expect(content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
  }
  @Test func blockquoteSeparatesProseAndPreservesInlineFormatting() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Before\n> A **quoted** line\n> continuation\n>\n> Second paragraph\nAfter")
    #expect(blocks.count == 3)
    guard blocks.count == 3, case let .blockquote(quote) = blocks[1].kind else {
      Issue.record("Expected a blockquote between prose blocks")
      return
    }
    #expect(String(quote.characters) == "A quoted line\ncontinuation\n\nSecond paragraph")
    #expect(quote.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
  }

  @Test
  func splitsParagraphsAndFencedCode() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Here is **bold** text.

    ```swift
    let x = 1
    ```

    Trailing paragraph.
    """)

    #expect(blocks.count == 3)
    guard case .paragraph = blocks[0].kind else { Issue.record("expected paragraph"); return }
    guard case let .code(code) = blocks[1].kind else { Issue.record("expected code"); return }
    #expect(code.source == "let x = 1")
    #expect(String(code.text.characters) == "let x = 1")
    guard case .paragraph = blocks[2].kind else { Issue.record("expected paragraph"); return }
  }

  @Test
  func standaloneMarkdownImagesBecomeViewableBlocks() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Before

    ![Build graph](artifacts/build-graph.png)

    After
    """)

    #expect(blocks.count == 3)
    guard case let .image(alt, source) = blocks[1].kind else {
      Issue.record("expected an image between prose blocks")
      return
    }
    #expect(alt == "Build graph")
    #expect(source == "artifacts/build-graph.png")
    #expect(try JSONDecoder().decode(OpenCodeMarkdownBlock.self, from: JSONEncoder().encode(blocks[1])) == blocks[1])
  }

  @Test
  func markdownImageClientDecodesDataURIAndCachesInIsolatedTestScope() async {
    let client = OpenCodeClient.testValue
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let dataURI = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    let key = "\(server.persistenceID)|/tmp|\(dataURI)"
    #expect(client.cachedMarkdownImage(key) == nil)
    let loaded = await client.markdownImage(server, "/tmp", dataURI, nil)
    #expect(loaded != nil)
    #expect(client.cachedMarkdownImage(key) === loaded)
    #expect(OpenCodeClient.testValue.cachedMarkdownImage(key) == nil, "Each test client has its own cache")
  }

  /// The transcript cache persists code blocks; an encoded `Color` freezes
  /// the appearance it was resolved in, so only source + language may be
  /// stored and the block must be re-highlighted on decode.
  @Test
  func cachedCodeBlocksPersistSourceOnlyAndRehighlight() throws {
    let block = OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: "let x = 1", language: "swift")))
    let data = try JSONEncoder().encode(block)
    let json = String(decoding: data, as: UTF8.self)
    #expect(json.contains("\"source\""))
    #expect(!json.contains("ForegroundColor"), "colours must not be persisted")

    let decoded = try JSONDecoder().decode(OpenCodeMarkdownBlock.self, from: data)
    #expect(decoded == block)
    guard case let .code(code) = decoded.kind else { Issue.record("expected code"); return }
    #expect(code.text == SyntaxHighlighter.highlight("let x = 1", language: "swift"))
  }

  @Test
  func highlightingPreservesTextAndColorsKeywords() {
    let source = """
    // add
    func add(a: Int) -> Int { return a + 1 }
    """
    let highlighted = SyntaxHighlighter.highlight(source, language: "swift")

    #expect(String(highlighted.characters) == source)

    let coloredWords = highlighted.runs.compactMap { run -> String? in
      guard run.foregroundColor != nil else { return nil }
      return String(highlighted.characters[run.range])
    }
    #expect(coloredWords.contains("func"))
    #expect(coloredWords.contains("return"))
    #expect(coloredWords.contains("Int"))
    #expect(coloredWords.contains("// add"))
    #expect(coloredWords.contains("1"))
  }

  @Test
  func highlightingHandlesStringsAndUnknownLanguage() {
    let source = "print(\"hi there\") # note"
    let highlighted = SyntaxHighlighter.highlight(source, language: nil)

    #expect(String(highlighted.characters) == source)
    let coloredWords = highlighted.runs.compactMap { run -> String? in
      guard run.foregroundColor != nil else { return nil }
      return String(highlighted.characters[run.range])
    }
    #expect(coloredWords.contains("\"hi there\""))
    #expect(coloredWords.contains("# note"))
  }

  @Test
  func plainTextIsASingleParagraph() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "just text")
    #expect(blocks.count == 1)
  }

  @Test(arguments: [
    ("swift", "🧑🏽‍💻 let café = \"e\u{301} 🐈\" // τέλος\nreturn café", ["let", "\"e\u{301} 🐈\"", "// τέλος", "return"]),
    ("typescript", "const café = 'it\\'s 🐈'; /* 注釈 */ return 42", ["const", "'it\\'s 🐈'", "/* 注釈 */", "return", "42"]),
    ("python", "def résumé():\n  return '👋' # 끝", ["def", "return", "'👋'", "# 끝"]),
    ("swift", "let value = \"unfinished 🐈", ["let", "\"unfinished 🐈"]),
    ("swift", "", []),
  ])
  func highlightingKeepsUnicodeAndPartialTokenBoundaries(language: String, source: String, tokens: [String]) {
    let highlighted = SyntaxHighlighter.highlight(source, language: language)
    #expect(String(highlighted.characters) == source)
    #expect(highlighted.runs.compactMap { run in
      run.foregroundColor == nil ? nil : String(highlighted.characters[run.range])
    } == tokens)
  }

  @Test
  func blankLinesAndListItemsSplitBlocks() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    First paragraph.

    Second paragraph.
    - item one
    - item two
    """)

    #expect(blocks.count == 4)
    guard case let .listItem("•", 0, item) = blocks[2].kind else { Issue.record("expected a bullet"); return }
    #expect(String(item.characters) == "item one")
  }

  @Test
  func nestedListItemsKeepTheirLevel() {
    func shape(_ text: String) -> [String] {
      OpenCodeMarkdownBlock.blocks(from: text).map { block in
        switch block.kind {
        case let .numberedItem(marker, _): "\(marker)0"
        case let .listItem(marker, level, _): "\(marker)\(level)"
        case .paragraph: "p"
        default: "other"
        }
      }
    }
    // Bullets under a numbered item, at three spaces (the item's text column).
    #expect(shape("1. **Architecture:** thin\n2. **Routing:** focus first\n   - The focused session\n   - `HOME` is bound\n3. Last") == ["1.0", "2.0", "•1", "•1", "3.0"])
    // Two- and four-space nesting, a third level, and a return to the top.
    #expect(shape("- a\n  - b\n    - c\n- d") == ["•0", "•1", "•2", "•0"])
    #expect(shape("- a\n    - b\n- c") == ["•0", "•1", "•0"])
    // A nested numbered list keeps its numbers, indented.
    #expect(shape("- a\n  1. b\n  2. c") == ["•0", "1.1", "2.1"])
    // Prose ends the list; the next list starts at the top again.
    #expect(shape("- a\n  - b\n\nAfter\n\n  - c") == ["•0", "•1", "p", "•0"])
  }

  @Test
  func extractsPullRequestCards() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    PR: https://github.com/anomalyco/opencode/pull/41189 — all green.
    """)

    #expect(blocks.count == 2)
    guard case let .pullRequest(title, url) = blocks[1].kind else { Issue.record("expected PR card"); return }
    #expect(title == "anomalyco/opencode #41189")
    #expect(url.absoluteString == "https://github.com/anomalyco/opencode/pull/41189")
  }

  @Test
  func parsesPipeTables() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    Intro.

    | Runtime | Notes |
    |---|---|
    | gVisor | default |
    | runc | weaker isolation |

    After.
    """)

    #expect(blocks.count == 3)
    guard case let .table(header, rows) = blocks[1].kind else { Issue.record("expected table"); return }
    #expect(header.map { String($0.characters) } == ["Runtime", "Notes"])
    #expect(rows.count == 2)
    #expect(rows[1].map { String($0.characters) } == ["runc", "weaker isolation"])
  }

  @Test
  func pipeTableAppearsAndAddsRowsBeforeTheStreamEnds() {
    var streamed = ""
    let chunks = [
      "| Fruit | Color |\n",
      "|---|---|\n",
      "| Apple | Red |\n",
      "| Pear | Gre",
      "en |\n",
    ]
    for (index, chunk) in chunks.enumerated() {
      streamed += chunk
      let blocks = OpenCodeMarkdownBlock.blocks(from: streamed)
      if index == 0 {
        #expect(!blocks.contains { if case .table = $0.kind { true } else { false } })
        continue
      }
      guard let table = blocks.first(where: { if case .table = $0.kind { true } else { false } }),
            case let .table(header, rows) = table.kind else {
        Issue.record("The table must appear when the separator arrives, not at text.ended")
        return
      }
      #expect(header.map { String($0.characters) } == ["Fruit", "Color"])
      #expect(rows.count == [0, 0, 1, 2, 2][index])
      if index == 3 { #expect(String(rows[1][1].characters) == "Gre") }
      if index == 4 { #expect(String(rows[1][1].characters) == "Green") }
    }
  }

  @Test
  func extractsHeadings() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    ## Section

    Body text.
    """)

    #expect(blocks.count == 2)
    guard case let .heading(level, heading) = blocks[0].kind else { Issue.record("expected heading"); return }
    #expect(level == 2)
    #expect(String(heading.characters) == "Section")
    guard case .paragraph = blocks[1].kind else { Issue.record("expected paragraph"); return }
  }

  @Test
  func hashesWithoutASpaceStayProse() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: """
    #114 merged, #26 closed — both stories unlocked.

    ##not a heading either
    """)

    #expect(blocks.count == 2)
    for block in blocks {
      guard case .paragraph = block.kind else { Issue.record("expected paragraph, got \(block.kind)"); continue }
    }
  }

  @Test
  func aTabAfterTheHashesStillMakesAHeading() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "###\tSection")
    guard case let .heading(level, heading)? = blocks.first?.kind else { Issue.record("expected heading"); return }
    #expect(level == 3)
    #expect(String(heading.characters) == "Section")
  }

  @Test @MainActor
  func inlineCodeInHeadingsUsesTheHeadingsSizeMonospacedAndSemibold() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "# Upgrade `rc.118` now", inlineCache: nil)
    guard case let .heading(level, heading)? = blocks.first?.kind else {
      Issue.record("Expected a heading block")
      return
    }
    #expect(level == 1)

    let store = TuningStore(defaults: nil)
    let style = MarkdownStyle(store: store)
    let paragraphStyled = style.styled(heading)
    let paragraphCodeFonts = paragraphStyled.runs.compactMap { run -> Font? in
      guard run.inlinePresentationIntent?.contains(.code) == true else { return nil }
      return run.font
    }
    #expect(paragraphCodeFonts == [.system(.subheadline, design: .monospaced)])

    let expected: [(Int, Font)] = [
      (1, .system(.title2, design: .monospaced).weight(.semibold)),
      (2, .system(.title3, design: .monospaced).weight(.semibold)),
      (3, .system(size: 18, weight: .semibold, design: .monospaced)),
      (4, .system(.headline, design: .monospaced).weight(.semibold)),
    ]
    for (hLevel, expectedFont) in expected {
      let styled = style.styled(heading, inHeading: hLevel)
      let codeRuns = styled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
      #expect(codeRuns.count == 1)
      if let run = codeRuns.first {
        #expect(run.font == expectedFont)
        #expect(run.backgroundColor == ThemePalette.inlineCodeFill)
        #expect(run.foregroundColor == ThemePalette.strongText)
      }
    }

    // Inline math inside H3 uses the 18 pt H3 point size (not 17 pt headline).
    #expect(style.headingPointSize(3) == 18)
    #expect(style.headingMathFontSize(3) == InlineMath.fontSize(pointSize: 18))
    #expect(style.headingMathFontSize(3) > InlineMath.fontSize(.headline, .large))
  }

  @Test
  func filePathInlineCodeKeepsItsBackgroundPillAndLink() {
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Check `OpenCode/SessionView.swift` alongside `ConfigPermissionV1`.",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    let style = MarkdownStyle()
    let styled = style.styled(paragraph)
    let codeRuns = styled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
    #expect(codeRuns.count == 2)
    guard codeRuns.count == 2 else { return }

    let fileRun = codeRuns[0]
    let plainRun = codeRuns[1]
    #expect(String(styled[fileRun.range].characters) == "OpenCode/SessionView.swift")
    #expect(fileRun.link != nil, "File-path inline code keeps its viewer link")
    #expect(fileRun.foregroundColor == nil, "Linked inline code keeps the link tint")
    #expect(fileRun.backgroundColor == ThemePalette.inlineCodeFill, "Linked inline code keeps its background pill")

    #expect(String(styled[plainRun.range].characters) == "ConfigPermissionV1")
    #expect(plainRun.link == nil)
    #expect(plainRun.foregroundColor == ThemePalette.strongText)
    #expect(plainRun.backgroundColor == ThemePalette.inlineCodeFill)

    // Inside a heading, file-path inline code also gets the heading's monospaced semibold font and pill fill.
    let headingStyled = style.styled(paragraph, inHeading: 1)
    let headingCodeRuns = headingStyled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
    #expect(headingCodeRuns.allSatisfy { $0.backgroundColor == ThemePalette.inlineCodeFill })
    #expect(headingCodeRuns.allSatisfy { $0.font == .system(.title2, design: .monospaced).weight(.semibold) })
    #expect(headingCodeRuns.first?.link != nil)
    #expect(headingCodeRuns.first?.foregroundColor == nil)
  }

  @Test @MainActor
  func increaseContrastUsesSecondaryOnHeaderProjectLine() {
    #expect(SessionView.headerProjectColor(for: .standard) == .primary.opacity(0.75))
    #expect(SessionView.headerProjectColor(for: .increased) == .secondary)
  }

  @Test @MainActor
  func consecutiveHeadingsUseHeadingBelowGapAndTabularDigitsAreApplied() {
    let h1: OpenCodeMarkdownBlock.Kind = .heading(level: 1, AttributedString("Title"))
    let h2: OpenCodeMarkdownBlock.Kind = .heading(level: 2, AttributedString("Subtitle"))
    let h3: OpenCodeMarkdownBlock.Kind = .heading(level: 3, AttributedString("Section"))
    let body: OpenCodeMarkdownBlock.Kind = .paragraph(AttributedString("Prose"))

    let style = MarkdownStyle()
    #expect(style.gap(after: body, before: h1) == 24)
    #expect(style.gap(after: h1, before: h2) == 8, "Consecutive headings use headingBelow, not headingAbove")
    #expect(style.gap(after: h2, before: h3) == 8)
    #expect(style.gap(after: h2, before: body) == 8)

    #expect(TranscriptTimeStamp.font == .caption.monospacedDigit())
    #expect(MarkdownTable.cellFont(isHeader: false) == .subheadline.monospacedDigit())
    #expect(MarkdownTable.cellFont(isHeader: true) == .subheadline.weight(.semibold).monospacedDigit())
  }

  @Test @MainActor
  func refinedStandardTypographyDefaultsAndIncreaseContrast() {
    let wasEnabled = TuningStore.shared.isEnabled
    TuningStore.shared.setEnabled(false)
    defer {
      if wasEnabled { TuningStore.shared.setEnabled(true) }
    }
    let store = TuningStore(defaults: nil)
    #expect(TranscriptTunables.bodySize.defaultValue == 17)
    #expect(TranscriptTunables.bodyLeading.defaultValue == 4.5)
    #expect(TranscriptTunables.bodyTone.defaultValue == 0.92)
    #expect(TranscriptTunables.h1Size.defaultValue == 22)
    #expect(TranscriptTunables.h2Size.defaultValue == 20)
    #expect(TranscriptTunables.h3Size.defaultValue == 18)
    #expect(TranscriptTunables.h3Weight.defaultValue == .bold)
    // Per Kit's note on D-52 option 2, Used N and Working stay at 17 pt body size.
    #expect(TranscriptTunables.metaSize.defaultValue == 17)
    #expect(TranscriptTunables.listNumSize.defaultValue == 13)
    #expect(TranscriptTunables.codeLeading.defaultValue == 3)
    #expect(TranscriptTunables.paragraphGap.defaultValue == MarkdownStyle.inheritedParagraphGap)
    #expect(TranscriptTunables.paragraphGap.label == "Paragraph gap (pt, 0 = 2 × flowHalf)")
    #expect(TranscriptMetrics.metaFont() == .body)
    #expect(TranscriptMetrics.metaFont(weight: .medium) == .body.weight(.medium))
    #expect(TranscriptMetrics.metaRollingFont == .textStyle(.body, monospacedDigits: true))

    let standard = MarkdownStyle(contrast: .standard, dynamicTypeSize: .large, store: store)
    #expect(standard.bodyFont == .body)
    #expect(standard.lineSpacing == 4.5)
    #expect(standard.codeLineSpacing == 3)
    #expect(standard.bodyColor == ThemePalette.bodyText(tone: 0.92))
    #expect(standard.headingFont(1) == .title2.weight(.bold))
    #expect(standard.headingFont(2) == .title3.weight(.semibold))
    #expect(standard.headingFont(3) == .system(size: 18, weight: .bold, design: .default))
    #expect(standard.headingFont(4) == .headline)
    #expect(standard.listNumberFont == .footnote.monospacedDigit())
    #expect(MarkdownStyle.paragraphGap == 16)
    #expect(standard.paragraphGap == 16)

    // Under Increase Contrast, body prose returns to full primary.
    let highContrast = MarkdownStyle(contrast: .increased, dynamicTypeSize: .large, store: store)
    #expect(highContrast.bodyColor == ThemePalette.strongText)

    // Bold spans pop at 100% primary against 92% body prose, while done-task
    // secondary items and links keep their own styles.
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Moving fixed **three subtle bugs** in [the stream](https://example.com).",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    let styledStandard = standard.styled(paragraph)
    let boldRuns = styledStandard.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(boldRuns.count == 1)
    #expect(boldRuns.first?.foregroundColor == ThemePalette.strongText)

    let styledSecondary = standard.styled(paragraph, secondary: true)
    let secondaryBold = styledSecondary.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(secondaryBold.first?.foregroundColor == nil)

    let styledHighContrast = highContrast.styled(paragraph)
    let contrastBold = styledHighContrast.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
    #expect(contrastBold.first?.foregroundColor == nil)
  }

  @Test @MainActor
  func accessibilityDynamicTypeScalesH3MarkersAndLeading() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TranscriptTunables.register(in: store)

    let ax3Traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(.accessibility3))
    let ax3 = MarkdownStyle(contrast: .standard, dynamicTypeSize: .accessibility3, store: store)

    let expectedH3Size = UIFontMetrics(forTextStyle: .headline).scaledValue(for: 18, compatibleWith: ax3Traits)
    #expect(ax3.headingPointSize(3) == expectedH3Size)
    #expect(ax3.headingFont(3) == .system(size: expectedH3Size, weight: .bold, design: .default))
    #expect(ax3.headingCodeFont(3) == .system(size: expectedH3Size, weight: .semibold, design: .monospaced))
    #expect(ax3.headingMathFontSize(3) == InlineMath.fontSize(pointSize: expectedH3Size))

    let expectedBodyLeading = UIFontMetrics(forTextStyle: .body).scaledValue(for: 4.5, compatibleWith: ax3Traits)
    let expectedCodeLeading = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 3, compatibleWith: ax3Traits)
    #expect(ax3.lineSpacing == expectedBodyLeading)
    #expect(ax3.lineSpacing > 4.5)
    #expect(ax3.codeLineSpacing == expectedCodeLeading)
    #expect(ax3.codeLineSpacing > 3)

    // Default 13 pt list numbers use `.footnote.monospacedDigit()`, and tuned
    // marker sizes scale along `.footnote` with Dynamic Type.
    #expect(ax3.listNumberFont == .footnote.monospacedDigit())
    store.set("transcript.typography.listNumSize", to: .number(14))
    let expectedMarkerSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 14, compatibleWith: ax3Traits)
    #expect(ax3.listNumberFont == Font.system(size: expectedMarkerSize, weight: .regular, design: .default).monospacedDigit())

    // Zero code leading (Before D-52) stays zero across Dynamic Type sizes.
    store.set("transcript.typography.codeLeading", to: .number(0))
    #expect(ax3.codeLineSpacing == 0)
  }

  @Test @MainActor
  func quotesAndTablesKeepMainColourPolicyAcrossContrastModes() {
    let store = TuningStore(defaults: nil)
    let standard = MarkdownStyle(contrast: .standard, dynamicTypeSize: .large, store: store)
    let increased = MarkdownStyle(contrast: .increased, dynamicTypeSize: .large, store: store)

    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "> Quoted **bold** and `inlineCode` stay on the quote's hierarchy.",
      inlineCache: nil
    )
    guard case let .blockquote(quote)? = blocks.first?.kind else {
      Issue.record("Expected a blockquote")
      return
    }

    for style in [standard, increased] {
      let styledQuote = style.styled(quote, tonesBody: false)
      let boldRuns = styledQuote.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
      let codeRuns = styledQuote.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
      let plainRuns = styledQuote.runs.filter { $0.inlinePresentationIntent == nil }
      #expect(boldRuns.count == 1)
      #expect(boldRuns.first?.foregroundColor == nil, "Quoted bold inherits the quote's .secondary style without jumping to .primary")
      #expect(plainRuns.allSatisfy { $0.foregroundColor == nil })
      #expect(codeRuns.count == 1)
      #expect(codeRuns.first?.foregroundColor == ThemePalette.strongText)
      #expect(codeRuns.first?.backgroundColor == ThemePalette.inlineCodeFill)
    }

    // Under Increase Contrast, UIKit's secondary label colour (used by quoted
    // text and quoted bold) is never dimmer than in standard contrast.
    for userInterfaceStyle in [UIUserInterfaceStyle.light, .dark] {
      let normalTraits = UITraitCollection { traits in
        traits.userInterfaceStyle = userInterfaceStyle
        traits.accessibilityContrast = .normal
      }
      let highTraits = UITraitCollection { traits in
        traits.userInterfaceStyle = userInterfaceStyle
        traits.accessibilityContrast = .high
      }
      var normalAlpha: CGFloat = 0
      var highAlpha: CGFloat = 0
      UIColor.secondaryLabel.resolvedColor(with: normalTraits).getRed(nil, green: nil, blue: nil, alpha: &normalAlpha)
      UIColor.secondaryLabel.resolvedColor(with: highTraits).getRed(nil, green: nil, blue: nil, alpha: &highAlpha)
      #expect(highAlpha >= normalAlpha)
    }

    // Table headers and body cells keep main's inline code colour (.primary on
    // tertiarySystemFill) and never apply body-tone bold overrides.
    let cellBlocks = OpenCodeMarkdownBlock.blocks(from: "Header **bold** and `cellCode`", inlineCache: nil)
    guard case let .paragraph(cellText)? = cellBlocks.first?.kind else {
      Issue.record("Expected cell text")
      return
    }
    for style in [standard, increased] {
      let styledCell = style.styled(cellText, tonesBody: false)
      let codeRun = styledCell.runs.first { $0.inlinePresentationIntent?.contains(.code) == true }
      let boldRun = styledCell.runs.first { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
      #expect(codeRun?.foregroundColor == ThemePalette.strongText, "Table header and body inline code stays .primary as on main")
      #expect(codeRun?.backgroundColor == ThemePalette.inlineCodeFill)
      #expect(boldRun?.foregroundColor == nil)
    }
  }

  @Test @MainActor
  func multilineCodeMeasuredHeightEqualsSettledHeight() {
    let store = TuningStore(defaults: nil)
    let style = MarkdownStyle(store: store)
    let codeLeading = style.codeLineSpacing
    #expect(codeLeading == 3)

    let source = "let a = 1\nlet b = 2\nlet c = 3\nreturn a + b + c"
    let block = OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: source, language: "swift")))
    guard case let .code(code) = block.kind else {
      Issue.record("Expected code block")
      return
    }
    let reveal = TranscriptTextReveal()
    let now = 100.0
    reveal.now = { now }
    let active = [TranscriptTextReveal.Arrival(offset: 10, time: now - 0.05, duration: 0.2)]

    let streamingHost = UIHostingController(
      rootView: ArrivingText(
        text: code.text,
        arrivals: active,
        knownLength: source.count,
        lineSpacing: codeLeading
      ) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(codeLeading).foregroundStyle(.primary)
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    let settledHost = UIHostingController(
      rootView: ArrivingText(
        text: code.text,
        arrivals: [],
        knownLength: source.count,
        lineSpacing: codeLeading
      ) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(codeLeading).foregroundStyle(.primary)
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    let targetSize = CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude)
    let streamingHeight = streamingHost.sizeThatFits(in: targetSize).height
    let settledHeight = settledHost.sizeThatFits(in: targetSize).height
    #expect(streamingHeight == settledHeight)

    let unspacedHost = UIHostingController(
      rootView: ArrivingText(text: code.text, arrivals: [], lineSpacing: 0) {
        $0.font(TranscriptMetrics.codeFont).lineSpacing(0).foregroundStyle(.primary)
      }
    )
    let unspacedHeight = unspacedHost.sizeThatFits(in: targetSize).height
    #expect(settledHeight > unspacedHeight)
  }

  @Test @MainActor
  func paragraphGapSurvivesBakeAndExplicitInheritFollowsFlowHalf() {
    let offStore = TuningStore(defaults: nil)
    // Simulate `bun scripts/tune.ts bake` having rewritten `default:` to 18,
    // with tuning off so `value == defaultValue == 18`.
    let baked18 = Tunable<CGFloat>("transcript.typography.paragraphGap", "Paragraph gap (pt)", default: 18, in: 0...24, step: 1)
    #expect(offStore.value(of: baked18) == baked18.defaultValue)
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: offStore.value(of: baked18), flowHalf: 8) == 18)

    // Explicit inherit sentinel (`0`, live or baked) and `nil` follow `flowHalf * 2`.
    let bakedInherit = Tunable<CGFloat>(
      "transcript.typography.paragraphGap",
      "Paragraph gap (pt)",
      default: MarkdownStyle.inheritedParagraphGap,
      in: 0...24,
      step: 1
    )
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: offStore.value(of: bakedInherit), flowHalf: 10) == 20)
    #expect(MarkdownStyle.resolvedParagraphGap(paragraphGap: nil, flowHalf: 12) == 24)

    let liveStore = TuningStore(defaults: nil)
    liveStore.setEnabled(true)
    TranscriptTunables.register(in: liveStore)
    let style = MarkdownStyle(store: liveStore)

    // Because `paragraphGap` defaults to `0` (`inheritedParagraphGap`), tuning
    // `transcript.row.flowHalf` without touching `paragraphGap` produces
    // `flowHalf * 2` gaps.
    for (flowHalf, expectedGap) in [(CGFloat(8), CGFloat(16)), (6, 12), (10, 20), (12, 24)] {
      liveStore.set("transcript.row.flowHalf", to: .number(Double(flowHalf)))
      #expect(liveStore.value(of: TranscriptTunables.paragraphGap) == MarkdownStyle.inheritedParagraphGap)
      #expect(style.paragraphGap == expectedGap)
      #expect(TranscriptTunables.layoutSnapshot(in: liveStore).paragraphGap == expectedGap)
    }

    // A positive tuned value overrides the inherited gap until reset to `0`.
    liveStore.set("transcript.typography.paragraphGap", to: .number(18))
    #expect(style.paragraphGap == 18)
    #expect(TranscriptTunables.layoutSnapshot(in: liveStore).paragraphGap == 18)
  }

  @Test
  func markdownQuoteFormatsABlockquoteAndAppendsItToTheDraft() {
    #expect(MarkdownQuote.blockquote(from: "   \n ") == nil)
    #expect(MarkdownQuote.blockquote(from: "One\nTwo") == "> One\n> Two")
    #expect(MarkdownQuote.blockquote(from: "One\u{2028}Two\u{2029}Three") == "> One\n> Two\n> Three")
    #expect(MarkdownQuote.append("> One", to: "") == "> One\n\n")
    #expect(MarkdownQuote.append("> Two", to: "Existing draft\n") == "Existing draft\n\n> Two\n\n")
    #expect(MarkdownQuote.fencedCode("let x = 1\n", language: "swift") == "```swift\nlet x = 1\n```")
    #expect(MarkdownQuote.fencedCode("a ``` b", language: nil) == "````\na ``` b\n````")
  }
}

@MainActor
struct TranscriptTextRevealTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }

  @Test func onlyTextThatArrivesAfterTheFirstRenderFades() {
    let reveal = TranscriptTextReveal()
    // History, or a reply's first frame: nothing fades.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0).isEmpty)
    // The same render again records nothing.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0.01).isEmpty)
    // Growth fades from where the block ended.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
      == [0: [.init(offset: 5, time: 0.05)]])
    // Two chunks within the fade keep their own times; earlier text never fades again.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.1)
      == [0: [.init(offset: 5, time: 0.05), .init(offset: 11, time: 0.1)]])
    // A new block in a reply on screen arrives whole.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend\n\nNext"), now: 0.2)
      == [0: [.init(offset: 5, time: 0.05), .init(offset: 11, time: 0.1)], 1: [.init(offset: 0, time: 0.2)]])
    // Once the fade has run, a reload or reused cell draws it plainly.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend\n\nNext"), now: 1).isEmpty)
  }

  @Test func aBlockChangingKindReplacesItselfWithoutFading() {
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: blocks("Intro"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Intro\n\n| a | b |"), now: 0.5)
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Intro\n\n| a | b |\n| --- | --- |\n| 1 | 2 |"), now: 1.0).isEmpty)
  }

  @Test func aBlockMergedAwayAndStreamedInAgainFades() {
    func paragraph(_ id: Int, _ text: String) -> OpenCodeMarkdownBlock {
      OpenCodeMarkdownBlock(id: id, kind: .paragraph(AttributedString(text)))
    }
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello"), paragraph(1, "World")], now: 0)
    // The second block merges into the first…
    _ = reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello World")], now: 1)
    // …and a new one streams in at its index: it arrives whole.
    #expect(reveal.arrivals(item: "reply", blocks: [paragraph(0, "Hello World"), paragraph(1, "Next")], now: 2)
      == [1: [.init(offset: 0, time: 2)]])
  }

  @Test func shrinkingTextDropsArrivalsPastItsEnd() {
    let reveal = TranscriptTextReveal()
    _ = reveal.arrivals(item: "reply", blocks: blocks("Some **bo"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Some **bold"), now: 0.05)
    // `**bold**` closes: two characters fewer are shown.
    let arrivals = reveal.arrivals(item: "reply", blocks: blocks("Some **bold**"), now: 0.06)
    #expect((arrivals[0] ?? []).allSatisfy { $0.offset < 9 })
  }

  @Test func singleOverlaySplitMatchesLegacyBoundaryAcrossShortAndLongBlocks() {
    let sample = AttributedString((0..<40).map { "Chunk \($0) with some words. " }.joined())
    let count = sample.characters.count
    for offset in [0, 5, count / 4, count / 2, count - 12, count] {
      let active = [TranscriptTextReveal.Arrival(offset: offset, time: 0.05)]
      let split = ArrivingText<Text>.split(sample, at: offset, knownLength: count)
      let legacyBase = ArrivingText<Text>.legacyShowing(sample, arrival: nil, of: active)
      let legacyOverlay = ArrivingText<Text>.legacyShowing(sample, arrival: active[0], of: active)
      #expect(split.count == count)
      #expect(split.base == legacyBase)
      #expect(split.overlay == legacyOverlay)
    }
    let multiActive = [
      TranscriptTextReveal.Arrival(offset: count - 30, time: 0.02),
      TranscriptTextReveal.Arrival(offset: count - 18, time: 0.08),
      TranscriptTextReveal.Arrival(offset: count - 6, time: 0.14),
    ]
    let multi = ArrivingText<Text>.splitChunks(sample, active: multiActive, knownLength: count)
    #expect(multi.base == ArrivingText<Text>.legacyShowing(sample, arrival: nil, of: multiActive))
    #expect(multi.overlays.count == 3)
    for (idx, arrival) in multiActive.enumerated() {
      #expect(multi.overlays[idx].text == ArrivingText<Text>.legacyShowing(sample, arrival: arrival, of: multiActive))
    }
    let step1Text = AttributedString("Each arriving chunk fades in over ")
    let step1Active = [
      TranscriptTextReveal.Arrival(offset: 0, time: 0.02),
      TranscriptTextReveal.Arrival(offset: 20, time: 0.08),
    ]
    let step1 = ArrivingText<Text>.splitChunks(step1Text, active: step1Active)
    let step2Text = AttributedString("Each arriving chunk fades in over **200 ms** while ")
    let step2Active = step1Active + [TranscriptTextReveal.Arrival(offset: 34, time: 0.14)]
    let step2 = ArrivingText<Text>.splitChunks(step2Text, active: step2Active)
    #expect(step1.overlays[0].key(holding: true) == step2.overlays[0].key(holding: true))
    #expect(step1.overlays[1].key(holding: true) == step2.overlays[1].key(holding: true))
    #expect(step1.overlays[0].heldText(holding: false) == step2.overlays[0].heldText(holding: false))
    #expect(step1.overlays[1].heldText(holding: false) == step2.overlays[1].heldText(holding: false))
  }

  @Test func twentyKilobyteStreamedReplyInTwoHundredChunksStaysWithinPerFlushBudget() {
    let chunkString = String(repeating: "token_stream_word ", count: 5) + "end_chunk " // 100 bytes
    #expect(chunkString.utf8.count == 100)
    let reveal = TranscriptTextReveal()
    reveal.chunkDuration = { 0.20 }
    reveal.chunkStagger = { 0 }

    var accumulated = ""
    accumulated.reserveCapacity(20_000)
    var attributed = AttributedString()
    let chunkAttributed = AttributedString(chunkString)

    var prevKeys: [Int: ArrivingText<Text>.ChunkKey] = [:]
    var flushMicros: [Double] = []
    flushMicros.reserveCapacity(200)

    for step in 0..<200 {
      accumulated += chunkString
      attributed += chunkAttributed
      let now = Double(step) * 0.05 // 4 active chunks in flight per flush
      let block = OpenCodeMarkdownBlock(id: 0, kind: .paragraph(attributed))
      let t0 = CACurrentMediaTime()
      let arrivalsByBlock = reveal.arrivals(item: "stream-20kb", blocks: [block], now: now)
      let active = (arrivalsByBlock[0] ?? []).filter { now - $0.time < $0.duration }
      let knownLength = reveal.length(item: "stream-20kb", blockID: 0)
      let chunks = ArrivingText<Text>.splitChunks(attributed, active: active, knownLength: knownLength)
      var nextKeys: [Int: ArrivingText<Text>.ChunkKey] = [:]
      for slice in chunks.overlays {
        let key = slice.key(holding: true)
        nextKeys[slice.offset] = key
        if let prev = prevKeys[slice.offset] {
          #expect(prev == key, "Existing active chunk key must stay O(1)-equal across flushes")
        } else {
          // Only a newly mounted ArrivalFade evaluates its lazy held slice.
          _ = slice.heldText(holding: true)
        }
      }
      prevKeys = nextKeys
      let elapsedUs = (CACurrentMediaTime() - t0) * 1_000_000
      flushMicros.append(elapsedUs)
    }

    let sorted = flushMicros.sorted()
    let medianUs = sorted[sorted.count / 2]
    let p95Us = sorted[Int(Double(sorted.count - 1) * 0.95)]
    // Compare early flushes (chunks 10..<30) vs late flushes (chunks 180..<200)
    // to verify splitChunks + key comparison does not degrade as O(n^2).
    let lateMedianUs = Array(flushMicros[180..<200]).sorted()[10]
    #expect(medianUs < 2_000, "Median per-flush work exceeded 2 ms: \(medianUs) us")
    #expect(p95Us < 5_000, "p95 per-flush work exceeded 5 ms: \(p95Us) us")
    #expect(lateMedianUs < 3_000, "Late-stream (20 kB) per-flush median exceeded 3 ms: \(lateMedianUs) us")
  }

  @Test func incrementalCodeMeasurementTracksASCIIUnicodeAndCRLFGrowth() {
    let reveal = TranscriptTextReveal()
    let b0 = blocks("```swift\nlet a = 1\n")
    #expect(reveal.arrivals(item: "code", blocks: b0, now: 0).isEmpty)
    #expect(reveal.length(item: "code", blockID: 0) == 9)

    let b1 = blocks("```swift\nlet a = 1\nlet b = \"café ☕️\"\n")
    let a1 = reveal.arrivals(item: "code", blocks: b1, now: 0.05)
    #expect(a1 == [0: [.init(offset: 9, time: 0.05)]])
    #expect(reveal.length(item: "code", blockID: 0) == 26)

    let b2 = [OpenCodeMarkdownBlock(id: 0, kind: .code(.init(source: "let a = 1\nlet b = \"café ☕️\"\r\nlet c = 3\r\n", language: "swift")))]
    _ = reveal.arrivals(item: "code", blocks: b2, now: 0.10)
    #expect(reveal.length(item: "code", blockID: 0) == "let a = 1\nlet b = \"café ☕️\"\r\nlet c = 3\r\n".count)
  }
}

struct TranscriptTextRevealWaitTests {
  /// Wall-clock time that advances only as far as each sleep reaches.
  private final class Clock: @unchecked Sendable {
    var now: TimeInterval = 0
    var sleeps = 0
  }

  @Test func anEarlyWakeKeepsWaitingUntilTheFadeEnds() async {
    let clock = Clock()
    let settled = await TranscriptTextReveal.wait(until: 0.2, now: { clock.now }) { duration in
      clock.sleeps += 1
      let asked = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
      // The first sleep wakes with half its time still to go.
      clock.now += clock.sleeps == 1 ? asked / 2 : asked
    }
    #expect(settled)
    #expect(clock.sleeps == 2)
    #expect(clock.now >= 0.2 - 1e-9)
  }

  @Test func cancellationDoesNotSettle() async {
    let settled = await TranscriptTextReveal.wait(until: 1, now: { 0 }) { _ in throw CancellationError() }
    #expect(!settled)
  }
}

/// D-53 / D-54 live tuning: presets and knobs that apply to the next chunk.
/// The line hold (`ArrivingText.lineHold`) keeps a streaming paragraph's
/// lines, but selection, Copy and VoiceOver read only the text, and a reply
/// that stops growing lets go of it and renders as settled text always has.
@MainActor
struct LineHoldTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }
  private static let hold: Set<Unicode.Scalar> = ["\u{200B}", "\u{2060}"]
  private func holds(_ text: AttributedString) -> Bool { String(text.characters).unicodeScalars.contains { Self.hold.contains($0) } }

  @Test func whatIsSelectedCopiedAndReadNeverHoldsTheRun() {
    let text = AttributedString("Both release checks passed, and the build is signed.")
    #expect(holds(text + ArrivingText<Text>.lineHold), "The drawn copy keeps its lines")
    for holding in [true, false] {
      let selectable = ArrivingText<Text>.selectableText(text, holding: holding)
      #expect(!holds(selectable))
      #expect(String(selectable.characters) == String(text.characters))
    }
    // Not holding, the selectable text is the text itself: main's plain path.
    #expect(ArrivingText<Text>.selectableText(text, holding: false) == text)
  }

  @Test func onlyTheGrowingTailHoldsAndSettlingLetsGo() {
    let reveal = TranscriptTextReveal()
    reveal.chunkDuration = { 0.2 }
    reveal.chunkStagger = { 0 }
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0)
    #expect(!reveal.streamed(item: "reply", blockID: 0), "History doesn't hold")
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
    #expect(reveal.streamed(item: "reply", blockID: 0))
    // A second paragraph starts: the first is no longer the tail.
    let two = blocks("Hello there\n\nA second")
    _ = reveal.arrivals(item: "reply", blocks: two, now: 0.1)
    #expect(!reveal.streamed(item: "reply", blockID: two[0].id))
    #expect(reveal.streamed(item: "reply", blockID: two[1].id))
    // Text streaming into another item leaves this one behind.
    _ = reveal.arrivals(item: "next", blocks: blocks("Then"), now: 0.2)
    _ = reveal.arrivals(item: "next", blocks: blocks("Then more"), now: 0.3)
    #expect(!reveal.streamed(item: "reply", blockID: two[1].id))
    #expect(reveal.streamed(item: "next", blockID: 0))
    // The run ends: settled, the block renders through the plain path
    // (`ArrivingText` without a hold draws `Text(text)` as main does).
    reveal.settle(item: "next")
    #expect(!reveal.streamed(item: "next", blockID: 0))
    _ = reveal.arrivals(item: "next", blocks: blocks("Then more"), now: 1)
    #expect(!reveal.streamed(item: "next", blockID: 0), "Rendering again doesn't hold again")
  }

  @Test @MainActor func streamedBlockCollapsesToPlainTextAfterFadesSettle() async throws {
    let reveal = TranscriptTextReveal()
    let start = AnimationTimeScale.shared.referenceNow()
    let sample = AttributedString("Streaming chunk that settles back to plain Text.")
    let arrival = TranscriptTextReveal.Arrival(offset: 10, time: start, duration: 0.04)
    let targetSize = CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)

    var styleCallCount = 0
    let makeView = { (holdsLines: Bool, holdsLinesWhileFading: Bool) in
      ArrivingText(
        text: sample,
        arrivals: [arrival],
        knownLength: sample.characters.count,
        holdsLines: holdsLines,
        holdsLinesWhileFading: holdsLinesWhileFading
      ) { text in
        let _ = { styleCallCount += 1 }()
        text
      }
      .environment(\.transcriptTextReveal, reveal)
    }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
    let host = UIHostingController(rootView: makeView(false, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    _ = host.sizeThatFits(in: targetSize)
    let activeProseCalls = styleCallCount
    // While the fade is active, `ArrivingText` renders the layered ZStack
    // (selectable + heldLayer + ArrivalFade + ReadsAs => multiple style calls).
    #expect(activeProseCalls >= 3, "Expected layered ZStack while fade is active, got \(activeProseCalls) style calls")

    // Let `.task(id: ends)` wait out the 40 ms fade and increment `settled`.
    try await Task.sleep(for: .milliseconds(120))
    reveal.settleAll()
    styleCallCount = 0
    host.rootView = makeView(false, false)
    _ = host.sizeThatFits(in: targetSize)
    // Once streaming ends and the fade settles (`settled >= 1`, `active.isEmpty`,
    // `!holding`), `ArrivingText` must collapse back to the plain single-Text path.
    #expect(styleCallCount == 1, "Expected plain single-Text path after fade settled, got \(styleCallCount) style calls")

    // Code blocks (`holdsLines == false`, `holdsLinesWhileFading == false`)
    // never add a second `heldLayer(chunks.base)` while streaming.
    let codeNow = AnimationTimeScale.shared.referenceNow()
    let codeArrival = TranscriptTextReveal.Arrival(offset: 10, time: codeNow, duration: 0.50)
    var codeStyleCalls = 0
    let codeHost = UIHostingController(
      rootView: ArrivingText(
        text: sample,
        arrivals: [codeArrival],
        knownLength: sample.characters.count,
        holdsLines: false,
        holdsLinesWhileFading: false
      ) { text in
        let _ = { codeStyleCalls += 1 }()
        text
      }
      .environment(\.transcriptTextReveal, reveal)
    )
    _ = codeHost.sizeThatFits(in: targetSize)
    #expect(codeStyleCalls == activeProseCalls - 1, "Code block should omit heldLayer(chunks.base): got \(codeStyleCalls) vs \(activeProseCalls)")
  }
}

@MainActor
struct TextRevealTuningTests {
  private func blocks(_ text: String) -> [OpenCodeMarkdownBlock] { OpenCodeMarkdownBlock.blocks(from: text) }

  @Test func aNewDurationAppliesToTheNextChunkOnly() {
    let reveal = TranscriptTextReveal()
    var duration = 0.2
    reveal.chunkDuration = { duration }
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("Hello there"), now: 0.05)
    duration = 0.5
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.1)
      == [0: [.init(offset: 5, time: 0.05, duration: 0.2), .init(offset: 11, time: 0.1, duration: 0.5)]])
    // The first chunk ends on its own clock; the second runs on.
    #expect(reveal.arrivals(item: "reply", blocks: blocks("Hello there, friend"), now: 0.4)
      == [0: [.init(offset: 11, time: 0.1, duration: 0.5)]])
  }

  @Test func staggerSpacesChunkStartsAndZeroLeavesThemAlone() {
    let reveal = TranscriptTextReveal()
    var stagger = 0.0
    reveal.chunkStagger = { stagger }
    _ = reveal.arrivals(item: "reply", blocks: blocks("A"), now: 0)
    _ = reveal.arrivals(item: "reply", blocks: blocks("A b"), now: 0.01)
    stagger = 0.08
    let arrivals = reveal.arrivals(item: "reply", blocks: blocks("A b c"), now: 0.02)
    #expect(arrivals[0]?.map(\.time) == [0.01, 0.09])
  }

  @Test func revealPresetsSetStyleAndDurationAndTodayIsTheDefault() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TextRevealTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    for key in [
      "transcript.textReveal.style", "transcript.textReveal.duration", "transcript.textReveal.feather",
      "transcript.textReveal.blurRadius", "transcript.textReveal.phosphorLift", "transcript.textReveal.stagger",
    ] {
      #expect(keys.contains(key))
    }
    #expect(store.value(of: TextRevealTunables.style) == .chunk)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.2)
    store.applyPreset("transcript.textReveal", at: 2)
    #expect(store.value(of: TextRevealTunables.style) == .focus)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.24)
    store.applyPreset("transcript.textReveal", at: 1)
    #expect(store.value(of: TextRevealTunables.style) == .frontier)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.22)
    store.applyPreset("transcript.textReveal", at: 0)
    #expect(store.value(of: TextRevealTunables.style) == .chunk)
    #expect(store.value(of: TranscriptTunables.textFadeDuration) == 0.2)
  }

  @Test func titleLoadingPresetsPickEachVariantAndDefaultsMatchToday() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TitleLoadingTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    for key in ["session.title.loadingStyle", "session.titleLoading.minOpacity", "session.titleLoading.sweepPeriod"] {
      #expect(keys.contains(key))
    }
    #expect(store.value(of: TitleLoadingTunables.style) == .breathing)
    for (index, style) in [TitleLoadingStyle.breathing, .shimmer, .phosphor, .wave].enumerated() {
      store.applyPreset("session.titleLoading", at: index)
      #expect(store.value(of: TitleLoadingTunables.style) == style)
    }
    // With tuning off (as in tests) the breath is today's: the ambient clock's 1.7 s, down to 45%.
    #expect(abs(TitleBreath.period - 1.7) < 1e-9)
    #expect(abs(TitleBreath.depth - 0.55) < 1e-9)
  }
}

/// D-53 flashing: every glyph belongs to exactly one chunk, and a sweep only ever brightens it.
struct StreamRevealNoFlashTests {
  @Test func chunksPartitionTheArrivingTextExactly() {
    let sample = AttributedString("Streaming token deltas through EventBatcher into SessionFeature, then more.")
    let count = sample.characters.count
    let active = [
      TranscriptTextReveal.Arrival(offset: 10, time: 0.0),
      TranscriptTextReveal.Arrival(offset: 23, time: 0.05),
      TranscriptTextReveal.Arrival(offset: 40, time: 0.1),
    ]
    let chunks = ArrivingText<Text>.splitChunks(sample, active: active, knownLength: count)
    #expect(chunks.overlays.map(\.offset) == [10, 23, 40])
    #expect(String(chunks.overlays[0].prefix.characters) == String(sample.characters.prefix(10)))
    let joined = chunks.overlays.map { String($0.characters.characters) }.joined()
    #expect(String(chunks.overlays[0].prefix.characters) + joined == String(sample.characters))
    #expect(String(chunks.overlays[1].characters.characters) == "through EventBatc")
    // One chunk takes the same path, with the same boundaries.
    let one = ArrivingText<Text>.splitChunks(sample, active: [active[0]], knownLength: count)
    #expect(one.overlays.count == 1)
    #expect(one.overlays[0].text == ArrivingText<Text>.legacyShowing(sample, arrival: active[0], of: [active[0]]))
  }

  @Test func aSweepNeverDimsAGlyphItAlreadyShowed() {
    for feather in [0.25, 1.0, 3.0] {
      for position in stride(from: 0.0, through: 1.0, by: 0.05) {
        var last = 0.0
        for step in 0...200 {
          let alpha = StreamSweepRenderer.alpha(progress: Double(step) / 200, position: position, feather: feather)
          #expect(alpha >= last - 1e-9)
          last = alpha
        }
        #expect(abs(last - 1) < 1e-9)
        #expect(StreamSweepRenderer.alpha(progress: 0, position: position, feather: feather) < 0.12)
      }
    }
  }

  @Test func aSweepRunsInReadingOrder() {
    for u in stride(from: 0.0, through: 1.0, by: 0.1) {
      var last = 1.0
      for position in stride(from: 0.0, through: 1.0, by: 0.05) {
        let alpha = StreamSweepRenderer.alpha(progress: u, position: position, feather: 1)
        #expect(alpha <= last + 1e-9)
        last = alpha
      }
    }
  }
}
/// Streaming text keeps its lines: with `ArrivingText.lineHold` after it, no
/// word ever moves to another line as more words arrive, and a settled
/// paragraph wraps exactly as it does without it.
@MainActor
struct StreamLineHoldTests {
  final class Box { var lines: [Int] = [] }
  struct Recorder: TextRenderer {
    let box: Box
    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
      box.lines = layout.map { line in line.reduce(0) { $0 + $1.count } }
    }
  }

  func lineLengths(_ text: AttributedString, width: CGFloat) -> [Int] {
    let box = Box()
    let view = Text(text).font(.body).lineSpacing(4).textRenderer(Recorder(box: box)).frame(width: width, alignment: .leading)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 3
    _ = renderer.uiImage
    return box.lines
  }

  static let paragraphs = [
    "The transcript and the composer used to measure the keyboard separately, so for one frame after the keyboard opened the last row sat behind the composer. Now both read the same safe-area inset, and the transcript only follows new content when the reader is already at the bottom of the list.",
    "I found the layout issue in the session view. The transcript and composer share the available height, so the keyboard is a useful stress test for every row we draw on a small phone or a large one.",
    "Streaming token deltas through the event batcher into the session feature keeps each frame cheap, and the reveal fades every arriving chunk over a fifth of a second without moving any glyph that is already on screen.",
  ]

  /// How many prefixes break a line somewhere the finished text doesn't.
  func movedLines(hold: Bool) -> (moved: Int, extraLines: Int) {
    var moved = 0, extra = 0
    let held: (AttributedString) -> AttributedString = { hold ? $0 + ArrivingText<Text>.lineHold : $0 }
    for paragraph in Self.paragraphs {
      let words = paragraph.split(separator: " ").map(String.init)
      for width: CGFloat in [300, 358, 398] {
        var ends: [Int] = []
        for l in lineLengths(held(AttributedString(paragraph)), width: width) { ends.append((ends.last ?? 0) + l) }
        for n in 1...words.count {
          let shown = AttributedString(words.prefix(n).joined(separator: " "))
          let lines = lineLengths(held(shown), width: width)
          if lines.count > lineLengths(shown, width: width).count { extra += 1 }
          var end = 0
          for i in 0..<max(0, lines.count - 1) {
            end += lines[i]
            if i < ends.count, end != ends[i] { moved += 1; break }
          }
        }
      }
    }
    return (moved, extra)
  }

  @Test func heldTextNeverMovesAWordToAnotherLine() {
    #expect(movedLines(hold: false).moved > 0, "SwiftUI pulls words down without the hold; if not, the hold may be unnecessary")
    let held = movedLines(hold: true)
    #expect(held.moved == 0)
    #expect(held.extraLines == 0)
  }

  @Test func theHoldLeavesSettledParagraphsAsTheyWere() {
    for paragraph in Self.paragraphs {
      for width: CGFloat in [300, 358, 398] {
        let plain = lineLengths(AttributedString(paragraph), width: width)
        let held = lineLengths(AttributedString(paragraph) + ArrivingText<Text>.lineHold, width: width)
        #expect(held.dropLast() == plain.dropLast())
        #expect(held.count == plain.count)
      }
    }
  }
}
