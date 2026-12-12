#if DEBUG && canImport(HotReloadUI)
import HotReloadUI
#endif
import SwiftUI

/// Our wash (and material) behind the header, as resolved for this phone.
/// UIKit's edge effect is drawn by the transcript.
struct SessionHeaderBackdrop: View {
  let backdrop: SessionHeaderStyle.Appearance?
  let appBlur: SessionHeaderStyle.Resolved.AppBlur?
  let bridge: SessionScrollEdgeBridge

  var body: some View {
    GeometryReader { _ in
      let safeTop = bridge.topSafeArea
      if let appBlur {
        // Revealed by radius, not opacity: a translucent blur view draws wrong.
        SessionHeaderAppBlur(
          blur: appBlur,
          safeTop: safeTop,
          revealed: appBlur.fadeIn > 0 ? min(max(bridge.scrolledUnderHeader / appBlur.fadeIn, 0), 1) : 1
        )
        .frame(height: max(safeTop + max(appBlur.fadeStart, appBlur.fadeEnd), 0))
      }
      if let backdrop {
        ZStack {
          if let blur = backdrop.blur {
            Rectangle()
              .fill(blur.material)
              .mask(LinearGradient(stops: backdrop.stops(safeTop: safeTop, color: .black, opacity: 1), startPoint: .top, endPoint: .bottom))
          }
          if backdrop.opacity > 0 {
            LinearGradient(
              stops: backdrop.stops(safeTop: safeTop, color: ThemePalette.canvas, opacity: backdrop.opacity),
              startPoint: .top,
              endPoint: .bottom
            )
          }
        }
        .frame(height: safeTop + backdrop.fadeEnd)
        .opacity(backdrop.revealed(scrolled: bridge.scrolledUnderHeader))
      }
    }
    .ignoresSafeArea(edges: .top)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A progressive blur for iOS 26, where the system edge doesn't reach the
/// header: one Core Animation `variableBlur` filter, full down to `fadeStart`
/// and gone at `fadeEnd`, like the soft edge iOS 27 draws. It blurs without a
/// material's tint, which in dark mode lifted the black transcript into a gray
/// band. `variableBlur` is private API; if it's missing, nothing is drawn.
private struct SessionHeaderAppBlur: UIViewRepresentable {
  let blur: SessionHeaderStyle.Resolved.AppBlur
  let safeTop: CGFloat
  /// 0…1, how far content has scrolled under the header.
  let revealed: CGFloat

  func makeUIView(context: Context) -> VariableBlurView {
    let view = VariableBlurView()
#if DEBUG
    HeaderBlurProbe.blurView = view
#endif
    return view
  }

  func updateUIView(_ view: VariableBlurView, context: Context) {
    let end = max(blur.fadeStart, blur.fadeEnd)
    let mask = SessionHeaderStyle.Appearance(opacity: 1, fadeStart: blur.fadeStart, fadeEnd: end)
    let height = safeTop + end
    view.update(
      radius: blur.radius * revealed,
      strengths: height > 0 ? (0...32).map { mask.strength(at: height * CGFloat($0) / 32 - safeTop) } : []
    )
  }
}

/// A backdrop blur whose radius follows a mask: `strengths` run top to bottom,
/// 1 at the full radius, 0 unblurred.
///
/// Every change attaches a new filter. Core Animation only sends a layer's
/// `filters` to the render server when the array changes, and an array
/// holding the same filter object compares equal, so a filter edited in
/// place keeps drawing whatever was committed first: a live radius or mask
/// change (the Tuning Panel's header knobs, the header's scroll reveal) was
/// dropped, and the blur stayed at its first value, often none.
///
/// A scroll reveal (the drawer's title, iOS 26's session header) moves the
/// radius every half point scrolled, so the radius moves in `radiusStep`s:
/// a handful of filters across a reveal rather than one per frame. Every
/// tunable radius is a multiple of the step, so a full reveal is exact.
final class VariableBlurView: UIVisualEffectView {
  static let radiusStep: CGFloat = 0.5
#if DEBUG
  /// Filters attached, for `DrawerPerfGateTests`.
  static var filtersAttached = 0
#endif
  private static var isAvailable: Bool { PrivateAPI.isVariableBlurAvailable }
  private static let colorSpace = CGColorSpaceCreateDeviceRGB()
  /// The filter on the backdrop now; replaced, never edited, once attached.
  private(set) var appliedFilter: NSObject?
  private var radius: CGFloat = 0
  private var strengths: [Double] = []
  private var maskImage: CGImage?

  /// iOS 26 also brings the effect's tint back on theme and contrast changes,
  /// as a hard-edged gray slab, so there it is hidden outright and re-hidden
  /// on those traits too.
  private static let reassertsHiddenTint: Bool = {
    if #unavailable(iOS 27) { return true }
    return false
  }()

  init() {
    super.init(effect: UIBlurEffect(style: .regular))
    isUserInteractionEnabled = false
    hideTint()
    // The effect view resets its backdrop's filters, and its tint's alpha, on
    // a trait change (on iOS 26 also on theme and contrast changes).
    let traits: [UITrait] = Self.reassertsHiddenTint
      ? [UITraitUserInterfaceStyle.self, AppThemeTrait.self, UITraitAccessibilityContrast.self]
      : [UITraitUserInterfaceStyle.self]
    registerForTraitChanges(traits) { (view: VariableBlurView, _) in
      view.applyFilter()
      view.hideTint()
      view.setNeedsLayout()
    }
    // Without the filter this would be a plain full-strength blur: draw nothing.
    guard Self.isAvailable, subviews.first != nil else {
      isHidden = true
      return
    }
    applyFilter()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    hideTint()
    // At the display's scale, or the unblurred edge pixelates.
#if !APP_STORE
    if window != nil { subviews.first?.layer.setValue(traitCollection.displayScale, forKey: "scale") }
#endif
    restoreFilterIfReplaced()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    hideTint()
    restoreFilterIfReplaced()
  }

  /// The effect's tint and vibrancy views: only the blur should show. Left
  /// showing, the tint is a grey band with a hard bottom edge under the fade.
  private func hideTint() {
    for view in subviews.dropFirst() where view !== contentView {
      if view.alpha != 0 { view.alpha = 0 }
      if Self.reassertsHiddenTint, !view.isHidden { view.isHidden = true }
    }
  }

  private func disableFilterFallback() {
    appliedFilter = nil
    subviews.first?.layer.filters = nil
    isHidden = true
  }

  /// The effect view can put its own filters back on the backdrop.
  private func restoreFilterIfReplaced() {
    guard Self.isAvailable, let backdrop = subviews.first?.layer else {
      disableFilterFallback()
      return
    }
    let current = backdrop.filters?.first as? NSObject
    if current == nil || current !== appliedFilter { applyFilter() }
  }

  /// Attaches a new filter at the current radius and mask.
  private func applyFilter() {
    hideTint()
#if APP_STORE
    disableFilterFallback()
#else
    guard Self.isAvailable, let backdrop = subviews.first?.layer, let filter = Self.makeFilter() else {
      disableFilterFallback()
      return
    }
    filter.setValue(radius, forKey: "inputRadius")
    filter.setValue(true, forKey: "inputNormalizeEdges")
    if let maskImage { filter.setValue(maskImage, forKey: "inputMaskImage") }
    appliedFilter = filter
    backdrop.filters = [filter]
#if DEBUG
    Self.filtersAttached += 1
#endif
#endif
  }

  func update(radius requested: CGFloat, strengths: [Double]) {
    guard Self.isAvailable else {
      disableFilterFallback()
      return
    }
    let radius = Self.drawnRadius(requested)
    var changed = radius != self.radius
    if strengths != self.strengths {
      self.strengths = strengths
      maskImage = Self.maskImage(strengths)
      changed = true
    }
    self.radius = radius
    if changed { applyFilter() } else { restoreFilterIfReplaced() }
    isHidden = radius <= 0 || maskImage == nil || appliedFilter == nil
  }

  /// `radius` on the step it's drawn at.
  static func drawnRadius(_ radius: CGFloat) -> CGFloat {
    guard radius > 0 else { return 0 }
    return (radius / radiusStep).rounded() * radiusStep
  }

#if DEBUG
  /// The radius drawn now, and whether our filter is what the backdrop
  /// carries, for the frame trace (`-lab-scroll-trace`).
  var probeRadius: CGFloat { radius }
  var probeDrawsFilter: Bool {
    !isHidden && window != nil && (subviews.first?.layer.filters?.first as? NSObject) === appliedFilter
  }

  /// What the backdrop layer carries right now, for `-lab-header-blur-probe`.
  var probeDescription: String {
    let backdrop = subviews.first?.layer
    let filters = (backdrop?.filters ?? []).map { item -> String in
      guard let filter = item as? NSObject else { return "?" }
      let name = filter.value(forKey: "name").map { "\($0)" } ?? "?"
      guard name == "variableBlur" else { return name }
      let radius = (filter.value(forKey: "inputRadius") as? NSNumber)?.doubleValue ?? -1
      let mask = filter.value(forKey: "inputMaskImage").map { CFGetTypeID($0 as CFTypeRef) == CGImage.typeID ? (($0 as! CGImage).height) : -1 } ?? 0
      return "variableBlur(r=\(String(format: "%.1f", radius)),mask=\(mask),ours=\(filter === appliedFilter ? 1 : 0))"
    }
    return "view(hidden=\(isHidden ? 1 : 0),window=\(window == nil ? 0 : 1),h=\(Int(bounds.height.rounded())),filters=[\(filters.joined(separator: ","))])"
  }
#endif

  /// `CAFilter(type: "variableBlur")`, routed through `PrivateAPI`.
  private static func makeFilter() -> NSObject? {
    PrivateAPI.makeVariableBlurFilter()
  }

  /// A one-pixel-wide ramp of black at each strength's alpha, top row first,
  /// stretched over the view.
  private static func maskImage(_ strengths: [Double]) -> CGImage? {
    guard !strengths.isEmpty else { return nil }
    let count = strengths.count
    var pixels = [UInt8](repeating: 0, count: count * 4)
    for index in 0..<count {
      pixels[index * 4 + 3] = UInt8((min(max(strengths[index], 0), 1) * 255).rounded())
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(
      width: 1, height: count, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
      space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )
  }
}

#if DEBUG
/// `-lab-header-blur-probe`: the header's blur as UIKit and Core Animation
/// hold it, read when a UI test asks (the `header-blur-probe` element's
/// value), so a test sees what a tuning change left behind.
@MainActor
enum HeaderBlurProbe {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-header-blur-probe")
  static weak var blurView: VariableBlurView?
  static weak var bridge: SessionScrollEdgeBridge?

  /// The app blur's coverage this frame (iOS 26's header blur): whether
  /// it draws, its top and height on screen, and its radius against full.
  static func appBlurCoverage() -> (draws: Bool, y: CGFloat, height: CGFloat, radius: CGFloat, full: CGFloat)? {
    guard case let .app(blur)? = DiagnosticsRecorder.shared.lastHeaderResolution?.resolved.blur else { return nil }
    guard let view = blurView, let window = view.window else { return (false, .nan, 0, 0, blur.radius) }
    let layer = view.layer.presentation() ?? view.layer
    let frame = layer.convert(layer.bounds, to: window.layer.presentation() ?? window.layer)
    return (view.probeDrawsFilter, frame.minY, frame.height, view.probeRadius, blur.radius)
  }

  static func describe() -> String {
    var parts: [String] = []
    switch DiagnosticsRecorder.shared.lastHeaderResolution?.resolved.blur {
    case let .system(edge)?: parts.append("path=system(pocket=\(Int(edge.pocket.rounded())))")
    case let .app(blur)?:
      parts.append("path=app(start=\(Int(blur.fadeStart.rounded())),end=\(Int(blur.fadeEnd.rounded())),r=\(String(format: "%.1f", blur.radius)))")
    case .none?: parts.append("path=none")
    case nil: parts.append("path=?")
    }
    if let scrollView = bridge?.scrollView {
      parts.append("edge=\(scrollView.topEdgeEffect.isHidden ? "hidden" : "shown")")
      parts.append("style=\(scrollView.topEdgeEffect.style == .hard ? "hard" : "soft")")
      if let window = scrollView.window {
        let pockets = scrollView.subviews
          .filter { !($0 is UICollectionReusableView) && abs($0.bounds.width - scrollView.bounds.width) < 1 && abs($0.bounds.height - scrollView.bounds.height) < 1 }
          .flatMap(\.subviews)
          .filter { $0.bounds.height > 0 }
        for pocket in pockets {
          let name = String(describing: type(of: pocket))
          let tag = name.contains("Backdrop") ? "backdrop" : (name.contains("EdgeEffect") ? "pocket" : name)
          let y = TranscriptMotionTrace.screen(pocket.layer, in: window.layer)?.y ?? .nan
          let h = (pocket.layer.presentation() ?? pocket.layer).bounds.height
          let parentOp = (pocket.superview?.layer.presentation() ?? pocket.superview?.layer)?.opacity ?? 1
          let op = (pocket.layer.presentation() ?? pocket.layer).opacity * parentOp
          parts.append(String(format: "%@(y=%.1f,h=%.0f,a=%.2f,hidden=%d)", tag, y, h, op, pocket.isHidden ? 1 : 0))
        }
      }
    }
    if let blurView, blurView.window != nil {
      parts.append(blurView.probeDescription)
    } else {
      parts.append("view=none")
    }
    return parts.joined(separator: " ")
  }

  struct Element: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ view: ProbeView, context: Context) {}
  }

  final class ProbeView: UIView {
    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      isAccessibilityElement = true
      accessibilityIdentifier = "header-blur-probe"
      accessibilityLabel = "Header blur probe"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var accessibilityValue: String? {
      get { HeaderBlurProbe.describe() }
      set {}
    }
  }
}
#endif

struct ScrollEdgeElementContainer<Content: View>: UIViewControllerRepresentable {
  let bridge: SessionScrollEdgeBridge
  /// The header's height; the pocket below it lets touches through.
  let interactiveHeight: CGFloat
  /// Trailing width reserved for the session menu overlaid outside this container.
  var trailingPassthroughWidth: CGFloat = 0
  let content: Content

