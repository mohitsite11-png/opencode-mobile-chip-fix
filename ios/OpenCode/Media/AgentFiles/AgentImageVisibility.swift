import SwiftUI
import UIKit

/// A scrolling view image previews live in (the transcript list): what part
/// of it the reader sees, and the rows to ease when an image's shape changes.
@MainActor
protocol AgentImageViewport: AnyObject {
  var imageViewportView: UIView { get }
  /// The part of `imageViewportView` the reader sees, in its coordinates.
  var imageViewportVisibleRect: CGRect { get }
  /// Still opening: nothing counts as on screen yet; ask again shortly.
  var imageViewportIsSettling: Bool { get }
  /// An image inside `view`'s row is about to change the row's height.
  func imageContentRevised(in view: UIView)
}

extension AgentImageViewport {
  /// Covered session roots stay mounted: hidden ancestors don't hold previews.
  var imageViewportIsVisible: Bool {
    let view = imageViewportView
    return view.window != nil && !sequence(first: view, next: \.superview).contains {
      $0.isHidden || $0.alpha <= 0.01
    }
  }
}

/// Which image previews are on screen. Reply blocks are laid out eagerly in
/// one cell, so a view being mounted says nothing: each preview carries a
/// marker (`AgentImageMarkerView`), and after every scroll and layout (on
/// the next turn of the run loop, never inside one: previews change state the
/// list's cells observe) its viewport says which markers lie inside the part
/// the reader sees (with some
/// margin, so a read starts just before it scrolls in). Only those hold a
/// read and show pixels.
@MainActor
final class AgentImageVisibility {
  static let shared = AgentImageVisibility()
  /// Screens beyond the visible part that still count as on screen.
  nonisolated static let margin: CGFloat = 0.5

  private let viewports = NSHashTable<AnyObject>.weakObjects()
  private let markers = NSHashTable<AgentImageMarkerView>.weakObjects()
  private var scheduled = false
  private var settleScheduled = false
  private let previews: AgentImagePreviews

  init(previews: AgentImagePreviews = .shared) {
    self.previews = previews
    previews.onLayoutChange = { [weak self] key in self?.revised(key) }
  }

  func register(_ viewport: AgentImageViewport) {
    viewports.add(viewport)
    setNeedsUpdate()
  }

  /// The viewport left: its markers go off screen and its opening hold ends.
  func unregister(_ viewport: AgentImageViewport) {
    viewports.remove(viewport)
    previews.holdEntrances(viewport, false)
    update()
  }

#if DEBUG
  var viewportCount: Int { viewports.allObjects.count }
#endif
  /// Every preview's marker (the motion trace draws their frames).
  var markerViews: [AgentImageMarkerView] { markers.allObjects }
  /// Settle rechecks scheduled, for tests.
  private(set) var settleChecks = 0

  func add(_ marker: AgentImageMarkerView) {
    markers.add(marker)
    setNeedsUpdate()
  }

