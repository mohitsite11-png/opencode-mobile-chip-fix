import ComposableArchitecture
import SwiftUI

#if !APP_STORE
struct PlaygroundsSettingsView: View {
  var send: (HomeFeature.SettingsAction) -> Void = { _ in }
  @Environment(\.tuningOverlay) private var tuningOverlay
  @Shared(.experimental(.welcomePreview)) private var welcomePreview

  var body: some View {
    List {
      Section {
        ForEach(TuningPlayground.allCases) { playground in
          Button {
            tuningOverlay.openPlayground(playground)
          } label: {
            SettingsRow(playground.title, symbol: playground.symbol, color: .orange)
          }
          .foregroundStyle(.primary)
          .accessibilityIdentifier("tuning-open-\(playground.rawValue)-playground")
        }
        Button {
          send(.onboardingPlaygroundOpened)
        } label: {
          SettingsRow("Onboarding", symbol: "dot.radiowaves.left.and.right", color: .indigo)
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("experimental-open-onboarding-playground")
      } footer: {
        Text("Try visual changes with built-in examples and no server.")
      }
      Section {
        ExperimentalFeatureToggle(feature: .welcomePreview, send: send)
        if ExperimentalFeature.welcomePreview.isActive(welcomePreview) {
          Button { send(.welcomeOpened) } label: {
            SettingsRow("Show Welcome", symbol: "hand.wave", color: .indigo)
          }
          .foregroundStyle(.primary)
          .accessibilityIdentifier("experimental-show-welcome")
        }
      } footer: {
        Text("The first-run welcome, shown before any server is paired.")
      }
    }
    .navigationTitle("Playgrounds")
    .screenName("Settings › Developer › Playgrounds")
    .navigationBarTitleDisplayMode(.inline)
  }
}
#endif
