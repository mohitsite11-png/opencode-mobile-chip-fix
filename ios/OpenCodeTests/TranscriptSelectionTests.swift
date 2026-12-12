import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// One continuous selection across a reply (`TranscriptReplySelectionView`).
@MainActor
struct TranscriptSelectionTests {
  static let sessionID = "ses_" + String(repeating: "a1B2", count: 6) + "c3"

  static let markdown = """
  ## Heading with `code` inside

  Plain **bold** and *italic* text with `inline code`, emoji 🎉👩‍💻, a link to https://github.com/anomalyco/opencode for reference, and \(sessionID) as a chip.

  Inline math $x^2 + y^2 = z^2$ sits on the line with the words around it.

  - A bullet that is long enough to wrap onto a second line at this width for sure.
  1. A numbered item
  - [x] A finished task

  > A quote, set in from the margin.

  ```swift
  let summary = SessionSummary(title: "Lab", count: 42) // a long line that scrolls sideways

  print(summary)
  ```

  | Name | Count |
  | --- | --- |
  | Apples | 3 |
  | Pears with a long name | 12 |

  $$\\int_0^1 x\\,dx$$

  The end.
  A second line in the same paragraph.
  """

  static var context: TranscriptSelectionContext {
    TranscriptSelectionContext(
      sessionTargets: [sessionID: .session(title: "Fix the composer", parentID: nil)],
      linkStyle: .address
    )
  }

  private static func host(_ blocks: [OpenCodeMarkdownBlock], dynamicTypeSize: DynamicTypeSize) -> (UIWindow, UIView) {
    var tuning = TranscriptLayoutTuning()
    tuning.linkStyle = .address
    let root = MarkdownBlocksView(
      blocks: blocks,
      server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
      directory: nil,
      selectionItemID: "reply"
    )
    .padding(.horizontal, TranscriptMetrics.contentGutter)
    .frame(width: 390)
    .fixedSize(horizontal: false, vertical: true)
    .environment(\.transcriptLayoutTuning, tuning)
    .environment(\.linkPreviewStore, LinkPreviewStore(client: LinkPreviewFixtures.immediateClient))
    .environment(\.linkMenu, LinkMenuHandler { _, _ in })
    .environment(\.sessionLinks, SessionLinkContext(targets: context.sessionTargets))
    .environment(\.dynamicTypeSize, dynamicTypeSize)
    let host = UIHostingController(rootView: root)
    host.view.backgroundColor = .white
    host.overrideUserInterfaceStyle = .light
    let window: UIWindow
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window = UIWindow(windowScene: scene)
    } else {
      window = UIWindow(frame: .zero)
    }
    let size = host.sizeThatFits(in: CGSize(width: 390, height: 10_000))
    window.frame = CGRect(x: 0, y: 0, width: 390, height: max(size.height, 100))
    window.overrideUserInterfaceStyle = .light
    window.rootViewController = host
    window.isHidden = false
    for _ in 0..<20 {
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      CATransaction.flush()
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return (window, host.view)
  }

  private static func anchors(in view: UIView) -> [TranscriptSelectionAnchorView] {
    var found: [TranscriptSelectionAnchorView] = []
    if let anchor = view as? TranscriptSelectionAnchorView { found.append(anchor) }
    for subview in view.subviews { found += anchors(in: subview) }
    return found
  }

  /// Ink (anything darker than the faint fills) per point of the snapshot.
  private struct Ink {
    let width: Int, height: Int, scale: CGFloat
    let pixels: [UInt8]
    let image: UIImage

    init(_ view: UIView) {
      let format = UIGraphicsImageRendererFormat()
      format.scale = 2
      format.opaque = true
      let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
        UIColor.white.setFill()
        UIRectFill(view.bounds)
        view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
      }
      self.image = image
      let cg = image.cgImage!
      width = cg.width
      height = cg.height
      scale = 2
      var buffer = [UInt8](repeating: 0, count: width * height * 4)
      let context = CGContext(
        data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )!
      context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
      pixels = buffer
    }

