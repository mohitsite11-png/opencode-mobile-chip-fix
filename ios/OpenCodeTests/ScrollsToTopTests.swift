import Testing
import UIKit
@testable import OpenCode

/// A covered surface hands the status bar's tap on (`ScrollsToTop.swift`).
@MainActor
struct ScrollsToTopTests {
  @Test func suspendingTurnsOffEveryListAndRestoresOnlyThoseItTurnedOff() {
    let root = UIView()
    let list = UIScrollView(), nested = UIScrollView(), alreadyOff = UITextView()
    alreadyOff.scrollsToTop = false
    root.addSubview(list)
    list.addSubview(nested)
    root.addSubview(alreadyOff)
    let suspension = ScrollsToTopSuspension()
    suspension.apply(true, to: root)
    #expect(!list.scrollsToTop && !nested.scrollsToTop && !alreadyOff.scrollsToTop)
    // Suspending again catches a list added since.
    let added = UIScrollView()
    root.addSubview(added)
    suspension.apply(true, to: root)
    #expect(!added.scrollsToTop)
    suspension.apply(false, to: root)
    #expect(list.scrollsToTop && nested.scrollsToTop && added.scrollsToTop)
    #expect(!alreadyOff.scrollsToTop)
  }
}
