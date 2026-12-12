import UIKit

/// Where (in the text view) a quick finger tap on the composer's text began,
/// when it began and ended, and the text it landed on.
struct ComposerTextTap {
  let point: CGPoint
  let began: TimeInterval
  let ended: TimeInterval
  let text: String
}

extension ImagePasteTextView {
  /// Whether `point` is on the last line of text in view: the line a finger's
  /// drifting second tap can slip off, onto the controls row below.
  fileprivate func isOnLastVisibleLine(_ point: CGPoint) -> Bool {
    guard let position = closestPosition(to: point) else { return false }
    let caret = caretRect(for: position)
    let lineHeight = Self.lineHeight(of: font ?? .preferredFont(forTextStyle: .body))
    let visibleBottom = bounds.maxY - textContainerInset.bottom
    let lastLine = caretRect(for: endOfDocument)
    return caret.maxY + lineHeight > visibleBottom + 1 || abs(lastLine.midY - caret.midY) < lineHeight / 2
  }

  /// Keeps the recorded tap only while the selection is still the caret
  /// that tap placed (UIKit puts it at the tapped word's edge): typing,
  /// removing an autocomplete chip, or any other move makes it stale.
  func noteSelectionChange() {
    guard let tap = lastTap else { return }
    guard tap.text == text, let caret = selectedTextRange, caret.isEmpty,
          let tapped = closestPosition(to: tap.point) else { return lastTap = nil }
    // Within the tapped word, or across the space beside it.
    let words = [UITextDirection.storage(.backward), .storage(.forward)]
      .compactMap { tokenizer.rangeEnclosingPosition(tapped, with: .word, inDirection: $0) }
    let offsets = ([tapped] + words.flatMap { [$0.start, $0.end] }).map { offset(from: beginningOfDocument, to: $0) }
    let at = offset(from: beginningOfDocument, to: caret.start)
    if let lower = offsets.min(), let upper = offsets.max(), at < lower - 1 || at > upper + 1 { lastTap = nil }
  }

  func noteTextChange() {
    lastTap = nil
  }

  func attachWindowTouchObserver() {
    guard let window else { return windowTouches = nil }
    if let existing = window.gestureRecognizers?.lazy.compactMap({ $0 as? ComposerWindowTouchObserver }).first {
      windowTouches = existing
    } else {
      let observer = ComposerWindowTouchObserver()
      window.addGestureRecognizer(observer)
      windowTouches = observer
    }
  }

  /// A finger's second tap lands a little below its first, onto the row gap
  /// or the model chip's target under the last line. A tap there (the
  /// chip's, or the composer's own) that is that double tap's second half
  /// selects the word under the first tap and reports true, and the tap
  /// does nothing else. It counts only when both taps are fingers, the
  /// first was on the last visible line, and the second began within 0.4 s
  /// of it, about 30 pt across and just below the text. Pointer clicks and
  /// accessibility activation never count. Asked about the first tap's own
  /// touch (the composer's tap sees taps on the text too), it keeps the tap
  /// for the second.
  func takesDoubleTap(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    guard let tap = lastTap, window != nil else { return false }
    if let latest = windowTouches?.latest, latest.time <= tap.began { return false }
    lastTap = nil
    guard tap.text == text, let second = windowTouches?.latest, second.type == .direct,
          second.time > tap.began, second.time - tap.ended < 0.4, now - second.time < 0.6 else { return false }
    let point = convert(second.point, from: nil)
    guard abs(point.x - tap.point.x) <= 30, point.y > bounds.maxY, point.y <= bounds.maxY + 34 else { return false }
    if !isFirstResponder { _ = becomeFirstResponder() }
    guard let position = closestPosition(to: tap.point) else { return true }
    let word = tokenizer.rangeEnclosingPosition(position, with: .word, inDirection: .storage(.backward))
      ?? tokenizer.rangeEnclosingPosition(position, with: .word, inDirection: .storage(.forward))
    if let word { selectedTextRange = word }
    return true
  }
}

/// Notes quick finger taps on the composer's text (`ImagePasteTextView.lastTap`)
/// without ever recognizing, so the text view's own gestures run untouched.
/// Taps on inline controls (autocomplete chips) don't count.
final class ComposerTapObserver: UIGestureRecognizer {
  private var start: (point: CGPoint, time: TimeInterval)?

  override init(target: Any? = nil, action: Selector? = nil) {
    super.init(target: target, action: action)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    guard touches.count == 1, let touch = touches.first, touch.type == .direct, let view else { return state = .failed }
    let point = touch.location(in: view)
    // Text draws over the chips, so the touch's view can be the text's even
    // on a chip: check where it lands too.
    let onControl = sequence(first: touch.view, next: { $0 === view ? nil : $0?.superview })
      .contains { $0 is UIControl }
      || view.subviews.contains { $0 is UIControl && !$0.isHidden && $0.frame.insetBy(dx: -4, dy: -4).contains(point) }
    guard !onControl else { return state = .failed }
    start = (point, touch.timestamp)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    guard let start, let touch = touches.first, let view else { return }
    let point = touch.location(in: view)
    if hypot(point.x - start.point.x, point.y - start.point.y) > 10 { state = .failed }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    if let start, let touch = touches.first, touch.timestamp - start.time < 0.35,
       let textView = view as? ImagePasteTextView, textView.isOnLastVisibleLine(start.point) {
      textView.lastTap = ComposerTextTap(point: start.point, began: start.time, ended: touch.timestamp, text: textView.text)
    }
    state = .failed
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    state = .failed
  }

  override func reset() {
    start = nil
  }

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// Notes where and when the window's latest touch began, and what kind it
/// was, so a control's action can tell a finger's tap from a pointer click
/// or an accessibility activation (`ImagePasteTextView.takesDoubleTap`).
final class ComposerWindowTouchObserver: UIGestureRecognizer {
  private(set) var latest: (point: CGPoint, time: TimeInterval, type: UITouch.TouchType)?

  init() {
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
    requiresExclusiveTouchType = false
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if let touch = touches.first { latest = (touch.location(in: nil), touch.timestamp, touch.type) }
    state = .failed
  }

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
