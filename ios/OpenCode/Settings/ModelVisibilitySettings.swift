import ComposableArchitecture
import SwiftUI

/// Settings › Models (Hide Unused Models, OC-510): which of this server's
/// models the Today and Sheet pickers list, kept on this iPhone per server
/// (`modelVisibilityByServer`).
@Reducer
struct ModelVisibilitySettingsFeature {
  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var models: [OpenCodeModel] = []
    var isLoading = false
    var loadError: String?
    @Shared(.modelVisibilityByServer) var visibilityByServer: [String: ModelVisibility]

    init(server: OpenCodeServer) {
      self.server = server
    }

    var visibility: ModelVisibility {
      visibilityByServer[server.persistenceID] ?? ModelVisibility()
    }

    /// Providers in the order the server lists them.
    var providers: [Provider] {
      var order: [String] = []
      var byProvider: [String: [OpenCodeModel]] = [:]
      for model in models {
        if byProvider[model.providerID] == nil { order.append(model.providerID) }
        byProvider[model.providerID, default: []].append(model)
      }
      return order.map { Provider(id: $0, models: byProvider[$0] ?? []) }
    }

    func provider(_ id: String) -> Provider? { providers.first { $0.id == id } }

    /// Choices naming models or providers the server no longer offers.
    /// Empty until a catalog has loaded, so a failed read never marks
    /// everything stale.
    var staleEntries: ModelVisibility.StaleEntries {
      guard !models.isEmpty else { return .init() }
      return visibility.staleEntries(in: models)
    }

    /// “4 of 12”, or “Hidden” for a hidden provider.
    func summary(for provider: Provider) -> String {
      let visibility = visibility
      guard !visibility.hiddenProviderIDs.contains(provider.id) else { return "Hidden" }
      let shown = visibility.visible(models, keeping: nil).filter { $0.providerID == provider.id }.count
      return shown == provider.models.count ? "All" : "\(shown) of \(provider.models.count)"
    }
  }

  nonisolated struct Provider: Equatable, Identifiable, Sendable {
    var id: String
    var models: [OpenCodeModel]
    var title: String { ModelProviderGroup.title(for: id) }
    var canonicalID: String? { models.first?.canonicalProviderID }
  }

  enum Action: Equatable, Sendable {
    case task
    case modelsLoaded(Result<OpenCodeModelCatalog, OpenCodeClientError>)
    case modeChanged(ModelVisibility.Mode)
    case providerToggled(String, shown: Bool)
    case modelToggled(OpenCodeModel, on: Bool)
    case resetTapped
    case forgetUnavailableTapped
  }

  @Dependency(\.openCodeClient) var openCodeClient
  @Dependency(\.haptics) var haptics

  nonisolated private enum CancelID { case load }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        if state.models.isEmpty { state.isLoading = true }
        state.loadError = nil
        let server = state.server
        return .run { [openCodeClient] send in
          do throws(OpenCodeClientError) {
            await send(.modelsLoaded(.success(try await openCodeClient.modelCatalog(server, nil))))
          } catch {
            await send(.modelsLoaded(.failure(error)))
          }
        }
        .cancellable(id: CancelID.load, cancelInFlight: true)

      case let .modelsLoaded(.success(catalog)):
        state.isLoading = false
        if !catalog.models.isEmpty || state.models.isEmpty { state.models = catalog.models }
        return .none

      case let .modelsLoaded(.failure(error)):
        state.isLoading = false
        if state.models.isEmpty { state.loadError = error.localizedDescription }
        return .none

      case let .modeChanged(mode):
        return update(&state) { $0.mode = mode }

      case let .providerToggled(id, shown):
        return update(&state) { $0.setProvider(id, shown: shown) }

      case let .modelToggled(model, on):
        return update(&state) { $0.setModel(model, on: on) }

      case .forgetUnavailableTapped:
        let stale = state.staleEntries
        guard !stale.isEmpty else { return .none }
        haptics.play(.tap)
        return update(&state) { $0.forget(stale) }

      case .resetTapped:
        guard state.visibilityByServer[state.server.persistenceID] != nil else { return .none }
        haptics.play(.tap)
        let id = state.server.persistenceID
        state.$visibilityByServer.withLock { _ = $0.removeValue(forKey: id) }
        return .none
      }
    }
  }

  private func update(_ state: inout State, _ change: (inout ModelVisibility) -> Void) -> Effect<Action> {
    var next = state.visibility
    change(&next)
    guard next != state.visibility else { return .none }
    let id = state.server.persistenceID
    state.$visibilityByServer.withLock { $0[id] = next == ModelVisibility() ? nil : next }
    return .none
  }
}

