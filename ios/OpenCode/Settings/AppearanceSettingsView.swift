import ComposableArchitecture
import Sharing
import SwiftUI

/// Live tunables for the `Settings › Appearance › Themes` split-stage soft scroll edge.
nonisolated enum AppearanceTunables {
  static let softEdgeHeight = Tunable<CGFloat>("settings.themes.softEdgeHeight", "Soft edge feather (pt)", default: 22, in: 8...64, step: 2)
  static let softEdgeBlur = Tunable<CGFloat>("settings.themes.softEdgeBlur", "Soft edge blur", default: 12, in: 0...24, step: 0.5)

  static func register(in store: TuningStore = .shared) {
    store.register(softEdgeHeight, softEdgeBlur)
  }
}

/// Settings → Appearance: System / Light / Dark mode override and a nested
/// `Theme` row with a three-dot palette swatch that pushes `ThemesSettingsView`
/// (`Settings › Appearance › Themes`).
struct AppearanceSettingsView: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Shared(.appTheme) private var appTheme = .system
  @Shared(.appearanceColorScheme) private var appearanceColorScheme = .system
  @Environment(\.colorScheme) private var systemColorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  init(send: @escaping (HomeFeature.SettingsAction) -> Void = { _ in }) {
    self.send = send
    if TuningAccess.isAvailable {
      AppearanceTunables.register()
    }
  }

  private var surface: SettingsThemeSurface {
    SettingsThemeSurface(
      theme: appTheme,
      appearance: appearanceColorScheme,
      system: systemColorScheme,
      contrast: contrast
    )
  }

  private var activeDefinition: ThemeDefinition {
    ThemePalette.definition(for: appTheme)
  }

  private var modeSelection: Binding<AppearanceColorScheme> {
    Binding(
      get: { appearanceColorScheme },
      set: { next in
        withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) {
          send(.appearanceColorSchemeChanged(next))
        }
      }
    )
  }

  var body: some View {
    List {
      Section {
        Picker("Mode", selection: modeSelection) {
          ForEach(AppearanceColorScheme.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("appearance-mode-picker")
        .listRowBackground(surface.groupedCard)
      } header: {
        Text("Mode")
          .foregroundStyle(surface.secondaryText)
      }

      Section {
        NavigationLink {
          ThemesSettingsView(send: send)
        } label: {
          Group {
            if dynamicTypeSize.isAccessibilitySize {
              VStack(alignment: .leading, spacing: 6) {
                Text("Theme")
                  .foregroundStyle(surface.primaryText)

                HStack(spacing: 8) {
                  ThemeSwatchTile(
                    definition: activeDefinition,
                    isDark: surface.isDark,
                    size: .compact,
                    cardBackground: surface.groupedCard
                  )
                  .accessibilityHidden(true)

                  Text(appTheme.title)
                    .foregroundStyle(surface.secondaryText)
                }
              }
            } else {
              HStack(spacing: 12) {
                Text("Theme")
                  .foregroundStyle(surface.primaryText)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                  ThemeSwatchTile(
                    definition: activeDefinition,
                    isDark: surface.isDark,
                    size: .compact,
                    cardBackground: surface.groupedCard
                  )
                  .accessibilityHidden(true)

                  Text(appTheme.title)
                    .foregroundStyle(surface.secondaryText)
                    .lineLimit(1)
                }
              }
            }
          }
          .frame(minHeight: 44)
          .contentShape(.rect)
        }
        .listRowBackground(surface.groupedCard)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Theme")
        .accessibilityValue(appTheme.title)
        .accessibilityIdentifier("appearance-themes-row")
      } header: {
        Text("Theme")
          .foregroundStyle(surface.secondaryText)
      }
    }
    .listSectionSpacing(.compact)
    .scrollContentBackground(.hidden)
    .background(surface.groupedCanvas.ignoresSafeArea())
    .tint(surface.accent)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: surface)
    .tuningContext(.settings)
    .navigationTitle("Appearance")
    .screenName("Settings › Appearance")
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// Settings → Appearance → Themes (D-109 Split + D-110 Palette Dots):
/// top session canvas is edge-to-edge in the theme's own background while the
/// curated theme list scrolls independently below across a soft scroll edge.
struct ThemesSettingsView: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Shared(.appTheme) private var appTheme = .system
  @Shared(.appearanceColorScheme) private var appearanceColorScheme = .system
  @Environment(\.colorScheme) private var systemColorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.accessibilityReduceTransparency) private var reducedTransparency

  init(send: @escaping (HomeFeature.SettingsAction) -> Void = { _ in }) {
    self.send = send
    if TuningAccess.isAvailable {
      AppearanceTunables.register()
    }
  }

  private var surface: SettingsThemeSurface {
    SettingsThemeSurface(
      theme: appTheme,
      appearance: appearanceColorScheme,
      system: systemColorScheme,
      contrast: contrast
    )
  }

  var body: some View {
    List {
      Section {
        ForEach(AppTheme.allCases) { theme in
          let definition = ThemePalette.definition(for: theme)
          ThemeOptionRow(
            theme: theme,
            definition: definition,
            surface: surface,
            isSelected: appTheme == theme,
            action: {
              withAnimation(Motion.swap.animation(reduceMotion: reducedMotion)) {
                send(.appThemeChanged(theme))
              }
            }
          )
          .listRowBackground(surface.groupedCard)
          .listRowSeparatorTint(surface.border)
        }
      }
    }
    .listSectionSpacing(.compact)
    .contentMargins(.top, 4, for: .scrollContent)
    .scrollContentBackground(.hidden)
    .scrollEdgeEffectHidden(true, for: .top)
    .background(surface.groupedCanvas.ignoresSafeArea())
    .safeAreaInset(edge: .top, spacing: 0) {
      pinnedPreviewHeader
    }
    .tint(surface.accent)
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: surface)
    .tuningContext(.settings)
    .navigationTitle("Themes")
    .screenName("Settings › Appearance › Themes")
    .navigationBarTitleDisplayMode(.inline)
  }

  private var pinnedPreviewHeader: some View {
    let feather = AppearanceTunables.softEdgeHeight.value
    let blurRadius = AppearanceTunables.softEdgeBlur.value
    let opaque = reducedTransparency || contrast == .increased
    return AppearanceTranscriptPreview(surface: surface)
      .padding(.top, -6)
      .padding(.bottom, 14)
      .background { Color.clear.contentShape(.rect) }
      .background(alignment: .top) {
        ThemesSoftEdgeBackdrop(
          topBackground: surface.variant.canvas.color,
          bottomBackground: surface.groupedCanvas,
          bottomInset: 14,
          feather: feather,
          blurRadius: blurRadius,
          opaque: opaque
        )
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("appearance-pinned-preview-header")
  }
}

