import ComposableArchitecture
import GameController
import QuartzCore
import SwiftUI
import UIKit

final class TranscriptListViewController: UIViewController, UICollectionViewDelegate, TranscriptMotionTraceSource {
  let layoutProbe = TranscriptLayoutProbe()
#if DEBUG
  var snapshotTrace = TranscriptSnapshotTrace()
  /// How many promotions' morph animations have ended.
  var morphCompletionsForTesting = 0
  /// How many times each message row has been configured.
  var configurationsForTesting: [String: Int] = [:]
  /// How many times the list has laid itself out.
  var layoutPassesForTesting = 0
  /// Rows each idle repaint reloaded.
  var repaintReloadsForTesting: [[ItemID]] = []
#endif

  var send: (SessionFeature.Action) -> Void
  var configuration: Configuration
  var behavior = TranscriptScrollBehavior()
  var dataSource: UICollectionViewDiffableDataSource<Section, ItemID>!
  var messageRowsByStableID: [String: MessageRow] = [:]
  var rowPropsByStableID: [String: RowProps] = [:]
  var sessionLinkIDsByStableID: [String: Set<String>] = [:]
  /// Each user row's place in its run of user messages (`UserMessageRun`).
  var userRunsByStableID: [String: UserMessageRun] = [:]
  /// Rows whose height changes only because their place in a run did (the
  /// run's last message, once another is sent after it): they take it at
  /// once rather than growing in (`fittedHeight`), so the new bubble below
  /// lands where its flight aims.
  var runResizedItems: Set<ItemID> = []
  var disclosure = TranscriptDisclosureState()
  var textReveal = TranscriptTextReveal()
  var layoutTuning: TranscriptLayoutTuning
  var agentReveal = TranscriptAgentMessageReveal()
  private let linkPreviewClient: LinkPreviewClient
  var linkPreviews: LinkPreviewStore
  /// A disclosure's motion is running; its layout reports itself.
  var isAnimatingDisclosure = false
  /// A layout-tuning redraw requested while a disclosure or promotion was running.
  var pendingRowRedraw = false
  /// Rows held at a height while an update lands during a promotion (their
  /// settled one, a pixel for a new row), so their new height moves on the
  /// promotion's spring rather than landing at once.
  var heldHeights: [ItemID: CGFloat] = [:]
  /// Rows the promotion's in-place step morphs (`installMorphs`): built
  /// with their change landing at once.
  var morphingItems: Set<ItemID> = []
  /// Rows a read changed during a promotion, reconfigured once its spring
  /// ends rather than under it.
  var deferredReconfigure: Set<ItemID> = []
  /// Each morphing row's picture of how it looked, while it fades.
  var morphSnapshots: [ItemID: UIView] = [:]
  /// Each morphing row's leaving label, while it fades, and how strongly
  /// its picture shows it.
  var morphLabels: [ItemID: UIView] = [:]
  var morphLabelShown: [ItemID: CGFloat] = [:]
  /// Morphs still running, by row: finished (landed) before anything else
  /// touches the row.
  var activeMorphs: [ItemID: InstalledMorph] = [:]
  /// Rows an apply re-measures without changing, whose morphs run on.
  var keepsMorphs: Set<ItemID> = []
  /// Marks the views a morph adds to a cell, so a reused cell sheds them.
  static let morphViewTag = 0x6D6F7270
  /// Marks a growing row's edge on the promotion's spring.
  static let springEdgeTag = 0x65646765
  var deferredReconfigureTask: Task<Void, Never>?
  /// The top inset a held top gap returns to, while its spring waits for the
  /// next turn (`closeTopGap`), and which call's spring runs.
  var topGapBaseInset: CGFloat?
  var topGapGeneration = 0
  /// Held rows whose measured height differs from the one they're held at,
  /// with that measured height.
  var heldResizedItems: [ItemID: CGFloat] = [:]
  var disclosureMotion = 0
  /// Cells whose edge a disclosure's motion masks, and the row each shows.
  var maskedCells: [(cell: UICollectionViewCell, item: ItemID)] = []
  var pendingRepaintItems: Set<ItemID> = []
  /// Until when a promotion's motion runs: an idle repaint reloading its
  /// row mid-motion would land it at once.
  var promotionMotionUntil: CFTimeInterval = 0
  /// Until when the room above a short transcript closes (`closeTopGap`).
  var topGapClosesAt: CFTimeInterval = 0
  /// The New divider's mark the reader has been brought to already.
  var landedNewMessages: Int?
  /// A mark that came before the first layout lands with it.
  var landsOnNewMessagesAtFirstLayout = false
  /// The mark the reader has scrolled past to the end.
  var passedNewMessages: Int?
  /// The New divider leaving or entering on the reader's screen.
  var dividerMotion: NewDividerMotion?
  /// The mark whose divider the reader last saw come onto their screen, and
  /// when its glow started (nil with Reduce Motion).
  var dividerSighting: (generation: Int, at: CFTimeInterval, glowStart: Date?)?
  /// A mark placed while the app was in the background: back in front, the
  /// reader is already where it put them.
  var landedWhileAway: Int?
  /// A mark whose rows all fit on screen: they show at the bottom without
  /// the divider, as in a chat app. Also one whose divider faded and closed.
  var fittingNewMessages: Int?
  /// Whether the divider above an entry shows, decided once as the reader
  /// arrives in front of it and kept while its mark lasts.
  var newMessagesDecision: (entryID: String, shows: Bool)?
  /// A mark that landed away from the reader, decided when they're back.
  var decidesNewMessagesWhenShown = false
  /// A slide whose rows fit goes to the end rather than to a divider.
  var revealsToEnd = false
  /// What arrived while the reader was away slides up into view, once, as far
  /// as the New divider (`NewMessagesReveal`).
  var revealGlide: JumpGlide?
  var revealClock: CFTimeInterval = 0
  var revealDeadline: CFTimeInterval = 0
  /// The slide's rows still below the screen: each fades and rises in as it
  /// comes up into view.
  var revealArrivals: [ItemID] = []
  /// The update that starts a slide: it isn't a catch-up landing.
  var isStartingReveal = false
  /// Rows `fadeOut` leaves fading where they were, removed with the session.
  var fadingPictures: [UIView] = []
  /// Reference timestamp when the `.empty` row started loading, so the leaving
  /// overlay continues the same fade without restarting its delay.
  var emptyLoadingSince: TimeInterval?
  /// Between `viewDidDisappear` and the next `viewWillAppear`.
  var isListHidden = false
  /// The list's scene entered the background and hasn't come back yet.
  var isSceneInBackground = false
  /// Pauses continuous timelines inside hosted cells while the reader can't see the list.
  let timelineGate = TranscriptTimelineGate()
  /// The page stack hiding the list's page, Catch Up fading its card out, or the
  /// list leaving its window: none of them reach `viewDidDisappear`.
  lazy var listVisibility = ViewVisibilityObserver { [weak self] in self?.listVisibilityChanged() }
  /// The loading mark handing off to the messages, while it runs.
  var markHandoff: TranscriptMarkHandoff?
  /// A promotion's in-place half is being applied: its row changing where it
  /// is can shrink the end, which the move applied right after refills.
  var isApplyingPromotionInPlace = false
  /// A promotion's move is being applied, inside its spring's animation.
  var isApplyingPromotionMove = false
#if DEBUG
  /// A promotion's in-place half, held for its move's lab mark.
  var holdsSnapshotMark = false
  var heldReconfigured: [ItemID] = []
#endif
  /// Cells whose content a steering message's flight into the queued pill
  /// hid; shown again once UIKit lets them go.
  var demotedCells: [UICollectionViewCell] = []
  var repaintTask: Task<Void, Never>?
  var entryStableIDs: [String: String] = [:]
  var queuedStableIDs: [String: String] = [:]
  var collectionView: UICollectionView!
  /// Seeded at creation: the request counter outlives a swapped-in session.
  var lastJumpRequest = 0
  /// The one display link for transcript motion: the follower (every
  /// animated move to the live bottom: jump to latest, a pill growing above
  /// the composer, rows arriving while following; see `springToBottom`) and
  /// a sent message's flight from the composer. It stops when both settle.
  var motionLink: CADisplayLink?
  let motionClock: TranscriptMotionClock
  var bottomSpring: BottomSpring?
  var jumpGlide: JumpGlide?
  let borrowedDrag = TranscriptBorrowedDrag()
  /// One continuous selection over a reply's text (`+TextSelection`).
  lazy var replySelection = TranscriptReplySelectionView()
  let selectionGestures = TranscriptSelectionGestures()
  /// Which reply rows' leaves report their layout (`armReplySelection`).
  let selectionArming = TranscriptSelectionArming()
  /// The turn the last touch on reply text landed in.
  var touchedSelectionTurn: Set<String> = []
  var selectionDisarmTask: Task<Void, Never>?
  let selectionAutoscroller = TranscriptSelectionAutoscroller()
  var lastSelectionContentHeight: CGFloat?
  /// The reader would follow the end but for a selection (`holdFollowingForSelection`).
  var selectionHoldsFollowing = false
  /// Viewport geometry when a following reader last rested on the bottom.
  /// Content growing under the same geometry glides; a pin under new
  /// geometry (the keyboard, the composer) lands at once as before.
  var pinnedGeometry: PinGeometry?
  /// A session opens on its bottom: the self-sizing and refresh that follow
  /// its first content frame are settling, not arrivals, and land at once.
  var arrivalsGlideAfter: CFTimeInterval = .infinity
  /// Rows inserted at the tail whose cells were not yet on screen when their
  /// snapshot applied; they fade in when first displayed.
  var pendingEntrances: [ItemID: (time: CFTimeInterval, style: RowEntrance.Style)] = [:]
  /// While the reader follows, rows ease to their measured height instead of
  /// taking it at once: new rows from nothing, rows that changed from their
  /// last height. The end stays put and what is above glides up.
  var growths: [ItemID: RowGrowth] = [:]
  /// Each growing row's soft edge as last drawn, for a cell that takes the
  /// row over mid-growth (a reload).
  var growthEdges: [ItemID: TranscriptHostingCell.GrowthEdge] = [:]
  /// Rows whose content changed after they were drawn (an image's shape
  /// arriving, `imageContentRevised`), and when: only these grow while a
  /// session's opening settles.
  var revisedRows: [ItemID: CFTimeInterval] = [:]
  /// Rows a browsing reader's snapshot reconfigured (new Markdown, code or a
  /// tool's state), and when: one on screen below the reading row grows to
  /// its new height on the transcript's growth rather than snapping.
  var browsingRevisedRows: [ItemID: CFTimeInterval] = [:]
  var pendingLinkPreviewRepaints: Set<ItemID> = []
  /// Until this, a catch-up's rows land: nothing grows, revised or not.
  var catchUpLandsUntil: CFTimeInterval = 0
  /// Per row with image previews: how much of its growth is still to come,
  /// so the blocks below a growing image hold still (`AgentImageRowGrowth`).
  var imageRowGrowth: [String: AgentImageRowGrowth] = [:]
  /// Height that rows above the screen changed by during this layout pass
  /// (an image's shape arriving there), which the offset takes on once the
  /// pass ends, so nothing on screen moves.
  var aboveScreenResize: CGFloat = 0
  /// The content height when the first of them was noted: the offset moves
  /// only once the layout has taken the change on.
  var aboveScreenResizeBase: CGFloat?
  /// The opening has settled since the session showed: previews may read.
  var imagesMayShow = false
  /// New rows at the end, during the apply that inserts them: they grow in.
  var enteringItems: Set<ItemID> = []
  /// Each row's last height that wasn't growing, to tell when one grew.
  var settledHeights: [ItemID: CGFloat] = [:]
  /// Rows that left a following reader's screen in this apply, by the
  /// neighbour that takes their height and closes it: the new row in their
  /// place, else the row above.
  var removedHeights: [ItemID: CGFloat] = [:]
  var isApplyingAnimatedDifferences = false
  var frameDuration: CFTimeInterval = 1.0 / 60
  var ride = GrowthRide()
  /// What this apply's new rows will grow by: more than a screen is a
  /// catch-up, which lands.
  var appliedGrowth: CGFloat = 0
  var lastLayoutViewport: TranscriptScrollBehavior.Viewport?
  var hasLaidOutContent = false {
    didSet {
      guard let perfRows, hasLaidOutContent != oldValue else { return }
      if hasLaidOutContent { PerfTimeline.rowsShown(configuration.sessionID, token: perfRows) } else { PerfTimeline.rowsHidden(perfRows) }
    }
  }
  let perfRows = PerfTimeline.makeRowsToken()
  /// A configuration was taken that `PerfTimeline` hasn't heard rendered.
  var perfRenderPending = false
  var isInLayoutSubviews = false
  var isExecutingCommands = false
  /// Sends never wait for each other, so their flights overlap.
  var sendFlights: [ItemID: SendFlight] = [:]
  /// The keyboard moved while a send was in the air: its words stop holding
  /// over the bubble and follow it.
  var sendFlightsInterrupted = false
  var isMovingOffset = false
  var lastSeenOffset: CGFloat = 0
  var lastSeenHeight: CGFloat = 0
  /// `apply` lays out the collection view itself (its own view), so
  /// `viewDidLayoutSubviews` would otherwise run before apply compensates.
  var isApplyingSnapshot = false
  /// Content that joined the end while the reader's finger held the list.
  var contentArrivedDuringDrag = false
  /// True from `scrollViewWillBeginDragging` until the gesture settles or is
  /// cancelled, including the turn between touch-up and `settleUserScroll`.
  var isUserGestureActive = false
  /// The status bar's scroll to top is animating.
  var isScrollingToTop = false
  /// VoiceOver, Switch Control, and hardware-keyboard focus scroll the list
  /// without a drag; their scrolls are the reader's too.
  var isAssistiveScrolling: () -> Bool = {
    UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning || GCKeyboard.coalesced != nil
  }
  var prependLayoutAnchor: (stableID: String, minY: CGFloat, screenY: CGFloat)?
  var applyingAnchor: PositionAnchor?
  var applyingPrefersTailAnchor = false
  var isStabilizingPrependAnchor = false
#if DEBUG
  /// Whether the New divider is in the list, for tests.
  var showsNewMessagesDividerRow: Bool {
    dataSource.snapshot().indexOfItem(.newDivider) != nil && dividerMotion?.direction != .leaving
  }
  /// The reader's mode, whether the follower runs, and where the divider
  /// puts the reader, for tests.
  var isFollowingForTesting: Bool { behavior.mode == .following }
  var isFollowerRunningForTesting: Bool { bottomSpring != nil }
  var isRevealingForTesting: Bool { revealGlide != nil }
  var newMessagesDividerOffsetForTesting: CGFloat? { layoutFrame(for: .newDivider).map { $0.minY - collectionView.adjustedContentInset.top } }
#endif
  var scrollTrace: TranscriptScrollTrace?
#if DEBUG
  /// Each promotion's trace runs its full second, even when the next
  /// promotion overtakes it.
  var promotionTraces: [PromotionTrace] = []
#endif
  /// Set only while the jump-to-latest command executes, so its bottom scroll
  /// may interrupt native deceleration where automatic pins must not.
  var isHandlingExplicitJump = false
  /// The composer's own height (SwiftUI's bottom `safeAreaInset`), above
  /// the bottom safe area or the keyboard. Trailing space that holds the
  /// reader's place is additive and remains owned by the scroll behavior.
  var composerHeight: CGFloat = 0
  var targetComposerHeight: CGFloat = 0
  /// What the docked keyboard covers beyond the list's bottom safe area, as
  /// the keyboard will rest (`keyboardSafeAreaContribution`).
  var keyboardInset: CGFloat = 0
  /// The bottom obstruction (`composerHeight + keyboardInset`) written into
  /// `contentInset.bottom`.
  var lastAppliedObstruction: CGFloat = 0
  /// Frozen bottom obstruction while a keyboard-replacing surface (One Picker)
  /// occupies the keyboard's place so the transcript stays completely still.
  var heldBottomObstruction: CGFloat?
  var releasesHoldOnNextKeyboardShow = false
  var holdReleaseFallbackWorkItem: DispatchWorkItem?
  var lastKnownKeyboardDuration: TimeInterval = 0.25
  var lastKnownKeyboardCurve: Int = UIView.AnimationCurve.easeInOut.rawValue
  var keyboardFrameInScreen: CGRect?
  var keyboardMove: KeyboardMove?
  var keyboardMoveGeneration = 0
  var keyboardLandingTime: CFTimeInterval?
  var keyboardShiftKeys = 0
  /// Driven by the keyboard notification's duration and curve so UIKit
  /// builds its keyboard animation on a layer we can copy from.
  let keyboardProbe = UIView(frame: .zero)
  /// Until then the composer's inset moves with the keyboard, not a pill.
  var keyboardMotionEnds: CFTimeInterval = 0
  var bottomInsetUpdateScheduled = false
  /// Space below the content that holds the reader's place while their
  /// finger owns the list (a composer that shrinks under it). It drains on
  /// the keyboard's spring (`stepHeldSpace`), and is zero once the scroll rests.
  var trailingSpace: CGFloat = 0
  var heldSpaceDrain = HeldSpaceDrain()
  var reduceMotion: Bool
  let scrollEdgeBridge: SessionScrollEdgeBridge
  var top: SessionHeaderStyle.Resolved.TranscriptTop
  private var headerGeometryReportScheduled = false
  var didTraceTopEdge = false
  let dismissKeyboard: () -> Void
  var onPreviewImage: (TranscriptImagePreview) -> Void
  var onOpenFile: (AgentFileReference) -> Void = { _ in }

