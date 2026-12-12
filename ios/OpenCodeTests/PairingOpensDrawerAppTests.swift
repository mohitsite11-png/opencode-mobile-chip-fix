import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Pairing a computer for the first time opens the drawer on its sessions
/// once its list loads (the install's very first computer opens a ready
/// session instead: `FirstComputerPairingTests`); anything else keeps
/// today's landing.
@MainActor
struct PairingOpensDrawerAppTests {
  private let link = "http://10.0.10.26:4196/auth/connect/abc"
  private let paired = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.sig")
  /// What the link names before it's redeemed.
  private var unredeemed: OpenCodeServer { OpenCodeServer(url: paired.url, username: "opencode", password: "") }
  /// A computer saved before, sharing no address: the paired one is new,
  /// but not the install's first.
  private let elsewhere = OpenCodeServer(url: "http://10.0.0.9:4096", username: "opencode", password: "c")

  private var withAnotherComputer: AppFeature.State {
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [elsewhere] }
    return state
  }

  /// Each read waits for the test, so shared writes (saved servers, cached
  /// transcripts) land on the step that makes them.
  private struct Gates {
    let health = AsyncStream<Void>.makeStream()
    let transcript = AsyncStream<Void>.makeStream()
  }

  private func pairingStore(
    _ state: AppFeature.State? = nil,
    paired: OpenCodeServer,
    gates: Gates = Gates(),
    homeSnapshot: @escaping @Sendable () async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot
  ) -> TestStoreOf<AppFeature> {
    let initial = state ?? withAnotherComputer
    return TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in paired }
      let health = gates.health.stream
      $0.openCodeClient.health = { _ in for await _ in health { break } }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in try await homeSnapshot() }
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      // Only the session the person picks reads; a prefetch of another
      // fails quietly, so it sends nothing.
      let transcript = gates.transcript.stream
      $0.openCodeClient.transcript = { _, sessionID, _ throws(OpenCodeClientError) in
        guard sessionID == "older" else { throw OpenCodeClientError(message: "Not prefetched") }
        for await _ in transcript { break }
        return [.userText(id: "u1", text: "Hello")]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.uuid = .incrementing
    }
  }

  /// A list read that answers when the test releases it.
  private func gatedSnapshot(_ snapshot: OpenCodeHomeSnapshot) -> (
    read: @Sendable () async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot,
    release: AsyncStream<Void>.Continuation
  ) {
    let (stream, release) = AsyncStream<Void>.makeStream()
    return ({ () throws(OpenCodeClientError) in
      for await _ in stream { break }
      return snapshot
    }, release)
  }

  private func session(_ id: String, project: String, updated: TimeInterval) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: project, directory: "/\(project)",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
  }

  private var recentSnapshot: OpenCodeHomeSnapshot {
    OpenCodeHomeSnapshot(
      projects: [
        OpenCodeProject(id: "api", name: "api", directory: "/api"),
        OpenCodeProject(id: "web", name: "web", directory: "/web"),
      ],
      sessions: [session("older", project: "api", updated: 10), session("recent", project: "web", updated: 20)],
      activeSessionIDs: []
    )
  }

  /// Scan, redeem, probe: the steps every pairing takes before its list read.
  private func pairUntilListLoads(
    _ store: TestStoreOf<AppFeature>, _ gates: Gates, arrival: AppFeature.PairingArrival = .newComputer, saved: [OpenCodeServer]? = nil
  ) async {
    let saved = saved ?? [elsewhere]
    await store.send(.pairingCodeScanned(link)) {
      $0.connection = .pairing
      $0.connectionGeneration = 1
      $0.connectionAttempt = .init(id: 1, server: self.unredeemed)
    }
    await store.receive(\.pairingRedeemed) {
      $0.load(self.paired)
      $0.connection = .connecting
      $0.connectionGeneration = 2
      $0.connectionAttempt = .init(id: 2, server: self.paired, pairing: arrival)
    }
    gates.health.continuation.yield()
    await store.receive(\.healthResponse) {
      $0.connection = .loadingHome(self.paired)
      $0.$savedServer.withLock { $0 = self.paired }
      $0.$savedServers.withLock { $0 = [self.paired] + saved.filter { !self.paired.supersedes($0) } }
    }
  }

  /// Home lands on today's draft.
  private func landHome(_ state: inout AppFeature.State, _ snapshot: OpenCodeHomeSnapshot) {
    state.home = HomeFeature.State(server: paired, snapshot: snapshot)
    state.home?.persistSnapshot(at: Date(timeIntervalSince1970: 0))
    state.connection = .connected
    state.connectionAttempt = nil
  }

  private func receiveTranscript(_ store: TestStoreOf<AppFeature>, _ session: OpenCodeSession) async {
    let items: [OpenCodeTranscriptItem] = [.userText(id: "u1", text: "Hello")]
    await store.receive(\.home.selectedTranscriptResponse) {
      $0.home?.selectedTranscriptFetch = nil
      $0.home?.publishTranscript(sessionID: session.id, items: items)
      $0.home?.persistTranscriptCache(including: session.id)
      $0.home?.setSeenWatermark(SessionSeenWatermark(itemID: "u1", viewedMilliseconds: 1_000), for: session.id)
    }
    await store.receive(\.home.sessionDetail.presented.transcriptResponse) {
      $0.home?.sessionDetail?.initialTranscriptRequestIsExternal = false
      $0.home?.sessionDetail?.initialTranscriptIsFresh = true
      $0.home?.sessionDetail?.isLoading = false
      $0.home?.sessionDetail?.items = items
    }
    await store.receive(\.home.sessionDetail.presented.acceptedTranscriptUpdated)
  }

  @Test
  func pairingANewComputerOpensTheDrawerOnItsSessions() async {
    let snapshot = recentSnapshot
    let gates = Gates()
    let list = gatedSnapshot(snapshot)
    let store = pairingStore(paired: paired, gates: gates, homeSnapshot: list.read)
    await pairUntilListLoads(store, gates)
    list.release.yield()
    await store.receive(\.homeResponse) { self.landHome(&$0, snapshot) }
    await store.receive(\.home.pairedComputerOpened) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }
    #expect(store.state.home?.opensDrawerForPairing == true)
    // Nothing is picked: the person chooses from the drawer.
    #expect(store.state.home?.sessionDetail?.isDraft == true)
  }

  @Test
  func rePairingAKnownComputerDoesNotMoveThePerson() async {
    let saved = OpenCodeServer(url: paired.url, username: "opencode", password: "1780000000.old")
    var state = AppFeature.State()
    state.$savedServers.withLock { $0 = [saved] }
    let snapshot = recentSnapshot
    let gates = Gates()
    let list = gatedSnapshot(snapshot)
    let store = pairingStore(state, paired: paired, gates: gates, homeSnapshot: list.read)
    await pairUntilListLoads(store, gates, arrival: .knownComputer, saved: [saved])
    list.release.yield()
    await store.receive(\.homeResponse) { self.landHome(&$0, snapshot) }
    #expect(store.state.home?.sessionDetail?.isDraft == true)
    #expect(store.state.home?.drawerOpenRequest == nil)
  }

  @Test
  func aComputerSharingAnAddressWithASavedOneIsNotNew() {
    let saved = OpenCodeServer(url: "http://100.64.0.3:4096", username: "opencode", password: "a")
    let paired = OpenCodeServer(
      url: "http://192.168.1.10:4096", username: "opencode", password: "b", alternateURLs: ["http://100.64.0.3:4096"]
    )
    #expect(!paired.isNewComputer(among: [saved]))
    #expect(paired.isNewComputer(among: []))
    #expect(paired.isNewComputer(among: [OpenCodeServer(url: "http://10.0.0.9:4096", username: "opencode", password: "c")]))
  }

  @Test
  func aFailedListReadAfterPairingKeepsTodaysFailure() async {
    let gates = Gates()
    let store = pairingStore(paired: paired, gates: gates) { () throws(OpenCodeClientError) in
      throw OpenCodeClientError(message: "Couldn’t load projects and sessions")
    }
    await pairUntilListLoads(store, gates)
    await store.receive(\.homeResponse) {
      $0.connectionAttempt = nil
      $0.connection = .failed(
        message: "Couldn’t load projects and sessions",
        context: .init(server: self.paired, phase: .loadSessions, attempt: 2)
      )
    }
  }

  /// Cancelling ends the list read, and an answer that still arrives for
  /// that attempt can't open Home.
  @Test
  func cancellingWhileTheListLoadsOpensNothing() async {
    let cancelled = LockIsolated(false)
    let snapshot = recentSnapshot
    let gates = Gates()
    let store = pairingStore(paired: paired, gates: gates) { () throws(OpenCodeClientError) in
      await withTaskCancellationHandler {
        try? await Task.sleep(for: .seconds(60))
      } onCancel: {
        cancelled.setValue(true)
      }
      throw OpenCodeClientError(message: "Cancelled")
    }
    await pairUntilListLoads(store, gates)
    await store.send(.cancelEditingTapped) {
      $0.connection = .picking
      $0.connectionAttempt = nil
    }
    #expect(await eventually { cancelled.value })
    await store.send(.homeResponse(attemptID: 2, .success(snapshot)))
  }

  /// The person picks a session (from a notification, a link or the
  /// drawer) after the pairing asked for the drawer but before the view
  /// opened it: the request is dropped with the tap, so the drawer never
  /// opens over their session. A late list answer, or a late open, then
  /// doesn't rebuild Home, ask again, or move them.
  @Test
  func pickingASessionBeforeTheDrawerOpensDropsIt() async {
    let snapshot = recentSnapshot
    let older = snapshot.sessions[0]
    let gates = Gates()
    let list = gatedSnapshot(snapshot)
    let store = pairingStore(paired: paired, gates: gates, homeSnapshot: list.read)
    await pairUntilListLoads(store, gates)
    list.release.yield()
    await store.receive(\.homeResponse) { self.landHome(&$0, snapshot) }
    await store.receive(\.home.pairedComputerOpened) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }

    await store.send(.home(.sessionTapped(older.id))) {
      $0.$lastViewedSessionIDs.withLock { $0[self.paired.persistenceID] = older.id }
      let key = $0.home!.sessionKey(older.id)
      $0.home?.$sessionReadDates.withLock { $0[key] = older.updatedAt }
      let transition = $0.home!.detailGeneration
      $0.home?.markReadLocally(older)
      $0.home?.selectedTranscriptFetch = .init(sessionID: older.id, transition: transition)
      $0.home?.drawerOpenRequest = nil
    }
    #expect(store.state.home?.opensDrawerForPairing == false)
    await store.receive(\.home.sessionNavigationReady) {
      let detail = $0.home!.makeDetail(for: older, externalTranscript: true)
      $0.home?.sessionDetail = detail
      let transition = $0.home!.detailGeneration
      $0.home?.selectedTranscriptFetch?.transition = transition
    }
    await store.receive(\.home.viewAcknowledged)
    gates.transcript.continuation.yield()
    await receiveTranscript(store, older)

    await store.send(.homeResponse(attemptID: 2, .success(snapshot)))
    await store.send(.home(.pairedComputerOpened))
    #expect(store.state.home?.sessionDetail?.session?.id == older.id)
    #expect(store.state.home?.opensDrawerForPairing == false)
  }

  /// Pairs and lands Home with the drawer open asked for, not yet taken.
  private func landWithDrawerRequested() async -> TestStoreOf<AppFeature> {
    let snapshot = recentSnapshot
    let gates = Gates()
    let list = gatedSnapshot(snapshot)
    let store = pairingStore(paired: paired, gates: gates, homeSnapshot: list.read)
    await pairUntilListLoads(store, gates)
    list.release.yield()
    await store.receive(\.homeResponse) { self.landHome(&$0, snapshot) }
    await store.receive(\.home.pairedComputerOpened) {
      let generation = $0.home!.detailGeneration
      $0.home?.drawerOpenRequest = generation
    }
    return store
  }

  /// Another pairing link arrives before the view opens the drawer: its
  /// confirmation shows and the drawer never opens beneath it.
  @Test
  func aPairingLinkBeforeTheDrawerOpensDropsIt() async throws {
    let store = await landWithDrawerRequested()
    let raw = "http://10.0.10.27:4196/auth/connect/xyz"
    let link = try #require(OpenCodePairingLink.decode(raw)).normalizedForRedemption
    await store.send(.pairingURLOpened(try #require(URL(string: raw)))) {
      $0.pendingPairing = .init(id: UUID(0), link: link)
      $0.home?.drawerOpenRequest = nil
    }
    #expect(store.state.isPresentingAnything)
    await store.send(.pairingCancelled(id: UUID(0))) {
      $0.pendingPairing = nil
    }
    #expect(store.state.home?.opensDrawerForPairing == false)
  }

  /// A broken pairing link before the view opens the drawer: its error
  /// shows and the drawer never opens beneath it.
  @Test
  func aPairingErrorBeforeTheDrawerOpensDropsIt() async throws {
    let store = await landWithDrawerRequested()
    let url = try #require(URL(string: "https://opencode.abc123.opentunnel.xyz/auth/connect/bad!code"))
    await store.send(.pairingURLOpened(url)) {
      $0.pairingError = invalidPairingCodeMessage
      $0.home?.drawerOpenRequest = nil
    }
    #expect(store.state.isPresentingAnything)
    await store.send(.pairingErrorDismissed) {
      $0.pairingError = nil
    }
    #expect(store.state.home?.opensDrawerForPairing == false)
  }

  /// Every presentation the app, Home or the draft owns counts, so the
  /// drawer can't open under any of them.
  @Test
  func everyPresentationCountsAsPresentingAnything() {
    var base = AppFeature.State()
    base.home = HomeFeature.State(server: paired, snapshot: recentSnapshot)
    #expect(!base.isPresentingAnything)
    let link = OpenCodePairingLink.decode(self.link)!
    let changes: [(String, (inout AppFeature.State) -> Void)] = [
      ("server setup", { $0.isEditingServer = true }),
      ("scanner", { $0.isScanningPairingCode = true }),
      ("pairing confirmation", { $0.pendingPairing = .init(link: link) }),
      ("pairing error", { $0.pairingError = "x" }),
      ("share error", { $0.shareError = "x" }),
      ("notification error", { $0.notificationError = "x" }),
      ("system action error", { $0.systemActionError = "x" }),
      ("Catch Up", { $0.home?.catchUp = .init(queue: ["recent"], returnSessionID: nil) }),
      ("Settings", { $0.home?.isSettingsShown = true }),
      ("What’s New", { $0.home?.whatsNew.isPresented = true }),
      ("delete confirmation", { let s = $0.home?.sessions.first; $0.home?.pendingDeletion = s }),
      ("subagent push", { let s = $0.home?.sessions.first; $0.home?.pendingSubagentPush = s }),
      ("model picker", { $0.home?.sessionDetail?.activePicker = .model }),
      ("call", { let call = VoiceFeature.State(server: self.paired, draftDirectory: "/web", model: nil); $0.home?.sessionDetail?.voice = call }),
      ("browser", { $0.home?.sessionDetail?.browser.pageID = UUID() }),
    ]
    for (name, change) in changes {
      var state = base
      change(&state)
      #expect(state.isPresentingAnything, "\(name)")
    }
  }
}
