import Sharing
import SwiftUI
import UniformTypeIdentifiers

/// A multiline text input that keeps UIKit's responder behavior while
/// intercepting image paste before UITextView tries to insert an attachment.
struct ComposerTextInput: UIViewRepresentable {
  /// Resting inset scrolls away with the text, rather than clipping text below
  /// a permanent empty band at the composer's top edge. It puts the first
  /// line's ascenders as far below the glass as the text starts from its
  /// leading edge (`ComposerLayout.expandedTextInset`), about 19.5 pt each.
  static var expandedTopInset: CGFloat { ComposerTunables.expandedTopInset.value }
  @Binding var text: String
  /// Read the reducer's current draft, not the Binding value captured by an
  /// earlier SwiftUI layout transaction. Writes still go through the binding.
  var currentText: (() -> String)? = nil
  /// A typed edit and where it left the caret, sent as one action instead of
  /// writing `text` and reporting the caret apart. Nil writes the binding.
  var onEdit: ((String, ComposerAutocompleteAction.CaretUpdate) -> Void)? = nil
  @Binding var isFocused: Bool
  let expanded: Bool
  var textStyle: UIFont.TextStyle = .body
  var topInset: CGFloat = ComposerTunables.expandedTopInset.defaultValue
  /// How much of `topInset` sits above the first line, inside the field: the
  /// row's expansion frame by frame (`KeyboardDrivenTextInset`). Without it,
  /// all of it while `expanded`, none otherwise.
  var topInsetFraction: CGFloat? = nil
  private var appliedTopInset: CGFloat { topInset * (topInsetFraction ?? (expanded ? 1 : 0)) }
  let onImagePaste: ([NSItemProvider]) -> Void
  /// A paste past `PastedText`'s limits, taken out of the field as a card.
  var onLongTextPaste: ((String) -> Void)? = nil
  var onFileDrop: (([NSItemProvider]) -> Void)? = nil
  var onDismissKeyboard: (() -> Void)? = nil
  var onFocusKeyboard: (() -> Void)? = nil
  var onCommandReturn: (() -> Void)? = nil
  var onNonSendNewline: ((String) -> Void)? = nil
  var onDropTargetedChange: ((Bool) -> Void)? = nil
  /// True while something covering the composer owns it (One Picker open), so
  /// UIKit restoring focus as a sheet leaves can't raise the keyboard over it.
  var refusesFocus: (() -> Bool)? = nil
  var returnKeySends = false
  var sendTransition: ComposerSendTransition? = nil
  var autocompleteBridge: ComposerAutocompleteTextBridge? = nil
  /// Lines before it scrolls; the composer's own six expanded, one collapsed.
  var lineLimit: Int? = nil
  var accessibilityLabel = "Message"
  var focusRequest = 0

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  func makeUIView(context: Context) -> ImagePasteTextView {
    #if DEBUG
    ComposerKeyboardTrace.install()
    #endif
    let view = ImagePasteTextView()
    view.delegate = context.coordinator
    view.backgroundColor = .clear
    view.font = .preferredFont(forTextStyle: textStyle)
    view.adjustsFontForContentSizeCategory = true
    view.textContainerInset = .zero
    view.contentInsetAdjustmentBehavior = .never
    view.textContainer.lineFragmentPadding = 0
    view.applyScrollConfiguration(overflows: false)
    view.returnKeyType = returnKeySends ? .send : .default
    view.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ImagePasteTextView.acceptedPasteTypes)
    view.textDropDelegate = view
    view.isAccessibilityElement = true
    view.accessibilityLabel = accessibilityLabel
    view.imagePasteHandler = onImagePaste
    view.longTextPasteHandler = onLongTextPaste
    view.fileDropHandler = onFileDrop
    view.dismissKeyboardHandler = onDismissKeyboard
    view.focusKeyboardHandler = onFocusKeyboard
    view.commandReturnHandler = onCommandReturn
    view.nonSendNewlineHandler = onNonSendNewline
    view.dropTargetedHandler = onDropTargetedChange
    view.autocompleteBridge = autocompleteBridge
    sendTransition?.input = view
    view.textContainerInset.top = appliedTopInset
    autocompleteBridge?.sync(in: view)
    return view
  }

  func updateUIView(_ view: ImagePasteTextView, context: Context) {
    context.coordinator.reduceMotion = context.environment.accessibilityReduceMotion
    configure(view, coordinator: context.coordinator, animatesHeight: context.transaction.animation != nil)
  }

  /// `animatesHeight`: the update rides an animation (a send's clear), so a
  /// new text's height change is held like a typed line's.
  func configure(_ view: ImagePasteTextView, coordinator: Coordinator, animatesHeight: Bool = false) {
    coordinator.parent = self
    view.imagePasteHandler = onImagePaste
    view.longTextPasteHandler = onLongTextPaste
    view.fileDropHandler = onFileDrop
    view.dismissKeyboardHandler = onDismissKeyboard
    view.focusKeyboardHandler = onFocusKeyboard
    view.commandReturnHandler = onCommandReturn
    view.nonSendNewlineHandler = onNonSendNewline
    view.dropTargetedHandler = onDropTargetedChange
    view.autocompleteBridge = autocompleteBridge
    sendTransition?.input = view
    if view.accessibilityLabel != accessibilityLabel { view.accessibilityLabel = accessibilityLabel }
    syncMeasuredState(of: view, animatesHeight: animatesHeight)
    autocompleteBridge?.sync(in: view)
    if isFocused != view.isFirstResponder {
      // Changing the responder inside a view update makes UIKit ask the
      // hosting view about focus, which re-enters this update: SwiftUI
      // reports a graph cycle and the main thread stalls. Settle it after.
      DispatchQueue.main.async { [weak view, coordinator] in
        guard let view, view.window != nil else { return }
        let wantsFocus = coordinator.parent.isFocused
        // Never under something that takes its touches (the open drawer,
        // Settings over the session): the keyboard would rise over it.
        if wantsFocus, !view.isFirstResponder, view.isReachable { view.becomeFirstResponder() }
        if !wantsFocus, view.isFirstResponder { view.resignFirstResponder() }
      }
    }
    // SwiftUI measures the field again only when what it measured changed
    // (new text, the inset, the line cap): a keystroke within a line, or an
    // update that changed none of it, leaves its layout alone.
    if let measured = view.measuredFit {
      let fitted = fittedHeight(width: measured.width, uiView: view)
      if abs(fitted.height - measured.height) > 0.5 || fitted.overflows != measured.overflows {
        view.invalidateIntrinsicContentSize()
      }
    } else {
      view.invalidateIntrinsicContentSize()
    }
  }

  static func dismantleUIView(_ uiView: ImagePasteTextView, coordinator: Coordinator) {
    uiView.resignFirstResponder()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePasteTextView, context: Context) -> CGSize? {
    guard let width = proposal.width else { return nil }
    return measureSize(width: width, uiView: uiView, animatesHeight: context.transaction.animation != nil)
  }

  func measureSize(width: CGFloat, uiView: ImagePasteTextView, animatesHeight: Bool = false) -> CGSize {
    syncMeasuredState(of: uiView, animatesHeight: animatesHeight)
    let fitted = fittedHeight(width: width, uiView: uiView)
    // Past the cap the view must scroll, or the overflow is simply clipped.
    uiView.applyScrollConfiguration(overflows: fitted.overflows)
    uiView.noteMeasured(width: width, height: fitted.height, overflows: fitted.overflows)
    return .init(width: width, height: fitted.height)
  }

  /// The field's height for its text at `width`: one line at least, capped
  /// at `lineLimit` lines, past which it scrolls.
  func fittedHeight(width: CGFloat, uiView: ImagePasteTextView) -> (height: CGFloat, overflows: Bool) {
    let measured = uiView.sizeThatFits(.init(width: width, height: .greatestFiniteMagnitude))
    let lineHeight = ImagePasteTextView.lineHeight(of: uiView.font ?? UIFont.preferredFont(forTextStyle: textStyle))
    let lines = CGFloat(lineLimit ?? (expanded ? 6 : 1))
    let insets = appliedTopInset + uiView.textContainerInset.bottom
    let cap = ceil(lineHeight * lines + insets)
    return (min(max(lineHeight + insets, measured.height), cap), measured.height > cap + 0.5)
  }

  /// Programmatic text (a send's clear, dictation, a restored draft, Share or
  /// Quote) changes the height on the same path as a typed line: under an
  /// animated update (`animatesHeight`) the text is held while the frame
  /// moves (`ImagePasteTextView.beginLineGrowth`); otherwise it lands at once.
  func syncMeasuredState(of view: ImagePasteTextView, animatesHeight: Bool = false) {
    let preferredFont = UIFont.preferredFont(forTextStyle: textStyle)
    if view.font != preferredFont { view.font = preferredFont }
    let targetReturnKeyType: UIReturnKeyType = returnKeySends ? .send : .default
    if view.returnKeyType != targetReturnKeyType {
      view.returnKeyType = targetReturnKeyType
      if view.isFirstResponder { view.reloadInputViews() }
    }
    let targetTopInset = appliedTopInset
    if view.textContainerInset.top != targetTopInset {
      view.textContainerInset.top = targetTopInset
    }
    // Layout can re-enter while the delegate is measuring a line change,
    // before it has published the edit. UIKit owns the text in that interval.
    guard !view.isPublishingText else { return }
    let text = currentText?() ?? text
    let requestedEnd = view.textFocusRequest != focusRequest
    view.textFocusRequest = focusRequest
    if view.text != text {
      let selection = view.selectedRange
      let preserveSelection = view.isFirstResponder && !requestedEnd
      // A composition still open (an IME's marked text, or keyboard
      // dictation listening) must finish before the text changes under it
      // (a send's clear), or it lands in a stale range.
      view.finishCompositionIfNeeded()
      // Programmatic updates (dictation, a restored draft, Share/Quote) follow
      // the newest text; typing already keeps the caret visible on its own.
      // Synced before `sizeThatFits` measures so the first frame of an expand
      // or quote animates toward the new text's height instead of measuring
      // stale text and jumping a frame later.
      autocompleteBridge?.beginProgrammaticTextUpdate()
      defer { autocompleteBridge?.endProgrammaticTextUpdate() }
      view.text = text
      autocompleteBridge?.applyTextStyling(in: view)
      let nsLength = (text as NSString).length
      if let bridge = autocompleteBridge,
         !requestedEnd,
         bridge.isEnabled,
         bridge.caretUTF16Offset.map({ $0 >= 0 && $0 <= nsLength }) ?? true {
        // Autocomplete normalizes an intentional end position to nil.
        // It must not fall through to preserving the pre-insertion selection.
        let caret = bridge.caretUTF16Offset ?? nsLength
        bridge.syncLastSentCaretOffset()
        view.selectedRange = NSRange(location: caret, length: 0)
        view.pinsToEnd = caret == nsLength
      } else if preserveSelection {
        let start = min(selection.location, nsLength)
        view.selectedRange = NSRange(location: start, length: min(selection.length, nsLength - start))
        view.pinsToEnd = false
      } else {
        view.selectedRange = NSRange(location: nsLength, length: 0)
        view.pinsToEnd = true
      }
      view.invalidateTailLayout()
      view.setNeedsLayout()
      if animatesHeight, view.bounds.width > 0 {
        view.beginLineGrowth(toward: fittedHeight(width: view.bounds.width, uiView: view).height)
      }
    }
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    var parent: ComposerTextInput
    var reduceMotion = false

    init(parent: ComposerTextInput) { self.parent = parent }

    func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
      (textView as? ImagePasteTextView)?.isSuppressingFocusAfterSwipe != true && parent.refusesFocus?() != true
    }
    func textViewDidBeginEditing(_ textView: UITextView) {
      guard !parent.isFocused, (textView as? ImagePasteTextView)?.isFinishingComposition != true else { return }
      withAnimation(DockedKeyboard.focusAnimation) {
        parent.isFocused = true
      }
    }
    func textViewDidEndEditing(_ textView: UITextView) {
      guard parent.isFocused, (textView as? ImagePasteTextView)?.isFinishingComposition != true else { return }
      withAnimation(DockedKeyboard.focusAnimation) {
        parent.isFocused = false
      }
    }
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
      // A hardware keyboard must not type (or send) into the composer the
      // open drawer covers while it holds the keyboard (`DrawerKeyboardHold`).
      guard !DrawerKeyboardHold.isHeld(textView) else { return false }
      if let bridge = parent.autocompleteBridge, !bridge.shouldChangeText(in: textView, range: range, replacementText: text) {
        return false
      }
