import UIKit

/// The status bar's tap scrolls one list to the top (`scrollsToTop`), and
/// UIKit scrolls none when several on screen want it. A surface that's
/// covered hands the tap on: its scroll views stop taking it, and the ones
/// it turned off take it again once it's uncovered.
@MainActor
final class ScrollsToTopSuspension {
  private struct Entry {
    weak var scrollView: UIScrollView?
  }

  private var suspended: [Entry] = []

  /// Suspending again also catches scroll views added since.
  func apply(_ suspend: Bool, to root: UIView) {
    guard suspend else {
      for entry in suspended { entry.scrollView?.scrollsToTop = true }
      suspended = []
      return
    }
    var pending = [root]
    while let view = pending.popLast() {
      if let scrollView = view as? UIScrollView, scrollView.scrollsToTop {
        scrollView.scrollsToTop = false
        suspended.append(Entry(scrollView: scrollView))
      }
      pending.append(contentsOf: view.subviews)
    }
  }
}