struct ModelVisibilitySettingsView: View {
  @State private var store: StoreOf<ModelVisibilitySettingsFeature>

  init(server: OpenCodeServer) {
    _store = State(initialValue: Store(initialState: ModelVisibilitySettingsFeature.State(server: server)) {
      ModelVisibilitySettingsFeature()
    })
  }

  var body: some View {
    List {
      Section {
        Picker("Model Picker", selection: Binding(
          get: { store.visibility.mode },
          set: { store.send(.modeChanged($0)) }
        )) {
          Text("Hide").tag(ModelVisibility.Mode.hide)
          Text("Only Show").tag(ModelVisibility.Mode.onlyShow)
        }
        .pickerStyle(.segmented)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        .accessibilityIdentifier("model-visibility-mode")
      } footer: {
        Text(store.visibility.mode == .hide
          ? "Turn off models you never use. The model picker lists the rest."
          : "Turn on only the models you use. The model picker lists just those.")
      }

      Section("Providers") {
        ForEach(store.providers) { provider in
          NavigationLink {
            ModelVisibilityProviderView(store: store, providerID: provider.id)
          } label: {
            LabeledContent {
              Text(store.state.summary(for: provider))
            } label: {
              Label {
                Text(provider.title)
              } icon: {
                ProviderIcon(providerID: provider.id, canonical: provider.canonicalID)
                  .frame(width: 20, height: 20)
                  .foregroundStyle(.secondary)
              }
            }
          }
          .accessibilityIdentifier("model-visibility-provider-\(provider.id)")
        }
      }

      let stale = store.state.staleEntries
      if !stale.isEmpty {
        Section {
          ForEach(stale.all, id: \.self) { id in
            Text(id)
              .font(.subheadline.monospaced())
              .foregroundStyle(.secondary)
          }
          Button("Forget Unavailable Models") { store.send(.forgetUnavailableTapped) }
            .accessibilityIdentifier("model-visibility-forget-unavailable")
        } header: {
          Text("No Longer Offered")
        } footer: {
          Text("Your choices name these, but the server doesn’t offer them now.")
        }
      }

      if store.visibilityByServer[store.server.persistenceID] != nil {
        Section {
          Button("Show Every Model") { store.send(.resetTapped) }
            .accessibilityIdentifier("model-visibility-reset")
        }
      }
    }
    .overlay {
      if store.isLoading, store.models.isEmpty {
        ProgressView()
      } else if let error = store.loadError, store.models.isEmpty {
        ContentUnavailableView {
          Label("Couldn’t Load Models", systemImage: "exclamationmark.triangle")
        } description: {
          Text(error)
        } actions: {
          Button("Try Again") { store.send(.task) }
        }
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Models")
    .screenName("Settings › Models")
    .navigationBarTitleDisplayMode(.inline)
    .task { store.send(.task) }
  }
}

/// One provider's page: hide the whole provider, or switch its models.
struct ModelVisibilityProviderView: View {
  let store: StoreOf<ModelVisibilitySettingsFeature>
  let providerID: String
  @State private var filter = ""

  var body: some View {
    let provider = store.state.provider(providerID)
    let providerTitle = provider?.title ?? ModelProviderGroup.title(for: providerID)
    let visibility = store.visibility
    let providerShown = !visibility.hiddenProviderIDs.contains(providerID)
    let models = provider.map { ModelSearch.rank($0.models, query: filter) } ?? []
    List {
      if filter.isEmpty {
        Section {
          Toggle("Show \(providerTitle)", isOn: Binding(
            get: { providerShown },
            set: { store.send(.providerToggled(providerID, shown: $0)) }
          ))
          .accessibilityIdentifier("model-visibility-provider-toggle")
        } footer: {
          if !providerShown { Text("The model picker lists none of this provider’s models.") }
        }
      }
      Section {
        ForEach(models) { model in
          Toggle(model.name, isOn: Binding(
            get: { visibility.isModelOn(model) },
            set: { store.send(.modelToggled(model, on: $0)) }
          ))
          .accessibilityIdentifier("model-visibility-model-\(model.id)")
        }
      }
      .disabled(!providerShown)
    }
    .searchable(text: $filter, prompt: "Search Models")
    .listSectionSpacing(.compact)
    .navigationTitle(providerTitle)
    .navigationBarTitleDisplayMode(.inline)
  }
}