  /// Updates on the next turn of the run loop, once for many requests.
  func setNeedsUpdate() {
    guard !scheduled else { return }
    scheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.update()
    }
  }

  /// Marks every marker on or off screen now.
  func update() {
    // Only an opening viewport with mounted images can hold an entrance.
    // Text-only, covered, and settled viewports release even without a marker
    // calling imageViewportVisibleRect; weak holders disappear on deallocation.
    let currentMarkers = markers.allObjects
    var waiting = false
    for viewport in viewports.allObjects.compactMap({ $0 as? AgentImageViewport }) {
      let hold = viewport.imageViewportIsVisible && viewport.imageViewportIsSettling
        && currentMarkers.contains { $0.window != nil && $0.isDescendant(of: viewport.imageViewportView) }
      previews.holdEntrances(viewport, hold)
      waiting = waiting || hold
    }
    previews.refreshEntranceHolds()
    // Every placement first; then what's in view comes on screen before the
    // margin, so its reads take the free slots first.
    let placed = markers.allObjects.map { ($0, placement($0)) }
    for (marker, place) in placed { marker.isInView = place.inView }
    for (marker, place) in placed where !place.onScreen { marker.isOnScreen = false }
    for (marker, place) in placed where place.inView { marker.isOnScreen = true }
    for (marker, place) in placed where place.onScreen && !place.inView { marker.isOnScreen = true }
    // A viewport still opening, with previews in it, is asked again once it
    // may have settled; one without any (an empty draft) is left alone.
    if waiting, !settleScheduled {
      settleScheduled = true
      settleChecks += 1
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        self?.settleScheduled = false
        self?.setNeedsUpdate()
      }
    }
  }

  private func viewport(of marker: UIView) -> AgentImageViewport? {
    viewports.allObjects.lazy.compactMap { $0 as? AgentImageViewport }.first { marker.isDescendant(of: $0.imageViewportView) }
  }

  /// On screen (within the margin), and in view (inside what's visible).
  private func placement(_ marker: AgentImageMarkerView) -> (onScreen: Bool, inView: Bool) {
    guard marker.window != nil, let viewport = viewport(of: marker), viewport.imageViewportIsVisible else { return (false, false) }
    // A held image's marker has no height: it's where its image will be.
    let frame = marker.convert(marker.bounds, to: viewport.imageViewportView).insetBy(dx: 0, dy: -0.5)
    let visible = viewport.imageViewportVisibleRect
    return (Self.isOnScreen(frame, visible: visible), !visible.isEmpty && frame.intersects(visible))
  }

  /// Whether a marker at `frame` counts as on screen for `visible`.
  nonisolated static func isOnScreen(_ frame: CGRect, visible: CGRect) -> Bool {
    guard !visible.isEmpty else { return false }
    return frame.intersects(visible.insetBy(dx: 0, dy: -visible.height * margin))
  }

  /// An entry is about to change its layout: the rows showing it ease.
  private func revised(_ key: AgentImagePreviews.Key) {
    for marker in markers.allObjects where marker.sighting?.key == key {
      viewport(of: marker)?.imageContentRevised(in: marker)
    }
  }

  /// The row holding `view` is about to change height for an image.
  func revised(_ view: UIView) {
    viewport(of: view)?.imageContentRevised(in: view)
  }
}

/// An invisible view in an image row, for a SwiftUI layout that changes the
/// row's height itself (`ToolImageMosaic`): `revised()` marks the row before
/// it does. Held in `@State`, never observed.
@MainActor
final class AgentImageRowAnchor {
  fileprivate weak var view: UIView?

  func revised() {
    if let view { AgentImageVisibility.shared.revised(view) }
  }

  struct Placement: UIViewRepresentable {
    let anchor: AgentImageRowAnchor

    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      anchor.view = view
      return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
  }
}

/// What a row's images still have to grow, block by block, while the list
/// eases the row (`RowGrowth`). Each gallery reports its own height change
/// (`add`); the list scales them all to the growth still to come each frame
/// (`update`). A block below an image is drawn up by what the images above
/// it still have to grow, and an image's block is clipped by its own, so
/// everything below an image holds still on screen while the row's edge
/// eases, as the rows below do. Block IDs run in reading order within a row.
@MainActor
@Observable
final class AgentImageRowGrowth {
  /// Growth still to come per image block, as drawn: the shares following
  /// the row's growth, plus changes it hasn't measured yet.
  private(set) var pending: [Int: CGFloat] = [:]
  /// Shares following the row's current growth, as they were when it was
  /// last rebased, and how much it had still to grow then: each eases by the
  /// row's own progress, whatever its sign.
  @ObservationIgnored private var following: [Int: CGFloat] = [:]
  @ObservationIgnored private var followingNow: [Int: CGFloat] = [:]
  @ObservationIgnored private var baseRemaining: CGFloat?
  /// Changes reported that no growth of the row has taken up yet: held whole.
  @ObservationIgnored private var unmeasured: [Int: CGFloat] = [:]
  @ObservationIgnored private var unmeasuredSince: TimeInterval?
  @ObservationIgnored private var growthBegan: TimeInterval = -.infinity

