import ComposableArchitecture
import SwiftUI
import UIKit

// The pieces of a drawer session row.

enum DrawerListFonts {
  /// A Dynamic Type style at a weight, scaled for `traits` (Bold Text
  /// steps it up, as SwiftUI does).
  static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight, traits: UITraitCollection) -> UIFont {
    let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
    var weight = weight
    if traits.legibilityWeight == .bold { weight = bolder(weight) }
    let descriptor = base.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
    return UIFont(descriptor: descriptor, size: base.pointSize)
  }

  /// A heading at a style: Headline is already semibold.
  static func heading(_ style: DrawerTextStyle, weight: DrawerFontWeight, traits: UITraitCollection) -> UIFont {
    let resolved: UIFont.Weight = weight == .semibold && style == .headline ? .semibold : weight.uiWeight
    return font(style.uiTextStyle, weight: resolved, traits: traits)
  }

  private static func bolder(_ weight: UIFont.Weight) -> UIFont.Weight {
    switch weight {
    case .regular: .semibold
    case .medium: .bold
    case .semibold: .bold
    default: .heavy
    }
  }

  static func monospacedDigits(_ font: UIFont) -> UIFont {
    let settings: [[UIFontDescriptor.FeatureKey: Int]] = [[.type: kNumberSpacingType, .selector: kMonospacedNumbersSelector]]
    return UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: settings]), size: font.pointSize)
  }
}

/// The Working ring in layers: an open arc with a fading tail, turned by a Core
/// Animation rotation (`RenderServerLoop`), so the render server spins it with
/// no main-thread work per frame, and it's back turning after the app was
/// suspended. Stops under Reduce Motion; opaque tail under Reduce
/// Transparency or Increase Contrast.
final class DrawerListActivityRing: UIView {
  private let gradient = CAGradientLayer()
  private let arc = CAShapeLayer()
  /// One turn per half of `Motion.sweepPeriod`, in step with every sweep.
  private lazy var spin = RenderServerLoop.sweep(
    layer: layer, key: "spin", keyPath: "transform.rotation.z", from: 0, to: Double.pi * 2, fraction: 0.5
  )
  var isSpinning: Bool {
    get { spin.isEnabled }
    set { spin.isEnabled = newValue }
  }
  var opaqueTail = false {
    didSet { if opaqueTail != oldValue { updateColors() } }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    gradient.type = .conic
    gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
    gradient.endPoint = CGPoint(x: 1, y: 0.5)
    gradient.locations = [0, 0.72, 0.78, 0.9]
    arc.fillColor = nil
    arc.strokeColor = UIColor.black.cgColor
    arc.lineWidth = 1.8
    arc.lineCap = .round
    arc.strokeEnd = 0.72
    gradient.mask = arc
    layer.addSublayer(gradient)
    updateColors()
    registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: Self, _) in
      view.updateColors()
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  private func updateColors() {
    let color = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
    let tail = color.withAlphaComponent(opaqueTail ? color.cgColor.alpha : 0)
    gradient.colors = [tail.cgColor, color.cgColor, color.cgColor, tail.cgColor]
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradient.frame = bounds
    arc.frame = bounds
    arc.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.9, dy: 0.9)).cgPath
    CATransaction.commit()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    spin.windowChanged(window)
  }
}

/// The project tile's look, snapshotted with the row's style so a tile never
/// reads `TuningStore` while scrolling.
struct DrawerProjectTileStyle: Equatable {
  var cornerRadius: CGFloat = DrawerTunables.projectIconCornerRadius.value
  var highlight: Double = DrawerTunables.projectIconHighlight.value
  var edgeOpacity: Double = DrawerTunables.projectIconEdgeOpacity.value
  var shadow: Double = DrawerTunables.projectIconShadow.value
}

