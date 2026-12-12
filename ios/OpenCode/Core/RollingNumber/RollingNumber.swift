import SwiftUI
import UIKit

/// Motion parameters for `RollingNumber` (Developer Mode → Tuning Panel → Numbers).
/// Defaults are D-50 option 3 ("Metal Reel + Vertical Smear"). A roll runs on
/// `Motion.layout`, its places `Motion.staggerStep` apart; only the reel's
/// look (its smear and edge fade) is its own.
nonisolated enum RollingNumberTunables {
  static let blurAmount = Tunable<Double>("numbers.blur", "Vertical smear", default: 1.0, in: 0...2.0, step: 0.05)
  static let edgeFade = Tunable<CGFloat>("numbers.edgeFade", "Reel edge fade", default: 0.18, in: 0...0.35, step: 0.01)

  /// The roll's spring (`Motion.layout`), for hosts that move a number's
  /// width or neighbours with its digits.
  static var duration: Tunable<Double> { Motion.layoutSpring.duration }
  static var bounce: Tunable<Double> { Motion.layoutSpring.bounce }
  static var stagger: Tunable<Double> { Motion.staggerStep }

  static func register(in store: TuningStore = .shared) {
    store.register(blurAmount)
    store.register(edgeFade)
  }

  static func style(in store: TuningStore = .shared) -> RollingNumberStyle {
    let blur = store.value(of: blurAmount)
    return RollingNumberStyle(
      duration: store.value(of: duration),
      bounce: store.value(of: bounce),
      motionBlur: blur > 0.01,
      blurAmount: blur,
      edgeFade: store.value(of: edgeFade),
      stagger: store.value(of: stagger)
    )
  }
}

/// The typography a `RollingNumber` resolves against Dynamic Type and Bold Text.
nonisolated struct RollingNumberFont: Hashable, Sendable {
  enum Sizing: Hashable, Sendable {
    case textStyle(UIFont.TextStyle)
    case fixed(CGFloat, relativeTo: UIFont.TextStyle = .body)
  }

  var sizing: Sizing
  var weight: UIFont.Weight = .regular
  var design: UIFontDescriptor.SystemDesign = .default
  var monospacedDigits = true

  static func textStyle(
    _ style: UIFont.TextStyle,
    weight: UIFont.Weight? = nil,
    design: UIFontDescriptor.SystemDesign = .default,
    monospacedDigits: Bool = true
  ) -> Self {
    Self(
      sizing: .textStyle(style),
      weight: weight ?? (style == .headline ? .semibold : .regular),
      design: design,
      monospacedDigits: monospacedDigits
    )
  }

  static func system(
    size: CGFloat,
    weight: UIFont.Weight = .regular,
    design: UIFontDescriptor.SystemDesign = .default,
    relativeTo textStyle: UIFont.TextStyle = .body,
    monospacedDigits: Bool = true
  ) -> Self {
    Self(sizing: .fixed(size, relativeTo: textStyle), weight: weight, design: design, monospacedDigits: monospacedDigits)
  }

  func uiFont(
    dynamicTypeSize: DynamicTypeSize = .large,
    legibilityWeight: LegibilityWeight? = nil
  ) -> UIFont {
    let traits = UITraitCollection { mutable in
      mutable.preferredContentSizeCategory = UIContentSizeCategory(dynamicTypeSize)
      mutable.legibilityWeight = legibilityWeight == .bold ? .bold : .regular
    }
    let pointSize: CGFloat
    switch sizing {
    case let .textStyle(style):
      pointSize = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
    case let .fixed(size, style):
      pointSize = UIFontMetrics(forTextStyle: style).scaledValue(for: size, compatibleWith: traits)
    }
    let effectiveWeight = legibilityWeight == .bold ? Self.bolder(weight) : weight
    let base = UIFont.systemFont(ofSize: pointSize, weight: effectiveWeight)
    var descriptor = base.fontDescriptor.withDesign(design) ?? base.fontDescriptor
    if monospacedDigits {
      descriptor = descriptor.addingAttributes([
        .featureSettings: [
          [
            UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
            UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
          ],
        ],
      ])
    }
    return UIFont(descriptor: descriptor, size: pointSize)
  }

  private static func bolder(_ weight: UIFont.Weight) -> UIFont.Weight {
    switch weight {
    case .ultraLight: .light
    case .thin: .regular
    case .light: .medium
    case .regular: .semibold
    case .medium: .bold
    case .semibold: .heavy
    default: .black
    }
  }
}

