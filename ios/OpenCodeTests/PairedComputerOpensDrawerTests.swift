import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A computer paired for the first time opens the drawer on its sessions so
/// the person can pick one; nothing is opened for them.
@MainActor
struct PairedComputerOpensDrawerTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval, parentID: String? = nil) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "web", directory: "/web",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: 1_000, viewedMilliseconds: 1_000,
      parentID: parentID
    )
  }

  private func home(_ sessions: [OpenCodeSession]) -> HomeFeature.State {
    let projects = sessions.isEmpty ? [] : [OpenCodeProject(id: "web", name: "web", directory: "/web")]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: sessions, activeSessionIDs: []))
    state.connectionStatus = .connected
    return state
  }

  private func store(_ state: HomeFeature.State) -> TestStoreOf<HomeFeature> {
    TestStore(initialState: state) { HomeFeature() }
  }

  @Test func opensTheDrawerAndPicksNothing() async {
    let store = store(home([session("old", updated: 10), session("recent", updated: 30)]))
    await store.send(.pairedComputerOpened) {
      $0.drawerOpenRequest = $0.detailGeneration
    }
    #expect(store.state.opensDrawerForPairing)
    await store.send(.drawerOpenRequestHandled) {
      $0.drawerOpenRequest = nil
    }
    #expect(store.state.sessionDetail?.isDraft == true)
  }

  /// New Session before the view opens the drawer: the request is dropped,
  /// so the drawer never opens over the fresh draft.
  @Test func aNewSessionBeforeTheDrawerOpensDropsIt() async {
    let store = store(home([session("recent", updated: 30)]))
    await store.send(.pairedComputerOpened) {
      $0.drawerOpenRequest = $0.detailGeneration
    }
    await store.send(.newSessionTapped) {
      $0.sessionDetail = $0.makeDraft(reason: "you tapped New Session")
      $0.drawerOpenRequest = nil
    }
    #expect(!store.state.opensDrawerForPairing)
  }

  /// Settings shown before the view opens the drawer drops the request too.
  @Test func settingsBeforeTheDrawerOpensDropsIt() async {
    let store = store(home([session("recent", updated: 30)]))
    await store.send(.pairedComputerOpened) {
      $0.drawerOpenRequest = $0.detailGeneration
    }
    await store.send(.settingsTapped) {
      $0.showSettings()
      $0.drawerOpenRequest = nil
      $0.syncTranscriptCover()
    }
    #expect(!store.state.opensDrawerForPairing)
  }

  @Test func noSessionsKeepsTheDraft() async {
    let store = store(home([]))
    await store.send(.pairedComputerOpened)
  }

  @Test func onlySubagentsKeepsTheDraft() async {
    let store = store(home([session("child", updated: 40, parentID: "gone")]))
    await store.send(.pairedComputerOpened)
  }

  @Test func aSessionAlreadyOnScreenStays() async {
    let old = session("old", updated: 10)
    var state = home([old, session("recent", updated: 30)])
    state.sessionDetail = state.makeDetail(for: old, cachedItems: [])
    let store = store(state)
    await store.send(.pairedComputerOpened)
  }

  /// Anything presented over Home or its draft, or any move off it, means
  /// the drawer no longer applies.
  @Test func anythingPresentedOrNavigatedMeansTheDrawerNoLongerApplies() {
    var base = home([session("recent", updated: 30)])
    base.drawerOpenRequest = base.detailGeneration
    #expect(base.opensDrawerForPairing)
    let pushed = session("child", updated: 40, parentID: "recent")
    let changes: [(String, (inout HomeFeature.State) -> Void)] = [
      ("navigated", { $0.detailGeneration += 1 }),
      ("Catch Up", { $0.catchUp = .init(queue: ["recent"], returnSessionID: nil) }),
      ("Settings", { $0.isSettingsShown = true }),
      ("What’s New", { $0.whatsNew.isPresented = true }),
      ("delete confirmation", { $0.pendingDeletion = $0.sessions.first }),
      ("tap in flight", { $0.selectedTranscriptFetch = .init(sessionID: "recent", transition: $0.detailGeneration) }),
      ("push pending", { $0.pendingSubagentPush = pushed }),
      ("model picker", { $0.sessionDetail?.activePicker = .model }),
      ("requests sheet", { $0.sessionDetail?.activePicker = .requests }),
      ("call", { let call = VoiceFeature.State(server: $0.server, draftDirectory: "/web", model: nil); $0.sessionDetail?.voice = call }),
      ("browser", { $0.sessionDetail?.browser.pageID = UUID() }),
    ]
    for (name, change) in changes {
      var state = base
      change(&state)
      #expect(!state.opensDrawerForPairing, "\(name)")
    }
  }
}