/// The 20 × 20 pt project tile leading a drawer row (OC-419): the
/// project's icon (full-bleed or padded on a neutral backing) or the initial
/// on its palette colour, lit as glass (OC-578, D-137): a specular highlight
/// from the top, a 0.5 pt white edge that fades toward the bottom, and a soft
/// contact shadow. The lighting is one cached bitmap shared by every tile of
/// a size, and the tile rasterizes, so scrolling never re-renders it.
/// Increase Contrast swaps the edge for a solid 1 pt palette border; Reduce
/// Transparency drops the highlight. Loads through `ProjectIconClient`, cached first.
final class DrawerListProjectTile: UIView {
  private let surface = UIView()
  private let initial = UILabel()
  private let image = UIImageView()
  private let lighting = CALayer()
  private let border = CAShapeLayer()
  private let contactShadow = CALayer()
  private let ambientShadow = CALayer()
  private var project: OpenCodeProject?
  private var server: OpenCodeServer?
  private var request: ProjectIconRequest?
  private var icon: ProjectIcon?
  private var loader: Task<Void, Never>?
  private var style = DrawerProjectTileStyle()
  var client = ProjectIconClient()
  var reducedMotion = false
  var increasedContrast = false {
    didSet { if increasedContrast != oldValue { render() } }
  }
  private(set) var side: CGFloat = 20

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    accessibilityElementsHidden = true
    for shadow in [ambientShadow, contactShadow] {
      shadow.shadowColor = UIColor.black.cgColor
      layer.addSublayer(shadow)
    }
    surface.layer.cornerCurve = .continuous
    surface.layer.masksToBounds = true
    addSubview(surface)
    initial.textAlignment = .center
    initial.layer.shadowColor = UIColor.black.cgColor
    initial.layer.shadowOpacity = 0.2
    initial.layer.shadowRadius = 2
    initial.layer.shadowOffset = .zero
    surface.addSubview(initial)
    image.contentMode = .scaleAspectFill
    surface.addSubview(image)
    lighting.contentsGravity = .resize
    surface.layer.addSublayer(lighting)
    border.fillColor = nil
    border.lineWidth = 1
    surface.layer.addSublayer(border)
    layer.shouldRasterize = true
    registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (view: Self, _) in view.render() }
    NotificationCenter.default.addObserver(self, selector: #selector(reduceTransparencyChanged), name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  @objc private func reduceTransparencyChanged() { render() }

  /// The tile's side at the current text size: a little larger from XXXL.
  static func side(base: CGFloat, category: UIContentSizeCategory) -> CGFloat {
    switch category {
    case .accessibilityExtraExtraExtraLarge, .accessibilityExtraExtraLarge, .accessibilityExtraLarge: base + 4
    case .accessibilityLarge, .accessibilityMedium: base + 3
    case .extraExtraExtraLarge: base + 2
    default: base
    }
  }

  func configure(project: OpenCodeProject, server: OpenCodeServer, muted: Bool, side: CGFloat, style: DrawerProjectTileStyle) {
    let lookChanged = side != self.side || style != self.style
    self.side = side
    self.style = style
    alpha = muted ? 0.65 : 1
    // The same project and look draws nothing again: a re-layout would
    // throw away the rasterized tile (a row's selection or status changed).
    guard self.project != project || self.server != server else {
      if lookChanged { render() }
      return
    }
    let request = DrawerProjectIconRequests.request(for: project, on: server)
    let changed = self.request != request
    self.project = project
    self.server = server
    guard changed else { render(); return }
    self.request = request
    loader?.cancel()
    loader = nil
    icon = nil
    if let request {
      if let cached = client.cached(request) {
        icon = cached.icon
      } else {
        let client = client
        loader = Task { [weak self] in
          let result = await client.load(request)
          guard !Task.isCancelled, let self, self.request == request else { return }
          if case let .icon(icon) = result { self.show(icon) }
        }
      }
    }
    render()
  }

  private func show(_ icon: ProjectIcon) {
    self.icon = icon
    guard window != nil else { render(); return }
    // The initial and palette dissolve into the icon (`Motion.swap`).
    Motion.swap.crossDissolve(self, reduceMotion: reducedMotion) { self.render() }
  }

  private func render() {
    guard let project else { return }
    let dark = traitCollection.userInterfaceStyle == .dark
    let palette = ProjectAvatarPalette.resolve(colorKey: project.icon?.color, isDark: dark)
    if let icon {
      initial.isHidden = true
      image.isHidden = false
      image.image = icon.image
      image.contentMode = icon.backing == .fullBleed ? .scaleAspectFill : .scaleAspectFit
      surface.backgroundColor = switch icon.backing {
      case .fullBleed: palette.background
      case .paddedDark: ProjectAvatarPalette.hex(0x161618)
      case .paddedLight: dark ? ProjectAvatarPalette.hex(0xf2f2f7) : ProjectAvatarPalette.hex(0xe5e5ea)
      }
    } else {
      image.isHidden = true
      image.image = nil
      initial.isHidden = false
      initial.text = project.initial
      initial.textColor = palette.foreground
      surface.backgroundColor = palette.background
    }
    border.isHidden = !increasedContrast
    border.strokeColor = palette.border.cgColor
    // Shadows read less on black, so dark mode deepens them.
    let depth = Float(style.shadow) * (dark ? 1.5 : 1)
    contactShadow.shadowOpacity = min(0.3 * depth, 1)
    ambientShadow.shadowOpacity = min(0.14 * depth, 1)
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let k = side / 20
    let radius = style.cornerRadius * k
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
    layer.rasterizationScale = scale
    surface.frame = bounds
    surface.layer.cornerRadius = radius
    let outline = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
    contactShadow.frame = bounds
    contactShadow.shadowPath = outline
    contactShadow.shadowOffset = CGSize(width: 0, height: 0.5 * k)
    contactShadow.shadowRadius = 0.5 * k
    ambientShadow.frame = bounds
    ambientShadow.shadowPath = outline
    ambientShadow.shadowOffset = CGSize(width: 0, height: 1.5 * k)
    ambientShadow.shadowRadius = 1.75 * k
    initial.font = DrawerListFonts.monospacedDigits(.systemFont(ofSize: (side * 0.55).rounded(), weight: .semibold))
    initial.frame = bounds
    let inset: CGFloat = icon.map { $0.backing == .fullBleed ? 0 : (side * 0.15).rounded() } ?? 0
    image.frame = bounds.insetBy(dx: inset, dy: inset)
    // Images carry their own detail, so they take a softer highlight.
    let highlight = UIAccessibility.isReduceTransparencyEnabled ? 0 : style.highlight * (icon == nil ? 1 : 0.6)
    lighting.frame = bounds
    lighting.contents = ProjectTileLighting.image(.init(
      side: side, radius: radius, scale: scale,
      highlight: highlight,
      edgeOpacity: increasedContrast ? 0 : style.edgeOpacity
    ))?.cgImage
    let width = border.lineWidth
    border.frame = bounds
    border.path = UIBezierPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2), cornerRadius: max(radius - width / 2, 0)).cgPath
    CATransaction.commit()
  }

  func prepareForReuse() {
    guard let loader else { return }
    loader.cancel()
    self.loader = nil
    // A load cut short: the next row may be the same project, so forget it
    // and its request so it loads (or finds the cache) again instead of
    // keeping the fallback.
    guard icon == nil else { return }
    request = nil
    project = nil
  }
}