/// Motion parameters for `RollingNumber`.
nonisolated struct RollingNumberStyle: Hashable, Sendable {
  /// Perceptual duration of a roll in seconds (`stiffness = (2π / d)^2`).
  var duration: Double = Motion.layoutSpring.duration.defaultValue
  /// 0 is critically damped; positive values (`<= 0.3`) allow a subtle overshoot.
  var bounce: Double = Motion.layoutSpring.bounce.defaultValue
  /// Smear fast-moving reels vertically.
  var motionBlur = true
  /// Multiplier on the vertical blur kernel at peak speed (`24 rows/s`).
  var blurAmount: Double = RollingNumberTunables.blurAmount.defaultValue
  /// Top and bottom edge alpha fade as a fraction of line height.
  var edgeFade: CGFloat = RollingNumberTunables.edgeFade.defaultValue
  /// Cascade delay in seconds between newly added digit places, keyed from the right.
  var stagger: Double = Motion.staggerStep.defaultValue
  /// Keypad mode: typing or deleting a trailing digit (`12 → 120`) keeps leading digits in place.
  var preservesTypedPrefix = false
}

extension EnvironmentValues {
  /// Marks an invisible layout-measurement copy (such as `BackgroundWorkCapsuleSpace`)
  /// so it sizes to the final string without running a duplicate `TimelineView` or shader.
  @Entry var isRollingNumberSizingOnly = false
}

/// A number whose digits roll on independent per-place critically damped springs with
/// 1D vertical Metal motion blur (`ShaderLibrary.rollingBlur`, D-50 option 3).
struct RollingNumber: View {
  let text: String
  var font: RollingNumberFont = .textStyle(.subheadline, weight: .medium, monospacedDigits: true)
  var style: RollingNumberStyle?
  var alignment: HorizontalAlignment = .leading
  var accessibilityOverride: String?