    func isInk(x: Int, y: Int) -> Bool {
      let i = (y * width + x) * 4
      let luminance = 0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])
      return luminance < 150
    }

    func inkPoints(in rect: CGRect) -> [CGPoint] {
      let minX = max(0, Int((rect.minX * scale).rounded(.down))), maxX = min(width, Int((rect.maxX * scale).rounded(.up)))
      let minY = max(0, Int((rect.minY * scale).rounded(.down))), maxY = min(height, Int((rect.maxY * scale).rounded(.up)))
      guard minX < maxX, minY < maxY else { return [] }
      var points: [CGPoint] = []
      for y in minY..<maxY {
        for x in minX..<maxX where isInk(x: x, y: y) {
          points.append(CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale))
        }
      }
      return points
    }
  }

  /// The spike behind the whole design: highlights come from the layout
  /// SwiftUI drew with (`Text.LayoutKey`), so every glyph box must sit on
  /// its drawn ink across every kind of leaf and size.
  @Test(arguments: [DynamicTypeSize.large, .accessibility2])
  func glyphBoxesSitOnTheDrawnInk(dynamicTypeSize: DynamicTypeSize) throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: Self.markdown, inlineCache: nil)
    let (window, view) = Self.host(blocks, dynamicTypeSize: dynamicTypeSize)
    defer { window.isHidden = true }
    let document = TranscriptSelectionDocument.make(rows: [("reply", blocks)], context: Self.context)
    let anchors = Self.anchors(in: view)
    // Every leaf the model reads is mounted, and vice versa.
    #expect(Set(anchors.compactMap(\.key)) == Set(document.leaves.map(\.key)))
    let ink = Ink(view)
    var report: [String] = []
    for anchor in anchors {
      let key = try #require(anchor.key)
      let leaf = try #require(document.leaves.first { $0.key == key })
      anchor.paragraphs = leaf.drawnParagraphs
      let glyphs = anchor.glyphs
      // Lines read in order: each line's characters come after the last's,
      // and no glyph claims a newline.
      var lastLineEnd = -1
      for line in anchor.lines {
        let drawn = glyphs[line.glyphs].map(\.drawn)
        #expect((drawn.map(\.lowerBound).min() ?? 0) >= lastLineEnd, "\(key) \(leaf.role): lines in reading order")
        lastLineEnd = drawn.map(\.upperBound).max() ?? lastLineEnd
        for range in drawn where range.lowerBound < leaf.drawnLength {
          let offset = leaf.textOffset(forDrawn: range.lowerBound)
          if offset < leaf.length { #expect(leaf.text.character(at: offset) != 0x0A, "\(key): no glyph is a newline") }
        }
      }
      #expect(!glyphs.isEmpty, "\(key) has glyphs")
      let maxDrawn = glyphs.map(\.drawn.upperBound).max() ?? 0
      #expect(maxDrawn <= leaf.drawnLength, "\(key) \(leaf.role): drawn \(maxDrawn) within the model's \(leaf.drawnLength)")
      #expect(maxDrawn >= leaf.drawnLength - 1, "\(key) \(leaf.role): drawn \(maxDrawn) reaches the model's \(leaf.drawnLength)")
      let boxes = glyphs.map { anchor.convert($0.rect, to: view) }
      // Ink inside the leaf's frame falls inside its glyph boxes (italic
      // overhang and antialiasing allow 1.5 pt).
      let frame = anchor.convert(anchor.bounds, to: view)
      let points = ink.inkPoints(in: frame)
      let grown = boxes.map { $0.insetBy(dx: -1.5, dy: -1) }
      let outside = points.filter { point in !grown.contains { $0.contains(point) } }
      let fraction = points.isEmpty ? 1 : 1 - Double(outside.count) / Double(points.count)
      if fraction < 0.995 {
        report.append("\(key) \(leaf.role): \(outside.count)/\(points.count) ink outside, e.g. \(outside.prefix(3))")
      }
      #expect(fraction >= 0.995, "\(key) \(leaf.role): ink inside glyph boxes \(fraction)")
      // Each visible character's box holds ink (where the band shows it,
      // clear of its overflow fade).
      let shown = anchor.clippingScrollView.map { $0.convert($0.bounds, to: view).insetBy(dx: 36, dy: 0) } ?? view.bounds
      for (glyph, box) in zip(glyphs, boxes) where shown.contains(box) {
        let offset = leaf.textOffset(forDrawn: glyph.drawn.lowerBound)
        guard offset < leaf.length else { continue }
        let character = leaf.text.substring(with: leaf.text.rangeOfComposedCharacterSequence(at: offset))
        guard character.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) && $0.properties.isAlphabetic || $0.properties.isEmoji || ".,:;()/=+$^`|-".unicodeScalars.contains($0) }),
              !character.unicodeScalars.allSatisfy({ $0.value == 0x2060 || $0.value == 0x200B }) else { continue }
        if ink.inkPoints(in: box.insetBy(dx: -0.5, dy: 0)).isEmpty {
          report.append("\(key): no ink for \(character.debugDescription) at \(box)")
          Issue.record("\(key) \(leaf.role): glyph \(character.debugDescription) box \(box) holds no ink")
        }
      }
    }
    if !report.isEmpty { print("glyph report \(dynamicTypeSize):\n" + report.joined(separator: "\n")) }
    // The boxes over the snapshot, for eyes: `TRANSCRIPT_SELECTION_PROOF=1`.
    if ProcessInfo.processInfo.environment["TRANSCRIPT_SELECTION_PROOF"] != nil {
      let proof = UIGraphicsImageRenderer(size: view.bounds.size).image { context in
        ink.image.draw(at: .zero)
        UIColor.systemBlue.withAlphaComponent(0.5).setStroke()
        for anchor in anchors {
          for line in anchor.lines { context.stroke(anchor.convert(line.rect, to: view).insetBy(dx: -1, dy: -1)) }
        }
        UIColor.red.withAlphaComponent(0.5).setStroke()
        context.cgContext.setLineWidth(0.5)
        for anchor in anchors {
          for glyph in anchor.glyphs { context.stroke(anchor.convert(glyph.rect, to: view)) }
        }
      }
      let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("selection-proof-\(dynamicTypeSize).png")
      try proof.pngData()?.write(to: url)
      print("selection proof: \(url.path)")
    }
  }

  // MARK: The document

  private static func document(_ markdown: String, item: String = "reply") -> TranscriptSelectionDocument {
    TranscriptSelectionDocument.make(rows: [(item, OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil))], context: context)
  }

  private static func range(of text: String, in document: TranscriptSelectionDocument) -> NSRange {
    document.string.range(of: text)
  }

  @Test func copyJoinsBlocksListsTablesAndCodeLikeTheirMarkdown() {
    let document = Self.document(Self.markdown)
    // Inside one block: just the words.
    #expect(document.copiedText(in: Self.range(of: "bold and", in: document)) == "bold and")
    // From mid-heading through the list: whole items keep their prefixes, blocks a blank line apart.
    let from = Self.range(of: "code inside", in: document).location
    let to = NSMaxRange(Self.range(of: "A numbered item", in: document))
    let copied = document.copiedText(in: NSRange(location: from, length: to - from))
    #expect(copied.hasPrefix("code inside\n\nPlain bold"))
    #expect(copied.contains("Fix the composer"), "Session chips copy their titles")
    #expect(copied.contains("$x^2 + y^2 = z^2$"), "Inline math copies its source")
    #expect(copied.hasSuffix("\n\n- A bullet that is long enough to wrap onto a second line at this width for sure.\n1. A numbered item"))
    // A table: tabs between cells, rows on lines.
    let table = NSRange(location: Self.range(of: "Name", in: document).location, length: NSMaxRange(Self.range(of: "12", in: document)) - Self.range(of: "Name", in: document).location)
    #expect(document.copiedText(in: table) == "Name\tCount\nApples\t3\nPears with a long name\t12")
  }

  @Test func quoteFencesCodeAndCopyLeavesItBare() {
    let document = Self.document(Self.markdown)
    let from = Self.range(of: "A quote, set in", in: document).location
    let to = NSMaxRange(Self.range(of: "let summary", in: document))
    let range = NSRange(location: from, length: to - from)
    #expect(document.copiedText(in: range) == "A quote, set in from the margin.\n\nlet summary")
    #expect(document.quotedText(in: range) == "A quote, set in from the margin.\n\n```swift\nlet summary\n```")
    // A display formula is one piece, read as written.
    let math = document.leaves.first { $0.role == .math }
    #expect(math.map { String($0.text) } == "$$\\int_0^1 x\\,dx$$")
    #expect(math?.segments.count == 1 && math?.segments.first?.isAtomic == true)
  }

  @Test func drawnImagesMapToWholePiecesOfText() throws {
    let document = Self.document(Self.markdown)
    // Link Icons: the slot draws an image and a word joiner before the link, reading nothing.
    let linked = try #require(document.leaves.first { ($0.text as String).contains("github.com/") })
    let slot = try #require(linked.segments.first { $0.isAtomic })
    #expect(slot.drawn.count == 2 && slot.text.isEmpty)
    let link = (linked.text as String).utf16.distance(from: (linked.text as String).utf16.startIndex, to: try #require((linked.text as String).range(of: "github.com/")?.lowerBound.samePosition(in: (linked.text as String).utf16)))
    #expect(linked.drawnOffset(forText: link) == link + 2)
    #expect(linked.textOffset(forDrawn: link + 2) == link)
    #expect(linked.isLink(at: link + 1))
    // A typeset formula draws one character and reads its whole source.
    let math = try #require(document.leaves.first { ($0.text as String).contains("$x^2") })
    let formula = try #require(math.segments.first { $0.isAtomic })
    #expect(formula.drawn.count == 1 && formula.text.count == "$x^2 + y^2 = z^2$".utf16.count)
    #expect(math.textOffset(forDrawn: formula.drawn.lowerBound) == formula.text.lowerBound)
    #expect(math.textOffset(forDrawn: formula.drawn.upperBound) == formula.text.upperBound)
    // Its word is the whole formula.
    let word = document.wordRange(at: document.offset(leaf: try #require(document.leaves.firstIndex(of: math)), local: formula.text.lowerBound + 2))
    #expect(document.string.substring(with: word) == "$x^2 + y^2 = z^2$")
    // Emoji count in UTF-16, as the drawn layout does.
    let emoji = Self.range(of: "🎉👩‍💻", in: document)
    #expect(emoji.length == "🎉👩‍💻".utf16.count)
  }

  @Test func aReplySpansItsRowsAcrossToolGroupsAndEndsWithItsTurn() {
    let first = OpenCodeMarkdownBlock.blocks(from: "First part.", inlineCache: nil)
    let second = OpenCodeMarkdownBlock.blocks(from: "Second part.", inlineCache: nil)
    let next = OpenCodeMarkdownBlock.blocks(from: "Next turn.", inlineCache: nil)
    let tool = OpenCodeTranscriptItem.notice(id: "n1", text: "Shell finished", isError: false)
    let entries: [TranscriptEntry] = [
      .userGroup(id: "u1", items: [.userText(id: "u1", text: "Go")], startsTurn: true),
      .single(.assistantMarkdown(id: "a1", blocks: first)),
      .toolGroup(id: "t1", tools: [tool]),
      .single(.assistantMarkdown(id: "a2", blocks: second)),
      .replyEnd(id: "reply-end-a2", blocks: first + second),
      .userGroup(id: "u2", items: [.userText(id: "u2", text: "More")], startsTurn: true),
      .single(.assistantMarkdown(id: "a3", blocks: next)),
    ]
    let rows = TranscriptSelectionDocument.replyRows(containing: "a2", in: entries)
    #expect(rows.map(\.itemID) == ["a1", "a2"])
    let document = TranscriptSelectionDocument.make(rows: rows, context: Self.context)
    #expect(document.copiedText(in: NSRange(location: 0, length: document.length)) == "First part.\n\nSecond part.", "Tool chrome never joins the text")
    #expect(TranscriptSelectionDocument.replyRows(containing: "a3", in: entries).map(\.itemID) == ["a3"])
    #expect(TranscriptSelectionDocument.replyRows(containing: "missing", in: entries).isEmpty)
  }

  // MARK: Autoscroll

  @Test func autoscrollRunsOnlyNearTheVisibleEdgesAndEasesIn() {
    let top: CGFloat = 120, bottom: CGFloat = 700
    typealias Scroller = TranscriptSelectionAutoscroller
    #expect(Scroller.velocity(y: 400, top: top, bottom: bottom) == 0, "Nothing in the middle")
    #expect(Scroller.velocity(y: top + Scroller.edge + 1, top: top, bottom: bottom) == 0)
    let shallow = Scroller.velocity(y: top + Scroller.edge - 4, top: top, bottom: bottom)
    let deep = Scroller.velocity(y: top + 4, top: top, bottom: bottom)
    #expect(shallow < 0 && deep < shallow, "Up, faster the deeper")
    #expect(Scroller.velocity(y: top - 40, top: top, bottom: bottom) == -Scroller.maximumSpeed, "Past the edge (over the header): full speed")
    #expect(Scroller.velocity(y: bottom - 4, top: top, bottom: bottom) > Scroller.velocity(y: bottom - Scroller.edge + 4, top: top, bottom: bottom))
    #expect(Scroller.velocity(y: bottom + 80, top: top, bottom: bottom) == Scroller.maximumSpeed, "Over the composer or keyboard: full speed down")
    #expect(Scroller.step(offset: 100, velocity: -960, dt: 1, bounds: 0...500) == 0, "Never past the list's ends")
    #expect(Scroller.step(offset: 100, velocity: 120, dt: 0.5, bounds: 0...500) == 160)
  }

  // MARK: In the list

  /// `touching`: the reply a finger is on, whose leaves report their layout.
  private static func hostList(
    entries: [TranscriptEntry],
    isRunning: Bool = false,
    touching: String? = "a1"
  ) throws -> (UIWindow, TranscriptListViewController) {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_select", title: "Select", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let configuration = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: entries,
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: isRunning, hasPendingRequests: false, working: nil, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let controller = TranscriptListViewController(
      store: store, configuration: configuration, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: true,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.addSubview(controller.view)
    controller.view.frame = window.bounds
    window.makeKeyAndVisible()
    if let touching { controller.armReplySelection(containing: touching) }
    for _ in 0..<12 {
      controller.view.layoutIfNeeded()
      CATransaction.flush()
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return (window, controller)
  }

  private static func textInputs(in view: UIView) -> [UIView] {
    var found: [UIView] = view is UITextInput && !(view is TranscriptReplySelectionView) ? [view] : []
    for subview in view.subviews { found += textInputs(in: subview) }
    return found
  }

  @Test func theListSelectsAcrossBlocksAsOneTextInput() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "## Plan\n\nFirst paragraph here.\n\n- One item\n- Two items\n\n```swift\nlet x = 1\n```\n\nLast words.", inlineCache: nil)
    let entries: [TranscriptEntry] = [
      .userGroup(id: "u1", items: [.userText(id: "u1", text: "Go")], startsTurn: true),
      .single(.assistantMarkdown(id: "a1", blocks: blocks)),
    ]
    let (window, controller) = try Self.hostList(entries: entries)
    defer { window.isHidden = true }
    let list = try #require(controller.view as? TranscriptCollectionView)
    // No block mounts its own text input: the reply is one.
    #expect(Self.textInputs(in: list).isEmpty)

    let selection = controller.replySelection
    let document = try #require(TranscriptSelectionDocument.make(
      rows: TranscriptSelectionDocument.replyRows(containing: "a1", in: entries), context: TranscriptSelectionContext()
    ) as TranscriptSelectionDocument?)
    selection.setDocument(document)
    // A word in the first paragraph, found by touch.
    let anchor = try #require(list.selectionRegistry.anchor(for: TranscriptSelectionLeafKey(itemID: "a1", blockID: blocks[1].id), in: list))
    let point = anchor.convert(CGPoint(x: 8, y: anchor.bounds.midY), to: selection)
    let word = try #require(selection.selectWord(at: point))
    #expect(document.string.substring(with: word) == "First")
    #expect(!selection.isHidden && selection.hasSelection)

    // From there to the last words, across the list and the code.
    let end = NSMaxRange(document.string.range(of: "Last words"))
    selection.select(NSRange(location: word.location, length: end - word.location))
    controller.view.layoutIfNeeded()
    let rects = selection.selectionRects(try #require(selection.selectedRange))
    #expect(rects.filter(\.containsStart).count == 1)
    #expect(rects.filter(\.containsEnd).count == 1)
    #expect(rects.count >= 5, "A rect per line: paragraph, two items, code, last words")
    #expect(selection.document?.copiedText(in: try #require(selection.selectedRange)) == "First paragraph here.\n\n- One item\n- Two items\n\nlet x = 1\n\nLast words")
    // Touching between the code and the last words finds the nearer one.
    let last = try #require(list.selectionRegistry.anchor(for: TranscriptSelectionLeafKey(itemID: "a1", blockID: blocks[5].id), in: list))
    let below = last.convert(CGPoint(x: last.bounds.maxX + 30, y: last.bounds.maxY + 2), to: selection)
    #expect(selection.closestOffset(to: below) == end + 1)

    // The reply grows while selected: the selection stays on its words.
    var grown = controller.configuration
    grown.entries[1] = .single(.assistantMarkdown(id: "a1", blocks: blocks + OpenCodeMarkdownBlock.blocks(from: "More arrives.", inlineCache: nil).map {
      var block = $0
      block.id = 100
      return block
    }))
    controller.update(configuration: grown, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let kept = try #require(selection.selectedRange)
    #expect(selection.document?.string.substring(with: kept).hasPrefix("First paragraph") == true)
    #expect(selection.document?.string.substring(with: kept).hasSuffix("Last words") == true)

    // At the end, the reader browses while text is selected, so arriving
    // text can't move it; letting go follows the end again.
    #expect(controller.behavior.mode == .browsing)
    selection.clearSelection()
    #expect(controller.behavior.mode == .following)
    selection.select(kept)
    #expect(controller.behavior.mode == .browsing)
    // A list coasting on its own isn't a touch on the text.
    #expect(!controller.isListCoasting)
    controller.borrowedDrag.phase = .coasting(velocity: 800, offset: 0)
    #expect(controller.isListCoasting)
    controller.borrowedDrag.invalidate()

    // A new session lets it go.
    var other = grown
    other.sessionID = "ses_other"
    controller.update(configuration: other, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(!selection.hasSelection && selection.isHidden)
  }

  /// Nothing selection-related runs while nothing is selected: a reply's
  /// leaves mount no anchor views until a finger lands on its turn, and let
  /// them go once that touch becomes a scroll.
  @Test func leavesMountAnchorsOnlyInTheTouchedTurn() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "## Plan\n\nFirst paragraph.\n\n- One\n- Two\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\nLast words.", inlineCache: nil)
    let entries: [TranscriptEntry] = [
      .userGroup(id: "u1", items: [.userText(id: "u1", text: "Go")], startsTurn: true),
      .single(.assistantMarkdown(id: "a1", blocks: blocks)),
    ]
    let (window, controller) = try Self.hostList(entries: entries, touching: nil)
    defer { window.isHidden = true }
    func settle() {
      for _ in 0..<6 {
        controller.view.layoutIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      }
    }
    #expect(Self.anchors(in: controller.view).isEmpty, "No anchors while nothing is touched or selected")

    controller.armReplySelection(containing: "a1")
    settle()
    let mounted = Self.anchors(in: controller.view).filter { $0.window != nil }
    // Heading, paragraph, two items, four table cells, last words.
    #expect(mounted.count >= 9, "\(mounted.count) anchors in the touched reply")

    controller.scrollViewWillBeginDragging(controller.collectionView)
    controller.settleUserScroll(contentArrived: false)
    settle()
    #expect(Self.anchors(in: controller.view).filter { $0.window != nil }.isEmpty, "A scroll lets them go")
  }

  @Test func selectionCopyAndQuotePreserveActiveTaskItems() {
    let source = """
    - [ ] Open task
    - [~] Active task
      - [~] Nested active task
    - [x] Done task
    """
    let document = Self.document(source)
    let all = NSRange(location: 0, length: document.length)
    #expect(document.copiedText(in: all) == source)
    #expect(document.quotedText(in: all) == source)
  }

  @Test func codeCopiesExactlyAndProseDropsDrawingCharacters() {
    let document = Self.document("A\u{00A0}chip\u{2060}y line.\n\n```\nlet s = \"a\u{00A0}b\u{2060}c\"\n```")
    let all = NSRange(location: 0, length: document.length)
    #expect(document.copiedText(in: all) == "A chipy line.\n\nlet s = \"a\u{00A0}b\u{2060}c\"")
  }

  @Test func touchesNeverLandInsideAnEmoji() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Done 👩‍💻\n\nNext 🎉 here.", inlineCache: nil)
    let entries: [TranscriptEntry] = [
      .userGroup(id: "u1", items: [.userText(id: "u1", text: "Go")], startsTurn: true),
      .single(.assistantMarkdown(id: "a1", blocks: blocks)),
    ]
    let (window, controller) = try Self.hostList(entries: entries)
    defer { window.isHidden = true }
    let list = try #require(controller.view as? TranscriptCollectionView)
    let selection = controller.replySelection
    let document = TranscriptSelectionDocument.make(rows: TranscriptSelectionDocument.replyRows(containing: "a1", in: entries), context: TranscriptSelectionContext())
    selection.setDocument(document)
    let first = try #require(list.selectionRegistry.anchor(for: TranscriptSelectionLeafKey(itemID: "a1", blockID: blocks[0].id), in: list))
    // Past the line's end, and across the emoji's every point: always a whole cluster.
    let end = try #require(selection.closestOffset(to: first.convert(CGPoint(x: first.bounds.maxX + 20, y: first.bounds.midY), to: selection)))
    #expect(end == document.leaves[0].length)
    for x in stride(from: first.bounds.maxX - 24, through: first.bounds.maxX, by: 2) {
      let offset = try #require(selection.closestOffset(to: first.convert(CGPoint(x: x, y: first.bounds.midY), to: selection)))
      #expect(offset == "Done ".utf16.count || offset == document.leaves[0].length, "x \(x) → \(offset)")
    }
    // A selection set mid-emoji widens to it.
    selection.select(NSRange(location: document.starts[1] + "Next ".utf16.count + 1, length: 1))
    #expect(document.string.substring(with: try #require(selection.selectedRange)) == "🎉")
  }
}
