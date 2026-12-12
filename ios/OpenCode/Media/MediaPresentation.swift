import AVFoundation
import SwiftUI
import UIKit

// MARK: - Sources

/// A view full-screen media zooms out of and back into. Cells are reused,
/// so each view carries the media it shows now and lookups check it.
@MainActor
protocol MediaZoomSourceView: UIView {
  /// The first is the media this view shows; the rest are pages it stands
  /// in for, like the collage's “+2” tile.
  var mediaIDs: [String] { get set }
}

extension MediaZoomSourceView {
  /// Out of the transcript while its media is up full screen, so a drag
  /// never shows it twice; a cell reloaded meanwhile comes up hidden too.
  func applyVisibility() {
    alpha = MediaZoomSources.shared.isHidden(mediaIDs) ? 0 : 1
  }
}

@MainActor @Observable
final class MediaZoomSources {
  static let shared = MediaZoomSources()
  @ObservationIgnored private let views = NSHashTable<UIView>.weakObjects()
  /// The media up full screen.
  private(set) var hiddenID: String?

  func add(_ view: some MediaZoomSourceView) {
    views.add(view)
    view.applyVisibility()
  }

  func isHidden(_ ids: [String]) -> Bool {
    hiddenID.map(ids.contains) ?? false
  }

  func hide(_ id: String?) {
    guard id != hiddenID else { return }
    hiddenID = id
    for case let view as any MediaZoomSourceView in views.allObjects { view.applyVisibility() }
  }

  /// The on-screen view showing `id`, preferring one that shows it over one
  /// standing in for it. A view scrolled out of sight is no place to land.
  func view(for id: String?) -> UIView? {
    guard let id else { return nil }
    let candidates = views.allObjects.compactMap { $0 as? any MediaZoomSourceView }.filter { view in
      guard view.mediaIDs.contains(id), let window = view.window, Self.isShown(view) else { return false }
      return view.convert(view.bounds, to: window).intersects(window.bounds)
    }
    // Several windows may show it (Multiple Windows): the one in use first.
    let active = ActiveScene.current
    let inActive = active == nil ? candidates : candidates.filter { $0.window?.windowScene === active }
    let scenePool = inActive.isEmpty ? candidates : inActive
    // A sheet over the session (Session Media) can show what the transcript
    // under it shows: the one on top is where the media flies from and home.
    let onTop = scenePool.filter(Self.isInTopLayer)
    let pool = onTop.isEmpty ? scenePool : onTop
    return pool.first { $0.mediaIDs.first == id } ?? pool.first
  }

  /// Not hidden, itself or by anything it sits in: a layout kept mounted but
  /// shown at no opacity (Session Media's other layout) is no place to fly.
  /// The view's own alpha is the viewer's (`applyVisibility` hides the media
  /// up full screen), so only what it sits in is checked for opacity.
  private static func isShown(_ view: UIView) -> Bool {
    guard !view.isHidden else { return false }
    var current = view.superview
    while let ancestor = current {
      if ancestor.isHidden || ancestor.alpha < 0.01 || ancestor.layer.opacity < 0.01 { return false }
      current = ancestor.superview
    }
    return true
  }

  /// Inside the frontmost presented controller below the viewer, or the
  /// window's root when nothing else is presented.
  private static func isInTopLayer(_ view: UIView) -> Bool {
    guard var top = view.window?.rootViewController else { return true }
    while let presented = top.presentedViewController, !(presented is MediaViewerController) {
      top = presented
    }
    guard let root = top.viewIfLoaded else { return true }
    return view.isDescendant(of: root)
  }

  /// The window to present full-screen media in.
  func window(for id: String?) -> UIWindow? {
    view(for: id)?.window ?? ActiveScene.window(UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
      .flatMap(\.windows)
      .first(where: \.isKeyWindow))
  }
}

private final class MediaZoomImageView: UIImageView, MediaZoomSourceView {
  var mediaIDs: [String] = [] {
    didSet { if mediaIDs != oldValue { applyVisibility() } }
  }
}

private final class MediaZoomAnchorView: UIView, MediaZoomSourceView {
  var mediaIDs: [String] = [] {
    didSet { if mediaIDs != oldValue { applyVisibility() } }
  }
}

nonisolated extension CACornerMask {
  static let all: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}

/// An image the full-screen viewer zooms out of and back into. It's a real
/// view so the flight can start and land on exactly its frame and shape.
struct MediaThumbnail: View {
  let image: UIImage
  /// The media this shows, then any pages it stands in for.
  let ids: [String]
  /// Fill crops to the frame; fit sizes itself to the image, at most
  /// `maxHeight` tall.
  var fits = false
  var maxHeight: CGFloat = .infinity
  var cornerRadius: CGFloat = 0
  /// The rounded corners: a collage tile rounds only the collage's own.
  var corners: CACornerMask = .all

