import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The server's model or agent catalog changed (`model.updated`,
/// `provider.updated`, `agent.updated`): open screens in that folder read
/// theirs again, and screens elsewhere don't.
extension HomeFeatureTests {
  @Test
  func aCatalogChangeReachesOnlyScreensInItsFolder() async {
    let session = testSession(directory: "/work/repo")
    var state = HomeFeature.State(
      server: testServer,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
    let reads = LockIsolated(0)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.modelCatalog = { _, _ in
        reads.withValue { $0 += 1 }
        return .init(models: [], defaultModel: nil)
      }
    }

    await store.send(.serverEvent(.catalogChanged(.models, directory: "/work/other")))
    #expect(reads.value == 0)

    await store.send(.serverEvent(.catalogChanged(.models, directory: "/work/repo")))
    await store.receive(\.sessionDetail.presented.catalogChanged) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
    }

    // Unscoped: every screen.
    await store.send(.serverEvent(.catalogChanged(.models, directory: nil)))
    await store.receive(\.sessionDetail.presented.catalogChanged) {
      $0.sessionDetail?.isLoadingModels = true
    }
    await store.receive(\.sessionDetail.presented.modelsResponse.success) {
      $0.sessionDetail?.isLoadingModels = false
    }
    #expect(reads.value == 2)
  }
}