  @State private var model = RollingNumberModel()
  @State private var settles = 0
  @Environment(\.isRollingNumberSizingOnly) private var isSizingOnly
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.legibilityWeight) private var legibilityWeight
  @Environment(\.displayScale) private var displayScale
  @Environment(\.layoutDirection) private var layoutDirection
  @Environment(\.locale) private var locale
  @Environment(\.scenePhase) private var scenePhase

  init(
    text: String,
    numericValue _: Double? = nil,
    font: RollingNumberFont = .textStyle(.subheadline, weight: .medium, monospacedDigits: true),
    style: RollingNumberStyle? = nil,
    alignment: HorizontalAlignment = .leading,
    accessibilityLabel: String? = nil
  ) {
    self.text = text
    self.font = font
    self.style = style
    self.alignment = alignment
    self.accessibilityOverride = accessibilityLabel
  }

  init(
    _ value: Int,
    font: RollingNumberFont = .textStyle(.subheadline, weight: .medium, monospacedDigits: true),
    style: RollingNumberStyle? = nil,
    alignment: HorizontalAlignment = .leading,
    accessibilityLabel: String? = nil
  ) {
    self.init(
      text: value.formatted(),
      font: font,
      style: style,
      alignment: alignment,
      accessibilityLabel: accessibilityLabel
    )
  }

  var body: some View {
    let _ = RollingNumberTunables.register()
    let resolvedStyle = style ?? RollingNumberTunables.style()
    let uiFont = font.uiFont(dynamicTypeSize: dynamicTypeSize, legibilityWeight: legibilityWeight)
    let swiftUIFont = Font(uiFont)
    let metrics = RollingNumberMetrics.shared(for: uiFont)
    let targetWidth = RollingNumberModel.targetWidth(of: text, metrics: metrics, locale: locale, scale: displayScale)
    let canRoll = !isSizingOnly
      && !reduceMotion
      && scenePhase == .active
      && layoutDirection == .leftToRight
      && RollingNumberModel.isRollable(text)
      && resolvedStyle.duration > 0
    let _ = model.sync(
      to: text,
      locale: locale,
      animated: canRoll,
      style: resolvedStyle,
      settles: settles
    )

    Group {
      if !canRoll {
        Text(verbatim: text)
          .font(swiftUIFont)
          .contentTransition(.opacity)
          .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
      } else {
        ViewThatFits(in: .horizontal) {
          rollingCanvas(
            swiftUIFont: swiftUIFont,
            metrics: metrics,
            targetWidth: targetWidth,
            resolvedStyle: resolvedStyle
          )
          .fixedSize()
          Text(verbatim: text)
            .font(swiftUIFont)
            .contentTransition(.opacity)
        }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isStaticText)
    .accessibilityLabel(accessibilityOverride ?? text)
  }

  private func rollingCanvas(
    swiftUIFont: Font,
    metrics: RollingNumberMetrics,
    targetWidth: CGFloat,
    resolvedStyle: RollingNumberStyle
  ) -> some View {
    let overlayAlignment: Alignment = switch alignment {
    case .trailing: .trailing
    case .center: .center
    default: .leading
    }
    return Color.clear
      .frame(width: max(targetWidth, 1), height: metrics.lineHeight)
      .overlay(alignment: overlayAlignment) {
        TimelineView(.animation(paused: !model.isMoving)) { timeline in
          let frame = model.frame(
            at: timeline.date,
            metrics: metrics,
            style: resolvedStyle,
            targetWidth: targetWidth,
            alignment: alignment
          )
          let canvasWidth = max(frame.width, targetWidth, 1)
          let activeFade = frame.isSettled ? 0 : min(0.45, max(0, resolvedStyle.edgeFade))
          Canvas { context, _ in
            draw(frame, font: swiftUIFont, metrics: metrics, in: &context)
          }
          .frame(width: canvasWidth, height: metrics.lineHeight)
          .layerEffect(
            ShaderLibrary.rollingBlur(.floatArray(frame.blurBands)),
            maxSampleOffset: CGSize(width: 0, height: metrics.lineHeight * 0.18),
            isEnabled: resolvedStyle.motionBlur && !frame.blurBands.isEmpty
          )
          .mask(edgeFade(activeFade))
          .onChange(of: frame.isSettled) { _, settled in
            if settled { settles &+= 1 }
          }
        }
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
      }
      .alignmentGuide(.firstTextBaseline) { _ in metrics.ascender }
  }

  private func edgeFade(_ fade: CGFloat) -> some View {
    LinearGradient(
      stops: [
        .init(color: .clear, location: 0),
        .init(color: .black, location: fade),
        .init(color: .black, location: 1 - fade),
        .init(color: .clear, location: 1),
      ],
      startPoint: .top,
      endPoint: .bottom
    )
  }

  private func draw(
    _ frame: RollingNumberFrame,
    font: Font,
    metrics: RollingNumberMetrics,
    in context: inout GraphicsContext
  ) {
    let height = metrics.lineHeight
    var resolved: [Character: GraphicsContext.ResolvedText] = [:]
    func glyph(_ character: Character) -> GraphicsContext.ResolvedText {
      if let cached = resolved[character] { return cached }
      let item = context.resolve(Text(String(character)).font(font).foregroundStyle(.foreground))
      resolved[character] = item
      return item
    }
    for slot in frame.slots {
      var layer = context
      layer.opacity = slot.opacity
      if slot.blur > 0.3 {
        layer.addFilter(.blur(radius: slot.blur))
      }
      switch slot.content {
      case let .reel(position):
        let base = Int(floor(position))
        for k in (base - 1) ... (base + 2) {
          let y = (Double(k) - position) * height + slot.rise * height
          guard y > -height, y < height else { continue }
          layer.draw(
            glyph(rollingDigitCharacter(k)),
            at: CGPoint(x: slot.x + slot.width / 2, y: y + height / 2),
            anchor: .center
          )
        }
      case let .symbol(from, to, progress):
        if let from, progress < 1 {
          var old = layer
          old.opacity *= 1 - progress
          let outScale = 1 + 0.04 * progress
          old.translateBy(x: slot.x + slot.width / 2, y: height / 2)
          old.scaleBy(x: outScale, y: outScale)
          old.draw(glyph(from), at: .zero, anchor: .center)
        }
        if let to {
          var new = layer
          new.opacity *= progress
          let inScale = 0.96 + 0.04 * progress + 0.03 * sin(progress * .pi)
          new.translateBy(x: slot.x + slot.width / 2, y: height / 2)
          new.scaleBy(x: inScale, y: inScale)
          new.draw(glyph(to), at: .zero, anchor: .center)
        }
      }
    }
  }
}

