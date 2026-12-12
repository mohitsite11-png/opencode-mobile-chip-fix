import ComposableArchitecture
import SwiftUI

/// The playground's control bar: system controls on glass, nothing behind
/// them. Every button interrupts whatever is running.
struct OnboardingPlaygroundControls: View {
  @Bindable var store: StoreOf<OnboardingPlaygroundFeature>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  typealias Feature = OnboardingPlaygroundFeature

  var body: some View {
    GlassEffectContainer(spacing: 8) {
      VStack(spacing: 10) {
        Picker("Variant", selection: Binding(get: { store.variant }, set: { store.send(.variantChanged($0)) })) {
          ForEach(Feature.Variant.allCases) { variant in
            Text(variant.shortTitle).tag(variant).accessibilityLabel(variant.title)
          }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("onboarding-variant")

        ScrollView(.horizontal) {
          HStack(spacing: 8) {
            ForEach(Feature.Control.allCases) { control in
              phaseButton(control)
            }
          }
          .padding(.horizontal, 2)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()

        HStack(spacing: 8) {
          Picker("Reply Latency", selection: Binding(get: { store.latency }, set: { store.send(.latencyChanged($0)) })) {
            ForEach(Feature.Latency.allCases) { latency in
              Text(latency.title).tag(latency)
            }
          }
          .pickerStyle(.segmented)
          .accessibilityIdentifier("onboarding-latency")

          Menu {
            Picker("Server", selection: Binding(get: { store.failure }, set: { store.send(.failureChanged($0)) })) {
              Text("Answers").tag(Feature.Failure?.none)
              ForEach(Feature.Failure.allCases) { failure in
                Text(failure.title).tag(Feature.Failure?.some(failure))
              }
            }
          } label: {
            Label(store.failure?.title ?? "Answers", systemImage: store.failure == nil ? "checkmark.circle" : "exclamationmark.triangle")
              .font(.subheadline)
              .lineLimit(1)
          }
          .buttonStyle(.glass)
          .accessibilityLabel("Server")
          .accessibilityValue(store.failure?.title ?? "Answers")
          .accessibilityIdentifier("onboarding-failure")
        }

        HStack(spacing: 8) {
          Button("Replay", systemImage: "arrow.counterclockwise") { store.send(.replayTapped) }
            .buttonStyle(.glass)
            .accessibilityIdentifier("onboarding-replay")
          Spacer()
          Button("Hide Controls", systemImage: "chevron.down") {
            store.send(.controlsHiddenChanged(true), animation: OnboardingMotion.layout(reduceMotion))
          }
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .accessibilityIdentifier("onboarding-hide-controls")
          Button("Close Playground", systemImage: "xmark") { store.send(.closeTapped) }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityIdentifier("onboarding-close")
        }
      }
      .controlSize(.regular)
      .padding(.horizontal, 16)
      .padding(.top, 10)
      .padding(.bottom, 4)
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("onboarding-controls")
  }

  /// The button for what's on screen carries a lit dot and selection.
  private func phaseButton(_ control: Feature.Control) -> some View {
    let current = control == Self.control(for: store.phase)
    return Button { store.send(.controlTapped(control)) } label: {
      HStack(spacing: 6) {
        Circle()
          .frame(width: 6, height: 6)
          .opacity(current ? 1 : 0.18)
          .accessibilityHidden(true)
        Text(control.title)
      }
      .font(.subheadline.weight(.medium))
      .animation(OnboardingMotion.layout(reduceMotion), value: current)
    }
    .buttonStyle(.glass)
    .accessibilityIdentifier("onboarding-phase-\(control.rawValue)")
    .accessibilityAddTraits(current ? .isSelected : [])
  }

  static func control(for phase: Feature.Phase) -> Feature.Control {
    switch phase {
    case .welcome: .welcome
    case .story: .story
    case .camera: .camera
    case .waiting: .scan
    case .connected: .reply
    case .session: .firstSession
    case .failed: .fail
    }
  }
}
