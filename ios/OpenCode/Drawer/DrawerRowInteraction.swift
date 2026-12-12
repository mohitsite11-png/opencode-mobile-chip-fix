import ComposableArchitecture
#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// A drawer row's touches. A hold opens the menu over the lifted row; rows
/// also lift to pin, unpin, or reorder:
/// UIKit coordinates a context menu and a drag when both interactions belong
/// to the same view, where SwiftUI List's separate menu/reorder recognizers
/// compete for the hold, leaving the menu open instead of starting a drag.
///
/// The reorder is live, like a native list: the lifted row's slot becomes a
/// gap, pinned rows glide apart around the hover slot, and the preview
/// lands in the gap wherever the finger lifts.
struct DrawerRowInteraction {
  var sessionID: String
  var reorderable: Bool = true
  var pinDrag: DrawerPinDrag? = nil
  var select: () -> Void
  /// A finger rested on the row (`Coordinator.pressDelay`) or tapped it,
  /// ahead of the tap's selection; never a finger that scrolls the list.
  var pressed: () -> Void
  var menu: () -> UIMenu
  var beginDrag: ((any UIDragSession, UIView?) -> Void)? = nil
  /// Multiple Windows (iPad): the drag also carries this session's
  /// window activity, so dropping it out of the list makes a window.
  var windowTarget: SessionWindowTarget? = nil
  var lifted: (String?) -> Void
  var reducedMotion = false