  var setShowsJumpButton: (Bool) -> Void


  var isSyncingEmptyHeight = false


  init(
    configuration: Configuration,
    composerHeight: CGFloat,
    scrollEdgeBridge: SessionScrollEdgeBridge,
    top: SessionHeaderStyle.Resolved.TranscriptTop,
    reduceMotion: Bool,
    layoutTuning: TranscriptLayoutTuning = TranscriptLayoutTuning(),
    setShowsJumpButton: @escaping (Bool) -> Void,
    dismissKeyboard: @escaping () -> Void,
    onPreviewImage: @escaping (TranscriptImagePreview) -> Void,
    send: @escaping (SessionFeature.Action) -> Void = { _ in }
  ) {
    @Dependency(\.linkPreviewClient) var linkPreviewClient
    @Dependency(\.transcriptMotionClock) var motionClock
    self.send = send
    self.configuration = configuration
    self.layoutTuning = layoutTuning
    self.linkPreviewClient = linkPreviewClient
    self.motionClock = motionClock
    self.linkPreviews = LinkPreviewStore(client: linkPreviewClient)
    self.composerHeight = composerHeight
    self.targetComposerHeight = composerHeight
    lastAppliedObstruction = composerHeight
    self.scrollEdgeBridge = scrollEdgeBridge
    self.top = top
    self.reduceMotion = reduceMotion
    self.setShowsJumpButton = setShowsJumpButton
    self.dismissKeyboard = dismissKeyboard
    self.onPreviewImage = onPreviewImage
    super.init(nibName: nil, bundle: nil)
  }

