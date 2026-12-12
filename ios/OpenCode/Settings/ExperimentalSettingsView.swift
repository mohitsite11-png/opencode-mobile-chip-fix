import Sharing
import SwiftUI

/// Settings › Experimental: the experimental switches in open groups.
/// Opened for one experiment (What’s New), it scrolls to that row and
/// briefly highlights it.
struct ExperimentalSettingsView: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  var focus: ExperimentalFeature? = nil
  @State private var highlighted: ExperimentalFeature?
  @Shared(.experimental(.soundEffects)) private var soundEffects
  @Shared(.allExperiments) private var all
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ScrollViewReader { proxy in
      list.task {
        guard let focus else { return }
        // A frame for the list to lay out its rows first.
        await Task.yield()
        proxy.scrollTo(focus, anchor: .center)
        highlighted = focus
        try? await Task.sleep(for: .seconds(1.2)) // motion-allow: sleep-visual-timer -- the pointed-out row's tint holds before it fades
        withAnimation(Motion.dim.animation(.exit, reduceMotion: reduceMotion)) { highlighted = nil }
      }
    }
  }

  private var list: some View {
    List {
      Section {
        Toggle(isOn: Binding(get: { all }, set: { send(.allExperimentsChanged($0)) })) {
          ExperimentalRowLabel(title: "All Experiments", icon: SettingsIcon(symbol: "flask.fill", color: .gray))
        }
        .accessibilityIdentifier("experimental-all")
      } footer: {
        Text("Turns on new experiments as they arrive, but not ones that see your screen or listen in the background.")
      }
      section(.composer)
      section(.calls)
      Section {
        toggles(.drawer)
        if ExperimentalFeature.soundEffects.isActive(soundEffects) { SoundEffectsSettingsRows(send: send) }
      } header: {
        header(.drawer)
      }
      section(.transcript)
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Experimental")
    .screenName("Settings › Experimental")
    .navigationBarTitleDisplayMode(.inline)
  }

  /// Explicit sections, not a `ForEach` of them: a `ForEach` of sections
  /// with conditional content dropped rows on iOS 27.
  private func section(_ group: ExperimentalGroup) -> some View {
    Section {
      toggles(group)
    } header: {
      header(group)
    }
  }

  /// A lone row needs no title over it.
  @ViewBuilder private func header(_ group: ExperimentalGroup) -> some View {
    if group.features.count > 1 { Text(group.title) }
  }

  private func toggles(_ group: ExperimentalGroup) -> some View {
    ForEach(group.features) { feature in
      ExperimentalFeatureToggle(feature: feature, send: send)
        .focusable(feature, highlighted: highlighted)
    }
  }
}

/// Settings' Experimental row, with how many experiments were turned on
/// (“2 On”), or “All On” while All Experiments is.
struct ExperimentalSettingsRow: View {
  @Shared(.allExperiments) private var all

  var body: some View {
    let on = ExperimentalGroup.allCases.flatMap(\.features).count(where: \.isTurnedOn)
    SettingsRow("Experimental", symbol: "flask.fill", color: .gray, value: all ? "All On" : on == 0 ? nil : "\(on) On")
  }
}

/// One experiment's switch: its tinted symbol, title, and a few words.
struct ExperimentalFeatureToggle: View {
  let feature: ExperimentalFeature
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Shared private var enabled: Bool

  init(feature: ExperimentalFeature, send: @escaping (HomeFeature.SettingsAction) -> Void = { _ in }) {
    self.feature = feature
    self.send = send
    _enabled = Shared(.experimental(feature))
  }

  var body: some View {
    Toggle(isOn: Binding(get: { enabled }, set: { send(.experimentalFeatureChanged(feature, $0)) })) {
      ExperimentalRowLabel(
        title: feature.title, summary: feature.summary,
        icon: SettingsIcon(symbol: feature.systemImage, color: feature.group?.color ?? .indigo)
      )
    }
    .accessibilityIdentifier("experimental-\(feature.rawValue)")
  }
}

/// A switch's tinted symbol, title, and any few words on one line.
private struct ExperimentalRowLabel: View {
  let title: String
  var summary: String? = nil
  let icon: SettingsIcon

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        if let summary {
          Text(summary)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
    } icon: {
      icon
    }
  }
}

private extension View {
  /// A row What’s New can scroll to, tinted while it’s pointed out.
  func focusable(_ feature: ExperimentalFeature, highlighted: ExperimentalFeature?) -> some View {
    id(feature)
      .listRowBackground(highlighted == feature ? Color.accentColor.opacity(0.18) : nil)
  }
}

extension ExperimentalGroup {
  var color: Color {
    switch self {
    case .composer: .blue
    case .calls: .green
    case .transcript: .orange
    case .drawer: .purple
    }
  }
}

private extension ExperimentalFeature {
  /// On: what the Settings row counts.
  var isTurnedOn: Bool { Shared(.experimental(self)).wrappedValue }
}