/// Soft scroll-edge backdrop behind the pinned split preview:
/// full `topBackground` through `fadeOrigin`, then a progressive `VariableBlurView`
/// (`DrawerEdgeBlur`) over just the `bottomInset + span` band and a smoothstep
/// `LinearGradient` easing to transparent over `feather` pt below the preview
/// content so scrolling theme rows dissolve before reaching the preview.
private struct ThemesSoftEdgeBackdrop: View {
  let topBackground: Color
  let bottomBackground: Color
  let bottomInset: CGFloat
  let feather: CGFloat
  let blurRadius: CGFloat
  let opaque: Bool

  var body: some View {
    GeometryReader { proxy in
      let header = max(proxy.size.height, 1)
      let fadeOrigin = max(header - bottomInset, 1)
      let span = opaque ? 0 : max(feather, 1)
      let blurBand = bottomInset + span
      let total = fadeOrigin + blurBand
      let splitStop = min(max(fadeOrigin / total, 0), 1)
      let blurFadeStart = min(max(bottomInset / max(blurBand, 1), 0), 1)
      ZStack(alignment: .top) {
        topBackground
          .frame(height: 180)
          .offset(y: -180)
        if opaque {
          topBackground
            .frame(height: header)
        } else {
          DrawerEdgeBlur(
            fadeStart: blurFadeStart,
            height: blurBand,
            radius: blurRadius,
            curve: .smoothstep,
            edge: .top
          )
          .frame(height: blurBand)
          .offset(y: fadeOrigin)
          LinearGradient(
            stops: Self.stops(
              topBackground: topBackground,
              bottomBackground: bottomBackground,
              splitStop: splitStop
            ),
            startPoint: .top,
            endPoint: .bottom
          )
        }
      }
      .frame(height: total, alignment: .top)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private static func stops(
    topBackground: Color,
    bottomBackground: Color,
    splitStop: CGFloat
  ) -> [Gradient.Stop] {
    var stops: [Gradient.Stop] = [
      .init(color: topBackground, location: 0),
      .init(color: topBackground, location: splitStop),
    ]
    let span = max(1 - splitStop, 0.001)
    for step in 1...8 {
      let t = CGFloat(step) / 8
      let ease = Double(1 - t * t * (3 - 2 * t))
      stops.append(.init(color: bottomBackground.opacity(ease), location: splitStop + span * t))
    }
    return stops
  }
}

private struct ThemeOptionRow: View {
  let theme: AppTheme
  let definition: ThemeDefinition
  let surface: SettingsThemeSurface
  let isSelected: Bool
  let action: () -> Void
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  private var activeVariant: ThemeVariant {
    definition.variant(isDark: surface.isDark)
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        ThemeSwatchTile(
          definition: definition,
          isDark: surface.isDark,
          size: .regular,
          cardBackground: surface.groupedCard
        )
        .accessibilityHidden(true)

        Text(theme.title)
          .font(.body.weight(isSelected ? .semibold : .regular))
          .foregroundStyle(surface.primaryText)
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

        Spacer(minLength: 8)

        Group {
          if isSelected {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 20, weight: .semibold))
              .symbolRenderingMode(.hierarchical)
              .foregroundStyle(activeVariant.swatchAccent.color)
          } else {
            Circle()
              .strokeBorder(surface.tertiaryText.opacity(0.65), lineWidth: 1.5)
              .frame(width: 20, height: 20)
          }
        }
        .accessibilityHidden(true)
      }
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(theme.title)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    .accessibilityIdentifier("appearance-theme-\(theme.rawValue)")
  }
}