  convenience init(
    store: StoreOf<SessionFeature>,
    configuration: Configuration,
    composerHeight: CGFloat,
    scrollEdgeBridge: SessionScrollEdgeBridge,
    top: SessionHeaderStyle.Resolved.TranscriptTop,
    reduceMotion: Bool,
    layoutTuning: TranscriptLayoutTuning = TranscriptLayoutTuning(),
    setShowsJumpButton: @escaping (Bool) -> Void,
    dismissKeyboard: @escaping () -> Void,
    onPreviewImage: @escaping (TranscriptImagePreview) -> Void
  ) {
    var config = configuration
    config.server = store.server
    config.directory = store.session?.directory
    self.init(
      configuration: config,
      composerHeight: composerHeight,
      scrollEdgeBridge: scrollEdgeBridge,
      top: top,
      reduceMotion: reduceMotion,
      layoutTuning: layoutTuning,
      setShowsJumpButton: setShowsJumpButton,
      dismissKeyboard: dismissKeyboard,
      onPreviewImage: onPreviewImage,
      send: { store.send($0) }
    )
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func loadView() {
    var list = UICollectionLayoutListConfiguration(appearance: .plain)
    list.showsSeparators = false
    list.backgroundColor = .clear
    let layout = UICollectionViewCompositionalLayout.list(using: list)
    let listView = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
    listView.aroundLayoutSubviews = { [weak self] body in
      guard let self else {
        body()
        return
      }
#if DEBUG
      self.layoutPassesForTesting += 1
#endif
      let wasInLayoutSubviews = self.isInLayoutSubviews
      self.isInLayoutSubviews = true
      defer { self.isInLayoutSubviews = wasInLayoutSubviews }
      body()
    }
    listView.didLayoutSubviews = { [weak self] in
      guard let self else { return }
      self.takeAboveScreenResize()
      self.layoutReplySelection()
    }
    listView.didMove = { [weak self] in self?.observeListVisibility() }
    // The device's safe area (not the pocket added to it) plus the header.
    listView.coveredTop = { [weak self, unowned listView] in
      guard let self else { return 0 }
      return max(0, listView.safeAreaInsets.top - self.additionalSafeAreaInsets.top) + self.top.header
    }
    collectionView = listView
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    // Let UIKit continue owning the device safe area. We add the composer
    // and the keyboard beneath it on top of that automatic inset.
    collectionView.contentInsetAdjustmentBehavior = .always
    // The navigation bar is intentionally hidden; reserve the floating menu
    // button's 44pt target plus its vertical breathing room as the list's
    // native top inset so `.top` scrolling never parks text beneath it.
    collectionView.contentInset = UIEdgeInsets(
      top: top.contentTop,
      left: 0,
      bottom: composerHeight,
      right: 0
    )
    configureTopEdge()
    scrollEdgeBridge.scrollView = collectionView
    scrollEdgeBridge.onHoldKeyboardPlace = { [weak self] in
      self?.holdKeyboardPlace()
    }
    scrollEdgeBridge.onReleaseKeyboardPlace = { [weak self] expectingReturn, animated in
      self?.releaseKeyboardPlace(expectingKeyboardReturn: expectingReturn, animated: animated)
    }
    scrollEdgeBridge.onComposerTopMoved = { [weak self] in
      guard let self, self.heldBottomObstruction == nil, let placedObstruction = self.placedComposerObstruction else { return }
      let placed = max(0, placedObstruction - self.keyboardInset)
      if self.keyboardMove != nil {
        self.targetComposerHeight = placed
        self.updateComposerHeight(placed)
      } else if abs(placed - self.targetComposerHeight) <= 1.5 {
        self.updateComposerHeight(self.targetComposerHeight)
      } else if let ridden = BottomChrome.ride(placed: placed, from: self.composerHeight, to: self.targetComposerHeight) {
        // On its way to a new height, the composer's drawn top is the one
        // source of truth: the list moves with it in the same frame.
        self.updateComposerHeight(ridden)
      }
    }
    collectionView.verticalScrollIndicatorInsets = collectionView.contentInset
    collectionView.decelerationRate = .normal
    collectionView.keyboardDismissMode = .interactive
    collectionView.accessibilityIdentifier = "transcript-list"
    collectionView.delegate = self
    keyboardProbe.alpha = 0
    keyboardProbe.isUserInteractionEnabled = false
    keyboardProbe.accessibilityElementsHidden = true
    collectionView.addSubview(keyboardProbe)
    DockedKeyboard.observe()
    view = collectionView
    #if DEBUG
    if ComposerMorphTrace.isEnabled { PhotoReturnTrace.transcript = self }
    #endif
    configureDataSource()
    installReplySelection()
#if DEBUG
    if ProcessInfo.processInfo.arguments.contains("-lab-safe-area-trace") {
      NSLog("[TranscriptInsets] initialComposer=%.3f", composerHeight)
    }
    if ProcessInfo.processInfo.arguments.contains("-lab-scroll-trace") {
      let trace = TranscriptScrollTrace(scrollView: collectionView)
      trace.probe = { [weak self] in self?.traceProbe }
      scrollTrace = trace
    }
#endif
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // SwiftUI can finish placing the list's hosts after it appears.
    observeListVisibility()
    reportHeaderGeometry()
    landOnNewMessagesIfBack()
  }

  /// The card's own top safe area and how far content sits under the header,
  /// for the header backdrop. The list always extends under the status bar.
  /// Deferred like the jump button: this runs during layout, when SwiftUI
  /// state must not change.
  func reportHeaderGeometry() {
    guard isViewLoaded, !headerGeometryReportScheduled else { return }
    headerGeometryReportScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      headerGeometryReportScheduled = false
      scrollEdgeBridge.topSafeAreaChanged(max(collectionView.safeAreaInsets.top - additionalSafeAreaInsets.top, 0))
      let visualOffset: CGFloat
      if let move = keyboardMove {
        visualOffset = move.landsOnArrival
          ? collectionView.contentOffset.y + move.totalShift
          : max(collectionView.contentOffset.y, drawnOffset)
      } else {
        visualOffset = collectionView.contentOffset.y
      }
      scrollEdgeBridge.scrolled(
        underHeader: visualOffset + collectionView.adjustedContentInset.top,
        revealedAt: top.revealDistance
      )
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    TouchProbe.registerTranscript(self)
    AgentImageVisibility.shared.register(self)
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(keyboardFrameWillChange(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(sceneEnteredBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(sceneWillEnterForeground(_:)), name: UIScene.willEnterForegroundNotification, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil
    )
    registerForTraitChanges([ScreenCoveredTrait.self]) { (self: Self, _) in self.listVisibilityChanged() }
    installDisclosureMotion()
    installLinkPreviewArrivals()
    scrollEdgeBridge.onToggleSampleDisclosure = { [weak self] in self?.toggleSampleDisclosure() }
    scrollEdgeBridge.onScrollUpForJump = { [weak self] in self?.scrollUpForJump() }
    scrollEdgeBridge.onBorrowedDrag = { [weak self] event in self?.handleBorrowedDrag(event) }
#if DEBUG
    TranscriptAgentMessageReveal.installLabBridge()
    AgentActivityLab.installLabBridge()
    HeaderBlurTunables.installLabBridge()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(replayAgentReveal),
      name: TranscriptAgentMessageReveal.labReplayNotification,
      object: nil
    )
#endif
    applySnapshot(from: configuration, previousConfiguration: nil, isInitial: true)
    perfRenderPending = perfRows != nil
    reportRenderedSnapshot()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    isListHidden = false
    isSceneInBackground = readSceneInBackground()
    // A drag the screen took as it left never reported its end.
    releaseStrandedGesture(reason: "reappeared")
    TouchProbe.transcriptPageChanged(reason: "appeared")
    // Nothing comes back mid-motion: no link stepped it while away.
    finishDividerMotion()
    observeListVisibility()
    scrollTrace?.start()
    TranscriptMotionTrace.shared.attach(self)
    PerfTimeline.transcriptAppeared(perfRows)
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    isListHidden = true
    // A gesture the system took with the screen never ends here: the hand
    // isn't on the list when it's back.
    if !collectionView.isTracking { isUserGestureActive = false }
    forgetScrollToTop(reason: "disappeared")
    TouchProbe.transcriptPageChanged(reason: "disappeared")
    cancelBorrowedDrag()
    disarmTouchedSelection()
    clearReplySelection()
    updateEmptyPulse()
    AgentImagePreviews.shared.holdEntrances(self, false)
    landOffscreenMotion()
    markHandoff?.cancel()
    releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
    landKeyboardMove(at: nil)
    scrollTrace?.stop()
    TranscriptMotionTrace.shared.detach(self)
    PerfTimeline.transcriptDisappeared(perfRows)
  }

  override func viewDidLayoutSubviews() {
    let wasInLayoutSubviews = isInLayoutSubviews
    isInLayoutSubviews = true
    defer {
      isInLayoutSubviews = wasInLayoutSubviews
      if perfRenderPending { reportRenderedSnapshot() }
    }
    super.viewDidLayoutSubviews()
    syncTopEdgePocketForKeyboardMove()
    reportHeaderGeometry()
    AgentImageVisibility.shared.setNeedsUpdate()
    noteDividerSighting()
    // `apply` and a disclosure report once they have compensated this
    // layout. Scroll commands can also call layoutIfNeeded: do not issue
    // another scroll command from that nested layout while the first one is
    // still executing.
    guard !isApplyingSnapshot, !isAnimatingDisclosure, !isExecutingCommands else { return }
    // A list that appears with the keyboard already up (or under a card
    // the keyboard is leaving) takes what it covers without a ride.
    if excludesKeyboardSafeArea, keyboardInset > 0.5 || keyboardMove != nil {
      releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
      keyboardInset = 0
      landKeyboardMove(at: nil)
      applyBottomInset()
    } else if heldBottomObstruction != nil {
      keyboardInset = keyboardSafeAreaContribution
    } else if keyboardMove == nil, AnimationTimeScale.shared.now() > keyboardMotionEnds,
              abs(keyboardSafeAreaContribution - keyboardInset) > 0.5 {
      keyboardInset = keyboardSafeAreaContribution
      scheduleBottomInsetUpdate()
    }
    if !hasLaidOutContent { writeBottomInset() }
    syncEmptyCellHeightIfNeeded()
    layoutProbe.sessionID = configuration.sessionID
    layoutProbe.enter("list-layout")
    defer { layoutProbe.leave() }
    traceTopEdgeIfNeeded()
    stabilizePrependLayoutAnchorToConvergence()
    let becameLayoutReady = establishContentLayoutIfNeeded()
    let unfollowedAtRest = behavior.mode == .following && !isUserScrolling && !springActive && growths.isEmpty
      && abs(collectionView.contentOffset.y - contentOffsetBounds.upperBound) > 0.5
    if hasLaidOutContent, revealGlide == nil, becameLayoutReady || layoutMetricsChanged(viewport) || unfollowedAtRest {
      reportLayoutChanged()
    }
    // The first layout can also be found while a cell displays: land then too.
    if hasLaidOutContent, landsOnNewMessagesAtFirstLayout { landOnNewMessages() }
    // Back on screen, the list lays out before it appears: decide then.
    landOnNewMessagesIfBack()
  }


  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    reportHeaderGeometry()
    scheduleBottomInsetUpdate()
  }

  override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
    releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
    super.viewWillTransition(to: size, with: coordinator)
  }

