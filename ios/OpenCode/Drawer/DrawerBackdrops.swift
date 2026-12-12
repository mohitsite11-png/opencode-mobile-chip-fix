import SwiftUI
import UIKit

#if DEBUG
@MainActor
enum DrawerPerfProbe {
  static var isEnabled = false
  static var homeBodyEvaluations = 0
  static var drawerBodyEvaluations = 0
  /// Session cells configured (`DrawerListSessionCell.configure`).
  static var rowBodyEvaluations = 0
  static var headerBackdropEvaluations = 0

  static func reset() {
    homeBodyEvaluations = 0
    drawerBodyEvaluations = 0
    rowBodyEvaluations = 0
    headerBackdropEvaluations = 0
  }
}
#endif

/// How far the drawer's list has scrolled beneath its title, clamped to the
/// header edge fade range. Only `DrawerHeaderBackdrop` reads it, so scrolling
/// the list never invalidates `HomeView`, `SessionDrawerContainer`, or the
/// drawer's `List` and rows.
@MainActor @Observable
final class DrawerHeaderScrollState {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var scrolledUnderHeader: CGFloat = 0

  var edgeOpacity: Double {
    Double(min(max(scrolledUnderHeader, 0) / max(DrawerTunables.fade.value, 1), 1))
  }

  func update(_ scrolled: CGFloat) {
    let clamped = min(max(scrolled, 0), max(DrawerTunables.fade.value, 1))
    guard abs(clamped - scrolledUnderHeader) >= 0.25 || (clamped == 0 && scrolledUnderHeader != 0) else { return }
    scrolledUnderHeader = clamped
  }
}

/// Behind the drawer's title and search, which rows scroll on beneath: a
/// progressive blur (full through the header, gone a little below it, like
/// the system's soft edge) under a wash of the drawer's colour that keeps
/// the title readable. Reduce Transparency and Increase Contrast get the
/// drawer's colour, opaque. Never takes touches or reaches VoiceOver.
struct DrawerHeaderBackdrop: View {
  let opaque: Bool
  /// The status bar's height: the wash is solid there.
  let safeTop: CGFloat
  /// 0…1, how far rows have scrolled beneath the title.
  var revealed: Double = 1
  var scrollState: DrawerHeaderScrollState? = nil

