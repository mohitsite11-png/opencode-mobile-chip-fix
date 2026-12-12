import SwiftUI
import UIKit

// MARK: - One Picker Tunables (t785)

/// Live-tunable layout metrics and options for One Picker (`modelPicker.one.*`).
/// Its timing is the shared motion roles' (`OnePickerTiming`).
/// Every declaration stays on one line so `bun scripts/tune.ts bake` can rewrite defaults.
nonisolated enum OnePickerTunables {
  static let compactHeight = Tunable<CGFloat>("modelPicker.one.compactHeight", "Compact height", default: 460, in: 320...640, step: 5)
  static let sideInset = Tunable<CGFloat>("modelPicker.one.sideInset", "Side inset", default: 8, in: 0...24, step: 1)
  static let bottomInset = Tunable<CGFloat>("modelPicker.one.bottomInset", "Bottom inset", default: 8, in: 0...24, step: 1)
  static let keyboardGap = Tunable<CGFloat>("modelPicker.one.keyboardGap", "Search keyboard gap", default: 6, in: 0...20, step: 1)
  static let topRadius = Tunable<CGFloat>("modelPicker.one.topRadius", "Top corners", default: 32, in: 16...48, step: 1)
  static let bottomRadius = Tunable<CGFloat>("modelPicker.one.bottomRadius", "Bottom corners", default: 46, in: 16...56, step: 1)
  static let rowHeight = Tunable<CGFloat>("modelPicker.one.rowHeight", "Row height", default: 50, in: 44...62, step: 1)
  static let recents = Tunable<CGFloat>("modelPicker.one.recents", "Recent rows", default: 3, in: 0...6, step: 1)
  static let levelAlpha = Tunable<CGFloat>("modelPicker.one.levelAlpha", "Level dimness", default: 0.50, in: 0.25...0.85, step: 0.01)
  static let edgeFade = Tunable<CGFloat>("modelPicker.one.edgeFade", "Scroll edge fade", default: 24, in: 0...40, step: 1)
  static let backdropDim = Tunable<CGFloat>("modelPicker.one.backdropDim", "Backdrop dim", default: 0, in: 0...0.45, step: 0.01)
  static let backdropBlur = Tunable<CGFloat>("modelPicker.one.backdropBlur", "Backdrop blur", default: 0, in: 0...20, step: 0.5)
  static let dragCloses = Tunable<CGFloat>("modelPicker.one.dragCloses", "Drag closes past", default: 88, in: 32...220, step: 4)
  static let throwCloses = Tunable<CGFloat>("modelPicker.one.throwCloses", "Throw closes at (pt/s)", default: 680, in: 200...2_400, step: 40)

  static let showsAllModels = Tunable<Bool>("modelPicker.one.showsAllModels", "Show providers below Recent", default: true)
  static let chipShowsLogo = Tunable<Bool>("modelPicker.one.chipShowsLogo", "Provider logo on chip", default: true)
  static let chipShowsArc = Tunable<Bool>("modelPicker.one.chipShowsArc", "Arc glyph on chip", default: false)
  static let rowShowsArc = Tunable<Bool>("modelPicker.one.rowShowsArc", "Arc glyph on rows", default: false)
  static let chipShowsLevelWord = Tunable<Bool>("modelPicker.one.chipShowsLevelWord", "Level word on chip", default: true)
  static let chipShowsChevron = Tunable<Bool>("modelPicker.one.chipShowsChevron", "Chevron on chip", default: false)

  static let presets = TuningPresets("modelPicker.one.presets", "One Picker", [
    TuningPreset("Native"),
    TuningPreset("Curated", showsAllModels.preset(false)),
  ])

  static func register(in store: TuningStore = .shared) {
    store.register(presets)
    store.register(
      compactHeight, sideInset, bottomInset, keyboardGap, topRadius, bottomRadius,
      rowHeight, recents, levelAlpha, edgeFade,
      backdropDim, backdropBlur, dragCloses, throwCloses
    )
    store.register(showsAllModels, chipShowsLogo, chipShowsArc, rowShowsArc, chipShowsLevelWord, chipShowsChevron)
  }

  static func unregister(in store: TuningStore = .shared) {
    store.unregister(prefix: "modelPicker.one.")
  }
}

/// One Picker's motion, on the shared roles (`docs/motion.md`): it grows out
/// of the chip on `Motion.panelOpen` and folds back on `Motion.panelClose`,
/// its bottom edge riding the keyboard (`Motion.keyboard` when UIKit's own
/// curve isn't there); a rest changes on `Motion.layout`, and a drag let go
/// settles on `Motion.release`.
nonisolated enum OnePickerTiming {
  /// Narrow to wide, the width gets there first: `panelOpen` quickened by
  /// `Motion.widthLead`.
  static var widthDuration: Double {
    Motion.panelOpen.curve().duration / Double(max(Motion.widthLead.value, 1))
  }
}

// MARK: - Provider Mark with Filled Fallback

