import SwiftUI
import UIKit

/// A screen pushed over the session (a subagent, or a web page), keyed by
/// its identity.
struct SessionStackPage {
  let id: Int
  let view: AnyView
  /// While true the stack's back pan stands aside on this page: a web page
  /// with its own history goes back through it with the web view's own edge
  /// swipe first, as Safari does.
  var yieldsBackSwipe: () -> Bool = { false }
}

/// Subagent screens pushed over the session inside the drawer's card, like a
/// navigation stack: a push slides the new screen in from the trailing edge
/// over its parent, which parallaxes and dims beneath; the back pan
/// (`BackPanGestureRecognizer`, from anywhere, under `BackSwipeRules`)
/// follows the finger and settles on the drawer's spring.
///
/// Covered screens stay mounted and in the window, only hidden once a
/// transition lands, so their transcript keeps its scroll position and
/// their tasks never end and restart (as a navigation push's disappearance
/// would): going back is instant.
@MainActor
final class SessionPageStack: NSObject {
  private final class Page {
    let id: Int
    let host: UIHostingController<AnyView>
    var yieldsBackSwipe: () -> Bool
    init(id: Int, host: UIHostingController<AnyView>, yieldsBackSwipe: @escaping () -> Bool) {
      self.id = id
      self.host = host
      self.yieldsBackSwipe = yieldsBackSwipe
    }
  }

  private unowned let owner: UIViewController
  private unowned let card: UIView
  private unowned let root: UIView
  /// Pages sit below this view (the drawer's scrim).
  private unowned let ceiling: UIView
  private var pages: [Page] = []
  private let dim = UIView()
  private let spring = BackSwipeSpring()
  /// The top page's leading edge: 0 in place, the card's width off screen.
  private var offset: CGFloat = 0
  private var dragStart: CGFloat = 0
  /// Pages already taken off by the reader, waiting for the state to follow.
  private var poppedIDs: Set<Int> = []
  /// What the running spring does when it lands (or is cut short).
  private var landing: (() -> Void)?
  /// Bumped whenever a transition takes over `landing` or lands it, so a
  /// superseded spring or fade never lands its successor.
  private var transitionGeneration = 0
  /// A pop is animating out; the back pan waits for it.
  private var isPopping = false
  /// The top changed since the stack last rested: VoiceOver moves to it.
  private var topChanged = false
  /// A pop whose page has already left (off the edge or faded out) but never
  /// landed. Page touches themselves belong to the drawer's watch, which
  /// knows when it suspended them.
  lazy var touchRecovery = TouchRecovery(owner: .browser, inspect: { [weak self] in
    guard let self, TouchRecovery.active(card), isEnabled(), isPopping, let top = pages.last,
          pan.state != .began, pan.state != .changed else { return nil }
    let drawn = top.host.view.layer.presentation()?.frame ?? top.host.view.frame
    guard drawn.minX >= card.bounds.width - 1 || TouchRecovery.invisible(top.host.view) else { return nil }
    return .init(.transition, top.host)
  }, release: { [weak self] in self?.finishTransition() })
  lazy var backPanRecovery = TouchRecovery.strandedPan(owner: .browser) { [weak self] in self?.pan }
  /// A push or pop took over while the reader was dragging: the rest of
  /// that drag is ignored.
  private var dragSuperseded = false
  private(set) lazy var pan: BackPanGestureRecognizer = {
    let pan = BackPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    pan.isActive = { [weak self] in
      self.map { $0.canGoBack && !$0.isPopping && $0.isEnabled() && $0.pages.last?.yieldsBackSwipe() != true } ?? false
    }
    pan.exclusionRoot = { [weak self] in self?.pages.last?.host.view }
    return pan
  }()

  var reducedMotion = false
  /// The reader went back until `depth` pages remain.
  var onPopped: (Int) -> Void = { _ in }
  /// Whether the back pan may run (not under the open drawer or Catch Up).
  var isEnabled: () -> Bool = { true }
  /// A push or pop moved the screen on top.
  var onTopChanged: () -> Void = {}

