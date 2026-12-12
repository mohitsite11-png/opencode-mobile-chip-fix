import ComposableArchitecture
import SwiftUI

struct ModelListEmptyState: View {
  let store: StoreOf<SessionFeature>
  var includesLoadError = true

  var body: some View {
    if store.isFilteringModels {
      ContentUnavailableView.search(text: store.modelFilter)
    } else if includesLoadError, let error = store.modelsLoadError {
      ContentUnavailableView {
        Label("Couldn’t Load Models", systemImage: "exclamationmark.triangle")
      } description: {
        Text(error)
      } actions: {
        Button("Try Again") { store.send(.modelListOpened) }
      }
    } else {
      ContentUnavailableView(
        "No Models",
        systemImage: "cpu",
        description: Text("Connect a provider in OpenCode on your computer, then try again.")
      )
    }
  }
}

