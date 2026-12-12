import SwiftUI

/// What sits behind the session header. Legibility comes from our own
/// background-coloured wash (and optional material) under the controls, which
/// renders the same on every OS. The blur is UIKit's soft scroll-edge effect
/// on iOS 27, with its pocket sized to the header we measure; iOS 26 doesn't
/// size the effect from that pocket and leaves the title unblurred, so there
/// the app draws its own progressive blur with a `variableBlur` filter.
///
/// Distances are points relative to the header's bottom edge (the controls
/// row, 52 pt below the safe area at the default text size; it grows with
/// Dynamic Type). Negative is above it.
nonisolated struct SessionHeaderStyle: Equatable, Codable, Sendable {
  enum Curve: String, Codable, Sendable {
    case linear, smoothstep
  }

  enum Blur: String, Codable, Sendable, CaseIterable {
    case ultraThin, thin, regular
  }

  struct Appearance: Equatable, Codable, Sendable {
    /// The wash's opacity down to `fadeStart`.
    var opacity: Double = 0
    /// Where the wash and blur begin to ease out.
    var fadeStart: CGFloat = 0
    /// Where they reach zero.
    var fadeEnd: CGFloat = 0
    var curve: Curve = .smoothstep
    /// A material under the wash, masked like it.
    var blur: Blur?
    /// Scroll distance over which the backdrop appears, so a transcript at
    /// rest isn't washed. 0 shows it at once.
    var fadeIn: CGFloat = 24
  }

  /// How far UIKit's top-edge pocket reaches past the header; nil turns the
  /// system edge effect off.
  var pocketExtension: CGFloat?
  /// The system's hard edge, which draws a dividing line.
  var hairline = false
  var light = Appearance()
  var dark = Appearance()

  /// The header's height at the default text size: 8 pt above a 44 pt row.
  static let defaultHeaderHeight: CGFloat = 52

  /// The soft edge over the header, nothing else.
  static let shipped = SessionHeaderStyle(pocketExtension: 0)

  /// What differs between phones.
  struct Environment: Equatable, Sendable {
    /// Chooses the blur (system edge from iOS 27, the app's before).
    var osVersion = "27.0"
    /// Developer Mode's Force App Blur: the iOS 26 blur on any OS.
    var forceAppBlur = false
    var reduceTransparency = false
    var increaseContrast = false
    var isDark = false
    /// For Diagnostics, like `osVersion`; text size reaches the result
    /// through `headerHeight`.
    var sizeCategory = "large"
    /// The header as laid out, below the safe area.
    var headerHeight = SessionHeaderStyle.defaultHeaderHeight
  }

  /// Where the transcript's first row rests: `TranscriptMetrics.headerBand`,
  /// or 8 pt (`TranscriptMetrics.clustered`) below a taller header.
  static let minimumContentTop: CGFloat = 60
  static let restingGap: CGFloat = 8

  /// iOS 27 sizes the soft edge from the element container and safe area we
  /// give it; iOS 26 doesn't, so it gets the app's blur.
  static func usesAppBlur(osVersion: String, forced: Bool) -> Bool {
    forced || (Int(osVersion.split(separator: ".").first ?? "") ?? 0) < 27
  }

  /// The backdrop and edge to draw. Distances are below the safe area.
  struct Resolved: Equatable, Sendable {
    struct SystemEdge: Equatable, Sendable {
      var pocket: CGFloat
      var isHard: Bool
    }

    /// The app's progressive blur: full down to `fadeStart`, gone at
    /// `fadeEnd`, shown as content scrolls `fadeIn` under the header.
    struct AppBlur: Equatable, Sendable {
      var fadeStart: CGFloat
      var fadeEnd: CGFloat
      var fadeIn: CGFloat = 24
      var radius: CGFloat = 8
    }

    enum Blur: Equatable, Sendable {
      case none
      case system(SystemEdge)
      case app(AppBlur)
    }

    /// What the transcript needs: where content rests, the system edge, and
    /// how far a scroll reveals the backdrop.
    struct TranscriptTop: Equatable, Sendable {
      var contentTop: CGFloat = SessionHeaderStyle.minimumContentTop
      var systemEdge: SystemEdge?
      var revealDistance: CGFloat = 0
      /// The header's own height below the safe area: content scrolled
      /// under it gives up the accessibility hit test there.
      var header: CGFloat = 0
    }

    var blur: Blur
    var backdrop: Appearance?
    var contentTop: CGFloat
    var header: CGFloat = 0

    var systemEdge: SystemEdge? {
      if case let .system(edge) = blur { edge } else { nil }
    }

    var appBlur: AppBlur? {
      if case let .app(blur) = blur { blur } else { nil }
    }

    var transcriptTop: TranscriptTop {
      TranscriptTop(
        contentTop: contentTop,
        systemEdge: systemEdge,
        revealDistance: max(backdrop?.fadeIn ?? 0, appBlur?.fadeIn ?? 0),
        header: header
      )
    }
  }

  /// Every phone gets the same structure. The OS picks only where the blur
  /// comes from: the same pocket, as the system edge or the app's blur.
  /// Reduce Transparency trades both for an opaque fade under the header;
  /// Increase Contrast makes the wash opaque through the header. Text size
  /// reaches the result only through the measured height.
  func resolved(for environment: Environment) -> Resolved {
    let header = max(environment.headerHeight, 0)
    let contentTop = max(Self.minimumContentTop, header + Self.restingGap)
    if environment.reduceTransparency {
      // Always shown, and ending where content rests, so nothing moves under
      // a translucent band.
      let solid = Appearance(opacity: 1, fadeStart: header, fadeEnd: contentTop, fadeIn: 0)
      return Resolved(blur: .none, backdrop: solid, contentTop: contentTop, header: header)
    }
    let blur: Resolved.Blur
    if let pocketExtension {
      let pocket = max(header + pocketExtension, 0)
      blur = Self.usesAppBlur(osVersion: environment.osVersion, forced: environment.forceAppBlur)
        ? .app(Resolved.AppBlur(fadeStart: max(pocket - 12, 0), fadeEnd: pocket + 16))
        : .system(Resolved.SystemEdge(pocket: pocket, isHard: hairline))
    } else {
      blur = .none
    }
    var backdrop = environment.isDark ? dark : light
    backdrop.fadeStart += header
    backdrop.fadeEnd += header
    if environment.increaseContrast {
      backdrop.opacity = max(backdrop.opacity, 0.9)
      backdrop.fadeStart = max(backdrop.fadeStart, header)
      backdrop.fadeEnd = max(backdrop.fadeEnd, header + 24)
    }
    let draws = backdrop.fadeEnd > 0 && (backdrop.opacity > 0 || backdrop.blur != nil)
    return Resolved(blur: blur, backdrop: draws ? backdrop : nil, contentTop: contentTop, header: header)
  }
}