  var body: some View {
    MediaThumbnailImage(image: image, ids: ids, fits: fits, maxHeight: maxHeight, cornerRadius: cornerRadius, corners: corners)
      // Taps land on SwiftUI, so the button around it still gets them.
      .overlay { Color.clear.contentShape(.rect) }
  }
}

private struct MediaThumbnailImage: UIViewRepresentable {
  let image: UIImage
  let ids: [String]
  let fits: Bool
  let maxHeight: CGFloat
  let cornerRadius: CGFloat
  let corners: CACornerMask

  func makeUIView(context: Context) -> UIImageView {
    let view = MediaZoomImageView()
    view.clipsToBounds = true
    view.layer.cornerCurve = .continuous
    view.isUserInteractionEnabled = false
    view.setContentHuggingPriority(.defaultLow, for: .horizontal)
    view.setContentHuggingPriority(.defaultLow, for: .vertical)
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    MediaZoomSources.shared.add(view)
    return view
  }

  func updateUIView(_ view: UIImageView, context: Context) {
    if view.image !== image { view.image = image }
    view.contentMode = fits ? .scaleAspectFit : .scaleAspectFill
    view.layer.cornerRadius = cornerRadius
    view.layer.maskedCorners = corners
    (view as? MediaZoomImageView)?.mediaIDs = ids
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
    guard fits else { return proposal.replacingUnspecifiedDimensions(by: image.size) }
    let bounds = CGSize(width: proposal.width ?? image.size.width, height: min(proposal.height ?? .infinity, maxHeight))
    return MediaZoomGeometry.fittedSize(image.size, in: bounds)
  }
}

/// Marks a card or row that opens full-screen media, so the viewer zooms
/// out of it and back into it.
private struct MediaZoomAnchor: UIViewRepresentable {
  let id: String
  let cornerRadius: CGFloat

  func makeUIView(context: Context) -> UIView {
    let view = MediaZoomAnchorView()
    view.isUserInteractionEnabled = false
    view.layer.cornerCurve = .continuous
    MediaZoomSources.shared.add(view)
    return view
  }

  func updateUIView(_ view: UIView, context: Context) {
    (view as? MediaZoomAnchorView)?.mediaIDs = [id]
    view.layer.cornerRadius = cornerRadius
  }
}

extension View {
  func mediaZoomSource(id: String, cornerRadius: CGFloat = 0) -> some View {
    background(MediaZoomAnchor(id: id, cornerRadius: cornerRadius).accessibilityHidden(true))
  }
}

// MARK: - Viewer

/// What the presentation needs from the full-screen content, and what the
/// content needs from the presentation.
@MainActor @Observable
final class MediaViewerState {
  /// What's on screen, for the flight back into the transcript.
  private(set) var sourceID: String?
  /// The image on screen, flown in and out in place of the content.
  @ObservationIgnored private(set) var image: UIImage?
  /// A zoomed-in image pans instead of dismissing.
  var isZoomed = false
  /// Close and the page position step aside while a drag dismisses.
  var chromeHidden = false
  /// Whether the status bar is hidden while the dark room is up (such as
  /// while photo viewer controls are hidden).
  var statusBarHidden = false
  /// The image on screen is drawn by the flight above the content: while it
  /// flies in, while it's dragged, and while it flies home.
  var mediaHidden = false
  /// Where each page lays its image out, by media ID, so flights land
  /// exactly on it.
  @ObservationIgnored var mediaFrames: [String: CGRect] = [:]
  var mediaFrame: CGRect? { sourceID.flatMap { mediaFrames[$0] } }
  /// The badges drawn on each source's corners, by media ID, carried by
  /// the flight.
  @ObservationIgnored var flightAccessories: @MainActor (String) -> [MediaFlightAccessory] = { _ in [] }
  @ObservationIgnored var dismiss: () -> Void = {}
  /// Puts the media away without flying it home, for media that's gone
  /// (a composer photo removed from the viewer).
  @ObservationIgnored var discard: () -> Void = {}
  @ObservationIgnored fileprivate var onShow: () -> Void = {}
  @ObservationIgnored fileprivate var onStatusBarChange: () -> Void = {}

  init(sourceID: String?) {
    self.sourceID = sourceID
  }

  /// The content moved to another page or finished loading its image.
  func show(sourceID: String?, image: UIImage?) {
    let moved = sourceID != self.sourceID
    self.sourceID = sourceID
    self.image = image
    isZoomed = false
    if moved { onShow() }
  }

  func setStatusBarHidden(_ hidden: Bool) {
    guard statusBarHidden != hidden else { return }
    statusBarHidden = hidden
    onStatusBarChange()
  }
}

extension EnvironmentValues {
  @Entry var mediaViewer: MediaViewerState?
}

