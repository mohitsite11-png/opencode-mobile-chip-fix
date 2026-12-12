import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

extension SessionDrawerViewController {
  // MARK: Sidebar

  /// The sidebar shows beside the card, except while catching up.
  var sidebarVisible: Bool { sidebarShown == true && catchUp == nil }

  func setSidebar(_ shown: Bool?, animated: Bool) {
    guard shown != sidebarShown else { return }
    let wasSidebar = sidebarShown != nil
    sidebarShown = shown
    // A return to the drawer still landing hands over to the sidebar.
    finishModeTransition()
    drawerHost.safeAreaRegions = recedes ? [] : .container
    if shown != nil {
      keyboardHold.letGo()
      // The drawer becomes the sidebar: anything open or moving rests shut.
      if isPresented {
        isPresented = false
        onPresentationChanged(false)
      }
      restsOpen = false
      isCardMoving = false
      _ = stopAnimationAtCurrentOffset()
      apply(offset: 0)
      setContentTouches(true)
    } else {
      sidebarAnimator?.stopAnimation(true)
      sidebarAnimator = nil
      fullCardConstraints[0].constant = 0
      apply(offset: 0)
      setDrawerAvailable(false)
      view.accessibilityViewIsModal = false
      return
    }
    layoutSidebar(animated: animated && wasSidebar)
  }

  /// Moves the card's leading edge to the sidebar's (or the screen's), on
  /// `Motion.layout` when it's the sidebar's toggle (opening; closing on
  /// `collapse`). The card's own frame changes, so the session narrows and
  /// widens with the sidebar instead of sliding. Under Reduce Motion the
  /// new layout cross-fades in.
  func layoutSidebar(animated: Bool) {
    guard sidebarShown != nil, catchUp == nil else { return }
    let visible = sidebarVisible
    sidebarAnimator?.stopAnimation(true)
    sidebarAnimator = nil
    if visible { setDrawerAvailable(true) }
    drawerDimView.alpha = 0
    drawerHost.view.transform = .identity
    drawerHost.view.accessibilityElementsHidden = !visible
    view.accessibilityViewIsModal = false
    fullCardConstraints[0].constant = visible ? drawerWidth : 0
    let finish = { [weak self] in
      guard let self, !self.sidebarVisible else { return }
      self.setDrawerAvailable(false)
    }
    guard animated, view.window != nil else {
      view.layoutIfNeeded()
      finish()
      return
    }
    guard !reducedMotion else {
      Motion.reduced.crossDissolve(view, reduceMotion: true) { self.view.layoutIfNeeded() } completion: { _ in finish() }
      return
    }
    let animator = Motion.layout.propertyAnimator(visible ? .enter : .exit, reduceMotion: false)
    animator.addAnimations { self.view.layoutIfNeeded() }
    animator.addCompletion { _ in finish() }
    sidebarAnimator = animator
    animator.startAnimation()
  }
}
