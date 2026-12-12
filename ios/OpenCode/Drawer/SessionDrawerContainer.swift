import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Owns every per-frame drawer value outside SwiftUI so dragging does not
/// invalidate `HomeView` or rebuild its session hierarchy.
/// UIKit transforms the already-rendered card directly and notifies SwiftUI
/// only when the drawer settles.
///
/// During catch-up the same card, with the same hosted `SessionView`, insets
/// into a swipeable stack above the catch-up chrome.
struct SessionDrawerContainer<Content: View, Drawer: View, Chrome: View, Behind: View>: UIViewControllerRepresentable {
  @Binding var isPresented: Bool
  let width: CGFloat
  /// Where the drawer is a sidebar beside the card (iPad), whether it shows:
  /// the card stays put and narrows to make room, and only catch-up's card
  /// swipes remain. `nil` slides the phone's drawer under the card.
  var sidebarShown: Bool?
  let reducedMotion: Bool
  let content: Content
  let drawer: Drawer
  let chrome: Chrome
  /// The card behind the open one: the given session, or nothing.
  let preview: (String?) -> Behind
  let catchUp: CatchUpStage?
  let catchUpProxy: CatchUpStageProxy
  var catchUpTuning = CatchUpLayoutTuning()
  /// The drawer visually arrived open (`true`) or shut, away from where it
  /// last rested.
  var onArrived: (Bool) -> Void = { _ in }
  /// A release or tap commits to the other side: play its haptic now.
  var onCommitted: () -> Void = {}
  /// A touch that may move the drawer began: warm up its haptic.
  var onTouchDown: () -> Void = {}
  /// A drag on the open drawer toward the card, which reveals the rows' times.
  var onReveal: (DrawerRevealPhase) -> Void = { _ in }
  /// The window's bottom safe area, never the keyboard's, for the drawer's
  /// New Session and Settings (OC-528).
  var onWindowBottomInset: (CGFloat) -> Void = { _ in }
  /// The session the card shows, or is about to show once a session chosen
  /// in the drawer has loaded (`nil` for a draft). A drawer that closes on
  /// another session than it opened on leaves the keyboard down.
  var contentSessionID: String?
  /// Subagents pushed over the session, bottom first (`SessionPageStack`).
  var pages: [SessionStackPage] = []
  /// Settings or What’s New is over Home: it takes the status bar's tap.
  var isCovered = false
  /// Settings or What’s New covers Home completely and at rest, pausing the
  /// card's running animations (`setScreenCovered`).
  var settingsCover: SettingsCover?
  /// The reader went back until `depth` pages remain.
  var onPagesPopped: (Int) -> Void = { _ in }

  func makeUIViewController(context: Context) -> SessionDrawerViewController<Content, Drawer, Chrome, Behind> {
    let controller = SessionDrawerViewController(
      content: content,
      drawer: drawer,
      chrome: chrome,
      preview: preview,
      width: width,
      reducedMotion: reducedMotion,
      isPresented: isPresented
    )
    connect(to: controller)
    controller.sidebarShown = sidebarShown
    controller.loadViewIfNeeded()
    controller.updateCatchUp(catchUp, animated: false)
    controller.pageStack.onPopped = onPagesPopped
    controller.pageStack.update(pages)
    return controller
  }

  func updateUIViewController(
    _ controller: SessionDrawerViewController<Content, Drawer, Chrome, Behind>,
    context: Context
  ) {
    connect(to: controller)
    controller.update(
      content: content,
      drawer: drawer,
      chrome: chrome,
      isCatchingUp: catchUp != nil,
      preview: preview,
      width: width,
      reducedMotion: reducedMotion,
      transaction: context.transaction
    )
    // Before `setPresented`: leaving Catch Up for the open drawer is the
    // stack's own exit, not an opening to feel.
    // Under Reduce Motion the mode changes cross-fade (`Motion.reduced`).
    controller.updateCatchUp(catchUp, returnsToDrawer: isPresented, animated: true)
    controller.applyCatchUpTuning(catchUpTuning)
    controller.pageStack.update(pages)
    controller.pagesChanged()
    controller.setSidebar(sidebarShown, animated: true)
    // Every programmatic open and close animates (Reduce Motion cross-fades
    // in `settle`) unless the update disables animations: an update in a
    // pass without the caller's animation still slides, never snaps (OC-528).
    controller.setPresented(isPresented, animated: !context.transaction.disablesAnimations)
  }

  static func dismantleUIViewController(
    _ controller: SessionDrawerViewController<Content, Drawer, Chrome, Behind>,
    coordinator: ()
  ) {
    controller.finishModeTransition()
    controller.stack.cancelPendingAnimations()
  }

  private func connect(
    to controller: SessionDrawerViewController<Content, Drawer, Chrome, Behind>
  ) {
    controller.onPresentationChanged = {
      if isPresented != $0 { isPresented = $0 }
    }
    controller.onArrived = onArrived
    controller.onCommitted = onCommitted
    controller.onTouchDown = onTouchDown
    controller.onReveal = onReveal
    controller.onWindowBottomInset = onWindowBottomInset
    controller.contentSessionID = contentSessionID
    controller.isCovered = isCovered
    settingsCover?.onChange = { [weak controller] in controller?.setScreenCovered($0) }
    controller.setScreenCovered(settingsCover?.covers ?? false)
    // Before the view loads there is no stack yet; `makeUIViewController` sets it then.
    controller.pageStack?.onPopped = onPagesPopped
    catchUpProxy.dismiss = { [weak controller] in controller?.dismissCard($0) }
    catchUpProxy.undo = { [weak controller] in controller?.undoCard() }
  }
}

@MainActor
protocol CatchUpControllable: AnyObject {
  func dismissCard(_ disposition: HomeFeature.CatchUpDisposition)
  func undoCard()
}