  init(
    bridge: SessionScrollEdgeBridge,
    interactiveHeight: CGFloat,
    trailingPassthroughWidth: CGFloat = 0,
    @ViewBuilder content: () -> Content
  ) {
    self.bridge = bridge
    self.interactiveHeight = interactiveHeight
    self.trailingPassthroughWidth = trailingPassthroughWidth
    self.content = content()
  }

  func makeUIViewController(context: Context) -> Controller {
    let controller = Controller(rootView: content, bridge: bridge)
    controller.interactiveHeight = interactiveHeight
    controller.trailingPassthroughWidth = trailingPassthroughWidth
    return controller
  }

  func updateUIViewController(_ controller: Controller, context: Context) {
    controller.hosting.rootView = content
    controller.interactiveHeight = interactiveHeight
    controller.trailingPassthroughWidth = trailingPassthroughWidth
    controller.connect(to: bridge.scrollView)
  }

  /// A pocket can be taller than the header; touches in the part below it
  /// reach the transcript, and touches in the trailing menu slot reach the
  /// overlaid menu button. Within the rest of the header, the hosting view
  /// takes them: it is what SwiftUI's own controls hit-test to.
  final class PassthroughView: UIView {
    var interactiveHeight: CGFloat = .infinity
    var trailingPassthroughWidth: CGFloat = 0

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      guard point.y < interactiveHeight else { return nil }
      if trailingPassthroughWidth > 0, point.x >= bounds.maxX - trailingPassthroughWidth {
        return nil
      }
      return super.hitTest(point, with: event)
    }
  }

