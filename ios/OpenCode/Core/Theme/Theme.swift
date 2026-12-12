import ComposableArchitecture
import Foundation
import Sharing
import SwiftUI
import UIKit

/// The curated starter themes available in Settings → Appearance (D-90, Option 2).
/// `system` is the default and preserves today's exact dynamic iOS 26 palette.
nonisolated enum AppTheme: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
  case system
  case opencode = "oc-2"
  case tokyonight
  case catppuccin
  case dracula
  case rosepine
  case github

  var id: String { rawValue }

  var title: String {
    switch self {
    case .system: "System"
    case .opencode: "OpenCode"
    case .tokyonight: "Tokyo Night"
    case .catppuccin: "Catppuccin"
    case .dracula: "Dracula"
    case .rosepine: "Rosé Pine"
    case .github: "GitHub"
    }
  }
}

/// System / Light / Dark appearance override in Settings → Appearance.
nonisolated enum AppearanceColorScheme: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
  case system
  case light
  case dark

  var id: String { rawValue }

  var title: String {
    switch self {
    case .system: "System"
    case .light: "Light"
    case .dark: "Dark"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light: .light
    case .dark: .dark
    }
  }

  var uiInterfaceStyle: UIUserInterfaceStyle {
    switch self {
    case .system: .unspecified
    case .light: .light
    case .dark: .dark
    }
  }
}

extension SharedKey where Self == AppStorageKey<AppTheme>.Default {
  nonisolated static var appTheme: Self {
    Self[.appStorage("appearance-theme"), default: .system]
  }
}

extension SharedKey where Self == AppStorageKey<AppearanceColorScheme>.Default {
  nonisolated static var appearanceColorScheme: Self {
    Self[.appStorage("appearance-color-scheme"), default: .system]
  }
}