/// A badge on a thumbnail's corner (a composer photo's ×, a video's
/// duration). It rides the flight pinned to that corner at its own size,
/// fading out as the image flies in and back in as it flies home.
struct MediaFlightAccessory {
  enum Corner { case topTrailing, bottomLeading }
  let image: UIImage
  let corner: Corner
  /// From the thumbnail's corner to the image's matching corner.
  var offset: CGVector = .zero
}

/// Full-screen media and files. Media opens the Photos way: it flies out of
/// what was tapped, follows a drag down while shrinking, rounding toward the
/// thumbnail's corners, and letting the session show through, and flies back
/// on release (or springs back from a short drag). Documents use the system
/// zoom, whose swipe down dismisses. Under Reduce Motion both cross-fade, and
/// a drag down fades them out.
@MainActor
enum MediaPresenter {
  /// Media plays in a dark room; documents and text viewers follow the
  /// window's appearance (`ThemePalette.applyToWindows` and system traits).
  static func interfaceStyle(isMedia: Bool) -> UIUserInterfaceStyle {
    if isMedia { return .dark }
    #if DEBUG
    if ThemePalette.currentColorScheme == .system,
       ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil {
      switch UserDefaults.standard.string(forKey: "lab-interface-style") {
      case "light": return .light
      case "dark": return .dark
      default: break
      }
    }
    #endif
    return .unspecified
  }

  static func present(
    sourceID: String?,
    isMedia: Bool,
    reducesMotion: Bool,
    screenName: String? = nil,
    flightAccessories: (@MainActor (String) -> [MediaFlightAccessory])? = nil,
    onDismiss: (() -> Void)? = nil,
    @ViewBuilder content: (MediaViewerState) -> some View
  ) {
    guard let window = MediaZoomSources.shared.window(for: sourceID), var presenter = window.rootViewController else { return }
    while let presented = presenter.presentedViewController {
      // One viewer at a time.
      if presented is MediaViewerController { return }
      presenter = presented
    }
    let state = MediaViewerState(sourceID: sourceID)
    if let flightAccessories { state.flightAccessories = flightAccessories }
    let root = content(state)
      .screenName(screenName ?? (isMedia ? "Media Viewer" : "File Viewer"))
      .environment(\.mediaViewer, state)
      .transformEnvironment(\.colorScheme) { if isMedia { $0 = .dark } }
      .transformEnvironment(\._accessibilityReduceMotion) { if reducesMotion { $0 = true } }
    let controller = MediaViewerController(content: AnyView(root), state: state, isMedia: isMedia, reducesMotion: reducesMotion)
    controller.onDismiss = onDismiss
    presenter.present(controller, animated: controller.style != .photos)
  }
}

/// The Photos drag: how media shrinks, rounds, and lets the session show
/// through as it's pulled down, and when letting go puts it away.
nonisolated struct MediaDismissDrag: Equatable, Sendable {
  /// How far down the media is at its smallest and the session fully shows.
  var range: CGFloat

  static let minimumScale: CGFloat = 0.6
  static let dismissDistance: CGFloat = 120
  static let dismissVelocity: CGFloat = 900

  init(screenHeight: CGFloat) {
    range = max(screenHeight * 0.5, 1)
  }

  /// 0 at rest, 1 at the bottom of the range.
  func progress(at distance: CGFloat) -> CGFloat {
    min(max(distance / range, 0), 1)
  }

  func scale(at distance: CGFloat) -> CGFloat {
    1 - (1 - Self.minimumScale) * progress(at: distance)
  }

  /// The drag distance a scale corresponds to, to pick up a spring-back.
  func distance(atScale scale: CGFloat) -> CGFloat {
    min(max((1 - scale) / (1 - Self.minimumScale), 0), 1) * range
  }

  func backdropAlpha(at distance: CGFloat) -> CGFloat {
    1 - progress(at: distance)
  }

  /// Square at full screen, rounding toward the thumbnail's corners with the
  /// scale, so a release flies home already the thumbnail's shape.
  func cornerRadius(at distance: CGFloat, toward radius: CGFloat) -> CGFloat {
    radius * progress(at: distance)
  }

  /// Far enough, or flicked down; a flick back up keeps it.
  static func dismisses(distance: CGFloat, velocity: CGFloat) -> Bool {
    (distance > dismissDistance && velocity > -300) || velocity > dismissVelocity
  }
}

final class MediaViewerController: UIViewController, UIGestureRecognizerDelegate {
  enum Style {
    /// Flies out of its source and is dragged down to dismiss.
    case photos
    /// The system zoom, for documents.
    case zoom
    /// Reduce Motion: cross-fades, and a drag down fades it out.
    case fade
  }