// MARK: - Font Metrics

final class RollingNumberMetrics {
  let lineHeight: CGFloat
  let ascender: CGFloat
  private let font: UIFont
  private var advances: [Character: CGFloat] = [:]

  private struct CacheKey: Hashable {
    var fontName: String
    var pointSize: CGFloat
    var traits: UIFontDescriptor.SymbolicTraits.RawValue
    var monospaced: Bool
  }

  private static var cache: [CacheKey: RollingNumberMetrics] = [:]

  static func shared(for font: UIFont) -> RollingNumberMetrics {
    let w0 = (String("0") as NSString).size(withAttributes: [.font: font]).width
    let w1 = (String("1") as NSString).size(withAttributes: [.font: font]).width
    let key = CacheKey(
      fontName: font.fontName,
      pointSize: (font.pointSize * 100).rounded() / 100,
      traits: font.fontDescriptor.symbolicTraits.rawValue,
      monospaced: abs(w0 - w1) < 0.05
    )
    if let existing = cache[key] { return existing }
    let created = RollingNumberMetrics(font)
    if cache.count >= 64, let first = cache.keys.first {
      cache.removeValue(forKey: first)
    }
    cache[key] = created
    return created
  }

  private init(_ font: UIFont) {
    self.font = font
    self.ascender = ceil(font.ascender)
    self.lineHeight = max(1, ceil(font.ascender - font.descender))
  }

  func advance(_ character: Character) -> CGFloat {
    if let width = advances[character] { return width }
    let width = (String(character) as NSString).size(withAttributes: [.font: font]).width
    advances[character] = width
    return width
  }

  /// Proportional digits interpolate width between adjacent wheel faces; monospaced digits stay constant.
  func advance(reel position: Double) -> CGFloat {
    let low = Int(floor(position))
    let t = position - Double(low)
    let a = advance(rollingDigitCharacter(low))
    let b = advance(rollingDigitCharacter(low + 1))
    return a + (b - a) * t
  }
}

// MARK: - Frame & Spring Model

struct RollingNumberFrame {
  struct Slot {
    enum Content {
      case reel(position: Double)
      case symbol(from: Character?, to: Character?, progress: Double)
    }
    var x: CGFloat
    var width: CGFloat
    var opacity: Double
    var rise: Double
    var blur: CGFloat
    var velocity: Double
    var content: Content
  }

  var slots: [Slot]
  var width: CGFloat
  /// `(x0, x1, radius)` triples for `ShaderLibrary.rollingBlur`.
  var blurBands: [Float]
  var isSettled: Bool
}

final class RollingNumberModel {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// Stable identity per token across one or more numeric runs in the string.
  enum Key: Hashable, Comparable {
    case prefix(run: Int, offset: Int)
    /// Integer digit place within `run`, `0 = ones`, `1 = tens`, `2 = hundreds`.
    case integer(run: Int, place: Int)
    /// Locale grouping separator immediately left of `place` (e.g. `,` before `place = 3` in `1,000`).
    case group(run: Int, place: Int)
    case point(run: Int)
    case fraction(run: Int, offset: Int)
    case suffix(offset: Int)

    private var sortTuple: (Int, Int, Int, Int) {
      switch self {
      case let .prefix(run, offset): (run, 0, offset, 0)
      case let .integer(run, place): (run, 1, -place, 1)
      case let .group(run, place): (run, 1, -place, 2)
      case let .point(run): (run, 2, 0, 0)
      case let .fraction(run, offset): (run, 3, offset, 0)
      case let .suffix(offset): (Int.max, 0, offset, 0)
      }
    }

    static func < (lhs: Key, rhs: Key) -> Bool {
      lhs.sortTuple < rhs.sortTuple
    }
  }

  struct Spring {
    var value: Double
    var velocity: Double = 0
    var target: Double