/// Pre-resolved sRGB colour components (`0...1`).
nonisolated struct ThemeRGBA: Equatable, Hashable, Sendable {
  var r: Double
  var g: Double
  var b: Double
  var a: Double = 1

  var uiColor: UIColor {
    UIColor(red: r, green: g, blue: b, alpha: a)
  }

  var color: Color {
    Color(red: r, green: g, blue: b, opacity: a)
  }

  /// Blends `self` over an opaque `background` using `self.a * opacity`.
  func composited(over background: ThemeRGBA, opacity: Double = 1) -> ThemeRGBA {
    let alpha = min(max(a * opacity, 0), 1)
    guard alpha < 0.9999 else { return ThemeRGBA(r: r, g: g, b: b, a: 1) }
    return ThemeRGBA(
      r: r * alpha + background.r * (1 - alpha),
      g: g * alpha + background.g * (1 - alpha),
      b: b * alpha + background.b * (1 - alpha),
      a: 1
    )
  }

  private static func linearize(_ channel: Double) -> Double {
    let c = min(max(channel, 0), 1)
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
  }

  /// WCAG 2.1 relative luminance (`0...1`).
  var relativeLuminance: Double {
    0.2126 * Self.linearize(r) + 0.7152 * Self.linearize(g) + 0.0722 * Self.linearize(b)
  }

  /// WCAG 2.1 contrast ratio (`1...21`) against `background`.
  func contrastRatio(against background: ThemeRGBA, opacity: Double = 1) -> Double {
    let fg = composited(over: background, opacity: opacity)
    let l1 = fg.relativeLuminance
    let l2 = background.relativeLuminance
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  /// Björn Ottosson's perceptual OKLab coordinates `(L, a, b)`.
  var oklab: (L: Double, a: Double, b: Double) {
    let lr = Self.linearize(r)
    let lg = Self.linearize(g)
    let lb = Self.linearize(b)

    let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
    let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
    let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)

    return (
      L: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
      a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
      b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    )
  }

  /// Cylindrical OKLCH coordinates `(L, C, h°)` with `h` in `0..<360`.
  var oklch: (L: Double, C: Double, h: Double) {
    let lab = oklab
    let C = hypot(lab.a, lab.b)
    let rawH = C < 1e-6 ? 0 : atan2(lab.b, lab.a) * 180 / .pi
    let h = ((rawH.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
    return (L: lab.L, C: C, h: h)
  }

  /// Converts OKLCH `(L, C, h°)` to sRGB using CSS Color 4 binary-search chroma
  /// gamut mapping while holding perceptual lightness `L` and hue `h` constant.
  static func fromOklch(L: Double, C: Double, h: Double, a: Double = 1) -> ThemeRGBA {
    let clampedL = min(max(L, 0), 1)
    if clampedL <= 0 { return ThemeRGBA(r: 0, g: 0, b: 0, a: a) }
    if clampedL >= 1 { return ThemeRGBA(r: 1, g: 1, b: 1, a: a) }

    let rad = h * .pi / 180
    let cosH = cos(rad)
    let sinH = sin(rad)

    func toSrgb(_ chroma: Double) -> (r: Double, g: Double, b: Double) {
      let labA = chroma * cosH
      let labB = chroma * sinH
      let l = clampedL + 0.3963377774 * labA + 0.2158037573 * labB
      let m = clampedL - 0.1055613458 * labA - 0.0638541728 * labB
      let s = clampedL - 0.0894841775 * labA - 1.2914855480 * labB

      let l3 = l * l * l
      let m3 = m * m * m
      let s3 = s * s * s

      let lr = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
      let lg = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
      let lb = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

      func gamma(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(max(x, 0), 1 / 2.4) - 0.055
      }
      return (gamma(lr), gamma(lg), gamma(lb))
    }

    func inGamut(_ rgb: (r: Double, g: Double, b: Double), eps: Double = 1e-4) -> Bool {
      rgb.r >= -eps && rgb.r <= 1 + eps &&
        rgb.g >= -eps && rgb.g <= 1 + eps &&
        rgb.b >= -eps && rgb.b <= 1 + eps
    }

    let targetC = max(0, C)
    let direct = toSrgb(targetC)
    if inGamut(direct) {
      return ThemeRGBA(
        r: min(max(direct.r, 0), 1),
        g: min(max(direct.g, 0), 1),
        b: min(max(direct.b, 0), 1),
        a: a
      )
    }

    var low = 0.0
    var high = targetC
    for _ in 0..<24 {
      let mid = 0.5 * (low + high)
      if inGamut(toSrgb(mid)) {
        low = mid
      } else {
        high = mid
      }
    }
    let mapped = toSrgb(low)
    return ThemeRGBA(
      r: min(max(mapped.r, 0), 1),
      g: min(max(mapped.g, 0), 1),
      b: min(max(mapped.b, 0), 1),
      a: a
    )
  }

  /// Perceptually uniform linear interpolation in Cartesian OKLab `(L, a, b)`.
  func mixedInOklab(toward other: ThemeRGBA, weight: Double, alpha: Double = 1) -> ThemeRGBA {
    let t = min(max(weight, 0), 1)
    let c1 = oklab
    let c2 = other.oklab
    let L = c1.L + (c2.L - c1.L) * t
    let a = c1.a + (c2.a - c1.a) * t
    let b = c1.b + (c2.b - c1.b) * t
    let C = hypot(a, b)
    let h = C < 1e-6 ? 0 : atan2(b, a) * 180 / .pi
    return Self.fromOklch(L: L, C: C, h: h, a: alpha)
  }

  /// Crisp dark or white foreground for badges and the Send button over `self`.
  var highContrastForeground: ThemeRGBA {
    let dark = ThemeRGBA(r: 0.0667, g: 0.0667, b: 0.0784)
    let light = ThemeRGBA(r: 1, g: 1, b: 1)
    return light.contrastRatio(against: self) >= dark.contrastRatio(against: self) ? light : dark
  }
}

/// One resolved light or dark palette for a theme.
/// All derived surfaces, prose mixes, glass fills, and swatch tokens are
/// computed in OKLab / OKLCH by `scripts/generate-themes.ts`.
nonisolated struct ThemeVariant: Equatable, Hashable, Sendable {
  var canvas: ThemeRGBA
  var canvasWeak: ThemeRGBA
  var codeBand: ThemeRGBA
  var userBubble: ThemeRGBA
  var surfaceStrong: ThemeRGBA
  var text: ThemeRGBA
  var bodyText: ThemeRGBA
  var textStrong: ThemeRGBA
  var textWeak: ThemeRGBA
  var textTertiary: ThemeRGBA
  var border: ThemeRGBA
  var borderStrong: ThemeRGBA
  var accent: ThemeRGBA
  var link: ThemeRGBA
  var syntaxKeyword: ThemeRGBA
  var syntaxString: ThemeRGBA
  var syntaxNumber: ThemeRGBA
  var syntaxComment: ThemeRGBA
  var syntaxType: ThemeRGBA
  var diffAddedFill: ThemeRGBA
  var diffRemovedFill: ThemeRGBA
  var glassDiffAddedFill: ThemeRGBA
  var glassDiffRemovedFill: ThemeRGBA
  var diffAddedText: ThemeRGBA
  var diffRemovedText: ThemeRGBA
  var swatchCanvas: ThemeRGBA
  var swatchRing: ThemeRGBA
  var swatchAccent: ThemeRGBA
}

/// Light and dark variants for a theme in `AppTheme`.
nonisolated struct ThemeDefinition: Equatable, Identifiable, Sendable {
  var id: AppTheme
  var title: String
  var light: ThemeVariant
  var dark: ThemeVariant

  func variant(isDark: Bool) -> ThemeVariant {
    isDark ? dark : light
  }
}

/// Propagates the active `AppTheme` through UIKit's trait system with
/// `affectsColorAppearance = true` so dynamic `UIColor` providers re-resolve
/// in place across all hosted cells and views without tearing down cells.
nonisolated struct AppThemeTrait: UITraitDefinition {
  static let defaultValue: AppTheme = ThemePalette.launchThemeOverride ?? .system
  static let affectsColorAppearance = true
}

extension UITraitCollection {
  nonisolated var appTheme: AppTheme { self[AppThemeTrait.self] }
}

extension UIMutableTraits {
  nonisolated var appTheme: AppTheme {
    get { self[AppThemeTrait.self] }
    set { self[AppThemeTrait.self] = newValue }
  }
}

private struct AppThemeEnvironmentKey: UITraitBridgedEnvironmentKey {
  static let defaultValue: AppTheme = ThemePalette.launchThemeOverride ?? .system

  static func read(from traitCollection: UITraitCollection) -> AppTheme {
    traitCollection.appTheme
  }

  static func write(to mutableTraits: inout UIMutableTraits, value: AppTheme) {
    mutableTraits.appTheme = value
  }
}

extension EnvironmentValues {
  var appTheme: AppTheme {
    get { self[AppThemeEnvironmentKey.self] }
    set { self[AppThemeEnvironmentKey.self] = newValue }
  }
}

/// Dynamic colour providers and pre-resolved palettes for every `AppTheme`.
/// When `currentTheme == .system`, every dynamic provider returns the exact
/// UIKit system colour (`UIColor.systemBackground`, `.secondarySystemBackground`,
/// `.label`, `.separator`, etc.) or `SyntaxHighlighter.Palette` tuple used on `main`.
nonisolated enum ThemePalette {
  /// Reference palette for `AppTheme.system` swatches and contrast tests.
  static let system = ThemeDefinition(
    id: .system,
    title: "System",
    light: ThemeVariant(
      canvas: ThemeRGBA(r: 1, g: 1, b: 1),
      canvasWeak: ThemeRGBA(r: 0.949, g: 0.949, b: 0.9686),
      codeBand: ThemeRGBA(r: 0.975, g: 0.975, b: 0.975),
      userBubble: ThemeRGBA(r: 0.949, g: 0.949, b: 0.9686),
      surfaceStrong: ThemeRGBA(r: 0.898, g: 0.898, b: 0.9176),
      text: ThemeRGBA(r: 0, g: 0, b: 0),
      bodyText: ThemeRGBA(r: 0.08, g: 0.08, b: 0.08),
      textStrong: ThemeRGBA(r: 0, g: 0, b: 0),
      textWeak: ThemeRGBA(r: 0.2353, g: 0.2353, b: 0.2627, a: 0.6),
      textTertiary: ThemeRGBA(r: 0.2353, g: 0.2353, b: 0.2627, a: 0.3),
      border: ThemeRGBA(r: 0.2353, g: 0.2353, b: 0.2627, a: 0.29),
      borderStrong: ThemeRGBA(r: 0.2353, g: 0.2353, b: 0.2627, a: 0.45),
      accent: ThemeRGBA(r: 0, g: 0.4784, b: 1),
      link: ThemeRGBA(r: 0, g: 0.4784, b: 1),
      syntaxKeyword: ThemeRGBA(r: 200.0 / 255, g: 61.0 / 255, b: 139.0 / 255),
      syntaxString: ThemeRGBA(r: 25.0 / 255, g: 139.0 / 255, b: 67.0 / 255),
      syntaxNumber: ThemeRGBA(r: 200.0 / 255, g: 61.0 / 255, b: 139.0 / 255),
      syntaxComment: ThemeRGBA(r: 0.38, g: 0.40, b: 0.43),
      syntaxType: ThemeRGBA(r: 82.0 / 255, g: 48.0 / 255, b: 194.0 / 255),
      diffAddedFill: ThemeRGBA(r: 0.2039, g: 0.7804, b: 0.349, a: 0.16),
      diffRemovedFill: ThemeRGBA(r: 1, g: 0.2314, b: 0.1882, a: 0.14),
      glassDiffAddedFill: ThemeRGBA(r: 0.2039, g: 0.7804, b: 0.349, a: 0.16),
      glassDiffRemovedFill: ThemeRGBA(r: 1, g: 0.2314, b: 0.1882, a: 0.14),
      diffAddedText: ThemeRGBA(r: 0, g: 0, b: 0),
      diffRemovedText: ThemeRGBA(r: 0, g: 0, b: 0),
      swatchCanvas: ThemeRGBA(r: 0.9803, g: 0.9803, b: 0.9803),
      swatchRing: ThemeRGBA(r: 0.7745, g: 0.7745, b: 0.7745),
      swatchAccent: ThemeRGBA(r: 0.1095, g: 0.4017, b: 0.7717)
    ),
    dark: ThemeVariant(
      canvas: ThemeRGBA(r: 0, g: 0, b: 0),
      canvasWeak: ThemeRGBA(r: 0.1098, g: 0.1098, b: 0.1176),
      codeBand: ThemeRGBA(r: 0.035, g: 0.035, b: 0.035),
      userBubble: ThemeRGBA(r: 0.1098, g: 0.1098, b: 0.1176),
      surfaceStrong: ThemeRGBA(r: 0.1725, g: 0.1725, b: 0.1804),
      text: ThemeRGBA(r: 1, g: 1, b: 1),
      bodyText: ThemeRGBA(r: 0.92, g: 0.92, b: 0.92),
      textStrong: ThemeRGBA(r: 1, g: 1, b: 1),
      textWeak: ThemeRGBA(r: 0.9216, g: 0.9216, b: 0.9608, a: 0.6),
      textTertiary: ThemeRGBA(r: 0.9216, g: 0.9216, b: 0.9608, a: 0.3),
      border: ThemeRGBA(r: 0.3294, g: 0.3294, b: 0.3451, a: 0.6),
      borderStrong: ThemeRGBA(r: 0.45, g: 0.45, b: 0.48, a: 0.8),
      accent: ThemeRGBA(r: 0.0392, g: 0.5176, b: 1),
      link: ThemeRGBA(r: 0.0392, g: 0.5176, b: 1),
      syntaxKeyword: ThemeRGBA(r: 247.0 / 255, g: 153.0 / 255, b: 198.0 / 255),
      syntaxString: ThemeRGBA(r: 150.0 / 255, g: 227.0 / 255, b: 166.0 / 255),
      syntaxNumber: ThemeRGBA(r: 247.0 / 255, g: 153.0 / 255, b: 198.0 / 255),
      syntaxComment: ThemeRGBA(r: 0.55, g: 0.58, b: 0.62),
      syntaxType: ThemeRGBA(r: 158.0 / 255, g: 153.0 / 255, b: 247.0 / 255),
      diffAddedFill: ThemeRGBA(r: 0.1882, g: 0.8196, b: 0.3451, a: 0.16),
      diffRemovedFill: ThemeRGBA(r: 1, g: 0.2706, b: 0.2275, a: 0.14),
      glassDiffAddedFill: ThemeRGBA(r: 0.1882, g: 0.8196, b: 0.3451, a: 0.16),
      glassDiffRemovedFill: ThemeRGBA(r: 1, g: 0.2706, b: 0.2275, a: 0.14),
      diffAddedText: ThemeRGBA(r: 1, g: 1, b: 1),
      diffRemovedText: ThemeRGBA(r: 1, g: 1, b: 1),
      swatchCanvas: ThemeRGBA(r: 0.0566, g: 0.0566, b: 0.0566),
      swatchRing: ThemeRGBA(r: 0.2747, g: 0.2747, b: 0.2747),
      swatchAccent: ThemeRGBA(r: 0.4494, g: 0.7429, b: 1)
    )
  )

  static func definition(for theme: AppTheme) -> ThemeDefinition {
    switch theme {
    case .system: system
    case .opencode: opencode
    case .tokyonight: tokyonight
    case .catppuccin: catppuccin
    case .dracula: dracula
    case .rosepine: rosepine
    case .github: github
    }
  }

  // MARK: Launch Overrides & Current Selection

  fileprivate static let launchThemeOverride: AppTheme? = {
#if DEBUG || PERF
    if let value = ProcessInfo.processInfo.environment["OPENCODE_LAB_THEME"].flatMap(AppTheme.init(rawValue:)) { return value }
    let args = ProcessInfo.processInfo.arguments
    if let index = args.firstIndex(of: "-lab-theme"), index + 1 < args.count { return AppTheme(rawValue: args[index + 1]) }
#endif
    return nil
  }()

  private static let launchSchemeOverride: AppearanceColorScheme? = {
#if DEBUG || PERF
    if let value = ProcessInfo.processInfo.environment["OPENCODE_LAB_APPEARANCE"].flatMap(AppearanceColorScheme.init(rawValue:)) { return value }
    let args = ProcessInfo.processInfo.arguments
    if let index = args.firstIndex(of: "-lab-appearance"), index + 1 < args.count { return AppearanceColorScheme(rawValue: args[index + 1]) }
#endif
    return nil
  }()

  static var currentTheme: AppTheme {
    if let launchThemeOverride { return launchThemeOverride }
    @Shared(.appTheme) var theme = .system
    return theme
  }

  static var currentColorScheme: AppearanceColorScheme {
    if let launchSchemeOverride { return launchSchemeOverride }
    @Shared(.appearanceColorScheme) var scheme = .system
    return scheme
  }

  /// Legacy `UserDefaults` key for the removed Transcript Rhythm setting.
  static let legacyTranscriptRhythmStorageKey = "appearance-transcript-rhythm"

  /// Removes retired appearance keys (`appearance-transcript-rhythm`) from `defaults`.
  static func cleanUpLegacyStorage(in defaults: UserDefaults = .standard) {
    if defaults.object(forKey: legacyTranscriptRhythmStorageKey) != nil {
      defaults.removeObject(forKey: legacyTranscriptRhythmStorageKey)
    }
  }

  static func resolvedTheme(for traits: UITraitCollection) -> AppTheme {
    traits.appTheme
  }

  static func resolvedVariant(for traits: UITraitCollection) -> ThemeVariant {
    let def = definition(for: resolvedTheme(for: traits))
    return traits.userInterfaceStyle == .dark ? def.dark : def.light
  }

  // MARK: Dynamic UIColor & Color Providers

  private static func dynamicColor(
    system: @escaping @Sendable (UITraitCollection) -> UIColor,
    themed: @escaping @Sendable (ThemeVariant, UITraitCollection) -> ThemeRGBA
  ) -> UIColor {
    UIColor { traits in
      guard resolvedTheme(for: traits) != .system else { return system(traits) }
      return themed(resolvedVariant(for: traits), traits).uiColor
    }
  }

  private static func syntaxColor(_ keyPath: KeyPath<ThemeVariant, ThemeRGBA> & Sendable) -> UIColor {
    UIColor { resolvedVariant(for: $0)[keyPath: keyPath].uiColor }
  }

  static let uiCanvas = dynamicColor(
    system: { UIColor.systemBackground.resolvedColor(with: $0) },
    themed: { variant, _ in variant.canvas }
  )
  static let canvas = Color(uiColor: uiCanvas)

  static let uiGroupedCanvas = dynamicColor(
    system: { UIColor.systemGroupedBackground.resolvedColor(with: $0) },
    themed: { variant, traits in traits.userInterfaceStyle == .dark ? variant.canvas : variant.canvasWeak }
  )
  static let groupedCanvas = Color(uiColor: uiGroupedCanvas)

  static let uiGroupedCard = dynamicColor(
    system: { UIColor.secondarySystemGroupedBackground.resolvedColor(with: $0) },
    themed: { variant, traits in
      if traits.userInterfaceStyle == .dark {
        return traits.accessibilityContrast == .high ? variant.surfaceStrong : variant.userBubble
      }
      return variant.canvas
    }
  )
  static let groupedCard = Color(uiColor: uiGroupedCard)

  static let uiCodeBand = dynamicColor(
    system: { traits in
      let alpha: CGFloat = traits.userInterfaceStyle == .dark ? 0.035 : 0.025
      return UIColor.label.resolvedColor(with: traits).withAlphaComponent(alpha)
    },
    themed: { variant, _ in variant.codeBand }
  )
  static let codeBand = Color(uiColor: uiCodeBand)

  static let uiUserBubble = dynamicColor(
    system: { UIColor.secondarySystemBackground.resolvedColor(with: $0) },
    themed: { variant, traits in traits.accessibilityContrast == .high ? variant.surfaceStrong : variant.userBubble }
  )
  static let userBubble = Color(uiColor: uiUserBubble)

  static let uiInlineCodeFill = dynamicColor(
    system: { UIColor.tertiarySystemFill.resolvedColor(with: $0) },
    themed: { variant, _ in variant.surfaceStrong }
  )
  static let inlineCodeFill = Color(uiColor: uiInlineCodeFill)

  static let uiText = dynamicColor(
    system: { UIColor.label.resolvedColor(with: $0) },
    themed: { variant, traits in traits.accessibilityContrast == .high ? variant.textStrong : variant.text }
  )
  static let text = Color(uiColor: uiText)

  static let uiStrongText = dynamicColor(
    system: { UIColor.label.resolvedColor(with: $0) },
    themed: { variant, _ in variant.textStrong }
  )
  static let strongText = Color(uiColor: uiStrongText)

  static let uiSecondaryText = dynamicColor(
    system: { UIColor.secondaryLabel.resolvedColor(with: $0) },
    themed: { variant, traits in traits.accessibilityContrast == .high ? variant.text : variant.textWeak }
  )
  static let secondaryText = Color(uiColor: uiSecondaryText)

  static let uiTertiaryText = dynamicColor(
    system: { UIColor.tertiaryLabel.resolvedColor(with: $0) },
    themed: { variant, traits in traits.accessibilityContrast == .high ? variant.textWeak : variant.textTertiary }
  )
  static let tertiaryText = Color(uiColor: uiTertiaryText)

  static func uiBodyText(tone: Double) -> UIColor {
    UIColor { traits in
      if resolvedTheme(for: traits) == .system {
        let base = UIColor.label.resolvedColor(with: traits)
        guard traits.accessibilityContrast != .high, tone < 0.999 else { return base }
        return base.withAlphaComponent(CGFloat(tone))
      }
      let variant = resolvedVariant(for: traits)
      guard traits.accessibilityContrast != .high, tone < 0.999 else {
        return (traits.accessibilityContrast == .high ? variant.textStrong : variant.text).uiColor
      }
      if abs(tone - 0.92) < 0.0005 {
        return variant.bodyText.uiColor
      }
      return variant.canvas.mixedInOklab(toward: variant.text, weight: tone).uiColor
    }
  }

  private static let defaultBodyText = Color(uiColor: uiBodyText(tone: 0.92))

  static func bodyText(tone: Double) -> Color {
    if tone >= 0.999 { return strongText }
    if abs(tone - 0.92) < 0.0005 { return defaultBodyText }
    return Color(uiColor: uiBodyText(tone: tone))
  }

  static let uiBorder = dynamicColor(
    system: { UIColor.separator.resolvedColor(with: $0) },
    themed: { variant, traits in traits.accessibilityContrast == .high ? variant.borderStrong : variant.border }
  )
  static let border = Color(uiColor: uiBorder)

  static let uiAccent = dynamicColor(
    system: { UIColor.tintColor.resolvedColor(with: $0) },
    themed: { variant, _ in variant.accent }
  )
  static let accent = Color(uiColor: uiAccent)

  static let uiSendButtonBackground = dynamicColor(
    system: { UIColor.label.resolvedColor(with: $0) },
    themed: { variant, _ in variant.accent }
  )
  static let sendButtonBackground = Color(uiColor: uiSendButtonBackground)

  static let uiSendButtonForeground = dynamicColor(
    system: { UIColor.systemBackground.resolvedColor(with: $0) },
    themed: { variant, _ in variant.accent.highContrastForeground }
  )
  static let sendButtonForeground = Color(uiColor: uiSendButtonForeground)

  static let uiLink = dynamicColor(
    system: { UIColor.tintColor.resolvedColor(with: $0) },
    themed: { variant, _ in variant.link }
  )
  static let link = Color(uiColor: uiLink)

  static let uiSyntaxKeyword = syntaxColor(\.syntaxKeyword)
  static let syntaxKeyword = Color(uiColor: uiSyntaxKeyword)

  static let uiSyntaxString = syntaxColor(\.syntaxString)
  static let syntaxString = Color(uiColor: uiSyntaxString)

  static let uiSyntaxNumber = syntaxColor(\.syntaxNumber)
  static let syntaxNumber = Color(uiColor: uiSyntaxNumber)

  static let uiSyntaxComment = syntaxColor(\.syntaxComment)
  static let syntaxComment = Color(uiColor: uiSyntaxComment)

  static let uiSyntaxType = syntaxColor(\.syntaxType)
  static let syntaxType = Color(uiColor: uiSyntaxType)

  static let uiDiffAddedFill = dynamicColor(
    system: { UIColor.systemGreen.resolvedColor(with: $0).withAlphaComponent(0.16) },
    themed: { variant, _ in variant.glassDiffAddedFill }
  )
  static let diffAddedFill = Color(uiColor: uiDiffAddedFill)

  static let uiDiffRemovedFill = dynamicColor(
    system: { UIColor.systemRed.resolvedColor(with: $0).withAlphaComponent(0.14) },
    themed: { variant, _ in variant.glassDiffRemovedFill }
  )
  static let diffRemovedFill = Color(uiColor: uiDiffRemovedFill)

  static let uiDiffAddedText = dynamicColor(
    system: { UIColor.label.resolvedColor(with: $0) },
    themed: { variant, _ in variant.diffAddedText }
  )
  static let diffAddedText = Color(uiColor: uiDiffAddedText)

  static let uiDiffRemovedText = dynamicColor(
    system: { UIColor.label.resolvedColor(with: $0) },
    themed: { variant, _ in variant.diffRemovedText }
  )
  static let diffRemovedText = Color(uiColor: uiDiffRemovedText)

  /// Resolves the `UIUserInterfaceStyle` to apply to `UIWindow`s for `colorScheme`,
  /// preserving `-lab-interface-style` when `colorScheme == .system` in session-lab runs.
  static func effectiveUserInterfaceStyle(for colorScheme: AppearanceColorScheme) -> UIUserInterfaceStyle {
    if colorScheme != .system {
      return colorScheme.uiInterfaceStyle
    }
#if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_SERVER_URL"] != nil {
      switch UserDefaults.standard.string(forKey: "lab-interface-style") {
      case "light": return .light
      case "dark": return .dark
      default: break
      }
    }
#endif
    return .unspecified
  }

  /// Updates every connected window's `AppThemeTrait` and interface style so
  /// UIKit views, `UIHostingConfiguration` transcript cells, and sheets update
  /// live in place without cell teardown.
  @MainActor
  static func applyToWindows(
    theme: AppTheme,
    colorScheme: AppearanceColorScheme,
    animated: Bool = false
  ) {
    cleanUpLegacyStorage()
    let style = effectiveUserInterfaceStyle(for: colorScheme)
#if DEBUG
    let reducesMotion = UIAccessibility.isReduceMotionEnabled || OpenCodeLab.reducesMotion
#else
    let reducesMotion = UIAccessibility.isReduceMotionEnabled
#endif
    // A cross-dissolve on `Motion.swap`, or `Motion.reduced` under Reduce Motion.
    let fade = Motion.swap.curve(reduceMotion: reducesMotion)
    let ease: UIView.AnimationOptions = reducesMotion ? .curveEaseInOut : .curveEaseOut
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for window in windowScene.windows {
        let hasOverride = window.traitOverrides.contains(AppThemeTrait.self)
        let themeChanged = !hasOverride || window.traitOverrides.appTheme != theme || window.traitCollection.appTheme != theme
        let styleChanged = window.overrideUserInterfaceStyle != style
        guard themeChanged || styleChanged else { continue }
        let apply = {
          window.traitOverrides.appTheme = theme
          window.overrideUserInterfaceStyle = style
          window.updateTraitsIfNeeded()
        }
        if animated {
          UIView.transition(
            with: window,
            duration: fade.duration,
            options: [.transitionCrossDissolve, ease, .allowAnimatedContent, .allowUserInteraction],
            animations: apply
          )
        } else {
          apply()
        }
      }
    }
  }
}

