import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// A running shell's sheet past its 1 MB window: each poll trims the front and
/// appends the tail, and the text view edits only those ends instead of
/// replacing (and laying out again) the whole capture.
@MainActor
struct ShellOutputTextViewTests {
  private func makeView() -> UITextView {
    let view = UITextView(usingTextLayoutManager: false)
    view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
    view.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 24, right: 16)
    view.textContainer.lineFragmentPadding = 0
    view.layoutManager.allowsNonContiguousLayout = true
    return view
  }

  /// Lines of ASCII, two-byte and four-byte characters, so trims in bytes
  /// must land on the right UTF-16 offsets.
  private static func line(_ n: Int) -> String {
    switch n % 3 {
    case 0: "\(n) compiling module \(String(repeating: "x", count: 60))\n"
    case 1: "\(n) café résumé naïve \(String(repeating: "é", count: 20))\n"
    default: "\(n) done 🙂 \(String(repeating: "🚀", count: 8))\n"
    }
  }

  @Test func tailingPastTheWindowEditsOnlyTheEnds() async {
    var state = ShellOutputFeature.State(
      server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
      directory: "/tmp/project",
      shell: OpenCodeShell(id: "sh_1", command: "bun test", sessionID: "ses_1", status: .running)
    )
    var stream = ""
    var n = 0
    while stream.utf8.count < ShellOutputFeature.retainedBytes - 4_096 {
      stream += Self.line(n)
      n += 1
    }
    state.output = stream
    state.endCursor = stream.utf8.count
    let store = TestStore(initialState: state) { ShellOutputFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let view = makeView()
    let coordinator = ShellOutputTextView.Coordinator()
    coordinator.render(text: store.state.output, startCursor: store.state.startCursor, in: view)
    #expect(coordinator.rebuilds == 1)

    for _ in 0..<10 {
      var chunk = ""
      while chunk.utf8.count < 8_192 {
        chunk += Self.line(n)
        n += 1
      }
      let end = store.state.endCursor!
      await store.send(.outputReceived(OpenCodeShellOutputPage(
        output: chunk, cursor: end + chunk.utf8.count, size: end + chunk.utf8.count
      )))
      coordinator.render(text: store.state.output, startCursor: store.state.startCursor, in: view)
      #expect(view.textStorage.string == store.state.output)
    }
    // The window is full and trimming every poll, yet nothing was replaced whole.
    #expect(store.state.startCursor > 0)
    #expect(coordinator.rebuilds == 1)

    // Load Earlier moves the front back: that one replaces the text.
    coordinator.render(text: "earlier\n" + store.state.output, startCursor: store.state.startCursor - 8, in: view)
    #expect(coordinator.rebuilds == 2)
    #expect(view.textStorage.string == "earlier\n" + store.state.output)
  }

  @Test func aReaderScrolledUpKeepsTheirLineAsTheFrontIsTrimmed() {
    let lines = (0..<400).map(Self.line)
    let view = makeView()
    // Exact positions, so the test can read where each line sits.
    view.layoutManager.allowsNonContiguousLayout = false
    let coordinator = ShellOutputTextView.Coordinator()
    coordinator.render(text: lines.joined(), startCursor: 0, in: view)
    coordinator.isFollowing = false
    // Scrolled up to 5 pt into line 200.
    let line200 = lines[..<200].joined().utf16.count
    view.setContentOffset(CGPoint(x: 0, y: lineTop(line200, in: view) + view.textContainerInset.top + 5), animated: false)
    let before = visibleLine(in: view)
    #expect(before.hasPrefix("200 "), "\(before)")

    // 20 lines off the front (two-byte and four-byte characters among them), 20 on the end.
    let dropped = lines[..<20].joined()
    let next = Array(lines[20...]) + (400..<420).map(Self.line)
    coordinator.render(text: next.joined(), startCursor: dropped.utf8.count, in: view)
    #expect(coordinator.rebuilds == 1)
    #expect(view.textStorage.string == next.joined())
    // Same line, same 5 pt into it: the offset moved by exactly the deleted lines' height.
    #expect(visibleLine(in: view) == before)
    let top = lineTop(line200 - dropped.utf16.count, in: view)
    #expect(abs(view.contentOffset.y - (top + view.textContainerInset.top + 5)) < 0.5)
  }

  private func lineTop(_ index: Int, in view: UITextView) -> CGFloat {
    let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
    return view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer).minY
  }

  @Test func utf16LengthsOfTrimmedPrefixesNeverSplitACharacter() {
    let text = "ab" + "é" + "🙂" + "z"
    let string = text as NSString
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 0, in: string) == 0)
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 2, in: string) == 2)
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 4, in: string) == 3)
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 8, in: string) == 5)
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 9, in: string) == 6)
    // Past a 1,024-unit buffer.
    let long = String(repeating: "é", count: 3_000) as NSString
    #expect(ShellOutputTextView.Coordinator.utf16Length(ofUTF8Prefix: 4_000, in: long) == 2_000)
  }

  private func visibleLine(in view: UITextView) -> String {
    let point = CGPoint(
      x: view.textContainerInset.left,
      y: view.contentOffset.y + view.adjustedContentInset.top - view.textContainerInset.top
    )
    let glyph = view.layoutManager.glyphIndex(for: point, in: view.textContainer)
    let index = view.layoutManager.characterIndexForGlyph(at: glyph)
    let string = view.textStorage.string as NSString
    return string.substring(with: string.lineRange(for: NSRange(location: index, length: 0)))
  }
}