  /// A report this soon after a growth began belongs to it.
  static let joinWindow: TimeInterval = 0.1
  /// A change no growth takes up in this long lets go.
  static let unmeasuredLifetime: TimeInterval = 1

#if DEBUG
  var isAwaitingGrowth: Bool { !unmeasured.isEmpty }
#endif

  /// A block's layout grew (or shrank) by `delta` just now.
  func add(block: Int, delta: CGFloat) {
    let now = Date.timeIntervalSinceReferenceDate
    if now - growthBegan <= Self.joinWindow {
      // The list measured first: it's part of the growth already under way.
      following = followingNow
      following[block, default: 0] += delta
      if abs(following[block] ?? 0) < 0.5 { following[block] = nil }
      followingNow = following
      baseRemaining = nil
    } else {
      unmeasured[block, default: 0] += delta
      if abs(unmeasured[block] ?? 0) < 0.5 { unmeasured[block] = nil }
      if unmeasuredSince == nil { unmeasuredSince = now }
      let since = unmeasuredSince
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.unmeasuredLifetime) { [weak self] in
        guard let self, self.unmeasuredSince == since, since != nil else { return }
        self.clearUnmeasured()
      }
    }
    publish()
  }

  /// The list started (or retargeted) the row's growth to its new height:
  /// everything held now follows it.
  func beginGrowth() {
    growthBegan = Date.timeIntervalSinceReferenceDate
    following = pending
    followingNow = following
    unmeasured = [:]
    unmeasuredSince = nil
    baseRemaining = nil
  }

  /// The row has `remaining` still to grow: every following share eases by
  /// the same fraction of the way. Changes it hasn't measured stay whole.
  func update(remaining: CGFloat) {
    guard !following.isEmpty else { return }
    let start = baseRemaining ?? remaining
    baseRemaining = start
    guard abs(start) >= 0.5, abs(remaining) >= 0.5, remaining.sign == start.sign else { return endFollowing() }
    let fraction = min(1, remaining / start)
    followingNow = following.mapValues { ($0 * fraction * 2).rounded() / 2 }
    publish()
  }

  /// The row's growth ended: its shares are done; changes it never measured
  /// still wait for their own.
  func growthFinished() {
    endFollowing()
  }

  /// The row was measured without a new height (at rest, or confirming the
  /// target of the growth under way). Changes that add up to nothing (one
  /// image growing as another shrinks) never get a growth: they let go.
  func measuredUnchanged() {
    if abs(unmeasured.values.reduce(0, +)) < 0.5 { clearUnmeasured() }
  }

  /// The row landed at its new height: nothing is held.
  func settle() {
    growthBegan = -.infinity
    following = [:]
    followingNow = [:]
    baseRemaining = nil
    unmeasured = [:]
    unmeasuredSince = nil
    publish()
  }

  private func endFollowing() {
    // A report after this belongs to no growth: it waits for its own.
    growthBegan = -.infinity
    following = [:]
    followingNow = [:]
    baseRemaining = nil
    publish()
  }

  private func clearUnmeasured() {
    unmeasured = [:]
    unmeasuredSince = nil
    publish()
  }

  private func publish() {
    let drawn = followingNow.merging(unmeasured, uniquingKeysWith: +).filter { abs($0.value) >= 0.5 }
    if drawn != pending { pending = drawn }
  }

  /// How far a block (or bubble) starting at `block` is drawn up.
  func lift(before block: Int) -> CGFloat {
    pending.reduce(0) { $1.key < block ? $0 + $1.value : $0 }
  }

  /// How much of the bottom of the blocks `blocks` is cut off.
  func cut(in blocks: some Sequence<Int>) -> CGFloat {
    max(0, blocks.reduce(0) { $0 + (pending[$1] ?? 0) })
  }
}

