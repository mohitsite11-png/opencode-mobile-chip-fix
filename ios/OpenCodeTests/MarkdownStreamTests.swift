import Foundation
import Synchronization
import Testing
import XCTest
@testable import OpenCode

/// The streaming Markdown guards (docs/transcript.md, "Streaming Markdown"):
/// completed blocks parse once, per-delta work is bounded by the live tail,
/// and the result always equals a full parse of the same text.
struct MarkdownStreamTests {
  // MARK: Equivalence with a full parse

  /// Tricky Markdown whose block boundaries can move as text arrives.
  static let corpus: [String] = [
    "## Plan\n\nKeep **stable identities** while the reply grows. Read `Sources/Session.swift` and [the spec](docs/spec.pdf).\nA second line of the *same* paragraph.\n\nThird paragraph with [a link that is long](https://example.com/a/long/path?query=1) inside.",
    "1. **First**\n   - `Sources/One.swift`\n   - nested two\n     - deeper\n2. Second\n\n- [ ] Open **task**\n- [~] Active *task*\n  - [~] Nested active\n  - [x] Done `Sources/One.swift`\n- [X] Uppercase\n\nAfter list\n  - indented after a paragraph\n",
    "- a\n\n  - b after a blank\n\n> quote between\n\n  - c keeps the nesting\n\nPara resets\n\n  - d starts fresh\n\n12. twelve\n13. thirteen\n\n    deep continuation\n",
    "| File | State |\n|---|---|\n| [report](reports/one.pdf) | **Ready** |\n| `a.swift` | done |\nAfter table\n\n| x |\n|--|\n| y |\n\n| not | a table\nbecause no separator",
    "Before\n\n```swift\nlet value = \"hello\"\n```\n\n```mermaid\ngraph TD; A-->B\n```\n\nText ```inline``` mid\n\n````\nfour\n````\n\n```\n```\n\n``````\n\nAfter\n\n```python\nprint('unclosed')\n",
    "Inline $x^2$ and \\(y\\), costs $5 and $6.\n\n$$\n\\sum_{i=1}^n i\n$$\n\n\\[\na = b\n\\]\n\n$$\na\n- b inside math\n## not a heading\n$$\n\n$$\nnot closed\n\nAfter math\n$$x$$\n- item after math\n## heading after\n",
    "> A **quoted** line\n> continuation\n>\n> Second\nAfter\n\n---\n\n***\n\n- - -\n\nEnd\n___\n",
    "[one](reports/one.pdf)\n\n[again](reports/one.pdf)\n\n![clip](clips/one.mp4)\n\nhttps://github.com/example/project/pull/42\n\n- see `Sources/Feature.swift`\n- and `Sources/Feature.swift` again\n\n[scheme](opencode-file://open?path=reports/two.pdf)",
    "Café 🧑🏽‍💻 e\u{301}\n\n`日本`語 and `é` and ``a``\u{301}\n\n``\u{301}`x\n\nCRLF line\r\nnext\r\n\r\n- item\r\n\nGreek \u{1FEF}``fence?\n\nend\n\n```\u{301}\ncode\n```\n\nlast",
    "# One\nPara under\n## Two\n- item\n- item two\ncontinuation lazy\n3. three\n#hashtag not heading\n#### Four\n####### seven\n# \nTail",
    "Escaped \\*text\\*, &amp; entities, <https://example.com>, ~~removed~~ and `a\\b`.\n\n- _Unfinished\n\n<div>\n\nhtml\n\n</div>\n\n**bold *nested italic* still bold** and __under__ and *a*b",
    "![alt](https://x.com/a.png)\n![two](b.png \"title\")\n\nText\n\nPara\n    indented continuation\n\n    indented para start\n\nNext\n\n\u{00A0}\n\nAfter a non-breaking space line",
    "Steps:\n\n1. Run `bun test`\n\n   ```sh\n   bun test\n   ```\n\n2. Then **check** [the log](logs/run.txt)\n\n| A | B |\n|---|---|\n| `x` | [y](https://y.com) |\n\nDone.",
  ]