extension SessionHeaderStyle.Appearance {
  /// 1 down to `fadeStart`, easing to 0 at `fadeEnd`.
  func strength(at y: CGFloat) -> Double {
    guard y > fadeStart else { return 1 }
    guard fadeEnd > fadeStart, y < fadeEnd else { return 0 }
    let t = Double((y - fadeStart) / (fadeEnd - fadeStart))
    switch curve {
    case .linear: return 1 - t
    case .smoothstep: return 1 - t * t * (3 - 2 * t)
    }
  }

  /// Gradient stops over a band from the top of the screen to `fadeEnd`
  /// below the safe area.
  func stops(safeTop: CGFloat, color: Color, opacity: Double) -> [Gradient.Stop] {
    let height = safeTop + fadeEnd
    guard height > 0 else { return [] }
    let start = safeTop + min(max(fadeStart, -safeTop), fadeEnd)
    let samples = (0...8).map { start + (height - start) * CGFloat($0) / 8 }
    return ([0] + samples).map { y in
      Gradient.Stop(color: color.opacity(opacity * strength(at: y - safeTop)), location: y / height)
    }
  }

  /// How much of the backdrop shows once content has scrolled `distance`
  /// under the header.
  func revealed(scrolled distance: CGFloat) -> Double {
    guard fadeIn > 0 else { return 1 }
    return Double(min(max(distance / fadeIn, 0), 1))
  }
}

extension SessionHeaderStyle.Blur {
  var material: Material {
    switch self {
    case .ultraThin: .ultraThinMaterial
    case .thin: .thinMaterial
    case .regular: .regularMaterial
    }
  }
}

nonisolated enum HeaderBlurMode: String, TunableChoice {
  case systemEdge, customBlur, off
}

nonisolated enum HeaderTextStyle: String, TunableChoice {
  case headline, body, callout, subheadline, footnote, caption, caption2

  var font: Font {
    switch self {
    case .headline: .headline
    case .body: .body
    case .callout: .callout
    case .subheadline: .subheadline
    case .footnote: .footnote
    case .caption: .caption
    case .caption2: .caption2
    }
  }
}