extension EnvironmentValues {
  /// The row's `AgentImageRowGrowth`, from the list (Image Previews only).
  @Entry var agentImageRowGrowth: AgentImageRowGrowth?
  /// The block a gallery is in, so it can report its growth.
  @Entry var agentImageBlock: Int?
}

/// Holds a preview's read while it's on screen. Lives behind the preview,
/// invisible to touches and accessibility.
final class AgentImageMarkerView: UIView {
  /// Other inline media reuse the transcript's actual viewport test.
  var onVisibilityChange: ((Bool) -> Void)?
  private(set) var sighting: AgentImageSighting?
  private var request: URLRequest?
  private var shown: AgentImageSighting?
  /// Dismantled by SwiftUI: its hide is already queued (`dismantle`).
  private var isDismantled = false
  private let previews: AgentImagePreviews
  private let visibility: AgentImageVisibility

  init(previews: AgentImagePreviews = .shared, visibility: AgentImageVisibility = .shared) {
    self.previews = previews
    self.visibility = visibility
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    visibility.add(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var isOnScreen = false {
    didSet {
      if isOnScreen != oldValue {
        sync()
        onVisibilityChange?(isOnScreen)
      }
    }
  }

  func contentRevised() { visibility.revised(self) }

  /// Inside what the reader sees, not just the margin: its read goes first.
  var isInView = false {
    didSet { if isInView != oldValue { syncPriority() } }
  }
  /// The key this marker counts as in view for.
  private var countedInView: AgentImagePreviews.Key?

  func configure(_ sighting: AgentImageSighting, request: URLRequest) {
    self.request = request
    guard sighting != self.sighting else { return }
    self.sighting = sighting
    sync()
    visibility.setNeedsUpdate()
  }

  /// Shows the current sighting while on screen, and nothing otherwise.
  private func sync() {
    let wanted = isOnScreen && window != nil ? sighting : nil
    guard wanted != shown else { return }
    if let shown { previews.hide(shown) }
    shown = wanted
    // Its priority before its read is asked for, so the queue sees it.
    syncPriority()
    if let wanted, let request { previews.show(wanted, request: request) }
  }

  /// Counts this marker in view for its shown key, both ways.
  private func syncPriority() {
    let wanted = isInView ? shown?.key : nil
    guard wanted != countedInView else { return }
    if let countedInView { previews.leaveView(countedInView) }
    countedInView = wanted
    if let wanted { previews.enterView(wanted) }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard !isDismantled else { return }
    if window == nil { isOnScreen = false } else { visibility.setNeedsUpdate() }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    visibility.setNeedsUpdate()
  }

  /// Leaves the screen for good (SwiftUI dismantled it). SwiftUI dismantles
  /// in the middle of a view-graph update, and hiding writes the observed
  /// `AgentImagePreviews.visible`, which AttributeGraph rejects mid-update
  /// (it aborted removing a row with an image link). So it leaves on the
  /// next turn of the main queue.
  func dismantle() {
    // Leaving the window during the same update must not hide it early either.
    isDismantled = true
    DispatchQueue.main.async { [self] in
      isOnScreen = false
      sighting = nil
      sync()
    }
  }
}

/// `AgentImageMarkerView` in SwiftUI.
struct AgentImageMarker: UIViewRepresentable {
  let sighting: AgentImageSighting
  let request: URLRequest

  func makeUIView(context: Context) -> AgentImageMarkerView { AgentImageMarkerView() }

  func updateUIView(_ view: AgentImageMarkerView, context: Context) {
    view.configure(sighting, request: request)
  }

  static func dismantleUIView(_ view: AgentImageMarkerView, coordinator: ()) {
    view.dismantle()
  }
}
