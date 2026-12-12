import ComposableArchitecture
import Observation
import SwiftUI
import UIKit

/// The drawer's session list as a `UICollectionView` (compositional layout,
/// diffable data source, native session cells). The title, search, New
/// Session and Settings stay SwiftUI around it.
///
/// Home's state reaches the cells through one observation pass that is
/// flushed on the layout pass (`viewWillLayoutSubviews`), not on the next
/// main-queue turn as `observe {}` does: so the reveal follows the finger in
/// the same frame, and a pin drop's store change is laid out before
/// `DrawerPinDrag` reads the rows' new places. Only rows whose values changed
/// are reconfigured; a status change touches one cell.
///
/// While the drawer is hidden (shut, or behind Catch Up) nothing is read or
/// applied: changes only mark the list dirty, the observation isn't re-armed,
/// and the drawer starting to show (`drawerWillShow`, the first frame of a
/// drag or a programmatic open) flushes them in one pass. The rows are built
/// once after launch while hidden, so the first open has them already.
@MainActor
final class DrawerListController: UIViewController, UICollectionViewDelegate {
  private let store: StoreOf<HomeFeature>
  private let pinDrag: DrawerPinDrag
  private let timeReveal: DrawerTimeReveal
  private let headerScroll: DrawerHeaderScrollState
  private let shortcutMotion: DrawerShortcutMotion
  private let serverSwap: ServerSwapMotion
  private let search: DrawerSearchState?
  private let iconClient: ProjectIconClient
  var actions: DrawerListActions
  private var inputs: DrawerListInputs
  private var safeArea = UIEdgeInsets.zero

  private(set) var collectionView: UICollectionView!
  private(set) var footerTap: UITapGestureRecognizer?
  private var dataSource: UICollectionViewDiffableDataSource<DrawerListSection, DrawerListItem>!
  private let edgeContainer = UIView()
  private var model = DrawerListModel()
  private var hasApplied = false
  private var liftedID: String?

  private nonisolated struct Dirty: OptionSet, Sendable {
    let rawValue: Int
    static let store = Dirty(rawValue: 1)
    static let shortcuts = Dirty(rawValue: 2)
    static let reveal = Dirty(rawValue: 4)
    static let inputs = Dirty(rawValue: 8)
    static let all: Dirty = [.store, .shortcuts, .reveal, .inputs]
  }

  private var dirty: Dirty = .all
  private var isFlushing = false
  /// The first build, hidden, waits for the turn after the one that made
  /// the list (launch's first frame), then runs once.
  private var prewarm: (scheduled: Bool, allowed: Bool) = (false, false)
  /// The drawer just stopped being hidden: what changed meanwhile lands in
  /// place, as it would have while hidden, rather than animating in.
  private var isRevealing = false
  /// `DrawerListModel.build` passes, counted for `DrawerPerfGateTests`.
  private(set) var builds = 0
  /// What the list shows, for tests.
  var items: [DrawerListItem] { dataSource?.snapshot().itemIdentifiers ?? [] }
  private var needsAnotherPass = false
  private var mounted = (catchUp: false, whatsNew: false)
  private var lastShortcutInputs: DrawerShortcutInputs?
  /// `DrawerListInputs.catchUpFocusRequests` already answered.
  private var answeredFocusRequests: Int
  private var focusPending = false

  private var revealOffset: CGFloat = 0
  private var revealProgress: CGFloat = 0
  private var release: (link: MotionDisplayLink, spring: SpringSolver, progress: CGFloat, offset: CGFloat)?
  /// Server Flow: pictures of the rows of servers the drawer left, by server,
  /// leaving with their names.
  private var leavingRows: [String: [UIView]] = [:]

