import ComposableArchitecture
import Foundation
import Sharing
import Synchronization
import Testing
import QuartzCore
import SwiftUI
import UIKit
@testable import OpenCode

/// The drawer's per-frame and background work, counted so it can't creep
/// back: no list builds while the drawer is hidden, a handful of blur
/// filters per header reveal, no Home persistence on the main thread, and no
/// transcript read for a finger that scrolls the list.
@MainActor
struct DrawerPerfGateTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String, updated: TimeInterval, project: String = "p", directory: String = "/project") -> OpenCodeSession {
    OpenCodeSession(id: id, title: id, projectID: project, directory: directory, updatedAt: Date(timeIntervalSince1970: updated))
  }

  private func home(_ sessions: [OpenCodeSession], projects: [OpenCodeProject] = []) -> HomeFeature.State {
    withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: sessions, activeSessionIDs: []))
    }
  }

  private func list(_ state: HomeFeature.State) -> DrawerListController {
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    let controller = DrawerListController(
      store: Store(initialState: state) { HomeFeature() },
      pinDrag: DrawerPinDrag(),
      timeReveal: DrawerTimeReveal(),
      headerScroll: DrawerHeaderScrollState(),
      shortcutMotion: DrawerShortcutMotion(),
      serverSwap: ServerSwapMotion(),
      inputs: inputs,
      actions: DrawerListActions(select: { _ in }, menu: { _, _ in UIMenu(children: []) }, openCatchUp: {}, openWhatsNew: {})
    )
    controller.loadViewIfNeeded()
    return controller
  }

  // MARK: Drawer list

  /// Status changes while the drawer is shut only mark the list dirty; the
  /// drawer starting to show builds it once, with everything that changed.
  @Test func hiddenDrawerBuildsNothingUntilItShows() {
    let state = home((0..<20).map { session("s\($0)", updated: TimeInterval($0)) })
    let controller = list(state)
    let drawer = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
    controller.view.frame = drawer.bounds
    drawer.addSubview(controller.view)
    controller.view.layoutIfNeeded()
    #expect(controller.builds == 1, "The visible drawer builds its rows")

    drawer.isHidden = true
    for index in 0..<10 {
      state.$mutedSessionKeys.withLock { _ = $0.insert("\(server.persistenceID)|s\(index)") }
      controller.view.layoutIfNeeded()
    }
    #expect(controller.builds == 1, "Ten status changes on a shut drawer build nothing")

    drawer.isHidden = false
    NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: drawer)
    controller.view.layoutIfNeeded()
    #expect(controller.builds == 2, "Showing the drawer builds once, for all ten")
    #expect(controller.collectionView.numberOfItems(inSection: 2) >= 20, "Recents' twenty rows")

    // Another drawer showing leaves this one alone.
    drawer.isHidden = true
    state.$mutedSessionKeys.withLock { $0.removeAll() }
    NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: UIView())
    controller.view.layoutIfNeeded()
    #expect(controller.builds == 2)
  }

  /// A list made inside a shut drawer builds its rows once, on the turn
  /// after launch's first frame, so the first open has them.
  @Test func shutDrawerPrewarmsItsRowsOnce() async throws {
    let state = home((0..<8).map { session("s\($0)", updated: TimeInterval($0)) })
    let drawer = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
    drawer.isHidden = true
    let controller = list(state)
    controller.view.frame = drawer.bounds
    drawer.addSubview(controller.view)
    controller.view.layoutIfNeeded()
    #expect(controller.builds == 0, "Not during the frame that made it")
    try await Task.sleep(for: .milliseconds(50))
    #expect(controller.builds == 1, "Built once, still hidden")
    controller.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
    #expect(controller.builds == 1)
    #expect(controller.collectionView.numberOfItems(inSection: 2) >= 8)
  }

  /// Catch Up's row is in the list once the drawer shows, whether its
  /// sessions turned unread before the rows were built, while the drawer
  /// was shut, or with it open.
  @Test(arguments: ["visible", "prewarmed", "whileHidden"])
  func catchUpRowShowsWithTheDrawer(_ when: String) async throws {
    var state = home((0..<6).map { session("s\($0)", updated: TimeInterval($0)) })
    state.connectionStatus = .connected
    let keys = (0..<6).map { "\(server.persistenceID)|s\($0)" }
    if when == "whileHidden" { state.$mutedSessionKeys.withLock { $0 = Set(keys) } }
    defer { state.$mutedSessionKeys.withLock { $0 = [] } }
    let drawer = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
    drawer.isHidden = when != "visible"
    let controller = list(state)
    controller.view.frame = drawer.bounds
    drawer.addSubview(controller.view)
    controller.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(50))
    if when != "visible" {
      if when == "whileHidden" {
        state.$mutedSessionKeys.withLock { $0 = [] }
        controller.view.layoutIfNeeded()
      }
      drawer.isHidden = false
      NotificationCenter.default.post(name: DrawerListController.drawerWillShow, object: drawer)
      controller.view.layoutIfNeeded()
    }
    for _ in 0..<20 {
      try await Task.sleep(for: .milliseconds(50))
      controller.view.layoutIfNeeded()
    }
    #expect(controller.items.contains(.catchUp), "Catch Up above the sections (\(when))")
  }

  // MARK: Header blur

  /// Scrolling rows under the drawer's title reveals its blur: one filter
  /// per radius step, not one per half point scrolled (38 across the band).
  @Test func headerRevealAttachesAHandfulOfFilters() {
    #expect(VariableBlurView.drawnRadius(0) == 0)
    #expect(VariableBlurView.drawnRadius(2.5) == 2.5, "Full reveal draws the tuned radius exactly")
    #expect(VariableBlurView.drawnRadius(8) == 8)
    #expect(VariableBlurView.drawnRadius(1.13) == 1)
    let view = VariableBlurView()
    guard PrivateAPI.isVariableBlurAvailable else { return }
    let before = VariableBlurView.filtersAttached
    let strengths = DrawerEdgeBlur.strengths(fadeStart: 0.6, curve: .smoothstep)
    let band = DrawerTunables.fade.defaultValue
    let full = DrawerTunables.blurRadius.defaultValue
    var steps = 0
    for scrolled in stride(from: 0, through: band, by: 0.5) {
      view.update(radius: full * scrolled / band, strengths: strengths)
      steps += 1
    }
    for scrolled in stride(from: band, through: 0, by: -0.5) {
      view.update(radius: full * scrolled / band, strengths: strengths)
    }
    let attached = VariableBlurView.filtersAttached - before
    #expect(steps >= 38)
    // The mask once, then 0.5, 1, 1.5, 2, 2.5 up and back down.
    #expect(attached <= 11, "\(attached) filters for a reveal and back")
  }

  // MARK: Home persistence

  /// Home's snapshot and read dates change mid-reducer; the file is written
  /// later, off the main thread, newest value only. A load before the write
  /// reads the value waiting.
  @Test func homePersistenceWritesOffTheMainThread() async {
    let storage = FileStorage.inMemory
    let url = URL.cachesDirectory.appending(component: "home-snapshots.json")
    let writes = BackgroundFileWrites.liveValue
    let mainBefore = writes.counts().onMain
    await withDependencies {
      $0.defaultFileStorage = storage
    } operation: {
      @Shared(.cachedHomeSnapshots) var snapshots: [String: CachedHomeSnapshot]
      for index in 0..<20 {
        let cache = CachedHomeSnapshot(serverID: "s", snapshot: .init(projects: [], sessions: [session("s\(index)", updated: TimeInterval(index))], activeSessionIDs: []))
        $snapshots.withLock { $0["s"] = cache }
      }
      #expect(Self.stored(url, [String: CachedHomeSnapshot].self) == nil, "Nothing written on the main thread mid-change")
      let waiting = Self.loaded(BackgroundFileStorageKey<[String: CachedHomeSnapshot]>(url))
      #expect(waiting?["s"]?.snapshot.sessions.map(\.id) == ["s19"], "A fresh load reads the newest value waiting")

      await writes.flush()
      #expect(Self.stored(url, [String: CachedHomeSnapshot].self)?["s"]?.snapshot.sessions.map(\.id) == ["s19"], "The newest value is on disk")
      #expect(writes.counts().onMain == mainBefore, "No write ran on the main thread")
    }
  }

  private static func stored<Value: Codable & Sendable>(_ url: URL, _: Value.Type) -> Value? {
    let key: FileStorageKey<Value> = .fileStorage(url)
    return loaded(key)
  }

  private static func loaded<Key: SharedKey>(_ key: Key) -> Key.Value? {
    let value = Mutex<Key.Value?>(nil)
    key.load(context: .userInitiated, continuation: LoadContinuation("DrawerPerfGateTests") { result in
      if case let .success(.some(loaded)) = result { value.withLock { $0 = loaded } }
    })
    return value.withLock { $0 }
  }

  // MARK: Row press

  /// A finger that rests or taps reads the session's transcript ahead of
  /// the tap; one whose touch the list takes for a scroll never does.
  @Test func rowPressWaitsToSeeTheFingerIsntScrolling() async throws {
    let presses = Mutex(0)
    let coordinator = DrawerRowInteraction.Coordinator(row: DrawerRowInteraction(
      sessionID: "s",
      select: {},
      pressed: { presses.withLock { $0 += 1 } },
      menu: { UIMenu(children: []) },
      lifted: { _ in }
    ))
    let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 600))
    let row = DrawerRowInteraction.DrawerRowView(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
    list.addSubview(row)

    coordinator.touchBegan(in: row)
    #expect(presses.withLock { $0 } == 0, "Not on finger-down")
    coordinator.touchEnded(cancelled: true)
    try await Task.sleep(for: .milliseconds(150))
    #expect(presses.withLock { $0 } == 0, "A touch the scroll took reads nothing")

    coordinator.touchBegan(in: row)
    coordinator.touchEnded(cancelled: false)
    #expect(presses.withLock { $0 } == 1, "A tap reads at once")

    coordinator.touchBegan(in: row)
    try await Task.sleep(for: .milliseconds(150))
    #expect(presses.withLock { $0 } == 2, "A resting finger reads after the delay")
    coordinator.touchEnded(cancelled: false)
    #expect(presses.withLock { $0 } == 2, "Once")
  }

  // MARK: List model

  /// One pass over the sessions gives the same Pinned and Recents as before.
  @Test func drawerSessionsMatchPinsAndRecents() {
    let state = home([
      session("a", updated: 1), session("b", updated: 5), session("c", updated: 3), session("d", updated: 4),
    ])
    let prefix = server.persistenceID + "|"
    state.$pinnedSessionKeys.withLock { $0 = [prefix + "c", "other|b", prefix + "a"] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    let sections = state.drawerSessions
    #expect(sections.pinned.map(\.id) == ["c", "a"], "This server's pins, in pin order")
    #expect(sections.recents.map(\.id) == ["b", "d"], "The rest, newest first")
    #expect(state.pinnedSessions.map(\.id) == ["c", "a"])
    #expect(state.recentSessions.map(\.id) == ["b", "d"])
  }

  /// The indexed lookup resolves every session as the linear one does.
  @Test func projectLookupMatchesResolved() {
    let projects = [
      OpenCodeProject(id: "p1", name: "One", directory: "/one"),
      OpenCodeProject(id: "p2", name: "Two", directory: "/two"),
      OpenCodeProject(id: "p1", name: "Duplicate", directory: "/dup"),
    ]
    let sessions = [
      session("a", updated: 1, project: "p1", directory: "/elsewhere"),
      session("b", updated: 1, project: "global", directory: "/two"),
      session("c", updated: 1, project: "global", directory: "/nowhere/folder"),
      session("d", updated: 1, project: "p9", directory: "/dup"),
      session("e", updated: 1, project: "", directory: "/x/y"),
    ]
    let lookup = OpenCodeProject.Lookup(projects)
    for session in sessions {
      #expect(lookup.resolved(for: session) == OpenCodeProject.resolved(for: session, in: projects), "\(session.id)")
    }
  }

  @Test func driftFieldDrawsAtThreeQuartersDensityAndThirtyFPS() {
    #expect(CatchUpDriftRenderer.drawableScale(native: 3) == 2.25)
    #expect(CatchUpDriftRenderer.drawableScale(native: 2) == 1.5)
    #expect(CatchUpDriftRenderer.framesPerSecond == 30)
  }

  // MARK: Drawer at scale

  #if DEBUG
  /// A fling recycles cells across projects: each project's icon key (a
  /// SHA-256 of a data URI up to 64 KB) is hashed once, not once per cell,
  /// and a row whose selection or status changed doesn't lay its tile out
  /// again (which would throw away the rasterized bitmap).
  @Test func projectTilesHashEachIconOnceAndRedrawOnlyOnChange() {
    let run = UUID().uuidString
    let icon = "data:image/png;base64," + String(repeating: "A", count: 32_000)
    let projects = (0..<8).map { index in
      OpenCodeProject(id: "\(run)-\(index)", name: "P\(index)", directory: "/p\(index)", icon: .init(url: icon + "\(index)"))
    }
    let tiles = [DrawerListProjectTile(frame: CGRect(x: 0, y: 0, width: 20, height: 20)), DrawerListProjectTile(frame: CGRect(x: 0, y: 0, width: 20, height: 20))]
    let before = DrawerProjectIconRequests.made
    for row in 0..<100 {
      let tile = tiles[row % 2]
      tile.prepareForReuse()
      tile.configure(project: projects[row % 8], server: server, muted: false, side: 20, style: DrawerProjectTileStyle())
    }
    #expect(DrawerProjectIconRequests.made - before == 8, "One hash per project across 100 recycled rows")

    let tile = tiles[0]
    tile.configure(project: projects[0], server: server, muted: false, side: 20, style: DrawerProjectTileStyle())
    tile.layoutIfNeeded()
    tile.configure(project: projects[0], server: server, muted: true, side: 20, style: DrawerProjectTileStyle())
    #expect(!tile.layer.needsLayout(), "Muting dims the tile without laying it out again")
    #expect(abs(tile.alpha - 0.65) < 0.001)
    tile.configure(project: projects[0], server: server, muted: true, side: 24, style: DrawerProjectTileStyle())
    #expect(tile.layer.needsLayout(), "A new size lays it out")
    tile.layoutIfNeeded()
    tile.increasedContrast = true
    #expect(tile.layer.needsLayout(), "Increase Contrast redraws it")
  }

  /// A row's time is worked out with the calendar once per minute shown:
  /// the next build (a status flip, a keystroke) looks every one up.
  @Test func drawerBuildsWorkOutEachTimeOnce() {
    // Minutes this process hasn't shown, so the first build formats them all.
    let base = Date.now.addingTimeInterval(-Double(Int.random(in: 10_000...900_000)) * 60)
    let state = home((0..<200).map { session("s\($0)", updated: base.timeIntervalSince1970 - Double($0) * 61) })
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    let before = DrawerTimestamp.formatted
    let first = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    let afterFirst = DrawerTimestamp.formatted
    let second = DrawerListModel.build(state: state, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    #expect(afterFirst - before <= 200)
    #expect(DrawerTimestamp.formatted == afterFirst, "The second build formats nothing")
    #expect(first.rows == second.rows)

    // The locale is part of the key: the same minute reads in each language.
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let threeDaysAgo = now.addingTimeInterval(-3 * 86_400)
    let english = DrawerTimestamp.text(for: threeDaysAgo, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
    let german = DrawerTimestamp.text(for: threeDaysAgo, now: now, calendar: calendar, locale: Locale(identifier: "de_DE"))
    #expect(english == "Monday")
    #expect(german == "Montag")
  }

  /// Hidden sessions leave the list (and show in search) with their keys
  /// read once per build, not a key built per session.
  @Test func hiddenSessionsMatchTheirKeys() {
    let state = home((0..<6).map { session("s\($0)", updated: TimeInterval($0)) })
    state.$hiddenSessionKeys.withLock { $0 = [state.sessionKey("s1"), state.sessionKey("s4"), "other|s2"] }
    defer { state.$hiddenSessionKeys.withLock { $0 = [] } }
    #expect(state.hiddenSessionIDs == ["s1", "s4"])
    #expect(Set(state.visibleSessions.map(\.id)) == ["s0", "s2", "s3", "s5"])
    var searching = state
    searching.search = "s"
    let inputs = DrawerListInputs(
      selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
      isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
      style: DrawerListStyle()
    )
    let model = DrawerListModel.build(state: searching, inputs: inputs, liftedID: nil, catchUpMounted: false, whatsNewMounted: false)
    #expect(model.rows.values.filter(\.hidden).map(\.session.id).sorted() == ["s1", "s4"])
  }

  /// The header's drawer button draws its glyph once per size and screen.
  @Test func drawerGlyphDrawsOnce() {
    let width = CGFloat.random(in: 18...22)
    let before = DrawerGlyph.renders
    let first = DrawerGlyph.image(width: width, scale: 3)
    let second = DrawerGlyph.image(width: width, scale: 3)
    #expect(first === second)
    #expect(DrawerGlyph.renders - before == 1)
    _ = DrawerGlyph.image(width: width, scale: 2)
    #expect(DrawerGlyph.renders - before == 2)
  }

  /// Settings over Home covers it without UIKit hiding anything: the Metal
  /// fields beneath (Catch Up's drift field here) stop drawing until it goes.
  @Test func metalFieldsStopBeneathSettings() async throws {
    let controller = SessionDrawerViewController(
      content: DotScopeMetalView(
        state: false, fps: CatchUpDriftRenderer.framesPerSecond, isStill: false, isPaused: false, isDark: true,
        makeRenderer: CatchUpDriftRenderer.make
      ) { _ in true }.frame(width: 390, height: 400),
      drawer: Color.black, chrome: Color.gray,
      preview: { _ in Color.clear }, width: 330, reducedMotion: true, isPresented: false
    )
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    controller.view.layoutIfNeeded()
    func findScope(_ view: UIView) -> DotScopeMTKView? {
      if let scope = view as? DotScopeMTKView { return scope }
      return view.subviews.lazy.compactMap(findScope).first
    }
    #expect(await eventually { findScope(controller.view) != nil })
    let scope = try #require(findScope(controller.view))
    #expect(await eventually { scope.labDraws > 0 }, "Draws while showing")

    controller.setScreenCovered(true)
    #expect(await eventually { scope.isPaused })
    let covered = scope.labDraws
    try await Task.sleep(for: .milliseconds(300))
    #expect(scope.labDraws == covered, "Nothing drawn beneath Settings")

    controller.setScreenCovered(false)
    #expect(await eventually { !scope.isPaused })
    #expect(await eventually { scope.labDraws > covered }, "Draws again once Settings goes")
  }

  /// Typing in the drawer's search updates the field and the list, never
  /// the drawer's chrome around them (title, header, controls).
  @Test func searchKeystrokesLeaveTheDrawerChromeAlone() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    var state = home((0..<20).map { session("s\($0)", updated: TimeInterval($0)) })
    state.hasConnected = true
    state.connectionStatus = .connected
    state.isDrawerOpen = true
    let feature = HomeFeature()
    let store = Store(initialState: state) {
      Reduce<HomeFeature.State, HomeFeature.Action> { state, action in
        switch action {
        case .task, .notificationSettingsRequested, .systemPublishRequested: return .none
        default:
          _ = feature._reduce(into: &state, action: action)
          return .none
        }
      }
    }
    let host = UIHostingController(rootView: HomeView(store: store, initiallyOpenDrawer: true))
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.rootViewController = nil; window.isHidden = true }
    DrawerPerfProbe.isEnabled = true
    defer { DrawerPerfProbe.isEnabled = false }
    DrawerPerfProbe.pumpUntilQuiet(host.view)
    DrawerPerfProbe.reset()
    for character in "session 1" {
      store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed(store.search + String(character))))
      for _ in 0..<4 {
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        host.view.layoutIfNeeded()
      }
    }
    #expect(store.search == "session 1")
    #expect(DrawerPerfProbe.drawerBodyEvaluations == 0, "\(DrawerPerfProbe.drawerBodyEvaluations) drawer evaluations for 9 keystrokes")
    #expect(DrawerPerfProbe.homeBodyEvaluations == 0)
  }
  #endif
}
