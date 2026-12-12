import SwiftUI
import UIKit

/// A transcript drag starts taking the keys down where it meets the composer,
/// not the keyboard: the keyboard layout guide's dismiss padding is the
/// composer's height. A swipe down on the composer itself puts the keyboard
/// away on its own curve (`ComposerSwipeDown`), which the transcript rides in
/// lock-step; a finger-driven keyboard there would leave the transcript behind.
struct ComposerKeyboardDismissal: UIViewRepresentable {
  var input: () -> UIView?

  func makeUIView(context: Context) -> Padding { Padding() }
  func updateUIView(_ view: Padding, context: Context) {
    view.input = input
    view.setNeedsLayout()
  }
  static func dismantleUIView(_ view: Padding, coordinator: ()) { view.detach() }

  final class Padding: UIView {
    var input: () -> UIView? = { nil }
    private weak var owner: UIView?

    init() {
      super.init(frame: .zero)
      isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      detach()
      owner = window?.rootViewController?.view
      setNeedsLayout()
    }
    override func layoutSubviews() {
      super.layoutSubviews()
      if (input() as? ImagePasteTextView)?.isReachable(ignoringFade: false) == true {
        owner?.keyboardLayoutGuide.keyboardDismissPadding = bounds.height
      }
    }
    func detach() {
      owner?.keyboardLayoutGuide.keyboardDismissPadding = 0
      owner = nil
    }
  }
}