  static let parallax = SettingsPresentation.parallax
  static let dimAlpha = SettingsPresentation.dim

  var depth: Int { pages.count }
  var canGoBack: Bool { !pages.isEmpty }
  /// The screen on top, the session's at the root.
  var topView: UIView { pages.last?.host.view ?? root }
  /// Every page's view, the session's first.
  var allViews: [UIView] { [root] + pages.map(\.host.view) }
  /// For a dead drag's log: flags and the back pan's state only.
  var stateSummary: String {
    "depth=\(pages.count) popping=\(isPopping) offset=\(Int(offset)) landing=\(landing != nil) popped=\(poppedIDs.count) backPan=\(TouchProbeFormat.stateName(pan.state)) rootHidden=\(root.isHidden) rootInteractive=\(root.isUserInteractionEnabled)"
  }

  init(owner: UIViewController, card: UIView, root: UIView, ceiling: UIView) {
    self.owner = owner
    self.card = card
    self.root = root
    self.ceiling = ceiling
    super.init()
    _ = touchRecovery
    _ = backPanRecovery
    dim.backgroundColor = .black
    dim.alpha = 0
    dim.isUserInteractionEnabled = false
    dim.isAccessibilityElement = false
    card.addGestureRecognizer(pan)
  }

  /// Matches the pages to `items`, bottom first: new ones push (the last
  /// with the push motion), missing ones pop (the top with the pop motion),
  /// and pages that stay take their new view.
  func update(_ items: [SessionStackPage]) {
    poppedIDs.formIntersection(items.map(\.id))
    let wanted = items.filter { !poppedIDs.contains($0.id) }
    var common = 0
    while common < pages.count, common < wanted.count, pages[common].id == wanted[common].id {
      pages[common].host.rootView = wanted[common].view
      pages[common].yieldsBackSwipe = wanted[common].yieldsBackSwipe
      common += 1
    }
    let leaving = Array(pages[common...])
    let arriving = Array(wanted[common...])
    guard !leaving.isEmpty || !arriving.isEmpty else { return }
    // The top is already animating out: an update meanwhile (the call
    // retargeting, a streamed batch) lets it finish rather than snapping it off.
    if isPopping, arriving.isEmpty, leaving.count == 1, leaving[0] === pages.last { return }
    let animated = owner.view.window != nil
    if arriving.isEmpty {
      pop(to: common, animated: animated)
      return
    }
    // A replacement (rare: the stack changed under a transition) lands at once.
    finishTransition()
    // A pop landing just now has taken its page off already.
    for page in leaving where pages.contains(where: { $0 === page }) { remove(page) }
    pages.removeAll { page in leaving.contains { $0 === page } }
    for (index, item) in arriving.enumerated() {
      push(item, animated: animated && index == arriving.count - 1)
    }
  }

  /// VoiceOver's escape and the back button go back one level.
  @discardableResult
  func popTop() -> Bool {
    guard canGoBack, !isPopping else { return false }
    let id = pages[pages.count - 1].id
    poppedIDs.insert(id)
    pop(to: pages.count - 1, animated: true) { [weak self] in self?.onPopped(self?.pages.count ?? 0) }
    return true
  }

