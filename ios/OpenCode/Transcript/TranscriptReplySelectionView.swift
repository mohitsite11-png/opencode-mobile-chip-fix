import UIKit

/// A position in a reply's selection document: a UTF-16 offset.
final class TranscriptTextPosition: UITextPosition {
  let offset: Int
  init(_ offset: Int) { self.offset = offset }
}

final class TranscriptTextRange: UITextRange {
  let lower: Int
  let upper: Int
  init(_ lower: Int, _ upper: Int) {
    self.lower = min(lower, upper)
    self.upper = max(lower, upper)
  }

  convenience init(_ range: NSRange) { self.init(range.location, NSMaxRange(range)) }
  override var start: UITextPosition { TranscriptTextPosition(lower) }
  override var end: UITextPosition { TranscriptTextPosition(upper) }
  override var isEmpty: Bool { lower == upper }
  var nsRange: NSRange { NSRange(location: lower, length: upper - lower) }
}

final class TranscriptSelectionRect: UITextSelectionRect {
  private let storedRect: CGRect
  private let storedStart: Bool
  private let storedEnd: Bool
  init(rect: CGRect, containsStart: Bool, containsEnd: Bool) {
    storedRect = rect
    storedStart = containsStart
    storedEnd = containsEnd
  }

  override var rect: CGRect { storedRect }
  override var writingDirection: NSWritingDirection { .leftToRight }
  override var containsStart: Bool { storedStart }
  override var containsEnd: Bool { storedEnd }
  override var isVertical: Bool { false }
}