@MainActor
final class SessionDrawerViewController<Content: View, Drawer: View, Chrome: View, Behind: View>: UIViewController,
  UIGestureRecognizerDelegate, CatchUpControllable
{
  var onPresentationChanged: (Bool) -> Void = { _ in }
  /// Fires once each time the drawer reaches the other side, the frame it
  /// first lands within a point of the edge. A drag that falls back, or a
  /// settle interrupted by a reversal, never arrives.
  var onArrived: (Bool) -> Void = { _ in }
  var onCommitted: () -> Void = {}
  var onTouchDown: () -> Void = {}
  var onReveal: (DrawerRevealPhase) -> Void = { _ in }
  var onWindowBottomInset: (CGFloat) -> Void = { _ in }
  private var lastWindowBottomInset: CGFloat?
  /// VoiceOver's screen change, replaceable in tests.
  var postScreenChanged: (Any?) -> Void = { UIAccessibility.post(notification: .screenChanged, argument: $0) }
  /// A drag that began before Catch Up opened or closed; its remaining
  /// events belong to neither the stack nor the drawer.
  var isPanInFlight = false
  var ignoresPanUntilItEnds = false
  /// This pan slid the rows to show their times (`SessionDrawerContainer+Reveal`).
  var isRevealInFlight = false
  /// See `SessionDrawerContainer.contentSessionID`.
  var contentSessionID: String? {
    didSet {
      // A session chosen in the open drawer, or a new one, opens with the
      // keyboard down: let go of it while the drawer still covers the card.
      guard contentSessionID != oldValue, keyboardHold.isHolding, contentSessionID != sessionWhenSuspended else { return }
      keyboardHold.letGo(leavingCard: true)
    }
  }
  /// Keeps the card's focus and real keyboard while the drawer moves
  /// (`DrawerKeyboardHold`).
  let keyboardHold = DrawerKeyboardHold()
  /// The card's session when it last stopped taking touches (the drawer
  /// began to open).
  private var sessionWhenSuspended: String?
  /// The card doesn't take touches: the drawer is moving or open.
  private(set) var isContentSuspended = false
  /// See `SessionDrawerContainer.sidebarShown`.
  var sidebarShown: Bool? {
    didSet { if sidebarShown != oldValue { updateScrollsToTop() } }
  }
  /// See `SessionDrawerContainer.isCovered`.
  var isCovered = false {
    didSet { if isCovered != oldValue { updateScrollsToTop() } }
  }
  private let cardScrollsToTop = ScrollsToTopSuspension()
  private let drawerScrollsToTop = ScrollsToTopSuspension()
  var sidebarAnimator: UIViewPropertyAnimator?

  let contentHost: UIHostingController<Content>
  let drawerHost: UIHostingController<Drawer>
  let chromeHost: UIHostingController<Chrome>
  private let previewHost: UIHostingController<Behind>
  private var makePreview: (String?) -> Behind
  let cardView = CatchUpCardSurfaceView()
  var fullCardConstraints: [NSLayoutConstraint] = []
  var insetCardConstraints: [NSLayoutConstraint] = []
  private var stageSideLeadingConstraints: [NSLayoutConstraint] = []
  private var stageSideTrailingConstraints: [NSLayoutConstraint] = []
  var catchUp: CatchUpStage?
  private var lastCatchUpTuning = CatchUpLayoutTuning()
  var pendingChrome: Chrome?
  var pendingDrawer: Drawer?
  var pendingExitSnapshot: UIView?
  var pendingTopPinnedScroll: UIScrollView?
  var modeAnimator: UIViewPropertyAnimator?
  lazy var drawerTouchRecovery = TouchRecovery(owner: .drawer, inspect: { [weak self] in
    self?.drawerTouchFault
  }, release: { [weak self] in
    guard let self else { return }
    _ = stopAnimationAtCurrentOffset()
    isCardMoving = false
    isPanInFlight = false
    // Open in the model but drawn shut: shut, as the reader sees it.
    if isPresented {
      isPresented = false
      onPresentationChanged(false)
    }
    apply(offset: 0)
    restoreContentTouches()
    arrive(open: false)
  })
  lazy var catchUpTouchRecovery = TouchRecovery(owner: .catchUp, inspect: { [weak self] in
    guard let self, canRecoverContentTouches,
          modeAnimator != nil || !cardView.isUserInteractionEnabled || !chromeHost.view.isHidden else { return nil }
    return .init(.transition, cardView)
  }, release: { [weak self] in
    guard let self else { return }
    finishModeTransition()
    stack.cancelPendingAnimations()
    chromeHost.view.isHidden = true
    chromeHost.view.isUserInteractionEnabled = false
    cardView.isUserInteractionEnabled = true
    restoreContentTouches()
  })

  lazy var drawerPanTouchRecovery = TouchRecovery.strandedPan(owner: .drawer) { [weak self] in self?.panRecognizer }

  var canRecoverContentTouches: Bool {
    guard mayRecoverCard, !isPresented else { return false }
    // A visible drawer or card morph legitimately owns interaction, even if
    // its completion is late. A stranded flag at the closed pose does not.
    let pose = drawnCardPose
    return abs(pose.m41) < 1 && abs(pose.m22 - 1) < 0.01
  }

  /// Nothing above the card (Settings, Catch Up, a finger) owns it.
  private var mayRecoverCard: Bool {
    isViewLoaded && TouchRecovery.active(view) && !isCovered && !traitCollection.isScreenCovered
      && catchUp == nil && pageStack != nil
      && panRecognizer?.state != .began && panRecognizer?.state != .changed
  }

  /// The card as drawn. Without an animation on its layer that's its model
  /// pose (the spring sets it directly), so touch recovery's checks copy no
  /// presentation layer while nothing moves.
  var drawnCardPose: CATransform3D {
    let layer = cardView.layer
    guard layer.animationKeys() != nil, let presentation = layer.presentation() else { return layer.transform }
    return presentation.transform
  }

  /// The drawer's net: touch state that nothing in flight will undo.
  private var drawerTouchFault: TouchRecovery.Fault? {
    if canRecoverContentTouches {
      guard isContentSuspended || !pageStack.topView.isUserInteractionEnabled
        || dimmingView.isUserInteractionEnabled || isCardMoving else { return nil }
      return .init(.disabled, cardView)
    }
    // The card rests where nothing will move it from, away from the pose
    // the model gives it: shut but drawn ajar (its scrim takes the card's
    // touches), or open but drawn shut (the card takes none).
    guard mayRecoverCard, sidebarShown == nil, spring == nil, modeAnimator == nil else { return nil }
    let pose = drawnCardPose
    guard abs(pose.m22 - 1) < 0.01, abs(pose.m41 - cardView.transform.tx) < 0.5 else { return nil }
    let ajar = !isPresented && pose.m41 >= 1
    let shutWhileOpen = isPresented && abs(pose.m41) < 1 && drawerWidth > 0
    guard ajar || shutWhileOpen else { return nil }
    return .init(.transition, cardView)
  }
  /// Mode changes start on the frame after the screens they swap are drawn.
  let modeStart = CatchUpMotionStart()
  private(set) lazy var stack = CatchUpStackController(
    container: view, card: cardView, content: contentHost.view
  ) { [weak self] sessionID in
    guard let self else { return }
    self.previewHost.rootView = self.makePreview(sessionID)
  }
  let dimmingView = DrawerCoverView()
  /// Subagents pushed over the session, inside the card.
  private(set) var pageStack: SessionPageStack!
  /// Darkens the list under the card the more shut the drawer is.
  let drawerDimView = UIView()

  private var drawerWidthConstraint: NSLayoutConstraint!
  var drawerWidth: CGFloat
  var reducedMotion: Bool
  var isPresented: Bool
  var restsOpen: Bool {
    didSet { if restsOpen != oldValue { updateScrollsToTop() } }
  }
  private var dragStartOffset: CGFloat = 0
  /// A drag or a settle is moving the card; it keeps the display's corners
  /// until it rests shut.
  var isCardMoving = false {
    didSet { if isCardMoving != oldValue { PerfTimeline.cardMoving(isCardMoving) } }
  }
  var spring: DrawerSpring?
  private var springLink: MotionDisplayLink?
  /// Which settle a running link belongs to: a settle started from inside
  /// a step (an arrival that settles again) never runs on the old link.
  private var springGeneration = 0
#if DEBUG
  private var springWallStart: CFTimeInterval = 0
  private var springLastWallTime: CFTimeInterval = 0
  private var springLastPeriod: CFTimeInterval = 0
  private var springFrames = 0
  private var springDroppedFrames = 0
  private var springMaxStepMs: Double = 0
#endif
  var panRecognizer: DirectionalPanGestureRecognizer!
  private var closeTapRecognizer: UITapGestureRecognizer!

  init(
    content: Content,
    drawer: Drawer,
    chrome: Chrome,
    preview: @escaping (String?) -> Behind,
    width: CGFloat,
    reducedMotion: Bool,
    isPresented: Bool
  ) {
    contentHost = UIHostingController(rootView: content)
    drawerHost = UIHostingController(rootView: drawer)
    chromeHost = UIHostingController(rootView: chrome)
    previewHost = UIHostingController(rootView: preview(nil))
    makePreview = preview
    drawerWidth = width
    self.reducedMotion = reducedMotion
    self.isPresented = isPresented
    restsOpen = isPresented
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    _ = (drawerTouchRecovery, catchUpTouchRecovery, drawerPanTouchRecovery)
    view.backgroundColor = ThemePalette.uiCanvas
#if DEBUG
    if OpenCodeLab.increasesContrast {
      traitOverrides.accessibilityContrast = .high
    }
#endif

    addChild(drawerHost)
    drawerHost.view.translatesAutoresizingMaskIntoConstraints = false
    drawerHost.view.backgroundColor = .clear
    // The drawer never makes room for the keyboard: New Session and Settings
    // stay pinned to its bottom (it covers them while search has it), and
    // its inset can't go stale and strand them mid-drawer. Dragging the list
    // puts search's keyboard away.
    // Home passes fixed container insets from its unscaled GeometryReader.
    // A phone drawer's scale must not feed new safe areas into its layout.
    drawerHost.safeAreaRegions = recedes ? [] : .container
    drawerHost.view.isHidden = !isPresented
    drawerHost.view.isUserInteractionEnabled = isPresented
    view.addSubview(drawerHost.view)
    drawerHost.didMove(toParent: self)
    drawerDimView.translatesAutoresizingMaskIntoConstraints = false
    drawerDimView.backgroundColor = DrawerDim.color
    drawerDimView.isUserInteractionEnabled = false
    drawerDimView.isAccessibilityElement = false
    drawerDimView.isHidden = !isPresented
    // Full-size, outside the scaled host: the receding list must not expose
    // a bright strip of window background around its edges in light mode.
    view.addSubview(drawerDimView)

    addChild(chromeHost)
    chromeHost.view.translatesAutoresizingMaskIntoConstraints = false
    chromeHost.view.backgroundColor = UIColor { traits in
      traits.userInterfaceStyle == .dark ? UIColor(white: 0.04, alpha: 1) : .secondarySystemBackground
    }
    chromeHost.view.alpha = 0
    chromeHost.view.isHidden = true
    view.addSubview(chromeHost.view)
    chromeHost.didMove(toParent: self)

    let previewCard = stack.previewCard
    previewCard.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(previewCard)
    addChild(previewHost)
    previewHost.view.translatesAutoresizingMaskIntoConstraints = false
    previewHost.view.backgroundColor = ThemePalette.uiCanvas
    previewHost.view.insetsLayoutMarginsFromSafeArea = false
    // An inset card owns its layout; rotation must not turn its intersection
    // with the screen's safe area into growing composer/header padding.
    previewHost.safeAreaRegions = .keyboard
    previewCard.addSubview(previewHost.view)
    previewHost.didMove(toParent: self)

    cardView.translatesAutoresizingMaskIntoConstraints = false
    cardView.backgroundColor = ThemePalette.uiCanvas
    cardView.clipsToBounds = true
    cardView.layer.cornerCurve = .continuous
    view.addSubview(cardView)

    addChild(contentHost)
    contentHost.view.translatesAutoresizingMaskIntoConstraints = false
    contentHost.view.backgroundColor = ThemePalette.uiCanvas
    contentHost.view.insetsLayoutMarginsFromSafeArea = false
    cardView.addSubview(contentHost.view)
    contentHost.didMove(toParent: self)

    dimmingView.translatesAutoresizingMaskIntoConstraints = false
    dimmingView.backgroundColor = DrawerScrim.color
    dimmingView.accessibilityLabel = "Close session list"
    dimmingView.accessibilityTraits = .button
    dimmingView.onActivate = { [weak self] in self?.closeDrawer() }
    cardView.addSubview(dimmingView)
    stack.installOverlays(above: contentHost.view)
    pageStack = SessionPageStack(owner: self, card: cardView, root: contentHost.view, ceiling: dimmingView)
    pageStack.reducedMotion = reducedMotion
    pageStack.isEnabled = { [weak self] in
      guard let self else { return false }
      return !self.isPresented && self.catchUp == nil && self.cardView.transform.tx == 0
    }

    let dragCard = stack.dragCard
    dragCard.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(dragCard)

    drawerWidthConstraint = drawerHost.view.widthAnchor.constraint(equalToConstant: drawerWidth)
    fullCardConstraints = Self.edgeConstraints(cardView, to: view)
    insetCardConstraints = stageCardConstraints(cardView)
    let constraints: [[NSLayoutConstraint]] = [
      fullCardConstraints,
      [
        drawerHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        drawerHost.view.topAnchor.constraint(equalTo: view.topAnchor),
        drawerHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        drawerWidthConstraint,
      ],
      Self.edgeConstraints(chromeHost.view, to: view),
      stageCardConstraints(previewCard),
      stageCardConstraints(dragCard),
      Self.edgeConstraints(previewHost.view, to: previewCard),
      Self.edgeConstraints(contentHost.view, to: cardView),
      Self.edgeConstraints(dimmingView, to: cardView),
      Self.edgeConstraints(drawerDimView, to: view),
    ]
    NSLayoutConstraint.activate(constraints.flatMap { $0 })

    panRecognizer = DirectionalPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    panRecognizer.isDrawerPresented = { [weak self] in self?.isPresented ?? false }
    panRecognizer.isCardSwipe = { [weak self] in self?.catchUp?.cardID != nil }
    panRecognizer.isContentPushed = { [weak self] in self?.pageStack.canGoBack ?? false }
    panRecognizer.onTouchDown = { [weak self] in self?.onTouchDown() }
    panRecognizer.drawerView = drawerHost.view
    panRecognizer.exposedCardView = cardView
    panRecognizer.dragCardView = stack.dragCard
    panRecognizer.delegate = self
    panRecognizer.minimumNumberOfTouches = 1
    panRecognizer.maximumNumberOfTouches = 1
    panRecognizer.delaysTouchesBegan = false
    panRecognizer.cancelsTouchesInView = false
    view.addGestureRecognizer(panRecognizer)

    closeTapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleCloseTap(_:)))
    closeTapRecognizer.delegate = self
    closeTapRecognizer.cancelsTouchesInView = true
    closeTapRecognizer.require(toFail: panRecognizer)
    dimmingView.addGestureRecognizer(closeTapRecognizer)

    keyboardHold.onLetGo = { [weak self] in
      guard let self, self.isContentSuspended else { return }
      self.setContentTouches(false)
    }
    keyboardHold.veilChanged = { [weak self] top in
      guard let self else { return }
      // Above the keyboard the scrim dims the card; from its top the veil
      // over the keys does, so nothing is dimmed twice.
      guard let top else { return dimmingView.layer.mask = nil }
      let mask = dimmingView.layer.mask ?? CALayer()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      mask.backgroundColor = UIColor.black.cgColor
      mask.frame = CGRect(x: 0, y: 0, width: dimmingView.bounds.width, height: top)
      dimmingView.layer.mask = mask
      CATransaction.commit()
    }
    keyboardHold.excludeKeyboard = { [weak self] excluded in
      guard let self else { return }
      contentHost.safeAreaRegions = excluded ? .container : catchUp != nil ? .keyboard : .all
      // Laid out now, before the keyboard's notifications, so the change
      // never rides the keyboard's animation.
      if excluded {
        contentHost.view.setNeedsLayout()
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
      }
    }
    keyboardHold.connect(drawer: drawerHost.view, card: cardView)

    registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: Self, _) in
      self.applyCardBorder()
      self.apply(offset: self.cardView.transform.tx)
    }
    apply(offset: isPresented ? drawerWidth : 0)
    contentHost.view.isUserInteractionEnabled = !isPresented
    isContentSuspended = isPresented
    contentHost.safeAreaRegions = DrawerKeyboardHold.excludesKeyboard ? .container : .all
    if sidebarShown != nil { layoutSidebar(animated: false) }
  }

  func update(
    content: Content,
    drawer: Drawer,
    chrome: Chrome,
    isCatchingUp: Bool = false,
    preview: @escaping (String?) -> Behind,
    width: CGFloat,
    reducedMotion: Bool,
    transaction: Transaction = Transaction()
  ) {
    if !isCatchingUp, catchUp != nil {
      if !reducedMotion, catchUp?.cardID != nil {
        pendingExitSnapshot = contentHost.view.snapshotView(afterScreenUpdates: false)
      } else {
        pendingExitSnapshot = nil
      }
      pendingTopPinnedScroll = preShiftTopRestingTranscript()
      cardView.locksSafeAreaInsets = false
      contentHost.safeAreaRegions = DrawerKeyboardHold.excludesKeyboard ? .container : .all
    }
    contentHost.rootView = content
    // Skip diffing the drawer's List while Catch Up owns the screen or is
    // morphing into a session with the drawer shut.
    if !isCatchingUp, !drawerHost.view.isHidden || isPresented || sidebarShown != nil {
      withTransaction(transaction) {
        drawerHost.rootView = drawer
      }
      pendingDrawer = nil
    } else {
      pendingDrawer = drawer
    }
    // Keep the stage mounted while the exit morph fades it out.
    if isCatchingUp || chromeHost.view.isHidden {
      chromeHost.rootView = chrome
      pendingChrome = nil
    } else {
      pendingChrome = chrome
    }
    makePreview = preview
    // A revealed card is one stable surface throughout its flight. Cache
    // refreshes must not replace its store and re-layout it under the finger.
    if isCatchingUp, !stack.isPreviewLocked { previewHost.rootView = preview(stack.previewID) }
    let motionChanged = self.reducedMotion != reducedMotion
    self.reducedMotion = reducedMotion
    stack.reducedMotion = reducedMotion
    pageStack.reducedMotion = reducedMotion
    if motionChanged, catchUp == nil {
      if reducedMotion, spring != nil {
        settle(at: isPresented ? drawerWidth : 0, animated: false)
      } else {
        apply(offset: cardView.transform.tx)
      }
    }
    guard width != drawerWidth else { return }
    finishModeTransition()
    if sidebarShown != nil {
      drawerWidth = width
      drawerWidthConstraint.constant = width
      layoutSidebar(animated: false)
      return
    }

    let wasAnimating = spring != nil
    let wasDragging = panRecognizer.state == .began || panRecognizer.state == .changed
    let currentOffset = stopAnimationAtCurrentOffset()
    let progress = drawerWidth > 0 ? min(max(currentOffset / drawerWidth, 0), 1) : 0
    drawerWidth = width
    drawerWidthConstraint.constant = width
    dragStartOffset = width * progress
    apply(offset: dragStartOffset)

    if wasDragging {
      endReveal()
      panRecognizer.isEnabled = false
      panRecognizer.isEnabled = true
    } else if wasAnimating {
      settle(at: isPresented ? width : 0, animated: true)
    } else if catchUp == nil, abs(dragStartOffset - (isPresented ? width : 0)) > 0.5 {
      // At rest the card sits where the model says: a drawer opened before
      // it had a width (none to scale from) lands open now.
      let open = isPresented
      AppLog.app.notice("drawer_pose_resettled reason=width_changed open=\(open)")
      settle(at: open ? width : 0, animated: false)
    }
  }

  private static func edgeConstraints(_ child: UIView, to parent: UIView) -> [NSLayoutConstraint] {
    [
      child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
      child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
      child.topAnchor.constraint(equalTo: parent.topAnchor),
      child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
    ]
  }

  private static func transcriptScrollView(in root: UIView) -> UIScrollView? {
    if let scroll = root as? UIScrollView, scroll.accessibilityIdentifier == "transcript-list" {
      return scroll
    }
    for subview in root.subviews {
      if let found = transcriptScrollView(in: subview) { return found }
    }
    return nil
  }

  private static func isShortTopRestingTranscript(_ scroll: UIScrollView) -> Bool {
    guard scroll.bounds.height > 0 else { return false }
    let topOffset = -scroll.adjustedContentInset.top
    let maxOffset = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
    return maxOffset <= topOffset + 1 && scroll.contentOffset.y <= topOffset + 1
  }

  func preShiftTopRestingTranscript() -> UIScrollView? {
    guard let scroll = Self.transcriptScrollView(in: contentHost.view),
          Self.isShortTopRestingTranscript(scroll) else { return nil }
    let topSafe = max(view.safeAreaInsets.top, view.window?.safeAreaInsets.top ?? 0)
    if topSafe > 0 {
      scroll.contentOffset.y -= (topSafe + 24)
    }
    return scroll
  }

  static func restoreTopRestingTranscriptIfNeeded(_ scroll: UIScrollView?) {
    guard let scroll, isShortTopRestingTranscript(scroll) else { return }
    scroll.contentOffset.y = -scroll.adjustedContentInset.top
  }

  func installCardFrameMaskAndBorder(
    frame: CGRect,
    cornerRadius: CGFloat,
    borderWidth: CGFloat,
    borderColor: CGColor?
  ) -> (mask: UIView, border: UIView) {
    let frameMask = UIView(frame: frame)
    frameMask.backgroundColor = .black
    frameMask.layer.cornerRadius = cornerRadius
    frameMask.layer.cornerCurve = .continuous
    cardView.mask = frameMask
    let frameBorder = UIView(frame: frame)
    frameBorder.isUserInteractionEnabled = false
    frameBorder.layer.cornerRadius = cornerRadius
    frameBorder.layer.cornerCurve = .continuous
    frameBorder.layer.borderWidth = borderWidth
    frameBorder.layer.borderColor = borderColor
    cardView.addSubview(frameBorder)
    return (frameMask, frameBorder)
  }

  private func stageCardConstraints(_ card: UIView) -> [NSLayoutConstraint] {
    let safeArea = view.safeAreaLayoutGuide
    let inset = CatchUpMetrics.sideInset
    let leading = card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset)
    let trailing = card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset)
    stageSideLeadingConstraints.append(leading)
    stageSideTrailingConstraints.append(trailing)
    return [
      leading,
      trailing,
      card.topAnchor.constraint(equalTo: safeArea.topAnchor, constant: CatchUpMetrics.headerHeight),
      card.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor, constant: -CatchUpMetrics.footerHeight),
    ]
  }

  func applyCatchUpTuning(_ tuning: CatchUpLayoutTuning) {
    guard tuning != lastCatchUpTuning else { return }
    let sideInsetChanged = tuning.sideInset != lastCatchUpTuning.sideInset
    lastCatchUpTuning = tuning
    if sideInsetChanged {
      for leading in stageSideLeadingConstraints { leading.constant = tuning.sideInset }
      for trailing in stageSideTrailingConstraints { trailing.constant = -tuning.sideInset }
    }
    guard catchUp != nil else { return }
    let radius = tuning.cornerRadius
    stack.cornerRadius = radius
    if modeAnimator == nil {
      cardView.layer.cornerRadius = radius
    }
    stack.refreshTuning()
    if sideInsetChanged { view.layoutIfNeeded() }
  }

  func setPresented(_ presented: Bool, animated: Bool) {
    guard presented != isPresented, sidebarShown == nil || !presented else { return }
    isPresented = presented
    // The drawer button opens it; a programmatic close is a session row,
    // New Session, Catch Up or What’s New taking the card back, and those
    // navigation taps stay quiet. Closing by hand (a drag, a tap on the
    // card, Escape) plays through `endDrag` and `closeDrawer`.
    if presented { onCommitted() }
    if !presented {
      DrawerKeyboardHold.setDrawerSearching(false)
      drawerHost.view.endEditing(true)
    }
    settle(at: presented ? drawerWidth : 0, animated: animated)
  }

  @objc func handlePan(_ recognizer: DirectionalPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      ignoresPanUntilItEnds = false
      isPanInFlight = true
    case .ended, .cancelled, .failed:
      isPanInFlight = false
      if isRevealInFlight || ignoresPanUntilItEnds {
        endReveal()
        ignoresPanUntilItEnds = false
        return
      }
    default:
      break
    }
    guard !ignoresPanUntilItEnds else { return }
    if catchUp != nil {
      if recognizer.state == .began { finishModeTransition() }
      stack.handlePan(recognizer)
      return
    }
    if handleReveal(recognizer) { return }
    switch recognizer.state {
    case .began:
      beginDrag()
      drag(translation: recognizer.fingerTranslation)
    case .changed:
      drag(translation: recognizer.fingerTranslation)
    case .ended:
      endDrag(velocity: recognizer.velocity(in: view).x)
    case .cancelled, .failed:
      cancelDrag()
    case .possible:
      break
    @unknown default:
      cancelDrag()
    }
  }

  func beginDrag() {
    finishModeTransition()
    dragStartOffset = stopAnimationAtCurrentOffset()
#if DEBUG
    DrawerKeyboardTrace.dragBegan(at: dragStartOffset)
#endif
    isCardMoving = true
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.noteDrawerMoving(true) }
    holdKeyboardIfShut()
    // The card moves again: the keys come back up with it.
    keyboardHold.bringKeysBack()
    suspendContent()
  }

  /// The card stops taking touches while the drawer moves or stays open.
  /// Its field keeps its focus and the keyboard (`DrawerKeyboardHold`), or,
  /// where it can't, it gives up the keyboard; UIKit holds on to the field
  /// that had it.
  private func suspendContent() {
    if !isContentSuspended { sessionWhenSuspended = contentSessionID }
    if !keyboardHold.isHolding { pageStack.topView.endEditing(true) }
    // A drag closing the drawer takes the keyboard from its search too.
    DrawerKeyboardHold.setDrawerSearching(false)
    drawerHost.view.endEditing(true)
    setContentTouches(false)
  }

  /// A subagent pushed over the session lets go of the session's keyboard.
  func pagesChanged() {
    if pageStack.canGoBack { keyboardHold.letGo() }
  }

  /// A shut card about to move holds its keyboard: only the session's own
  /// screen on a phone, never Catch Up's stack or a pushed subagent.
  private func holdKeyboardIfShut() {
    guard recedes, cardView.transform.tx == 0, catchUp == nil, !pageStack.canGoBack,
          !isContentSuspended else { return }
    keyboardHold.begin(content: contentHost.view)
  }

  /// The card stays under the finger: the same distance, the same frame.
  func drag(translation: CGFloat) {
    apply(offset: min(max(dragStartOffset + translation, 0), drawerWidth))
  }

  func endDrag(velocity: CGFloat) {
    let offset = cardView.transform.tx
    let presented = MotionRelease.shouldCommit(translation: offset, velocity: velocity, distance: drawerWidth)
    let changed = presented != isPresented
    isPresented = presented
    if changed { onCommitted() }
    onPresentationChanged(presented)
    settle(at: presented ? drawerWidth : 0, animated: true, velocity: velocity)
  }

  func cancelDrag() {
    settle(at: isPresented ? drawerWidth : 0, animated: true)
  }

  @objc private func handleCloseTap(_ recognizer: UITapGestureRecognizer) {
    guard recognizer.state == .ended else { return }
    closeDrawer()
  }

  override func accessibilityPerformEscape() -> Bool {
    if let catchUp {
      catchUp.onExit()
      return true
    }
    // A pushed subagent goes back to its parent first.
    if !isPresented, cardView.transform.tx == 0, pageStack.popTop() { return true }
    guard isPresented || cardView.transform.tx > 0 else { return false }
    closeDrawer()
    return true
  }

  private func closeDrawer() {
    guard isPresented || cardView.transform.tx > 0 else { return }
    let changed = isPresented
    isPresented = false
    if changed { onCommitted() }
    drawerHost.view.endEditing(true)
    onPresentationChanged(false)
    settle(at: 0, animated: true)
  }

  /// Hands the card from the finger (or a tap) to the spring, which keeps
  /// the finger's velocity. Each display frame sets the card, its corners,
  /// and both dims from the one offset.
  private func settle(at offset: CGFloat, animated: Bool, velocity: CGFloat = 0) {
    // Catch Up's return to the drawer hands over where it was headed.
    finishModeTransition()
    _ = stopAnimationAtCurrentOffset()
#if DEBUG
    if velocity == 0 { DrawerKeyboardTrace.settleBegan(at: cardView.transform.tx) }
#endif
    if offset > 0 { holdKeyboardIfShut() } else { keyboardHold.bringKeysBack() }
    guard animated, !reducedMotion else {
      isCardMoving = false
      if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.noteDrawerMoving(false) }
      // Reduce Motion: the card lands where it's going under a cross-fade
      // (`Motion.reduced`) rather than sliding there, or cutting.
      crossFadesUnderReduceMotion(animated) { [self] in apply(offset: offset) }
      setContentInteractive(offset == 0)
      setDrawerAvailable(offset > 0)
      arrive(open: offset > 0)
      if offset > 0 { keyboardHold.sendKeysAway() }
      return
    }

    if offset > 0 {
      suspendContent()
      setDrawerAvailable(true)
    }
    isCardMoving = true
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.noteDrawerMoving(true) }
    // Rounded from this frame, before the spring's first step.
    apply(offset: cardView.transform.tx)
    spring = DrawerSpring(position: cardView.transform.tx, velocity: velocity, target: offset, bounds: 0...max(drawerWidth, 0))