  func update(
    configuration newConfiguration: Configuration,
    composerHeight: CGFloat,
    top: SessionHeaderStyle.Resolved.TranscriptTop,
    reduceMotion: Bool,
    layoutTuning: TranscriptLayoutTuning = TranscriptLayoutTuning(),
    jumpRequest: Int
  ) {
    if top != self.top {
      self.top = top
      configureTopEdge()
      reportHeaderGeometry()
    }
    if heldBottomObstruction == nil, abs(composerHeight - targetComposerHeight) > 0.5, keyboardMove == nil, hasLaidOutContent {
      watchBottomChrome(composerHeight > targetComposerHeight ? "composer-grow" : "composer-shrink")
    }
    targetComposerHeight = composerHeight
    if heldBottomObstruction != nil {
      self.composerHeight = composerHeight
    } else if composerHeight < self.composerHeight, scrollEdgeBridge.sendTransition.images.isSending {
      // Sent photos leave the composer under their flight's spring: the row
      // lands where it rests, not above a strip that's already gone.
      updateComposerHeight(composerHeight)
    } else if let placedObstruction = placedComposerObstruction, hasLaidOutContent {
      let placed = placedObstruction - keyboardInset
      if abs(placed - composerHeight) <= 1.5 {
        updateComposerHeight(composerHeight)
      }
    } else {
      updateComposerHeight(composerHeight)
    }
    // A draft becoming its session is the same transcript going on.
    let draftBecameSession = configuration.isDraft && configuration.sessionID == nil
      && !newConfiguration.isDraft && newConfiguration.sessionID != nil
    let sessionChanged = (newConfiguration.sessionID != configuration.sessionID && !draftBecameSession)
      || newConfiguration.historyGeneration != configuration.historyGeneration
    let sendChanged = newConfiguration.sendGeneration != configuration.sendGeneration

    if sessionChanged {
      MarkHandoffTrace.record("session-change", in: view.window)
      resetForSessionChange()
    } else if draftBecameSession, hasLaidOutContent {
      // The draft's first content frame was drawn before there was a
      // session to tell; the session hears it now.
      LabMarks.mark("session_first_frame", sessionID: newConfiguration.sessionID)
      PerfTimeline.rowsShown(newConfiguration.sessionID, token: perfRows)
      DispatchQueue.main.async { [weak self] in
        self?.send(.firstContentFrameRendered)
      }
    }
    // Changing Reduce Motion only affects how later commands animate; the
    // reader's scroll mode and paging state carry on.
    self.reduceMotion = reduceMotion

    let layoutTuningChanged = layoutTuning != self.layoutTuning
    self.layoutTuning = layoutTuning
    let oldConfiguration = configuration
    let wasBrowsingBeforeApply = !sessionChanged && behavior.mode == .browsing
    configuration = newConfiguration
    // A run that ends settles every reply's line hold, rows off screen too.
    if oldConfiguration.isRunning, !newConfiguration.isRunning { textReveal.settleAll() }
    if sessionChanged {
      pendingRowRedraw = false
    } else if layoutTuningChanged {
      redrawMessageRows()
    } else if pendingRowRedraw, !isAnimatingDisclosure, !isPromoting {
      pendingRowRedraw = false
      redrawMessageRows()
    }
    if oldConfiguration != newConfiguration, sessionChanged || !oldConfiguration.differsOnlyInSnapshotRevision(from: newConfiguration) {
      applySnapshot(
        from: newConfiguration,
        previousConfiguration: sessionChanged ? nil : oldConfiguration,
        isInitial: false
      )
      refreshReplySelection()
    }
    if perfRows != nil {
      perfRenderPending = true
      reportRenderedSnapshot()
    }
    let earlierWindowAdvanced = !sessionChanged
      && !newConfiguration.isLoadingEarlier
      && newConfiguration.hasEarlierItems
      && oldConfiguration.entries.first?.id != newConfiguration.entries.first?.id
    if oldConfiguration.isLoadingEarlier && !newConfiguration.isLoadingEarlier
      || earlierWindowAdvanced {
      execute(behavior.handle(.earlierHistoryRequestCompleted))
    }

    // A following reader's send arrives like any other row, under its flight
    // from the composer. A browsing reader's send takes them back to the end
    // the way Jump to latest does, and the message arrives there.
    if sendChanged {
      clearReplySelection()
      // An idle send lands on its bubble; a steering send on its dim row.
      let sentStableID = newConfiguration.sentItemID.flatMap { itemID in
        TranscriptEntry.entryID(containing: itemID, in: newConfiguration.entries).map { entryStableIDs[$0] ?? $0 }
          ?? queuedStableIDs[itemID]
      }
      let returnsToEnd = wasBrowsingBeforeApply || behavior.mode == .browsing
      // A send during a jump's glide (tapped, or a send before it) arrives
      // under that glide: a flight on top of it would be a second motion.
      let flies = !returnsToEnd && !isJumpGliding
      if returnsToEnd { jumpToLatest(.messageSent, fromBrowsing: wasBrowsingBeforeApply) }
      scheduleSendLanding(stableID: sentStableID, generation: newConfiguration.sendGeneration, flies: flies)
    }

    if jumpRequest != lastJumpRequest {
      lastJumpRequest = jumpRequest
      jumpToLatest(.jumpToLatestTapped, fromBrowsing: wasBrowsingBeforeApply)
    }
  }


