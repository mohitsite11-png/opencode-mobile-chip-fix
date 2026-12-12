import SwiftUI
import Synchronization
import UIKit

/// The composer keeps its focus and the real keyboard while the drawer
/// moves, and the keys slide with the card (OC-244).
///
/// The keys are drawn by the keyboard's own process into the system's
/// keyboard window, which no scene lists (only UIKit's list of its internal
/// windows has it). Moving that window moves the keys, so each frame the
/// card moves, the window moves with it; resting open, the keys sit beside
/// the drawer under the card's edge, clear of its controls. Turning the
/// card's touches off would resign its field, so the held screen keeps them
/// and the drawer's scrim covers the card instead.
///
/// Where the window can't be found, the keys stay put while the card moves
/// and step down once the drawer rests open (an empty input view takes their
/// place, so the composer keeps its focus, and the card rides down with
/// them); moving the card again brings them back. Closing onto the same
/// session gives the field back; anything else (another session, a new one,
/// another field taking the keyboard) lets it go.
///
/// A card the keyboard is leaving (another session or New Session chosen in
/// the drawer) lays out without it from that moment, so the incoming
/// session's composer rests at the bottom and its transcript under the
/// header from its first frame, while the keys leave past the screen's edge
/// at once (beside the drawer they'd be drawn over the card sliding in) and
/// go down out of sight.
@MainActor
final class DrawerKeyboardHold {
  /// The field that keeps its focus while the card is away.
  private weak var field: UIResponder? {
    didSet { Self.held = field }
  }
  /// The field a hold has, while the card moves or rests under the drawer.
  private static weak var held: UIResponder?
  private let observers = Observers()
  /// The keys stepped down under the open drawer.
  private(set) var keysAway = false
  /// The window the keys are drawn in, sliding with the card.
  private weak var keys: UIView?
  /// Finds the window the keys are drawn in.
  static var keyboardWindow: @MainActor (UIScreen?) -> UIView? = systemKeyboardWindow(on:)

  /// The field let go of its focus before the card came back.
  var onLetGo: () -> Void = {}
  /// Lays the card out without the keyboard (`true`) while it leaves, and
  /// with it again (`false`) once it's gone.
  var excludeKeyboard: (Bool) -> Void = { _ in }
  /// The card is laying out without the keyboard; the transcript leaves the
  /// keyboard out of its own inset too, and the composer's row and gap
  /// (`ComposerKeyboardProgress`) don't follow it.
  private(set) static var excludesKeyboard = false {
    didSet {
      if excludesKeyboard != oldValue { NotificationCenter.default.post(name: excludesKeyboardChanged, object: nil) }
    }
  }
  static let excludesKeyboardChanged = Notification.Name("ai.opencode.drawer.excludes-keyboard")
  /// The card's scrim stops where the veil over the keys begins (`nil`
  /// without one).
  var veilChanged: (CGFloat?) -> Void = { _ in }
  private(set) var veilsFrom: CGFloat?
  private let veilView = UIView()
  /// The docked keyboard's frame on screen, from its last change.
  private var keyboardFrame: CGRect?
  private let keyboardObserver = Observers()
  /// The drawer and card views this hold coordinates between.
  private weak var drawerView: UIView?
  private weak var cardView: UIView?
  /// Whether drawer search is open (`HomeView.endSearch`).
  private static var isDrawerSearching = false
  /// Whether a field in the drawer owns or is dismissing the keyboard.
  private var drawerOwnsKeyboard = false
  private var isExcludingKeyboard = false
  private var isKeyboardVisible = false
  private var searchRestoreGeneration = 0
  private let searchRestoreObserver = Observers()
  private let leaveObserver = Observers()