/// Concrete sRGB colours resolved from the active `AppTheme`, interface style,
/// and contrast level for Settings screens (`AppearanceSettingsView`,
/// `ThemesSettingsView`, `SettingsPresentation`) so SwiftUI interpolates
/// canvas, grouped cards, text, and borders smoothly during live theme and
/// mode transitions instead of treating static `Color(uiColor:)` references as
/// unchanged.
nonisolated struct SettingsThemeSurface: Equatable, Hashable, Sendable {
  var theme: AppTheme
  var isDark: Bool
  var highContrast: Bool
  var variant: ThemeVariant

  init(theme: AppTheme, isDark: Bool, highContrast: Bool = false) {
    self.theme = theme
    self.isDark = isDark
    self.highContrast = highContrast
    self.variant = ThemePalette.definition(for: theme).variant(isDark: isDark)
  }

  var groupedCanvas: Color {
    (isDark ? variant.canvas : variant.canvasWeak).color
  }

  var groupedCard: Color {
    if isDark {
      return (highContrast ? variant.surfaceStrong : variant.userBubble).color
    }
    return variant.canvas.color
  }

  var primaryText: Color {
    (highContrast ? variant.textStrong : variant.text).color
  }

  var secondaryText: Color {
    (highContrast ? variant.text : variant.textWeak).color
  }

  var tertiaryText: Color {
    (highContrast ? variant.textWeak : variant.textTertiary).color
  }

  var border: Color {
    (highContrast ? variant.borderStrong : variant.border).color
  }

  var accent: Color {
    variant.accent.color
  }
}