  private func resetForSessionChange() {
    TouchProbe.transcriptPageChanged(reason: "session_changed")
    cancelBorrowedDrag()
    clearReplySelection()
    disarmTouchedSelection()
    releaseKeyboardPlace(expectingKeyboardReturn: false, animated: false)
    imagesMayShow = false
    clearImagePreviewState()
    stopBottomSpring()
    stopReveal()
    finishMorphs()
    deferredReconfigureTask?.cancel()
    deferredReconfigureTask = nil
    deferredReconfigure = []
    fadingPictures.forEach { $0.removeFromSuperview() }
    fadingPictures = []
    markHandoff?.cancel()
    markHandoff = nil
    emptyLoadingSince = nil
    landedNewMessages = nil
    landedWhileAway = nil
    dropDividerMotion()
    dividerSighting = nil
    fittingNewMessages = nil
    newMessagesDecision = nil
    decidesNewMessagesWhenShown = false
    landsOnNewMessagesAtFirstLayout = false
    passedNewMessages = nil
    finishSendFlights()
    scrollEdgeBridge.sendTransition.cancel()
    if let baseInset = topGapBaseInset {
      topGapBaseInset = nil
      topGapGeneration += 1
      collectionView.contentInset.top = baseInset
    }
    // A new transcript starts at rest under the header until it lays out.
    reportHeaderGeometry()
    behavior = TranscriptScrollBehavior()
    hasLaidOutContent = false
    lastLayoutViewport = nil
    pinnedGeometry = nil
    arrivalsGlideAfter = .infinity
    pendingEntrances = [:]
    growths = [:]
    ride.reset()
    enteringItems = []
    settledHeights = [:]
    browsingRevisedRows = [:]
    messageRowsByStableID = [:]
    rowPropsByStableID = [:]
    sessionLinkIDsByStableID = [:]
    userRunsByStableID = [:]
    entryStableIDs = [:]
    queuedStableIDs = [:]
    isUserGestureActive = false
    isScrollingToTop = false
    prependLayoutAnchor = nil
    disclosure = TranscriptDisclosureState()
    textReveal = TranscriptTextReveal()
    agentReveal = TranscriptAgentMessageReveal()
    linkPreviews = LinkPreviewStore(client: linkPreviewClient)
    clearDisclosureMasks()
    installDisclosureMotion()
    installLinkPreviewArrivals()
    repaintTask?.cancel()
    repaintTask = nil
    pendingRepaintItems = []
    execute(behavior.handle(.sessionChanged))
  }

