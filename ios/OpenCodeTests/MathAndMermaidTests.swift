import Foundation
import Testing
@testable import OpenCode

struct MathAndMermaidTests {
  private struct Span: Equatable {
    var source: String
    var delimiter: MathSyntax.Delimiter
  }

  private func paragraph(_ markdown: String) -> AttributedString? {
    guard case let .paragraph(text)? = OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil).first?.kind else { return nil }
    return text
  }

  private func math(in text: AttributedString?) -> [Span] {
    guard let text else { return [] }
    return text.runs.compactMap { run in
      MathSyntax.Delimiter(languageIdentifier: run.languageIdentifier).map {
        Span(source: String(text[run.range].characters), delimiter: $0)
      }
    }
  }

  private func kinds(_ markdown: String) -> [String] {
    OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil).map { block in
      switch block.kind {
      case .paragraph: "paragraph"
      case .math: "math"
      case .mermaid: "mermaid"
      case .code: "code"
      default: "other"
      }
    }
  }

  // MARK: Inline math

  @Test func inlineMathInEachDelimiter() {
    let text = paragraph(#"Area $A = \pi r^2$, \(e^{i\pi} + 1 = 0\) and $$\sum_i x_i$$ here."#)
    #expect(math(in: text) == [
      Span(source: #"A = \pi r^2"#, delimiter: .dollar),
      Span(source: #"e^{i\pi} + 1 = 0"#, delimiter: .parenthesis),
      Span(source: #"\sum_i x_i"#, delimiter: .doubleDollar),
    ])
    #expect(text.map { String($0.characters) } == #"Area A = \pi r^2, e^{i\pi} + 1 = 0 and \sum_i x_i here."#)
  }

  @Test func currencyIsNotMath() {
    for markdown in [
      "Lunch was $5 and coffee $10.",
      "It costs $5, $10, or $20.",
      "Between $5 and $ 10$ is a gap.",
      "Prices: $3.50 and $4.",
      "A lone $ sign.",
      "Pay $5 now",
    ] {
      let text = paragraph(markdown)
      #expect(math(in: text).isEmpty, "\(markdown)")
    }
    #expect(String(paragraph("Lunch was $5 and coffee $10.")!.characters) == "Lunch was $5 and coffee $10.")
    // The closing rules still let math follow currency.
    #expect(math(in: paragraph("$5 and $10 or $x$")) == [Span(source: "x", delimiter: .dollar)])
  }

  @Test func escapedDollarsAreText() {
    let text = paragraph(#"It costs \$5 and \$x\$ stays."#)
    #expect(math(in: text).isEmpty)
    #expect(text.map { String($0.characters) } == "It costs $5 and $x$ stays.")
    // An escaped dollar inside math is part of its source.
    #expect(math(in: paragraph(#"$a \$ b$"#)) == [Span(source: #"a \$ b"#, delimiter: .dollar)])
  }

  @Test func codeSpansAndBlocksAreNeverMath() {
    let text = paragraph("Run `echo $x$` or ``a $y$ b`` then $z$.")
    #expect(math(in: text) == [Span(source: "z", delimiter: .dollar)])
    #expect(text.map { String($0.characters) } == "Run echo $x$ or a $y$ b then z.")
    let blocks = OpenCodeMarkdownBlock.blocks(from: "```sh\necho $HOME and $$\n$x$\n```", inlineCache: nil)
    guard case let .code(code)? = blocks.first?.kind else {
      Issue.record("Expected a code block")
      return
    }
    #expect(code.source == "echo $HOME and $$\n$x$")
  }

  @Test func markdownNeverReadsInsideMath() {
    #expect(math(in: paragraph("$a*b*c$ and $x_1 + y_2$")) == [
      Span(source: "a*b*c", delimiter: .dollar),
      Span(source: "x_1 + y_2", delimiter: .dollar),
    ])
    // Formatting around math still applies.
    let text = paragraph("**bold $x$** and *$y$*")
    #expect(math(in: text).map(\.source) == ["x", "y"])
    #expect(text.map { String($0.characters) } == "bold x and y")
  }

  @Test func inlineMathInHeadingsListsAndTables() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "## Solving $x^2 = 4$\n\n- root $x = 2$\n\n| a | b |\n|---|---|\n| $\\alpha$ | 1 |", inlineCache: nil)
    guard blocks.count == 3,
          case let .heading(_, heading) = blocks[0].kind,
          case let .listItem(_, _, item) = blocks[1].kind,
          case let .table(_, rows) = blocks[2].kind
    else {
      Issue.record("Expected a heading, a list item and a table")
      return
    }
    #expect(math(in: heading).map(\.source) == ["x^2 = 4"])
    #expect(math(in: item).map(\.source) == ["x = 2"])
    #expect(math(in: rows[0][0]).map(\.source) == [#"\alpha"#])
  }

  @Test func copyingKeepsTheOriginalDelimiters() {
    let markdown = #"Area $A = \pi r^2$, then \(e^{i\pi}\) and $$\sum x$$, plus $5 and $10 and **$y$**."#
    let blocks = OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil)
    #expect(OpenCodeMarkdownBlock.markdown(from: blocks) == #"Area $A = \pi r^2$, then \(e^{i\pi}\) and $$\sum x$$, plus $5 and $10 and **$y$**."#)
  }

  @Test func mathSurvivesTheTranscriptCache() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: #"Area $A = \pi r^2$"#, inlineCache: nil)
    let decoded = try JSONDecoder().decode([OpenCodeMarkdownBlock].self, from: JSONEncoder().encode(blocks))
    guard case let .paragraph(text)? = decoded.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(math(in: text) == [Span(source: #"A = \pi r^2"#, delimiter: .dollar)])
    #expect(OpenCodeMarkdownBlock.markdown(from: decoded) == #"Area $A = \pi r^2$"#)
  }

  // MARK: Display math

  @Test func displayMathBlocks() {
    let markdown = "Before\n\n$$\n\\int_0^1 x^2\\,dx = \\frac{1}{3}\n$$\n\nAfter\n\n\\[ e = mc^2 \\]\n\n$$x + y$$"
    let blocks = OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil)
    #expect(kinds(markdown) == ["paragraph", "math", "paragraph", "math", "math"])
    guard case let .math(first) = blocks[1].kind, case let .math(second) = blocks[3].kind, case let .math(third) = blocks[4].kind else { return }
    #expect(first.source == "\\int_0^1 x^2\\,dx = \\frac{1}{3}")
    #expect(second.source == "e = mc^2")
    #expect(third.source == "x + y")
    #expect(OpenCodeMarkdownBlock.markdown(from: blocks) == markdown)
  }

  @Test func displayMathWithTextAfterItIsInline() {
    #expect(kinds("$$x$$, where x is big") == ["paragraph"])
    #expect(math(in: paragraph("$$x$$, where x is big")).map(\.source) == ["x"])
    // A stray `$$` never swallows the paragraphs after it.
    #expect(kinds("$$ is how it starts\n\nSome text\n\nmore $$") == ["paragraph", "paragraph", "paragraph"])
  }

  /// Until `$$` closes, the equation streams as text; once it closes it
  /// stays an equation, and nothing in between flips back and forth.
  @Test func streamingDisplayMathShowsTextUntilItCloses() {
    let markdown = "Text\n\n$$\n\\frac{a}{b}\n$$\n\nAfter"
    let characters = Array(markdown)
    let closing = markdown.range(of: "}\n$$")!.upperBound
    let closedAt = markdown.distance(from: markdown.startIndex, to: closing)
    var wasMath = false
    for length in 0...characters.count {
      let isMath = kinds(String(characters.prefix(length))).contains("math")
      #expect(isMath == (length >= closedAt), "length \(length)")
      if wasMath { #expect(isMath, "An equation never turns back into text, length \(length)") }
      wasMath = isMath
    }
    // An unclosed equation reads as its source.
    #expect(String(paragraph("$$\n\\frac{a}{b}")!.characters) == "$$\n\\frac{a}{b}")
  }

  @Test func streamingInlineMathIsTextUntilItCloses() {
    #expect(math(in: paragraph("The area $A = \\pi r")).isEmpty)
    #expect(math(in: paragraph("The area $A = \\pi r^2$")).map(\.source) == ["A = \\pi r^2"])
  }

  // MARK: Mermaid

  @Test func closedMermaidFencesAreDiagrams() {
    let markdown = "Look:\n\n```mermaid\nflowchart TD\n  A --> B\n```\n\nDone"
    #expect(kinds(markdown) == ["paragraph", "mermaid", "paragraph"])
    let blocks = OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil)
    guard case let .mermaid(source) = blocks[1].kind else { return }
    #expect(source == "flowchart TD\n  A --> B")
    #expect(OpenCodeMarkdownBlock.markdown(from: blocks) == markdown)
    #expect(kinds("```Mermaid\ngraph LR\nA-->B\n```") == ["mermaid"])
    #expect(kinds("```swift\nlet x = 1\n```") == ["code"])
  }

  @Test func streamingMermaidShowsCodeUntilTheFenceCloses() {
    let markdown = "```mermaid\nsequenceDiagram\n  A->>B: Hi\n```"
    let characters = Array(markdown)
    for length in 0..<characters.count {
      #expect(!kinds(String(characters.prefix(length))).contains("mermaid"), "length \(length)")
    }
    #expect(kinds("```mermaid\nsequenceDiagram\n  A->>B: Hi") == ["code"])
    #expect(kinds(markdown) == ["mermaid"])
  }

  @Test func mermaidCacheKeys() {
    let source = "flowchart TD\n  A --> B"
    let key = MermaidCacheKey(source: source, theme: .light, width: 320)
    #expect(key == MermaidCacheKey(source: source, theme: .light, width: 320.2))
    #expect(key != MermaidCacheKey(source: source, theme: .dark, width: 320))
    #expect(key != MermaidCacheKey(source: source, theme: .light, width: 300))
    #expect(key != MermaidCacheKey(source: source + " ", theme: .light, width: 320))
    #expect(key.diagram == MermaidCacheKey(source: source, theme: .light))
    #expect(key.diagram.width == 0)
    #expect(key.sourceHash.count == 32)
    #expect(key.string == "\(key.sourceHash)|light|320")
    #expect(Set(MermaidTheme.allCases.map { MermaidCacheKey(source: source, theme: $0).string }).count == 2)
  }

  @Test func onlyRejectedDiagramsAreCachedAsFailures() {
    #expect(MermaidRenderer.caches(.success(MermaidDiagram(pdf: Data(), size: CGSize(width: 10, height: 10)))))
    #expect(MermaidRenderer.caches(.failure(MermaidRenderError.invalidDiagram)))
    for transient in [MermaidRenderError.interrupted, .unavailable, .invalidResult, .imageFailed] {
      #expect(!MermaidRenderer.caches(.failure(transient)), "\(transient)")
    }
    #expect(!MermaidRenderer.caches(.failure(CancellationError())))
  }

  @Test func mermaidDiagramTypes() {
    #expect(MermaidSyntax.diagramType("flowchart TD\nA-->B") == "Flowchart")
    #expect(MermaidSyntax.diagramType("graph LR;A-->B") == "Flowchart")
    #expect(MermaidSyntax.diagramType("%% a comment\n\nsequenceDiagram\nA->>B: Hi") == "Sequence diagram")
    #expect(MermaidSyntax.diagramType("---\ntitle: Flow\n---\nstateDiagram-v2\n[*] --> A") == "State diagram")
    #expect(MermaidSyntax.diagramType("erDiagram\nA ||--o{ B : has") == "Entity relationship diagram")
    #expect(MermaidSyntax.diagramType("not a diagram") == nil)
  }

  @Test func mermaidCardFitsTheWidthAndHeightCap() {
    #expect(MermaidDiagramCard.displaySize(CGSize(width: 200, height: 100), width: 400) == CGSize(width: 200, height: 100))
    #expect(MermaidDiagramCard.displaySize(CGSize(width: 800, height: 200), width: 400) == CGSize(width: 400, height: 100))
    #expect(MermaidDiagramCard.displaySize(CGSize(width: 300, height: 1200), width: 400) == CGSize(width: 90, height: 360))
  }

  /// A source no other test lays out, so the shared caches start cold.
  private func uniqueDiagram() -> String {
    "flowchart TD\n  A\(UUID().uuidString.prefix(8)) --> B"
  }

  @Test func mermaidSourcesHashOncePerSource() {
    let source = uniqueDiagram()
    let first = MermaidSyntax.hash(source)
    let runs = MermaidSyntax.hashCount
    // A card asks for its keys on every body.
    for _ in 0..<50 {
      #expect(MermaidCacheKey(source: source, theme: .dark, width: 300).sourceHash == first)
    }
    #expect(MermaidSyntax.hashCount - runs <= 1, "Only another test's sources may have hashed meanwhile")
    #expect(first.count == 32 && first.allSatisfy(\.isHexDigit))
  }

  @Test func theOffMainParseLaysMermaidOutBeforeTheCardAsks() async {
    let source = uniqueDiagram()
    let markdown = "Look:\n\n```mermaid\n\(source)\n```"
    #expect(MermaidLayout.cached(source) == nil)
    #expect(MermaidRenderer.shared.naturalSize(source: source, theme: .light) == nil, "The card's body never runs Pele itself")
    // The parse runs off the main actor (the event batcher, REST decoding).
    let blocks = await Task.detached { OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil) }.value
    #expect(blocks.count == 2)
    let size = try? MermaidLayout.cached(source)?.get().size
    #expect(size.map { $0.width > 32 && $0.height > 32 } == true)
    #expect(MermaidRenderer.shared.naturalSize(source: source, theme: .light) == size)
    #expect(MermaidRenderer.shared.naturalSize(source: source, theme: .dark) == size)
    #expect(!MermaidRenderer.shared.cachedFailure(source: source, theme: .light))
    // The streaming parser warms it too; parsing it again is a lookup.
    let streamed = uniqueDiagram()
    _ = await Task.detached {
      var stream = MarkdownStream()
      return stream.update("```mermaid\n\(streamed)\n```\n\nDone", streaming: false)
    }.value
    #expect(MermaidLayout.cached(streamed) != nil)
    let laidOut = MermaidLayout.cached(source)
    _ = await Task.detached { OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil) }.value
    #expect(MermaidLayout.cached(source) == laidOut)
  }

  @Test func rejectedMermaidIsCachedAsInvalid() async {
    let source = "flowchart TD\n  A --> \(UUID().uuidString.prefix(8)) -->"
    #expect(await MermaidLayout.layout("this is not \(source)") == .failure(.invalidDiagram))
    #expect(MermaidRenderer.shared.cachedFailure(source: "this is not \(source)", theme: .light))
  }

  @Test(.timeLimit(.minutes(1))) func idleRendererLetsItsWebViewGo() async throws {
    let renderer = MermaidRenderer()
    renderer.idleTimeout = .milliseconds(200)
    let source = uniqueDiagram()
    let diagram = try await renderer.diagram(source: source, theme: .light)
    #expect(diagram.size == (try? MermaidLayout.cached(source)?.get().size))
    #expect(renderer.hasWebView, "Kept while diagrams may follow")
    #expect(await eventually(wallClock: true) { !renderer.hasWebView })
    #expect(renderer.cachedDiagram(source: source, theme: .light) != nil, "The drawn PDF outlives it")
    // A memory warning drops it at once.
    renderer.idleTimeout = .seconds(60)
    _ = try await renderer.diagram(source: uniqueDiagram(), theme: .dark)
    #expect(renderer.hasWebView)
    renderer.purge()
    #expect(!renderer.hasWebView)
  }
}