#if DEBUG
    let now = CACurrentMediaTime()
    springWallStart = now
    springLastWallTime = 0
    springLastPeriod = 0
    springFrames = 0
    springDroppedFrames = 0
    springMaxStepMs = 0
#endif
    springLink?.stop()
    springGeneration &+= 1
    let generation = springGeneration
    // Steps to each frame being drawn on the wall clock (slowed with
    // `AnimationTimeScale`), catching up after a hitch rather than lagging.
    let link = MotionDisplayLink(surface: "drawer.card", maxFrames: .infinity) { [weak self] tick in
      guard let self, self.springGeneration == generation, self.springLink != nil else { return .stop }
      self.stepSpring(tick)
      return self.springGeneration == generation && self.springLink != nil ? .continue : .stop
    }
    springLink = link
    link.start()
  }

  private func stepSpring(_ tick: MotionDisplayLink.Tick) {
    guard var spring else { return stopSpring() }
#if DEBUG
    let wallNow = CACurrentMediaTime()
    let timestamp = tick.sample.realTimestamp
    let nextPeriod = tick.rawFrameDuration
    if springFrames > 0 {
      let elapsed = timestamp - springLastWallTime
      let period = springLastPeriod > 0 ? springLastPeriod : nextPeriod
      let stepMs = elapsed * 1_000
      if stepMs > springMaxStepMs { springMaxStepMs = stepMs }
      if elapsed >= period * 1.5 {
        springDroppedFrames += max(1, Int((elapsed / period).rounded()) - 1)
      }
    }
    springLastWallTime = timestamp
    springLastPeriod = nextPeriod
    springFrames += 1
#endif
    let events = spring.step(tick.dt)
    self.spring = spring
    let open = spring.target > 0
    let settled = events.contains(.settled)
    if settled {
#if DEBUG
      let totalMs = Int(((wallNow - springWallStart) * 1_000).rounded())
      LabMarks.mark(
        "drawer_spring_settled",
        sessionID: contentSessionID,
        values: [
          "open": open ? 1 : 0,
          "frames": springFrames,
          "dropped": springDroppedFrames,
          "maxStepMs": Int(springMaxStepMs.rounded()),
          "totalMs": totalMs,
        ]
      )
#endif
      stopSpring()
      isCardMoving = false
      if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.noteDrawerMoving(false) }
    }
    apply(offset: min(max(spring.position, 0), drawerWidth))
    if events.contains(.arrived) { arrive(open: open) }
    // Resting open, the keys step out of the drawer's way.
    if open, events.contains(.arrived) || settled { keyboardHold.sendKeysAway() }
    if settled {
      setContentInteractive(!open)
      setDrawerAvailable(open)
    }
  }

  /// Closing onto the same session gives the keyboard back: the held field's
  /// keys come back up (`DrawerKeyboardHold`), or re-enabling the card hands
  /// it to the field that had it (UIKit promotes the first responder it
  /// deferred).
  /// After a switch to another session, or under a sheet presented meanwhile
  /// (Settings, opened from the drawer, closes it), the keyboard stays down
  /// until the composer is tapped (`DrawerKeyboard`).
  func setContentInteractive(_ interactive: Bool) {
    // Opening without a spring (Reduce Motion, a programmatic open) never
    // passed through the drag or the animated settle: suspend here too, so
    // the session it opened on is known when it closes.
    guard interactive else { return suspendContent() }
    restoreContentTouches(givingKeyboardBack: DrawerKeyboard.restoresFocus(
      openedOn: sessionWhenSuspended,
      closedOn: contentSessionID,
      sheetPresented: view.window?.rootViewController?.presentedViewController != nil
    ))
  }

  /// `TouchRecovery` restores touches without giving the keyboard back: a
  /// recovery never raises keys nobody asked for.
  func restoreContentTouches(givingKeyboardBack restores: Bool = false) {
    drawerHost.view.endEditing(true)
    keyboardHold.endDrawerSearch()
    setContentTouches(true)
    sessionWhenSuspended = contentSessionID
    if restores {
      keyboardHold.giveBack()
    } else {
      keyboardHold.letGo()
      pageStack.topView.endEditing(true)
    }
  }

  /// Every screen in the card, pushed subagents included, takes touches or
  /// not. Turning a view's touches off resigns the field inside it, so the
  /// screen holding the keyboard keeps them: the drawer's scrim covers the
  /// card whenever it's away.
  func setContentTouches(_ enabled: Bool) {
    isContentSuspended = !enabled
    for page in pageStack.allViews {
      page.isUserInteractionEnabled = enabled || keyboardHold.isHolding(in: page)
    }
    let regions: SafeAreaRegions = DrawerKeyboardHold.excludesKeyboard
      ? .container
      : catchUp != nil ? .keyboard : .all
    if contentHost.safeAreaRegions != regions {
      contentHost.safeAreaRegions = regions
    }
  }

  /// Back from Settings, pushed over the open drawer, brings this screen
  /// into the window again, and UIKit restores the field it deferred when
  /// the drawer opened: the keyboard would rise over the drawer.
  override func viewIsAppearing(_ animated: Bool) {
    super.viewIsAppearing(animated)
    keepKeyboardDownUnderDrawer()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    // Leaving the screen (a server switch, the picker): nothing the hold did
    // to the keyboard's window may outlive the drawer.
    keyboardHold.release()
    finishModeTransition()
    if view.window == nil {
      stack.cancelPendingAnimations()
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    keepKeyboardDownUnderDrawer()
    updateScrollsToTop()
    // The transition's own restore can land after this callback.
    DispatchQueue.main.async { [weak self] in self?.keepKeyboardDownUnderDrawer() }
  }

  private func keepKeyboardDownUnderDrawer() {
    // A held field keeps its focus, with its keys down.
    guard isContentSuspended, !keyboardHold.isHolding else { return }
    view.endEditing(true)
  }

  private func stopSpring() {
    springLink?.stop()
    springLink = nil
    spring = nil
    if TranscriptMotionTrace.isActive { TranscriptMotionTrace.shared.noteDrawerMoving(false) }
  }

  /// A phone scrolls no list when two want the status bar's tap, so only the shown one of card and drawer keeps it.
  private func updateScrollsToTop() {
    guard isViewLoaded else { return }
    cardScrollsToTop.apply(isCovered || (restsOpen && sidebarShown == nil), to: cardView)
    drawerScrollsToTop.apply(isCovered || sidebarShown == false || (sidebarShown == nil && !restsOpen), to: drawerHost.view)
  }

  /// Fires the frame the drawer first lands on the far edge; a reversal
  /// before then, or a drag that falls back, never arrives.
  func arrive(open: Bool) {
    if !open { endReveal() }
    guard open != restsOpen else { return }
    restsOpen = open
    onArrived(open)
  }

  func stopAnimationAtCurrentOffset() -> CGFloat {
    stopSpring()
    return cardView.transform.tx
  }

  func apply(offset: CGFloat) {
    // The stack owns the card's transform while catching up.
    guard catchUp == nil else { return }
    let progress = drawerWidth > 0 ? min(max(offset / drawerWidth, 0), 1) : 0
    if progress > 0 { setDrawerAvailable(true) }
    cardView.transform = CGAffineTransform(translationX: offset, y: 0)
    cardView.layer.cornerRadius = DrawerCorner.radius(isMoving: isCardMoving, offset: offset, display: displayCornerRadius)
    dimmingView.alpha = progress
    let scale = DrawerDepth.scale(progress: progress, reducedMotion: reducedMotion || !recedes)
    drawerHost.view.transform = CGAffineTransform(scaleX: scale, y: scale)
    drawerDimView.alpha = sidebarShown != nil ? 0 : DrawerDim.alpha(progress: progress, maximum: DrawerDim.maximum(for: traitCollection))
    applyAccessibilityAndHitTesting(drawerProgress: progress)
    keyboardHold.follow(card: cardView, dim: progress, color: DrawerScrim.color.resolvedColor(with: traitCollection))
#if DEBUG
    DrawerKeyboardTrace.sample(
      hold: keyboardHold,
      card: cardView,
      content: contentHost.view,
      isRestingOpen: !isCardMoving && isPresented && progress >= 0.999
    )
#endif
  }

  /// Only a phone's drawer recedes. An iPad keeps its drawer and sidebar in
  /// the window's safe area, clear of its window controls. The device, not
  /// the trait: `viewDidLoad` runs before the view has a window.
  var recedes: Bool {
    sidebarShown == nil && UIDevice.current.userInterfaceIdiom == .phone
  }

  /// Called every frame the drawer moves: each value is set only when it
  /// flips, so a drag doesn't churn the accessibility tree at 120 Hz.
  func applyAccessibilityAndHitTesting(drawerProgress progress: CGFloat) {
    let away = progress > 0
    if dimmingView.isUserInteractionEnabled != away { dimmingView.isUserInteractionEnabled = away }
    if dimmingView.isAccessibilityElement != away { dimmingView.isAccessibilityElement = away }
    let top = pageStack.topView
    if top.accessibilityElementsHidden != away { top.accessibilityElementsHidden = away }
    let drawerHidden = sidebarShown != nil ? !sidebarVisible : progress == 0
    if drawerHost.view.accessibilityElementsHidden != drawerHidden { drawerHost.view.accessibilityElementsHidden = drawerHidden }
    let modal = progress == 1
    if view.accessibilityViewIsModal != modal { view.accessibilityViewIsModal = modal }
  }

  var displayCornerRadius: CGFloat {
    guard let window = view.window else { return 0 }
    return DrawerCorner.displayRadius(
      screen: window.screen.bounds.size,
      hasHomeIndicator: window.safeAreaInsets.bottom > 0,
      idiom: traitCollection.userInterfaceIdiom
    )
  }

  var catchUpCornerRadius: CGFloat {
    CatchUpMetrics.cornerRadius
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    reportWindowBottomInset()
  }

  /// The window's safe area never includes the keyboard.
  private func reportWindowBottomInset() {
    guard let bottom = view.window?.safeAreaInsets.bottom, bottom != lastWindowBottomInset else { return }
    lastWindowBottomInset = bottom
    let report = onWindowBottomInset
    // Outside this layout pass: it updates Home's state.
    DispatchQueue.main.async { report(bottom) }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    reportWindowBottomInset()
    if catchUp != nil {
      let radius = catchUpCornerRadius
      stack.cornerRadius = radius
      if modeAnimator == nil {
        cardView.layer.cornerRadius = radius
      }
    }
  }

  func setDrawerAvailable(_ available: Bool) {
    if available, let pendingDrawer {
      drawerHost.rootView = pendingDrawer
      self.pendingDrawer = nil
    }
    let shows = available && drawerHost.view.isHidden
    if drawerHost.view.isHidden == available { drawerHost.view.isHidden = !available }
    if drawerDimView.isHidden == available { drawerDimView.isHidden = !available }
    if drawerHost.view.isUserInteractionEnabled != available { drawerHost.view.isUserInteractionEnabled = available }
    if available, drawerHost.view.alpha != 1 { drawerHost.view.alpha = 1 }
    // The list held its changes while hidden; it lays them out this frame.
    if shows { NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: drawerHost.view) }
  }

  /// UIKit-style navigation-pan arbitration:
  /// - wait for 8 pt before choosing an axis, then fail immediately for vertical;
  /// - make descendant scroll pans wait for that decision (never simultaneous);
  /// - cancel a pending Button touch only after a horizontal pan wins;
  /// - while open, a leftward drag anywhere (rows too, bar Inbox Sidebar's)
  ///   closes the drawer, and a rightward drag on the list
  ///   slides its rows to reveal their times;
  /// - yield to a horizontal code, table, or attachment scroller while it can
  ///   move back toward its leading edge; once there, a rightward drag opens
  ///   the drawer, while plain transcript areas always remain drawer-enabled.
  ///
  /// This mirrors the failure-dependency design used by edge-navigation pans.
  /// Choosing once in `gestureRecognizerShouldBegin` loses the touch when its
  /// earliest velocity sample is noisy, while simultaneous recognition makes
  /// the drawer visibly fight a scroll view.
  func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    gestureRecognizer !== panRecognizer || sidebarShown == nil || catchUp != nil
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    gestureRecognizer is DirectionalPanGestureRecognizer
      && otherGestureRecognizer is UIPanGestureRecognizer
      && otherGestureRecognizer.view is UIScrollView
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    // Discrete controls remain native taps/long presses. Scroll and swipe pans
    // participate in directional failure arbitration rather than running
    // alongside the drawer.
    !(otherGestureRecognizer is UIPanGestureRecognizer)
  }
}