  @Test func streamingEqualsAFullParseAtEveryBoundary() {
    for document in Self.corpus {
      let scalars = Array(document.unicodeScalars)
      var live = MarkdownStream(inlineCache: nil)
      var settled = MarkdownStream(inlineCache: nil)
      // Rewind too: a refresh may replace the whole text, not just append.
      let lengths = Array(0...scalars.count) + Array((0...scalars.count).reversed())
      for length in lengths {
        var prefix = ""
        prefix.unicodeScalars.append(contentsOf: scalars[..<length])
        let visible = OpenCodeMarkdownBlock.holdingPendingMarker(prefix)
        let streamed = live.update(visible, streaming: true)
        let full = OpenCodeMarkdownBlock.blocks(from: visible, inlineCache: nil)
        let committed = live.committedBlockCount
        #expect(committed <= streamed.count)
        #expect(Array(streamed.prefix(committed)) == Array(full.prefix(committed)),
                "committed blocks differ at \(visible.debugDescription)")

        let whole = settled.update(prefix, streaming: false)
        let expected = OpenCodeMarkdownBlock.blocks(from: prefix, inlineCache: nil)
        #expect(whole == expected, "settled blocks differ at \(prefix.debugDescription)")
        #expect(highlightedCode(in: whole) == highlightedCode(in: expected))
      }
      #expect(live.update(document, streaming: false) == OpenCodeMarkdownBlock.blocks(from: document, inlineCache: nil))
    }
  }

  @Test func chunkedDeltasEndInAFullParse() {
    var random = SplitMix(seed: 7)
    for document in Self.corpus + [Self.reply(words: 1_500)] {
      let scalars = Array(document.unicodeScalars)
      for _ in 0..<4 {
        var stream = MarkdownStream()
        var text = ""
        var index = 0
        while index < scalars.count {
          let end = min(scalars.count, index + 1 + Int(random.next() % 40))
          text.unicodeScalars.append(contentsOf: scalars[index..<end])
          index = end
          let streamed = stream.update(OpenCodeMarkdownBlock.holdingPendingMarker(text), streaming: true)
          let full = OpenCodeMarkdownBlock.blocks(from: OpenCodeMarkdownBlock.holdingPendingMarker(text), inlineCache: nil)
          #expect(Array(streamed.prefix(stream.committedBlockCount)) == Array(full.prefix(stream.committedBlockCount)))
        }
        let final = stream.update(document, streaming: false)
        let expected = OpenCodeMarkdownBlock.blocks(from: document, inlineCache: nil)
        #expect(final == expected)
        #expect(highlightedCode(in: final) == highlightedCode(in: expected))
        #expect(Array(OpenCodeMarkdownBlock.markdown(from: final).utf8) == Array(OpenCodeMarkdownBlock.markdown(from: expected).utf8))
      }
    }
  }

  // MARK: Parse once, bounded by the tail

  /// A 4,000-word reply streamed in small deltas: every completed unit is
  /// parsed exactly once, and no update parses more than what followed the
  /// previous committed prefix (plus a few healing bytes).
  @Test func completedBlocksParseOnceAndDeltasParseOnlyTheTail() {
    let reply = Self.reply(words: 4_000)
    let parsed = StreamLocked<[String]>([])
    var stream = MarkdownStream(inlineCache: nil) { unit in
      parsed.mutex.withLock { $0.append(unit) }
      return OpenCodeMarkdownBlock.parseTextSegment(from: unit, cache: nil)
    }
    var committed: [Range<Int>] = []
    var maxTail = 0
    var totalParsed = 0
    var wholeTextBytes = 0
    var text = ""
    var random = SplitMix(seed: 42)
    let scalars = Array(reply.unicodeScalars)
    var index = 0
    var deltas = 0
    while index < scalars.count {
      let end = min(scalars.count, index + 4 + Int(random.next() % 28))
      text.unicodeScalars.append(contentsOf: scalars[index..<end])
      index = end
      deltas += 1
      let before = stream.committedUTF8
      _ = stream.update(OpenCodeMarkdownBlock.holdingPendingMarker(text), streaming: true)
      let cost = stream.cost
      #expect(cost.reusedUTF8 == before, "a forward stream never re-parses a committed unit")
      #expect(cost.parsedUTF8 <= text.utf8.count - before + 16, "parse work beyond the tail at delta \(deltas)")
      if let first = cost.committed.first { #expect(first.lowerBound == before) }
      committed += cost.committed
      maxTail = max(maxTail, cost.tail.count)
      totalParsed += cost.parsedUTF8
      wholeTextBytes += text.utf8.count
    }
    // Each completed unit was parsed once, in order, without overlap. Closed
    // code fences are units too; they highlight rather than parse.
    for (range, next) in zip(committed, committed.dropFirst()) { #expect(range.upperBound == next.lowerBound) }
    #expect(committed.last?.upperBound ?? 0 > reply.utf8.count - 200)
    let bytes = Array(reply.utf8)
    let prose = committed.filter { !bytes[$0].starts(with: Array("```".utf8)) }
    let units = parsed.mutex.withLock { $0 }
    #expect(units.count == prose.count)
    #expect(committed.count - prose.count >= 5, "the reply has closed code fences")
    for (range, unit) in zip(prose, units) {
      #expect(Array(unit.utf8) == Array(bytes[range]))
    }
    // The tail stays local: a block or two, never the reply.
    #expect(reply.utf8.count > 20_000)
    #expect(maxTail < 2_500, "largest live tail \(maxTail) bytes")
    // Linear in the reply, not quadratic like re-parsing the whole text.
    #expect(totalParsed * 20 < wholeTextBytes, "parsed \(totalParsed) of \(wholeTextBytes) whole-text bytes")
    #expect(stream.update(reply, streaming: false) == OpenCodeMarkdownBlock.blocks(from: reply, inlineCache: nil))
  }

  @Test func storeAnswersPreparedTextsWithoutParsing() {
    let calls = StreamLocked(0)
    let store = MarkdownStreamStore {
      MarkdownStream(inlineCache: nil) { unit in
        calls.mutex.withLock { $0 += 1 }
        return OpenCodeMarkdownBlock.parseTextSegment(from: unit, cache: nil)
      }
    }
    let client = MarkdownStreamClient(store: store)
    let first = "Intro paragraph.\n\nSecond paragraph.\n\n- item"
    let next = first + " one\n- item two\n\nTail **bold"
    client.prepare("part", first, true)
    let parsedAfterPrepare = calls.mutex.withLock { $0 }
    #expect(client.blocks("part", first, true) == store.blocks(partID: "part", text: first, streaming: true))
    #expect(calls.mutex.withLock { $0 } == parsedAfterPrepare, "a prepared text is a lookup")

    // The batcher ran ahead: an older text still reuses committed units and
    // leaves the newer stream in place.
    client.prepare("part", next, true)
    let older = client.blocks("part", first + " one", true)
    let expected = OpenCodeMarkdownBlock.blocks(from: first + " one", inlineCache: nil)
    #expect(Array(older.prefix(2)) == Array(expected.prefix(2)))
    #expect(store.cost(partID: "part")?.reusedUTF8 ?? 0 > 0)
    #expect(client.blocks("part", next, false) == OpenCodeMarkdownBlock.blocks(from: next, inlineCache: nil))
  }

  /// A session opened mid-reply accumulates only what arrives after it
  /// opened, while the batcher holds the whole reply: each keeps its own
  /// stream instead of re-parsing everything for the other on every delta.
  @Test func aSessionOpenedMidReplyKeepsItsOwnStream() {
    let store = MarkdownStreamStore()
    let reply = Self.reply(words: 800)
    let characters = Array(reply)
    var whole = String(characters[..<(characters.count / 2)])
    var opened = ""
    var index = characters.count / 2
    var reused = 0
    _ = store.blocks(partID: "part", text: whole, streaming: true)
    while index < characters.count {
      let end = min(characters.count, index + 24)
      let delta = String(characters[index..<end])
      index = end
      whole += delta
      opened += delta
      _ = store.blocks(partID: "part", text: whole, streaming: true)
      #expect(store.cost(partID: "part").map { $0.reusedUTF8 > 0 } == true, "the batcher's stream continues")
      let blocks = store.blocks(partID: "part", text: opened, streaming: true)
      let cost = store.cost(partID: "part")!
      #expect(cost.parsedUTF8 <= opened.utf8.count - cost.reusedUTF8 + 16)
      reused = cost.reusedUTF8
      // Only the last block is healed.
      let full = OpenCodeMarkdownBlock.blocks(from: opened, inlineCache: nil)
      #expect(Array(blocks.dropLast()) == Array(full.prefix(max(0, blocks.count - 1))))
    }
    #expect(reused > opened.utf8.count / 2)
  }

  @Test func storeKeepsABoundedNumberOfParts() {
    let store = MarkdownStreamStore(maximumParts: 4)
    for index in 0..<20 { _ = store.blocks(partID: "part-\(index)", text: "Text \(index)", streaming: true) }
    #expect(store.partCount <= 4)
  }

  // MARK: Healing the live tail

  @Test(arguments: [
    ("hello **world", "hello **world**"),
    ("say `code", "say `code`"),
    ("*foo*bar", "*foo*bar"),
    ("foo*bar", "foo*bar"),
    ("*foo*bar*baz", "*foo*bar*baz*"),
    ("\\(P(x_{t+1})\\)", "\\(P(x_{t+1})\\)"),
    ("\\(w^{*}\\) and *next", "\\(w^{*}\\) and *next*"),
    ("see [docs](https://example.com/gu", "see docs"),
    ("see ![chart](https://example.com/c", "see "),
    ("Paragraph **", "Paragraph"),
    ("**Bold heading:** details", "**Bold heading:** details"),
    ("***both", "***both***"),
    ("~~gone", "~~gone~~"),
    ("snake_case_name", "snake_case_name"),
    ("costs $5 and **x", "costs $5 and **x**"),
    ("`a` and `b", "`a` and `b`"),
    ("5 * 3 = 15", "5 * 3 = 15"),
    ("math $x*y$ and _it", "math $x*y$ and _it_"),
    ("Café **naïve", "Café **naïve**"),
  ])
  func healsTheTailLikeRemend(raw: String, healed: String) {
    #expect(MarkdownTailHeal.heal(raw) == healed)
  }

  @Test func healsOnlyTheLastBlock() {
    #expect(MarkdownTailHeal.healLastBlock("- a **b\n- c *d") == "- a **b\n- c *d*")
    #expect(MarkdownTailHeal.healLastBlock("Para **open\n\n") == "Para **open\n\n")
    #expect(MarkdownTailHeal.healLastBlock("Line one **bold\ncontinues") == "Line one **bold\ncontinues**")
    #expect(MarkdownTailHeal.healLastBlock("# Title\nBody *it") == "# Title\nBody *it*")
    #expect(MarkdownTailHeal.healLastBlock("| a | b |\n|---|---|\n| **x | `y") == "| a | b |\n|---|---|\n| **x | `y`")
    #expect(MarkdownTailHeal.healLastBlock("> q **a\n> b") == "> q **a\n> b**")
    #expect(MarkdownTailHeal.healLastBlock("$$\n\\sum_{i}^{*}") == "$$\n\\sum_{i}^{*}")
  }

  @Test func healedTailDrawsFormattingNotMarkers() {
    var stream = MarkdownStream(inlineCache: nil)
    let blocks = stream.update("Done.\n\nHello **world", streaming: true)
    guard case let .paragraph(text)? = blocks.last?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(String(text.characters) == "Hello world")
    #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
  }

  /// A half-written `**` never shows as `****`, literal stars, or a divider.
  @Test func partialMarkersNeverFlashWhileStreaming() {
    let markdown = "Paragraph one.\n\n**Bold heading:** details here.\n\n- **Item** with `code` and [link](https://example.com/x)\n"
    var stream = MarkdownStream(inlineCache: nil)
    let characters = Array(markdown)
    for length in 1...characters.count {
      let blocks = stream.update(OpenCodeMarkdownBlock.holdingPendingMarker(String(characters.prefix(length))), streaming: true)
      for block in blocks {
        if case .divider = block.kind { Issue.record("divider at \(length)") }
        let plain = Self.plainText(block)
        #expect(!plain.contains("**"), "literal markers at \(length): \(plain)")
        #expect(!plain.contains("]("), "raw link syntax at \(length): \(plain)")
      }
    }
  }

  // MARK: Fixtures

  private func highlightedCode(in blocks: [OpenCodeMarkdownBlock]) -> [AttributedString] {
    blocks.compactMap { if case let .code(code) = $0.kind { code.text } else { nil } }
  }

  private static func plainText(_ block: OpenCodeMarkdownBlock) -> String {
    switch block.kind {
    case let .paragraph(text), let .blockquote(text), let .heading(_, text), let .numberedItem(_, text), let .listItem(_, _, text):
      String(text.characters)
    default: ""
    }
  }

  /// A deterministic reply of about `words` words: headings, prose with
  /// inline formatting and links, lists, code fences and tables.
  nonisolated static func reply(words target: Int, seed: UInt64 = 1) -> String {
    var random = SplitMix(seed: seed)
    let vocabulary = ["stream", "block", "parse", "reducer", "tail", "cache", "layout", "render", "commit", "boundary",
                      "fence", "paragraph", "delta", "batch", "session", "transcript", "identity", "settle", "proof", "heal"]
    func word() -> String { vocabulary[Int(random.next() % UInt64(vocabulary.count))] }
    func sentence() -> String {
      var parts: [String] = []
      for index in 0..<(8 + Int(random.next() % 10)) {
        var piece = word()
        switch random.next() % 23 {
        case 0: piece = "**\(piece) \(word())**"
        case 1: piece = "`Sources/\(piece.capitalized).swift`"
        case 2: piece = "[\(piece)](https://example.com/\(piece)/\(index))"
        case 3: piece = "*\(piece)*"
        default: break
        }
        parts.append(piece)
      }
      return parts.joined(separator: " ").prefix(1).uppercased() + parts.joined(separator: " ").dropFirst() + "."
    }
    var sections: [String] = []
    var count = 0
    var section = 0
    while count < target {
      section += 1
      var lines = ["## Section \(section): \(word()) \(word())", ""]
      for _ in 0..<(2 + Int(random.next() % 2)) {
        let paragraph = (0..<(3 + Int(random.next() % 3))).map { _ in sentence() }.joined(separator: " ")
        lines += [paragraph, ""]
      }
      switch random.next() % 4 {
      case 0:
        lines += (1...4).map { _ in "- \(sentence())" } + [""]
      case 1:
        lines += ["```swift"] + (0..<8).map { "let \(word())\($0) = \(word())(index: \($0)) // \(word())" } + ["```", ""]
      case 2:
        lines += ["| Stage | State |", "|---|---|"] + (0..<4).map { _ in "| \(word()) | **\(word())** |" } + [""]
      default:
        lines += (1...3).map { "\($0). \(sentence())" } + [""]
      }
      let text = lines.joined(separator: "\n")
      count += text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
      sections.append(text)
    }
    return sections.joined(separator: "\n") + "\nThat's the whole reply."
  }
}

nonisolated private final class StreamLocked<Value: Sendable>: Sendable {
  let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
}

nonisolated struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

/// The nightly streaming parse-cost metric (`scripts/perf-run.sh --parse`):
/// a 4,000-word reply streamed in small deltas through `MarkdownStream`,
/// with the bytes each delta parses, beside the whole-text re-parse it
/// replaced. Bytes are deterministic, so they regress exactly.
nonisolated final class MarkdownStreamCostTests: XCTestCase {
  func testStreamingParseCost() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["MARKDOWN_STREAM_COST"] == "1")
    let reply = MarkdownStreamTests.reply(words: 4_000)
    var random = SplitMix(seed: 9)
    let scalars = Array(reply.unicodeScalars)
    var deltas: [String] = []
    var index = 0
    while index < scalars.count {
      let end = min(scalars.count, index + 8 + Int(random.next() % 32))
      var chunk = ""
      chunk.unicodeScalars.append(contentsOf: scalars[index..<end])
      deltas.append(chunk)
      index = end
    }
    var stream = MarkdownStream(inlineCache: .init())
    var bytes: [Int] = []
    var wholeText = 0
    var text = ""
    for delta in deltas {
      text += delta
      let visible = OpenCodeMarkdownBlock.holdingPendingMarker(text)
      _ = stream.update(visible, streaming: true)
      bytes.append(stream.cost.parsedUTF8)
      wholeText += visible.utf8.count
    }
    XCTAssertEqual(stream.update(reply, streaming: false), OpenCodeMarkdownBlock.blocks(from: reply, inlineCache: nil))
    let sorted = bytes.sorted()
    print("METRIC stream_parse_bytes_p50=\(sorted[sorted.count / 2]) p95=\(sorted[sorted.count * 95 / 100]) max=\(sorted.last!) n=\(sorted.count)")
    print("METRIC stream_parse_total_kb=\(bytes.reduce(0, +) / 1024) n=1")
    print("METRIC stream_parse_permille_of_whole_text=\(bytes.reduce(0, +) * 1000 / max(wholeText, 1)) n=1")
  }
}