    var isSettled: Bool {
      abs(value - target) < 0.0005 && abs(velocity) < 0.005
    }

    mutating func step(_ dt: Double, stiffness: Double, damping: Double) {
      let acceleration = -stiffness * (value - target) - damping * velocity
      velocity += acceleration * dt
      value += velocity * dt
    }
  }

  struct Slot {
    var key: Key
    var isDigit: Bool
    var reel = Spring(value: 0, target: 0)
    var from: Character?
    var to: Character?
    var fade = Spring(value: 1, target: 1)
    var presence = Spring(value: 1, target: 1)
    var delay: Double = 0
    var removing = false
  }

  private(set) var slots: [Slot] = []
  private var lastStep: Date?
  private var stiffness = 0.0
  private var damping = 0.0
  private(set) var isMoving = false
  private(set) var shownText: String?

  /// Intrinsic width of `text` at rest so the outer SwiftUI layout frame adopts target width once per update.
  /// Rounded up to the pixel grid, as SwiftUI sizes `Text`: a fractional width loses its last
  /// fraction of a pixel when the layout snaps the frame, and `ViewThatFits` then falls back to
  /// the plain text in a proposal just short of it, which truncates (“2 queu…”, OC-355).
  static func targetWidth(of text: String, metrics: RollingNumberMetrics, locale: Locale = .current, scale: CGFloat = 1) -> CGFloat {
    let parsed = parse(text, locale: locale)
    let width = parsed.tokens.reduce(0) { $0 + metrics.advance($1.1) }
    let pixels = max(scale, 1)
    return ceil(width * pixels - 0.001) / pixels
  }

  /// Rolling supports standard ASCII Latin digits `0–9` without RTL bidi markers.
  nonisolated static func isRollable(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    for scalar in text.unicodeScalars {
      // RTL Hebrew/Arabic and bidi isolate/override ranges stay intact static text.
      if (0x0590...0x08FF).contains(scalar.value)
        || (0x200E...0x200F).contains(scalar.value)
        || (0x202A...0x202E).contains(scalar.value)
        || (0x2066...0x2069).contains(scalar.value)
        || (0xFB1D...0xFEFF).contains(scalar.value)
      {
        return false
      }
      // Non-ASCII decimal digits (e.g. Eastern Arabic `٠-٩`) render as static localized text.
      if CharacterSet.decimalDigits.contains(scalar), !(0x30...0x39).contains(scalar.value) {
        return false
      }
    }
    return text.contains(where: \.isASCIIWholeNumber)
  }

  func sync(
    to text: String,
    locale: Locale = .current,
    animated: Bool,
    style: RollingNumberStyle,
    settles _: Int
  ) {
    guard text != shownText || (!animated && isMoving) else { return }
    retarget(to: text, locale: locale, at: .now, animated: animated, style: style)
  }

