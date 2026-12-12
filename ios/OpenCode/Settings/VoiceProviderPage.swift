import ComposableArchitecture
import SwiftUI

/// Settings › Voice's Voice Provider row: who runs calls, where, and
/// whether they can now. It opens the provider's page.
struct VoiceProviderSettingsRow: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void

  var body: some View {
    let active = store.providerCatalog.active
    NavigationLink {
      VoiceProviderDetailPage(store: store, send: send)
    } label: {
      HStack(spacing: 14) {
        VoiceProviderTile(option: active, size: VoiceProviderTunables.rowTile.value)
        VStack(alignment: .leading, spacing: 3) {
          Text("Voice Provider")
            .font(.footnote)
            .foregroundStyle(.secondary)
          Text(active.name)
            .font(.headline)
          VoiceProviderStatus(state: active.state)
            .font(.subheadline)
        }
      }
      .padding(.vertical, 6)
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Voice Provider")
      .accessibilityValue([active.name, active.state.label].compactMap { $0 }.joined(separator: ", "))
    }
    .accessibilityIdentifier("voice-provider-row")
  }
}

/// The provider calls use: who it is and where it runs, whether calls may
/// move on when it isn't ready, and the other providers to switch to.
struct VoiceProviderDetailPage: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void
  /// A failed call's card: Your OpenAI Account, pushed on arrival.
  var opensAccount = false
  @State private var showsUnavailable = false
  @State private var showsAccount = false
  @State private var openedAccount = false

  private var catalog: VoiceProviderCatalog { store.providerCatalog }

  var body: some View {
    let active = catalog.active
    List {
      Section {
        VoiceProviderHeader(
          tile: VoiceProviderTile(option: active, size: VoiceProviderTunables.headerTile.value),
          title: active.title, subtitle: active.brand == nil ? nil : "On \(active.placeName)", state: active.state
        )
      }
#if !APP_STORE
      if active.place == .phone {
        Section {
          accountLink {
            LabeledContent("API Key", value: store.keyBadgeTitle)
          }
        }
      }
#endif
      Section {
        Toggle("Choose Automatically", isOn: Binding(
          get: { catalog.isAutomatic },
          set: { use($0 ? nil : active) }
        ))
        .accessibilityIdentifier("voice-provider-automatic")
      } footer: {
        Text("When \(active.placeName) isn’t ready, calls use another provider that is.")
      }
      Section("Other Providers") {
        ForEach(catalog.others) { other in
          VoiceProviderListRow(option: other, showsStatus: false) {
            Button("Use") { use(other) }
              .buttonStyle(.bordered)
              .buttonBorderShape(.capsule)
              .controlSize(.small)
              .frame(minHeight: 44)
              .accessibilityLabel("Use \(other.name)")
              .accessibilityIdentifier("voice-provider-use")
          }
        }
#if !APP_STORE
        if active.place != .phone {
          accountLink {
            VoiceProviderListRow(option: catalog.account, showsStatus: catalog.account.isReady) {
              if !catalog.account.isReady {
                Text("Set Up")
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
#endif
        if !catalog.unavailable.isEmpty {
          DisclosureGroup(isExpanded: $showsUnavailable) {
            ForEach(catalog.unavailable) { other in
              VoiceProviderListRow(option: other) { EmptyView() }
            }
          } label: {
            Text("\(catalog.unavailable.count) Not Available")
              .foregroundStyle(.secondary)
              .padding(.leading, VoiceProviderTunables.listTile.value + 12)
          }
          .accessibilityIdentifier("voice-provider-unavailable")
        }
      }
    }
    .contentMargins(.top, 8, for: .scrollContent)
    .navigationTitle("Voice Provider")
    .navigationBarTitleDisplayMode(.inline)
    .screenName("Settings › Voice › Voice Provider")
#if APP_STORE
    .onAppear { store.send(.providerPageAppeared) }
#else
    .navigationDestination(isPresented: $showsAccount) {
      VoiceProviderAccountPage(store: store, send: send)
    }
    .onAppear {
      store.send(.providerPageAppeared)
      guard opensAccount, !openedAccount else { return }
      openedAccount = true
      showsAccount = true
    }
#endif
  }

#if !APP_STORE
  private func accountLink(@ViewBuilder label: () -> some View) -> some View {
    NavigationLink {
      VoiceProviderAccountPage(store: store, send: send)
    } label: {
      label()
    }
    .accessibilityIdentifier("voice-provider-account")
  }
#endif

  /// Stores `option` as the person's pick, or Automatic when nil.
  private func use(_ option: VoiceProviderOption?) {
    guard let option else {
      if store.serverVoiceProvider != .openAI { send(.serverVoiceProviderChanged(.openAI)) }
      send(.voiceServerChanged(.automatic))
      return
    }
    if option.provider != store.serverVoiceProvider {
      send(.serverVoiceProviderChanged(option.provider))
    }
    send(.voiceServerChanged(option.choice))
  }
}

#if !APP_STORE
/// Your OpenAI Account, on this iPhone: the one place its key appears.
struct VoiceProviderAccountPage: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void

  /// Picked outright, not by Automatic.
  private var isPicked: Bool { store.voiceServer == .phone }

  var body: some View {
    List {
      Section {
        VoiceProviderHeader(
          tile: VoiceProviderTile(kind: .openAIAccount, size: VoiceProviderTunables.headerTile.value),
          title: "Your OpenAI Account", subtitle: "On This iPhone", state: nil
        )
      }
      Section {
        // The key, revealed or about to be, out of every screenshot.
        VoiceKeyEditor(store: store, send: send)
          .hidesFromScreenshots()
      } footer: {
        Text("Calls from this iPhone use your OpenAI account instead of a server.")
      }
      if store.hasOpenAIKey, !isPicked {
        Section {
          Button("Use for Calls") { send(.voiceServerChanged(.phone)) }
            .accessibilityIdentifier("voice-provider-account-use")
        }
      }
    }
    .contentMargins(.top, 8, for: .scrollContent)
    .navigationTitle("Your Account")
    .navigationBarTitleDisplayMode(.inline)
    .screenName("Settings › Voice › Your OpenAI Account")
  }
}
#endif

/// A provider page's header: its tile, name, where it runs and its state.
private struct VoiceProviderHeader: View {
  let tile: VoiceProviderTile
  let title: String
  let subtitle: String?
  let state: VoiceProviderState?

  var body: some View {
    VStack(spacing: 0) {
      tile
      Text(title)
        .font(.title2.weight(.semibold))
        .multilineTextAlignment(.center)
        .padding(.top, 14)
        .accessibilityAddTraits(.isHeader)
      if let subtitle {
        Text(subtitle)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.top, 2)
      }
      if let state, state != .unknown {
        VoiceProviderStatus(state: state, prominent: true)
          .padding(.top, 12)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 4)
    .listRowBackground(Color.clear)
    .accessibilityElement(children: .combine)
  }
}

/// A provider in a list: its tile, name and where it runs, then a trailing
/// accessory. A server that can't run calls shows its name and why.
private struct VoiceProviderListRow<Accessory: View>: View {
  let option: VoiceProviderOption
  var showsStatus = true
  @ViewBuilder var accessory: () -> Accessory

  private var isAvailable: Bool { option.brand != nil }

  var body: some View {
    HStack(spacing: 12) {
      VoiceProviderTile(option: option, size: VoiceProviderTunables.listTile.value)
        .opacity(isAvailable ? 1 : VoiceProviderTunables.unavailableOpacity.value)
      VStack(alignment: .leading, spacing: 2) {
        Text(option.title)
          .foregroundStyle(isAvailable ? .primary : .secondary)
        if isAvailable {
          Text(option.subtitle)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 8)
      if showsStatus {
        VoiceProviderStatus(state: option.state)
          .font(.subheadline)
      }
      accessory()
    }
    .frame(minHeight: 44)
    .contentShape(.rect)
  }
}