  init(
    store: StoreOf<HomeFeature>,
    pinDrag: DrawerPinDrag,
    timeReveal: DrawerTimeReveal,
    headerScroll: DrawerHeaderScrollState,
    shortcutMotion: DrawerShortcutMotion,
    serverSwap: ServerSwapMotion,
    search: DrawerSearchState? = nil,
    inputs: DrawerListInputs,
    actions: DrawerListActions
  ) {
    @Dependency(\.projectIconClient) var iconClient
    self.store = store
    self.pinDrag = pinDrag
    self.timeReveal = timeReveal
    self.headerScroll = headerScroll
    self.shortcutMotion = shortcutMotion
    self.serverSwap = serverSwap
    self.search = search
    self.iconClient = iconClient
    self.inputs = inputs
    self.actions = actions
    answeredFocusRequests = inputs.catchUpFocusRequests
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    release?.link.stop()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    let layout = UICollectionViewCompositionalLayout { _, _ in
      let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44))
      let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
      return NSCollectionLayoutSection(group: group)
    }
    let collectionView = DrawerListCollectionView(frame: view.bounds, collectionViewLayout: layout)
    collectionView.suppressesFooterHits = { [weak self] in self?.search?.isFocused != true }
    collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    collectionView.backgroundColor = .clear
    collectionView.showsVerticalScrollIndicator = false
    collectionView.showsHorizontalScrollIndicator = false
    collectionView.alwaysBounceVertical = true
    collectionView.contentInsetAdjustmentBehavior = .never
    // The drawer doesn't make room for search's keyboard; a drag puts it away.
    collectionView.keyboardDismissMode = .interactive
    collectionView.delegate = self
    collectionView.accessibilityIdentifier = "drawer-list"
    // The title band draws its own edge (`DrawerHeaderBackdrop`).
    collectionView.topEdgeEffect.isHidden = true
    view.addSubview(collectionView)
    self.collectionView = collectionView

    // New Session and Settings are SwiftUI over the list; this transparent
    // band under them tells the scroll view where its bottom soft edge runs.
    edgeContainer.isUserInteractionEnabled = false
    let edge = UIScrollEdgeElementContainerInteraction()
    edge.scrollView = collectionView
    edge.edge = .bottom
    edgeContainer.addInteraction(edge)
    view.addSubview(edgeContainer)

    // A touch the list turns away in the footer band lands on this view:
    // a tap there acts as the button drawn at that point, and a tap in the
    // margins or gaps is swallowed rather than opening a row behind the bar.
    let footerTap = UITapGestureRecognizer(target: self, action: #selector(footerTapped(_:)))
    footerTap.delegate = self
    view.addGestureRecognizer(footerTap)
    self.footerTap = footerTap

    configureDataSource()
    serverSwap.onFrame = { [weak self] in self?.placeSwapRows() }
    pinDrag.prepareCollectionViewIfNeeded(near: collectionView)
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (controller: Self, _) in
      controller.reconfigureAll()
    }
    NotificationCenter.default.addObserver(self, selector: #selector(drawerDidUnhide(_:)), name: Self.drawerWillShow, object: nil)
  }

  /// Posted with the drawer's view as it stops being hidden
  /// (`SessionDrawerViewController.setDrawerAvailable`).
  static let drawerWillShow = Notification.Name("DrawerListController.drawerWillShow")

  @objc private func drawerDidUnhide(_ notification: Notification) {
    guard isViewLoaded, !dirty.isEmpty, let shown = notification.object as? UIView, view.isDescendant(of: shown) else { return }
    // Laid out with this frame, together with the inputs the drawer's
    // SwiftUI update brings: one build. The shortcuts are read again too.
    isRevealing = true
    dirty.insert(.shortcuts)
    view.setNeedsLayout()
  }

  /// The list or a view holding it is hidden: nothing on screen to update.
  private var isHiddenInDrawer: Bool {
    var current: UIView? = view
    while let ancestor = current {
      if ancestor.isHidden { return true }
      current = ancestor.superview
    }
    return false
  }

  // MARK: Inputs from SwiftUI

  func update(inputs: DrawerListInputs, safeArea: UIEdgeInsets) {
    if inputs != self.inputs {
      if inputs.catchUpFocusRequests != answeredFocusRequests {
        answeredFocusRequests = inputs.catchUpFocusRequests
        focusPending = true
      }
      self.inputs = inputs
      markDirty(.inputs)
    }
    if safeArea != self.safeArea {
      self.safeArea = safeArea
      view.setNeedsLayout()
    }
    if isViewLoaded { applyEdgeStyle() }
  }

  private func applyEdgeStyle() {
    let bottom = collectionView.bottomEdgeEffect
    bottom.isHidden = inputs.customBottom
    bottom.style = inputs.hardBottomEdge ? .hard : .soft
  }

  override func viewWillLayoutSubviews() {
    super.viewWillLayoutSubviews()
    let insets = UIEdgeInsets(
      top: safeArea.top + inputs.topGap, left: 0,
      bottom: safeArea.bottom + inputs.bottomGap, right: 0
    )
    if collectionView.contentInset != insets {
      let atTop = collectionView.contentOffset.y <= -collectionView.contentInset.top + 0.5
      collectionView.contentInset = insets
      if atTop || !hasApplied { collectionView.contentOffset.y = -insets.top }
    }
    edgeContainer.frame = CGRect(x: 0, y: view.bounds.height - safeArea.bottom, width: view.bounds.width, height: safeArea.bottom)
    let footerBand = safeArea.bottom > 0 ? safeArea.bottom + max(inputs.footerReach, 0) : 0
    (collectionView as? DrawerListCollectionView)?.footerBand = footerBand
    flush()
  }

  // MARK: Observation, flushed on the layout pass

  private nonisolated func changed(_ part: Dirty) {
    if Thread.isMainThread {
      MainActor.assumeIsolated { markDirty(part) }
    } else {
      DispatchQueue.main.async { self.markDirty(part) }
    }
  }

  private func markDirty(_ part: Dirty) {
    dirty.insert(part)
    guard isViewLoaded else { return }
    if isFlushing {
      needsAnotherPass = true
    } else {
      view.setNeedsLayout()
    }
  }

  /// Reads what changed and applies it, re-arming observation on what it read.
  func flush() {
    // A row's menu is open: what changed waits for it to fold away.
    guard isViewLoaded, !dirty.isEmpty, !isFlushing, !pinDrag.holdsList else { return }
    if isHiddenInDrawer, hasApplied || !prewarm.allowed {
      if !hasApplied, !prewarm.scheduled {
        prewarm.scheduled = true
        DispatchQueue.main.async { [weak self] in
          self?.prewarm.allowed = true
          self?.flush()
        }
      }
      return
    }
    let revealing = isRevealing
    isRevealing = false
    isFlushing = true
    defer {
      isFlushing = false
      if needsAnotherPass {
        needsAnotherPass = false
        DispatchQueue.main.async { [weak self] in self?.view.setNeedsLayout() }
      }
    }
    let part = dirty
    dirty = []

    if part.contains(.reveal) {
      let (offset, progress) = withObservationTracking {
        (timeReveal.offset, timeReveal.progress)
      } onChange: { [weak self] in self?.changed(.reveal) }
      // A reveal that ended while the drawer was shut is over before it
      // shows: the drawer opens with the rows home, not springing back.
      revealChanged(offset: offset, progress: progress, settles: !revealing)
    }

    var rebuild = part.contains(.store) || part.contains(.inputs) || !hasApplied
    if part.contains(.shortcuts) || !hasApplied {
      let catchUpFallback = model.shortcuts.showsCatchUp
      let whatsNewFallback = model.shortcuts.showsWhatsNew
      let now = withObservationTracking {
        // Read the slots whatever the fallback says: before its first sync
        // the motion reads nothing observable, and the sync that mounts
        // Catch Up has to bring the list back here.
        _ = (shortcutMotion.catchUp.isMounted, shortcutMotion.whatsNew.isMounted)
        return (shortcutMotion.isCatchUpMounted(fallback: catchUpFallback), shortcutMotion.isWhatsNewMounted(fallback: whatsNewFallback))
      } onChange: { [weak self] in self?.changed(.shortcuts) }
      if now != mounted {
        mounted = now
        rebuild = true
      }
    }
    guard rebuild else { return }

    let inputs = self.inputs
    if let swap = inputs.serverSwap {
      // Before the rows it moves: the title may not have drawn it yet.
      serverSwap.sync(swap, animated: hasApplied, reduceMotion: inputs.reducedMotion)
    }
    let lifted = liftedID
    let mounted = self.mounted
    builds += 1
    let (next, shortcutInputs) = withObservationTracking {
      let state = store.state
      let model = DrawerListModel.build(
        state: state, inputs: inputs, liftedID: lifted,
        catchUpMounted: mounted.catchUp, whatsNewMounted: mounted.whatsNew
      )
      return (model, model.shortcutInputs(isSettingsShown: state.isSettingsShown, isDrawerVisible: inputs.isDrawerVisible && !revealing))
    } onChange: { [weak self] in self?.changed(.store) }
    apply(next)

    if shortcutInputs != lastShortcutInputs {
      lastShortcutInputs = shortcutInputs
      shortcutMotion.sync(shortcutInputs)
    }
    if focusPending {
      focusPending = false
      focusCatchUpRow()
    }
  }

  /// Applies a pin drop's store change at once, before `DrawerPinDrag`
  /// measures the rows in their new places.
  private func flushNow() {
    dirty.insert(.store)
    flush()
    collectionView.layoutIfNeeded()
  }

  // MARK: Data source

  private func configureDataSource() {
    let sessionRegistration = UICollectionView.CellRegistration<DrawerListSessionCell, String> { [weak self] cell, _, id in
      guard let self, let row = self.model.rows[id] else { return }
      cell.configure(row, actions: self.rowActions(for: row), pinDrag: self.pinDrag, iconClient: self.iconClient)
      cell.applyReveal(offset: self.revealOffset, progress: self.revealProgress)
    }
    let headerRegistration = UICollectionView.CellRegistration<DrawerListHeaderCell, DrawerSectionHeaderKind> { [weak self] cell, _, kind in
      guard let self else { return }
      cell.configure(kind: kind, style: self.model.style)
    }
    let ghostRegistration = UICollectionView.CellRegistration<DrawerListGhostCell, Int> { [weak self] cell, _, index in
      guard let self else { return }
      cell.configure(index: index, style: self.model.style, reducedMotion: self.inputs.reducedMotion)
    }
    let hostedRegistration = UICollectionView.CellRegistration<DrawerListHostedCell, DrawerListItem> { [weak self] cell, _, item in
      guard let self else { return }
      cell.backgroundConfiguration = .clear()
      cell.contentConfiguration = self.hostedContent(for: item)
    }
    dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
      switch item {
      case let .session(id):
        collectionView.dequeueConfiguredReusableCell(using: sessionRegistration, for: indexPath, item: id)
      case let .header(kind):
        collectionView.dequeueConfiguredReusableCell(using: headerRegistration, for: indexPath, item: kind)
      case let .ghost(index):
        collectionView.dequeueConfiguredReusableCell(using: ghostRegistration, for: indexPath, item: index)
      case .catchUp, .whatsNew, .deletionError, .empty, .footer, .archived, .serverNote:
        collectionView.dequeueConfiguredReusableCell(using: hostedRegistration, for: indexPath, item: item)
      }
    }
  }

  private func hostedContent(for item: DrawerListItem) -> any UIContentConfiguration {
    let model = self.model
    let style = model.style
    let store = store
    let actions = actions
    let reducedMotion = inputs.reducedMotion
    func shortcut(_ kind: DrawerListShortcutRow.Kind) -> DrawerListShortcutRow {
      DrawerListShortcutRow(
        kind: kind,
        motion: shortcutMotion,
        shortcuts: model.shortcuts,
        style: style,
        reducedMotion: reducedMotion,
        showsCatchUp: model.shortcuts.showsCatchUp,
        showsWhatsNew: model.shortcuts.showsWhatsNew,
        openCatchUp: actions.openCatchUp,
        markAllRead: { _ = store.send(.catchUpMarkAllReadTapped) },
        openWhatsNew: actions.openWhatsNew,
        hideWhatsNew: { _ = store.send(.whatsNew(.hideTapped)) }
      )
    }
    switch item {
    case .catchUp:
      return UIHostingConfiguration { shortcut(.catchUp) }.margins(.all, 0)
    case .whatsNew:
      return UIHostingConfiguration { shortcut(.whatsNew) }.margins(.all, 0)
    case .deletionError:
      return UIHostingConfiguration { DrawerListDeletionErrorRow(message: model.deletionError ?? "", style: style) }.margins(.all, 0)
    case .empty:
      return UIHostingConfiguration { DrawerListEmptyRow(search: model.search, style: style) }.margins(.all, 0)
    case .footer:
      let footer = model.footer ?? .loading
      return UIHostingConfiguration {
        DrawerListFooterRow(footer: footer, style: style) { _ = store.send(.sessionPages(.retryTapped)) }
      }.margins(.all, 0)
    case .archived:
      return UIHostingConfiguration {
        DrawerListArchivedRow(style: style) { _ = store.send(.inboxSidebar(.archived(.pageShown(true)))) }
      }.margins(.all, 0)
    case .serverNote:
      guard let note = model.serverNote else { return UIListContentConfiguration.cell() }
      return UIHostingConfiguration {
        DrawerServerNoteRow(note: note, style: style) { _ = store.send(.serverSwitchNoteActionTapped) }
      }.margins(.all, 0)
    case .header, .session, .ghost:
      return UIListContentConfiguration.cell()
    }
  }

  private func rowActions(for row: DrawerListRow) -> DrawerListRowActions {
    let store = store
    let id = row.session.id
    let session = row.session
    let isPinned = row.isPinnedSection
    let unread = row.unread
    return DrawerListRowActions(
      select: { [weak self] in self?.actions.select(id) },
      pressed: { store.send(.drawerRowPressed(id)) },
      menu: { [weak self] in self?.actions.menu(session, isPinned) ?? UIMenu(children: []) },
      beginDrag: { [weak self] dragSession, source in self?.beginPinDrag(id, dragSession: dragSession, source: source) },
      lifted: { [weak self] in self?.setLifted($0) },
      togglePin: { store.send(.togglePin(id)) },
      toggleRead: { store.send(unread ? .markRead(id) : .markUnread(id)) },
      toggleMute: { store.send(.toggleMute(id)) },
      toggleHidden: { store.send(.toggleHidden(id)) },
      archive: { store.send(.inboxSidebar(.archiveTapped(sessionID: id, title: session.title))) },
      delete: { store.send(.deleteSessionTapped(id)) },
      movePinUp: { store.send(.movePinUp(id)) },
      movePinDown: { store.send(.movePinDown(id)) }
    )
  }

  private func apply(_ next: DrawerListModel) {
    let previous = model
    model = next
    let structure = DrawerListModel.order.map { next.sections[$0] ?? [] }
    let oldStructure = DrawerListModel.order.map { previous.sections[$0] ?? [] }
    var snapshot: NSDiffableDataSourceSnapshot<DrawerListSection, DrawerListItem>
    if !hasApplied || structure != oldStructure {
      snapshot = NSDiffableDataSourceSnapshot()
      for section in DrawerListModel.order {
        snapshot.appendSections([section])
        snapshot.appendItems(next.sections[section] ?? [], toSection: section)
      }
    } else {
      snapshot = dataSource.snapshot()
    }
    let present = Set(snapshot.itemIdentifiers)
    var reconfigure: [DrawerListItem] = []
    if hasApplied {
      let styleChanged = previous.style != next.style
      for (id, row) in next.rows where previous.rows[id] != nil && previous.rows[id] != row {
        reconfigure.append(.session(id))
      }
      if styleChanged || previous.headerFollows != next.headerFollows {
        reconfigure += [.header(.pinned), .header(.recents)]
      }
      if styleChanged || previous.shortcuts != next.shortcuts || previous.reducedMotion != next.reducedMotion {
        reconfigure += [.catchUp, .whatsNew]
      }
      if styleChanged || previous.deletionError != next.deletionError { reconfigure.append(.deletionError) }
      if styleChanged || previous.search != next.search { reconfigure.append(.empty) }
      if styleChanged || previous.footer != next.footer { reconfigure.append(.footer) }
      if styleChanged || previous.serverNote != next.serverNote { reconfigure.append(.serverNote) }
    }
    reconfigure = reconfigure.filter { present.contains($0) }
    let structural = !hasApplied || structure != oldStructure
    guard structural || !reconfigure.isEmpty else {
      // A page that changed no row still reads the next while the footer shows.
      if next.footer == .loading { loadMoreIfFooterVisible() }
      return
    }
    if !reconfigure.isEmpty { snapshot.reconfigureItems(reconfigure) }
    let switchedServer = hasApplied && previous.serverID != next.serverID
    // Pin, Unpin and Move Up/Down outside a drag (the menu, VoiceOver): the
    // row travels to its new place, the rows between make room and the
    // Pinned header fades in or out, all in one move. A drag lands its own.
    let movesPins = hasApplied && !switchedServer && structural
      && previous.sections[.pinned] != next.sections[.pinned]
      && previous.search == next.search
      && pinDrag.activeSessionID == nil && !pinDrag.isDisplayLinkRunning
      && view.window != nil && UIView.areAnimationsEnabled
    let ghosted = oldStructure.joined().contains { if case .ghost = $0 { true } else { false } }
    if switchedServer, inputs.serverSwap != nil, view.window != nil {
      swapRows(from: previous.serverID, snapshot)
    } else if switchedServer || (ghosted && inputs.serverSwap != nil), view.window != nil {
      // Another server's Home arriving in place cross-fades the list.
      Motion.swap.crossDissolve(collectionView, reduceMotion: inputs.reducedMotion) {
        self.dataSource.applySnapshotUsingReloadData(snapshot)
      }
    } else if movesPins, inputs.reducedMotion {
      Motion.reduced.crossDissolve(collectionView, reduceMotion: true) {
        self.dataSource.apply(snapshot, animatingDifferences: false)
      }
    } else if movesPins {
      Motion.layout.animate(reduceMotion: false) {
        self.dataSource.apply(snapshot, animatingDifferences: true)
      }
    } else {
      dataSource.apply(snapshot, animatingDifferences: false)
    }
    hasApplied = true
    // A page too short to push the footer out of view reads the next one.
    if next.footer == .loading { loadMoreIfFooterVisible() }
  }

  /// Asks for the next page while the footer is on screen, after this pass.
  private func loadMoreIfFooterVisible() {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.model.footer == .loading,
            let path = self.dataSource.indexPath(for: .footer),
            self.collectionView.indexPathsForVisibleItems.contains(path) else { return }
      self.store.send(.sessionPages(.loadMoreRequested))
    }
  }

  // MARK: Server Flow

  /// Title Leads: the rows it leaves hang off their name as it goes, and
  /// the new server's rows follow its name in.
  private func swapRows(from server: String, _ snapshot: NSDiffableDataSourceSnapshot<DrawerListSection, DrawerListItem>) {
    // Rows coming back before they left turn round as live rows.
    for (id, views) in leavingRows where id == server || id == model.serverID {
      views.forEach { $0.removeFromSuperview() }
      leavingRows[id] = nil
    }
    var pictures: [UIView] = []
    for cell in orderedVisibleCells() {
      let content = cell.contentView
      guard let picture = content.snapshotView(afterScreenUpdates: false) else { continue }
      picture.bounds = content.bounds
      picture.center = collectionView.convert(content.center, from: cell)
      picture.transform = content.transform
      picture.alpha = content.alpha
      picture.isUserInteractionEnabled = false
      picture.isAccessibilityElement = false
      collectionView.addSubview(picture)
      pictures.append(picture)
      content.transform = .identity
      content.alpha = 1
    }
    leavingRows[server] = pictures
    dataSource.applySnapshotUsingReloadData(snapshot)
    collectionView.layoutIfNeeded()
    placeSwapRows()
  }

  /// Places every row from the swap's springs, live and leaving.
  private func placeSwapRows() {
    guard isViewLoaded, inputs.serverSwap != nil else { return }
    let travel = swapTravel
    let cells = orderedVisibleCells()
    for (cell, pose) in zip(cells, serverSwap.rows(of: model.serverID, count: cells.count)) {
      place(cell.contentView, pose, travel: travel)
    }
    let leaving = Set(serverSwap.leaving)
    for (id, views) in leavingRows {
      guard leaving.contains(id) else {
        views.forEach { $0.removeFromSuperview() }
        leavingRows[id] = nil
        continue
      }
      for (picture, pose) in zip(views, serverSwap.rows(of: id, count: views.count)) {
        place(picture, pose, travel: travel)
      }
    }
  }

  private var swapTravel: CGFloat {
    inputs.reducedMotion ? 0 : ServerFlowTunables.listTravel.value
  }

  private func place(_ view: UIView, _ pose: ServerSwapMotion.RowPose, travel: CGFloat) {
    let offset = pose.position * travel
    let transform = abs(offset) < 0.01 ? .identity : CGAffineTransform(translationX: 0, y: offset)
    if view.transform != transform { view.transform = transform }
    if view.alpha != pose.opacity { view.alpha = pose.opacity }
  }

  private func orderedVisibleCells() -> [UICollectionViewCell] {
    collectionView.visibleCells.sorted { $0.frame.minY < $1.frame.minY }
  }

  private func reconfigureAll() {
    guard hasApplied else { return }
    var snapshot = dataSource.snapshot()
    snapshot.reconfigureItems(snapshot.itemIdentifiers)
    dataSource.apply(snapshot, animatingDifferences: false)
    collectionView.collectionViewLayout.invalidateLayout()
  }

  // MARK: Time reveal

  private func revealChanged(offset: CGFloat, progress: CGFloat, settles: Bool) {
    // `DrawerTimeReveal` springs back with `withAnimation`, which UIKit never
    // sees: the model lands on zero at once. The rows spring back here, on
    // the same spring, from where they are.
    if settles, offset == 0, progress == 0, revealOffset > 0.5 || revealProgress > 0.01 {
      springBack()
      return
    }
    release?.link.stop()
    release = nil
    showReveal(offset: offset, progress: progress)
  }

  private func springBack() {
    release?.link.stop()
    let reduced = inputs.reducedMotion
    let startOffset = revealOffset
    let startProgress = revealProgress
    // Back on `Motion.release`, critically damped from the drawn pose: no
    // bounce on the way home. Under Reduce Motion the time fades out.
    let spring = reduced
      ? SpringSolver(.reduced, value: 1, target: 0, positionEpsilon: 0.002, velocityEpsilon: 0.02)
      : SpringSolver(.release, value: startOffset, target: 0, positionEpsilon: 0.1, velocityEpsilon: 1)
    let link = MotionDisplayLink(surface: "drawer-list-reveal") { [weak self] tick in
      guard let self, var release = self.release else { return .stop }
      let step = release.spring.step(dt: tick.dt)
      self.release = release
      if step.isSettled {
        self.release = nil
        self.showReveal(offset: 0, progress: 0)
        return .stop
      }
      if reduced {
        self.showReveal(offset: 0, progress: release.progress * max(step.value, 0))
      } else {
        let fraction = release.offset > 0 ? min(max(step.value, 0) / release.offset, 1) : 0
        self.showReveal(offset: step.value, progress: release.progress * fraction)
      }
      return .continue
    }
    release = (link, spring, startProgress, startOffset)
    link.start()
  }

  private func showReveal(offset: CGFloat, progress: CGFloat) {
    revealOffset = offset
    revealProgress = progress
    for case let cell as DrawerListSessionCell in collectionView.visibleCells {
      cell.applyReveal(offset: offset, progress: progress)
    }
  }

  // MARK: Pin drag

  private func setLifted(_ id: String?) {
    guard liftedID != id else { return }
    liftedID = id
    flushInputsNow()
  }

  private func flushInputsNow() {
    dirty.insert(.inputs)
    flush()
  }

  /// `HomeView.beginPinDrag`, with this list's lift and a drop that lands
  /// in the same pass.
  private func beginPinDrag(_ id: String, dragSession: any UIDragSession, source: UIView?) {
    let state = store.state
    let (pinned, recents) = state.drawerSessions
    let pinnedIDs = pinned.map(\.id)
    let recentIDs = recents.map(\.id)
    let pinnedSet = Set(pinnedIDs)
    let unpinnedOrder = state.visibleSessions
      .filter { $0.id == id || !pinnedSet.contains($0.id) }
      .sorted { $0.updatedAt > $1.updatedAt }
      .map(\.id)
    let store = store
    pinDrag.beginDrag(
      sessionID: id,
      isPinnedSection: state.isPinned(id),
      pinnedIDs: pinnedIDs,
      recentIDs: recentIDs,
      unpinnedRecentsIndex: unpinnedOrder.firstIndex(of: id) ?? 0,
      showsShortcuts: state.search.isEmpty && (mounted.catchUp || mounted.whatsNew),
      reducedMotion: inputs.reducedMotion,
      dragSession: dragSession,
      sourceView: source,
      onZoneCrossed: { entered in store.send(.drawerPinZoneCrossed(entered: entered)) },
      onSlotChanged: { store.send(.drawerPinSlotChanged) },
      onDropReleased: { id, index in store.send(.drawerRowDropReleased(sessionID: id, pinnedIndex: index)) },
      onDrop: { [weak self] id, index in
        store.send(.drawerRowDropped(sessionID: id, pinnedIndex: index))
        self?.flushNow()
      },
      onSetLifted: { [weak self] in self?.setLifted($0) }
    )
  }

  // MARK: Scrolling

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    let fade = max(DrawerTunables.fade.value, 1)
    let scrolled = min(max(scrollView.contentOffset.y + scrollView.contentInset.top, 0), fade)
    headerScroll.update((scrolled * 2).rounded() / 2)
  }

  func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
    (cell as? DrawerListSessionCell)?.applyReveal(offset: revealOffset, progress: revealProgress)
    if dataSource.itemIdentifier(for: indexPath) == .footer { loadMoreIfFooterVisible() }
    if inputs.serverSwap != nil {
      if serverSwap.isMoving {
        placeSwapRows()
      } else if !cell.contentView.transform.isIdentity || cell.contentView.alpha != 1 {
        cell.contentView.transform = .identity
        cell.contentView.alpha = 1
      }
    }
  }

  func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }
  func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { false }

  // MARK: Accessibility

  /// Leaving Catch Up by Back, Done or VoiceOver's escape: VoiceOver lands
  /// on the Catch Up row itself (the hosted button, not its cell), or on the
  /// highlighted session if Catch Up has nothing left to show.
  private func focusCatchUpRow() {
    guard UIAccessibility.isVoiceOverRunning || Self.isFocusTraced else { return }
    // Once the drawer is back in the accessibility tree (after this update).
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let target = self.catchUpFocusTarget()
      #if DEBUG
      if Self.isFocusTraced { self.focusTrace.accessibilityValue = target?.identifier ?? "none" }
      #endif
      guard let target else { return }
      UIAccessibility.post(notification: .layoutChanged, argument: target.element)
    }
  }

  private func catchUpFocusTarget() -> (element: Any, identifier: String)? {
    if let path = dataSource.indexPath(for: .catchUp), let cell = collectionView.cellForItem(at: path) {
      // The hosted button; else its cell, where VoiceOver takes the first
      // element inside.
      if let element = Self.accessibilityElement(identified: "drawer-catch-up", in: cell.contentView) {
        return (element, "drawer-catch-up")
      }
      return (cell.contentView, "drawer-catch-up-cell")
    }
    if let id = inputs.selectedSessionID, let path = dataSource.indexPath(for: .session(id)),
       let cell = collectionView.cellForItem(at: path) as? DrawerListSessionCell {
      return (cell.accessibilityRow, cell.accessibilityRow.accessibilityIdentifier ?? "drawer-row")
    }
    return nil
  }

  /// The element VoiceOver reads with this identifier: a view, or one of a
  /// hosting view's SwiftUI elements.
  static func accessibilityElement(identified identifier: String, in root: NSObject) -> NSObject? {
    // A view's elements and its subviews overlap; visiting each once keeps
    // the walk linear (twice per level is exponential in a hosted tree).
    var seen = Set<ObjectIdentifier>()
    var queue: [NSObject] = [root]
    while !queue.isEmpty {
      let node = queue.removeFirst()
      guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
      if node.isAccessibilityElement, accessibilityIdentifier(of: node) == identifier { return node }
      // `accessibilityElementCount()` is `NSNotFound` for a non-container.
      let count = node.accessibilityElementCount()
      let elements: [Any] = node.accessibilityElements
        ?? (count > 0 && count < 10_000 ? (0..<count).compactMap { node.accessibilityElement(at: $0) } : [])
      queue += elements.compactMap { $0 as? NSObject }
      if let view = node as? UIView { queue += view.subviews }
    }
    return nil
  }

  /// SwiftUI's elements answer `accessibilityIdentifier` without declaring
  /// `UIAccessibilityIdentification`.
  private static func accessibilityIdentifier(of node: NSObject) -> String? {
    if let identification = node as? UIAccessibilityIdentification { return identification.accessibilityIdentifier }
    let selector = NSSelectorFromString("accessibilityIdentifier")
    guard node.responds(to: selector) else { return nil }
    return node.perform(selector)?.takeUnretainedValue() as? String
  }

  #if DEBUG
  /// `-lab-a11y-focus-trace`: answers focus requests without VoiceOver and
  /// shows what it focused as `drawer-a11y-focus-trace`'s value.
  static let isFocusTraced = ProcessInfo.processInfo.arguments.contains("-lab-a11y-focus-trace")
  private lazy var focusTrace: UIView = {
    let trace = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    trace.isUserInteractionEnabled = false
    trace.isAccessibilityElement = true
    trace.accessibilityIdentifier = "drawer-a11y-focus-trace"
    trace.accessibilityValue = "none"
    view.addSubview(trace)
    return trace
  }()
  #else
  static let isFocusTraced = false
  #endif
}