  func retarget(
    to text: String,
    locale: Locale = .current,
    at date: Date,
    animated: Bool,
    style: RollingNumberStyle
  ) {
    let d = max(style.duration, 0.05)
    stiffness = pow(2 * .pi / d, 2)
    damping = 4 * .pi * (1 - min(max(style.bounce, 0), 0.9)) / d

    let parsed = Self.parse(text, locale: locale)
    defer { shownText = text }
    guard animated, let previous = shownText else {
      slots = parsed.tokens.map { key, character in
        var slot = Slot(key: key, isDigit: character.isASCIIWholeNumber)
        if let digit = character.asciiDigitValue {
          slot.reel = Spring(value: Double(digit), target: Double(digit))
        }
        slot.from = character
        slot.to = character
        return slot
      }
      isMoving = false
      lastStep = nil
      return
    }
    if previous == text { return }

    // Optional keypad-append preservation (`12 → 120` when typing digits onto the right).
    if style.preservesTypedPrefix,
       Self.isWhole(previous), Self.isWhole(text), previous.count != text.count,
       text.hasPrefix(previous) || previous.hasPrefix(text)
    {
      let shift = text.count - previous.count
      for i in slots.indices {
        if case let .integer(run, place) = slots[i].key {
          slots[i].key = .integer(run: run, place: place + shift)
        }
      }
    }

    let previousParsed = Self.parse(previous, locale: locale)
    var existing: [Key: Slot] = [:]
    for slot in slots {
      existing[slot.key] = slot
    }
    var next: [Slot] = []
    var arrivals: [Key] = []

    for (key, character) in parsed.tokens {
      let runIndex = Self.runIndex(of: key)
      let goingUp: Bool = {
        let prevMag = runIndex.flatMap { r in previousParsed.magnitudes.indices.contains(r) ? previousParsed.magnitudes[r] : nil } ?? 0
        let nextMag = runIndex.flatMap { r in parsed.magnitudes.indices.contains(r) ? parsed.magnitudes[r] : nil } ?? 0
        return nextMag >= prevMag
      }()

      if var slot = existing[key], slot.isDigit == character.isASCIIWholeNumber {
        slot.removing = false
        slot.presence.target = 1
        if let digit = character.asciiDigitValue {
          slot.reel.target = Self.unwrap(Double(digit), near: slot.reel.value, up: goingUp)
        } else if slot.to != character {
          slot.from = slot.fade.value > 0.5 ? slot.to : slot.from
          slot.to = character
          slot.fade = Spring(value: 0, target: 1)
        }
        next.append(slot)
      } else {
        var slot = Slot(key: key, isDigit: character.isASCIIWholeNumber)
        if let digit = character.asciiDigitValue {
          slot.reel = Spring(value: Double(digit), target: Double(digit))
        }
        slot.to = character
        slot.fade = Spring(value: 0, target: 1)
        slot.presence = Spring(value: 0, target: 1)
        next.append(slot)
        arrivals.append(key)
      }
    }

    for slot in slots where !next.contains(where: { $0.key == slot.key }) {
      var leaving = slot
      leaving.removing = true
      leaving.presence.target = 0
      next.append(leaving)
    }
    next.sort { $0.key < $1.key }

    // Right-to-left stagger across changing and newly inserted places within each run.
    // Digits already in flight (mid-roll interruption) keep `delay = 0` so they never pause.
    let arrivalSet = Set(arrivals)
    var rankByRun: [Int: Int] = [:]
    for i in next.indices.reversed() {
      next[i].delay = 0
      let slot = next[i]
      guard !slot.removing else { continue }
      let shouldStagger = arrivalSet.contains(slot.key)
        || (slot.isDigit && abs(slot.reel.target - slot.reel.value) > 0.001 && abs(slot.reel.velocity) < 0.01)
      guard shouldStagger else { continue }
      let run = Self.runIndex(of: slot.key) ?? -1
      let rank = rankByRun[run, default: 0]
      rankByRun[run] = rank + 1
      next[i].delay = min(style.duration * 0.30, Double(rank) * style.stagger)
    }
    slots = next
    isMoving = true
    lastStep = date
  }