/// Renders the three overlapping palette dots (canvas, accent, syntax) with card
/// knockout rings (D-110 Palette Dots).
struct ThemeSwatchTile: View {
  enum Size {
    case regular
    case compact

    var dotSize: CGFloat { self == .regular ? 13 : 10.5 }
    var step: CGFloat { self == .regular ? 8.5 : 7 }
    var frameHeight: CGFloat { self == .regular ? 29 : 24 }
  }

  let definition: ThemeDefinition
  let isDark: Bool
  var size: Size = .regular
  var cardBackground: Color = .clear

  private var activeVariant: ThemeVariant {
    definition.variant(isDark: isDark)
  }

  var body: some View {
    let dotSize = size.dotSize
    let step = size.step
    let knockout = cardBackground == .clear ? activeVariant.swatchCanvas.color : cardBackground
    let colors: [(fill: Color, ring: Color)] = [
      (activeVariant.swatchCanvas.color, activeVariant.swatchRing.color.opacity(0.95)),
      (activeVariant.swatchAccent.color, activeVariant.swatchRing.color.opacity(0.35)),
      (activeVariant.syntaxKeyword.color, activeVariant.swatchRing.color.opacity(0.35)),
    ]
    ZStack(alignment: .leading) {
      ForEach(Array(colors.enumerated()), id: \.offset) { index, item in
        Circle()
          .fill(item.fill)
          .frame(width: dotSize, height: dotSize)
          .overlay {
            Circle()
              .strokeBorder(item.ring, lineWidth: index == 0 ? 1 : 0.5)
          }
          .background {
            Circle()
              .fill(knockout)
              .frame(width: dotSize + 3, height: dotSize + 3)
          }
          .offset(x: CGFloat(index) * step)
          .zIndex(Double(index))
      }
    }
    .frame(width: dotSize + step * 2, height: size.frameHeight, alignment: .leading)
  }
}

/// Renders an actual slice of the session timeline edge-to-edge using `TranscriptMessageRow`
/// (`TranscriptUserMessageView` for the user bubble and `TranscriptEntryView` /
/// `MarkdownBlocksView` / `MarkdownBlockView` for the assistant Markdown with
/// inline code, link, and `MarkdownBand` code block) at real transcript spacing
/// and sizes (D-109 Split).
private struct AppearanceTranscriptPreview: View {
  let surface: SettingsThemeSurface

  private static let previewServer = OpenCodeServer(
    url: "http://127.0.0.1:4096",
    username: "opencode",
    password: ""
  )
  private static let previewTuning = TranscriptLayoutTuning()
  private static let previewEntries: [TranscriptEntry] = [
    .userGroup(
      id: "msg_preview_user",
      items: [
        .userText(
          id: "msg_preview_user",
          text: "Help me improve the session screen. Show me what you find and explain the changes."
        )
      ],
      startsTurn: false
    ),
    .single(
      .assistantMarkdown(
        id: "msg_preview_assistant",
        blocks: OpenCodeMarkdownBlock.blocks(
          from: """
          I found the layout issue in `SessionView.swift`. The transcript and composer share the available height, so the keyboard is a useful stress test.

          ```swift
          struct SessionSummary: Equatable {
            var title: String
            var isRunning: Bool
            var detail = "A deliberately long line to inspect horizontal scrolling on a narrow phone display"
          }
          ```
          """
        )
      )
    ),
  ]

  @State private var disclosure = TranscriptDisclosureState()

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Self.previewEntries) { entry in
        TranscriptMessageRow(
          rowID: entry.id,
          entry: entry,
          queued: nil,
          server: Self.previewServer,
          sessionID: nil,
          directory: nil,
          onPreviewImage: { _ in },
          onOpenFile: { _ in },
          disclosure: disclosure,
          send: { _ in }
        )
        .padding(.horizontal, TranscriptMetrics.contentGutter)
        .readableColumn()
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.transcriptLayoutTuning, Self.previewTuning)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .dynamicTypeSize(...DynamicTypeSize.xLarge)
    .environment(\.appTheme, surface.theme)
    .environment(\.colorScheme, surface.isDark ? .dark : .light)
    .id(surface)
    .transition(.opacity)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Transcript preview")
    .accessibilityValue(surface.theme.title)
    .accessibilityIdentifier("appearance-transcript-preview")
  }
}

private extension SettingsThemeSurface {
  /// The surface Settings › Appearance and its Themes page paint with, from
  /// the theme choice and the environment both pages read.
  init(theme: AppTheme, appearance: AppearanceColorScheme, system: ColorScheme, contrast: ColorSchemeContrast) {
    let isDark = switch appearance {
    case .system: system == .dark
    case .light: false
    case .dark: true
    }
    self.init(theme: theme, isDark: isDark, highContrast: contrast == .increased)
  }
}