extension DrawerListController: UIGestureRecognizerDelegate {
  /// Only touches the list turned away (`DrawerListCollectionView.footerBand`)
  /// reach this view itself; anything on a row or the SwiftUI controls
  /// never does.
  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    touch.view === view
  }

  /// A horizontal drawer pan starting over the footer wins over a fallback tap.
  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
    other is DirectionalPanGestureRecognizer
  }

  @objc fileprivate func footerTapped(_ recognizer: UITapGestureRecognizer) {
    let location = recognizer.location(in: view)
    let leadingX = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      ? view.bounds.width - location.x
      : location.x
    actions.footerTapped(CGPoint(x: leadingX, y: view.bounds.height - location.y))
  }
}

/// The drawer's list. Rows scrolled under New Session, Call and Settings never
/// take a touch there: the band their controls cover (`footerBand`, the bar's
/// safe area plus the controls' raised reach) is outside the list, so a tap
/// aimed at a button — or catching a margin, gap, corner or disabled button —
/// can't open the session beneath it, wherever the SwiftUI controls' own hit
/// regions happen to end.
final class DrawerListCollectionView: UICollectionView {
  var footerBand: CGFloat = 0
  var suppressesFooterHits: () -> Bool = { true }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    if footerBand > 0, suppressesFooterHits(), point.y - bounds.minY >= bounds.height - footerBand {
      return false
    }
    return super.point(inside: point, with: event)
  }
}

