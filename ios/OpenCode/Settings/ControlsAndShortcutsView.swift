import AppIntents
import ComposableArchitecture
import SwiftUI

/// The root's row into Controls & Shortcuts, in both builds.
struct ControlsAndShortcutsSettingsRow: View {
  var body: some View {
    NavigationLink {
      ControlsAndShortcutsView()
    } label: {
      SettingsRow("Controls & Shortcuts", symbol: "switch.2", color: .gray)
    }
    .accessibilityIdentifier("settings-controls-and-shortcuts")
  }
}

/// Settings › Controls & Shortcuts (docs/system-integrations.md): where to
/// find each control, Live Activity, Siri phrase and share target the app
/// ships, so nothing is only in the binary. Nothing here is behind
/// Experimental or left out of the App Store build.
struct ControlsAndShortcutsView: View {
  @State private var storeSlot = MadeOnce<StoreOf<ControlsAndShortcutsFeature>>()

  private var store: StoreOf<ControlsAndShortcutsFeature> {
    storeSlot.make {
      Store(initialState: ControlsAndShortcutsFeature.State()) { ControlsAndShortcutsFeature() }
    }
  }

  var body: some View {
    List {
      Section {
      } footer: {
        Text("OpenCode has no Home Screen widgets. Its widget extension adds the controls and Live Activities below.")
          .accessibilityIdentifier("controls-widget-note")
      }
      controlsSection
      addControlSection
      liveActivitiesSection
      siriSection
      Section("Share") {
        FeatureRow(
          "Share Sheet", symbol: "square.and.arrow.up", color: .blue,
          detail: "Share from Photos, Safari or Files, then choose OpenCode to send it to a session."
        )
      }
      Section {
        Button { store.send(.notificationSettingsTapped) } label: {
          SettingsRow("Notification Settings", symbol: "bell.badge.fill", color: .red)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("controls-notification-settings")
      } header: {
        Text("Notifications")
      } footer: {
        Text("Opens OpenCode’s notifications in iOS Settings.")
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Controls & Shortcuts")
    .screenName("Settings › Controls & Shortcuts")
    .navigationBarTitleDisplayMode(.inline)
    .task { await store.send(.task).finish() }
    .onDisappear { store.send(.disappeared) }
  }

  private var controlsSection: some View {
    Section("Controls") {
      ForEach(OpenCodeControlInfo.all) { control in
        FeatureRow(control.title, symbol: control.symbol, color: tint(for: control), detail: control.summary)
      }
    }
  }

  private func tint(for control: OpenCodeControlInfo) -> Color {
    switch control.id {
    case OpenCodeControlKind.startCall: .indigo
    case OpenCodeControlKind.openSession: .teal
    default: .blue
    }
  }

  private var addControlSection: some View {
    Section {
      StepsRow("Control Center", symbol: "switch.2", color: .gray, steps: [
        "Swipe down from the top-right corner.",
        "Tap + at the top left, then Add a Control.",
        "Search for OpenCode and tap a control.",
      ])
      StepsRow("Lock Screen", symbol: "lock.iphone", color: .blue, steps: [
        "Touch and hold the Lock Screen, then tap Customize.",
        "Tap Lock Screen, then tap − on a control at the bottom.",
        "Tap + where it was, and search for OpenCode.",
      ])
      StepsRow("Action Button", symbol: "button.programmable", color: .orange, steps: [
        "Open Settings › Action Button.",
        "Swipe to Controls, then tap Choose a Control.",
        "Search for OpenCode and tap a control.",
      ])
    } header: {
      Text("Add a Control")
    } footer: {
      Text("The Action button is on iPhone 15 Pro and later.")
    }
  }

  private var liveActivitiesSection: some View {
    Section {
      Button {
        store.send(store.sample == .showing ? .endSampleTapped : .showSampleTapped)
      } label: {
        SettingsRow(
          store.sample == .showing ? "End Sample" : "Show a Sample",
          symbol: "platter.filled.top.iphone", color: .green
        )
      }
      .foregroundStyle(.primary)
      .disabled(!store.liveActivitiesEnabled || store.sample == .starting)
      .accessibilityIdentifier("controls-live-activity-sample")
      FeatureRow(
        "Dictation", symbol: "mic.fill", color: .red,
        detail: "Tap the mic to dictate, then lock iPhone or leave the app."
      )
      FeatureRow(
        "Voice Calls", symbol: "waveform", color: .indigo,
        detail: "During a call, lock iPhone or leave the app."
      )
    } header: {
      Text("Live Activities")
    } footer: {
      Text(sampleFooter)
        .accessibilityIdentifier("controls-live-activity-footer")
    }
  }

  private var sampleFooter: String {
    guard store.liveActivitiesEnabled else {
      return "Live Activities are off for OpenCode. Turn them on in Settings › Apps › OpenCode."
    }
    return switch store.sample {
    case .showing: "The sample is on the Lock Screen and in the Dynamic Island. It ends after a minute."
    case .failed: "Couldn’t show the sample. Try again in a moment."
    case .idle, .starting: "The sample shows on the Lock Screen and in the Dynamic Island for a minute."
    }
  }

  @ViewBuilder private var siriSection: some View {
    Section {
      // The App Shortcuts in AppShortcuts.swift that every build has, one
      // phrase each.
      FeatureRow("Ask OpenCode", symbol: "text.bubble", color: .blue, detail: "“Ask OpenCode”")
      FeatureRow("Start Voice Call", symbol: "waveform", color: .indigo, detail: "“Call OpenCode”")
      FeatureRow("New Session", symbol: "square.and.pencil", color: .blue, detail: "“New OpenCode session”")
      FeatureRow("Open Session", symbol: "bubble.left", color: .teal, detail: "“Open <session> in OpenCode”")
      FeatureRow(
        "Home Screen", symbol: "apps.iphone", color: .gray,
        detail: "Touch and hold the OpenCode icon for New Session and recent sessions."
      )
      FeatureRow(
        "Spotlight", symbol: "magnifyingglass", color: .gray,
        detail: "Search for a session’s title to open it."
      )
    } header: {
      Text("Siri & Shortcuts")
    } footer: {
      Text("Say a phrase to Siri, or add these actions in the Shortcuts app.")
    }
    Section {
      ShortcutsLink()
        .shortcutsLinkStyle(.automaticOutline)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        .accessibilityIdentifier("controls-shortcuts-link")
    }
  }
}

/// A row that only tells: icon, name and one line on where to find it.
private struct FeatureRow: View {
  let title: Text
  let symbol: String
  let color: Color
  let detail: Text

  init(_ title: LocalizedStringResource, symbol: String, color: Color, detail: LocalizedStringResource) {
    self.title = Text(title)
    self.symbol = symbol
    self.color = color
    self.detail = Text(detail)
  }

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        title
        detail
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    } icon: {
      SettingsIcon(symbol: symbol, color: color)
    }
    .accessibilityElement(children: .combine)
  }
}

/// Where a control goes, in numbered steps.
private struct StepsRow: View {
  let title: String
  let symbol: String
  let color: Color
  let steps: [String]

  init(_ title: String, symbol: String, color: Color, steps: [String]) {
    self.title = title
    self.symbol = symbol
    self.color = color
    self.steps = steps
  }

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(index + 1).")
              .monospacedDigit()
            Text(step)
          }
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }
    } icon: {
      SettingsIcon(symbol: symbol, color: color)
    }
    .accessibilityElement(children: .combine)
  }
}