#if PERF
      PerfFrameLatency.begin("keystroke")
#endif
      return true
    }
    func textViewDidChange(_ textView: UITextView) {
      (textView as? ImagePasteTextView)?.noteTextChange()
      // A composition's last words, committed while a programmatic change
      // finishes it, belong to the text that change replaces.
      guard (textView as? ImagePasteTextView)?.isFinishingComposition != true else { return }
      let view = textView as? ImagePasteTextView
      view?.isPublishingText = true
      defer { view?.isPublishingText = false }
      let editedText = textView.text ?? ""
      var lineGrowth: Animation?
      // A reader's own edit owns the caret; drop any pending follow-the-end.
      if let view = textView as? ImagePasteTextView {
        view.pinsToEnd = false
        view.followsCaret = true
        view.invalidateTailLayout()
        view.setNeedsLayout()
        view.notifyNonSendNewlineIfNeeded(previousText: parent.text)
        lineGrowth = lineGrowthAnimation(for: view)
      }
      if let onEdit = parent.onEdit {
        let caret = parent.autocompleteBridge?.caretUpdateAfterEdit(in: textView) ?? .unchanged
        if let lineGrowth {
          withAnimation(lineGrowth) { onEdit(editedText, caret) }
        } else {
          onEdit(editedText, caret)
        }
      } else {
        if let lineGrowth {
          withAnimation(lineGrowth) { parent.text = editedText }
        } else {
          parent.text = editedText
        }
        parent.autocompleteBridge?.notifyCaretAfterEditIfNeeded(in: textView)
      }
      parent.autocompleteBridge?.sync(in: textView)
    }
    /// A typed line's growth or shrink rides `ComposerTunables.lineGrowth`
    /// (SwiftUI's spring retargets with its velocity on the next keystroke),
    /// with the text held to the field's bottom meanwhile, so the caret's
    /// line stays where it is. Reduce Motion takes the height at once, and a
    /// Return that sends never animates the line it would add.
    private func lineGrowthAnimation(for view: ImagePasteTextView) -> Animation? {
      // Holding the text (`contentOffset`) mid-composition commits an IME's
      // marked text where the line wraps (#190): a composing line lands at once.
      guard !reduceMotion, view.bounds.width > 0, view.markedTextRange == nil,
            !(parent.returnKeySends && view.text == parent.text + "\n") else { return nil }
      let target = parent.fittedHeight(width: view.bounds.width, uiView: view).height
      return view.beginLineGrowth(toward: target) ? ComposerTunables.lineGrowth.animation : nil
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
      (textView as? ImagePasteTextView)?.noteSelectionChange()
      // Moving the caret off the end is reading or editing earlier text.
      guard textView.isFirstResponder else { return }
      parent.autocompleteBridge?.selectionDidChange(in: textView, committedText: parent.text)
      guard let view = textView as? ImagePasteTextView,
            view.selectedRange != NSRange(location: (view.text as NSString).length, length: 0) else { return }
      view.pinsToEnd = false
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      if let view = scrollView as? ImagePasteTextView {
        view.pinsToEnd = false
        view.followsCaret = false
      }
    }

  }
}