  private func push(_ item: SessionStackPage, animated: Bool) {
    supersedeDrag()
    let host = UIHostingController(rootView: item.view)
    host.view.backgroundColor = ThemePalette.uiCanvas
    host.view.insetsLayoutMarginsFromSafeArea = false
    host.view.frame = card.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    // A cheap shadow: the path is the page's rect.
    host.view.layer.shadowColor = UIColor.black.cgColor
    host.view.layer.shadowRadius = 10
    host.view.layer.shadowOffset = .zero
    owner.addChild(host)
    card.insertSubview(host.view, belowSubview: ceiling)
    host.didMove(toParent: owner)
    // The parent gives up the keyboard, as a navigation push does.
    topView.endEditing(true)
    pages.append(Page(id: item.id, host: host, yieldsBackSwipe: item.yieldsBackSwipe))
    topChanged = true
    onTopChanged()
    let width = card.bounds.width
    guard animated, width > 0 else {
      offset = 0
      layoutPages()
      settleAtRest()
      return
    }
    if reducedMotion {
      offset = 0
      layoutPages()
      host.view.alpha = 0
      let generation = beginTransition { [weak self] in self?.settleAtRest() }
      Motion.reduced.animate(reduceMotion: true, animations: { host.view.alpha = 1 }, completion: { [weak self] _ in
        self?.land(generation)
      })
      return
    }
    offset = width
    layoutPages()
    animate(to: 0) { [weak self] in self?.settleAtRest() }
  }

  /// Takes pages off until `depth` remain; only the top one animates.
  private func pop(to depth: Int, animated: Bool, completion: @escaping () -> Void = {}) {
    supersedeDrag()
    // A transition still running lands first, so the count below is what stays.
    finishTransition()
    guard pages.count > depth else { return completion() }
    // Pages below the top that are going too leave at once.
    while pages.count > depth + 1 {
      remove(pages.remove(at: pages.count - 2))
    }
    let top = pages[pages.count - 1]
    let width = card.bounds.width
    let finish = takeOff(top, then: completion)
    guard animated, width > 0 else { return finish() }
    revealBeneath()
    isPopping = true
    if reducedMotion {
      let generation = beginTransition(landing: finish)
      Motion.reduced.animate(reduceMotion: true, animations: { top.host.view.alpha = 0 }, completion: { [weak self] _ in
        self?.land(generation)
      })
      return
    }
    animate(to: width, then: finish)
  }

  /// Removes `top` once it has left, and rests on the page beneath.
  private func takeOff(_ top: Page, then completion: @escaping () -> Void) -> () -> Void {
    { [weak self] in
      guard let self else { return }
      self.isPopping = false
      self.remove(top)
      self.pages.removeAll { $0 === top }
      self.offset = 0
      self.topChanged = true
      self.layoutPages()
      self.settleAtRest()
      self.onTopChanged()
      completion()
    }
  }

  /// Moves the top page toward `target` on the drawer's spring, then lands.
  private func animate(to target: CGFloat, velocity: CGFloat = 0, then land: @escaping () -> Void) {
    let width = card.bounds.width
    let generation = beginTransition(landing: land)
    spring.run(from: offset, to: target, velocity: velocity, bounds: 0...max(width, 0), step: { [weak self] in
      self?.offset = $0
      self?.layoutPages()
    }, settled: { [weak self] in
      self?.land(generation)
    })
  }

  /// Makes `landing` the running transition's; returns its generation.
  private func beginTransition(landing: @escaping () -> Void) -> Int {
    transitionGeneration += 1
    self.landing = landing
    return transitionGeneration
  }

  /// The transition `generation` finished: lands it, unless another has
  /// taken over or landed it since.
  private func land(_ generation: Int) {
    guard generation == transitionGeneration, let land = landing else { return }
    landing = nil
    land()
  }

  private func remove(_ page: Page) {
    page.host.willMove(toParent: nil)
    page.host.view.removeFromSuperview()
    page.host.removeFromParent()
  }

  /// A drag in progress gives way to a push or pop the app makes.
  private func supersedeDrag() {
    guard pan.state == .began || pan.state == .changed else { return }
    dragSuperseded = true
    pan.isEnabled = false
    pan.isEnabled = true
  }

  /// A transition still running lands where it was going.
  func finishTransition() {
    spring.stop()
    transitionGeneration += 1
    guard let land = landing else { return }
    landing = nil
    offset = 0
    land()
  }

  // MARK: The back pan