  private func configureTopEdge() {
    if let edge = top.systemEdge {
      // Move the pocket's height into the safe area that defines UIKit's
      // top-edge pocket, keeping content's resting top. A pocket deeper than
      // that gives a negative inset.
      additionalSafeAreaInsets.top = edge.pocket
      collectionView.contentInset.top = top.contentTop - edge.pocket
      collectionView.topEdgeEffect.style = edge.isHard ? .hard : .soft
      collectionView.topEdgeEffect.isHidden = false
    } else {
      additionalSafeAreaInsets.top = 0
      collectionView.contentInset.top = top.contentTop
      collectionView.topEdgeEffect.isHidden = true
    }
    // iOS 26 draws its bottom edge as a gray slab under the floating composer.
    if #unavailable(iOS 27) { collectionView.bottomEdgeEffect.isHidden = true }
    collectionView.verticalScrollIndicatorInsets.top = collectionView.contentInset.top
    syncEmptyCellHeightIfNeeded()
  }


}

#if DEBUG
/// `-lab-working-trace`: the transcript's last row, every frame from the
/// Working line's finale until after its handoff to the reply's end, as UIKit
/// draws it (its top on screen and its height, from presentation layers),
/// with the handoff's blur and opacity as the Working row last drew them.
/// Posted as one `working_trace` lab mark.
@MainActor
final class WorkingHandoffTrace {
  static let shared = WorkingHandoffTrace()
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-working-trace")
  private var pose: WorkingHandoffPose?
  private var link: CADisplayLink?
  private var startedAt: CFTimeInterval = 0
  private var frames: [[Double]] = []
  private var replacedAt: CFTimeInterval?
  private var sessionID: String?
  private var sample: () -> (isWorking: Bool, top: CGFloat, height: CGFloat, offset: CGFloat)? = { nil }