/// One continuous text selection over a whole assistant reply, owned by the
/// transcript list and laid over its content (in the collection view's
/// content coordinates, so highlights scroll with the text without work).
/// It is the reply's `UITextInput`: the system draws the highlight and
/// handles (`UITextSelectionDisplayInteraction`), the loupe
/// (`UITextLoupeSession`) and the menu (`UIEditMenuInteraction`), while
/// geometry comes from each leaf's drawn layout (`TranscriptSelectionAnchorView`).
/// It never becomes first responder, so the keyboard neither rises nor
/// leaves. It takes touches only on its handles.
final class TranscriptReplySelectionView: UIView, UITextInput, UITextSelectionDisplayInteractionDelegate,
  UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
  enum End { case start, end }

  /// The reply text nearest a point.
  struct Hit {
    /// How near a touch must be to text to select it (`distance`: vertical ×4 plus horizontal).
    static let reach: CGFloat = 12
    var leaf: Int
    var offset: Int
    var distance: CGFloat
    /// Code or a formula: a hold on it while selected lifts its block to drag.
    var liftsWhenSelected: Bool
    var isLink: Bool
  }

  /// A drag that moves the selection: a handle, or a hold sweeping from the word it began on.
  private enum Drag {
    case handle(fixed: Int, grab: CGVector)
    case sweep(base: NSRange)
  }

  /// Where mounted leaves are found, and the list they live in.
  weak var registry: TranscriptSelectionRegistry?
  weak var listView: UIView?
  var onCopy: (String) -> Void = { _ in }
  var onQuote: (String) -> Void = { _ in }
  /// A drag moved to `point` in the window (the list autoscrolls near its edges).
  var onDragMoved: (CGPoint) -> Void = { _ in }
  var onDragEnded: () -> Void = {}
  /// The selection came or went.
  var onActiveChanged: (Bool) -> Void = { _ in }

  /// Where the highlight draws: under the rows, so glyphs keep their
  /// colours (the system puts the highlight here, handles above the text).
  let belowText: UIView = {
    let view = UIView()
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = false
    view.backgroundColor = .clear
    view.isHidden = true
    return view
  }()

  private(set) var document: TranscriptSelectionDocument?
  /// The selection in leaf terms, so it survives the document being rebuilt.
  private var selection: (start: (key: TranscriptSelectionLeafKey, local: Int), end: (key: TranscriptSelectionLeafKey, local: Int))?
  private var drag: Drag?
  private var dragPoint: CGPoint?
  /// The end a drag last moved, where the menu goes when the selection fills the screen.
  private var movedEnd: End = .end
  private var loupe: UITextLoupeSession?
  private var bandObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
  private lazy var display = UITextSelectionDisplayInteraction(textInput: self, delegate: self)
  private lazy var editMenu = UIEditMenuInteraction(delegate: self)
  private lazy var handleRecognizer: UILongPressGestureRecognizer = {
    let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleDragged(_:)))
    recognizer.minimumPressDuration = 0
    recognizer.allowableMovement = .greatestFiniteMagnitude
    recognizer.delegate = self
    return recognizer
  }()

  static let quoteActionIdentifier = UIAction.Identifier("ai.opencode.menu.quote")

  /// How far around a handle's caret a touch takes the handle (`BackSwipeRules.selectionHandleReach`).
  static let handleReach = BackSwipeRules.selectionHandleReach

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isHidden = true
    isAccessibilityElement = false
    accessibilityIdentifier = "transcript-reply-selection"
    addInteraction(display)
    addInteraction(editMenu)
    addGestureRecognizer(handleRecognizer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var canBecomeFirstResponder: Bool { false }

  var hasSelection: Bool { selectedRange.map { $0.length > 0 } ?? false }
  var isDragging: Bool { drag != nil }

  /// The selection as offsets into the current document.
  var selectedRange: NSRange? {
    guard let document, let selection,
          let start = document.index(of: selection.start.key), let end = document.index(of: selection.end.key) else { return nil }
    let lower = document.offset(leaf: start, local: selection.start.local)
    let upper = document.offset(leaf: end, local: selection.end.local)
    return NSRange(location: min(lower, upper), length: abs(upper - lower))
  }

  /// The reply this selection is in.
  var itemIDs: [String] { document?.itemIDs ?? [] }

  // MARK: Changing the selection

  /// Replaces the document (a new reply, or the same one grown), keeping
  /// the selection where its leaves still are.
  func setDocument(_ document: TranscriptSelectionDocument?) {
    guard document != self.document else { return }
    self.document = document
    if let document, let selection {
      if let start = document.index(of: selection.start.key), let end = document.index(of: selection.end.key) {
        self.selection = (
          (selection.start.key, min(selection.start.local, document.leaves[start].length)),
          (selection.end.key, min(selection.end.local, document.leaves[end].length))
        )
      } else {
        clearSelection()
        return
      }
    }
    selectionChanged()
  }

  func select(_ range: NSRange) {
    guard let document else { return }
    let range = range.length > 0 ? document.composed(range) : range
    guard let start = document.locate(range.location), let end = document.locate(NSMaxRange(range)) else { return }
    let wasActive = hasSelection
    selection = (
      (document.leaves[start.leaf].key, start.local),
      (document.leaves[end.leaf].key, end.local)
    )
    selectionChanged()
    if wasActive != hasSelection { activeChanged() }
  }

  func clearSelection() {
    let wasActive = hasSelection || selection != nil
    endLoupe()
    drag = nil
    dragPoint = nil
    selection = nil
    editMenu.dismissMenu()
    bandObservations.values.forEach { $0.invalidate() }
    bandObservations = [:]
    selectionChanged()
    if wasActive { activeChanged() }
  }

  private func activeChanged() {
    isHidden = !hasSelection
    belowText.isHidden = !hasSelection
    display.isActivated = hasSelection
    onActiveChanged(hasSelection)
  }

  private func selectionChanged() {
    inputDelegate?.selectionDidChange(self)
    display.setNeedsSelectionUpdate()
  }

  /// The list moved its rows or a leaf re-laid out: redraw where the selection is.
  func setNeedsSelectionUpdate() {
    guard hasSelection else { return }
    display.setNeedsSelectionUpdate()
  }

  // MARK: Gestures from the list

  /// A hold or double tap at `point`: selects the word there. Nil when no
  /// reply text is near.
  @discardableResult
  func selectWord(at point: CGPoint) -> NSRange? {
    guard let document, let offset = closestOffset(to: point) else { return nil }
    let word = document.wordRange(at: offset)
    guard word.length > 0 else { return nil }
    select(word)
    return word
  }

  /// A hold that keeps moving sweeps from the word it began on.
  func beginSweep(at point: CGPoint, windowPoint: CGPoint) -> Bool {
    guard let word = selectWord(at: point) else { return false }
    drag = .sweep(base: word)
    dragPoint = windowPoint
    editMenu.dismissMenu()
    beginLoupe(at: point)
    return true
  }

  func moveDrag(to windowPoint: CGPoint) {
    guard drag != nil else { return }
    dragPoint = windowPoint
    updateDrag()
    onDragMoved(windowPoint)
  }

  /// The list scrolled under a still finger: the selection follows what is now under it.
  func updateDrag() {
    guard let drag, let dragPoint, let window else { return }
    let point = convert(dragPoint, from: window)
    switch drag {
    case let .sweep(base):
      guard let offset = closestOffset(to: point) else { break }
      movedEnd = offset < base.location ? .start : .end
      let lower = min(base.location, offset), upper = max(NSMaxRange(base), offset)
      select(NSRange(location: lower, length: upper - lower))
      moveLoupe(to: point, caret: offset)
    case let .handle(fixed, grab):
      let target = CGPoint(x: point.x - grab.dx, y: point.y - grab.dy)
      guard let offset = closestOffset(to: target), offset != fixed else { break }
      movedEnd = offset < fixed ? .start : .end
      select(NSRange(location: min(fixed, offset), length: abs(fixed - offset)))
      moveLoupe(to: point, caret: offset)
    }
  }

  func endDrag(presentingMenu: Bool = true) {
    guard drag != nil else { return }
    drag = nil
    dragPoint = nil
    endLoupe()
    onDragEnded()
    if presentingMenu { presentMenu() }
  }

  @objc private func handleDragged(_ recognizer: UILongPressGestureRecognizer) {
    guard let window else { return }
    let point = recognizer.location(in: self)
    switch recognizer.state {
    case .began:
      guard let range = selectedRange, let (end, caret) = nearestHandle(to: point) else { return }
      let fixed = end == .start ? NSMaxRange(range) : range.location
      movedEnd = end
      drag = .handle(fixed: fixed, grab: CGVector(dx: point.x - caret.midX, dy: point.y - caret.midY))
      dragPoint = recognizer.location(in: window)
      editMenu.dismissMenu()
      onDragMoved(recognizer.location(in: window))
    case .changed:
      // A tap on a handle shows no loupe: only a drag does.
      if loupe == nil, drag != nil { beginLoupe(at: point) }
      moveDrag(to: recognizer.location(in: window))
    case .ended, .cancelled, .failed:
      endDrag()
    default:
      break
    }
  }

  /// Only touches on a handle are the selection's.
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, hasSelection, nearestHandle(to: point) != nil else { return nil }
    return self
  }

  /// The visible handle within reach of `point`, and its caret.
  func nearestHandle(to point: CGPoint) -> (End, CGRect)? {
    let carets = visibleCarets()
    var best: (End, CGRect, CGFloat)?
    for (end, caret) in [(End.start, carets.start), (.end, carets.end)] {
      guard let caret, caret.insetBy(dx: -Self.handleReach, dy: -Self.handleReach).contains(point) else { continue }
      let distance = hypot(point.x - caret.midX, point.y - caret.midY)
      if best == nil || distance < best!.2 { best = (end, caret, distance) }
    }
    return best.map { ($0.0, $0.1) }
  }

  /// The start and end carets, where they show.
  func visibleCarets() -> (start: CGRect?, end: CGRect?) {
    guard let range = selectedRange, range.length > 0 else { return (nil, nil) }
    let rects = selectionRects(range)
    let start = rects.first { $0.containsStart }.map { CGRect(x: $0.rect.minX, y: $0.rect.minY, width: 0, height: $0.rect.height) }
    let end = rects.first { $0.containsEnd }.map { CGRect(x: $0.rect.maxX, y: $0.rect.minY, width: 0, height: $0.rect.height) }
    return (start, end)
  }

  // MARK: Loupe and menu

  private func beginLoupe(at point: CGPoint) {
    endLoupe()
    loupe = UITextLoupeSession.begin(at: point, fromSelectionWidgetView: nil, in: self)
  }

  private func moveLoupe(to point: CGPoint, caret offset: Int) {
    guard let loupe else { return }
    let caret = caretRect(offset: offset) ?? CGRect(origin: point, size: .zero)
    loupe.move(to: point, withCaretRect: caret, trackingCaret: true)
  }

  private func endLoupe() {
    loupe?.invalidate()
    loupe = nil
  }

  /// Above the selection when it fits, as text views do.
  func presentMenu() {
    guard hasSelection, let rect = visibleSelectionBounds() else { return }
    let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.minY))
    configuration.preferredArrowDirection = .down
    editMenu.presentEditMenu(with: configuration)
  }

  func dismissMenu() {
    editMenu.dismissMenu()
  }

  /// Where the menu points: the selection's part on screen (below the
  /// header, above the composer and keyboard), or, when that fills the
  /// screen, the end a drag last moved, or the screen's middle.
  private func visibleSelectionBounds() -> CGRect? {
    guard let range = selectedRange, let listView else { return nil }
    let inset = (listView as? UIScrollView)?.adjustedContentInset ?? .zero
    let visible = listView.convert(listView.bounds.inset(by: inset), to: self)
    let rects = selectionRects(range).filter { $0.rect.intersects(visible) }
    guard let first = rects.first?.rect else { return nil }
    let bounds = rects.dropFirst().reduce(first) { $0.union($1.rect) }.intersection(visible)
    guard bounds.height > visible.height * 0.6 else { return bounds }
    let carets = visibleCarets()
    let caret = (movedEnd == .start ? carets.start : carets.end) ?? carets.end ?? carets.start
    // Neither end in view: the middle of the screen, as a text view does.
    return caret.flatMap { visible.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0.insetBy(dx: -1, dy: 0) : nil }
      ?? CGRect(x: bounds.midX, y: bounds.midY, width: 0, height: 0)
  }

  func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
    visibleSelectionBounds() ?? .null
  }

  func editMenuInteraction(
    _ interaction: UIEditMenuInteraction,
    menuFor configuration: UIEditMenuConfiguration,
    suggestedActions: [UIMenuElement]
  ) -> UIMenu? {
    guard let document, let range = selectedRange, range.length > 0 else { return nil }
    var actions: [UIMenuElement] = [
      UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
        guard let self else { return }
        onCopy(document.copiedText(in: range))
        dismissMenu()
      },
    ]
    let quoted = document.quotedText(in: range)
    if MarkdownQuote.blockquote(from: quoted) != nil {
      actions.append(UIAction(title: "Quote", image: UIImage(systemName: "text.quote"), identifier: Self.quoteActionIdentifier) { [weak self] _ in
        guard let self else { return }
        clearSelection()
        onQuote(quoted)
      })
    }
    if range.length < document.length {
      actions.append(UIAction(title: "Select All", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
        guard let self else { return }
        select(NSRange(location: 0, length: document.length))
        DispatchQueue.main.async { [weak self] in self?.presentMenu() }
      })
    }
    return UIMenu(children: actions)
  }

  // MARK: Geometry

  /// The mounted view of leaf `index`, if it's on screen.
  private func anchor(_ index: Int) -> TranscriptSelectionAnchorView? {
    guard let document, let listView, let anchor = registry?.anchor(for: document.leaves[index].key, in: listView) else { return nil }
    anchor.paragraphs = document.leaves[index].drawnParagraphs
    return anchor
  }

  /// The text nearest `point` among the reply's mounted leaves.
  func hit(at point: CGPoint) -> Hit? {
    guard let document else { return nil }
    var best: (leaf: Int, anchor: TranscriptSelectionAnchorView, distance: CGFloat)?
    for index in document.leaves.indices {
      guard let anchor = anchor(index) else { continue }
      let frame = anchor.convert(anchor.bounds, to: self)
      if let best, max(0, frame.minY - point.y, point.y - frame.maxY) * 4 > best.distance { continue }
      let distance = anchor.distance(to: anchor.convert(point, from: self))
      if best == nil || distance < best!.distance { best = (index, anchor, distance) }
    }
    guard let best, let drawn = best.anchor.drawnOffset(at: best.anchor.convert(point, from: self)) else { return nil }
    let leaf = document.leaves[best.leaf]
    var local = leaf.textOffset(forDrawn: drawn)
    // Never inside an emoji or a letter's accents.
    if local > 0, local < leaf.length {
      let cluster = leaf.text.rangeOfComposedCharacterSequence(at: local)
      if cluster.location < local { local = local - cluster.location < NSMaxRange(cluster) - local ? cluster.location : NSMaxRange(cluster) }
    }
    let liftsWhenSelected = switch leaf.role {
    case .code, .math: true
    default: false
    }
    return Hit(
      leaf: best.leaf,
      offset: document.offset(leaf: best.leaf, local: local),
      distance: best.distance,
      liftsWhenSelected: liftsWhenSelected,
      isLink: leaf.isLink(at: local)
    )
  }

  /// The offset nearest `point` among the reply's mounted leaves.
  func closestOffset(to point: CGPoint) -> Int? {
    hit(at: point)?.offset
  }

  /// The caret before `offset`, where its leaf is on screen.
  func caretRect(offset: Int) -> CGRect? {
    guard let document, let (leaf, local) = document.locate(offset), let anchor = anchor(leaf),
          let caret = anchor.caretRect(drawn: document.leaves[leaf].drawnOffset(forText: local)) else { return nil }
    return anchor.convert(caret, to: self)
  }

  /// One rect per drawn line of `range`, clipped to the bands they scroll
  /// in. Only an endpoint that shows carries its handle.
  func selectionRects(_ range: NSRange) -> [TranscriptSelectionRect] {
    guard let document, range.length > 0 else { return [] }
    let pieces = document.pieces(in: range)
    var result: [TranscriptSelectionRect] = []
    for (position, piece) in pieces.enumerated() {
      guard let anchor = anchor(piece.leaf) else { continue }
      let leaf = document.leaves[piece.leaf]
      let drawn = leaf.drawnOffset(forText: piece.range.location)..<leaf.drawnOffset(forText: NSMaxRange(piece.range))
      var rects = anchor.lineRects(drawn: drawn).map { anchor.convert($0, to: self) }
      if let band = anchor.clippingScrollView {
        observe(band)
        let visible = band.convert(band.bounds, to: self)
        let startShows = rects.first.map { visible.insetBy(dx: -1, dy: -1).contains(CGPoint(x: $0.minX, y: $0.midY)) } ?? false
        let endShows = rects.last.map { visible.insetBy(dx: -1, dy: -1).contains(CGPoint(x: $0.maxX, y: $0.midY)) } ?? false
        rects = rects.map { $0.intersection(visible) }
        for (index, rect) in rects.enumerated() where !rect.isNull && rect.width > 0 {
          let isStart = position == 0 && index == 0 && startShows
          let isEnd = position == pieces.count - 1 && index == rects.count - 1 && endShows
          result.append(TranscriptSelectionRect(rect: rect, containsStart: isStart, containsEnd: isEnd))
        }
      } else {
        for (index, rect) in rects.enumerated() {
          let isStart = position == 0 && index == 0
          let isEnd = position == pieces.count - 1 && index == rects.count - 1
          result.append(TranscriptSelectionRect(rect: rect, containsStart: isStart, containsEnd: isEnd))
        }
      }
    }
    return result
  }

  /// A band scrolling sideways moves the highlight inside it.
  private func observe(_ band: UIScrollView) {
    let id = ObjectIdentifier(band)
    guard bandObservations[id] == nil else { return }
    bandObservations[id] = band.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
      MainActor.assumeIsolated { self?.setNeedsSelectionUpdate() }
    }
  }

  // MARK: UIGestureRecognizerDelegate

  /// A handle's drag is the handle's: the list doesn't scroll under it.
  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
    other === (listView as? UIScrollView)?.panGestureRecognizer
  }

  // MARK: UITextSelectionDisplayInteractionDelegate

  func selectionContainerViewBelowText(for interaction: UITextSelectionDisplayInteraction) -> UIView {
    belowText
  }

  // MARK: UITextInput

  weak var inputDelegate: (any UITextInputDelegate)?
  lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
  var markedTextRange: UITextRange? { nil }
  var markedTextStyle: [NSAttributedString.Key: Any]?
  var hasText: Bool { (document?.length ?? 0) > 0 }
  var textInputView: UIView { self }

  var selectedTextRange: UITextRange? {
    get { selectedRange.map(TranscriptTextRange.init) }
    set {
      guard let range = newValue as? TranscriptTextRange, !range.isEmpty else {
        clearSelection()
        return
      }
      select(range.nsRange)
    }
  }

  var beginningOfDocument: UITextPosition { TranscriptTextPosition(0) }
  var endOfDocument: UITextPosition { TranscriptTextPosition(document?.length ?? 0) }

  private func clamp(_ offset: Int) -> Int { min(max(offset, 0), document?.length ?? 0) }
  private func offset(_ position: UITextPosition) -> Int { (position as? TranscriptTextPosition)?.offset ?? 0 }

  func text(in range: UITextRange) -> String? {
    guard let document, let range = range as? TranscriptTextRange else { return nil }
    let lower = clamp(range.lower), upper = clamp(range.upper)
    return document.string.substring(with: NSRange(location: lower, length: upper - lower))
  }

  func replace(_ range: UITextRange, withText text: String) {}
  func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
  func unmarkText() {}
  func insertText(_ text: String) {}
  func deleteBackward() {}

  func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
    TranscriptTextRange(clamp(offset(fromPosition)), clamp(offset(toPosition)))
  }

  func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
    let target = self.offset(position) + offset
    guard target >= 0, target <= document?.length ?? 0 else { return nil }
    return TranscriptTextPosition(target)
  }

  func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
    switch direction {
    case .left, .up: self.position(from: position, offset: -offset)
    default: self.position(from: position, offset: offset)
    }
  }

  func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
    let a = offset(position), b = offset(other)
    return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
  }

  func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
    offset(toPosition) - offset(from)
  }

  func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
    switch direction {
    case .left, .up: range.start
    default: range.end
    }
  }

  func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
    let at = offset(position)
    switch direction {
    case .left, .up: return TranscriptTextRange(clamp(at - 1), at)
    default: return TranscriptTextRange(at, clamp(at + 1))
    }
  }

  func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .leftToRight }
  func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

  func firstRect(for range: UITextRange) -> CGRect {
    guard let range = range as? TranscriptTextRange else { return .null }
    return selectionRects(range.nsRange).first?.rect ?? caretRect(offset: range.lower) ?? .null
  }

  func caretRect(for position: UITextPosition) -> CGRect {
    caretRect(offset: offset(position)) ?? .null
  }

  func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
    guard let range = range as? TranscriptTextRange else { return [] }
    return selectionRects(range.nsRange)
  }

  func closestPosition(to point: CGPoint) -> UITextPosition? {
    closestOffset(to: point).map(TranscriptTextPosition.init)
  }

  func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
    guard let range = range as? TranscriptTextRange, let offset = closestOffset(to: point) else { return nil }
    return TranscriptTextPosition(min(max(offset, range.lower), range.upper))
  }

  func characterRange(at point: CGPoint) -> UITextRange? {
    guard let offset = closestOffset(to: point) else { return nil }
    return TranscriptTextRange(offset, clamp(offset + 1))
  }
}