/// The session header's top progressive blur, wash, and layout (Developer Mode → Tuning Panel).
nonisolated enum HeaderBlurTunables {
  typealias Mode = HeaderBlurMode

  static let mode = Tunable<HeaderBlurMode>("session.header.mode", "Header blur mode", default: .systemEdge)
  static let radius = Tunable<CGFloat>("session.header.blurRadius", "Header blur radius", default: 4.5, in: 0...24, step: 0.5)
  static let fadeStart = Tunable<CGFloat>("session.header.fadeStart", "Header blur full-strength depth", default: -20, in: -20...80, step: 1)
  static let fadeEnd = Tunable<CGFloat>("session.header.fadeEnd", "Header blur fade-out end", default: 64, in: 0...120, step: 1)
  static let washOpacity = Tunable<CGFloat>("session.header.washOpacity", "Header wash opacity", default: 0, in: 0...1, step: 0.02)
  static let pocketExtension = Tunable<CGFloat>("session.header.pocketExtension", "System edge pocket extension", default: 0, in: -20...64, step: 1)
  static let titleInset = Tunable<CGFloat>("session.header.titleInset", "Title capsule inset", default: 18, in: 10...32, step: 1)
  static let buttonSize = Tunable<CGFloat>("session.header.buttonSize", "Header button size", default: 44, in: 44...56, step: 1)
  static let titleFont = Tunable<HeaderTextStyle>("session.header.titleFont", "Title text", default: .subheadline)
  static let projectFont = Tunable<HeaderTextStyle>("session.header.projectFont", "Project text", default: .footnote)

  /// Presets A, C, D, F, and G from `prototypes/header-blur`, pickable
  /// alongside the individual knobs.
  static let styles = TuningPresets("session.headerStyle", "Header Style", resetting: [radius.descriptor], [
    TuningPreset("A · Current"),
    TuningPreset(
      "C · Fade Only",
      mode.preset(.off), fadeStart.preset(32), fadeEnd.preset(90), washOpacity.preset(1)
    ),
    TuningPreset(
      "D · Heavy",
      fadeStart.preset(14), fadeEnd.preset(108), washOpacity.preset(0.9), pocketExtension.preset(62)
    ),
    TuningPreset(
      "F · Recommended",
      fadeStart.preset(31), fadeEnd.preset(88), washOpacity.preset(0.96), pocketExtension.preset(42)
    ),
    TuningPreset(
      "G · Codex",
      fadeStart.preset(34), fadeEnd.preset(88), washOpacity.preset(0.92), pocketExtension.preset(36)
    ),
  ])

  static let cardPresets: [TuningPresets] = [
    TuningPresets("session.header.blur.presets", "Header Blur", resetting: [mode.descriptor, radius.descriptor, fadeStart.descriptor, fadeEnd.descriptor, washOpacity.descriptor, pocketExtension.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Soft", mode.preset(.customBlur), radius.preset(6), fadeStart.preset(-8), fadeEnd.preset(80), washOpacity.preset(0.08), pocketExtension.preset(8)),
      TuningPreset("Crisp", mode.preset(.customBlur), radius.preset(3), fadeStart.preset(-16), fadeEnd.preset(48), washOpacity.preset(0.12)),
      TuningPreset("Sheltered", radius.preset(8), fadeStart.preset(0), fadeEnd.preset(88), washOpacity.preset(0.3), pocketExtension.preset(12)),
    ]),
    TuningPresets("session.header.layout.presets", "Header", resetting: [titleInset.descriptor, buttonSize.descriptor, titleFont.descriptor, projectFont.descriptor], [
      TuningPreset("Native"),
      TuningPreset("Tight", titleInset.preset(14), titleFont.preset(.footnote), projectFont.preset(.caption)),
      TuningPreset("Airy", titleInset.preset(22), buttonSize.preset(48), titleFont.preset(.body), projectFont.preset(.footnote)),
    ]),
  ]

  static func register(in store: TuningStore = .shared) {
    store.register(mode)
    store.register(radius, fadeStart, fadeEnd, washOpacity, pocketExtension)
    store.register(styles)
    if store.isEnabled { for presets in cardPresets { store.register(presets) } }
    store.register(titleInset, buttonSize)
    store.register(titleFont, projectFont)
  }

  /// Resolves the shipped header style with the live (or baked) tuning knobs.
  /// Choosing `customBlur` or adjusting any custom blur knob (`radius`, or
  /// `fadeStart`/`fadeEnd` when no wash or pocket is active) switches to
  /// `SessionHeaderAppBlur` (`VariableBlurView`) so the blur radius and fade
  /// stops can be dialed smoothly even on iOS 27.
  static func resolved(
    for environment: SessionHeaderStyle.Environment,
    in store: TuningStore = .shared
  ) -> SessionHeaderStyle.Resolved {
    if let lab = store.labHeaderStyle { return lab.resolved(for: environment) }
    let mode = store.value(of: mode)
    let radius = store.value(of: radius)
    let fadeStart = store.value(of: fadeStart)
    let fadeEnd = store.value(of: fadeEnd)
    let washOpacity = store.value(of: washOpacity)
    let pocketExtension = store.value(of: pocketExtension)

    var base = SessionHeaderStyle.shipped
    base.pocketExtension = mode == .off ? nil : pocketExtension
    let resolved = base.resolved(for: environment)
    guard !environment.reduceTransparency else { return resolved }

    let header = max(environment.headerHeight, 0)
    let extra = max(header - SessionHeaderStyle.defaultHeaderHeight, 0)
    let start = fadeStart + extra
    let end = max(start, fadeEnd + extra)

    let overrides = store.overrides
    let radiusAdjusted = (store.isEnabled && overrides[Self.radius.key] != nil) || radius != Self.radius.defaultValue
    let fadeAdjusted = (store.isEnabled && (overrides[Self.fadeStart.key] != nil || overrides[Self.fadeEnd.key] != nil))
      || fadeStart != Self.fadeStart.defaultValue
      || fadeEnd != Self.fadeEnd.defaultValue
    let customKnobAdjusted = radiusAdjusted || (washOpacity == 0 && pocketExtension == 0 && fadeAdjusted)

    let blur: SessionHeaderStyle.Resolved.Blur
    switch mode {
    case .off:
      blur = .none
    case .customBlur:
      blur = radius > 0 && end >= 0 ? .app(.init(fadeStart: start, fadeEnd: end, radius: radius)) : .none
    case .systemEdge:
      if customKnobAdjusted {
        blur = radius > 0 && end >= 0 ? .app(.init(fadeStart: start, fadeEnd: end, radius: radius)) : .none
      } else {
        blur = resolved.blur
      }
    }

    var backdrop = resolved.backdrop
    if washOpacity > 0 {
      var wash = backdrop ?? SessionHeaderStyle.Appearance(opacity: Double(washOpacity), fadeStart: start, fadeEnd: end)
      wash.opacity = max(wash.opacity, Double(washOpacity))
      if backdrop == nil {
        wash.fadeStart = start
        wash.fadeEnd = end
      }
      if wash.fadeEnd > 0 { backdrop = wash }
    }

    return SessionHeaderStyle.Resolved(blur: blur, backdrop: backdrop, contentTop: resolved.contentTop, header: resolved.header)
  }

#if DEBUG
  static let labNotification = "ai.opencode.lab.header-style"
  private nonisolated(unsafe) static var isBridgeInstalled = false

  /// The lab posts a Darwin notification; the style itself is read from the
  /// lab's `/lab/header-style`, since notifications carry no payload.
  @MainActor
  static func installLabBridge() {
    guard !isBridgeInstalled, ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil else { return }
    isBridgeInstalled = true
    LabDarwinNotifications.observe([labNotification]) { _ in Task { await loadLabStyle() } }
    Task { await loadLabStyle() }
  }

  @MainActor
  private static func loadLabStyle() async {
    guard let address = ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"],
          let url = URL(string: address)?.appending(path: "lab/header-style"),
          let (data, response) = try? await URLSession.shared.data(from: url),
          (response as? HTTPURLResponse)?.statusCode == 200
    else { return }
    TuningStore.shared.setLabHeaderStyle(try? JSONDecoder().decode(SessionHeaderStyle.self, from: data))
  }
#endif
}

nonisolated extension SessionHeaderStyle {
  /// `-lab-force-app-blur`: the lab's way to Force App Blur without
  /// Developer Mode.
  static var labForcesAppBlur: Bool {
#if DEBUG
    ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil
      && ProcessInfo.processInfo.arguments.contains("-lab-force-app-blur")
#else
    false
#endif
  }
}