  /// Gives `view` the row's touches, all answered by `coordinator`: the
  /// hold menu, the lift and drag, drops, the tap and the touch observer.
  static func install(on view: DrawerRowView, coordinator: Coordinator) {
    view.sessionID = coordinator.row.sessionID
    view.addInteraction(UIContextMenuInteraction(delegate: coordinator))
    let drag = UIDragInteraction(delegate: coordinator)
    drag.isEnabled = coordinator.row.reorderable
    view.addInteraction(drag)
    view.addInteraction(UIDropInteraction(delegate: coordinator))
    let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.selectRow))
    tap.delegate = coordinator
    view.addGestureRecognizer(tap)
    let lift = LiftTouchObserver(
      began: { [weak coordinator] view, first in coordinator?.touchBegan(in: view, first: first) },
      ended: { [weak coordinator] cancelled in coordinator?.touchEnded(cancelled: cancelled) }
    )
    lift.delegate = coordinator
    view.addGestureRecognizer(lift)
    view.onAttach = { [weak coordinator, weak view] in coordinator?.row.pinDrag?.prepareCollectionViewIfNeeded(near: view) }
    view.onDetach = { [weak coordinator, weak view] in coordinator?.detach(view) }
    view.onResize = { [weak coordinator] in coordinator?.releaseIfIdle() }
  }

  final class DrawerRowView: UIView {
    var sessionID = ""
    var onAttach: (() -> Void)?
    /// Leaving the window (the drawer's list dropped it) ends any hold.
    var onDetach: (() -> Void)?
    /// A new size (rotation, a new drawer width) leaves no stale lift behind.
    var onResize: (() -> Void)?
    /// The held row's copy stands in for the row (`true`) or has given
    /// its place back (`false`). A list cell hides its own drawing, so the
    /// row's slot stays empty wherever the row moves while the menu closes;
    /// without a handler an opaque cover hides the row in place.
    var onHeld: ((Bool) -> Void)?
    private var lastSize: CGSize = .zero

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil { onDetach?() } else { onAttach?() }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      if bounds.size != lastSize {
        if lastSize != .zero { onResize?() }
        lastSize = bounds.size
      }
    }
  }

  /// Watches the row's touches without taking them, so a hold that lifts
  /// the row but never opens its menu (the finger lifted early) still
  /// releases the lift.
  final class LiftTouchObserver: UIGestureRecognizer {
    /// The row's view, and whether the touch is the hold's first finger.
    private let began: (UIView?, Bool) -> Void
    private let ended: (_ cancelled: Bool) -> Void
    init(
      began: @escaping (UIView?, Bool) -> Void,
      ended: @escaping (_ cancelled: Bool) -> Void
    ) {
      self.began = began
      self.ended = ended
      super.init(target: nil, action: nil)
      cancelsTouchesInView = false
      delaysTouchesBegan = false
      delaysTouchesEnded = false
    }
    private var fingers = 0
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      began(view, fingers == 0)
      fingers += touches.count
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      ended(false)
      state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      ended(true)
      state = .failed
    }
    override func reset() {
      fingers = 0
      super.reset()
    }
  }

  final class Coordinator: NSObject, UIContextMenuInteractionDelegate, UIDragInteractionDelegate, UIDropInteractionDelegate,
    UIGestureRecognizerDelegate
  {
    final class DraggedPin {
      let id: String
      /// The preview is animating into the gap; the row reappears when it lands.
      var landing = false
      init(id: String) { self.id = id }
    }
    var row: DrawerRowInteraction
    init(row: DrawerRowInteraction) { self.row = row }
    @objc func selectRow() { row.select() }

    isolated deinit {
      releaseHeld()
    }

    /// The observer watches alongside every other recognizer on the row.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
      gestureRecognizer is LiftTouchObserver || other is LiftTouchObserver
    }

    /// A tap lands on touch-up, after the drawer's pan has failed, so a drag
    /// that slides the rows or closes the drawer never opens the row it
    /// started on.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
      !(gestureRecognizer is LiftTouchObserver) && other is DirectionalPanGestureRecognizer
    }

    /// The platter is a frozen copy the system removes with its raised
    /// surface still up; the dropped row takes that surface over and puts
    /// it down. Called again as the platter goes, in case the drop committed
    /// while it was still flying.
    static func land(_ id: String, near view: UIView?) {
      let list = view as? UICollectionView ?? cell(containing: view)?.superview as? UICollectionView
      let cell = list?.visibleCells.first { ($0 as? DrawerListSessionCell)?.row?.session.id == id }
      (cell as? DrawerListSessionCell)?.land()
    }

    private static func cell(containing view: UIView?) -> UICollectionViewCell? {
      var ancestor = view
      while let current = ancestor {
        if let cell = current as? UICollectionViewCell { return cell }
        ancestor = current.superview
      }
      return nil
    }

    /// Where a pin's row currently sits. Rows move during the drag, so the
    /// lift-time position is stale by the time the preview comes back down.
    private static func target(for id: String, near view: UIView?) -> UIDragPreviewTarget? {
      guard let list = view as? UICollectionView ?? cell(containing: view)?.superview as? UICollectionView,
            let window = list.window else { return nil }
      for cell in list.visibleCells where cell.window != nil {
        guard rowView(in: cell.contentView, id: id) != nil else { continue }
        let content = cell.contentView
        return UIDragPreviewTarget(container: window, center: content.convert(CGPoint(x: content.bounds.midX, y: content.bounds.midY), to: window))
      }
      return nil
    }

    private static func rowView(in view: UIView, id: String) -> DrawerRowView? {
      if let row = view as? DrawerRowView, row.sessionID == id { return row }
      for subview in view.subviews {
        if let row = rowView(in: subview, id: id) { return row }
      }
      return nil
    }

    /// The row as it looked when the hold began, and where. The held row,
    /// a drag that grows out of it and a menu Pin or Unpin's move all show
    /// this one bitmap: a later capture would find the row already hidden.
    private var held: (image: UIImage, frame: CGRect, raised: Bool)?
    /// The last hold's bitmap, for a drag that grows out of it: UIKit can
    /// close the menu, releasing the hold, before the drag begins.
    private var lastHeld: (image: UIImage, raised: Bool)?
    /// That bitmap on its raised surface, exactly over the row, drawn by
    /// the drawer itself: UIKit grows and shifts whatever preview it lifts
    /// for a menu, so the held row would jump. In the window, brought above
    /// the menu's dim once it's there, so the row stays bright and still
    /// while everything else dims. Owned here and removed on every way a
    /// hold ends: the menu closing, a drag ending, a lift cancelled before
    /// either, the row leaving its window or changing size, and this
    /// coordinator going away.
    private var liftView: DrawerLiftView?
    /// What UIKit lifts for the menu instead: an empty view over the row
    /// with no background or shadow, so the system's platter never shows
    /// and the menu still opens beside the row.
    private var proxy: UIView?
    /// Hides the row's own place while it's held. Inside the row's own
    /// view, so it goes wherever the row goes.
    private var cover: UIView?
    /// A drag grew out of the hold; it releases the bitmap when it ends.
    private var isDragActive = false
    /// The menu is on screen.
    private var isMenuVisible = false
    /// A menu Pin or Unpin is carrying the held row to its new place.
    private var isTravelling = false
    /// This row's open menu keeps the list as it is (`DrawerPinDrag.holdsList`).
    private var isHoldingList = false
    private weak var heldList: UICollectionView?
    /// The menu's fold, after which the list and the row move.
    private var pendingFold: DispatchWorkItem?
    /// How many items the open menu has, to tell whether it fits beside the row.
    private var menuItems = 0
    /// The held row sits above the menu's dim (`menuFits`).
    private var liftsAboveMenu = false
    /// The release a lifted finger schedules; a new touch or hold cancels it.
    private var pendingRelease: DispatchWorkItem?

    /// Every row's frozen bitmap still in a window. A drop can finish on a
    /// row other than the one lifted (and a reordered row's coordinator can
    /// miss its own end), so the end of any drag clears them all.
    private static let liftViews = NSHashTable<UIView>.weakObjects()
    #if DEBUG
    /// `-lab-lift-trace`: the lift and the cover are findable by UI tests.
    static let isTraced = ProcessInfo.processInfo.arguments.contains("-lab-lift-trace")
    #else
    static let isTraced = false
    #endif

    /// The lift is going back into the list (the menu closing, a drop, a
    /// cancelled drag): its raised surface goes down with the system's
    /// return, so it matches the row it hands over to, which has none.
    static func settleAllHeld() {
      for case let lift as DrawerLiftView in liftViews.allObjects { lift.isRaised = false }
    }

    static func releaseAllHeld() {
      for lift in liftViews.allObjects { lift.removeFromSuperview() }
      liftViews.removeAllObjects()
    }

    func releaseHeld() {
      pendingRelease?.cancel()
      pendingRelease = nil
      pendingFold?.cancel()
      pendingFold = nil
      liftView?.removeFromSuperview()
      liftView = nil
      proxy?.removeFromSuperview()
      proxy = nil
      removeCover()
      held = nil
      isMenuVisible = false
      isTravelling = false
      liftsAboveMenu = false
      resumeList()
    }

    /// The list applies what changed while this row's menu was open, with
    /// its own move, now.
    private func resumeList() {
      guard isHoldingList else { return }
      isHoldingList = false
      row.pinDrag?.holdsList = false
      let host = heldList?.superview
      heldList = nil
      host?.setNeedsLayout()
      host?.layoutIfNeeded()
    }

    private func removeCover() {
      guard let cover else { return }
      (cover.superview as? DrawerRowView)?.onHeld?(false)
      cover.removeFromSuperview()
      self.cover = nil
    }

    func releaseHeldIfNotDragging() {
      guard !isDragActive else { return }
      releaseHeld()
    }

    private func cancelActiveDrag(near view: UIView?) {
      diagnostics?.record("cancel row")
      isDragActive = false
      releaseHeld()
      Self.releaseAllHeld()
      row.pinDrag?.cancelDrag(near: view)
      row.lifted(nil)
    }

    func detach(_ view: DrawerRowView?) {
      if isDragActive || row.pinDrag?.activeSessionID == row.sessionID {
        // A recycled cell can leave the list mid-drag; with the drawer
        // drawing the lifted row, only the list leaving its window ends it.
        let collectionView = Self.cell(containing: view)?.superview as? UICollectionView
          ?? (row.pinDrag?.drawsLiftedRow == true ? row.pinDrag?.activeCollectionView : nil)
        if collectionView?.window == nil {
          cancelActiveDrag(near: view)
          return
        }
      }
      releaseHeldIfNotDragging()
    }

    func dismantle(_ view: DrawerRowView) {
      let isActiveRow = isDragActive
        || (!row.sessionID.isEmpty && row.pinDrag?.activeSessionID == row.sessionID)
      guard isActiveRow else {
        releaseHeldIfNotDragging()
        return
      }
      // A long auto-scroll recycles the dragged row's cell. The drawer draws
      // the lifted row itself (`DrawerLiftedRow`) and the session carries
      // on, so the drag outlives the cell and ends through it as usual.
      if row.pinDrag?.drawsLiftedRow == true, row.pinDrag?.activeCollectionView?.window != nil {
        releaseHeld()
        return
      }
      cancelActiveDrag(near: view)
    }

    /// Nothing is using the lift: no menu on screen, no drag under way and
    /// no move to a new place.
    func releaseIfIdle() {
      guard !isMenuVisible, !isDragActive, !isTravelling else { return }
      releaseHeld()
    }

    /// The finger lifted. A hold that opened its menu is released when the
    /// menu closes; one that never opened it puts its surface down and gives
    /// the row back. A lifted finger never opens the menu, so at once; a
    /// cancelled touch can be the menu taking the touch over, so a moment
    /// later, by when the menu would be showing.
    func touchEnded(cancelled: Bool = false) {
      endPress(tapped: !cancelled)
      guard held != nil else { return }
      pendingRelease?.cancel()
      // The list scrolling or the drawer moving took the touch: the row goes
      // with them at once, never left behind over them.
      if cancelled, Self.isPanning(cover?.superview) {
        pendingRelease = nil
        return releaseIfIdle()
      }
      let release = DispatchWorkItem { [weak self] in self?.settleUnheld() }
      pendingRelease = release
      DispatchQueue.main.asyncAfter(deadline: .now() + (cancelled ? 0.3 : 0), execute: release)
    }

    /// A hold that ended without its menu: the surface goes down, then the
    /// row takes its place back.
    private func settleUnheld() {
      pendingRelease = nil
      guard let lift = liftView, !isMenuVisible, !isDragActive, !isTravelling else { return releaseIfIdle() }
      Motion.press.animate(.exit, reduceMotion: row.reducedMotion, animations: { lift.isRaised = false }) { [weak self, weak lift] _ in
        guard let self, let lift, self.liftView === lift else { return }
        self.releaseIfIdle()
      }
    }

    /// A new touch on the row: an earlier hold's late release must not take
    /// this one's lift.
    func touchBegan(in view: UIView? = nil, first: Bool = true) {
      pendingRelease?.cancel()
      pendingRelease = nil
      diagnostics?.touchBegan(row.sessionID, first: first)
      beginPress(in: view)
    }

    /// How long a finger rests on a row before it's a press (the session's
    /// transcript starts loading), unless the list starts scrolling first.
    static let pressDelay: DispatchTimeInterval = .milliseconds(80)
    private var pendingPress: (work: DispatchWorkItem, list: UIScrollView?)?

    /// A finger landing on a moving list stops it, and one that starts a
    /// scroll isn't choosing a row: neither reads a transcript. Only a
    /// finger that rests, or taps, does.
    private func beginPress(in view: UIView?) {
      pendingPress?.work.cancel()
      pendingPress = nil
      let list = Self.scrollView(containing: view)
      guard !Self.isMoving(list) else { return }
      let work = DispatchWorkItem { [weak self] in self?.firePress() }
      pendingPress = (work, list)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.pressDelay, execute: work)
    }

    /// The finger lifted before the delay: a tap commits the press now.
    private func endPress(tapped: Bool) {
      guard let pending = pendingPress else { return }
      pending.work.cancel()
      if tapped { firePress() } else { pendingPress = nil }
    }

    private func firePress() {
      guard let pending = pendingPress else { return }
      pendingPress = nil
      guard !Self.isMoving(pending.list) else { return }
      row.pressed()
    }

    private static func isPanning(_ view: UIView?) -> Bool {
      var ancestor = view?.superview
      while let current = ancestor {
        let panning = current.gestureRecognizers?.contains { recognizer in
          recognizer is UIPanGestureRecognizer && (recognizer.state == .began || recognizer.state == .changed)
        } ?? false
        if panning { return true }
        ancestor = current.superview
      }
      return false
    }

    private static func isMoving(_ list: UIScrollView?) -> Bool {
      guard let list else { return false }
      return list.isDragging || list.isDecelerating
        || list.panGestureRecognizer.state == .began || list.panGestureRecognizer.state == .changed
    }

    private static func scrollView(containing view: UIView?) -> UIScrollView? {
      var ancestor = view?.superview
      while let current = ancestor {
        if let list = current as? UIScrollView { return list }
        ancestor = current.superview
      }
      return nil
    }

    private var diagnostics: DrawerDragDiagnostics? { row.pinDrag?.diagnostics }

    /// Delegate methods only the diagnostics use: App Store builds don't
    /// implement them, so UIKit's drag behaves as it always has there.
    private nonisolated static let diagnosticSelectors: Set<String> = [
      "dragInteraction:itemsForAddingToSession:withTouchAtPoint:",
      "dragInteraction:sessionForAddingItems:withTouchAtPoint:",
      "dragInteraction:willAnimateLiftWithAnimator:session:",
    ]

    nonisolated override func responds(to selector: Selector!) -> Bool {
      if !InternalBuild.isEnabled, let selector, Self.diagnosticSelectors.contains(NSStringFromSelector(selector)) { return false }
      return super.responds(to: selector)
    }

    /// A new hold: the row's bitmap, its lift exactly over it and the
    /// invisible stand-in UIKit lifts. The row hides on the same frame its
    /// copy appears, and the copy's surface comes up on `Motion.press`.
    @discardableResult
    private func hold(_ view: UIView?) -> Bool {
      guard let view, let window = view.window else { return false }
      // A new hold never reuses an earlier one's bitmap or frame, and an
      // earlier hold's pending release never reaches it.
      releaseHeld()
      // The row's own frame (the lift covers exactly the row's highlight),
      // cut out of its list cell's drawing: the lift is that one rounded
      // rect, never the full-width cell around it.
      let source: UIView = Self.cell(containing: view)?.contentView ?? view
      let frame = view.convert(view.bounds, to: window)
      let origin = view.convert(view.bounds.origin, to: source)
      // A bitmap, not `snapshotView`: that captures at the next commit, by
      // which point the row has already been hidden. After screen updates,
      // or SwiftUI's text is missing from it. A selected row's highlight
      // lands on it in the same shape.
      let shape = UIBezierPath(roundedRect: view.bounds, cornerRadius: DrawerMetrics.rowCornerRadius)
      let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
        shape.addClip()
        source.drawHierarchy(
          in: CGRect(origin: CGPoint(x: -origin.x, y: -origin.y), size: source.bounds.size),
          afterScreenUpdates: true
        )
      }
      // Flat leaves the row as it is: no raised surface.
      let raised = DrawerTunables.holdStyle.value != .flat
      held = (image, frame, raised)
      lastHeld = (image, raised)
      let proxy = UIView(frame: frame)
      proxy.isUserInteractionEnabled = false
      window.addSubview(proxy)
      let lift = DrawerLiftView(image: image, raised: false, shadowed: true)
      lift.frame = frame
      lift.isUserInteractionEnabled = false
      if Self.isTraced {
        lift.isAccessibilityElement = true
        lift.accessibilityIdentifier = "drawer-lift-view"
      }
      window.addSubview(lift)
      for added in [proxy, lift] { Self.liftViews.add(added) }
      self.proxy = proxy
      liftView = lift
      coverRow(view)
      if raised {
        Motion.press.animate(reduceMotion: row.reducedMotion) { lift.isRaised = true }
      }
      return true
    }

    /// Whether the menu fits above or below the held row, so UIKit opens it
    /// beside the row's place and the row can sit above the menu's dim. At
    /// the largest text sizes it may not: UIKit then moves the menu across
    /// the row's place, and the row stays under the dim, behind the menu.
    private func menuFits(beside frame: CGRect, in window: UIWindow) -> Bool {
      let safe = window.bounds.inset(by: window.safeAreaInsets)
      let room = max(frame.minY - safe.minY, safe.maxY - frame.maxY)
      let item = UIFontMetrics(forTextStyle: .body).scaledValue(for: 44, compatibleWith: window.traitCollection)
      return room >= CGFloat(max(menuItems, 1)) * item + 40
    }

    private static func itemCount(_ menu: UIMenu) -> Int {
      menu.children.reduce(0) { count, child in count + ((child as? UIMenu).map(itemCount) ?? 1) }
    }

    /// Hides the row's own drawing while its copy stands in for it, or it
    /// would show behind the copy as a second rounded shape. In UIKit, so
    /// the list never redraws under the hold (that can cancel a lift that
    /// becomes a reorder).
    private func coverRow(_ view: UIView) {
      removeCover()
      let rowView = view as? DrawerRowView
      let cover = UIView(frame: view.bounds)
      cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      // A list cell hides the row itself, so a row that moves while the menu
      // closes (Pin, Unpin) never sweeps an opaque block over its neighbours.
      cover.backgroundColor = rowView?.onHeld == nil ? .systemBackground : .clear
      cover.isUserInteractionEnabled = false
      if Self.isTraced {
        cover.isAccessibilityElement = true
        cover.accessibilityIdentifier = "drawer-lift-cover"
      }
      view.addSubview(cover)
      self.cover = cover
      rowView?.onHeld?(true)
    }

    /// What UIKit lifts for the menu: the empty stand-in, with no
    /// background or shadow, so the system's grow and shift never show.
    private func menuPreview() -> UITargetedPreview? {
      guard let proxy, proxy.window != nil else { return nil }
      let parameters = UIPreviewParameters()
      parameters.backgroundColor = .clear
      parameters.visiblePath = UIBezierPath(roundedRect: proxy.bounds, cornerRadius: DrawerMetrics.rowCornerRadius)
      parameters.shadowPath = UIBezierPath()
      return UITargetedPreview(view: proxy, parameters: parameters)
    }

    /// The held row as a drag's lift preview (an iPad drag out of the
    /// list): the frozen row, not the live cell, which can be reused for
    /// another row during the drop.
    private func dragPreview(_ view: UIView?) -> UITargetedPreview? {
      guard (held != nil && liftView?.window != nil) || hold(view), let held, let liftView else { return nil }
      let parameters = UIPreviewParameters()
      parameters.backgroundColor = .clear
      parameters.visiblePath = UIBezierPath(roundedRect: liftView.bounds, cornerRadius: DrawerMetrics.rowCornerRadius)
      if !held.raised { parameters.shadowPath = UIBezierPath() }
      return UITargetedPreview(view: liftView, parameters: parameters)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
      // A plain menu beside the held row, in both sections. The identifier
      // makes UIKit ask for the row's preview below; without one it lifts
      // this transparent overlay, an empty card.
      let menu = row.menu()
      menuItems = Self.itemCount(menu)
      return UIContextMenuConfiguration(identifier: row.sessionID as NSString, previewProvider: nil) { _ in menu }
    }
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration, animator: any UIContextMenuInteractionCommitAnimating) {
      animator.preferredCommitStyle = .dismiss
      let select = row.select
      animator.addCompletion(select)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
      guard hold(interaction.view), let held, let window = interaction.view?.window else { return menuPreview() }
      liftsAboveMenu = menuFits(beside: held.frame, in: window)
      return menuPreview()
    }

    /// The menu folds back into the row's place, where its copy still is.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
      menuPreview()
    }

    /// A menu Pin or Unpin: the held row rides the list's own move
    /// (`Motion.layout`, the spring `DrawerListController.apply` moves the
    /// rows on) to its new place, surface up and above the rows it passes,
    /// so no two rows' text ever draws through each other; it puts its
    /// surface down once there and gives the row back.
    private func travel(_ lift: DrawerLiftView, to center: CGPoint) {
      isTravelling = true
      let arrived: (Bool) -> Void = { [weak self, weak lift] _ in
        guard let self, let lift, self.liftView === lift else { return }
        self.isTravelling = false
        Motion.press.animate(.exit, reduceMotion: false, animations: { lift.isRaised = false }) { [weak self, weak lift] _ in
          guard let self, let lift, self.liftView === lift else { return }
          self.releaseIfIdle()
        }
      }
      Motion.layout.animate(reduceMotion: false, animations: { lift.center = center }, completion: arrived)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
      isMenuVisible = true
      diagnostics?.menuShown(row.sessionID)
      pendingRelease?.cancel()
      pendingRelease = nil
      guard let held, let lift = liftView, !isDragActive else { return }
      if let pinDrag = row.pinDrag, let list = Self.cell(containing: interaction.view)?.superview as? UICollectionView {
        pinDrag.holdsList = true
        isHoldingList = true
        heldList = list
      }
      // Above the menu's dim, which UIKit adds as the menu appears: the held
      // row stays bright and still.
      if liftsAboveMenu {
        let front = { [weak lift] in
          guard let lift else { return }
          lift.superview?.bringSubviewToFront(lift)
        }
        front()
        animator?.addAnimations(front)
      }
      if held.raised, !lift.isRaised {
        Motion.press.animate(reduceMotion: row.reducedMotion) { lift.isRaised = true }
      }
      #if DEBUG
      if Self.isTraced {
        let window = lift.window
        animator?.addCompletion { [weak self] in
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.traceLift(in: window) }
        }
      }
      #endif
    }

    #if DEBUG
    /// `-lab-lift-trace`: how the held row shows against the row at rest,
    /// as `drawer-lift-scale`'s value (`scale=1.000 dx=0.00 dy=0.00`).
    private func traceLift(in window: UIWindow?) {
      guard let window, let held, let lift = liftView else { return }
      let layer = lift.layer.presentation() ?? lift.layer
      let frame = layer.convert(layer.bounds, to: window.layer)
      let value = String(
        format: "scale=%.4f dx=%.2f dy=%.2f",
        frame.width / max(held.frame.width, 1), frame.minX - held.frame.minX, frame.minY - held.frame.minY
      )
      Self.liftTrace(in: window).accessibilityValue = value
    }

    private static func liftTrace(in window: UIWindow) -> UIView {
      if let trace = window.subviews.first(where: { $0.accessibilityIdentifier == "drawer-lift-scale" }) { return trace }
      let trace = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
      trace.isUserInteractionEnabled = false
      trace.isAccessibilityElement = true
      trace.accessibilityIdentifier = "drawer-lift-scale"
      window.addSubview(trace)
      return trace
    }
    #endif

    /// The menu has folded back into the held row. Then the list applies
    /// what the menu changed, and the row goes where that leaves it: it
    /// travels to a new place (Pin, Unpin), puts its surface down where it
    /// is, or fades out if it left the list.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
      // By the menu's own session: the cell can take another row meanwhile.
      // After a drag that tore the menu off has begun, never before it.
      let id = (configuration.identifier as? String) ?? row.sessionID
      let view = interaction.view
      let pinDrag = row.pinDrag
      let dragEnabled = view?.interactions.contains { ($0 as? UIDragInteraction)?.isEnabled == true } ?? false
      let report = {
        if let pinDrag { pinDrag.diagnostics.menuEnded(id, dragEnabled: dragEnabled, listState: pinDrag.diagnosticState) }
      }
      pendingFold?.cancel()
      let fold = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.pendingFold = nil
        self.isMenuVisible = false
        self.menuClosed(id: id, near: view)
      }
      pendingFold = fold
      if let animator {
        // Once the menu has visibly folded, not when UIKit reports its end.
        let wait = AnimationTimeScale.shared.wallSeconds(forVirtual: DrawerTunables.holdFold.value)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: fold)
        animator.addCompletion { [weak self] in
          if self?.pendingFold === fold { fold.perform() }
          report()
        }
      } else {
        fold.perform()
        DispatchQueue.main.async(execute: report)
      }
    }

    private func menuClosed(id: String, near view: UIView?) {
      let list = heldList
      let reduced = row.reducedMotion
      // Under Reduce Motion the list cross-fades the row into its new place.
      if reduced { removeCover() }
      resumeList()
      guard !isDragActive, !isTravelling, let held, let lift = liftView else { return releaseIfIdle() }
      let settled: (Bool) -> Void = { [weak self, weak lift] _ in
        guard let self, let lift, self.liftView === lift else { return }
        self.releaseIfIdle()
      }
      guard let target = Self.target(for: id, near: list ?? view), !reduced else {
        return Motion.swap.animate(.exit, reduceMotion: reduced, animations: { lift.alpha = 0 }, completion: settled)
      }
      if abs(target.center.y - held.frame.midY) > 0.5 || abs(target.center.x - held.frame.midX) > 0.5 {
        travel(lift, to: target.center)
      } else {
        Motion.press.animate(.exit, reduceMotion: false, animations: { lift.isRaised = false }, completion: settled)
      }
    }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
      diagnostics?.itemsAsked(row.sessionID)
      guard row.reorderable else { return [] }
      let provider: NSItemProvider
      if let target = row.windowTarget {
        provider = NSItemProvider()
        provider.registerObject(target.userActivity, visibility: .all)
      } else {
        provider = NSItemProvider(object: row.sessionID as NSString)
      }
      let item = UIDragItem(itemProvider: provider)
      item.localObject = DraggedPin(id: row.sessionID)
      // The finger is still where it touched the row: the lifted row rides
      // it at this offset (`DrawerLiftedRow`).
      row.pinDrag?.liftTouch = interaction.view.map { session.location(in: $0) }
      return [item]
    }
    // A row never joins a drag already under way, as when these aren't
    // implemented; they only tell the diagnostics UIKit thought one was.
    func dragInteraction(_ interaction: UIDragInteraction, itemsForAddingTo session: any UIDragSession, withTouchAt point: CGPoint) -> [UIDragItem] {
      diagnostics?.addAsked(row.sessionID, sessions: 1)
      return []
    }
    func dragInteraction(_ interaction: UIDragInteraction, sessionForAddingItems sessions: [any UIDragSession], withTouchAt point: CGPoint) -> (any UIDragSession)? {
      diagnostics?.addAsked(row.sessionID, sessions: sessions.count)
      return nil
    }
    func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating, session: any UIDragSession) {
      let diagnostics = diagnostics
      let id = row.sessionID
      animator.addCompletion { diagnostics?.liftEnded(id, position: $0) }
    }
    func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession) -> UITargetedDragPreview? {
      guard let preview = dragPreview(interaction.view) else {
        diagnostics?.liftPreviewFailed(row.sessionID)
        return nil
      }
      // The drawer draws the lifted row (`DrawerLiftedRow`), so the system's
      // platter lifts as nothing: swapping it out later shows it shrinking.
      if row.pinDrag != nil, let window = interaction.view?.window {
        return DrawerPinDrag.invisibleLiftPreview(at: session.location(in: window), in: window)
      }
      return UITargetedDragPreview(view: preview.view, parameters: preview.parameters, target: preview.target)
    }
    // A reorder keeps the row its real size, like a native list; a generic
    // drag would shrink it to a thumbnail under the finger.
    func dragInteraction(_ interaction: UIDragInteraction, prefersFullSizePreviewsFor session: any UIDragSession) -> Bool { true }
    // A window activity has to leave the app: the system makes the window.
    func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool {
      row.windowTarget == nil
    }
    func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: any UIDragSession) -> Bool { true }
    // A hold that only opens the menu never begins a session, so the row is
    // hidden only once the drag really starts.
    func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
      diagnostics?.began(row.sessionID)
      isDragActive = true
      resumeList()
      liftView?.isRaised = held?.raised ?? false
      if let view = interaction.view {
        for case let menu as UIContextMenuInteraction in view.interactions {
          menu.dismissMenu()
        }
      }
      // A reorder opens a gap instead, and rows move through this place.
      removeCover()
      let bitmap = held.map { ($0.image, $0.raised) } ?? lastHeld
      row.pinDrag?.liftImage = bitmap?.0
      row.pinDrag?.liftRaised = bitmap?.1 ?? true
      row.pinDrag?.allowsDragOut = row.windowTarget != nil
      row.lifted(row.sessionID)
      row.beginDrag?(session, interaction.view)
      if let pinDrag = row.pinDrag, pinDrag.activeSessionID != row.sessionID || !pinDrag.drawsLiftedRow {
        pinDrag.diagnostics.beganUnmounted(row.sessionID, listState: pinDrag.diagnosticState)
      }
      // The drawer draws the lifted row from here (`DrawerLiftedRow`); the
      // system's platter, lifted from this bitmap, goes out of sight.
      if row.pinDrag?.drawsLiftedRow == true { liftView?.alpha = 0 }
    }
    func dragInteraction(_ interaction: UIDragInteraction, sessionDidMove session: any UIDragSession) {
      row.pinDrag?.updateDrag(session: session, near: interaction.view)
    }
    func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation) {
      diagnostics?.ended(operation)
      isDragActive = false
      lastHeld = nil
      releaseHeld()
      let pin = session.items.first?.localObject as? DraggedPin
      guard pin?.landing != true else { return }
      Self.releaseAllHeld()
      if operation == .move {
        row.pinDrag?.completeDrop(near: interaction.view)
      } else {
        row.pinDrag?.cancelDrag(near: interaction.view)
      }
      row.lifted(nil)
    }
    // Cancelled drag: the platter returns to the row's original resting slot.
    func dragInteraction(_ interaction: UIDragInteraction, previewForCancelling item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
      if let pinDrag = row.pinDrag,
         let target = pinDrag.cancelTarget(near: interaction.view) {
        return defaultPreview.retargetedPreview(with: target)
      }
      guard let target = Self.target(for: row.sessionID, near: interaction.view) else { return defaultPreview }
      return defaultPreview.retargetedPreview(with: target)
    }
    func dragInteraction(_ interaction: UIDragInteraction, item: UIDragItem, willAnimateCancelWith animator: any UIDragAnimating) {
      (item.localObject as? DraggedPin)?.landing = true
      diagnostics?.record("cancel animation")
      let pinDrag = row.pinDrag
      let clearLifted = row.lifted
      let view = interaction.view
      if pinDrag?.dropsOnCancel(near: view) == true {
        pinDrag?.beginLanding(near: view)
        animator.addAnimations(Self.settleAllHeld)
        animator.addCompletion { _ in Self.releaseAllHeld() }
        return
      }
      pinDrag?.cancelDrag(near: view, deferLiftedClear: true)
      let landsItself = pinDrag?.drawsLiftedRow == true
      animator.addAnimations(Self.settleAllHeld)
      animator.addCompletion { _ in
        Self.releaseAllHeld()
        guard !landsItself else { return }
        pinDrag?.finishLanding()
        clearLifted(nil)
      }
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
      row.reorderable && session.localDragSession?.items.first?.localObject is DraggedPin
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: any UIDropSession) {
      row.pinDrag?.updateDrag(dropSession: session, near: interaction.view)
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
      if let list = Self.cell(containing: interaction.view)?.superview as? UICollectionView {
        let loc = session.location(in: list)
        if loc.x < -24 || loc.x > list.bounds.width + 24 {
          return UIDropProposal(operation: .cancel)
        }
      }
      row.pinDrag?.updateDrag(dropSession: session, near: interaction.view)
      return UIDropProposal(operation: .move)
    }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
      row.pinDrag?.updateDrag(dropSession: session, near: interaction.view)
    }
    func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
      if let pinDrag = row.pinDrag,
         let target = pinDrag.landingTarget(near: interaction.view) {
        return defaultPreview.retargetedPreview(with: target)
      }
      guard let pin = item.localObject as? DraggedPin,
            let target = Self.target(for: pin.id, near: interaction.view) else { return defaultPreview }
      return defaultPreview.retargetedPreview(with: target)
    }
    func dropInteraction(_ interaction: UIDropInteraction, item: UIDragItem, willAnimateDropWith animator: any UIDragAnimating) {
      let pin = item.localObject as? DraggedPin
      pin?.landing = true
      diagnostics?.record("drop row")
      let pinDrag = row.pinDrag
      let clearLifted = row.lifted
      let view = interaction.view
      pinDrag?.beginLanding(near: view)
      let landsItself = pinDrag?.drawsLiftedRow == true
      animator.addAnimations(Self.settleAllHeld)
      animator.addCompletion { _ in
        Self.releaseAllHeld()
        guard !landsItself else { return }
        pinDrag?.completeDrop(near: view)
        clearLifted(nil)
        if let pin { Self.land(pin.id, near: view) }
      }
    }
  }
}