  var body: some View {
    #if DEBUG
    let _ = { if DrawerPerfProbe.isEnabled { DrawerPerfProbe.headerBackdropEvaluations += 1 } }()
    #endif
    GeometryReader { proxy in
      let header = proxy.size.height
      // How far below the header the edge runs out.
      let height = max(header + DrawerTunables.fade.value, 1)
      let background = Color(.systemBackground)
      let safeStop = min(safeTop / height, 0.5)
      let washStop = min(max(header * DrawerTunables.washStop.value / height, safeStop), 1)
      let curve = DrawerTunables.blurCurve.value
      let effectiveRevealed = scrollState?.edgeOpacity ?? revealed
      let clampedReveal = min(max(effectiveRevealed, 0), 1)
      if opaque {
        background
          .frame(height: header)
          .opacity(clampedReveal)
      } else {
        ZStack(alignment: .top) {
          DrawerEdgeBlur(
            fadeStart: header / height, height: height,
            radius: DrawerTunables.blurRadius.value * CGFloat(clampedReveal), curve: curve
          )
          LinearGradient(
            stops: Self.stops(
              background: background,
              safeStop: safeStop,
              washStop: washStop,
              washOpacity: DrawerTunables.washOpacity.value,
              curve: curve
            ),
            startPoint: .top,
            endPoint: .bottom
          )
          .opacity(clampedReveal)
        }
        .frame(height: height)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  static func stops(
    background: Color,
    safeStop: CGFloat,
    washStop: CGFloat,
    washOpacity: Double,
    curve: DrawerEdgeCurve
  ) -> [Gradient.Stop] {
    var stops: [Gradient.Stop] = [
      .init(color: background, location: 0),
      .init(color: background, location: safeStop),
    ]
    let start = min(max(washStop, safeStop), 1)
    let span = max(1 - start, 0)
    guard span > 0.001 else {
      stops.append(.init(color: background.opacity(washOpacity), location: start))
      stops.append(.init(color: background.opacity(0), location: 1))
      return stops
    }
    for step in 0...8 {
      let t = CGFloat(step) / 8
      stops.append(.init(color: background.opacity(washOpacity * curve.falloff(t)), location: start + span * t))
    }
    return stops
  }
}

/// Behind New Session and Settings at the drawer's bottom: rows run on behind
/// the upper `controlsReach` of the glass buttons, then blur and fade into the
/// drawer's colour all the way through the bottom safe area to the screen's
/// bottom edge, so no row below the buttons or behind their lower edge stays
/// sharp. Tuned independently from the top edge (`drawer.edge.bottom.*`,
/// `controlsReach`, `bottomGap`, `bottomEdge`). Reduce Transparency, Increase
/// Contrast, and the Hard setting draw the band opaque. Never takes touches or
/// reaches VoiceOver.
struct DrawerFooterBackdrop: View {
  let opaque: Bool
  /// How far down from the buttons' top edge the bar starts (`drawerControlsReach`).
  let reach: CGFloat
  /// The home-indicator safe area at the very bottom of the screen.
  let insetBottom: CGFloat

  var body: some View {
    GeometryReader { proxy in
      let footer = proxy.size.height
      let bar = max(footer - reach, 1)
      let height = max(bar + DrawerTunables.bottomFade.value, 1)
      let background = Color(.systemBackground)
      let safeStop = min(insetBottom / height, 0.5)
      let washStop = min(max(bar * DrawerTunables.bottomWashStop.value / height, safeStop), 1)
      let curve = DrawerTunables.bottomBlurCurve.value
      if opaque {
        background
          .frame(height: bar)
          .frame(maxHeight: .infinity, alignment: .bottom)
      } else {
        ZStack(alignment: .bottom) {
          DrawerEdgeBlur(
            fadeStart: min( washStop, 0.85),
            height: height,
            radius: DrawerTunables.bottomBlurRadius.value,
            curve: curve,
            edge: .bottom
          )
          LinearGradient(
            stops: Self.stops(
              background: background,
              safeStop: safeStop,
              washStop: washStop,
              washOpacity: DrawerTunables.bottomWashOpacity.value,
              curve: curve
            ),
            startPoint: .top,
            endPoint: .bottom
          )
        }
        .frame(height: height)
        .frame(maxHeight: .infinity, alignment: .bottom)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  static func stops(
    background: Color,
    safeStop: CGFloat,
    washStop: CGFloat,
    washOpacity: Double,
    curve: DrawerEdgeCurve
  ) -> [Gradient.Stop] {
    let clampedSafe = min(max(safeStop, 0), 0.5)
    let clampedWash = min(max(washStop, clampedSafe), 1)
    let topFadeEnd = max(1 - clampedWash, 0)
    let solidStart = min(max(1 - clampedSafe, topFadeEnd), 1)
    var stops: [Gradient.Stop] = []

    if topFadeEnd > 0.001 {
      for step in 0...8 {
        let t = CGFloat(step) / 8
        stops.append(.init(color: background.opacity(washOpacity * curve.ease(t)), location: topFadeEnd * t))
      }
    } else {
      stops.append(.init(color: background.opacity(washOpacity), location: 0))
    }

    let midSpan = max(solidStart - topFadeEnd, 0)
    if midSpan > 0.001 {
      for step in 1...4 {
        let t = CGFloat(step) / 4
        let opacity = washOpacity + (1 - washOpacity) * curve.ease(t)
        stops.append(.init(color: background.opacity(opacity), location: topFadeEnd + midSpan * t))
      }
    }

    stops.append(.init(color: background, location: 1))
    return stops
  }
}

/// `VariableBlurView` at full strength over the outer `fadeStart` fraction of
/// its height (`edge`), easing to nothing at its inner end.
struct DrawerEdgeBlur: UIViewRepresentable {
  let fadeStart: CGFloat
  let height: CGFloat
  let radius: CGFloat
  let curve: DrawerEdgeCurve
  var edge: VerticalEdge = .top

  func makeUIView(context: Context) -> VariableBlurView { VariableBlurView() }

  func updateUIView(_ view: VariableBlurView, context: Context) {
    let strengths = Self.strengths(fadeStart: fadeStart, curve: curve, edge: edge)
    view.update(radius: height > 0 ? radius : 0, strengths: strengths)
  }

  static func strengths(
    fadeStart: CGFloat,
    curve: DrawerEdgeCurve,
    edge: VerticalEdge = .top,
    samples: Int = 32
  ) -> [Double] {
    guard samples > 0 else { return [] }
    return (0...samples).map { step -> Double in
      let position = CGFloat(step) / CGFloat(samples)
      let y = edge == .top ? position : 1 - position
      guard y > fadeStart else { return 1 }
      let t = min(max((y - fadeStart) / max(1 - fadeStart, 0.001), 0), 1)
      return curve.falloff(t)
    }
  }
}

nonisolated enum DrawerEdgeCurve: String, TunableChoice {
  case smoothstep, linear

  func ease(_ t: CGFloat) -> Double {
    switch self {
    case .smoothstep: Double(t * t * (3 - 2 * t))
    case .linear: Double(t)
    }
  }

  func falloff(_ t: CGFloat) -> Double {
    switch self {
    case .smoothstep: Double(1 - t * t * (3 - 2 * t))
    case .linear: Double(1 - t)
    }
  }
}

nonisolated enum DrawerEdgeStyle: String, TunableChoice {
  case soft, hard
}

nonisolated enum DrawerBottomEdgeMode: String, TunableChoice {
  case system, custom
}

/// The drawer's top and bottom edges (Developer Mode → Tuning Panel).
nonisolated extension DrawerTunables {
  static let fade = Tunable<CGFloat>("drawer.edge.fade", "Fade below the title", default: 19, in: 0...120, step: 1)
  static let blurRadius = Tunable<CGFloat>("drawer.edge.blurRadius", "Blur radius", default: 2.5, in: 0...40, step: 0.5)
  static let blurCurve = Tunable<DrawerEdgeCurve>("drawer.edge.blurCurve", "Blur falloff", default: .smoothstep)
  static let washOpacity = Tunable<Double>("drawer.edge.washOpacity", "Wash at the title", default: 0.7, in: 0...1, step: 0.01)
  static let washStop = Tunable<CGFloat>("drawer.edge.washStop", "Wash stop (× title)", default: 0.84, in: 0...1.5, step: 0.01)
  static let topGap = Tunable<CGFloat>("drawer.edge.topGap", "Room under the title", default: 4, in: 0...40, step: 1)
  static let bottomGap = Tunable<CGFloat>("drawer.edge.bottomGap", "Room above the controls", default: 12, in: 0...80, step: 1)
  static let bottomEdge = Tunable<DrawerEdgeStyle>("drawer.edge.bottomEdge", "Bottom edge", default: .soft)
  static let controlsReach = Tunable<CGFloat>("drawer.edge.controlsReach", "Rows under the buttons (× their height)", default: 0.5, in: 0...1, step: 0.05)
  static let bottomMode = Tunable<DrawerBottomEdgeMode>("drawer.edge.bottom.mode", "Bottom edge mode", default: .system)
  static let bottomFade = Tunable<CGFloat>("drawer.edge.bottom.fade", "Fade above the buttons", default: 14, in: 0...120, step: 1)
  static let bottomBlurRadius = Tunable<CGFloat>("drawer.edge.bottom.blurRadius", "Bottom blur radius", default: 2.5, in: 0...40, step: 0.5)
  static let bottomBlurCurve = Tunable<DrawerEdgeCurve>("drawer.edge.bottom.blurCurve", "Bottom blur falloff", default: .smoothstep)
  static let bottomWashOpacity = Tunable<Double>("drawer.edge.bottom.washOpacity", "Wash at the buttons", default: 0.75, in: 0...1, step: 0.01)
  static let bottomWashStop = Tunable<CGFloat>("drawer.edge.bottom.washStop", "Bottom wash stop (× bar)", default: 0.65, in: 0...1.5, step: 0.01)

  static let edgeCardPresets: [TuningPresets] = [
    TuningPresets("drawer.edge.top.presets", "Top Edge", resetting: [fade.descriptor, blurRadius.descriptor, blurCurve.descriptor, washOpacity.descriptor, washStop.descriptor, topGap.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Clear", fade.preset(12), blurRadius.preset(1.5), washOpacity.preset(0.45), washStop.preset(0.75)),
      TuningPreset("Soft", fade.preset(28), blurRadius.preset(4), washOpacity.preset(0.75), washStop.preset(0.9), topGap.preset(6)),
    ]),
    TuningPresets("drawer.edge.bottom.presets", "Bottom Edge", resetting: [bottomGap.descriptor, bottomEdge.descriptor, controlsReach.descriptor, bottomMode.descriptor, bottomFade.descriptor, bottomBlurRadius.descriptor, bottomBlurCurve.descriptor, bottomWashOpacity.descriptor, bottomWashStop.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Clear", bottomMode.preset(.custom), bottomGap.preset(8), controlsReach.preset(0.4), bottomFade.preset(12), bottomBlurRadius.preset(1.5), bottomWashOpacity.preset(0.55)),
      TuningPreset("Soft", bottomMode.preset(.custom), bottomGap.preset(14), bottomFade.preset(24), bottomBlurRadius.preset(4), bottomWashOpacity.preset(0.8), bottomWashStop.preset(0.8)),
    ]),
  ]

  static func register(in store: TuningStore = .shared) {
    // The spacing presets list every spacing knob, ahead of the rest.
    store.register(spacing)
    // Read only mid-settle: listed in the tuning panel before the drawer moves.
    store.register(recedeScale, dimDark, dimLight, dimPower)
    store.register(shortcutBlur, shortcutScale, shortcutCloseDelay)
    store.register(pinLiftScale, pinEdgeBand, pinEdgeSpeed)
    store.register(pinLiftShadow)
    store.register(pinLiftShadowY, pinLiftShadowRadius)
    store.register(projectIconSize, projectIconCornerRadius, projectIconGap)
    store.register(projectIconHighlight, projectIconEdgeOpacity, projectIconShadow)
    store.register(titleFade, statusGap, revealFadeRamp)
    if store.isEnabled { for presets in layoutCardPresets + edgeCardPresets { store.register(presets) } }
    registerEdges(in: store)
  }

  static func registerEdges(in store: TuningStore = .shared) {
    store.register(fade, blurRadius, washStop, topGap, bottomGap, controlsReach)
    store.register(washOpacity)
    store.register(blurCurve)
    store.register(bottomEdge)
    store.register(bottomMode)
    store.register(bottomFade, bottomBlurRadius, bottomWashStop)
    store.register(bottomWashOpacity)
    store.register(bottomBlurCurve)
  }
}