  let style: Style
  let state: MediaViewerState
  /// Only the `.fade` style runs under Reduce Motion, so the Photos flights
  /// see `false`; the roles still take it, as every caller does.
  private let reducesMotion: Bool
  /// Runs once the viewer is gone and its source shows again.
  var onDismiss: (() -> Void)?
  private let isMedia: Bool
  private let host: UIHostingController<AnyView>
  private let backdrop = UIView()
  private lazy var dismissPan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
  private let pagers = NSHashTable<UIScrollView>.weakObjects()
  private var hasOpened = false
  private var isLeaving = false
  lazy var touchRecovery = TouchRecovery(owner: .zoom, inspect: { [weak self] in
    guard let self, isLeaving, presentingViewController != nil, TouchRecovery.active(viewIfLoaded),
          (backdrop.layer.presentation()?.opacity ?? backdrop.layer.opacity) <= 0.01 else { return nil }
    return .init(.closed, self)
  }, release: { [weak self] in
    guard let self else { return }
    flightGeneration += 1
    MediaZoomSources.shared.hide(nil)
    dismiss(animated: false)
  })
  /// The image in flight, under the content's chrome; the content hides its
  /// own copy meanwhile.
  private var flight: UIImageView?
  /// The source's corner badges, riding the flight (`MediaFlightAccessory`).
  private var accessories: UIView?
  /// Bumped by each flight animation, so an interrupted one's completion
  /// doesn't hand the image back to the content.
  private var flightGeneration = 0
  /// Light over the dark room; the session's own once it shows through.
  private var statusBarLight: Bool
  private var statusBarHidden = false
  // A drag, relative to where the image was when it began.
  private var dragAnchor = CGPoint.zero
  private var dragStart = CGRect.zero
  private var dragStartDistance: CGFloat = 0
  private var dragCarry = CGPoint.zero
  #if DEBUG
  private let trace = MediaTransitionTrace()
  #endif

