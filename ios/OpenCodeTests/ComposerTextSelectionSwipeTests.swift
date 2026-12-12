import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Kit: “Trying to select text in the composer always actually brings it up
/// or down because of our swipe action.” A drag the text view is selecting
/// with is never the composer's swipe.
struct ComposerTextSelectionSwipeTests {
  @Test func aSelectingDragBelongsToTheText() {
    #expect(!ComposerSwipeDown.textOwnsDrag(startsOnSelection: false, heldFor: 0.05, holdBegan: false, textGestureBegan: false), "A quick swipe is the composer's")
    #expect(ComposerSwipeDown.textOwnsDrag(startsOnSelection: true, heldFor: 0.05, holdBegan: false, textGestureBegan: false), "On the selection or a handle")
    #expect(ComposerSwipeDown.textOwnsDrag(startsOnSelection: false, heldFor: 0.6, holdBegan: false, textGestureBegan: false), "Rested first: the loupe")
    #expect(ComposerSwipeDown.textOwnsDrag(startsOnSelection: false, heldFor: 0.1, holdBegan: true, textGestureBegan: false), "A long press began")
    #expect(ComposerSwipeDown.textOwnsDrag(startsOnSelection: false, heldFor: 0.05, holdBegan: false, textGestureBegan: true), "A handle or a double-tap drag took it")
  }

  @Test func theSelectionClaimsTouchesOnAndNearIt() {
    let rects = [CGRect(x: 40, y: 22, width: 200, height: 22), CGRect(x: 0, y: 44, width: 80, height: 22)]
    #expect(ComposerSwipeDown.selectionClaims(CGPoint(x: 100, y: 30), selectionRects: rects), "On it")
    #expect(ComposerSwipeDown.selectionClaims(CGPoint(x: 250, y: 30), selectionRects: rects), "By its end handle")
    #expect(ComposerSwipeDown.selectionClaims(CGPoint(x: 40, y: 5), selectionRects: rects), "Over its start handle's knob")
    #expect(!ComposerSwipeDown.selectionClaims(CGPoint(x: 300, y: 100), selectionRects: rects), "Well away from it")
    #expect(!ComposerSwipeDown.selectionClaims(CGPoint(x: 100, y: 30), selectionRects: []), "No selection")
    #expect(!ComposerSwipeDown.selectionClaims(.zero, selectionRects: [.null, .infinite]), "Degenerate rects claim nothing")
  }

  @MainActor @Test func onlyAFocusedNonEmptySelectionClaims() throws {
    let window: UIWindow
    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      window = UIWindow(windowScene: scene)
    } else {
      window = UIWindow(frame: .zero)
    }
    window.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 120))
    view.font = .systemFont(ofSize: 17)
    view.text = "Select a word in this draft"
    window.addSubview(view)
    window.isHidden = false
    defer {
      view.resignFirstResponder()
      view.removeFromSuperview()
      window.isHidden = true
      window.windowScene = nil
    }
    view.selectedRange = NSRange(location: 7, length: 4)
    let rect = try #require(view.selectedTextRange.flatMap { view.selectionRects(for: $0).first?.rect })
    #expect(!view.selectionClaims(CGPoint(x: rect.midX, y: rect.midY)), "Unfocused: the selection isn't shown")
    guard view.becomeFirstResponder() else { return }
    view.selectedRange = NSRange(location: 7, length: 4)
    #expect(view.selectionClaims(CGPoint(x: rect.midX, y: rect.midY)))
    view.selectedRange = NSRange(location: 7, length: 0)
    #expect(!view.selectionClaims(CGPoint(x: rect.midX, y: rect.midY)), "A caret isn't a selection")
  }

  /// Once the text view claims a drag, the composer's swipe stays out of it
  /// to its last callback, even after the text view's flag resets.
  @MainActor @Test func aClaimedDragStaysTheTexts() {
    let ownership = ComposerSwipeOwnership()
    let start = CGPoint(x: 40, y: 10)
    #expect(!ownership.yields(startLocation: start, yieldsNow: false))
    #expect(ownership.yields(startLocation: start, textClaims: true, yieldsNow: false), "A handle began")
    #expect(ownership.yields(startLocation: start, textClaims: false, yieldsNow: false), "Still the text's")
    ownership.ended()
    #expect(!ownership.yields(startLocation: start, yieldsNow: false), "The next drag decides afresh")
  }
}