private final class ComposerSwipeDownDelegate: NSObject, UIGestureRecognizerDelegate {
  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    !(otherGestureRecognizer is DirectionalPanGestureRecognizer || otherGestureRecognizer is BackPanGestureRecognizer)
  }
}

private final class ComposerSwipePanRecognizer: UIPanGestureRecognizer {
  private var touchDownTime: TimeInterval?
  private var touchDownPoint: CGPoint?
  private weak var trackedTouch: UITouch?
  private(set) var yieldedToHold = false
  /// Whether the text view owns this touch (`ComposerSwipeDown.textOwnsDrag`):
  /// nil until the finger first moves, then true for good once it does.
  private var textOwnership: Bool?
  private var startsOnSelection = false

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .possible, touchDownTime == nil, let touch = touches.first {
      touchDownTime = touch.timestamp
      touchDownPoint = touch.location(in: nil)
      trackedTouch = touch
      yieldedToHold = false
      let textView = view as? ImagePasteTextView
      startsOnSelection = textView?.selectionClaims(touch.location(in: textView)) == true
      textOwnership = startsOnSelection ? true : nil
      textView?.noteSwipeTouchDown()
    }
    super.touchesBegan(touches, with: event)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    if !yieldedToHold, let touch = touches.first {
      let heldFor = touchDownTime.map { max(0, touch.timestamp - $0) } ?? 0
      if BackSwipeRules.yieldsToHold(heldFor: heldFor, holdBegan: BackSwipeRules.hasBegunHold(touch, except: self)) {
        yieldedToHold = true
      }
    }
    if let touch = touches.first, textOwnership != true {
      let moved = touchDownPoint.map { hypot(touch.location(in: nil).x - $0.x, touch.location(in: nil).y - $0.y) } ?? 0
      if textOwnership == nil, moved >= BackSwipeRules.decisionDistance {
        textOwnership = decideTextOwnership(heldFor: touch.timestamp - (touchDownTime ?? touch.timestamp))
      } else if textOwnership == false, textGestureBegan(touch) {
        textOwnership = true
      }
    }
    super.touchesMoved(touches, with: event)
  }

  /// Whether the text view owns the touch. Asked before this recognizer has
  /// seen the move (another gesture's callback in the same event), it
  /// decides from the hold so far.
  func yieldsToText() -> Bool {
    if let textOwnership { return textOwnership }
    guard let touchDownTime else { return false }
    let owns = decideTextOwnership(heldFor: ProcessInfo.processInfo.systemUptime - touchDownTime)
    textOwnership = owns
    return owns
  }

  private func decideTextOwnership(heldFor: TimeInterval) -> Bool {
    let touch = trackedTouch
    return ComposerSwipeDown.textOwnsDrag(
      startsOnSelection: startsOnSelection,
      heldFor: max(0, heldFor),
      holdBegan: touch.map { BackSwipeRules.hasBegunHold($0, except: self) } ?? false,
      textGestureBegan: touch.map(textGestureBegan) ?? false
    )
  }

  /// One of the text view's own gestures (a selection handle, the loupe, a
  /// double-tap drag) is acting on `touch`. Its scrolling isn't one: a long
  /// draft scrolls before it dismisses (`isScrollingUp`).
  private func textGestureBegan(_ touch: UITouch) -> Bool {
    guard let textView = view as? UITextView else { return false }
    return (touch.gestureRecognizers ?? []).contains { recognizer in
      guard recognizer !== self, recognizer !== textView.panGestureRecognizer, recognizer !== textView.pinchGestureRecognizer,
            recognizer.state == .began || recognizer.state == .changed,
            let owner = recognizer.view else { return false }
      return owner.isDescendant(of: textView)
    }
  }

  override func reset() {
    super.reset()
    touchDownTime = nil
    touchDownPoint = nil
    trackedTouch = nil
    yieldedToHold = false
    textOwnership = nil
    startsOnSelection = false
  }
}