/// Each project's icon request, kept while its icon source and server stay
/// the same. A request's cache key hashes the whole icon URL, which for a
/// discovered icon is a data URI of up to 64 KB, so a cell recycled for
/// another project during a fling reuses it rather than hashing again.
enum DrawerProjectIconRequests {
  private static var byProject: [String: ProjectIconRequest] = [:]
  #if DEBUG
  /// Requests made (and keys hashed), for `DrawerPerfGateTests`.
  static var made = 0
  #endif

  static func request(for project: OpenCodeProject, on server: OpenCodeServer) -> ProjectIconRequest? {
    guard let source = project.avatarSource else { return nil }
    if let known = byProject[project.id], known.source == source, known.server == server { return known }
    guard let request = project.iconRequest(on: server) else { return nil }
    #if DEBUG
    made += 1
    #endif
    // One entry per project; a server with hundreds more starts over.
    if byProject.count >= 512 { byProject.removeAll() }
    byProject[project.id] = request
    return request
  }
}

/// The project tile's light, drawn once per size and look: white over the
/// palette, so every tile shares it.
enum ProjectTileLighting {
  struct Key: Hashable {
    var side: CGFloat
    var radius: CGFloat
    var scale: CGFloat
    var highlight: Double
    var edgeOpacity: Double
  }

  private static var cache: [Key: UIImage] = [:]

  static func image(_ key: Key) -> UIImage? {
    guard key.side > 0, key.highlight > 0 || key.edgeOpacity > 0 else { return nil }
    if let image = cache[key] { return image }
    if cache.count > 32 { cache.removeAll() }
    let side = key.side
    let rect = CGRect(x: 0, y: 0, width: side, height: side)
    let format = UIGraphicsImageRendererFormat()
    format.scale = key.scale
    format.opaque = false
    let white = { (alpha: Double) in CGColor(srgbRed: 1, green: 1, blue: 1, alpha: max(alpha, 0)) }
    let space = CGColorSpace(name: CGColorSpace.sRGB)
    let image = UIGraphicsImageRenderer(bounds: rect, format: format).image { context in
      let cg = context.cgContext
      cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: key.radius).cgPath)
      cg.clip()
      // A specular spot centred just above the top edge, wider than tall.
      let h = key.highlight
      if h > 0, let gradient = CGGradient(colorsSpace: space, colors: [white(h), white(h * 0.42), white(0)] as CFArray, locations: [0, 0.42, 0.72]) {
        let rx = side * 1.3
        let ry = side * 0.75
        cg.saveGState()
        cg.translateBy(x: side / 2, y: -0.12 * side)
        cg.scaleBy(x: 1, y: ry / rx)
        cg.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: rx, options: [])
        cg.restoreGState()
      }
      // A 0.5 pt inner edge, bright at the top and fading 85% toward the bottom.
      let a = key.edgeOpacity
      if a > 0, let gradient = CGGradient(colorsSpace: space, colors: [white(a), white(a * 0.15)] as CFArray, locations: [0, 1]) {
        let width: CGFloat = 0.5
        cg.saveGState()
        cg.addPath(UIBezierPath(roundedRect: rect.insetBy(dx: width / 2, dy: width / 2), cornerRadius: max(key.radius - width / 2, 0)).cgPath)
        cg.setLineWidth(width)
        cg.replacePathWithStrokedPath()
        cg.clip()
        cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
        cg.restoreGState()
      }
    }
    cache[key] = image
    return image
  }
}