private struct AppAppearanceModifier: ViewModifier {
  @Shared(.appTheme) private var storedTheme = .system
  @Shared(.appearanceColorScheme) private var storedScheme = .system
  @Environment(\.colorScheme) private var systemColorScheme

  private var effectiveTheme: AppTheme {
    let _ = storedTheme
    return ThemePalette.currentTheme
  }

  private var effectiveScheme: AppearanceColorScheme {
    let _ = storedScheme
    return ThemePalette.currentColorScheme
  }

  private var resolvedColorScheme: ColorScheme {
    effectiveScheme.colorScheme ?? systemColorScheme
  }

  func body(content: Content) -> some View {
    content
      .preferredColorScheme(effectiveScheme.colorScheme)
      .environment(\.colorScheme, resolvedColorScheme)
      .onAppear {
        let theme = effectiveTheme
        let scheme = effectiveScheme
        ThemePalette.applyToWindows(theme: theme, colorScheme: scheme)
        DispatchQueue.main.async {
          ThemePalette.applyToWindows(theme: theme, colorScheme: scheme)
        }
      }
      .onChange(of: effectiveTheme) { _, next in
        ThemePalette.applyToWindows(theme: next, colorScheme: effectiveScheme, animated: true)
      }
      .onChange(of: effectiveScheme) { _, next in
        ThemePalette.applyToWindows(theme: effectiveTheme, colorScheme: next, animated: true)
      }
  }
}

extension View {
  func applyAppAppearance() -> some View {
    modifier(AppAppearanceModifier())
  }
}