/// Renders the real monochrome provider mark from `ProviderIcons.xcassets` when
/// available, or a crisp filled rounded-square monogram mark (knocked-out bold
/// initial) for unknown or custom local providers (R-110, t785).
struct OnePickerProviderMark: View {
  var providerID: String
  var canonical: String? = nil
  var size: CGFloat = 20

  private static let assetAliases: [String: String] = [
    "ollama": "ollama-cloud",
    "bedrock": "amazon-bedrock",
    "vertex": "google-vertex",
    "copilot": "github-copilot",
    "moonshot": "moonshotai",
    "zhipu": "zhipuai",
    "siliconflow": "siliconflow-cn",
    "minimax": "minimax-cn",
  ]

  /// Returns a real asset name from `ProviderIcons.xcassets`, or `nil` when the
  /// provider is unknown so callers render the filled fallback instead of the
  /// stroked `provider-synthetic` sparkles.
  nonisolated static func resolvedAssetName(providerID: String, canonical: String?) -> String? {
    let stripped = providerID.hasPrefix("console-") ? String(providerID.dropFirst(8)) : nil
    let rawCandidates = [providerID, canonical, stripped].compactMap(\.self)
    var expanded: [String] = []
    for item in rawCandidates {
      expanded.append(item)
      if let alias = assetAliases[item.lowercased()] {
        expanded.append(alias)
      }
    }
    for candidate in expanded where candidate != "synthetic" {
      let asset = "provider-\(candidate)"
      if UIImage(named: asset) != nil {
        return asset
      }
    }
    return nil
  }

  /// Uppercase initial for the filled fallback mark.
  nonisolated static func fallbackInitial(providerID: String) -> String {
    let title = ModelProviderGroup.canonicalVendorTitle(for: providerID)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = title.first(where: { $0.isLetter || $0.isNumber }) else {
      return "M"
    }
    return String(first).uppercased()
  }

  /// Renders a template `UIImage` for UIKit cells: either the asset-catalog
  /// vector mark or a solid filled squircle with the initial knocked out.
  @MainActor
  static func templateImage(providerID: String, canonical: String?, size: CGFloat, displayScale: CGFloat) -> UIImage {
    let key = TemplateKey(providerID: providerID, canonical: canonical, size: size, displayScale: displayScale)
    return templateImages.image(for: key) {
      renderTemplateImage(providerID: providerID, canonical: canonical, size: size, displayScale: displayScale)
    }
  }

  private struct TemplateKey: Hashable {
    var providerID: String
    var canonical: String?
    var size: CGFloat
    var displayScale: CGFloat
  }

  @MainActor private static let templateImages = TemplateImageCache<TemplateKey>()

  @MainActor
  private static func renderTemplateImage(providerID: String, canonical: String?, size: CGFloat, displayScale: CGFloat) -> UIImage {
    if let asset = resolvedAssetName(providerID: providerID, canonical: canonical),
       let image = UIImage(named: asset) {
      return image.withRenderingMode(.alwaysTemplate)
    }
    let initial = fallbackInitial(providerID: providerID)
    let scale = max(displayScale, 2)
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = false
    let rect = CGRect(origin: .zero, size: CGSize(width: size, height: size))
    let insetRect = rect.insetBy(dx: size * 0.06, dy: size * 0.06)
    let radius = insetRect.width * 0.28
    return UIGraphicsImageRenderer(size: rect.size, format: format).image { ctx in
      UIColor.black.setFill()
      UIBezierPath(roundedRect: insetRect, cornerRadius: radius).fill()
      let font = UIFont.systemFont(ofSize: round(size * 0.56), weight: .bold)
      let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: UIColor.black,
      ]
      let text = initial as NSString
      let textSize = text.size(withAttributes: attributes)
      let origin = CGPoint(
        x: (rect.width - textSize.width) / 2,
        y: (rect.height - textSize.height) / 2
      )
      ctx.cgContext.setBlendMode(.clear)
      text.draw(at: origin, withAttributes: attributes)
    }
    .withRenderingMode(.alwaysTemplate)
  }

  @Environment(\.displayScale) private var displayScale

  var body: some View {
    if let asset = Self.resolvedAssetName(providerID: providerID, canonical: canonical) {
      Image(asset)
        .resizable()
        .renderingMode(.template)
        .scaledToFit()
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    } else {
      Image(uiImage: Self.templateImage(providerID: providerID, canonical: canonical, size: size, displayScale: displayScale))
        .resizable()
        .renderingMode(.template)
        .scaledToFit()
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
  }
}

// MARK: - Animated Filled-Arc Level Glyph (D-65)

/// Smoothly sweeps the 240° filled-arc level glyph when a model's thinking
/// level changes, or cross-fades in place under Reduce Motion.
struct AnimatedLevelArc: View {
  let scale: ModelLevelScale
  let level: String?
  var size: CGFloat = 15

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let count = max(scale.count, 1)
    let index = scale.index(of: level)
    let pose = LevelArc.pose(index: index, count: count)
    let span = Double(LevelScrubberTunables.arcSpan.value)
    let strokeWidth = LevelArc.stroke(for: size, needle: false)
    let trackAlpha = contrast == .increased ? min(LevelArc.trackOpacity * 1.7, 0.7) : LevelArc.trackOpacity

