import ComposableArchitecture
import Sharing
import SwiftUI

/// Native range selection over a user bubble after choosing Select from its
/// long-press menu: selects the full message with system handles and the edit
/// menu (Copy, Look Up, Translate, Share) until the reader taps elsewhere or
/// scrolls the bubble off screen.
struct UserBubbleSelectableText: UIViewRepresentable {
  let text: String
  let dynamicTypeSize: DynamicTypeSize
  let isPending: Bool
  let onEndSelection: () -> Void

  func makeUIView(context: Context) -> UserBubbleSelectionTextView {
    let view = UserBubbleSelectionTextView()
    view.onEndSelection = onEndSelection
    view.configure(text: text, dynamicTypeSize: dynamicTypeSize, isPending: isPending)
    return view
  }

  func updateUIView(_ view: UserBubbleSelectionTextView, context: Context) {
    view.onEndSelection = onEndSelection
    view.configure(text: text, dynamicTypeSize: dynamicTypeSize, isPending: isPending)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UserBubbleSelectionTextView, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite else { return nil }
    if let height = proposal.height, height.isFinite {
      return CGSize(width: width, height: height)
    }
    return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
  }
}

final class UserBubbleSelectionTextView: UITextView, UITextViewDelegate {
  var onEndSelection: () -> Void = {}
  @Dependency(\.haptics) private var haptics
  private var configuredText: String?
  private var configuredDynamicTypeSize: DynamicTypeSize?
  private var configuredIsPending: Bool?
  private var hasActivatedInitialSelection = false
  private var isActivatingSelection = false
  private var hasUserAdjustedSelection = false
  private var isEndingSelection = false
  private var activatedAt: CFTimeInterval = 0
  private weak var outsideTapRecognizer: OutsideSelectionTapRecognizer?
  private var scrollOffsetObservation: NSKeyValueObservation?
  private var disabledMenuRecognizers: [WeakGestureRecognizer] = []
  private let drawerExclusionSpace = DrawerPanExclusionSpace()
  private let drawerExclusionID = UUID()

  private struct WeakGestureRecognizer {
    weak var recognizer: UIGestureRecognizer?
  }