  func frame(
    at date: Date,
    metrics: RollingNumberMetrics,
    style: RollingNumberStyle,
    targetWidth: CGFloat? = nil,
    alignment: HorizontalAlignment = .leading
  ) -> RollingNumberFrame {
    step(to: date)
    var x: CGFloat = 0
    var out: [RollingNumberFrame.Slot] = []
    var blurBands: [Float] = []
    var settled = true

    for slot in slots {
      let presence = min(max(slot.presence.value, 0), 1)
      if !(slot.delay <= 0 && slot.reel.isSettled && slot.fade.isSettled && slot.presence.isSettled) {
        settled = false
      }
      let full: CGFloat
      let content: RollingNumberFrame.Slot.Content
      if slot.isDigit {
        full = metrics.advance(reel: slot.reel.value)
        content = .reel(position: slot.reel.value)
      } else {
        let a = slot.from.map(metrics.advance) ?? 0
        let b = slot.to.map(metrics.advance) ?? 0
        let t = min(max(slot.fade.value, 0), 1)
        full = a + (b - a) * t
        content = .symbol(from: slot.from, to: slot.to, progress: t)
      }
      let width = full * presence
      // Fresh grouping separators hold slightly longer (20%) so a comma doesn't appear before its leading digit rises.
      let isGroup: Bool = {
        if case .group = slot.key { return true }
        return false
      }()
      let hold = isGroup ? 0.20 : 0.14
      let shown = slot.removing
        ? max(0, presence - 0.45) / 0.55
        : max(0, presence - hold) / (1 - hold)
      let rise = slot.removing ? (1 - presence) * 0.28 : (slot.isDigit ? (1 - shown) * 0.24 : 0)
      let blur = style.motionBlur ? (1 - shown) * metrics.lineHeight * 0.09 : 0
      let speed = slot.isDigit ? abs(slot.reel.velocity) : 0
      out.append(
        .init(
          x: x,
          width: width,
          opacity: shown,
          rise: rise,
          blur: blur,
          velocity: speed,
          content: content
        )
      )
      if style.motionBlur, slot.isDigit {
        // Smear envelope from 4 to 24 rows/s (matching `@kitlangton/rolling-number`'s `blurEnvelope`).
        let amount = min(max((speed - 4) / 20, 0), 1)
        if amount > 0.02 {
          let radius = Float(amount * Double(metrics.lineHeight) * 0.12 * style.blurAmount)
          blurBands.append(contentsOf: [Float(x), Float(x + width), radius])
        }
      }
      x += width
    }

    let canvasWidth = max(x, targetWidth ?? x, 1)
    let xOffset: CGFloat = switch alignment {
    case .trailing: canvasWidth - x
    case .center: (canvasWidth - x) / 2
    default: 0
    }
    if abs(xOffset) > 0.001 {
      for i in out.indices {
        out[i].x += xOffset
      }
      let dx = Float(xOffset)
      for i in stride(from: 0, to: blurBands.count, by: 3) {
        blurBands[i] += dx
        blurBands[i + 1] += dx
      }
    }

    if settled {
      slots.removeAll(where: \.removing)
      for i in slots.indices {
        let digit = Double(rollingWrappedDigit(Int(slots[i].reel.target.rounded())))
        slots[i].reel = Spring(value: digit, target: digit)
        slots[i].from = slots[i].to
      }
      isMoving = false
    }
    return RollingNumberFrame(
      slots: out,
      width: x,
      blurBands: blurBands,
      isSettled: settled
    )
  }

  private func step(to date: Date) {
    guard isMoving, let last = lastStep else {
      lastStep = date
      return
    }
    let rawElapsed = min(max(0, date.timeIntervalSince(last)), 1.0 / 20.0)
    var elapsed = AnimationTimeScale.shared.scaledDelta(rawElapsed)
    lastStep = date
    let dt = 1.0 / 240.0
    while elapsed > 0 {
      let h = min(dt, elapsed)
      elapsed -= h
      for i in slots.indices {
        if slots[i].delay > 0 {
          slots[i].delay = max(0, slots[i].delay - h)
        } else {
          slots[i].reel.step(h, stiffness: stiffness, damping: damping)
          slots[i].fade.step(h, stiffness: stiffness * 1.6, damping: 2 * sqrt(stiffness * 1.6))
          slots[i].presence.step(h, stiffness: stiffness, damping: 2 * sqrt(stiffness))
        }
      }
    }
  }

  /// Unwraps `digit` (`0...9`) relative to `value`: rolls in the number's direction of change
  /// when at most 5 faces away, otherwise takes the shorter direction so `15 → 8` never passes `0`.
  nonisolated static func unwrap(_ digit: Double, near value: Double, up: Bool) -> Double {
    if abs(value.rounded() - value) < 0.0001, rollingWrappedDigit(Int(value.rounded())) == Int(digit) {
      return value.rounded()
    }
    let base = floor(value / 10) * 10
    var above = base + digit
    while above < value - 0.0001 { above += 10 }
    if above - value >= 10 { above -= 10 }
    let below = above - 10
    let preferred = up ? above : below
    let other = up ? below : above
    return abs(preferred - value) <= 5
      ? preferred
      : (abs(other - value) < abs(preferred - value) ? other : preferred)
  }

  private nonisolated static func isWhole(_ text: String) -> Bool {
    !text.isEmpty && text.allSatisfy(\.isASCIIWholeNumber)
  }

  private nonisolated static func runIndex(of key: Key) -> Int? {
    switch key {
    case let .integer(run, _), let .group(run, _), let .point(run), let .fraction(run, _):
      run
    case .prefix, .suffix:
      nil
    }
  }

