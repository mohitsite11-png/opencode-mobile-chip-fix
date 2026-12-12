import SwiftUI
import Testing
@testable import OpenCode

/// Text drawn clear while it arrives carries no background at all. A clear
/// background is still filled by Core Text, rect by rect on the CPU, across
/// every hidden line of every layer on every delta; none fills nothing and
/// hides an inline-code pill just the same. Counts the hidden runs that
/// would be filled, so they can't come back.
@MainActor
struct ArrivingTextBackgroundTests {
  private typealias Arriving = ArrivingText<Text>
  private typealias SwiftUIBackground = AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute
  private typealias UIKitBackground = AttributeScopes.UIKitAttributes.BackgroundColorAttribute

  /// A paragraph with two inline-code pills, styled as the transcript styles it.
  private func paragraph() throws -> AttributedString {
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Run `make build` first, then `make test` once it passes, and read the log.",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      throw ParagraphMissing()
    }
    return MarkdownStyle().styled(paragraph)
  }

  private struct ParagraphMissing: Error {}

  private func offset(of word: String, in text: AttributedString) throws -> Int {
    let string = String(text.characters)
    let range = try #require(string.range(of: word))
    return string.distance(from: string.startIndex, to: range.lowerBound)
  }

  private func slice(_ text: AttributedString, _ from: Int, _ to: Int? = nil) -> AttributedSubstring {
    let chars = text.characters
    let start = chars.index(chars.startIndex, offsetBy: from)
    let end = to.map { chars.index(chars.startIndex, offsetBy: $0) } ?? chars.endIndex
    return text[start..<end]
  }

  /// Runs that carry a background in either attribute scope.
  private func backgrounds(_ text: AttributedSubstring) -> Int {
    text.runs.filter { $0[SwiftUIBackground.self] != nil || $0[UIKitBackground.self] != nil }.count
  }

  private func pills(_ text: AttributedSubstring) -> Int {
    text.runs.filter { $0[SwiftUIBackground.self] == ThemePalette.inlineCodeFill }.count
  }

  @Test func hiddenTextCarriesNoBackgroundAndShownPillsKeepTheirs() throws {
    let source = try paragraph()
    let length = source.characters.count
    #expect(pills(slice(source, 0)) == 2, "The paragraph has two pills")
    let then = try offset(of: "then", in: source)
    let once = try offset(of: "once", in: source)

    // The selectable copy under a held one: all of it clear.
    #expect(backgrounds(slice(Arriving.selectableText(source, holding: true), 0)) == 0)
    #expect(Arriving.selectableText(source, holding: false) == source)

    // One split: the base shows up to `then`, the overlay from it.
    let split = Arriving.split(source, at: then)
    #expect(pills(slice(split.base, 0, then)) == 1)
    #expect(backgrounds(slice(split.base, then)) == 0, "The base fills its hidden tail")
    #expect(backgrounds(slice(split.overlay, 0, then)) == 0, "The overlay fills its hidden prefix")
    #expect(pills(slice(split.overlay, then)) == 1)

    // Two chunks arriving: from `then` (holding the second pill) and from `once`.
    let now = AnimationTimeScale.shared.referenceNow()
    let chunks = Arriving.splitChunks(source, active: [
      .init(offset: then, time: now),
      .init(offset: once, time: now),
    ])
    #expect(chunks.overlays.count == 2)
    #expect(pills(slice(chunks.base, 0, then)) == 1)
    #expect(backgrounds(slice(chunks.base, then)) == 0, "The base fills its arriving tail")

    let first = chunks.overlays[0], second = chunks.overlays[1]
    let firstText = first.text
    #expect(backgrounds(slice(firstText, 0, then)) == 0)
    #expect(pills(slice(firstText, then, once)) == 1, "The chunk shows its own pill")
    #expect(backgrounds(slice(firstText, once)) == 0)
    #expect(backgrounds(slice(second.text, 0)) == 0, "The last chunk has no pill and fills nothing")

    for holding in [false, true] {
      let held = first.heldText(holding: holding)
      #expect(backgrounds(slice(held, 0, then)) == 0, "Held prefix (holding: \(holding))")
      #expect(pills(slice(held, then, first.endOffset)) == 1)
      #expect(backgrounds(slice(held, first.endOffset)) == 0, "Held tail and line hold (holding: \(holding))")
      #expect(backgrounds(slice(second.heldText(holding: holding), 0)) == 0)
    }
    #expect(chunks.count == length)
  }
}