/// The iPad layout: a sidebar beside the session instead of a drawer over it.
enum SidebarMetrics {
  /// Narrower windows (Split View, Slide Over, a small Stage Manager
  /// window, every phone) keep the drawer. An iPad mini in portrait is 744.
  static let minimumWindowWidth: CGFloat = 700
  static let width: CGFloat = 320
}

/// One screen of the session's stack and what going back from it does.
struct StackEntry {
  enum Kind {
    /// A pushed subagent, at this depth of `HomeFeature.State.subagentStack`.
    case subagent(Int)
    /// A web page over the screen of this store.
    case web(StoreOf<SessionFeature>)
  }

  let kind: Kind
  let page: SessionStackPage
}

/// A held row's frozen bitmap over its raised surface. A held row's
/// surface casts the dragged row's shadow (`drawer.pin.liftShadow`), so it
/// reads as lifted on a white drawer too; the dragged row casts its own.
final class DrawerLiftView: UIView {
  private let surface = UIView()
  private let content: UIImageView

  /// The surface (and its shadow) is up. Set inside an animation to fade.
  var isRaised: Bool {
    didSet {
      if UIView.inheritedAnimationDuration == 0 { surface.layer.removeAllAnimations() }
      surface.alpha = isRaised ? 1 : 0
    }
  }

  init(image: UIImage, raised: Bool, shadowed: Bool = false) {
    content = UIImageView(image: image)
    isRaised = raised
    super.init(frame: .zero)
    surface.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground }
    surface.layer.cornerRadius = DrawerMetrics.rowCornerRadius
    surface.layer.cornerCurve = .continuous
    surface.alpha = raised ? 1 : 0
    if shadowed {
      surface.layer.shadowColor = UIColor.black.cgColor
      surface.layer.shadowOpacity = Float(DrawerTunables.pinLiftShadow.value)
      surface.layer.shadowOffset = CGSize(width: 0, height: DrawerTunables.pinLiftShadowY.value)
      surface.layer.shadowRadius = DrawerTunables.pinLiftShadowRadius.value
    }
    for view in [surface, content] {
      view.frame = bounds
      view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      addSubview(view)
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if surface.layer.shadowOpacity > 0 {
      surface.layer.shadowPath = UIBezierPath(roundedRect: surface.bounds, cornerRadius: DrawerMetrics.rowCornerRadius).cgPath
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
