import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

extension HomeFeatureTests {
  @Test func pinsArePersistentServerScopedAndReturnToRecentWhenUnpinned() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let otherServer = OpenCodeServer(url: "http://localhost:4097", username: "", password: "")
    let recent = OpenCodeSession(id: "recent", title: "Recent", projectID: "p", directory: "/project", updatedAt: .now)
    let older = OpenCodeSession(id: "older", title: "Older", projectID: "q", directory: "/other", updatedAt: .distantPast)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [recent, older], activeSessionIDs: [])
    let state = HomeFeature.State(server: server, snapshot: snapshot)
    let store = TestStore(initialState: state) { HomeFeature() }
    await store.send(.togglePin(older.id)) {
      $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(older.id)] }
    }
    #expect(store.state.pinnedSessions == [older])
    #expect(store.state.recentSessions == [recent])
    let restored = HomeFeature.State(server: server, snapshot: snapshot)
    #expect(restored.pinnedSessions == [older])
    let other = HomeFeature.State(server: otherServer, snapshot: snapshot)
    #expect(other.pinnedSessions.isEmpty)
    await store.send(.togglePin(older.id)) {
      $0.$pinnedSessionKeys.withLock { $0 = [] }
    }
    #expect(store.state.recentSessions == [recent, older])
  }

  @Test func mutesArePersistentServerScopedAndForgottenWithTheSession() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let otherServer = OpenCodeServer(url: "http://localhost:4097", username: "", password: "")
    let recent = OpenCodeSession(id: "recent", title: "Recent", projectID: "p", directory: "/project", updatedAt: .now)
    let older = OpenCodeSession(id: "older", title: "Older", projectID: "q", directory: "/other", updatedAt: .distantPast)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [recent, older], activeSessionIDs: [])
    let state = HomeFeature.State(server: server, snapshot: snapshot)
    let store = TestStore(initialState: state) { HomeFeature() }
    await store.send(.toggleMute(older.id)) {
      $0.$mutedSessionKeys.withLock { $0 = [state.sessionKey(older.id)] }
    }
    #expect(store.state.isMuted(older.id))
    #expect(!store.state.isMuted(recent.id))
    #expect(store.state.recentSessions == [recent, older], "muted sessions stay listed")
    @Shared(.mutedSessionKeys) var persisted: Set<String>
    #expect(persisted == [state.sessionKey(older.id)])
    var restored = HomeFeature.State(server: server, snapshot: snapshot)
    #expect(restored.isMuted(older.id), "a relaunch reads the same file")
    #expect(!HomeFeature.State(server: otherServer, snapshot: snapshot).isMuted(older.id))
    await store.send(.toggleMute(older.id)) {
      $0.$mutedSessionKeys.withLock { $0 = [] }
    }
    await store.send(.toggleMute("missing"))

    await store.send(.toggleMute(recent.id)) {
      $0.$mutedSessionKeys.withLock { $0 = [state.sessionKey(recent.id)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    restored.purgeSession(recent.id)
    #expect(persisted.isEmpty, "deleting a session forgets its mute")
  }

  @Test func hiddenSessionsLeaveTheListButStayInSearch() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let otherServer = OpenCodeServer(url: "http://localhost:4097", username: "", password: "")
    let recent = OpenCodeSession(id: "recent", title: "Recent", projectID: "p", directory: "/project", updatedAt: .now)
    let older = OpenCodeSession(id: "older", title: "Older", projectID: "q", directory: "/other", updatedAt: .distantPast)
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: [recent, older], activeSessionIDs: [])
    let state = HomeFeature.State(server: server, snapshot: snapshot)
    let store = TestStore(initialState: state) { HomeFeature() }
    defer {
      store.state.$hiddenSessionKeys.withLock { $0 = [] }
      store.state.$pinnedSessionKeys.withLock { $0 = [] }
    }
    await store.send(.togglePin(older.id)) {
      $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(older.id)] }
    }
    await store.send(.toggleHidden(older.id)) {
      $0.$hiddenSessionKeys.withLock { $0 = [state.sessionKey(older.id)] }
    }
    #expect(store.state.isHidden(older.id))
    #expect(store.state.pinnedSessions.isEmpty, "a hidden pin leaves Pinned too")
    #expect(store.state.recentSessions == [recent])
    var searching = store.state
    searching.search = "Old"
    #expect(searching.pinnedSessions == [older], "search still finds it")
    #expect(HomeFeature.State(server: server, snapshot: snapshot).recentSessions == [recent], "a relaunch reads the same file")
    #expect(HomeFeature.State(server: otherServer, snapshot: snapshot).recentSessions == [recent, older])
    await store.send(.toggleHidden(older.id)) {
      $0.$hiddenSessionKeys.withLock { $0 = [] }
    }
    #expect(store.state.pinnedSessions == [older])
    await store.send(.toggleHidden("missing"))

    await store.send(.toggleHidden(recent.id)) {
      $0.$hiddenSessionKeys.withLock { $0 = [state.sessionKey(recent.id)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    var purged = store.state
    purged.purgeSession(recent.id)
    @Shared(.hiddenSessionKeys) var persisted: Set<String>
    #expect(persisted.isEmpty, "deleting a session forgets that it was hidden")
  }

  @Test func pinsRespectSearchAndAppendInOrder() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let a = OpenCodeSession(id: "a", title: "Alpha", projectID: "p", directory: "/project", updatedAt: .now)
    let b = OpenCodeSession(id: "b", title: "Beta", projectID: "q", directory: "/other", updatedAt: .distantPast)
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [a, b], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() }
    defer { store.state.$pinnedSessionKeys.withLock { $0 = [] } }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.togglePin(a.id)) { $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(a.id)] } }
    await store.send(.togglePin(b.id)) { $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey(a.id), state.sessionKey(b.id)] } }
    #expect(store.state.pinnedSessions == [a, b])
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("Beta"))) { $0.search = "Beta" }
    #expect(store.state.pinnedSessions == [b])
    await store.send(.togglePin("missing"))
  }

  @Test func pinnedSessionsCanMoveWithAccessibleAndDragActions() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let sessions = ["a", "b", "c"].map {
      OpenCodeSession(id: $0, title: $0, projectID: "p", directory: "/p", updatedAt: .now)
    }
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.$pinnedSessionKeys.withLock { $0 = sessions.map { state.sessionKey($0.id) } }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    let store = TestStore(initialState: state) { HomeFeature() }

    await store.send(.movePinDown("a")) {
      $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey("b"), state.sessionKey("a"), state.sessionKey("c")] }
    }
    await store.send(.movePinUp("c")) {
      $0.$pinnedSessionKeys.withLock { $0 = [state.sessionKey("b"), state.sessionKey("c"), state.sessionKey("a")] }
    }
    await store.send(.movePinUp("b"))
    await store.send(.movePinDown("a"))
  }

  @Test func draggingAnUnpinnedSessionIntoPinnedInsertsAtIndexAndDraggingOutUnpins() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let sessions = ["a", "b", "c", "d"].enumerated().map { index, id in
      OpenCodeSession(id: id, title: id.uppercased(), projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: Double(40 - index * 10)))
    }
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    let otherServerKey = "other-server|x"
    state.$pinnedSessionKeys.withLock { $0 = [otherServerKey] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    let store = TestStore(initialState: state) { HomeFeature() }

    // Dropping an unpinned session back in Recents is a no-op.
    await store.send(.drawerRowDropped(sessionID: "c", pinnedIndex: nil))

    // Dropping the first pin when nothing on this server is pinned yet.
    await store.send(.drawerRowDropped(sessionID: "c", pinnedIndex: 0)) {
      $0.$pinnedSessionKeys.withLock { $0 = [otherServerKey, state.sessionKey("c")] }
    }
    #expect(store.state.pinnedSessions.map(\.id) == ["c"])
    #expect(store.state.recentSessions.map(\.id) == ["a", "b", "d"])

    // Dragging another unpinned session to the top of Pinned (index 0).
    await store.send(.drawerRowDropped(sessionID: "d", pinnedIndex: 0)) {
      $0.$pinnedSessionKeys.withLock { $0 = [otherServerKey, state.sessionKey("d"), state.sessionKey("c")] }
    }
    #expect(store.state.pinnedSessions.map(\.id) == ["d", "c"])

    // Dragging an unpinned session into the middle of Pinned (index 1).
    await store.send(.drawerRowDropped(sessionID: "b", pinnedIndex: 1)) {
      $0.$pinnedSessionKeys.withLock {
        $0 = [otherServerKey, state.sessionKey("d"), state.sessionKey("b"), state.sessionKey("c")]
      }
    }
    #expect(store.state.pinnedSessions.map(\.id) == ["d", "b", "c"])

    // Dropping a pinned session back in its own slot is a no-op.
    await store.send(.drawerRowDropped(sessionID: "b", pinnedIndex: 1))

    // Reordering a pinned session to the end of Pinned.
    await store.send(.drawerRowDropped(sessionID: "d", pinnedIndex: 2)) {
      $0.$pinnedSessionKeys.withLock {
        $0 = [otherServerKey, state.sessionKey("b"), state.sessionKey("c"), state.sessionKey("d")]
      }
    }
    #expect(store.state.pinnedSessions.map(\.id) == ["b", "c", "d"])

    // Dragging a pinned session down into Recents unpins it and restores recency order.
    await store.send(.drawerRowDropped(sessionID: "b", pinnedIndex: nil)) {
      $0.$pinnedSessionKeys.withLock {
        $0 = [otherServerKey, state.sessionKey("c"), state.sessionKey("d")]
      }
    }
    #expect(store.state.pinnedSessions.map(\.id) == ["c", "d"])
    #expect(store.state.recentSessions.map(\.id) == ["a", "b"])
  }

  @Test func cancelledPinDragLeavesPinsUnchangedAndStopsDisplayLinkAfterDismantle() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let sessions = ["a", "b", "c"].enumerated().map { index, id in
      OpenCodeSession(id: id, title: id.uppercased(), projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: Double(30 - index * 10)))
    }
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.$pinnedSessionKeys.withLock { $0 = [state.sessionKey("a")] }
    defer { state.$pinnedSessionKeys.withLock { $0 = [] } }
    let hapticsLog = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.haptics = .recording(hapticsLog)
    }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let collectionView = TestDrawerPinCollectionView(
      frame: window.bounds,
      collectionViewLayout: UICollectionViewFlowLayout()
    )
    window.addSubview(collectionView)

    let stride = DrawerMetrics.rowHeight + DrawerTunables.rowGap.value
    let headerH: CGFloat = 56
    let pinnedHeaderCell = collectionView.addHeaderCell(kind: .pinned, minY: 0, height: headerH)
    let cellA = collectionView.addRowCell(sessionID: "a", isPinned: true, minY: headerH, height: stride)
    let recentsHeaderCell = collectionView.addHeaderCell(kind: .recents, minY: headerH + stride, height: headerH)
    let (cellB, rowBView) = collectionView.addRowCellWithView(sessionID: "b", isPinned: false, minY: headerH * 2 + stride, height: stride)
    let cellC = collectionView.addRowCell(sessionID: "c", isPinned: false, minY: headerH * 2 + stride * 2, height: stride)
    _ = (pinnedHeaderCell, cellA, recentsHeaderCell, cellC)

    let pinDrag = DrawerPinDrag()
    var liftedID: String?
    var pendingActions: [HomeFeature.Action] = []
    let dragSession = TestDrawerDragSession(point: CGPoint(x: 160, y: headerH * 2 + stride * 1.5))

    pinDrag.beginDrag(
      sessionID: "b",
      isPinnedSection: false,
      pinnedIDs: ["a"],
      recentIDs: ["b", "c"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: rowBView,
      onZoneCrossed: { pendingActions.append(.drawerPinZoneCrossed(entered: $0)) },
      onSlotChanged: { pendingActions.append(.drawerPinSlotChanged) },
      onDropReleased: { pendingActions.append(.drawerRowDropReleased(sessionID: $0, pinnedIndex: $1)) },
      onDrop: { pendingActions.append(.drawerRowDropped(sessionID: $0, pinnedIndex: $1)) },
      onSetLifted: { liftedID = $0 }
    )
    #expect(pinDrag.isDisplayLinkRunning)
    #expect(liftedID == "b")

    // Drag up into the pinned section, then cancel outside the drawer.
    dragSession.point = CGPoint(x: 160, y: headerH + 8)
    pinDrag.updateDrag(session: dragSession, near: rowBView)
    #expect(pinDrag.hoverTarget == .pinned(0))

    pinDrag.cancelDrag(near: rowBView)
    // A late completeDrop after cancellation must be a no-op.
    pinDrag.completeDrop(near: rowBView)

    for action in pendingActions {
      await store.send(action)
    }
    pendingActions.removeAll()

    #expect(store.state.pinnedSessions.map(\.id) == ["a"], "A cancelled drag must not pin the dragged session")
    #expect(!hapticsLog.value.contains("snap"), "A cancelled drag must not play the commit snap haptic")
    #expect(liftedID == nil)
    #expect(!pinDrag.isDisplayLinkRunning, "Display link stops once a cancelled drag settles")

    // Start a second drag and dismantle the active row cell mid-drag.
    dragSession.point = CGPoint(x: 160, y: headerH * 2 + stride * 1.5)
    pinDrag.beginDrag(
      sessionID: "b",
      isPinnedSection: false,
      pinnedIDs: ["a"],
      recentIDs: ["b", "c"],
      unpinnedRecentsIndex: 0,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: rowBView,
      onZoneCrossed: { pendingActions.append(.drawerPinZoneCrossed(entered: $0)) },
      onSlotChanged: { pendingActions.append(.drawerPinSlotChanged) },
      onDropReleased: { pendingActions.append(.drawerRowDropReleased(sessionID: $0, pinnedIndex: $1)) },
      onDrop: { pendingActions.append(.drawerRowDropped(sessionID: $0, pinnedIndex: $1)) },
      onSetLifted: { liftedID = $0 }
    )
    #expect(pinDrag.isDisplayLinkRunning)

    let interaction = DrawerRowInteraction(
      sessionID: "b",
      pinDrag: pinDrag,
      select: {},
      pressed: {},
      menu: { UIMenu() },
      beginDrag: nil,
      lifted: { liftedID = $0 }
    )
    let coordinator = DrawerRowInteraction.Coordinator(row: interaction)
    collectionView.removeCell(cellB)
    coordinator.dismantle(rowBView)

    #expect(pinDrag.activeSessionID == nil)
    #expect(liftedID == nil)
    #expect(!pinDrag.isDisplayLinkRunning, "Dismantling the active row cancels the drag and stops the display link")
    #expect(store.state.pinnedSessions.map(\.id) == ["a"])
  }

  @Test func scrolledDrawerDerivesPinAnchorsFromVisibleRowsAndSuppressesOffscreenEmptyZone() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let collectionView = TestDrawerPinCollectionView(
      frame: window.bounds,
      collectionViewLayout: UICollectionViewFlowLayout()
    )
    window.addSubview(collectionView)

    let stride = DrawerMetrics.rowHeight + DrawerTunables.rowGap.value
    let headerH: CGFloat = 56

    // 1. Empty pins, scrolled down so the top of the list is offscreen:
    // dragging a visible recent row upward must not open the empty-pin zone.
    collectionView.contentOffset = CGPoint(x: 0, y: 240)
    let (_, rowDView) = collectionView.addRowCellWithView(
      sessionID: "d",
      isPinned: false,
      minY: headerH + stride * 3,
      height: stride
    )
    let pinDrag = DrawerPinDrag()
    let dragSession = TestDrawerDragSession(point: CGPoint(x: 160, y: headerH + stride * 3.5))
    pinDrag.beginDrag(
      sessionID: "d",
      isPinnedSection: false,
      pinnedIDs: [],
      recentIDs: ["a", "b", "c", "d"],
      unpinnedRecentsIndex: 3,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: rowDView,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in },
      onSetLifted: { _ in }
    )
    dragSession.point = CGPoint(x: 160, y: 250)
    pinDrag.updateDrag(session: dragSession, near: rowDView)
    #expect(pinDrag.hoverTarget == .recent, "Scrolled drawer must not reveal the empty-pins drop zone mid-list")
    pinDrag.cancelDrag(near: rowDView)

    // 2. Existing pins ["p0", "p1"] where "p0" and the Pinned header are scrolled
    // offscreen/recycled, leaving only "p1" (index 1) and recents ["r0", "r1", "r2"]
    // with "r1" (index 1) visible.
    collectionView.clearCells()
    collectionView.contentOffset = CGPoint(x: 0, y: headerH + stride * 0.5)
    let (_, rowP1View) = collectionView.addRowCellWithView(
      sessionID: "p1",
      isPinned: true,
      minY: headerH + stride,
      height: stride
    )
    _ = collectionView.addHeaderCell(kind: .recents, minY: headerH + stride * 2, height: headerH)
    _ = collectionView.addRowCell(sessionID: "r1", isPinned: false, minY: headerH * 2 + stride * 3, height: stride)

    dragSession.point = CGPoint(x: 160, y: headerH + stride * 1.5)
    pinDrag.beginDrag(
      sessionID: "p1",
      isPinnedSection: true,
      pinnedIDs: ["p0", "p1"],
      recentIDs: ["r0", "r1", "r2"],
      unpinnedRecentsIndex: 2,
      showsShortcuts: false,
      reducedMotion: false,
      dragSession: dragSession,
      sourceView: rowP1View,
      onZoneCrossed: { _ in },
      onSlotChanged: {},
      onDrop: { _, _ in },
      onSetLifted: { _ in }
    )
    // Hovering in slot 1 (where p1 started) lands at headerH + stride.
    let pinnedSlot1Target = pinDrag.landingTarget(near: rowP1View)
    let expectedPinnedSlot1CenterY = (headerH + stride + stride / 2) - collectionView.contentOffset.y
    #expect(abs((pinnedSlot1Target?.center.y ?? 0) - expectedPinnedSlot1CenterY) < 0.5)

    // Dragging p1 down into Recents (unpinnedRecentsIndex = 2) derives slot 2
    // even when neither r2 nor r1's predecessor is the first row.
    dragSession.point = CGPoint(x: 160, y: headerH * 2 + stride * 3.5)
    pinDrag.updateDrag(session: dragSession, near: rowP1View)
    #expect(pinDrag.hoverTarget == .recent)
    let recentSlot2Target = pinDrag.landingTarget(near: rowP1View)
    let expectedRecentSlot2MinY = (headerH * 2 + stride * 4) - stride
    let expectedRecentSlot2CenterY = (expectedRecentSlot2MinY + stride / 2) - collectionView.contentOffset.y
    #expect(abs((recentSlot2Target?.center.y ?? 0) - expectedRecentSlot2CenterY) < 0.5)
    pinDrag.cancelDrag(near: rowP1View)
  }
}