  @objc private func handlePan(_ pan: BackPanGestureRecognizer) {
    backPan(pan.state, translation: pan.fingerTranslation, velocity: pan.state == .ended ? pan.velocity(in: card).x : 0)
  }

  /// The back pan's events by value, so tests can drive them.
  func backPan(_ state: UIGestureRecognizer.State, translation: CGFloat, velocity: CGFloat = 0) {
    let width = card.bounds.width
    if dragSuperseded {
      if state != .began, state != .changed { dragSuperseded = false }
      return
    }
    guard width > 0, canGoBack else { return }
    // A finger already down as a pop began is recognized only now: the pop
    // owns the page until it lands, so this drag is ignored. Taking the page
    // would drop the pop's landing and leave it popping for good.
    if state == .began, isPopping {
      let depth = pages.count
      AppLog.app.info("page_stack_back_drag_ignored reason=popping depth=\(depth)")
      dragSuperseded = true
      return
    }
    switch state {
    case .began:
      // Caught mid-push: the drag takes the page from where it is.
      spring.stop()
      transitionGeneration += 1
      landing = nil
      dragStart = offset
      revealBeneath()
      topView.endEditing(true)
      offset = min(max(dragStart + translation, 0), width)
      layoutPages()
    case .changed:
      offset = min(max(dragStart + translation, 0), width)
      layoutPages()
    case .ended, .cancelled, .failed:
      let goesBack = state == .ended && MotionRelease.shouldCommit(translation: offset, velocity: velocity, distance: width)
      if goesBack, let top = pages.last {
        poppedIDs.insert(top.id)
        let finish = takeOff(top) { [weak self] in self?.onPopped(self?.pages.count ?? 0) }
        guard !reducedMotion else { return finish() }
        isPopping = true
        animate(to: width, velocity: velocity, then: finish)
      } else {
        guard !reducedMotion else {
          offset = 0
          layoutPages()
          return settleAtRest()
        }
        animate(to: 0, velocity: velocity) { [weak self] in self?.settleAtRest() }
      }
    default:
      break
    }
  }

  // MARK: Layout

  /// The screen beneath the top shows (for a pop or a drag back).
  private func revealBeneath() {
    let views = allViews
    guard views.count > 1 else { return }
    let beneath = views[views.count - 2]
    beneath.isHidden = false
    beneath.accessibilityElementsHidden = true
    if dim.superview !== card || dim.superview == nil {
      dim.frame = card.bounds
      dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
    card.insertSubview(dim, aboveSubview: beneath)
    layoutPages()
  }

  /// The top page at `offset`, the one beneath parallaxing and dimming with it.
  private func layoutPages() {
    let views = allViews
    let width = max(card.bounds.width, 1)
    let progress = min(max(offset / width, 0), 1)
    for (index, view) in views.enumerated() {
      if index == views.count - 1 {
        view.transform = CGAffineTransform(translationX: offset, y: 0)
        view.layer.shadowOpacity = pages.isEmpty || reducedMotion ? 0 : Float(0.18 * (1 - progress))
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath
      } else if index == views.count - 2 {
        view.transform = CGAffineTransform(translationX: reducedMotion ? 0 : -width * Self.parallax * (1 - progress), y: 0)
      } else {
        view.transform = .identity
      }
    }
    dim.alpha = reducedMotion ? 0 : Self.dimAlpha * (1 - progress)
  }

  /// At rest: only the top screen shows, takes touches, and reaches
  /// VoiceOver; those beneath stay mounted but hidden.
  private func settleAtRest() {
    let views = allViews
    for (index, view) in views.enumerated() {
      let isTop = index == views.count - 1
      view.isHidden = !isTop
      view.alpha = 1
      view.accessibilityElementsHidden = !isTop
      if !isTop { view.transform = .identity }
    }
    dim.removeFromSuperview()
    views.last?.transform = .identity
    views.last?.layer.shadowOpacity = 0
    if topChanged {
      topChanged = false
      UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
  }
}