  init() {
    super.init(frame: .zero, textContainer: nil)
    isEditable = false
    isSelectable = true
    isScrollEnabled = false
    showsVerticalScrollIndicator = false
    showsHorizontalScrollIndicator = false
    backgroundColor = .clear
    clipsToBounds = false
    textContainerInset = .zero
    textContainer.lineFragmentPadding = 0
    textContainer.widthTracksTextView = true
    textContainer.heightTracksTextView = false
    contentInset = .zero
    delegate = self
    accessibilityIdentifier = "user-bubble-selection"
    addSubview(drawerExclusionSpace)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  isolated deinit {
    tearDownAttachments()
  }

  override func copy(_ sender: Any?) {
    super.copy(sender)
    haptics.play(.tap)
  }

  private var selectedSubstring: String {
    let nsText = (text ?? "") as NSString
    let range = selectedRange
    guard range.location != NSNotFound, range.length > 0,
          range.location + range.length <= nsText.length
    else { return "" }
    return nsText.substring(with: range)
  }

  override var accessibilityValue: String? {
    get { selectedSubstring }
    set { super.accessibilityValue = newValue }
  }

  private func syncAccessibilitySelection() {
    let selected = selectedSubstring
    accessibilityLabel = selected
    super.accessibilityValue = selected
  }

  func configure(text: String, dynamicTypeSize: DynamicTypeSize, isPending: Bool) {
    guard configuredText != text || configuredDynamicTypeSize != dynamicTypeSize || configuredIsPending != isPending else {
      return
    }
    let previousRange = selectedRange
    configuredText = text
    configuredDynamicTypeSize = dynamicTypeSize
    configuredIsPending = isPending

    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = UserBubbleFold.lineSpacing
    let color = UIColor.label.withAlphaComponent(isPending ? 0.6 : 1)

    isActivatingSelection = true
    attributedText = NSAttributedString(
      string: text,
      attributes: [
        .font: font,
        .paragraphStyle: paragraph,
        .foregroundColor: color,
      ]
    )
    let nsLength = (text as NSString).length
    if hasActivatedInitialSelection, previousRange.length > 0, previousRange.location + previousRange.length <= nsLength {
      selectedRange = previousRange
    }
    syncAccessibilitySelection()
    isActivatingSelection = false
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.width > 0 {
      if textContainer.heightTracksTextView {
        textContainer.heightTracksTextView = false
      }
      if abs(textContainer.size.width - bounds.width) > 0.5 || textContainer.size.height < 10_000 {
        textContainer.size = CGSize(width: bounds.width, height: .greatestFiniteMagnitude)
      }
      drawerExclusionSpace.frame = bounds
      drawerExclusionSpace.frames[drawerExclusionID] = bounds.insetBy(dx: -36, dy: -44)
    }
    if window != nil, bounds.width > 0, !hasActivatedInitialSelection {
      hasActivatedInitialSelection = true
      activatedAt = CACurrentMediaTime()
      scheduleInitialSelection()
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if let window {
      installOutsideTapRecognizer(in: window)
      installScrollObservation()
      if bounds.width > 0, !hasActivatedInitialSelection {
        hasActivatedInitialSelection = true
        activatedAt = CACurrentMediaTime()
        scheduleInitialSelection()
      }
    } else {
      tearDownAttachments()
      if hasActivatedInitialSelection, !isEndingSelection {
        endSelection()
      }
    }
  }

  override var canResignFirstResponder: Bool {
    if !isEndingSelection, window != nil, isAncestorScrollDragging, isVisibleInEnclosingScrollView {
      return false
    }
    return super.canResignFirstResponder
  }

  override func resignFirstResponder() -> Bool {
    if !isEndingSelection, window != nil, isAncestorScrollDragging, isVisibleInEnclosingScrollView {
      return false
    }
    let resigned = super.resignFirstResponder()
    if resigned, !isActivatingSelection, !isEndingSelection, CACurrentMediaTime() - activatedAt >= 0.45 {
      endSelection()
    }
    return resigned
  }

  func textViewDidChangeSelection(_ textView: UITextView) {
    guard !isActivatingSelection, !isEndingSelection else { return }
    let fullLength = ((textView.text ?? "") as NSString).length
    let fullRange = NSRange(location: 0, length: fullLength)
    if textView.selectedRange.length == 0 {
      if CACurrentMediaTime() - activatedAt < 0.45, !hasUserAdjustedSelection {
        isActivatingSelection = true
        textView.selectedRange = fullRange
        isActivatingSelection = false
      } else {
        endSelection()
        return
      }
    } else if textView.selectedRange != fullRange {
      hasUserAdjustedSelection = true
    }
    syncAccessibilitySelection()
  }

  private func scheduleInitialSelection() {
    DispatchQueue.main.async { [weak self] in
      self?.applyInitialFullSelection(presentMenu: false)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
      guard let self, !self.isEndingSelection, self.window != nil else { return }
      self.disableAncestorContextMenuRecognizersIfIdle()
      if !self.hasUserAdjustedSelection {
        self.applyInitialFullSelection(presentMenu: false)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.48) { [weak self] in
      guard let self, !self.isEndingSelection, self.window != nil else { return }
      self.disableAncestorContextMenuRecognizersIfIdle()
      if !self.hasUserAdjustedSelection {
        self.applyInitialFullSelection(presentMenu: true)
      }
    }
  }

  private func applyInitialFullSelection(presentMenu: Bool) {
    guard !isEndingSelection, window != nil else { return }
    let fullLength = ((text ?? "") as NSString).length
    guard fullLength > 0 else { return }
    let fullRange = NSRange(location: 0, length: fullLength)
    isActivatingSelection = true
    if !isFirstResponder {
      _ = becomeFirstResponder()
    }
    if presentMenu {
      selectedRange = NSRange(location: 0, length: 0)
      selectAll(self)
    }
    if selectedRange != fullRange {
      selectedRange = fullRange
    }
    syncAccessibilitySelection()
    isActivatingSelection = false
  }

  fileprivate func endSelection() {
    guard !isEndingSelection else { return }
    isEndingSelection = true
    tearDownAttachments()
    if isFirstResponder {
      _ = super.resignFirstResponder()
    }
    onEndSelection()
  }

  private func tearDownAttachments() {
    drawerExclusionSpace.frames.removeAll()
    scrollOffsetObservation?.invalidate()
    scrollOffsetObservation = nil
    if let recognizer = outsideTapRecognizer {
      recognizer.view?.removeGestureRecognizer(recognizer)
      outsideTapRecognizer = nil
    }
    for entry in disabledMenuRecognizers {
      entry.recognizer?.isEnabled = true
    }
    disabledMenuRecognizers.removeAll()
  }

  private func disableAncestorContextMenuRecognizersIfIdle() {
    var cursor = superview
    while let view = cursor, !(view is UICollectionView) {
      let hasContextMenu = view.interactions.contains { $0 is UIContextMenuInteraction }
      if hasContextMenu {
        for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled && recognizer.state == .possible {
          recognizer.isEnabled = false
          disabledMenuRecognizers.append(WeakGestureRecognizer(recognizer: recognizer))
        }
      }
      cursor = view.superview
    }
  }

  private func installOutsideTapRecognizer(in window: UIWindow) {
    if let existing = outsideTapRecognizer {
      existing.view?.removeGestureRecognizer(existing)
    }
    let recognizer = OutsideSelectionTapRecognizer(targetView: self)
    window.addGestureRecognizer(recognizer)
    outsideTapRecognizer = recognizer
  }

  private var enclosingScrollView: UIScrollView? {
    var cursor = superview
    while let view = cursor {
      if let scrollView = view as? UIScrollView { return scrollView }
      cursor = view.superview
    }
    return nil
  }

  private var isAncestorScrollDragging: Bool {
    guard let scrollView = enclosingScrollView else { return false }
    let panState = scrollView.panGestureRecognizer.state
    return scrollView.isTracking || scrollView.isDragging || panState == .began || panState == .changed
  }

  private var isVisibleInEnclosingScrollView: Bool {
    guard let scrollView = enclosingScrollView, window != nil else { return false }
    let visibleBounds = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
    let rectInScroll = convert(bounds, to: scrollView)
    return rectInScroll.intersects(visibleBounds)
  }

  private func installScrollObservation() {
    scrollOffsetObservation?.invalidate()
    guard let scrollView = enclosingScrollView else { return }
    scrollOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self, !self.isEndingSelection, self.hasActivatedInitialSelection else { return }
        if !self.isVisibleInEnclosingScrollView {
          self.endSelection()
        }
      }
    }
  }
}

/// Observes taps outside the active selection bubble without delaying or
/// consuming touches, so tapping elsewhere ends selection while letting the
/// tapped control or scroll view act normally.
private final class OutsideSelectionTapRecognizer: UIGestureRecognizer {
  private weak var targetView: UserBubbleSelectionTextView?
  private var startPoint: CGPoint?

