import SwiftUI
import UIKit

@MainActor
final class ComposerFocusRestore {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var task: Task<Void, Never>?

  func schedule(after delay: Duration, _ restore: @escaping @MainActor () -> Void) {
    cancel()
    task = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.task = nil
      restore()
    }
  }

  func cancel() {
    task?.cancel()
    task = nil
  }
}

struct ProgressiveBlur: UIViewRepresentable {
  enum Profile: Equatable {
    case edge(VerticalEdge)
    case band(ClosedRange<Double>)
  }

  var profile: Profile
  var radius: CGFloat

  init(edge: VerticalEdge, radius: CGFloat) {
    self.profile = .edge(edge)
    self.radius = radius
  }

  init(band: ClosedRange<Double>, radius: CGFloat) {
    self.profile = .band(band)
    self.radius = radius
  }

  func makeUIView(context: Context) -> VariableBlurView { VariableBlurView() }

  func updateUIView(_ view: VariableBlurView, context: Context) {
    view.update(radius: radius, strengths: Self.strengths(profile))
  }

  static func strengths(_ profile: Profile, samples: Int = 32) -> [Double] {
    let smooth = { (x: Double) in let t = min(max(x, 0), 1); return t * t * (3 - 2 * t) }
    return (0...samples).map { i in
      let t = Double(i) / Double(samples)
      switch profile {
      case .edge(.top): return smooth(1 - t)
      case .edge(.bottom): return smooth(t)
      case let .band(peak):
        if t < peak.lowerBound { return smooth(t / max(peak.lowerBound, 0.001)) }
        if t > peak.upperBound { return smooth((1 - t) / max(1 - peak.upperBound, 0.001)) }
        return 1
      }
    }
  }
}

nonisolated struct LevelArc: Shape {
  var fill: Double
  var span: Double

  static let trackOpacity = 0.28

  static func pose(index: Int, count: Int) -> (fill: Double, lit: Double) {
    let levels = max(count - 1, 1)
    guard index > 0 else { return (Double(levels + 1) / Double(2 * levels), 0.45) }
    return (Double(min(index, levels)) / Double(levels), 1)
  }

  static func stroke(for size: CGFloat, needle: Bool) -> CGFloat {
    LevelScrubberTunables.arcStroke.value * size / 20 * (needle ? 0.7 : 1)
  }

  static func center(in rect: CGRect) -> CGPoint {
    CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.55)
  }

  static func radius(in rect: CGRect) -> CGFloat { min(rect.width, rect.height) * 0.37 }

  static func start(span: Double) -> Double { 90 + (360 - span) / 2 }

  func path(in rect: CGRect) -> Path {
    var path = Path()
    let clamped = min(max(fill, 0), 1)
    guard clamped > 0.001 else { return path }
    let start = Self.start(span: span)
    path.addArc(center: Self.center(in: rect), radius: Self.radius(in: rect), startAngle: .degrees(start), endAngle: .degrees(start + span * clamped), clockwise: false)
    return path
  }
}

nonisolated enum ModelListDetent: Equatable {
  case medium, large

  struct Drag: Equatable {
    var start: CGFloat
    var translation: CGFloat
  }

  static func drag(_ drag: Drag?, drawnReach: CGFloat, translation: CGFloat) -> Drag {
    Drag(start: drag?.start ?? drawnReach, translation: translation)
  }

  static func settle(_ drag: Drag, predictedTranslation: CGFloat?, rests: Rests) -> ModelListDetent? {
    rest(projected: drag.start - (predictedTranslation ?? drag.translation), rests: rests)
  }

  var accessibilityValue: String { self == .large ? "Full" : "Half" }

  func adjusted(_ direction: AccessibilityAdjustmentDirection) -> ModelListDetent {
    direction == .increment ? .large : direction == .decrement ? .medium : self
  }

  struct Rests: Equatable {
    var large: CGFloat
    var medium: CGFloat {
      min(large, max(ModelPickerTunables.mediumMinimum.value, (large * ModelPickerTunables.mediumFraction.value).rounded()))
    }

    func extent(_ detent: ModelListDetent) -> CGFloat {
      detent == .large ? large : medium
    }
  }

  static func reach(resting: CGFloat, drag: CGFloat, full: CGFloat) -> CGFloat {
    let raw = resting - drag
    guard raw > full else { return max(raw, 0) }
    let over = raw - full
    return full + ModelPickerTunables.rubberMax.value * (1 - 1 / (over / max(ModelPickerTunables.rubberSoftness.value, 1) + 1))
  }

  static func rest(projected: CGFloat, rests: Rests) -> ModelListDetent? {
    if projected < rests.medium * ModelPickerTunables.closeBelow.value { return nil }
    return abs(projected - rests.large) < abs(projected - rests.medium) ? .large : .medium
  }
}

nonisolated enum LevelScrubberTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Level"]

  static let arcStroke = Tunable<CGFloat>("composer.level.arcStroke", "Arc stroke (pt at 20 pt)", default: 2.45, in: 1...4, step: 0.05)
  static let arcSpan = Tunable<CGFloat>("composer.level.arcSpan", "Arc span (°)", default: 240, in: 180...320, step: 5)

  static func register(in store: TuningStore = .shared) {
    store.register(arcStroke, arcSpan)
  }

  static func unregister(in store: TuningStore = .shared) {
    store.unregister(prefix: "composer.level.")
  }
}