  init(content: AnyView, state: MediaViewerState, isMedia: Bool, reducesMotion: Bool) {
    style = reducesMotion ? .fade : isMedia ? .photos : .zoom
    self.state = state
    self.reducesMotion = reducesMotion
    self.isMedia = isMedia
    statusBarLight = isMedia && reducesMotion
    host = UIHostingController(rootView: content)
    super.init(nibName: nil, bundle: nil)
    overrideUserInterfaceStyle = MediaPresenter.interfaceStyle(isMedia: isMedia)
    state.dismiss = { [weak self] in self?.close() }
    state.discard = { [weak self] in self?.close(home: false) }
    switch style {
    case .photos:
      modalPresentationStyle = .overFullScreen
      modalPresentationCapturesStatusBarAppearance = true
      // The image flies in first; the content shows it once it lands.
      state.mediaHidden = true
      state.chromeHidden = true
    case .fade:
      modalPresentationStyle = .overFullScreen
      modalTransitionStyle = .crossDissolve
      modalPresentationCapturesStatusBarAppearance = true
    case .zoom:
      preferredTransition = .zoom { [weak state] _ in MediaZoomSources.shared.view(for: state?.sourceID) }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var preferredStatusBarStyle: UIStatusBarStyle { statusBarLight ? .lightContent : .default }

  override var prefersStatusBarHidden: Bool {
    guard !isLeaving, state.statusBarHidden else { return false }
    return style == .photos ? statusBarLight : true
  }

  override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

  private func setStatusBarLight(_ light: Bool) {
    guard style == .photos else { return }
    let hidden = !isLeaving && state.statusBarHidden && light
    guard light != statusBarLight || hidden != statusBarHidden else { return }
    statusBarLight = light
    statusBarHidden = hidden
    Motion.swap.animate(hidden ? .exit : .enter, reduceMotion: reducesMotion) { self.setNeedsStatusBarAppearanceUpdate() }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    _ = touchRecovery
    view.backgroundColor = .clear
    backdrop.backgroundColor = .black
    backdrop.frame = view.bounds
    backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    backdrop.isHidden = style == .zoom
    view.addSubview(backdrop)
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    if style != .zoom { host.view.backgroundColor = .clear }
    view.addSubview(host.view)
    host.didMove(toParent: self)

    view.accessibilityViewIsModal = true
    view.accessibilityPerformEscapeBlock = { [weak self] in
      self?.close()
      return true
    }
    if style != .zoom {
      dismissPan.delegate = self
      dismissPan.maximumNumberOfTouches = 1
      view.addGestureRecognizer(dismissPan)
    }
    statusBarHidden = prefersStatusBarHidden
    state.onStatusBarChange = { [weak self] in
      guard let self, self.prefersStatusBarHidden != self.statusBarHidden else { return }
      self.statusBarHidden = self.prefersStatusBarHidden
      Motion.swap.animate(self.statusBarHidden ? .exit : .enter, reduceMotion: self.reducesMotion) {
        self.setNeedsStatusBarAppearanceUpdate()
      }
    }
    if style == .photos {
      backdrop.alpha = 0
      host.view.alpha = 0
      state.onShow = { [weak self] in self?.hideSource() }
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if style == .photos { MediaZoomSources.shared.hide(nil) }
    guard isBeingDismissed || presentingViewController == nil, let onDismiss else { return }
    self.onDismiss = nil
    onDismiss()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard style == .photos, !hasOpened else { return }
    hasOpened = true
    flyIn()
  }

  // MARK: Photos

  private var source: UIView? { MediaZoomSources.shared.view(for: state.sourceID) }

  /// Like Photos, the thumbnail leaves the transcript while its media is up.
  private func hideSource() {
    MediaZoomSources.shared.hide(state.sourceID)
  }

  /// Where the image rests: where the page lays it out, or else fitted to
  /// the screen.
  private var restingFrame: CGRect {
    guard let size = state.image?.size, size.width > 0, size.height > 0 else { return view.bounds }
    return state.mediaFrame ?? AVMakeRect(aspectRatio: size, insideRect: view.bounds)
  }

  /// Where the source is drawn now. A container still animating (the
  /// composer riding the keyboard down as a photo opens) already has its
  /// model frame at the end, so this reads the presentation tree.
  private func sourceFrame(_ source: UIView) -> CGRect {
    guard let window = source.window, let presented = source.layer.presentation() else {
      return source.convert(source.bounds, to: view)
    }
    let windowLayer = window.layer.presentation() ?? window.layer
    return view.convert(presented.convert(presented.bounds, to: windowLayer), from: window)
  }

  private func shape(of source: UIView?) -> (radius: CGFloat, corners: CACornerMask) {
    guard let layer = source?.layer else { return (0, .all) }
    return (layer.cornerRadius, layer.maskedCorners)
  }

  /// The image in flight, created at `frame` the first time it's needed.
  private func flightView(image: UIImage, frame: CGRect) -> UIImageView {
    if let flight {
      // Catch it where it is on screen.
      let presented = flight.layer.presentation()
      let frame = presented?.frame ?? flight.frame
      let radius = presented?.cornerRadius ?? flight.layer.cornerRadius
      flight.layer.removeAllAnimations()
      flight.frame = frame
      flight.layer.cornerRadius = radius
      if flight.image !== image { flight.image = image }
      return flight
    }
    let flight = UIImageView(image: image)
    flight.contentMode = .scaleAspectFill
    flight.clipsToBounds = true
    flight.layer.cornerCurve = .continuous
    flight.layer.minificationFilter = .trilinear
    flight.frame = frame
    flight.isAccessibilityElement = false
    view.insertSubview(flight, belowSubview: host.view)
    self.flight = flight
    return flight
  }

  /// The source's badges over the flight at `frame`, each pinned to its
  /// corner at its own size, so they follow the flight's frame.
  private func pinAccessories(to frame: CGRect, alpha: CGFloat) -> UIView? {
    dropAccessories()
    guard let flight, let id = state.sourceID else { return nil }
    let badges = state.flightAccessories(id)
    guard !badges.isEmpty else { return nil }
    let container = UIView(frame: frame)
    container.isUserInteractionEnabled = false
    container.isAccessibilityElement = false
    container.alpha = alpha
    for badge in badges {
      let image = UIImageView(image: badge.image)
      let size = badge.image.size
      switch badge.corner {
      case .topTrailing:
        image.frame = CGRect(x: frame.width - size.width + badge.offset.dx, y: badge.offset.dy, width: size.width, height: size.height)
        image.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
      case .bottomLeading:
        image.frame = CGRect(x: badge.offset.dx, y: frame.height - size.height + badge.offset.dy, width: size.width, height: size.height)
        image.autoresizingMask = [.flexibleRightMargin, .flexibleTopMargin]
      }
      container.addSubview(image)
    }
    view.insertSubview(container, aboveSubview: flight)
    accessories = container
    return container
  }

  private func dropAccessories() {
    accessories?.removeFromSuperview()
    accessories = nil
  }

  /// Synchronizes the active page's `UIImageView.alpha` directly in UIKit
  /// so the flight and the page hand off in the same Core Animation commit.
  private func setPageImageAlpha(_ alpha: CGFloat, in root: UIView? = nil) {
    let parent = root ?? host.view!
    for child in parent.subviews {
      if let zoom = child as? MediaZoomScrollView, zoom.isSelected {
        zoom.imageView.alpha = alpha
      } else {
        setPageImageAlpha(alpha, in: child)
      }
    }
  }

  /// The content draws the image again; the flight goes once it has.
  private func land(_ generation: Int) {
    guard generation == flightGeneration, !isLeaving else { return }
    state.mediaHidden = false
    setPageImageAlpha(1)
    flight?.removeFromSuperview()
    flight = nil
    dropAccessories()
  }

  private func catchBackdrop() {
    let alpha = backdrop.layer.presentation()?.opacity ?? Float(backdrop.alpha)
    backdrop.layer.removeAllAnimations()
    backdrop.alpha = CGFloat(alpha)
  }

  @discardableResult
  private func catchHostTransform() -> CGAffineTransform {
    let current = host.view.layer.presentation()?.affineTransform() ?? host.view.transform
    host.view.layer.removeAllAnimations()
    host.view.transform = current
    return current
  }

  private func flyIn() {
    let source = source
    hideSource()
    host.view.alpha = 1
    host.view.layoutIfNeeded()
    setStatusBarLight(true)
    setChromeHidden(false, riding: .surface)
    Motion.dim.animate(reduceMotion: reducesMotion) { self.backdrop.alpha = 1 }
    if let source, let image = state.image {
      let shape = shape(of: source)
      let rest = restingFrame
      let flight = flightView(image: image, frame: sourceFrame(source))
      flight.layer.cornerRadius = shape.radius
      flight.layer.maskedCorners = shape.corners
      let badges = pinAccessories(to: flight.frame, alpha: 1)
      flightGeneration += 1
      let generation = flightGeneration
      #if DEBUG
      trace.begin("open", flight: flight, backdrop: backdrop, source: (sourceFrame(source), shape.radius), rest: rest, state: state)
      #endif
      Motion.surface.animate(reduceMotion: reducesMotion) {
        flight.frame = rest
        flight.layer.cornerRadius = 0
        badges?.frame = rest
        badges?.alpha = 0
      } completion: { _ in
        #if DEBUG
        self.trace.end("open")
        #endif
        self.land(generation)
      }
    } else {
      state.mediaHidden = false
      host.view.alpha = 0
      host.view.transform = source.map { transform(from: restingFrame, to: sourceFrame($0)) } ?? CGAffineTransform(scaleX: 0.94, y: 0.94)
      Motion.surface.animate(reduceMotion: reducesMotion) {
        self.host.view.transform = .identity
        self.host.view.alpha = 1
      }
    }
  }

  /// The transform about the view's center that maps `rect` onto `target`.
  private func transform(from rect: CGRect, to target: CGRect) -> CGAffineTransform {
    let scale = min(target.width / max(rect.width, 1), target.height / max(rect.height, 1))
    let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    return CGAffineTransform(
      translationX: target.midX - center.x - scale * (rect.midX - center.x),
      y: target.midY - center.y - scale * (rect.midY - center.y)
    ).scaledBy(x: scale, y: scale)
  }

  private var drag: MediaDismissDrag { MediaDismissDrag(screenHeight: view.bounds.height) }

  private func dragPan(_ pan: UIPanGestureRecognizer) {
    if let image = state.image {
      dragImage(pan, image: image)
    } else {
      dragContent(pan)
    }
  }

  /// An image is dragged as the flight: it shrinks about the finger, so the
  /// spot it holds stays under it, and rounds toward the thumbnail.
  private func dragImage(_ pan: UIPanGestureRecognizer, image: UIImage) {
    let translation = pan.translation(in: view)
    let rest = restingFrame
    switch pan.state {
    case .began:
      flightGeneration += 1
      let flight = flightView(image: image, frame: rest)
      dropAccessories()
      catchBackdrop()
      state.mediaHidden = true
      setPageImageAlpha(0)
      flight.layer.maskedCorners = shape(of: source).corners
      dragAnchor = pan.location(in: view)
      dragStart = flight.frame
      dragStartDistance = drag.distance(atScale: flight.frame.width / max(rest.width, 1))
      setChromeHidden(true)
      #if DEBUG
      trace.begin("drag", flight: flight, backdrop: backdrop, source: source.map { (sourceFrame($0), shape(of: $0).radius) }, rest: rest, state: state)
      #endif
    case .changed:
      guard let flight else { return }
      let distance = translation.y + dragStartDistance
      let scale = drag.scale(at: distance)
      let relative = scale * rest.width / max(dragStart.width, 1)
      let center = CGPoint(
        x: dragAnchor.x + translation.x + (dragStart.midX - dragAnchor.x) * relative,
        y: dragAnchor.y + translation.y + (dragStart.midY - dragAnchor.y) * relative
      )
      let size = CGSize(width: rest.width * scale, height: rest.height * scale)
      flight.frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
      flight.layer.cornerRadius = drag.cornerRadius(at: distance, toward: shape(of: source).radius)
      backdrop.alpha = drag.backdropAlpha(at: distance)
      setStatusBarLight(backdrop.alpha > 0.5)
    default:
      #if DEBUG
      trace.end("drag")
      #endif
      let velocity = pan.velocity(in: view)
      if MediaDismissDrag.dismisses(distance: translation.y + dragStartDistance, velocity: velocity.y) {
        flyOut(velocity: velocity)
      } else {
        springBack(velocity: velocity)
      }
    }
  }

  private func springBack(velocity: CGPoint) {
    guard let flight else { return }
    let rest = restingFrame
    flightGeneration += 1
    let generation = flightGeneration
    setChromeHidden(false)
    setStatusBarLight(true)
    #if DEBUG
    trace.begin("spring", flight: flight, backdrop: backdrop, source: nil, rest: rest, state: state)
    #endif
    let speed = springVelocity(velocity, from: flight.frame, to: rest)
    // Back to the photo still held open: `panelOpen`'s slight bounce keeps
    // Photos' cushion.
    Motion.panelOpen.animate(reduceMotion: reducesMotion, velocity: speed) {
      flight.frame = rest
      flight.layer.cornerRadius = 0
      self.backdrop.alpha = 1
    } completion: { _ in
      #if DEBUG
      if generation == self.flightGeneration { self.trace.end("spring") }
      #endif
      self.land(generation)
    }
  }

  /// Other content (video, a file still loading) moves as a whole.
  private func dragContent(_ pan: UIPanGestureRecognizer) {
    let translation = pan.translation(in: view)
    switch pan.state {
    case .began:
      // Catch a spring-back where it is.
      let current = catchHostTransform()
      catchBackdrop()
      dragAnchor = pan.location(in: view)
      let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
      dragStartDistance = drag.distance(atScale: current.a)
      dragCarry = CGPoint(
        x: current.tx - (dragAnchor.x - center.x) * (1 - current.a),
        y: current.ty - (dragAnchor.y - center.y) * (1 - current.a)
      )
      setChromeHidden(true)
    case .changed:
      let distance = translation.y + dragStartDistance
      let scale = drag.scale(at: distance)
      let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
      host.view.transform = CGAffineTransform(
        translationX: (dragAnchor.x - center.x) * (1 - scale) + translation.x + dragCarry.x,
        y: (dragAnchor.y - center.y) * (1 - scale) + translation.y + dragCarry.y
      ).scaledBy(x: scale, y: scale)
      backdrop.alpha = drag.backdropAlpha(at: distance)
      setStatusBarLight(backdrop.alpha > 0.5)
    default:
      let velocity = pan.velocity(in: view)
      if MediaDismissDrag.dismisses(distance: translation.y + dragStartDistance, velocity: velocity.y) {
        flyOut(velocity: velocity)
      } else {
        let speed = springVelocity(velocity, from: host.view.frame, to: view.bounds)
        Motion.panelOpen.animate(reduceMotion: reducesMotion, velocity: speed) {
          self.host.view.transform = .identity
          self.backdrop.alpha = 1
        }
        setChromeHidden(false)
        setStatusBarLight(true)
      }
    }
  }

  /// The chrome swaps in and out (`Motion.swap`), or, `riding` a flight,
  /// cross-fades on the flight's own role, so nothing arrives or lingers
  /// after the image.
  private func setChromeHidden(_ hidden: Bool, riding flight: MotionRole? = nil) {
    guard state.chromeHidden != hidden else { return }
    let bar = navigationBar(in: host)
    let role = flight ?? .swap
    let phase: MotionPhase = hidden ? .exit : .enter
    withAnimation(role.animation(phase, reduceMotion: reducesMotion)) { state.chromeHidden = hidden }
    role.animate(phase, reduceMotion: reducesMotion) { bar?.alpha = hidden ? 0 : 1 }
  }

  private func close(home: Bool = true) {
    switch style {
    case .photos: flyOut(velocity: .zero, home: home)
    case .zoom, .fade: dismiss(animated: true)
    }
  }

  /// A spring's initial velocity, in units of the distance to travel.
  private func springVelocity(_ velocity: CGPoint, from frame: CGRect, to target: CGRect) -> CGFloat {
    let distance = CGPoint(x: target.midX - frame.midX, y: target.midY - frame.midY)
    let length = distance.x * distance.x + distance.y * distance.y
    guard length > 1 else { return 0 }
    return min(max((velocity.x * distance.x + velocity.y * distance.y) / length, 0), 8)
  }

  private func flyOut(velocity: CGPoint, home: Bool = true) {
    guard !isLeaving else { return }
    isLeaving = true
    dismissPan.isEnabled = false
    flightGeneration += 1
    let source = home ? source : nil
    let target = source.map(sourceFrame)
    // Home to its thumbnail on `flight`; with nowhere to land it carries on
    // down and fades on `panelClose`. Neither bounces on the way out.
    let role: MotionRole = target == nil ? .panelClose : .flight
    let phase: MotionPhase = target == nil ? .exit : .enter
    let carry = view.bounds.height * 0.25
    setChromeHidden(true, riding: role)
    setStatusBarLight(false)
    catchBackdrop()
    let finish: (Bool) -> Void = { [weak self] _ in
      #if DEBUG
      self?.trace.end("close")
      #endif
      // The thumbnail comes back under the landed flight. A SwiftUI
      // thumbnail redraws on its next update, so the flight stays two
      // display frames longer: never a frame with neither on screen.
      MediaZoomSources.shared.hide(nil)
      var ticks = 0
      var link: CADisplayLink?
      link = DisplayLinkTarget.link { [weak self] _ in
        ticks += 1
        guard ticks >= 2 else { return }
        link?.invalidate()
        link = nil
        self?.dismiss(animated: false)
      }
    }

    if let image = state.image {
      let flight = flightView(image: image, frame: restingFrame)
      dropAccessories()
      state.mediaHidden = true
      setPageImageAlpha(0)
      let shape = shape(of: source)
      flight.layer.maskedCorners = shape.corners
      #if DEBUG
      trace.begin("close", flight: flight, backdrop: backdrop, source: target.map { ($0, shape.radius) }, rest: restingFrame, state: state)
      #endif
      if let target {
        let speed = springVelocity(velocity, from: flight.frame, to: target)
        let badges = pinAccessories(to: flight.frame, alpha: 0)
        role.animate(phase, reduceMotion: reducesMotion, velocity: speed, animations: {
          flight.frame = target
          flight.layer.cornerRadius = shape.radius
          badges?.frame = target
          badges?.alpha = 1
          self.backdrop.alpha = 0
        }, completion: finish)
      } else {
        // Nowhere to land: carry on the way it was thrown and fade.
        let speed = springVelocity(velocity, from: flight.frame, to: flight.frame.offsetBy(dx: 0, dy: carry))
        role.animate(phase, reduceMotion: reducesMotion, velocity: speed, animations: {
          flight.center.y += carry
          flight.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
          flight.alpha = 0
          self.backdrop.alpha = 0
        }, completion: finish)
      }
    } else {
      let current = catchHostTransform()
      let drawn = host.view.frame
      let speed = springVelocity(velocity, from: drawn, to: target ?? drawn.offsetBy(dx: 0, dy: carry))
      role.animate(phase, reduceMotion: reducesMotion, velocity: speed, animations: {
        if let target {
          self.host.view.transform = self.transform(from: self.restingFrame, to: target)
        } else {
          self.host.view.transform = current.translatedBy(x: 0, y: carry / max(current.a, 0.1))
        }
        self.host.view.alpha = 0
        self.backdrop.alpha = 0
      }, completion: finish)
    }
  }

  private func navigationBar(in controller: UIViewController) -> UINavigationBar? {
    if let navigation = controller as? UINavigationController { return navigation.navigationBar }
    for child in controller.children {
      if let bar = navigationBar(in: child) { return bar }
    }
    return nil
  }

  // MARK: Gesture

  @objc private func pan(_ pan: UIPanGestureRecognizer) {
    switch style {
    case .photos: dragPan(pan)
    case .fade: fadePan(pan)
    case .zoom: break
    }
  }

  private func fadePan(_ pan: UIPanGestureRecognizer) {
    let distance = max(0, pan.translation(in: view).y)
    switch pan.state {
    case .changed:
      view.alpha = 1 - (1 - drag.backdropAlpha(at: distance)) * 0.7
      setChromeHidden(distance > 12)
    case .ended where MediaDismissDrag.dismisses(distance: distance, velocity: pan.velocity(in: view).y):
      dismiss(animated: true)
    default:
      Motion.release.animate(reduceMotion: reducesMotion) { self.view.alpha = 1 }
      setChromeHidden(false)
    }
  }

  func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    // Pages turn only once a drag has shown it isn't a dismissal.
    wirePagers(in: host.view)
    return !isLeaving
  }

  private func wirePagers(in parent: UIView) {
    for child in parent.subviews {
      if let scroll = child as? UIScrollView, scroll.isPagingEnabled, !pagers.contains(scroll) {
        scroll.panGestureRecognizer.require(toFail: dismissPan)
        pagers.add(scroll)
      }
      wirePagers(in: child)
    }
  }

  func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
    guard let pan = gesture as? UIPanGestureRecognizer, pan === dismissPan else { return true }
    let velocity = pan.velocity(in: view)
    guard velocity.y > abs(velocity.x) else { return false }
    if isMedia { return !state.isZoomed }
    // Documents fade only from a drag their scroll view can't take.
    var hit = view.hitTest(pan.location(in: view), with: nil)
    while let current = hit, current !== view {
      if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
         scroll.contentOffset.y > -scroll.adjustedContentInset.top + 1 {
        return false
      }
      hit = current.superview
    }
    return true
  }
}