  final class Controller: UIViewController {
    let hosting: UIHostingController<Content>
    private let edgeInteraction = UIScrollEdgeElementContainerInteraction()
    var interactiveHeight: CGFloat = .infinity {
      didSet { (viewIfLoaded as? PassthroughView)?.interactiveHeight = interactiveHeight }
    }
    var trailingPassthroughWidth: CGFloat = 0 {
      didSet { (viewIfLoaded as? PassthroughView)?.trailingPassthroughWidth = trailingPassthroughWidth }
    }

    init(rootView: Content, bridge: SessionScrollEdgeBridge) {
      hosting = UIHostingController(rootView: rootView)
      super.init(nibName: nil, bundle: nil)
      edgeInteraction.edge = .top
      edgeInteraction.scrollView = bridge.scrollView
      bridge.onScrollViewChange = { [weak self] scrollView in
        self?.connect(to: scrollView)
      }
      traceConnection()
      // The transcript representable normally loads first. Repeat on the next
      // turn so a different SwiftUI construction order cannot lose the link.
      DispatchQueue.main.async { [weak self, weak bridge] in
        self?.connect(to: bridge?.scrollView)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
      let container = PassthroughView()
      container.interactiveHeight = interactiveHeight
      container.trailingPassthroughWidth = trailingPassthroughWidth
      container.backgroundColor = .clear
      container.addInteraction(edgeInteraction)
      view = container
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      addChild(hosting)
      hosting.view.backgroundColor = .clear
      hosting.view.frame = view.bounds
      hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(hosting.view)
      hosting.didMove(toParent: self)
    }

    func connect(to scrollView: UIScrollView?) {
      guard edgeInteraction.scrollView !== scrollView else { return }
      edgeInteraction.scrollView = scrollView
      traceConnection()
    }

    private func traceConnection() {
#if DEBUG
      guard ProcessInfo.processInfo.arguments.contains("-lab-safe-area-trace") else { return }
      NSLog(
        "[TranscriptTopEdgeElements] connected=%@ container=%@ descendants=%d",
        (edgeInteraction.scrollView != nil).description,
        NSCoder.string(for: view.bounds), view.subviews.count
      )
#endif
    }
  }
}