/// The SwiftUI side of the drawer's list: hosts `DrawerListController` in the
/// drawer, passing Home's store, the drawer's motion objects, the view-local
/// inputs and the actions only `HomeView` can perform.
struct DrawerListView: UIViewControllerRepresentable {
  let store: StoreOf<HomeFeature>
  let pinDrag: DrawerPinDrag
  let timeReveal: DrawerTimeReveal
  let headerScroll: DrawerHeaderScrollState
  let shortcutMotion: DrawerShortcutMotion
  let serverSwap: ServerSwapMotion
  let search: DrawerSearchState
  let inputs: DrawerListInputs
  let actions: DrawerListActions
  let safeArea: EdgeInsets

  func makeUIViewController(context: Context) -> DrawerListController {
    let controller = DrawerListController(
      store: store,
      pinDrag: pinDrag,
      timeReveal: timeReveal,
      headerScroll: headerScroll,
      shortcutMotion: shortcutMotion,
      serverSwap: serverSwap,
      search: search,
      inputs: inputs,
      actions: actions
    )
    controller.loadViewIfNeeded()
    controller.update(inputs: inputs, safeArea: uiInsets)
    return controller
  }

  func updateUIViewController(_ controller: DrawerListController, context: Context) {
    controller.actions = actions
    controller.update(inputs: inputs, safeArea: uiInsets)
  }

  private var uiInsets: UIEdgeInsets {
    UIEdgeInsets(top: safeArea.top, left: safeArea.leading, bottom: safeArea.bottom, right: safeArea.trailing)
  }
}

/// Catch Up, What’s New, and the notices: hosted SwiftUI. The list insets
/// itself by the safe area it's handed (`update`); a hosted cell scrolled
/// under the status bar would also pad itself by UIKit's and grow, pushing
/// every row below it back down.
final class DrawerListHostedCell: UICollectionViewCell {
  override var safeAreaInsets: UIEdgeInsets { .zero }
}