  init() {
    let beginNames = [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification]
    let endNames = [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification]
    var tokens: [NSObjectProtocol] = [
      NotificationCenter.default.addObserver(
        forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main
      ) { [weak self] notification in
        let responder = (notification.object as? UIView) ?? (UIResponder.current as? UIView)
        MainActor.assumeIsolated {
          guard let self else { return }
          self.isKeyboardVisible = true
          self.checkActiveResponder(responder)
        }
      },
      NotificationCenter.default.addObserver(
        forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
      ) { [weak self] notification in
        let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        MainActor.assumeIsolated {
          guard let self else { return }
          self.keyboardFrame = frame
          self.checkActiveResponder(UIResponder.current as? UIView)
          // The keyboard changed under a card already aside (a hardware
          // keyboard attached, the keys hidden): outline and dim follow it.
          if let last = self.lastFollow, let card = last.card { self.follow(card: card, dim: last.dim, color: last.color) }
        }
      },
      // Back from the background, UIKit has set the keys' window's frame
      // again: the keys beside the open drawer go back beside the card.
      NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let last = self.lastFollow, let card = last.card else { return }
          self.follow(card: card, dim: last.dim, color: last.color)
        }
      },
      NotificationCenter.default.addObserver(
        forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.isKeyboardVisible = false
          if !Self.isDrawerSearching, !self.isDrawerResponderFirstResponder {
            self.searchRestoreGeneration += 1
            self.searchRestoreObserver.removeAll()
            self.drawerOwnsKeyboard = false
            self.syncExclusion()
          }
        }
      },
    ]
    tokens += beginNames.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
        let view = notification.object as? UIView
        MainActor.assumeIsolated { self?.checkActiveResponder(view) }
      }
    }
    tokens += endNames.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
        let view = notification.object as? UIView
        MainActor.assumeIsolated {
          guard let self, let view, let drawerView = self.drawerView,
                view.isDescendant(of: drawerView), !Self.isDrawerSearching else { return }
          self.releaseDrawerKeyboardWhenHidden()
        }
      }
    }
    keyboardObserver.tokens = tokens
  }

  func connect(drawer: UIView, card: UIView) {
    drawerView = drawer
    cardView = card
    Self.current = self
    drawerOwnsKeyboard = Self.isDrawerSearching
    syncExclusion()
  }

  /// Ends drawer-owned keyboard exclusion once the session card takes over.
  func endDrawerSearch() {
    searchRestoreGeneration += 1
    searchRestoreObserver.removeAll()
    Self.isDrawerSearching = false
    drawerOwnsKeyboard = false
    syncExclusion()
  }

  /// Drawer search's keyboard belongs to the drawer, never the peeking
  /// session card: while search is open or its keyboard is still leaving,
  /// the card and transcript ignore keyboard safe-area and frame changes.
  static func setDrawerSearching(_ searching: Bool) {
    isDrawerSearching = searching
    if let current {
      current.updateDrawerSearching(searching)
    } else {
      excludesKeyboard = searching
    }
  }

  private var shouldExcludeKeyboard: Bool {
    leaving != nil || drawerOwnsKeyboard || (Self.current === self && Self.isDrawerSearching)
  }

  private var isDrawerResponderFirstResponder: Bool {
    guard let drawerView, let responder = UIResponder.current as? UIView else { return false }
    return responder.isDescendant(of: drawerView)
  }

  private func syncExclusion() {
    let excluded = shouldExcludeKeyboard
    let changed = isExcludingKeyboard != excluded
    if changed {
      isExcludingKeyboard = excluded
      excludeKeyboard(excluded)
    }
    if changed || Self.current === self {
      Self.excludesKeyboard = excluded
    }
  }

  private func checkActiveResponder(_ responderView: UIView?) {
    guard let responderView else { return }
    if let drawerView, responderView.isDescendant(of: drawerView) {
      Self.current = self
      searchRestoreGeneration += 1
      searchRestoreObserver.removeAll()
      drawerOwnsKeyboard = true
      syncExclusion()
    } else if let cardView, responderView.isDescendant(of: cardView) {
      Self.current = self
      searchRestoreGeneration += 1
      searchRestoreObserver.removeAll()
      Self.isDrawerSearching = false
      drawerOwnsKeyboard = false
      syncExclusion()
    }
  }

  private func updateDrawerSearching(_ searching: Bool) {
    if searching {
      searchRestoreGeneration += 1
      searchRestoreObserver.removeAll()
      drawerOwnsKeyboard = true
      syncExclusion()
    } else {
      releaseDrawerKeyboardWhenHidden()
    }
  }

  private func releaseDrawerKeyboardWhenHidden() {
    guard drawerOwnsKeyboard else {
      syncExclusion()
      return
    }
    guard isKeyboardVisible || isDrawerResponderFirstResponder else {
      searchRestoreGeneration += 1
      searchRestoreObserver.removeAll()
      drawerOwnsKeyboard = false
      syncExclusion()
      return
    }
    searchRestoreGeneration += 1
    let generation = searchRestoreGeneration
    searchRestoreObserver.removeAll()
    let restore: @MainActor () -> Void = { [weak self] in
      guard let self, self.searchRestoreGeneration == generation else { return }
      self.searchRestoreObserver.removeAll()
      guard !Self.isDrawerSearching, !self.isDrawerResponderFirstResponder else { return }
      self.drawerOwnsKeyboard = false
      self.syncExclusion()
    }
    searchRestoreObserver.tokens = [
      NotificationCenter.default.addObserver(
        forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { restore() }
      }
    ]
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { restore() }
  }

  /// The card, dim and colour the keys last followed.
  private var lastFollow: (card: UIView?, dim: CGFloat, color: UIColor)?
  /// Each departure's restore only acts if it's still the latest one.
  private var leaveGeneration = 0

  /// The hold a choice in the drawer acts on (`cardWillChange`).
  private static weak var current: DrawerKeyboardHold?
  /// The keys following the card while the hold lasts.
  var followingKeys: UIView? { isHolding ? keys : nil }
  /// The keyboard leaving a card, until it's gone.
  private(set) var leaving: (keys: UIView?, field: UIView?)?

  var isHolding: Bool { field != nil }

  /// Whether the held field is inside `view`.
  func isHolding(in view: UIView) -> Bool {
    (field as? UIView)?.isDescendant(of: view) == true
  }

  /// Whether `view` is held while the drawer moves or rests open: typing
  /// (a hardware keyboard's Return included) must not reach a composer the
  /// drawer is taking away.
  static func isHeld(_ view: UIResponder) -> Bool {
    held === view
  }

  /// Keeps the focus of a field in `content` that has the keyboard, while
  /// the card moves. The keys stay where they are. Returns whether it holds;
  /// if not, the caller puts the keyboard away as before.
  @discardableResult
  func begin(content: UIView) -> Bool {
    guard !isHolding else { return true }
    guard content.window != nil, let field = UIResponder.current,
          (field as? UIView)?.isDescendant(of: content) == true, Self.acceptsInputView(field)
    else { return false }
    self.field = field
    Self.current = self
    DrawerKeyboardMonitor.shared.isHoldingKeyboard = true
    // Another field took the keyboard (the drawer's search, Settings), or the
    // field left the window: the hold is over.
    observers.tokens = [UITextView.textDidEndEditingNotification, UITextField.textDidEndEditingNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: field, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.letGo() }
      }
    }
    return true
  }

  /// The card is where it is: the keys move with it, inside its outline and
  /// under its dim (`dim`, the scrim's opacity, in `color`), so the card and
  /// its keyboard read as one card.
  func follow(card: UIView, dim: CGFloat, color: UIColor) {
    guard let field, field.isFirstResponder else {
      // The field went away without letting go: put the keys back.
      if field == nil, keys != nil { release() }
      return
    }
    lastFollow = (card, dim, color)
    let offset = card.frame.minX
    if PrivateAPI.isDisabled, let keys {
      Self.slide(keys, by: 0)
      unveil(keys)
      self.keys = nil
    }
    // VoiceOver and Switch Control still find the keys where the system put
    // them, over the drawer's controls, so with either running the keys stay
    // put and step down at rest (`sendKeysAway`).
    if keys == nil, offset > 0, !Self.assistiveTechnologyRunning, !PrivateAPI.isDisabled,
       card.window?.bounds.width == card.window?.screen.bounds.width {
      keys = Self.keyboardWindow(card.window?.screen)
    }
    guard let keys else { return }
    guard offset > 0 else {
      Self.slide(keys, by: 0)
      return unveil(keys)
    }
    Self.slide(keys, by: offset)
    veil(keys, card: card, dim: dim, color: color)
  }

  /// The keyboard's own bottom corners are square (the display rounds them
  /// at rest), so beside the drawer they'd stand out past the card's rounded
  /// corner: the keys are drawn only inside the card's outline. The card's
  /// scrim stops where the keyboard begins, and a veil of the same dim lies
  /// over the keys and the card around them, inside the keyboard's window
  /// (any window of the app's is drawn beneath it).
  private func veil(_ keys: UIView, card: UIView, dim: CGFloat, color: UIColor) {
    guard let keysWindow = keys as? UIWindow, let keyboardTop = keyboardFrame?.minY,
          keyboardTop < card.bounds.height
    else { return unveil(keys) }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let outline = keys.layer.mask ?? CALayer()
    outline.backgroundColor = UIColor.black.cgColor
    // In the window's own coordinates, which needn't start at zero.
    let origin = keysWindow.bounds.origin
    outline.frame = CGRect(origin: origin, size: card.bounds.size)
    outline.cornerRadius = card.layer.cornerRadius
    outline.cornerCurve = card.layer.cornerCurve
    keys.layer.mask = outline

    // Over the keys, inside the keyboard's own window: a window of the
    // app's at any level is drawn beneath the keyboard's.
    if veilView.superview !== keysWindow {
      veilView.isUserInteractionEnabled = false
      veilView.isAccessibilityElement = false
      keysWindow.addSubview(veilView)
    }
    // Every frame of a drag: re-front only when something rose above it.
    if keysWindow.subviews.last !== veilView { keysWindow.bringSubviewToFront(veilView) }
    veilView.frame = CGRect(x: origin.x, y: origin.y + keyboardTop, width: card.bounds.width, height: card.bounds.height - keyboardTop)
    if veilView.backgroundColor != color { veilView.backgroundColor = color }
    veilView.alpha = dim
    guard veilsFrom != keyboardTop else { return }
    veilsFrom = keyboardTop
    veilChanged(keyboardTop)
  }

  /// The keys are drawn whole again, and the card's scrim covers it all.
  private func unveil(_ keys: UIView?) {
    keys?.layer.mask = nil
    veilView.removeFromSuperview()
    guard veilsFrom != nil else { return }
    veilsFrom = nil
    veilChanged(nil)
  }

  /// The drawer rests open: keys that can't follow the card step down out of
  /// its way, and the card rides down with them.
  func sendKeysAway() {
    if PrivateAPI.isDisabled, let keys {
      Self.slide(keys, by: 0)
      unveil(keys)
      self.keys = nil
    }
    guard keys == nil, let field, !keysAway, field.isFirstResponder else { return }
    keysAway = true
    Self.setInputView(EmptyInputView(), on: field)
    field.reloadInputViews()
  }

  /// The card moves again, or the drawer commits to closing: the keys come
  /// back up, and the card rides up with them.
  func bringKeysBack() {
    guard let field, keysAway else { return }
    keysAway = false
    Self.setInputView(nil, on: field)
    if field.isFirstResponder { field.reloadInputViews() }
  }

  /// Closed back onto the same session: the keys are (or are coming) back,
  /// and the field is the card's own again.
  func giveBack() {
    guard let field else { return }
    guard field.isFirstResponder else { return letGo() }
    bringKeysBack()
    if let keys { Self.slide(keys, by: 0) }
    unveil(keys)
    end()
  }

  /// A session or New Session was chosen in the drawer, outside any SwiftUI
  /// update: the held card lets its keyboard go now, so the update that
  /// switches it already has the composer unfocused and collapsed.
  static func cardWillChange() {
    current?.letGo(leavingCard: true, now: true)
  }

  /// The card leaves the keyboard behind (another session, a new one, a
  /// field elsewhere). Inside a SwiftUI update the field lets go just after
  /// (resigning there would write the composer's focus state mid-update);
  /// `now` resigns at once. A card the keyboard leaves (`leavingCard`)
  /// stops laying out around it at once.
  func letGo(leavingCard: Bool = false, now: Bool = false) {
    guard let field else { return }
    let keys = keys
    let resigning = field.isFirstResponder
    unveil(keys)
    end()
    Self.setInputView(nil, on: field)
    if resigning, leavingCard || keys.map({ $0.transform.tx > 0 }) == true {
      leave(keys: keys, card: leavingCard, field: field as? UIView)
    } else if let keys, keys.transform.tx > 0 {
      // The field has already let go (its end-of-editing notice comes after):
      // if another field took the keys they belong where it is; if they're
      // going down (Settings, a hardware keyboard's dismiss), they leave
      // past the screen's edge rather than jumping over the drawer.
      DispatchQueue.main.async { [weak self, weak keys] in
        guard let keys else { return }
        if UIResponder.current != nil { Self.slide(keys, by: 0) } else { self?.leave(keys: keys, card: false, field: nil) }
      }
    } else if let keys {
      Self.slide(keys, by: 0)
    }
    let resign: @MainActor () -> Void = { [weak self, weak field] in
      // The composer collapses in the same frame, not on its spring.
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        if let field, field.isFirstResponder { _ = field.resignFirstResponder() }
      }
      self?.onLetGo()
    }
    if now { resign() } else { DispatchQueue.main.async { resign() } }
  }

  /// The keyboard leaves: the card lays out without it from now on (when
  /// `card`), the keys go past the screen's edge as they go down, and
  /// once they're gone (or another field brings them back) everything
  /// returns to its place.
  private func leave(keys: UIView?, card: Bool, field: UIView?) {
    if card {
      leaving = (keys, field)
      syncExclusion()
    }
    // Wherever the keys are beside the drawer they'd be drawn over the card
    // sliding in, so they leave past the screen's edge at once.
    if let keys, keys.transform.tx > 0 {
      Self.slide(keys, by: keys.bounds.width)
    }
    leaveGeneration += 1
    let generation = leaveGeneration
    leaveObserver.removeAll()
    let restore: @MainActor () -> Void = { [weak self, weak keys] in
      guard let self else {
        if Self.held == nil, let keys { Self.slide(keys, by: 0) }
        if card, Self.current == nil {
          Self.excludesKeyboard = Self.isDrawerSearching
        }
        return
      }
      guard self.leaveGeneration == generation else { return }
      self.leaveObserver.removeAll()
      if Self.held == nil, let keys { Self.slide(keys, by: 0) }
      guard card else { return }
      self.leaving = nil
      self.syncExclusion()
    }
    leaveObserver.tokens = [UIResponder.keyboardDidHideNotification, UIResponder.keyboardWillShowNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { restore() }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { restore() }
  }

  private func end() {
    observers.removeAll()
    field = nil
    keys = nil
    keysAway = false
    lastFollow = nil
    DrawerKeyboardMonitor.shared.isHoldingKeyboard = false
  }

  /// The drawer is going away: whatever the hold did to the keyboard's
  /// window and the field is undone, so nothing outlives it.
  func release() {
    leaveGeneration += 1
    leaveObserver.removeAll()
    searchRestoreGeneration += 1
    searchRestoreObserver.removeAll()
    let keys = keys ?? leaving?.keys
    if let keys { Self.slide(keys, by: 0) }
    unveil(keys)
    if let field { Self.setInputView(nil, on: field) }
    drawerOwnsKeyboard = false
    leaving = nil
    if Self.current === self {
      Self.current = nil
      Self.isDrawerSearching = false
      Self.excludesKeyboard = false
    }
    if isExcludingKeyboard {
      isExcludingKeyboard = false
      excludeKeyboard(false)
    }
    end()
  }

  private static var assistiveTechnologyRunning: Bool {
    UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
  }

  /// Slides the keys' window `x` points from where the system keeps it,
  /// filling its screen. UIKit sets that window's frame on its own (coming
  /// back from the background, for one), and a frame set under a slide
  /// moves the window's center by the slide: once the slide ended, the keys
  /// stayed that far aside, the keyboard still up with little or none of it
  /// on screen and the composer floating above nothing. So each slide starts
  /// from the window's own place.
  private static func slide(_ keys: UIView, by x: CGFloat) {
    if let screen = (keys as? UIWindow)?.screen, keys.bounds.width == screen.bounds.width,
       keys.center.x != screen.bounds.midX {
      keys.center.x = screen.bounds.midX
    }
    let transform = x == 0 ? CGAffineTransform.identity : CGAffineTransform(translationX: x, y: 0)
    if keys.transform != transform { keys.transform = transform }
  }

  /// The system's keyboard window: not on any scene's list, only on UIKit's
  /// list of every window, its own included.
  private static func systemKeyboardWindow(on screen: UIScreen?) -> UIView? {
    PrivateAPI.remoteKeyboardWindow(on: screen)
  }

  private static func acceptsInputView(_ responder: UIResponder) -> Bool {
    responder is UITextView || responder is UITextField
  }

  private static func setInputView(_ view: UIView?, on responder: UIResponder) {
    if let text = responder as? UITextView {
      text.inputView = view
    } else if let text = responder as? UITextField {
      text.inputView = view
    }
  }

  /// Notification tokens, removed when the hold ends or goes away.
  nonisolated private final class Observers: @unchecked Sendable {
    var tokens: [NSObjectProtocol] = []

    func removeAll() {
      for token in tokens { NotificationCenter.default.removeObserver(token) }
      tokens.removeAll()
    }

    deinit { removeAll() }
  }

  /// Takes the keys' place with nothing. With any height the system draws
  /// the keyboard's backdrop behind it.
  private final class EmptyInputView: UIView {
    init() {
      super.init(frame: .zero)
      isUserInteractionEnabled = false
      isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  }
}

#if DEBUG
/// `-lab-drawer-keyboard-trace`: how the keys and the card kept together, as
/// the `drawer-keyboard-trace` element's value. `gap`: the widest the keys'
/// left edge strayed from the card's while they followed it. While the
/// keyboard left a card (a session chosen in the drawer): `keys`, the
/// furthest left the keys were drawn; `inset`, the card's largest bottom
/// safe area against `rest`, the window's; `composer`, how far the
/// composer's top moved on screen from the first frame the card closed onto
/// the incoming session; `frames`, how many frames were sampled. While the
/// card is away with its field focused (OC-528): `keysStray`, the furthest
/// the keys were drawn from the card's leading edge in the window while the
/// drawer rested open (keys left over the drawer rather than beside it; while
/// the card moves they may trail it by a frame). While the card is away:
/// `cardShort`, how far its bottom stood above the window's (a host
/// shrinking it for the keyboard). Each time the drawer opens from shut (OC-528): `openGap`, how far the gap between
/// the transcript's last row and the composer strayed in any frame from its
/// size as the card began to move; `openInset`, the card's bottom safe area
/// resting open against `openRest`, the window's; `opens`, how many openings
/// were measured; `openGapStep`, the gap's largest change in one frame. The
/// latest drag (`dragBegan`) until the card rests: `dragJump`, how far the
/// card was drawn from where the finger took it on its first frame;
/// `dragStep`, its largest move in one frame; `dragFrames`, how many frames
/// it moved (a snap rather than the finger or the spring: a large step in
/// few frames); `drags`, how many drags. The latest settle without a finger
/// (a row, the button, the scrim; `settleBegan`): `settles`, `settleFrames`
/// and `settleStep` likewise. The text selection being made: `selection`,
/// its length in characters; `selectionEndX` and `selectionEndY`, the middle
/// of its end caret in the window, where the end handle is dragged
/// (`selectionStartX` and `selectionStartY` likewise for its start).
@MainActor
enum DrawerKeyboardTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-drawer-keyboard-trace")

  private static var gap: CGFloat = 0
  private static var keysStray: CGFloat = 0
  private static var cardShort: CGFloat = 0
  private static var keysMin = CGFloat.infinity
  private static var inset: CGFloat = 0
  private static var rest: CGFloat = 0
  private static var composer: ClosedRange<CGFloat>?
  private static var frames = 0
  private static var openEdge: CGFloat?
  private static var isRestingOpen = false
  private static var restCardFrame: CGRect?
  private static var searchCard: CGFloat = 0
  private static var searchInset: CGFloat = 0
  private static var searchRest: CGFloat = 0
  private static var searchComposerRange: ClosedRange<CGFloat>?
  private static var searchTranscriptRange: ClosedRange<CGFloat>?
  private static var openGap: CGFloat = 0
  private static var openGapStart: CGFloat?
  private static var openInset: CGFloat = 0
  private static var openRest: CGFloat = 0
  private static var opens = 0
  private static var openGapStep: CGFloat = 0
  private static var openComposerStep: CGFloat = 0
  private static var openRowStep: CGFloat = 0
  private static var lastEdges: (row: CGFloat, composer: CGFloat, card: CGFloat)?
  private static var lastSampleTime: CFTimeInterval = 0
  private static var openHitch: CGFloat = 0
  private static var openGapRate: CGFloat = 0
  private static var lastGap: CGFloat?
  private static var dragStart: CGFloat?
  private static var dragJump: CGFloat = 0
  private static var dragStep: CGFloat = 0
  private static var dragFrames = 0
  private static var drags = 0
  private static var settling = false
  private static var settles = 0
  private static var settleFrames = 0
  private static var settleStep: CGFloat = 0

  /// The card is about to settle open or shut on its own, from `offset`.
  static func settleBegan(at offset: CGFloat) {
    guard isEnabled else { return }
    settles += 1
    settling = true
    settleFrames = 0
    settleStep = 0
    lastCardMinX = offset
  }
  private static var lastCardMinX: CGFloat = 0

  /// A drag on the drawer began with the card drawn at `offset`.
  static func dragBegan(at offset: CGFloat) {
    guard isEnabled else { return }
    drags += 1
    dragStart = offset
    dragJump = 0
    dragStep = 0
    dragFrames = 0
    lastCardMinX = offset
  }
  private static var wasShut = true
  private static weak var openComposer: UIView?
  private static weak var openScroll: UIScrollView?
  private static var trace = LabTraceWindow(identifier: "drawer-keyboard-trace", label: "Drawer keyboard trace")
  private static weak var hold: DrawerKeyboardHold?
  private static weak var card: UIView?
  private static weak var content: UIView?
  private static var link: CADisplayLink?
  private static var selection = 0
  private static var selectionFrame = 0
  private static weak var selectionInput: (UIView & UITextInput)?
  private static var selectionEnd = CGPoint.zero
  private static var selectionStart = CGPoint.zero

  static func sample(hold: DrawerKeyboardHold, card: UIView, content: UIView, isRestingOpen: Bool = false) {
    guard isEnabled, let appWindow = card.window else { return }
    trace.install(in: appWindow)
    self.hold = hold
    self.card = card
    self.content = content
    self.isRestingOpen = isRestingOpen
    if link == nil {
      // Every frame, not only the card's: the keyboard goes on leaving after
      // the card has come to rest.
      let link = DisplayLinkTarget.link { _ in
        guard let hold = Self.hold, let card = Self.card, let content = Self.content else { return }
        sample(hold: hold, card: card, content: content, isRestingOpen: Self.isRestingOpen)
      }
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
      self.link = link
    }
    sampleSelection(window: appWindow, content: content)
    let cardMinX = card.frame.minX
    sampleOpening(card: card, content: content, window: appWindow, isRestingOpen: isRestingOpen)
    if let keys = hold.followingKeys, cardMinX > 0.5 {
      gap = max(gap, abs(keys.frame.minX - cardMinX))
    }
    sampleKeysBesideCard(card: card, window: appWindow, hold: hold)
    if isRestingOpen, hold.leaving == nil {
      if restCardFrame == nil {
        restCardFrame = card.frame
        searchCard = 0
        searchInset = 0
        searchRest = 0
        searchComposerRange = nil
        searchTranscriptRange = nil
      }
      let base = restCardFrame ?? card.frame
      searchCard = max(
        searchCard,
        abs(card.frame.minX - base.minX),
        abs(card.frame.minY - base.minY),
        abs(card.frame.width - base.width),
        abs(card.frame.height - base.height)
      )
      if !hold.isHolding {
        searchInset = max(searchInset, content.safeAreaInsets.bottom)
        searchRest = appWindow.safeAreaInsets.bottom
        if let composerView = openComposer ?? find(UITextView.self, in: content) {
          openComposer = composerView
          let top = composerView.convert(composerView.bounds, to: card).minY
          searchComposerRange = searchComposerRange.map { min($0.lowerBound, top)...max($0.upperBound, top) } ?? top...top
        }
        if let scrollView = openScroll ?? find(UICollectionView.self, in: content) {
          openScroll = scrollView
          let bottom = scrollView.contentOffset.y + scrollView.contentInset.bottom
          searchTranscriptRange = searchTranscriptRange.map { min($0.lowerBound, bottom)...max($0.upperBound, bottom) } ?? bottom...bottom
        }
      }
    } else {
      restCardFrame = nil
      openComposer = nil
      openScroll = nil
    }
    if let leaving = hold.leaving {
      frames += 1
      if let keys = leaving.keys, keys.transform != .identity {
        keysMin = min(keysMin, keys.frame.minX)
      }
      inset = max(inset, content.safeAreaInsets.bottom)
      rest = appWindow.safeAreaInsets.bottom
      // From the first frame the card closes onto the incoming session.
      let restingOpen = openEdge ?? cardMinX
      openEdge = restingOpen
      if cardMinX < restingOpen - 0.5, let field = leaving.field, field.window != nil,
         let layer = field.layer.presentation(), let windowLayer = appWindow.layer.presentation() {
        let top = layer.convert(layer.bounds, to: windowLayer).minY
        composer = composer.map { min($0.lowerBound, top)...max($0.upperBound, top) } ?? top...top
      }
    } else {
      // The link runs on with the card shut: a text selection is sampled too.
      openEdge = nil
    }
    publish()
  }

  private static func sampleKeysBesideCard(card: UIView, window: UIWindow, hold: DrawerKeyboardHold) {
    let drawn = card.layer.presentation() ?? card.layer
    guard let windowLayer = window.layer.presentation() else { return }
    let frame = drawn.convert(drawn.bounds, to: windowLayer)
    guard frame.minX > 0.5 else { return }
    cardShort = max(cardShort, window.bounds.height - frame.maxY)
    guard isRestingOpen, let field = UIResponder.current as? UIView, field.isDescendant(of: card), !hold.keysAway,
          let keys = PrivateAPI.remoteKeyboardWindow(on: window.screen), !keys.isHidden
    else { return }
    keysStray = max(keysStray, abs(keys.frame.minX - frame.minX))
  }

  private static func sampleSelection(window: UIWindow, content: UIView) {
    func selecting(_ view: UIView?) -> (UIView & UITextInput)? {
      guard let input = view as? (UIView & UITextInput), input.window === window,
            let range = input.selectedTextRange, !range.isEmpty else { return nil }
      return input
    }
    func find(in root: UIView) -> (UIView & UITextInput)? {
      if let input = selecting(root) { return input }
      for child in root.subviews where !child.isHidden {
        if let input = find(in: child) { return input }
      }
      return nil
    }
    selectionFrame += 1
    // SwiftUI's selectable text needn't be first responder; the tree walk
    // runs every tenth frame.
    let found = selecting(UIResponder.current as? UIView) ?? (selectionFrame % 10 == 0 ? find(in: content) : selectionInput)
    selectionInput = found
    guard let input = selecting(found), let range = input.selectedTextRange else {
      selection = 0
      return
    }
    selection = input.offset(from: range.start, to: range.end)
    // A caret off screen (a reply leaf scrolled away) has no place: zero.
    let caret = input.caretRect(for: range.end)
    selectionEnd = caret.isNull ? .zero : input.convert(CGPoint(x: caret.midX, y: caret.midY), to: window)
    let startCaret = input.caretRect(for: range.start)
    selectionStart = startCaret.isNull ? .zero : input.convert(CGPoint(x: startCaret.midX, y: startCaret.midY), to: window)
  }

  /// From the frame the card leaves shut: the transcript's last row against
  /// the composer, as drawn.
  private static func sampleOpening(card: UIView, content: UIView, window: UIWindow, isRestingOpen: Bool) {
    let cardMinX = card.frame.minX
    let shut = cardMinX <= 0.5
    defer {
      wasShut = shut
      lastCardMinX = cardMinX
    }
    if settling {
      let step = abs(cardMinX - lastCardMinX)
      settleStep = max(settleStep, step)
      if step > 0.01 { settleFrames += 1 }
      if settleFrames > 0, isRestingOpen || shut { settling = false }
    }
    if let start = dragStart {
      if dragFrames == 0 { dragJump = abs(cardMinX - start) }
      dragStep = max(dragStep, abs(cardMinX - lastCardMinX))
      if abs(cardMinX - lastCardMinX) > 0.01 { dragFrames += 1 }
      if isRestingOpen || (shut && dragFrames > 0) { dragStart = nil }
    }
    if shut {
      openGapStart = nil
      return
    }
    if wasShut {
      opens += 1
      openGapStart = nil
      lastGap = nil
      lastEdges = nil
    }
    if isRestingOpen {
      openInset = content.safeAreaInsets.bottom
      openRest = window.safeAreaInsets.bottom
    }
    guard let edges = drawnEdges(in: content, window: window) else { return }
    let gap = edges.composer - edges.row
    let cardX = card.layer.presentation()?.frame.minX ?? card.frame.minX
    if let last = lastEdges, abs(cardX - last.card) < 400 {
      openComposerStep = max(openComposerStep, abs(edges.composer - last.composer))
      openRowStep = max(openRowStep, abs(edges.row - last.row))
    }
    lastEdges = (edges.row, edges.composer, cardX)
    let now = CACurrentMediaTime()
    let frames = max(1, (now - lastSampleTime) * 60)
    defer {
      lastGap = gap
      lastSampleTime = now
    }
    if let lastGap {
      openGapStep = max(openGapStep, abs(gap - lastGap))
      openGapRate = max(openGapRate, abs(gap - lastGap) / frames)
      openHitch = max(openHitch, (now - lastSampleTime) * 1000)
    }
    guard let start = openGapStart else {
      openGapStart = gap
      return
    }
    openGap = max(openGap, abs(gap - start))
  }

  /// The composer's top less the transcript's last row's bottom, both as
  /// drawn this frame.
  private static func drawnEdges(in content: UIView, window: UIWindow) -> (row: CGFloat, composer: CGFloat)? {
    guard let list = find(UICollectionView.self, in: content), let windowLayer = window.layer.presentation() else { return nil }
    let section = list.numberOfSections - 1
    guard section >= 0, list.numberOfItems(inSection: section) > 0,
          let last = list.cellForItem(at: IndexPath(item: list.numberOfItems(inSection: section) - 1, section: section)),
          let row = last.layer.presentation(),
          let composer = find(ImagePasteTextView.self, in: content)?.layer.presentation()
    else { return nil }
    let rowBottom = row.convert(row.bounds, to: windowLayer).maxY
    let composerTop = composer.convert(composer.bounds, to: windowLayer).minY
    return (rowBottom, composerTop)
  }

  private static func find<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
    if let match = root as? T { return match }
    for subview in root.subviews {
      if let match = find(type, in: subview) { return match }
    }
    return nil
  }

  private static func publish() {
    let format = { (value: CGFloat) in String(format: "%.1f", value) }
    trace.value = [
      "gap=\(format(gap))",
      "keysStray=\(format(keysStray))",
      "cardShort=\(format(cardShort))",
      "keys=\(keysMin.isFinite ? format(keysMin) : "none")",
      "inset=\(format(inset))",
      "rest=\(format(rest))",
      "composer=\(composer.map { format($0.upperBound - $0.lowerBound) } ?? "none")",
      "frames=\(frames)",
      "searchCard=\(format(searchCard))",
      "searchInset=\(format(searchInset))",
      "searchRest=\(format(searchRest))",
      "searchComposer=\(searchComposerRange.map { format($0.upperBound - $0.lowerBound) } ?? "none")",
      "searchTranscript=\(searchTranscriptRange.map { format($0.upperBound - $0.lowerBound) } ?? "none")",
      "openGap=\(format(openGap))",
      "openInset=\(format(openInset))",
      "openRest=\(format(openRest))",
      "opens=\(opens)",
      "selection=\(selection)",
      "selectionEndX=\(format(selectionEnd.x))",
      "selectionEndY=\(format(selectionEnd.y))",
      "selectionStartX=\(format(selectionStart.x))",
      "selectionStartY=\(format(selectionStart.y))",
      "openGapStep=\(format(openGapStep))",
      "openComposerStep=\(format(openComposerStep))",
      "openRowStep=\(format(openRowStep))",
      "openGapRate=\(format(openGapRate))",
      "openHitch=\(format(openHitch))",
      "dragJump=\(format(dragJump))",
      "dragStep=\(format(dragStep))",
      "dragFrames=\(dragFrames)",
      "drags=\(drags)",
      "settles=\(settles)",
      "settleFrames=\(settleFrames)",
      "settleStep=\(format(settleStep))",
    ].joined(separator: " ")
  }
}
#endif

