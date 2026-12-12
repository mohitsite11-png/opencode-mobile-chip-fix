import ComposableArchitecture
import Foundation
import Sharing
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct ThemePaletteTests {
  @Test func allCuratedThemesResolveLightAndDarkPalettes() {
    #expect(AppTheme.allCases.map(\.rawValue) == [
      "system", "oc-2", "tokyonight", "catppuccin", "dracula", "rosepine", "github",
    ])

    for theme in AppTheme.allCases {
      let definition = ThemePalette.definition(for: theme)
      #expect(definition.id == theme)
      #expect(!definition.title.isEmpty)

      // Light canvas is lighter than dark canvas in every theme.
      #expect(
        definition.light.canvas.relativeLuminance > definition.dark.canvas.relativeLuminance,
        "Expected \(theme.title) light canvas to have higher luminance than dark canvas"
      )
    }
  }

  @Test func bodyTextContrastAgainstCanvasExceedsWCAGAAInEveryThemeAndVariant() {
    let defaultBodyTone = TranscriptTunables.bodyTone.defaultValue
    for theme in AppTheme.allCases {
      let definition = ThemePalette.definition(for: theme)
      for (mode, variant) in [("light", definition.light), ("dark", definition.dark)] {
        let fullContrast = variant.text.contrastRatio(against: variant.canvas)
        #expect(
          fullContrast >= 4.5,
          "\(theme.title) (\(mode)) full body text contrast \(fullContrast) is below 4.5:1"
        )

        let tonedContrast = variant.text.contrastRatio(against: variant.canvas, opacity: defaultBodyTone)
        #expect(
          tonedContrast >= 4.5,
          "\(theme.title) (\(mode)) toned body text (\(defaultBodyTone)) contrast \(tonedContrast) is below 4.5:1"
        )

        let oklabBodyContrast = variant.bodyText.contrastRatio(against: variant.canvas)
        #expect(
          oklabBodyContrast >= 4.5,
          "\(theme.title) (\(mode)) OKLab-mixed bodyText contrast \(oklabBodyContrast) is below 4.5:1"
        )

        let strongContrast = variant.textStrong.contrastRatio(against: variant.canvas)
        #expect(
          strongContrast >= 4.5,
          "\(theme.title) (\(mode)) strong text contrast \(strongContrast) is below 4.5:1"
        )

        let bubbleContrast = variant.text.contrastRatio(against: variant.userBubble)
        #expect(
          bubbleContrast >= 4.5,
          "\(theme.title) (\(mode)) user bubble text contrast \(bubbleContrast) is below 4.5:1"
        )

        let bandContrast = variant.text.contrastRatio(against: variant.codeBand)
        #expect(
          bandContrast >= 4.5,
          "\(theme.title) (\(mode)) code band text contrast \(bandContrast) is below 4.5:1"
        )
      }
    }
  }

  @Test func oklchDerivedSwatchesAndDiffsHaveConsistentPerceptualLightnessAndHue() {
    for theme in AppTheme.allCases where theme != .system {
      let def = ThemePalette.definition(for: theme)

      // Dark swatch accent dot sits at L ~= 0.78; light swatch accent dot sits at L ~= 0.52.
      #expect(abs(def.dark.swatchAccent.oklch.L - 0.78) < 0.015, "\(theme.title) dark swatchAccent L=\(def.dark.swatchAccent.oklch.L)")
      #expect(abs(def.light.swatchAccent.oklch.L - 0.52) < 0.015, "\(theme.title) light swatchAccent L=\(def.light.swatchAccent.oklch.L)")

      // Swatch ring maintains a crisp perceptual lightness step from swatchCanvas, and the
      // three ThemeSwatchTile palette dots (swatchCanvas, swatchAccent, syntaxKeyword) are distinct.
      #expect(def.dark.swatchRing.oklch.L - def.dark.swatchCanvas.oklch.L >= 0.18)
      #expect(def.light.swatchCanvas.oklch.L - def.light.swatchRing.oklch.L >= 0.14)
      for variant in [def.light, def.dark] {
        #expect(variant.swatchCanvas != variant.swatchAccent)
        #expect(variant.swatchCanvas != variant.syntaxKeyword)
        #expect(variant.swatchAccent != variant.syntaxKeyword)
      }

      // Diff added/removed text maintains >= 4.5:1 contrast over both codeBand and diff fills.
      for (mode, variant) in [("light", def.light), ("dark", def.dark)] {
        #expect(
          variant.diffAddedText.contrastRatio(against: variant.codeBand) >= 4.5,
          "\(theme.title) (\(mode)) diffAddedText vs codeBand < 4.5:1"
        )
        #expect(
          variant.diffRemovedText.contrastRatio(against: variant.codeBand) >= 4.5,
          "\(theme.title) (\(mode)) diffRemovedText vs codeBand < 4.5:1"
        )
      }

      // OKLab mixing interpolates lightness linearly between canvas and text.
      let mixed = def.dark.canvas.mixedInOklab(toward: def.dark.text, weight: 0.5)
      let expectedL = 0.5 * (def.dark.canvas.oklab.L + def.dark.text.oklab.L)
      #expect(abs(mixed.oklab.L - expectedL) < 0.005)
    }
  }

  @Test func dynamicUIColorsResolveFromTraitCollectionAndRespectIncreaseContrast() {
    let systemDark = UITraitCollection(mutations: { traits in
      traits.userInterfaceStyle = .dark
      traits.appTheme = .system
    })
    #expect(
      ThemePalette.uiCanvas.resolvedColor(with: systemDark)
        == UIColor.systemBackground.resolvedColor(with: systemDark)
    )
    #expect(
      ThemePalette.uiUserBubble.resolvedColor(with: systemDark)
        == UIColor.secondarySystemBackground.resolvedColor(with: systemDark)
    )

    let tokyoDark = UITraitCollection(mutations: { traits in
      traits.userInterfaceStyle = .dark
      traits.accessibilityContrast = .normal
      traits.appTheme = .tokyonight
    })
    let tokyoDarkHighContrast = UITraitCollection(mutations: { traits in
      traits.userInterfaceStyle = .dark
      traits.accessibilityContrast = .high
      traits.appTheme = .tokyonight
    })

    let variant = ThemePalette.tokyonight.dark
    #expect(ThemePalette.uiCanvas.resolvedColor(with: tokyoDark) == variant.canvas.uiColor)
    #expect(ThemePalette.uiUserBubble.resolvedColor(with: tokyoDark) == variant.userBubble.uiColor)
    #expect(ThemePalette.uiUserBubble.resolvedColor(with: tokyoDarkHighContrast) == variant.surfaceStrong.uiColor)
    #expect(ThemePalette.uiText.resolvedColor(with: tokyoDark) == variant.text.uiColor)
    #expect(ThemePalette.uiText.resolvedColor(with: tokyoDarkHighContrast) == variant.textStrong.uiColor)

    let window = UIWindow()
    #expect(window.traitCollection.appTheme == .system)
    window.traitOverrides.appTheme = .tokyonight
    #expect(window.traitCollection.appTheme == .tokyonight)
    ThemePalette.applyToWindows(theme: .catppuccin, colorScheme: .dark)
    ThemePalette.applyToWindows(theme: .system, colorScheme: .system)
  }

  @Test func appearanceSettingsActionsPersistViaSharedAndPlaySelectionHaptic() async {
    let recordedHaptics = LockIsolated<[String]>([])
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [], activeSessionIDs: [])
    )

    let store = TestStore(initialState: state) {
      HomeFeature()
    } withDependencies: {
      $0.haptics = .recording(recordedHaptics)
    }

    @Shared(.appTheme) var appTheme = .system
    @Shared(.appearanceColorScheme) var colorScheme = .system
    @Shared(.returnKeySends) var returnKeySends = false
    $appTheme.withLock { $0 = .system }
    $colorScheme.withLock { $0 = .system }
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }

    await store.send(.settings(.appThemeChanged(.tokyonight)))
    #expect(appTheme == .tokyonight)
    #expect(recordedHaptics.value == ["selection"])

    // Sending the same theme is a quiet no-op.
    await store.send(.settings(.appThemeChanged(.tokyonight)))
    #expect(recordedHaptics.value == ["selection"])

    await store.send(.settings(.appearanceColorSchemeChanged(.dark)))
    #expect(colorScheme == .dark)
    #expect(recordedHaptics.value == ["selection", "selection"])

    // Sending the same mode is a quiet no-op.
    await store.send(.settings(.appearanceColorSchemeChanged(.dark)))
    #expect(recordedHaptics.value == ["selection", "selection"])

    await store.send(.settings(.returnKeySendsChanged(false)))
    #expect(!returnKeySends)
    await store.send(.settings(.returnKeySendsChanged(false)))
    #expect(!returnKeySends)
    await store.send(.settings(.returnKeySendsChanged(true)))
    #expect(returnKeySends)

    let tuningStore = TuningStore(defaults: nil)
    let snapshot = TranscriptTunables.layoutSnapshot(in: tuningStore)
    #expect(snapshot.flowHalf == 8)
    #expect(snapshot.turnHalf == 12)
    #expect(snapshot.contentGutter == 16)
    #expect(snapshot.bubbleCornerRadius == 18)
    #expect(MarkdownStyle(store: tuningStore).paragraphGap == 16)

    $appTheme.withLock { $0 = .system }
    $colorScheme.withLock { $0 = .system }
    ThemePalette.applyToWindows(theme: .system, colorScheme: .system)
  }

  @Test func legacyTranscriptRhythmStorageIsCleanedUp() {
    let suiteName = "ai.opencode.tests.legacy-rhythm-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    defaults.set("comfortable", forKey: ThemePalette.legacyTranscriptRhythmStorageKey)
    #expect(defaults.string(forKey: ThemePalette.legacyTranscriptRhythmStorageKey) == "comfortable")

    ThemePalette.cleanUpLegacyStorage(in: defaults)
    #expect(defaults.object(forKey: ThemePalette.legacyTranscriptRhythmStorageKey) == nil)
  }

  @Test func settingsThemeSurfaceUpdatesAcrossThemesModesAndContrast() {
    let systemDark = SettingsThemeSurface(theme: .system, isDark: true)
    let tokyoDark = SettingsThemeSurface(theme: .tokyonight, isDark: true)
    let tokyoLight = SettingsThemeSurface(theme: .tokyonight, isDark: false)
    let tokyoHighContrast = SettingsThemeSurface(theme: .tokyonight, isDark: true, highContrast: true)

    #expect(systemDark != tokyoDark)
    #expect(tokyoDark != tokyoLight)
    #expect(tokyoDark != tokyoHighContrast)
    #expect(tokyoDark.groupedCanvas == ThemePalette.tokyonight.dark.canvas.color)
    #expect(tokyoDark.groupedCard == ThemePalette.tokyonight.dark.userBubble.color)
    #expect(tokyoHighContrast.groupedCard == ThemePalette.tokyonight.dark.surfaceStrong.color)
    #expect(tokyoLight.groupedCanvas == ThemePalette.tokyonight.light.canvasWeak.color)
    #expect(tokyoLight.groupedCard == ThemePalette.tokyonight.light.canvas.color)
  }

  @Test func appearanceTunablesRegisterSoftEdgeControls() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    AppearanceTunables.register(in: store)

    #expect(store.value(of: AppearanceTunables.softEdgeHeight) == 22)
    #expect(store.value(of: AppearanceTunables.softEdgeBlur) == 12)

    _ = store.set(AppearanceTunables.softEdgeHeight.key, to: .number(30))
    _ = store.set(AppearanceTunables.softEdgeBlur.key, to: .number(8.5))
    #expect(store.value(of: AppearanceTunables.softEdgeHeight) == 30)
    #expect(store.value(of: AppearanceTunables.softEdgeBlur) == 8.5)
  }
}