/// A session row's title: one line that, when it doesn't fit, keeps its own
/// start in view whatever the layout direction (an English title in a
/// right-to-left layout still shows its first words) and fades out over its
/// last `fade` points instead of an ellipsis (a mask, so it works on any
/// highlight, the selected row's included). The card-edge fade during the
/// time reveal is the whole row's (`DrawerListSessionCell`). Under Reduce
/// Motion the reveal cross-fades the title into the session's time instead.
final class DrawerListTitleView: UIView {
  private let revealHost = UIView()
  private let clip = UIView()
  private let label = UILabel()
  private let overflowMask = CAGradientLayer()
  private let reducedTime = UILabel()

  private var text = ""
  private var fade: CGFloat = 20
  private var reducedMotion = false
  private var revealProgress: CGFloat = 0
  private var naturalWidth: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    addSubview(revealHost)
    revealHost.addSubview(clip)
    clip.clipsToBounds = true
    clip.addSubview(label)
    label.numberOfLines = 1
    label.lineBreakMode = .byClipping
    overflowMask.startPoint = CGPoint(x: 0, y: 0.5)
    overflowMask.endPoint = CGPoint(x: 1, y: 0.5)
    reducedTime.numberOfLines = 1
    reducedTime.textColor = .secondaryLabel
    reducedTime.alpha = 0
    addSubview(reducedTime)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  var lineHeight: CGFloat { ceil(label.font?.lineHeight ?? 22) }

  func configure(text: String, font: UIFont, color: UIColor, fade: CGFloat, time: String, reducedMotion: Bool) {
    if label.text != text || label.font != font {
      label.text = text
      label.font = font
      naturalWidth = ceil(label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).width)
      setNeedsLayout()
    }
    self.text = text
    label.textColor = color
    if self.fade != fade { self.fade = fade; setNeedsLayout() }
    self.reducedMotion = reducedMotion
    let timeFont = DrawerListFonts.monospacedDigits(DrawerListFonts.font(.footnote, weight: .regular, traits: traitCollection))
    if reducedTime.text != time || reducedTime.font != timeFont {
      reducedTime.text = time
      reducedTime.font = timeFont
      setNeedsLayout()
    }
  }

  /// The direction of the title's first strongly directional character:
  /// Hebrew, Arabic and the other right-to-left scripts, or any other letter.
  /// Nil for a title with neither (digits, symbols).
  nonisolated static func writingDirection(of title: String) -> LayoutDirection? {
    for scalar in title.unicodeScalars {
      switch scalar.value {
      case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
        return .rightToLeft
      default:
        if scalar.properties.isAlphabetic { return .leftToRight }
      }
    }
    return nil
  }

  func applyReveal(progress: CGFloat) {
    revealProgress = reducedMotion ? progress : 0
    revealHost.alpha = 1 - revealProgress
    reducedTime.alpha = revealProgress
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    revealHost.frame = bounds
    clip.frame = bounds
    let width = bounds.width
    let layoutRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
    let titleRTL: Bool = switch Self.writingDirection(of: text) {
    case .rightToLeft: true
    case .leftToRight: false
    default: layoutRTL
    }
    let overflows = naturalWidth > width + 0.5
    let height = lineHeight
    let y = (bounds.height - height) / 2
    if overflows {
      // Keeps its own start in view, whatever the layout direction.
      label.frame = CGRect(x: titleRTL ? width - naturalWidth : 0, y: y, width: naturalWidth, height: height)
      overflowMask.frame = clip.bounds
      let stop = NSNumber(value: Double(max(0, min(1, fade / max(width, 1)))))
      if titleRTL {
        overflowMask.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor]
        overflowMask.locations = [0, stop, 1]
      } else {
        overflowMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        overflowMask.locations = [0, NSNumber(value: 1 - stop.doubleValue), 1]
      }
      clip.layer.mask = overflowMask
    } else {
      // Fits: plain text on the layout's leading edge.
      label.frame = CGRect(x: layoutRTL ? width - naturalWidth : 0, y: y, width: naturalWidth, height: height)
      clip.layer.mask = nil
    }
    let timeSize = reducedTime.sizeThatFits(bounds.size)
    reducedTime.frame = CGRect(
      x: layoutRTL ? width - timeSize.width : 0, y: (bounds.height - timeSize.height) / 2,
      width: timeSize.width, height: timeSize.height
    )
    CATransaction.commit()
  }
}