  init(targetView: UserBubbleSelectionTextView) {
    self.targetView = targetView
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    guard let targetView, let window = targetView.window, let touch = touches.first else {
      state = .failed
      return
    }
    if Self.isSystemSelectionOrMenuTouch(touch, inside: targetView) {
      state = .failed
      return
    }
    startPoint = touch.location(in: window)
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    guard let startPoint, let window = view, let touch = touches.first else {
      state = .failed
      return
    }
    let current = touch.location(in: window)
    if hypot(current.x - startPoint.x, current.y - startPoint.y) > 10 {
      self.startPoint = nil
      state = .failed
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    defer {
      startPoint = nil
      state = .failed
    }
    guard startPoint != nil, let targetView else { return }
    targetView.endSelection()
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    startPoint = nil
    state = .failed
  }

  private static func isSystemSelectionOrMenuTouch(_ touch: UITouch, inside targetView: UserBubbleSelectionTextView) -> Bool {
    // Allow generous room around the bubble for selection grabber handles.
    let localPoint = touch.location(in: targetView)
    if targetView.bounds.insetBy(dx: -32, dy: -36).contains(localPoint) {
      return true
    }
    var cursor = touch.view
    while let view = cursor {
      if view === targetView { return true }
      let typeName = String(describing: type(of: view))
      if typeName.contains("EditMenu") || typeName.contains("Selection") || typeName.contains("ContextMenu") {
        return true
      }
      cursor = view.superview
    }
    return false
  }
}