extension UIResponder {
  private static weak var found: UIResponder?

  /// The first responder, asked through the responder chain. A walk of
  /// the view tree would query SwiftUI's hosting views for focus, which
  /// re-enters their graph when the drawer settles inside a SwiftUI update.
  static var current: UIResponder? {
    found = nil
    UIApplication.shared.sendAction(#selector(recordAsFirstResponder), to: nil, from: nil, for: nil)
    defer { found = nil }
    return found
  }

  @objc private func recordAsFirstResponder() {
    UIResponder.found = self
  }
}

/// Single gate for private Core Animation and UIKit lookups: availability
/// check, runtime kill switch (`private-apis-disabled` in UserDefaults,
/// `-disable-private-apis` launch argument, `OPENCODE_DISABLE_PRIVATE_APIS=1`,
/// or `PrivateAPI.$disabledOverride`), and `AppLog.app` logging on use or
/// lookup failure. Callers keep their existing fallbacks when `nil` is returned.
#if APP_STORE
/// The App Store build compiles every private lookup out (docs/releasing.md):
/// no names, selectors or log strings reach its binary, and every caller takes
/// its public fallback.
nonisolated enum PrivateAPI {
  @TaskLocal static var disabledOverride: Bool?
  static var isDisabled: Bool { true }
  static var isVariableBlurAvailable: Bool { false }
  static func makeVariableBlurFilter() -> NSObject? { nil }
  @MainActor static var isRemoteKeyboardWindowAvailable: Bool { false }
  @MainActor static func remoteKeyboardWindow(on screen: UIScreen?) -> UIView? { nil }
}
#else
nonisolated enum PrivateAPI {
  static let defaultsKey = "private-apis-disabled"
  @TaskLocal static var disabledOverride: Bool?

  private static let launchDisabled: Bool = {
    let process = ProcessInfo.processInfo
    return process.arguments.contains("-disable-private-apis")
      || process.environment["OPENCODE_DISABLE_PRIVATE_APIS"] == "1"
  }()
  private static let loggedEvents = Mutex<Set<String>>([])
  private static let variableBlurSupported = instantiateVariableBlurFilter() != nil

  static var isDisabled: Bool {
    if let disabledOverride { return disabledOverride }
    return launchDisabled || UserDefaults.standard.bool(forKey: defaultsKey)
  }

  static var isVariableBlurAvailable: Bool {
    if isDisabled {
      logOnce("variableBlur:disabled", notice: false, "private_api name=variableBlur status=disabled")
      return false
    }
    guard variableBlurSupported else {
      logOnce("variableBlur:unavailable", notice: true, "private_api name=variableBlur status=unavailable")
      return false
    }
    return true
  }

  static func makeVariableBlurFilter() -> NSObject? {
    guard isVariableBlurAvailable else { return nil }
    guard let filter = instantiateVariableBlurFilter() else {
      logOnce("variableBlur:unavailable", notice: true, "private_api name=variableBlur status=unavailable")
      return nil
    }
    logOnce("variableBlur:used", notice: false, "private_api name=variableBlur status=used")
    return filter
  }

  @MainActor
  static var isRemoteKeyboardWindowAvailable: Bool {
    if isDisabled {
      logOnce("UIRemoteKeyboardWindow:disabled", notice: false, "private_api name=UIRemoteKeyboardWindow status=disabled")
      return false
    }
    let selector = NSSelectorFromString("allWindowsIncludingInternalWindows:onlyVisibleWindows:")
    guard UIWindow.responds(to: selector) else {
      logOnce("UIRemoteKeyboardWindow:unavailable", notice: true, "private_api name=UIRemoteKeyboardWindow status=unavailable")
      return false
    }
    return true
  }

  @MainActor
  static func remoteKeyboardWindow(on screen: UIScreen?) -> UIView? {
    guard isRemoteKeyboardWindowAvailable else { return nil }
    let selector = NSSelectorFromString("allWindowsIncludingInternalWindows:onlyVisibleWindows:")
    typealias AllWindows = @convention(c) (AnyClass, Selector, ObjCBool, ObjCBool) -> Unmanaged<AnyObject>?
    let allWindows = unsafeBitCast(UIWindow.method(for: selector), to: AllWindows.self)
    guard let windows = allWindows(UIWindow.self, selector, true, false)?.takeUnretainedValue() as? [UIWindow] else {
      logOnce("UIRemoteKeyboardWindow:unavailable", notice: true, "private_api name=UIRemoteKeyboardWindow status=unavailable")
      return nil
    }
    let keyboards = windows.filter { NSStringFromClass(type(of: $0)) == "UIRemoteKeyboardWindow" && !$0.isHidden }
    guard let window = keyboards.first(where: { $0.screen === screen }) ?? keyboards.first else {
      logOnce("UIRemoteKeyboardWindow:not_found", notice: false, "private_api name=UIRemoteKeyboardWindow status=not_found")
      return nil
    }
    logOnce("UIRemoteKeyboardWindow:used", notice: false, "private_api name=UIRemoteKeyboardWindow status=used")
    return window
  }

  private static func instantiateVariableBlurFilter() -> NSObject? {
    guard let type = NSClassFromString(["CA", "Filter"].joined()) as? NSObject.Type else { return nil }
    let selector = NSSelectorFromString(["filter", "With", "Type:"].joined())
    guard type.responds(to: selector) else { return nil }
    return type.perform(selector, with: "variableBlur")?.takeUnretainedValue() as? NSObject
  }

  private static func logOnce(_ key: String, notice: Bool, _ message: @autoclosure () -> String) {
    guard loggedEvents.withLock({ $0.insert(key).inserted }) else { return }
    if notice {
      AppLog.app.notice(message())
    } else {
      AppLog.app.info(message())
    }
  }
}
#endif

/// Whether closing the drawer gives the keyboard back to the composer that
/// had it when the drawer opened.
enum DrawerKeyboard {
  /// The session the drawer closes onto: one just chosen in it, which may
  /// still be loading behind the old session's card, else the one shown.
  static func closingSession(chosen: String?, shown: String?) -> String? {
    chosen ?? shown
  }

  /// Only on the same session, with no sheet over it. A draft (`nil`) keeps
  /// its own focus, so New Session behaves as it always has.
  static func restoresFocus(openedOn: String?, closedOn: String?, sheetPresented: Bool) -> Bool {
    guard !sheetPresented else { return false }
    guard let closedOn else { return true }
    return openedOn == closedOn
  }
}