final class ImagePasteTextView: UITextView, UITextDropDelegate {
  var imagePasteHandler: (([NSItemProvider]) -> Void)?
  var longTextPasteHandler: ((String) -> Void)?
  var fileDropHandler: (([NSItemProvider]) -> Void)?
  var dismissKeyboardHandler: (() -> Void)?
  var focusKeyboardHandler: (() -> Void)?
  var commandReturnHandler: (() -> Void)?
  var nonSendNewlineHandler: ((String) -> Void)?
  var dropTargetedHandler: ((Bool) -> Void)?
  private var isPerformingNonSendEdit = false
  private var didNotifyNonSendNewline = false
  weak var autocompleteBridge: ComposerAutocompleteTextBridge?
  fileprivate var isPublishingText = false
  fileprivate var textFocusRequest = 0
  /// What paste and drop take: images, text, files, and anything dragged
  /// out of the transcript.
  static let acceptedPasteTypes = [
    UTType.image.identifier,
    UTType.text.identifier,
    UTType.fileURL.identifier,
    UTType.data.identifier,
    UTType.item.identifier,
  ]
  /// Set after a programmatic text change: layouts keep the end in view
  /// while the composer grows to its cap and the keyboard rises (a whole
  /// draft lands at once on dictation's Stop), until the reader drags,
  /// moves the caret, or types.
  var pinsToEnd = false
  /// The height a typed line's growth or shrink is taking the field to
  /// (`beginLineGrowth`). Until it lands, the text holds to the field's
  /// bottom: the caret's line stays put while the glass's top moves, and the
  /// line coming or going passes under that edge.
  var lineGrowthHeight: CGFloat?
  /// The height `ComposerTextInput.measureSize` last gave the layout.
  var measuredHeight: CGFloat? { measuredFit?.height }
  /// What `ComposerTextInput.measureSize` last gave the layout, at which width.
  private(set) var measuredFit: (width: CGFloat, height: CGFloat, overflows: Bool)?

  nonisolated static func lineHeight(of font: UIFont) -> CGFloat {
    ceil(font.lineHeight + max(0, font.leading))
  }

  /// Holds the text while an animation takes the field from its laid-out
  /// height to `target`. False when there's nothing to hold: no window or
  /// width yet, not measured yet, or no change.
  @discardableResult
  func beginLineGrowth(toward target: CGFloat) -> Bool {
    guard window != nil, bounds.width > 0, let measuredHeight, abs(target - measuredHeight) > 0.5 else { return false }
    lineGrowthHeight = target
    return true
  }

  /// The animation a send's clear shrinks the field on: a critical spring
  /// quicker than the list's arrival glide (`ComposerTunables.sendShrinkSpeed`
  /// × `BottomSpring.arrivalOmega`; SwiftUI's duration is 2π / ω). Both start in the send's update, and the
  /// glide aims at the bottom the composer leaves, so the composer must land
  /// first: a slower tail would let the glide land and then pull the bubble
  /// back down after it. None under Reduce Motion, where it takes one line at
  /// once, or when it's one line.
  func sendShrinkAnimation(reduceMotion: Bool) -> Animation? {
    guard !reduceMotion, let measuredHeight, let font else { return nil }
    let oneLine = Self.lineHeight(of: font) + textContainerInset.top + textContainerInset.bottom
    guard measuredHeight - oneLine > 0.5 else { return nil }
    return .spring(duration: 2 * .pi / Self.sendShrinkOmega, bounce: 0)
  }

  /// At the default 1.25, up to three frames' lag behind the glide still lands first.
  static var sendShrinkOmega: Double { BottomSpring.arrivalOmega * ComposerTunables.sendShrinkSpeed.value }