@MainActor
private final class TestDrawerPinCollectionView: UICollectionView {
  var hostedCells: [UICollectionViewCell] = []

  override var visibleCells: [UICollectionViewCell] {
    hostedCells
  }

  func clearCells() {
    for cell in hostedCells {
      cell.removeFromSuperview()
    }
    hostedCells.removeAll()
  }

  func removeCell(_ cell: UICollectionViewCell) {
    cell.removeFromSuperview()
    hostedCells.removeAll { $0 === cell }
  }

  @discardableResult
  func addHeaderCell(kind: DrawerSectionHeaderKind, minY: CGFloat, height: CGFloat) -> UICollectionViewCell {
    let cell = UICollectionViewCell(frame: CGRect(x: 0, y: minY, width: bounds.width, height: height))
    let marker = DrawerSectionHeaderTag.MarkerView(frame: cell.contentView.bounds)
    marker.kind = kind
    cell.contentView.addSubview(marker)
    addSubview(cell)
    hostedCells.append(cell)
    return cell
  }

  @discardableResult
  func addRowCell(sessionID: String, isPinned: Bool, minY: CGFloat, height: CGFloat) -> UICollectionViewCell {
    addRowCellWithView(sessionID: sessionID, isPinned: isPinned, minY: minY, height: height).0
  }

  func addRowCellWithView(
    sessionID: String,
    isPinned: Bool,
    minY: CGFloat,
    height: CGFloat
  ) -> (UICollectionViewCell, DrawerRowInteraction.DrawerRowView) {
    let cell = UICollectionViewCell(frame: CGRect(x: 0, y: minY, width: bounds.width, height: height))
    let rowView = DrawerRowInteraction.DrawerRowView(frame: cell.contentView.bounds)
    rowView.sessionID = sessionID
    cell.contentView.addSubview(rowView)
    addSubview(cell)
    hostedCells.append(cell)
    return (cell, rowView)
  }
}

@MainActor
private final class TestDrawerDragSession: NSObject, UIDragSession {
  var items: [UIDragItem] = []
  var point: CGPoint
  var allowsMoveOperation: Bool = true
  var isRestrictedToDraggingApplication: Bool = true
  var localContext: Any?

  init(point: CGPoint) {
    self.point = point
  }

  func location(in view: UIView) -> CGPoint {
    point
  }

  func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
    true
  }

  func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
    false
  }
}