  /// The pose the Working row is drawing now.
  func observe(_ pose: WorkingHandoffPose, finale: TimeInterval?) {
    guard Self.isEnabled, finale != nil else { return }
    self.pose = pose
  }

  func start(sessionID: String?, sample: @escaping () -> (isWorking: Bool, top: CGFloat, height: CGFloat, offset: CGFloat)?) {
    finish()
    self.sessionID = sessionID
    self.sample = sample
    pose = nil
    frames = []
    replacedAt = nil
    startedAt = CACurrentMediaTime()
    record(at: startedAt)
    // Until 0.3 s after the reply's end replaced Working (or 6 s, for a turn
    // that never hands off), so the swap is always in the trace.
    link = DisplayLinkTarget.link { [weak self] _ in
      guard let self else { return }
      let now = CACurrentMediaTime()
      record(at: now)
      if replacedAt == nil, frames.last?[1] == 1 { replacedAt = now }
      if let replacedAt, now - replacedAt > 0.3 { finish() } else if now - startedAt > 6 { finish() }
    }
  }

  private func finish() {
    guard let link else { return }
    link.invalidate()
    self.link = nil
    LabMarks.workingTrace(sessionID: sessionID, frames: frames)
  }

  private func record(at time: CFTimeInterval) {
    guard let row = sample() else { return }
    // The reply's end draws the copy glyph sharp and nothing else.
    let shown = row.isWorking
      ? pose ?? WorkingHandoffPose(indicatorOpacity: 1, indicatorBlur: 0, indicatorScale: 1, copyOpacity: 0, copyBlur: 0, copyScale: 1)
      : WorkingHandoffPose(indicatorOpacity: 0, indicatorBlur: 0, indicatorScale: 1, copyOpacity: 1, copyBlur: 0, copyScale: 1)
    frames.append([
      ((time - startedAt) * 1000).rounded(), row.isWorking ? 0 : 1, Double(row.top), Double(row.height),
      shown.indicatorBlur, shown.indicatorOpacity, shown.copyBlur, shown.copyOpacity, Double(row.offset),
    ])
  }
}
#endif
