import ComposableArchitecture
import CoreGraphics
import Darwin
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct SessionHeaderStyleTests {
  typealias Style = SessionHeaderStyle
  typealias Environment = SessionHeaderStyle.Environment

  @Test func shippedStyleIsTheSoftEdgeOverTheHeader() {
    #expect(Style.shipped == Style.preset(.a))
    let resolved = Style.shipped.resolved(for: Environment())
    #expect(resolved.systemEdge == .init(pocket: 52, isHard: false))
    #expect(resolved.backdrop == nil)
  }

  @Test func presetValues() {
    let c = Style.preset(.c)
    #expect(c.pocketExtension == nil)
    #expect(c.light == c.dark)
    #expect(c.light.opacity == 1 && c.light.fadeStart == -20 && c.light.fadeEnd == 38 && c.light.blur == nil)

    let d = Style.preset(.d)
    #expect(d.pocketExtension == 62)
    #expect(d.light.opacity == 0.94 && d.light.fadeStart == -38 && d.light.fadeEnd == 56 && d.light.blur == .regular)
    #expect(d.dark.opacity == 0.9 && d.dark.fadeStart == -46 && d.dark.blur == .regular)

    let f = Style.preset(.f)
    #expect(f.pocketExtension == 42)
    #expect(f.light.opacity == 1 && f.light.fadeStart == -2 && f.light.fadeEnd == 46 && f.light.blur == nil)
    #expect(f.dark.opacity == 0.96 && f.dark.fadeStart == -21 && f.dark.fadeEnd == 36)

    // Codex: a partial wash over a blur in light mode, near-solid in dark.
    let g = Style.preset(.g)
    #expect(g.pocketExtension == 36)
    #expect(g.light.opacity == 0.35 && g.light.blur == .thin)
    #expect(g.dark.opacity == 0.92 && g.dark.blur == .ultraThin)
    #expect(g.light.fadeStart == -18 && g.light.fadeEnd == 36 && g.dark.fadeStart == -18 && g.dark.fadeEnd == 36)

    for preset in Style.Preset.allCases {
      #expect(preset.style.light.fadeStart <= preset.style.light.fadeEnd)
      #expect(preset.style.dark.fadeStart <= preset.style.dark.fadeEnd)
      #expect(preset.style.hairline == false)
    }
  }

  @Test func appBlurBeforeIOS27OrWhenForced() {
    #expect(Style.usesAppBlur(osVersion: "26.6.1", forced: false))
    #expect(Style.usesAppBlur(osVersion: "26.0", forced: false))
    #expect(!Style.usesAppBlur(osVersion: "27.0", forced: false))
    #expect(!Style.usesAppBlur(osVersion: "27.2.0", forced: false))
    #expect(!Style.usesAppBlur(osVersion: "28.0", forced: false))
    #expect(Style.usesAppBlur(osVersion: "27.2.0", forced: true))
  }

  @Test func theOSPicksOnlyWhereTheBlurComesFrom() {
    for preset in Style.Preset.allCases {
      for isDark in [false, true] {
        let ios26 = preset.style.resolved(for: Environment(osVersion: "26.6.1", isDark: isDark))
        let ios27 = preset.style.resolved(for: Environment(osVersion: "27.2.0", isDark: isDark))
        let forced = preset.style.resolved(for: Environment(osVersion: "27.2.0", forceAppBlur: true, isDark: isDark))
        #expect(ios26 == forced, "Force App Blur shows iOS 26's header")
        #expect(ios26.backdrop == ios27.backdrop && ios26.contentTop == ios27.contentTop, "The wash is the same everywhere")
        switch (ios27.blur, ios26.blur) {
        case let (.system(edge), .app(app)):
          // The app's blur covers the same pocket, softly past its end.
          #expect(app == .init(fadeStart: edge.pocket - 12, fadeEnd: edge.pocket + 16))
          #expect(ios26.systemEdge == nil, "The system edge is off where the app blurs")
        case (.none, .none):
          #expect(preset == .c, "Only the fade-only preset has no blur")
        default:
          Issue.record("\(preset): \(ios27.blur) on 27, \(ios26.blur) on 26")
        }
      }
    }
  }

  @Test func appBlurIsRevealedOnScroll() {
    let top = Style.shipped.resolved(for: Environment(osVersion: "26.6.1")).transcriptTop
    #expect(top.systemEdge == nil)
    #expect(top.revealDistance == 24)
    #expect(top.contentTop == 60)
  }

  @Test func reduceTransparencyHasNoBlurOnAnyOS() {
    for os in ["26.6.1", "27.2.0"] {
      for forced in [false, true] {
        let resolved = Style.preset(.g).resolved(for: Environment(osVersion: os, forceAppBlur: forced, reduceTransparency: true))
        #expect(resolved.blur == .none)
      }
    }
  }

  @Test func distancesFollowTheMeasuredHeader() {
    let f = Style.preset(.f)
    let regular = f.resolved(for: Environment(headerHeight: 52))
    #expect(regular.systemEdge?.pocket == 94)
    #expect(regular.backdrop?.fadeStart == 50 && regular.backdrop?.fadeEnd == 98)
    // Accessibility text makes the header taller; everything moves with it.
    let large = f.resolved(for: Environment(headerHeight: 80))
    #expect(large.systemEdge?.pocket == 122)
    #expect(large.backdrop?.fadeStart == 78 && large.backdrop?.fadeEnd == 126)
    #expect(Style.shipped.resolved(for: Environment(headerHeight: 80)).systemEdge?.pocket == 80)
  }

  @Test func appearanceSelectsTheStops() {
    let f = Style.preset(.f)
    #expect(f.resolved(for: Environment(isDark: false)).backdrop?.opacity == 1)
    #expect(f.resolved(for: Environment(isDark: true)).backdrop?.opacity == 0.96)
  }

  @Test func reduceTransparencyIsAnOpaqueFadeWithoutEdgeOrMaterial() {
    for preset in Style.Preset.allCases {
      for isDark in [false, true] {
        let resolved = preset.style.resolved(for: Environment(reduceTransparency: true, isDark: isDark, headerHeight: 60))
        #expect(resolved.systemEdge == nil)
        #expect(resolved.backdrop?.blur == nil)
        #expect(resolved.backdrop?.opacity == 1)
        // Opaque through the header, ending where content rests, always shown.
        #expect(resolved.backdrop?.fadeStart == 60)
        #expect(resolved.backdrop?.fadeEnd == 68)
        #expect(resolved.backdrop?.fadeIn == 0)
      }
    }
  }

  @Test func increaseContrastMakesTheWashOpaqueThroughTheHeader() {
    // Even the plain soft edge gets a wash.
    let a = Style.shipped.resolved(for: Environment(increaseContrast: true))
    #expect(a.systemEdge == .init(pocket: 52, isHard: false))
    #expect(a.backdrop?.opacity == 0.9 && a.backdrop?.fadeStart == 52 && a.backdrop?.fadeEnd == 76)
    // G's partial wash becomes nearly opaque; F's longer fade is kept.
    let g = Style.preset(.g).resolved(for: Environment(increaseContrast: true))
    #expect(g.backdrop?.opacity == 0.9 && g.backdrop?.fadeStart == 52 && g.backdrop?.fadeEnd == 88)
    let f = Style.preset(.f).resolved(for: Environment(increaseContrast: true))
    #expect(f.backdrop?.opacity == 1 && f.backdrop?.fadeStart == 52 && f.backdrop?.fadeEnd == 98)
  }

  @MainActor @Test func contentRestsBelowTheMeasuredHeader() {
    #expect(Style.minimumContentTop == 60)
    #expect(Style.restingGap == TranscriptMetrics.clustered)
    #expect(Style.shipped.resolved(for: Environment(headerHeight: 52)).contentTop == 60)
    #expect(Style.shipped.resolved(for: Environment(headerHeight: 80)).contentTop == 88)
    #expect(Style.preset(.c).resolved(for: Environment(reduceTransparency: true, headerHeight: 80)).contentTop == 88)
    let f = Style.preset(.f).resolved(for: Environment(headerHeight: 80)).transcriptTop
    #expect(f == .init(contentTop: 88, systemEdge: .init(pocket: 122, isHard: false), revealDistance: 24, header: 80))
    #expect(Style.shipped.resolved(for: Environment()).transcriptTop.revealDistance == 0)
  }

  @MainActor @Test func scrollUnderTheHeaderIsCappedWhereTheBackdropIsRevealed() {
    let bridge = SessionScrollEdgeBridge()
    bridge.scrolled(underHeader: 500, revealedAt: 24)
    #expect(bridge.scrolledUnderHeader == 24)
    bridge.scrolled(underHeader: -30, revealedAt: 24)
    #expect(bridge.scrolledUnderHeader == 0)
    bridge.scrolled(underHeader: 11.6, revealedAt: 24)
    #expect(bridge.scrolledUnderHeader == 12)
  }

  @MainActor @Test func onlyTheLabOverridesTheShippedStyle() {
    let store = TuningStore(defaults: nil)
    for os in ["26.6.1", "27.0"] {
      let environment = Environment(osVersion: os)
      #expect(HeaderBlurTunables.resolved(for: environment, in: store) == Style.shipped.resolved(for: environment))
      store.setLabHeaderStyle(Style.preset(.c))
      #expect(HeaderBlurTunables.resolved(for: environment, in: store) == Style.preset(.c).resolved(for: environment))
      store.setLabHeaderStyle(nil)
    }
  }

  @MainActor @Test func removedSettingsPickCannotLeaveAnInvisibleHeaderOverride() throws {
    let suite = "header-setting-upgrade-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("G", forKey: "session-header-preset")
    let store = TuningStore(defaults: defaults)
    let environment = Environment(osVersion: "27.0")
    #expect(HeaderBlurTunables.resolved(for: environment, in: store) == Style.shipped.resolved(for: environment))
    store.setEnabled(true)
    HeaderBlurTunables.register(in: store)
    store.applyPreset("session.headerStyle", at: 4)
    #expect(HeaderBlurTunables.resolved(for: environment, in: store).backdrop != nil)
    store.applyPreset("session.headerStyle", at: 0)
    #expect(HeaderBlurTunables.resolved(for: environment, in: store) == Style.shipped.resolved(for: environment))
    #expect(defaults.string(forKey: "session-header-preset") == "G", "The old key is ignored, not migrated into tuning")
  }

  @Test func fadeInFollowsScrollDistance() {
    let appearance = Style.Appearance(opacity: 1, fadeStart: 30, fadeEnd: 90, fadeIn: 24)
    #expect(appearance.revealed(scrolled: -40) == 0)
    #expect(appearance.revealed(scrolled: 0) == 0)
    #expect(appearance.revealed(scrolled: 12) == 0.5)
    #expect(appearance.revealed(scrolled: 24) == 1)
    #expect(appearance.revealed(scrolled: 500) == 1)
    #expect(Style.Appearance(opacity: 1, fadeEnd: 90, fadeIn: 0).revealed(scrolled: 0) == 1)
  }

  @Test func strengthHoldsThenEases() {
    let smooth = Style.Appearance(opacity: 1, fadeStart: 30, fadeEnd: 90)
    #expect(smooth.strength(at: 0) == 1)
    #expect(smooth.strength(at: 30) == 1)
    #expect(smooth.strength(at: 60) == 0.5)
    #expect(smooth.strength(at: 90) == 0)
    #expect(smooth.strength(at: 33) > 0.99)
    var linear = smooth
    linear.curve = .linear
    #expect(abs(linear.strength(at: 45) - 0.75) < 1e-9)
  }

  @Test func stopsSpanTheScreenTopToTheFadeEnd() {
    let appearance = Style.Appearance(opacity: 0.5, fadeStart: 30, fadeEnd: 90)
    let stops = appearance.stops(safeTop: 62, color: .black, opacity: appearance.opacity)
    #expect(stops.first?.location == 0)
    #expect(stops.last?.location == 1)
    #expect(stops.map(\.location) == stops.map(\.location).sorted())
    #expect(abs(stops[1].location - 92.0 / 152.0) < 1e-9)
  }

  @Test func decodesTheLabsJSON() throws {
    let json = #"""
    {"pocketExtension":36,"hairline":false,
     "light":{"opacity":0.35,"fadeStart":-18,"fadeEnd":36,"curve":"smoothstep","blur":"thin","fadeIn":24},
     "dark":{"opacity":0.92,"fadeStart":-18,"fadeEnd":36,"curve":"smoothstep","blur":"ultraThin","fadeIn":24}}
    """#
    #expect(try JSONDecoder().decode(Style.self, from: Data(json.utf8)) == Style.preset(.g))
    let off = #"{"pocketExtension":null,"hairline":false,"light":{"opacity":1,"fadeStart":-20,"fadeEnd":38,"curve":"smoothstep","blur":null,"fadeIn":24},"dark":{"opacity":1,"fadeStart":-20,"fadeEnd":38,"curve":"smoothstep","blur":null,"fadeIn":24}}"#
    #expect(try JSONDecoder().decode(Style.self, from: Data(off.utf8)) == Style.preset(.c))
  }

  @Test func headerBlurTunablesRegisterAndResolveLive() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    HeaderBlurTunables.register(in: store)
    #expect(store.descriptors.map(\.key) == [
      "session.header.mode",
      "session.header.blurRadius",
      "session.header.fadeStart",
      "session.header.fadeEnd",
      "session.header.washOpacity",
      "session.header.pocketExtension",
      "session.header.titleInset",
      "session.header.buttonSize",
      "session.header.titleFont",
      "session.header.projectFont",
    ])
    #expect(store.presets.map(\.key) == ["session.headerStyle", "session.header.blur.presets", "session.header.layout.presets"])
    #expect(HeaderBlurTunables.styles.presets.map(\.name) == [
      "A · Current", "C · Fade Only", "D · Heavy", "F · Recommended", "G · Codex",
    ])
    #expect(HeaderBlurTunables.titleInset.defaultValue == 18)
    #expect(HeaderBlurTunables.buttonSize.defaultValue == 44)
    #expect(HeaderBlurTunables.titleFont.defaultValue == .subheadline)
    #expect(HeaderBlurTunables.projectFont.defaultValue == .footnote)
    #expect(store.descriptors.allSatisfy { $0.group == "session" })
    #expect(TuningContext.session.groups.contains("session"))

    // Every preset is valid, matches when applied, and resolves purely from
    // the stored tuning values (so copying/restoring overrides is identical);
    // A · Current puts defaults back.
    #expect(HeaderBlurTunables.styles.matching(store.overrides) == 0)
    for preset in HeaderBlurTunables.styles.presets {
      for value in preset.values {
        #expect(value.descriptor.accepting(value.value) == value.value, "\(preset.name) \(value.key)")
        #expect(!value.descriptor.isDefault(value.value), "\(preset.name) \(value.key)")
      }
    }
    for index in HeaderBlurTunables.styles.presets.indices {
      store.applyPreset("session.headerStyle", at: index)
      #expect(HeaderBlurTunables.styles.matching(store.overrides) == index)
    }
    // Tweaking radius and pocketExtension from preset G and restoring the same
    // overrides into a fresh store produces the exact same resolved header.
    store.applyPreset("session.headerStyle", at: 4)
    store.set("session.header.blurRadius", to: .number(14.5))
    store.set("session.header.pocketExtension", to: .number(37))
    let restored = TuningStore(defaults: nil)
    restored.setEnabled(true)
    HeaderBlurTunables.register(in: restored)
    for (key, value) in store.overrides { restored.set(key, to: value) }
    for os in ["26.6.1", "27.0"] {
      for isDark in [false, true] {
        let env = Environment(osVersion: os, isDark: isDark)
        #expect(
          HeaderBlurTunables.resolved(for: env, in: store) == HeaderBlurTunables.resolved(for: env, in: restored),
          "Restored overrides resolve identically on \(os) isDark=\(isDark)"
        )
      }
    }
    store.applyPreset("session.headerStyle", at: 0)
    #expect(store.overrides.isEmpty)
    // Turning tuning off uses A; turning it on applies only the tuning knobs.
    store.setEnabled(false)
    #expect(
      HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0", isDark: false), in: store)
        == Style.shipped.resolved(for: Environment(osVersion: "27.0", isDark: false))
    )
    store.setEnabled(true)
    store.set("session.header.blurRadius", to: .number(10))
    #expect(
      HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0", isDark: false), in: store).appBlur?.radius == 10
    )
    store.reset("session.header.blurRadius")

    // Default values match the shipped style on both iOS 27 (system edge)
    // and iOS 26 / Force App Blur (the app's progressive blur over the pocket).
    let defaulted = HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store)
    #expect(defaulted == Style.shipped.resolved(for: Environment(osVersion: "27.0")))
    #expect(defaulted.systemEdge == .init(pocket: 52, isHard: false))
    #expect(defaulted.appBlur == nil)
    let defaultedAppBlur = HeaderBlurTunables.resolved(for: Environment(osVersion: "26.6.1"), in: store)
    #expect(defaultedAppBlur == Style.shipped.resolved(for: Environment(osVersion: "26.6.1")))
    #expect(defaultedAppBlur.appBlur == .init(fadeStart: 40, fadeEnd: 68, radius: 8))

    // System edge pocket extension adjusts the pocket in both directions.
    store.set("session.header.pocketExtension", to: .number(-12))
    #expect(HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store).systemEdge?.pocket == 40)
    #expect(HeaderBlurTunables.resolved(for: Environment(osVersion: "26.6.1"), in: store).appBlur == .init(fadeStart: 28, fadeEnd: 56, radius: 8))
    store.set("session.header.pocketExtension", to: .number(20))
    #expect(HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store).systemEdge?.pocket == 72)
    #expect(HeaderBlurTunables.resolved(for: Environment(osVersion: "26.6.1"), in: store).appBlur == .init(fadeStart: 60, fadeEnd: 88, radius: 8))
    store.reset("session.header.pocketExtension")

    // Adjusting a custom blur knob on iOS 27 switches to SessionHeaderAppBlur automatically.
    store.set("session.header.blurRadius", to: .number(5.5))
    let dialedRadius = HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store)
    #expect(dialedRadius.systemEdge == nil)
    #expect(dialedRadius.appBlur == .init(fadeStart: -20, fadeEnd: 64, radius: 5.5))

    // Even when fadeEnd is dialed down to 0 (the bottom of the top safe area),
    // the blur stays active over [-20, 0] rather than turning off.
    store.set("session.header.fadeEnd", to: .number(0))
    let zeroFadeEnd = HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store)
    #expect(zeroFadeEnd.appBlur == .init(fadeStart: -20, fadeEnd: 0, radius: 5.5))

    // Choosing customBlur explicitly uses the custom stops and wash.
    store.set("session.header.mode", to: .choice("customBlur"))
    store.set("session.header.fadeStart", to: .number(18))
    store.set("session.header.fadeEnd", to: .number(54))
    store.set("session.header.washOpacity", to: .number(0.24))
    let custom = HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store)
    #expect(custom.appBlur == .init(fadeStart: 18, fadeEnd: 54, radius: 5.5))
    #expect(custom.backdrop?.opacity == 0.24 && custom.backdrop?.fadeStart == 18 && custom.backdrop?.fadeEnd == 54)

    // Choosing off disables all header blur while keeping an explicit wash if set.
    store.set("session.header.mode", to: .choice("off"))
    let off = HeaderBlurTunables.resolved(for: Environment(osVersion: "27.0"), in: store)
    #expect(off.blur == .none)
    #expect(off.backdrop?.opacity == 0.24)
  }

#if APP_STORE
  /// The App Store build compiles every private lookup out: no filter, no
  /// keyboard window, and the blur view stays hidden for the public fallbacks.
  @MainActor @Test func appStoreBuildTakesOnlyThePublicFallbacks() {
    #expect(PrivateAPI.isDisabled)
    #expect(!PrivateAPI.isVariableBlurAvailable)
    #expect(PrivateAPI.makeVariableBlurFilter() == nil)
    #expect(!PrivateAPI.isRemoteKeyboardWindowAvailable)
    #expect(PrivateAPI.remoteKeyboardWindow(on: nil) == nil)
    let view = VariableBlurView()
    #expect(view.isHidden)
    view.update(radius: 14, strengths: [1, 0])
    view.layoutSubviews()
    #expect(view.isHidden)
    #expect(view.appliedFilter == nil)
    #expect(view.subviews.first?.layer.filters?.isEmpty ?? true)
  }
#else
  /// Core Animation sends a layer's filters only when the array changes, and
  /// an array holding the same (edited) filter compares equal: a live change
  /// must attach a new filter, or the blur keeps its first committed value.
  @MainActor @Test func variableBlurAttachesANewFilterOnEveryLiveChange() throws {
    let view = VariableBlurView()
    let backdrop = try #require(view.subviews.first?.layer)
    func attached() -> NSObject? { backdrop.filters?.first as? NSObject }
    func radius(_ filter: NSObject?) -> Double? { (filter?.value(forKey: "inputRadius") as? NSNumber)?.doubleValue }
    let ramp = (0...32).map { 1 - Double($0) / 32 }

    view.update(radius: 8, strengths: ramp)
    let first = try #require(attached())
    #expect(first.value(forKey: "name") as? String == "variableBlur")
    #expect(radius(first) == 8)
    #expect(first.value(forKey: "inputMaskImage") != nil)
    #expect(!view.isHidden)

    // The radius knob: a new filter at the new radius; the old one untouched.
    view.update(radius: 18, strengths: ramp)
    let second = try #require(attached())
    #expect(second !== first)
    #expect(radius(second) == 18)
    #expect(radius(first) == 8)
    #expect(second.value(forKey: "inputMaskImage") != nil)

    // The fade knobs: a new mask, the radius kept.
    view.update(radius: 18, strengths: ramp.map { $0 * $0 })
    let third = try #require(attached())
    #expect(third !== second)
    #expect(radius(third) == 18)

    // Nothing changed: nothing reattached.
    view.update(radius: 18, strengths: ramp.map { $0 * $0 })
    #expect(attached() === third)

    // The effect view putting its own filters back is undone on layout.
    backdrop.filters = []
    view.layoutSubviews()
    #expect(radius(attached()) == 18)
    #expect(attached() === view.appliedFilter)

    view.update(radius: 0, strengths: ramp)
    #expect(view.isHidden)
  }

  /// An appearance change puts the `.regular` effect's tint back at full
  /// alpha: a grey band with a hard bottom edge under the drawer header.
  @MainActor @Test func variableBlurKeepsItsTintHiddenAcrossAppearanceChanges() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
    window.rootViewController = UIViewController()
    window.isHidden = false
    defer { window.isHidden = true }
    let view = VariableBlurView()
    view.frame = CGRect(x: 0, y: 0, width: 300, height: 140)
    try #require(window.rootViewController?.view).addSubview(view)
    view.update(radius: 10, strengths: [1, 0])
    func tintShows() -> Bool { view.subviews.dropFirst().contains { $0 !== view.contentView && $0.alpha > 0 } }

    for style in [UIUserInterfaceStyle.dark, .light, .dark, .light] {
      window.traitOverrides.userInterfaceStyle = style
      window.layoutIfNeeded()
      #expect(!tintShows(), "tint visible after switching to \(style.rawValue)")
      #expect(view.appliedFilter != nil && (view.subviews.first?.layer.filters?.first as? NSObject) === view.appliedFilter)
    }
  }

  @MainActor @Test func privateAPIKillSwitchDisablesVariableBlurAndRemoteKeyboardLookup() {
    #expect(PrivateAPI.isVariableBlurAvailable)
    #expect(PrivateAPI.isRemoteKeyboardWindowAvailable)
    let activeView = VariableBlurView()
    activeView.update(radius: 14, strengths: [1, 0])
    #expect(!activeView.isHidden)
    #expect(activeView.appliedFilter != nil)
    PrivateAPI.$disabledOverride.withValue(true) {
      #expect(!PrivateAPI.isVariableBlurAvailable)
      #expect(PrivateAPI.makeVariableBlurFilter() == nil)
      #expect(!PrivateAPI.isRemoteKeyboardWindowAvailable)
      #expect(PrivateAPI.remoteKeyboardWindow(on: nil) == nil)
      activeView.layoutSubviews()
      #expect(activeView.isHidden)
      #expect(activeView.appliedFilter == nil)
      let disabledView = VariableBlurView()
      #expect(disabledView.isHidden)
      disabledView.update(radius: 14, strengths: [1, 0])
      #expect(disabledView.isHidden)
      #expect(disabledView.appliedFilter == nil)
    }
  }
#endif

  /// The system edge reveals nothing with the scroll, but how far content
  /// sits under the header is still tracked, so an app blur a tuning change
  /// switches to is drawn at once.
  @MainActor @Test func scrollUnderHeaderIsTrackedWhileTheSystemEdgeDraws() {
    let bridge = SessionScrollEdgeBridge()
    bridge.scrolled(underHeader: 300, revealedAt: 0)
    #expect(bridge.scrolledUnderHeader == SessionScrollEdgeBridge.minimumTrackedReveal)
    bridge.scrolled(underHeader: 300, revealedAt: 40)
    #expect(bridge.scrolledUnderHeader == 40)
    bridge.scrolled(underHeader: -10, revealedAt: 0)
    #expect(bridge.scrolledUnderHeader == 0)
  }

  @MainActor @Test func composerGlassIsInteractiveAndSwipeDownDismissesKeyboard() {
    #expect(ComposerSurface<EmptyView>.usesInteractiveGlass(isExpanded: false))
    #expect(!ComposerSurface<EmptyView>.usesInteractiveGlass(isExpanded: true))
    #expect(!ComposerSurface<EmptyView>.usesInteractiveGlass(isExpanded: false, controlsTakeTouches: true), "Open for typing, its controls take presses")

    // A downward swipe >= 18 pt (or a quick downward flick) that is predominantly vertical dismisses the focused composer.
    #expect(ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 22), isFocused: true))
    #expect(ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 10, height: 28), isFocused: true))
    #expect(ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 12), predictedEndTranslation: CGSize(width: 0, height: 80), isFocused: true))
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 14), isFocused: true), "Too short")
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: -30), isFocused: true), "Upward drag")
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 25, height: 26), isFocused: true), "Too horizontal")
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 30), isFocused: false), "Keyboard already down")
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 30), isFocused: true, isHoldingMic: true), "Mic hold owns the touch")
    #expect(!ComposerSwipeDown.shouldDismissKeyboard(translation: CGSize(width: 0, height: 30), isFocused: true, isScrollingUp: true), "Multi-line scroll owns the drag")

    // An upward swipe >= 18 pt (or a quick upward flick) on the unfocused composer focuses it.
    #expect(ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -22), isFocused: false))
    #expect(ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 8, height: -26), isFocused: false))
    #expect(ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -12), velocityY: -320, isFocused: false))
    #expect(ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -12), predictedEndTranslation: CGSize(width: 0, height: -80), isFocused: false))
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -14), velocityY: -100, isFocused: false), "Too short and slow")
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: 24), isFocused: false), "Downward drag")
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 24, height: -25), isFocused: false), "Too horizontal")
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -28), isFocused: true), "Keyboard already up")
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -28), isFocused: false, isHoldingMic: true), "Control or hold owns the touch")
    #expect(!ComposerSwipeDown.shouldFocusKeyboard(translation: CGSize(width: 0, height: -28), isFocused: false, isScrollingDown: true), "Multi-line scroll owns the drag")
  }

  @MainActor @Test func composerTextViewDisablesScrollBounceAndIndicatorsUntilDraftOverflowsCap() {
    var text = ""
    var focused = false
    let collapsed = ComposerTextInput(
      text: Binding(get: { text }, set: { text = $0 }),
      isFocused: Binding(get: { focused }, set: { focused = $0 }),
      expanded: false,
      onImagePaste: { _ in }
    )
    let view = ImagePasteTextView()
    view.font = .preferredFont(forTextStyle: .body)
    view.textContainerInset = .zero
    view.contentInsetAdjustmentBehavior = .never
    view.textContainer.lineFragmentPadding = 0

    // Empty collapsed composer (1-line cap): never scrolls, bounces, or shows an indicator.
    _ = collapsed.measureSize(width: 240, uiView: view)
    #expect(!view.isScrollEnabled)
    #expect(!view.bounces)
    #expect(!view.alwaysBounceVertical)
    #expect(!view.showsVerticalScrollIndicator)

    // Short expanded draft (within 6-line cap): still non-scrolling.
    text = "One\nTwo\nThree"
    let expandedShort = ComposerTextInput(
      text: Binding(get: { text }, set: { text = $0 }),
      isFocused: Binding(get: { focused }, set: { focused = $0 }),
      expanded: true,
      onImagePaste: { _ in }
    )
    _ = expandedShort.measureSize(width: 240, uiView: view)
    #expect(!view.isScrollEnabled)
    #expect(!view.bounces)
    #expect(!view.alwaysBounceVertical)
    #expect(!view.showsVerticalScrollIndicator)

    // Long expanded draft (8 lines past the 6-line cap): scrolling, bounce, and indicator turn on,
    // and pinsToEnd scrolls to the bottom on the very first programmatic overflow pass.
    text = (1...8).map { "Line \($0)" }.joined(separator: "\n")
    let expandedLong = ComposerTextInput(
      text: Binding(get: { text }, set: { text = $0 }),
      isFocused: Binding(get: { focused }, set: { focused = $0 }),
      expanded: true,
      onImagePaste: { _ in }
    )
    let longCapSize = expandedLong.measureSize(width: 240, uiView: view)
    view.frame = CGRect(origin: .zero, size: longCapSize)
    view.layoutIfNeeded()
    #expect(view.isScrollEnabled)
    #expect(view.bounces)
    #expect(!view.alwaysBounceVertical)
    #expect(view.showsVerticalScrollIndicator)
    let firstOverflowBottom = max(-view.adjustedContentInset.top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
    #expect(firstOverflowBottom > 10)
    #expect(abs(view.contentOffset.y - firstOverflowBottom) <= 0.5, "pinsToEnd pins to the bottom on the first programmatic overflow")

    // Clearing back to empty disables scrolling, bounce, and indicator again.
    text = ""
    _ = collapsed.measureSize(width: 240, uiView: view)
    #expect(!view.isScrollEnabled)
    #expect(!view.bounces)
    #expect(!view.alwaysBounceVertical)
    #expect(!view.showsVerticalScrollIndicator)

    // Typing past the 6-line cap scrolls the caret to the bottom and latches swipe ownership.
    focused = true
    let makeInput = {
      ComposerTextInput(
        text: Binding(get: { text }, set: { text = $0 }),
        isFocused: Binding(get: { focused }, set: { focused = $0 }),
        expanded: true,
        onImagePaste: { _ in }
      )
    }
    let coordinator = makeInput().makeCoordinator()
    view.delegate = coordinator
    let size0 = makeInput().measureSize(width: 240, uiView: view)
    view.frame = CGRect(origin: .zero, size: size0)
    view.layoutIfNeeded()
    let chunk = "Words that wrap past six composer lines when typed in the lab. "
    for _ in 0..<4 {
      view.insertText(chunk)
      let input = makeInput()
      input.configure(view, coordinator: coordinator)
      let nextSize = input.measureSize(width: 240, uiView: view)
      view.frame = CGRect(origin: .zero, size: nextSize)
      view.layoutIfNeeded()
    }
    #expect(view.isScrollEnabled)
    let tallOffset = view.contentOffset.y
    let tallContentHeight = view.contentSize.height
    #expect(tallOffset > -view.adjustedContentInset.top + 0.5, "offset=\(view.contentOffset.y) contentSize=\(view.contentSize.height) bounds=\(view.bounds.height)")

    // Deleting lines at the end of an overflowing draft shrinks contentSize and clamps contentOffset.y
    // to the new bottom, leaving no blank space below the last line.
    let kept = String(repeating: chunk, count: 3)
    view.text = kept
    view.selectedRange = NSRange(location: (kept as NSString).length, length: 0)
    coordinator.textViewDidChange(view)
    let shrunkSize = makeInput().measureSize(width: 240, uiView: view)
    view.frame = CGRect(origin: .zero, size: shrunkSize)
    view.layoutIfNeeded()
    #expect(view.isScrollEnabled)
    #expect(view.contentSize.height < tallContentHeight - 10)
    let shrunkBottom = max(-view.adjustedContentInset.top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
    #expect(shrunkBottom < tallOffset - 10)
    #expect(abs(view.contentOffset.y - shrunkBottom) <= 0.5, "Deleting lines at the end clamps contentOffset.y to the new bottom")

    // Mid-draft paste across the cap scrolls the caret into view on that pass (even though
    // textViewDidChangeSelection sees the caret before the end of the text).
    text = "First line\nTrailing line"
    view.text = text
    let twoLineSize = makeInput().measureSize(width: 240, uiView: view)
    view.frame = CGRect(origin: .zero, size: twoLineSize)
    view.layoutIfNeeded()
    #expect(!view.isScrollEnabled)
    view.selectedRange = NSRange(location: ("First line\n" as NSString).length, length: 0)
    coordinator.textViewDidChangeSelection(view)
    view.pasteText((1...7).map { "Inserted middle line \($0)" }.joined(separator: "\n") + "\n")
    coordinator.textViewDidChangeSelection(view)
    let midPasteSize = makeInput().measureSize(width: 240, uiView: view)
    view.frame = CGRect(origin: .zero, size: midPasteSize)
    view.layoutIfNeeded()
    #expect(view.isScrollEnabled)
    let caretEnd = try! #require(view.selectedTextRange?.end)
    let caret = view.caretRect(for: caretEnd)
    let visibleTop = view.contentOffset.y + view.adjustedContentInset.top
    let visibleBottom = view.contentOffset.y + view.bounds.height - view.adjustedContentInset.bottom
    #expect(view.contentOffset.y > 0.5, "Mid-draft paste across the cap scrolls down to keep the caret visible")
    #expect(caret.minY >= visibleTop - 2.5 && caret.maxY <= visibleBottom + 2.5, "Caret \(caret) is visible in \(visibleTop)...\(visibleBottom)")

    let ownership = ComposerSwipeOwnership()
    #expect(ownership.beganFocused(startLocation: CGPoint(x: 80, y: 40), isFocused: true))
    let yields = ownership.yields(startLocation: CGPoint(x: 80, y: 40), isFocused: true, yieldsNow: true)
    #expect(yields)
  }

  nonisolated private final class StackProbeResult: @unchecked Sendable {
    var stackSize: Int = 0
    var stackUsedBytes: Int = 0
    var sessionBodyType = ""
    var homeBodyType = ""
    var sessionBodyStride = 0
    var homeBodyStride = 0
  }

  nonisolated private static func runOneMegabyteStackProbe() -> StackProbeResult {
    let oneMegabyte = 1024 * 1024
    let box = StackProbeResult()
    var attr = pthread_attr_t()
    guard pthread_attr_init(&attr) == 0 else { return box }
    defer { pthread_attr_destroy(&attr) }
    guard pthread_attr_setstacksize(&attr, oneMegabyte) == 0 else { return box }

    let raw = Unmanaged.passRetained(box).toOpaque()
    var thread: pthread_t?
    let spawnRC = pthread_create(
      &thread,
      &attr,
      { arg -> UnsafeMutableRawPointer? in
        let selfThread = pthread_self()
        let stackTop = pthread_get_stackaddr_np(selfThread)
        var localAnchor: UInt8 = 0
        let result = Unmanaged<StackProbeResult>.fromOpaque(arg).takeRetainedValue()
        result.stackSize = pthread_get_stacksize_np(selfThread)
        result.sessionBodyType = String(reflecting: SessionView.Body.self)
        result.homeBodyType = String(reflecting: HomeView.Body.self)
        result.sessionBodyStride = MemoryLayout<SessionView.Body>.stride
        result.homeBodyStride = MemoryLayout<HomeView.Body>.stride
        withUnsafePointer(to: &localAnchor) { ptr in
          let topAddr = Int(bitPattern: stackTop)
          let curAddr = Int(bitPattern: ptr)
          result.stackUsedBytes = abs(topAddr - curAddr)
        }
        return nil
      },
      raw
    )
    if spawnRC == 0, let thread {
      _ = pthread_join(thread, nil)
    }
    return box
  }

  /// Devices give the main thread a 1 MB stack (simulators give 8 MB). Without
  /// `SWIFT_ENABLE_OPAQUE_TYPE_ERASURE`, decoding `SessionView` and `HomeView`
  /// opaque `some View` return types on first use overflows the 1 MB device
  /// stack (builds 332–333). Verify on a 1 MB pthread that the view body
  /// metadata resolves cleanly and stays erased, and that `Project.swift` and
  /// `project.pbxproj` keep `SWIFT_ENABLE_OPAQUE_TYPE_ERASURE` enabled.
  @MainActor @Test func sessionAndHomeViewTypeMetadataFitDeviceOneMegabyteStack() throws {
    let oneMegabyte = 1024 * 1024
    let box = Self.runOneMegabyteStackProbe()

    let maxStackWithGuardPages = oneMegabyte + 64 * 1024
    #expect(
      box.stackSize >= oneMegabyte && box.stackSize <= maxStackWithGuardPages,
      "Probe thread must enforce the ~1 MB iOS device main-thread stack limit (got \(box.stackSize))"
    )
    #expect(box.stackUsedBytes > 0 && box.stackUsedBytes < 128 * 1024)
    let erasedBodyTypes: Set<String> = ["SwiftUI.AnyView", "SwiftUI.DebugReplaceableView"]
    #expect(
      erasedBodyTypes.contains(box.sessionBodyType),
      "SessionView.Body must be erased via SWIFT_ENABLE_OPAQUE_TYPE_ERASURE (got \(box.sessionBodyType.prefix(160)))"
    )
    #expect(
      erasedBodyTypes.contains(box.homeBodyType),
      "HomeView.Body must be erased via SWIFT_ENABLE_OPAQUE_TYPE_ERASURE (got \(box.homeBodyType.prefix(160)))"
    )
    #expect(box.sessionBodyStride <= 64)
    #expect(box.homeBodyStride <= 64)

    // Guard Project.swift and project.pbxproj so SWIFT_ENABLE_OPAQUE_TYPE_ERASURE cannot be accidentally dropped.
    let repoRoot = try Self.resolveRepoRoot()
    let projectSpec = try String(contentsOf: repoRoot.appendingPathComponent("Project.swift"), encoding: .utf8)
    #expect(
      projectSpec.contains("opaqueTypeErasure: true")
        || projectSpec.contains("SWIFT_ENABLE_OPAQUE_TYPE_ERASURE")
    )
    let pbxproj = try String(
      contentsOf: repoRoot.appendingPathComponent("OpenCode.xcodeproj/project.pbxproj"),
      encoding: .utf8
    )
    let erasureCount = pbxproj.components(separatedBy: "SWIFT_ENABLE_OPAQUE_TYPE_ERASURE = YES;").count - 1
    #expect(erasureCount >= 2, "Both Debug and Release configurations of OpenCode must set SWIFT_ENABLE_OPAQUE_TYPE_ERASURE = YES")
  }

  static func resolveRepoRoot() throws -> URL {
    try OpenCodeTests.resolveRepoRoot()
  }

  @MainActor @Test func topEdgePocketStaysPinnedAndOpaqueAcrossKeyboardMoves() async throws {
    // UIKit's soft pocket draws the header's blur on iOS 27 only; iOS 26
    // draws our own (`SessionHeaderAppBlur`, outside the list), covered by
    // `KeyboardInsetLabTests`' frame trace.
    guard #available(iOS 27, *) else { return }
    let (controller, configuration, list, window) = try makeTranscriptListHarness(id: "pocket", snapshot: true)
    defer { window.isHidden = true }
    let root = UIViewController()
    let container = UIView(frame: window.bounds)
    root.view = container
    window.rootViewController = root

    root.addChild(controller)
    controller.view.frame = container.bounds
    container.addSubview(controller.view)
    controller.didMove(toParent: root)

    let headerContainer = UIView(frame: CGRect(x: 0, y: 0, width: container.bounds.width, height: 114))
    let interaction = UIScrollEdgeElementContainerInteraction()
    interaction.edge = .top
    interaction.scrollView = list
    headerContainer.addInteraction(interaction)
    container.addSubview(headerContainer)

    let top = SessionHeaderStyle.Resolved.TranscriptTop(
      contentTop: 60,
      systemEdge: .init(pocket: 52, isHard: false),
      revealDistance: 0
    )
    controller.update(configuration: configuration, composerHeight: 62, top: top, reduceMotion: false, jumpRequest: 0)
    container.layoutIfNeeded()
    list.layoutIfNeeded()
    list.contentOffset = CGPoint(x: 0, y: 400)
    list.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(80))

    func pocketMetrics() -> [(name: String, screenY: CGFloat, alpha: CGFloat)] {
      list.subviews
        .filter { !($0 is UICollectionReusableView) && abs($0.bounds.width - list.bounds.width) < 1 && abs($0.bounds.height - list.bounds.height) < 1 }
        .flatMap(\.subviews)
        .filter { $0.bounds.height > 0 }
        .compactMap { child in
          guard let screenY = TranscriptMotionTrace.screen(child.layer, in: window.layer)?.y else { return nil }
          let parentOpacity = (child.superview?.layer.presentation() ?? child.superview?.layer)?.opacity ?? 1
          let childOpacity = (child.layer.presentation() ?? child.layer).opacity
          return (String(describing: type(of: child)), screenY, CGFloat(parentOpacity * childOpacity))
        }
    }

    let initial = pocketMetrics()
    #expect(!initial.isEmpty)
    for item in initial {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) starts at top of screen")
      #expect(item.alpha >= 0.99, "\(item.name) starts opaque")
    }

    // Post a rising keyboard notification + composer focus expansion.
    let screenBounds = window.screen.coordinateSpace.bounds
    let shownKeyboard = CGRect(x: 0, y: screenBounds.height - 336, width: screenBounds.width, height: 336)
    let hiddenKeyboard = CGRect(x: 0, y: screenBounds.height, width: screenBounds.width, height: 336)
    defer {
      NotificationCenter.default.post(
        name: UIResponder.keyboardWillChangeFrameNotification,
        object: nil,
        userInfo: [
          UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
          UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
          UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
        ]
      )
    }
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: shownKeyboard,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.35,
        UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
      ]
    )
    controller.update(configuration: configuration, composerHeight: 97, top: top, reduceMotion: false, jumpRequest: 0)
    try await Task.sleep(for: .milliseconds(120))

    let duringRise = pocketMetrics()
    #expect(!duringRise.isEmpty)
    for item in duringRise {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) stays pinned at screenY=0 during keyboard rise (got \(item.screenY))")
      #expect(item.alpha >= 0.99, "\(item.name) stays opaque during keyboard rise (got \(item.alpha))")
    }

    try await Task.sleep(for: .milliseconds(300))
    let afterRise = pocketMetrics()
    for item in afterRise {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) stays pinned after keyboard rise")
      #expect(item.alpha >= 0.99, "\(item.name) stays opaque after keyboard rise")
    }

    // Post a falling keyboard notification + composer blur collapse.
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: hiddenKeyboard,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.35,
        UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
      ]
    )
    controller.update(configuration: configuration, composerHeight: 62, top: top, reduceMotion: false, jumpRequest: 0)
    try await Task.sleep(for: .milliseconds(120))

    let duringFall = pocketMetrics()
    #expect(!duringFall.isEmpty)
    for item in duringFall {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) stays pinned at screenY=0 during keyboard fall (got \(item.screenY))")
      #expect(item.alpha >= 0.99, "\(item.name) stays opaque during keyboard fall (got \(item.alpha))")
    }

    try await Task.sleep(for: .milliseconds(300))
    let afterFall = pocketMetrics()
    for item in afterFall {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) stays pinned after keyboard fall")
      #expect(item.alpha >= 0.99, "\(item.name) stays opaque after keyboard fall")
    }

    // Starting at the resting top (-adjustedContentInset.top) and rising under
    // the header turns the edge effect on immediately rather than waiting for
    // landing, and falling back to the top keeps it on while content is still
    // visually under the header.
    list.contentOffset = CGPoint(x: 0, y: -list.adjustedContentInset.top)
    list.layoutIfNeeded()
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: shownKeyboard,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.35,
        UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
      ]
    )
    try await Task.sleep(for: .milliseconds(120))
    for item in pocketMetrics() {
      #expect(abs(item.screenY) <= 0.5, "\(item.name) pinned when rising from top")
      #expect(item.alpha >= 0.99, "\(item.name) opaque when rising from top into pocket")
    }
    try await Task.sleep(for: .milliseconds(300))
  }

#if !APP_STORE
  @MainActor @Test func variableBlurKeepsTintSubviewsHiddenAcrossAppearanceThemeAndContrastTraitChanges() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    let root = UIViewController()
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    let view = VariableBlurView()
    view.frame = CGRect(x: 0, y: 0, width: 402, height: 130)
    let ramp = (0...32).map { 1 - Double($0) / 32 }
    view.update(radius: 8, strengths: ramp)
    root.view.addSubview(view)
    root.view.layoutIfNeeded()

    func assertTintHiddenAndFilterAttached(_ label: String) throws {
      let backdrop = try #require(view.subviews.first?.layer)
      let tintSubviews = view.subviews.dropFirst().filter { $0 !== view.contentView }
      #expect(!tintSubviews.isEmpty, "\(label): UIVisualEffectView creates its tint subview")
      // Every OS keeps the tint at alpha 0; iOS 26 also hides it outright.
      var hidesOutright = false
      if #unavailable(iOS 27) { hidesOutright = true }
      for subview in tintSubviews {
        #expect(subview.alpha == 0 && (!hidesOutright || subview.isHidden), "\(label): tint subview stays hidden (alpha=\(subview.alpha), hidden=\(subview.isHidden))")
      }
      #expect((backdrop.filters?.first as? NSObject) === view.appliedFilter, "\(label): variableBlur filter stays attached")
    }

    try assertTintHiddenAndFilterAttached("initial")

    for style in [UIUserInterfaceStyle.dark, .light, .dark] {
      window.overrideUserInterfaceStyle = style
      window.traitOverrides.userInterfaceStyle = style
      root.view.setNeedsLayout()
      root.view.layoutIfNeeded()
      try assertTintHiddenAndFilterAttached("style-\(style.rawValue)")
    }

    for theme in [AppTheme.system, .dracula, .catppuccin, .system] {
      window.traitOverrides.appTheme = theme
      root.view.setNeedsLayout()
      root.view.layoutIfNeeded()
      try assertTintHiddenAndFilterAttached("theme-\(theme.rawValue)")
    }

    for contrast in [UIAccessibilityContrast.high, .normal] {
      window.traitOverrides.accessibilityContrast = contrast
      root.view.setNeedsLayout()
      root.view.layoutIfNeeded()
      try assertTintHiddenAndFilterAttached("contrast-\(contrast.rawValue)")
    }
  }
#endif

  @MainActor @Test func transcriptListHidesTheSystemBottomEdgeEffectOnlyOnIOS26() throws {
    // iOS 27 keeps UIKit's bottom edge under the composer, as before the iOS 26 fix.
    var hidesBottomEdge = false
    if #unavailable(iOS 27) { hidesBottomEdge = true }
    let (controller, configuration, list, window) = try makeTranscriptListHarness(id: "bottom-edge", snapshot: true)
    defer { window.isHidden = true }

    let systemTop = SessionHeaderStyle.Resolved.TranscriptTop(
      contentTop: 60,
      systemEdge: .init(pocket: 52, isHard: false),
      revealDistance: 0
    )
    controller.update(configuration: configuration, composerHeight: 62, top: systemTop, reduceMotion: false, jumpRequest: 0)
    #expect(!list.topEdgeEffect.isHidden)
    #expect(list.bottomEdgeEffect.isHidden == hidesBottomEdge)

    let appBlurTop = SessionHeaderStyle.Resolved.TranscriptTop(
      contentTop: 60,
      systemEdge: nil,
      revealDistance: 24
    )
    controller.update(configuration: configuration, composerHeight: 62, top: appBlurTop, reduceMotion: false, jumpRequest: 0)
    #expect(list.topEdgeEffect.isHidden)
    #expect(list.bottomEdgeEffect.isHidden == hidesBottomEdge)
  }

  @Test func tuningTabsKeepTheirWholeHitTargetOnScreen() {
    let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    let layout = TuningPlacementLayout(safeArea: screen, screen: screen)
    for side in [TuningPlacement.Side.leading, .trailing] {
      let size = TuningPlacementLayout.tabSize
      let center = layout.center(TuningPlacement(side: side, isTucked: true), size: size)
      let target = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
      #expect(target.intersection(screen).width >= 44)
      #expect(side == .leading ? target.minX == 2 : target.maxX == screen.maxX - 2)
    }
  }
}

/// The header styles from `prototypes/header-blur`, kept as fixtures.
extension SessionHeaderStyle {
  enum Preset: CaseIterable {
    case a, c, d, f, g

    var style: SessionHeaderStyle { SessionHeaderStyle.preset(self) }
  }

  static func preset(_ preset: Preset) -> SessionHeaderStyle {
    switch preset {
    case .a:
      return SessionHeaderStyle(pocketExtension: 0)
    case .c:
      let fade = Appearance(opacity: 1, fadeStart: -20, fadeEnd: 38)
      return SessionHeaderStyle(pocketExtension: nil, light: fade, dark: fade)
    case .d:
      return SessionHeaderStyle(
        pocketExtension: 62,
        light: Appearance(opacity: 0.94, fadeStart: -38, fadeEnd: 56, blur: .regular),
        dark: Appearance(opacity: 0.9, fadeStart: -46, fadeEnd: 56, blur: .regular)
      )
    case .f:
      return SessionHeaderStyle(
        pocketExtension: 42,
        light: Appearance(opacity: 1, fadeStart: -2, fadeEnd: 46),
        dark: Appearance(opacity: 0.96, fadeStart: -21, fadeEnd: 36)
      )
    case .g:
      return SessionHeaderStyle(
        pocketExtension: 36,
        light: Appearance(opacity: 0.35, fadeStart: -18, fadeEnd: 36, blur: .thin),
        dark: Appearance(opacity: 0.92, fadeStart: -18, fadeEnd: 36, blur: .ultraThin)
      )
    }
  }
}