    SweepBody(
      fill: pose.fill,
      lit: min(pose.lit, 1),
      span: span,
      strokeWidth: strokeWidth,
      trackAlpha: trackAlpha,
      size: size
    )
    .animation(Motion.microIn.animation(reduceMotion: reduceMotion), value: pose.fill)
    .animation(Motion.microIn.animation(reduceMotion: reduceMotion), value: pose.lit)
    .accessibilityHidden(true)
  }

  private struct SweepBody: View, Animatable {
    var fill: Double
    var lit: Double
    let span: Double
    let strokeWidth: CGFloat
    let trackAlpha: Double
    let size: CGFloat

    var animatableData: AnimatablePair<Double, Double> {
      get { AnimatablePair(fill, lit) }
      set {
        fill = newValue.first
        lit = newValue.second
      }
    }

    var body: some View {
      let stroke = StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
      ZStack {
        LevelArc(fill: 1, span: span)
          .stroke(.primary, style: stroke)
          .opacity(trackAlpha)
        LevelArc(fill: fill, span: span)
          .stroke(.primary, style: stroke)
          .opacity(lit)
      }
      .frame(width: size, height: size)
    }
  }

  /// Renders a static template `UIImage` of the Filled Arc for UIKit buttons.
  @MainActor
  static func templateImage(
    scale: ModelLevelScale,
    level: String?,
    size: CGFloat,
    displayScale: CGFloat,
    increasedContrast: Bool
  ) -> UIImage {
    let key = TemplateKey(
      count: max(scale.count, 1),
      index: scale.index(of: level),
      span: Double(LevelScrubberTunables.arcSpan.value),
      strokeWidth: LevelArc.stroke(for: size, needle: false),
      size: size,
      displayScale: displayScale,
      increasedContrast: increasedContrast
    )
    return templateImages.image(for: key) { renderTemplateImage(key) }
  }

  private struct TemplateKey: Hashable {
    var count: Int
    var index: Int
    var span: Double
    var strokeWidth: CGFloat
    var size: CGFloat
    var displayScale: CGFloat
    var increasedContrast: Bool
  }

  @MainActor private static let templateImages = TemplateImageCache<TemplateKey>()

  @MainActor
  private static func renderTemplateImage(_ key: TemplateKey) -> UIImage {
    let (count, index, span, size) = (key.count, key.index, key.span, key.size)
    let (displayScale, increasedContrast) = (key.displayScale, key.increasedContrast)
    let pose = LevelArc.pose(index: index, count: count)
    let strokeWidth = key.strokeWidth
    let trackAlpha = increasedContrast ? min(LevelArc.trackOpacity * 1.7, 0.7) : LevelArc.trackOpacity
    let rect = CGRect(origin: .zero, size: CGSize(width: size, height: size))
    let center = LevelArc.center(in: rect)
    let radius = LevelArc.radius(in: rect)
    let startDeg = LevelArc.start(span: span)

    let format = UIGraphicsImageRendererFormat()
    format.scale = max(displayScale, 2)
    format.opaque = false
    return UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
      let trackPath = UIBezierPath(
        arcCenter: center,
        radius: radius,
        startAngle: CGFloat(startDeg * .pi / 180),
        endAngle: CGFloat((startDeg + span) * .pi / 180),
        clockwise: true
      )
      trackPath.lineWidth = strokeWidth
      trackPath.lineCapStyle = .round
      UIColor.black.withAlphaComponent(trackAlpha).setStroke()
      trackPath.stroke()

      let clamped = min(max(pose.fill, 0), 1)
      if clamped > 0.001 {
        let fillPath = UIBezierPath(
          arcCenter: center,
          radius: radius,
          startAngle: CGFloat(startDeg * .pi / 180),
          endAngle: CGFloat((startDeg + span * clamped) * .pi / 180),
          clockwise: true
        )
        fillPath.lineWidth = strokeWidth
        fillPath.lineCapStyle = .round
        let fillAlpha = index == 0 ? 0.80 : 1.0
        UIColor.black.withAlphaComponent(fillAlpha).setStroke()
        fillPath.stroke()
      }
    }
    .withRenderingMode(.alwaysTemplate)
  }
}

/// Rendered template images by their parameters, so configuring a row and its
/// level menu reuses glyphs instead of redrawing them. Bounded: a handful of
/// providers and level counts at one or two display scales.
@MainActor
final class TemplateImageCache<Key: Hashable> {
  private var images: [Key: UIImage] = [:]
  private let limit: Int

  init(limit: Int = 256) {
    self.limit = limit
  }

  func image(for key: Key, render: () -> UIImage) -> UIImage {
    if let image = images[key] { return image }
    if images.count >= limit { images.removeAll(keepingCapacity: true) }
    let image = render()
    images[key] = image
    return image
  }
}