  /// Parses one or more numeric runs in `text` (e.g. `"1,234.56"`, `"64%"`, `"1 subagent · 2 shells"`),
  /// keying integer places from the right of each run and grouping separators by the place they precede.
  nonisolated static func parse(
    _ text: String,
    locale: Locale = .current
  ) -> (tokens: [(Key, Character)], magnitudes: [Double]) {
    let chars = Array(text)
    let decimalChar = locale.decimalSeparator?.first ?? "."
    let groupChar = locale.groupingSeparator?.first ?? ","

    func isGrouping(_ index: Int) -> Bool {
      let c = chars[index]
      guard c != decimalChar else { return false }
      guard c == groupChar || c == "," || c == "\u{00A0}" || c == "\u{202F}" || c == "'" || c == "\u{2019}" else {
        return false
      }
      guard index > 0, index + 1 < chars.count else { return false }
      return chars[index - 1].isASCIIWholeNumber && chars[index + 1].isASCIIWholeNumber
    }

    func isDecimal(_ index: Int) -> Bool {
      let c = chars[index]
      guard c == decimalChar || (c == "." && groupChar != ".") else { return false }
      guard index > 0, index + 1 < chars.count else { return false }
      return chars[index - 1].isASCIIWholeNumber && chars[index + 1].isASCIIWholeNumber
    }

    var result: [(Key, Character)] = []
    var magnitudes: [Double] = []
    var index = 0
    var run = 0

    while index < chars.count {
      // Non-numeric span before the next numeric run (or trailing suffix).
      if !chars[index].isASCIIWholeNumber {
        let start = index
        while index < chars.count, !chars[index].isASCIIWholeNumber {
          index += 1
        }
        let hasMoreDigits = index < chars.count
        for (offset, c) in chars[start..<index].enumerated() {
          if hasMoreDigits {
            result.append((.prefix(run: run, offset: offset), c))
          } else {
            result.append((.suffix(offset: offset), c))
          }
        }
        continue
      }

      // Numeric run: integer digits (+ grouping separators), optional decimal point + fraction digits.
      let runStart = index
      var decimalIndex: Int?
      while index < chars.count {
        if chars[index].isASCIIWholeNumber {
          index += 1
        } else if decimalIndex == nil && isGrouping(index) {
          index += 1
        } else if decimalIndex == nil && isDecimal(index) {
          decimalIndex = index
          index += 1
        } else {
          break
        }
      }
      let runEnd = index
      let intEnd = decimalIndex ?? runEnd
      let intSlice = chars[runStart..<intEnd]
      var remainingDigits = intSlice.filter(\.isASCIIWholeNumber).count
      var cleanNumber = ""

      for c in intSlice {
        if c.isASCIIWholeNumber {
          remainingDigits -= 1
          result.append((.integer(run: run, place: remainingDigits), c))
          cleanNumber.append(c)
        } else {
          // Grouping separator sits immediately left of `remainingDigits`.
          result.append((.group(run: run, place: remainingDigits), c))
        }
      }

      if let dec = decimalIndex {
        result.append((.point(run: run), chars[dec]))
        cleanNumber.append(".")
        for (offset, c) in chars[(dec + 1)..<runEnd].enumerated() {
          result.append((.fraction(run: run, offset: offset), c))
          cleanNumber.append(c)
        }
      }

      var magnitude = Double(cleanNumber) ?? 0
      if runStart > 0, chars[runStart - 1] == "-" || chars[runStart - 1] == "\u{2212}" {
        magnitude = -magnitude
      }
      magnitudes.append(magnitude)
      run += 1
    }

    return (result, magnitudes)
  }
}

// MARK: - Character Helpers

private extension Character {
  nonisolated var isASCIIWholeNumber: Bool {
    asciiDigitValue != nil
  }

  nonisolated var asciiDigitValue: Int? {
    guard let ascii = asciiValue, (48...57).contains(ascii) else { return nil }
    return Int(ascii - 48)
  }
}

nonisolated func rollingWrappedDigit(_ face: Int) -> Int {
  ((face % 10) + 10) % 10
}

nonisolated func rollingDigitCharacter(_ face: Int) -> Character {
  Character(UnicodeScalar(48 + rollingWrappedDigit(face))!)
}