  func noteMeasured(width: CGFloat, height: CGFloat, overflows: Bool) {
    measuredFit = (width, height, overflows)
    // Another change (expanding, the top inset) took the height elsewhere.
    if let target = lineGrowthHeight, abs(target - height) > 0.5 { endLineGrowth() }
  }

  private func endLineGrowth() {
    lineGrowthHeight = nil
    guard !isScrollEnabled else { return }
    let top = CGPoint(x: contentOffset.x, y: -adjustedContentInset.top)
    if abs(contentOffset.y - top.y) > 0.5 { setContentOffset(top, animated: false) }
  }

  /// Holds a line's growth to the field's bottom, frame by frame. A field
  /// still shorter than its text clips its top, so the hold never lifts the
  /// caret's line nearer that edge than it rests (an edit near the start of
  /// an earlier line wrapping a word): the lines below pass under the bottom
  /// edge instead.
  private func holdLineGrowth() {
    guard let target = lineGrowthHeight, markedTextRange == nil else { return }
    guard !isScrollEnabled, !isTracking, abs(bounds.height - target) > 0.5 else { return endLineGrowth() }
    let top = -adjustedContentInset.top
    var y = target - bounds.height + top
    if y > top, let end = selectedTextRange?.end, let font {
      // The caret overhangs its line, so its line is found from its centre;
      // a degenerate rect (no layout yet) leaves the bottom hold alone.
      let caret = caretRect(for: end), line = Self.lineHeight(of: font)
      if caret.midY.isFinite, caret.height >= line / 2 {
        y = max(top, min(y, caret.midY - line / 2 - textContainerInset.top))
      }
    }
    if abs(contentOffset.y - y) > 0.5 { setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false) }
  }
  /// Set on a user edit so the layout pass that enables scrolling when the
  /// draft first crosses the cap still brings the caret into view.
  var followsCaret = false
  /// True when a pan began while multi-line text was scrolled below the top,
  /// so pulling down scrolls the text back to the top instead of dismissing.
  private(set) var isScrollingUp = false
  /// True when a pan began while multi-line text was scrolled above the end,
  /// so pulling up scrolls the text toward the end instead of focusing.
  private(set) var isScrollingDown = false
  /// Prevents UIKit's touch-up handling from immediately re-focusing the text
  /// view at the end of a swipe-down that just dismissed the keyboard.
  private(set) var isSuppressingFocusAfterSwipe = false
  /// Set while `finishCompositionIfNeeded` commits a composition, so the
  /// delegate ignores the focus changes and the words it commits.
  private(set) var isFinishingComposition = false

  /// A composition still open when the text changes in code (a send's clear)
  /// lands in a range recorded against the old, longer text: an IME's marked
  /// text, or keyboard dictation, which finalizes on the next touch and makes
  /// UIKit throw `NSRangeException` from `insertDictationResult` (#186).
  /// Committing it now (and handing the keyboard back to end dictation)
  /// settles it while that range is still valid.
  func finishCompositionIfNeeded() {
    guard isFirstResponder, !isFinishingComposition else { return }
    let dictating = textInputMode?.primaryLanguage == "dictation"
    guard dictating || markedTextRange != nil else { return }
    isFinishingComposition = true
    defer { isFinishingComposition = false }
    // Commits the open composition where it is, while its range is valid.
    unmarkText()
    guard dictating else { return }
    UIView.performWithoutAnimation {
      _ = resignFirstResponder()
      _ = becomeFirstResponder()
    }
  }
  /// Prevents simultaneous composer gestures from firing a second focus request
  /// during the same upward swipe.
  private(set) var isFocusingFromSwipe = false
  private var swipeBeganFocused = false
  private weak var swipePanRecognizer: ComposerSwipePanRecognizer?
  var isSwipeYieldedToHold: Bool { swipePanRecognizer?.yieldedToHold == true }
  /// The touch on the text is selecting (`ComposerSwipeDown.textOwnsDrag`):
  /// no swipe on the composer acts on it.
  var isSwipeYieldedToText: Bool { swipePanRecognizer?.yieldsToText() == true }

  /// Whether `point` (in this view) is on or near the selection being made.
  func selectionClaims(_ point: CGPoint) -> Bool {
    guard isFirstResponder, let range = selectedTextRange, !range.isEmpty else { return false }
    return ComposerSwipeDown.selectionClaims(point, selectionRects: selectionRects(for: range).map(\.rect))
  }
  private let swipeDownDelegate = ComposerSwipeDownDelegate()
  private struct TailLayoutSignature: Equatable {
    var textLength: Int
    var width: CGFloat
    var topInset: CGFloat
  }
  private var lastTailLayoutSignature: TailLayoutSignature?
  private var cachedTailHeight: CGFloat = 0

  func invalidateTailLayout() {
    lastTailLayoutSignature = nil
    cachedTailHeight = 0
  }

  override init(frame: CGRect, textContainer: NSTextContainer?) {
    super.init(frame: frame, textContainer: textContainer)
    scrollsToTop = false
    applyScrollConfiguration(overflows: false)
    let pan = ComposerSwipePanRecognizer(target: self, action: #selector(handleSwipeDownPan(_:)))
    pan.cancelsTouchesInView = false
    pan.delaysTouchesBegan = false
    pan.delaysTouchesEnded = false
    pan.delegate = swipeDownDelegate
    addGestureRecognizer(pan)
    swipePanRecognizer = pan
    addGestureRecognizer(ComposerTapObserver())
  }

  /// The last quick finger tap on the text's last visible line
  /// (`ComposerDoubleTap.swift`).
  var lastTap: ComposerTextTap?
  weak var windowTouches: ComposerWindowTouchObserver?

  override func didMoveToWindow() {
    super.didMoveToWindow()
    lastTap = nil
    attachWindowTouchObserver()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func applyScrollConfiguration(overflows: Bool) {
    let enabledChanged = isScrollEnabled != overflows
    if enabledChanged { isScrollEnabled = overflows }
    if bounces != overflows { bounces = overflows }
    if alwaysBounceVertical { alwaysBounceVertical = false }
    if showsVerticalScrollIndicator != overflows { showsVerticalScrollIndicator = overflows }
    if !overflows {
      followsCaret = false
      let top = CGPoint(x: contentOffset.x, y: -adjustedContentInset.top)
      if lineGrowthHeight == nil, abs(contentOffset.y - top.y) > 0.5 {
        setContentOffset(top, animated: false)
      }
    } else if enabledChanged || followsCaret || pinsToEnd {
      setNeedsLayout()
    }
  }

  fileprivate func noteSwipeTouchDown() {
    isSuppressingFocusAfterSwipe = false
    isFocusingFromSwipe = false
    swipeBeganFocused = isFirstResponder
    isScrollingUp = isScrollEnabled && contentOffset.y > -adjustedContentInset.top + 0.5
    let bottom = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
    isScrollingDown = isScrollEnabled && contentOffset.y < bottom - 0.5
  }

  @objc private func handleSwipeDownPan(_ recognizer: UIPanGestureRecognizer) {
    let yieldedToHold = (recognizer as? ComposerSwipePanRecognizer)?.yieldedToHold == true
    let yieldedToText = (recognizer as? ComposerSwipePanRecognizer)?.yieldsToText() == true
    switch recognizer.state {
    case .began:
      if isScrollEnabled, contentOffset.y > -adjustedContentInset.top + 0.5 {
        isScrollingUp = true
      }
      let bottom = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
      if isScrollEnabled, contentOffset.y < bottom - 0.5 {
        isScrollingDown = true
      }
    case .changed:
      let translation = recognizer.translation(in: self)
      let velocity = recognizer.velocity(in: self)
      let translationSize = CGSize(width: translation.x, height: translation.y)
      let predictedSize = CGSize(width: translation.x + velocity.x * 0.15, height: translation.y + velocity.y * 0.15)
      if swipeBeganFocused {
        guard ComposerSwipeDown.shouldDismissKeyboard(
          translation: translationSize,
          predictedEndTranslation: predictedSize,
          isFocused: isFirstResponder || isSuppressingFocusAfterSwipe,
          isHoldingMic: yieldedToText,
          isScrollingUp: isScrollingUp
        ) else { return }
        isSuppressingFocusAfterSwipe = true
        dismissKeyboard()
      } else if !isFocusingFromSwipe {
        guard ComposerSwipeDown.shouldFocusKeyboard(
          translation: translationSize,
          predictedEndTranslation: predictedSize,
          velocityY: velocity.y,
          isFocused: isFirstResponder,
          isHoldingMic: yieldedToHold || yieldedToText,
          isScrollingDown: isScrollingDown
        ) else { return }
        focusKeyboard()
      }
    case .ended, .cancelled, .failed:
      let translation = recognizer.translation(in: self)
      let velocity = recognizer.velocity(in: self)
      let translationSize = CGSize(width: translation.x, height: translation.y)
      let predictedSize = CGSize(width: translation.x + velocity.x * 0.15, height: translation.y + velocity.y * 0.15)
      if swipeBeganFocused {
        if isSuppressingFocusAfterSwipe || ComposerSwipeDown.shouldDismissKeyboard(
          translation: translationSize,
          predictedEndTranslation: predictedSize,
          isFocused: isFirstResponder,
          isHoldingMic: yieldedToText,
          isScrollingUp: isScrollingUp
        ) {
          isSuppressingFocusAfterSwipe = true
          dismissKeyboard()
          DispatchQueue.main.async { [weak self] in
            self?.isSuppressingFocusAfterSwipe = false
          }
        }
      } else if recognizer.state == .ended, !isFocusingFromSwipe, ComposerSwipeDown.shouldFocusKeyboard(
        translation: translationSize,
        predictedEndTranslation: predictedSize,
        velocityY: velocity.y,
        isFocused: isFirstResponder,
        isHoldingMic: yieldedToHold || yieldedToText,
        isScrollingDown: isScrollingDown
      ) {
        focusKeyboard()
      }
      DispatchQueue.main.async { [weak self] in
        self?.isFocusingFromSwipe = false
        self?.isScrollingUp = false
        self?.isScrollingDown = false
      }
    default:
      break
    }
  }

  func dismissKeyboard() {
    dismissKeyboardHandler?()
    if isFirstResponder { resignFirstResponder() }
  }

  func markFocusingFromSwipe() {
    isFocusingFromSwipe = true
    DispatchQueue.main.async { [weak self] in
      self?.isFocusingFromSwipe = false
    }
  }

  func focusKeyboard() {
    guard !isFocusingFromSwipe else { return }
    focusKeyboardHandler?()
    markFocusingFromSwipe()
  }

  /// On iOS 26, measuring a TextKit 2 view drops its layout. The next viewport
  /// layout then places the text from estimates (the RequestBar unfolding
  /// after dictation put it 88 pt low, its last lines past the end this view
  /// pins to, out of sight). Lay a short draft out again right away.
  ///
  /// The text, its width and its styling decide the answer, so it's kept:
  /// one keystroke asks several times (the line growth, the layout's size
  /// and placement, the tail), and only the first runs TextKit.
  override func sizeThatFits(_ size: CGSize) -> CGSize {
    let key = FitKey(
      text: text ?? "", size: size, insets: textContainerInset, font: font,
      padding: textContainer.lineFragmentPadding, styling: autocompleteBridge?.stylingGeneration ?? 0
    )
    if let fit, fit.key == key { return fit.size }
    #if DEBUG
    ComposerTextPerfProbe.count(&ComposerTextPerfProbe.measurements)
    #endif
    let fitted = super.sizeThatFits(size)
    if let textLayoutManager, (text as NSString).length <= 4_000 {
      textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
    }
    fit = (key, fitted)
    return fitted
  }

  private struct FitKey: Equatable {
    var text: String
    var size: CGSize
    var insets: UIEdgeInsets
    var font: UIFont?
    var padding: CGFloat
    var styling: Int
  }

  private var fit: (key: FitKey, size: CGSize)?

  private func ensureTailLayoutIfNeeded(textLength: Int) {
    let signature = TailLayoutSignature(
      textLength: textLength,
      width: bounds.width,
      topInset: textContainerInset.top
    )
    if lastTailLayoutSignature != signature {
      lastTailLayoutSignature = signature
      if let textLayoutManager, textLength > 4_000 {
        let targetSpan = max(bounds.height * 2, 160)
        var coveredHeight: CGFloat = 0
        textLayoutManager.enumerateTextLayoutFragments(
          from: textLayoutManager.documentRange.endLocation,
          options: [.reverse, .ensuresLayout]
        ) { fragment in
          coveredHeight += fragment.layoutFragmentFrame.height
          return coveredHeight < targetSpan
        }
        let usageHeight = ceil(
          textLayoutManager.usageBoundsForTextContainer.maxY + textContainerInset.top + textContainerInset.bottom
        )
        cachedTailHeight = max(contentSize.height, usageHeight)
      } else {
        cachedTailHeight = sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
      }
    }
    if cachedTailHeight > 0, abs(contentSize.height - cachedTailHeight) > 0.5 {
      contentSize.height = cachedTailHeight
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    holdLineGrowth()
    autocompleteBridge?.layoutChips(in: self)
    guard isScrollEnabled, bounds.height > 0 else { return }
    var didMoveOffset = false
    if pinsToEnd || followsCaret {
      let textLength = (text as NSString?)?.length ?? 0
      ensureTailLayoutIfNeeded(textLength: textLength)
      let bottom = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
      if pinsToEnd {
        if abs(contentOffset.y - bottom) > 0.5 {
          setContentOffset(CGPoint(x: contentOffset.x, y: bottom), animated: false)
          didMoveOffset = true
        }
      } else {
        followsCaret = false
        if selectedRange == NSRange(location: textLength, length: 0) {
          if abs(contentOffset.y - bottom) > 0.5 {
            setContentOffset(CGPoint(x: contentOffset.x, y: bottom), animated: false)
            didMoveOffset = true
          }
        } else if let end = selectedTextRange?.end {
          let caret = caretRect(for: end)
          if !caret.isNull, !caret.isInfinite {
            let target = caret.insetBy(dx: 0, dy: -2)
            let previousOffset = contentOffset.y
            scrollRectToVisible(target, animated: false)
            let visibleTop = contentOffset.y + adjustedContentInset.top
            let visibleBottom = contentOffset.y + bounds.height - adjustedContentInset.bottom
            if target.maxY > visibleBottom {
              let y = min(bottom, target.maxY - (bounds.height - adjustedContentInset.bottom))
              setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
            } else if target.minY < visibleTop {
              let y = max(-adjustedContentInset.top, target.minY - adjustedContentInset.top)
              setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
            }
            if abs(contentOffset.y - previousOffset) > 0.5 {
              didMoveOffset = true
            }
          }
        }
      }
    }
    let bottom = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
    if !isTracking, !isDragging, !isDecelerating, contentOffset.y > bottom + 0.5 {
      setContentOffset(CGPoint(x: contentOffset.x, y: bottom), animated: false)
      didMoveOffset = true
    }
    if didMoveOffset {
      let savedContentHeight = contentSize.height
      let savedOffset = contentOffset
      super.layoutSubviews()
      if abs(contentSize.height - savedContentHeight) > 0.5 {
        contentSize.height = savedContentHeight
      }
      if abs(contentOffset.y - savedOffset.y) > 0.5 {
        setContentOffset(savedOffset, animated: false)
      }
      autocompleteBridge?.layoutChips(in: self)
    }
  }

  override var keyCommands: [UIKeyCommand]? {
    guard !DrawerKeyboardHold.isHeld(self) else { return nil }
    let commandReturn = UIKeyCommand(
      input: "\r",
      modifierFlags: .command,
      action: #selector(handleCommandReturn(_:))
    )
    commandReturn.wantsPriorityOverSystemBehavior = true
    let shiftReturn = UIKeyCommand(
      input: "\r",
      modifierFlags: .shift,
      action: #selector(handleShiftReturn(_:))
    )
    shiftReturn.wantsPriorityOverSystemBehavior = true
    let base = [commandReturn, shiftReturn]
    let extra = autocompleteBridge?.keyCommands ?? []
    return extra.isEmpty ? base : extra + base
  }

  @objc func handleCommandReturn(_ sender: Any?) {
    guard !DrawerKeyboardHold.isHeld(self) else { return }
    commandReturnHandler?()
  }

  @objc func handleShiftReturn(_ sender: Any?) {
    guard !DrawerKeyboardHold.isHeld(self) else { return }
    performNonSendEdit {
      insertText("\n")
    }
  }

  func notifyNonSendNewlineIfNeeded(previousText: String) {
    guard isPerformingNonSendEdit, !didNotifyNonSendNewline, (text ?? "") == previousText + "\n" else { return }
    didNotifyNonSendNewline = true
    nonSendNewlineHandler?(text ?? "")
  }

  func performNonSendEdit(_ edit: () -> Void) {
    let before = text ?? ""
    isPerformingNonSendEdit = true
    didNotifyNonSendNewline = false
    edit()
    isPerformingNonSendEdit = false
    if !didNotifyNonSendNewline, (text ?? "") == before + "\n" {
      nonSendNewlineHandler?(text ?? "")
    }
  }

  func pasteText(_ text: String) {
    guard !DrawerKeyboardHold.isHeld(self) else { return }
    if PastedText.isLong(text), let handler = longTextPasteHandler {
      handler(text)
    } else {
      performNonSendEdit {
        insertText(text)
      }
    }
  }

  @objc func autocompleteMoveUp() {
    autocompleteBridge?.onMoveHighlight?(-1)
  }

  @objc func autocompleteMoveDown() {
    autocompleteBridge?.onMoveHighlight?(1)
  }

  @objc func autocompleteDismiss() {
    autocompleteBridge?.onDismiss?()
  }

  @objc func autocompleteConfirm() {
    autocompleteBridge?.onConfirmSelection?()
  }
  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    // Under the drawer no edit reaches the composer: cut and undo don't ask
    // `shouldChangeTextIn`. Resigning still does: Settings sends it to the
    // first responder, and refusing it here passed it up the chain, so the
    // keyboard stayed up over Settings (OC-342).
    guard !DrawerKeyboardHold.isHeld(self) || action == #selector(resignFirstResponder) else { return false }
    // `hasImages` answers without reading the pasteboard: reading its items
    // here (UIKit asks for every edit menu and key command) raised the system
    // "Allow Paste" alert while the reader was only typing or tapping Send.
    if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
    return super.canPerformAction(action, withSender: sender)
  }

  override func paste(_ sender: Any?) {
    // Cmd-V from a hardware keyboard under the open drawer.
    guard !DrawerKeyboardHold.isHeld(self) else { return }
    let providers = imageProviders()
    guard !providers.isEmpty else {
      // The reader asked to paste, so reading the pasteboard raises no alert.
      if UIPasteboard.general.hasStrings, let text = UIPasteboard.general.string {
        pasteText(text)
      } else {
        performNonSendEdit {
          super.paste(sender)
        }
      }
      return
    }
    imagePasteHandler?(providers)
  }

  override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
    imageProviders(in: itemProviders).isEmpty == false || super.canPaste(itemProviders)
  }

  override func paste(itemProviders: [NSItemProvider]) {
    guard !DrawerKeyboardHold.isHeld(self) else { return }
    let providers = imageProviders(in: itemProviders)
    guard !providers.isEmpty else {
      guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
        performNonSendEdit {
          super.paste(itemProviders: itemProviders)
        }
        return
      }
      _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
        let text = (object as? NSString).map(String.init)
        Task { @MainActor in
          guard let self, let text else { return }
          self.pasteText(text)
        }
      }
      return
    }
    imagePasteHandler?(providers)
  }

  private func imageProviders() -> [NSItemProvider] {
    imageProviders(in: UIPasteboard.general.itemProviders)
  }

  private func imageProviders(in providers: [NSItemProvider]) -> [NSItemProvider] {
    providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) || $0.canLoadObject(ofClass: UIImage.self)
    }
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    willBecomeEditableForDrop drop: any UITextDropRequest
  ) -> UITextDropEditability {
    DrawerKeyboardHold.isHeld(self) ? .no : .yes
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    proposalForDrop drop: any UITextDropRequest
  ) -> UITextDropProposal {
    let providers = drop.dropSession.items.map(\.itemProvider)
    if !imageProviders(in: providers).isEmpty
      || (fileDropHandler != nil && providers.contains(where: TranscriptComposerDrop.hasFile))
      || providers.contains(where: TranscriptComposerDrop.hasText) {
      let proposal = UITextDropProposal(operation: .copy)
      proposal.dropPerformer = .delegate
      return proposal
    }
    return drop.suggestedProposal
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    dropSessionDidEnter session: any UIDropSession
  ) {
    dropTargetedHandler?(true)
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    dropSessionDidExit session: any UIDropSession
  ) {
    dropTargetedHandler?(false)
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    dropSessionDidEnd session: any UIDropSession
  ) {
    dropTargetedHandler?(false)
    DispatchQueue.main.async { [weak self] in
      self?.dropTargetedHandler?(false)
    }
  }

  func textDroppableView(
    _ textDroppableView: UIView & UITextDroppable,
    willPerformDrop drop: any UITextDropRequest
  ) {
    dropTargetedHandler?(false)
    DispatchQueue.main.async { [weak self] in
      self?.dropTargetedHandler?(false)
    }
    let providers = drop.dropSession.items.map(\.itemProvider)
    let images = imageProviders(in: providers)
    if !images.isEmpty {
      imagePasteHandler?(images)
      return
    }
    if let fileDropHandler {
      let files = providers.filter(TranscriptComposerDrop.hasFile)
      if !files.isEmpty {
        fileDropHandler(files)
        return
      }
    }
    guard let provider = providers.first(where: TranscriptComposerDrop.hasText) else { return }
    TranscriptComposerDrop.loadText(from: provider) { [weak self] text in
      guard let self, let text else { return }
      if PastedText.isLong(text), let handler = self.longTextPasteHandler {
        handler(text)
      } else if self.isFirstResponder, self.selectedTextRange != nil {
        self.performNonSendEdit {
          self.insertText(text)
        }
      } else {
        self.performNonSendEdit {
          let current = self.text ?? ""
          let separator = current.isEmpty || current.hasSuffix("\n") || current.hasSuffix(" ") ? "" : "\n"
          self.text = current + separator + text
          self.selectedRange = NSRange(location: (self.text as NSString).length, length: 0)
          self.delegate?.textViewDidChange?(self)
        }
      }
    }
  }
}

extension UIView {
  /// Touches can reach this view: nothing above it in the hierarchy is
  /// hidden or has user interaction turned off.
  fileprivate var isReachable: Bool { isReachable(ignoringFade: false) }

  /// `ignoringFade`: a view faded out on purpose for a moment (the composer
  /// under the model list's folding glass) still counts, as long as nothing
  /// hides it or takes its touches (the open drawer, Settings).
  func isReachable(ignoringFade: Bool) -> Bool {
    var view: UIView? = self
    while let current = view {
      if current.isHidden || !current.isUserInteractionEnabled || (!ignoringFade && current.alpha < 0.01) { return false }
      view = current.superview
    }
    return true
  }
}
