import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct CatchUpTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  func session(
    _ id: String,
    updated: TimeInterval,
    idle: Int64 = 2_000,
    viewed: Int64 = 1_000,
    parent: String? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: idle, viewedMilliseconds: viewed,
      parentID: parent
    )
  }

  /// A Home holding `sessions`, set up the way the app's own tests hold one.
  func home(listing sessions: [OpenCodeSession], attention: Set<String> = []) -> HomeFeature.State {
    withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: [])
      )
      state.attentionSessionIDs = attention
      return state
    }
  }

  func threadCPUMilliseconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000.0
  }

  /// unread (older), waiting, running, read, unread (newer).
  func home(
    includeWaiting: Bool = true,
    catchUpQueue: [String]? = nil,
    returnSessionID: String? = nil
  ) -> HomeFeature.State {
    let sessions = [
      session("older", updated: 10),
      session("waiting", updated: 5, idle: 1_000, viewed: 1_000),
      session("running", updated: 30),
      session("read", updated: 40, idle: 1_000, viewed: 1_000),
      session("newer", updated: 20),
    ]
    return withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: ["running", "waiting"])
      )
      state.attentionSessionIDs = includeWaiting ? ["waiting"] : []
      state.sessionDetail = state.makeDetail(for: sessions[3])
      state.sessionDetail?.draft = "half-written thought"
      if let catchUpQueue {
        state.catchUp = .init(queue: catchUpQueue, returnSessionID: returnSessionID)
        state.openCatchUpCard()
      }
      return state
    }
  }

  func store(
    _ state: HomeFeature.State,
    receipts: LockIsolated<[String]> = .init([])
  ) -> TestStoreOf<HomeFeature> {
    let sessions = state.sessions
    let attention = state.attentionSessionIDs
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.viewSession = { _, id, _ in receipts.withValue { $0.append(id) } }
      $0.openCodeClient.getSession = { _, id in
        if let found = sessions.first(where: { $0.id == id }) { return found }
        return await self.session(id, updated: 20)
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in attention }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test
  func stacksWaitingThenUnreadSessionsAndOpensTheFirstWithoutReadingIt() async {
    let receipts = LockIsolated<[String]>([])
    let store = store(home(), receipts: receipts)
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting", "newer", "older"])

    await store.send(.catchUpTapped)
    #expect(store.state.catchUp?.queue == ["waiting", "newer", "older"])
    #expect(store.state.catchUp?.returnSessionID == "read")
    #expect(store.state.sessionDetail?.session?.id == "waiting")
    #expect(store.state.sessionDetail?.readsOnView == false)
    await store.finish()
    #expect(receipts.value.isEmpty)
    #expect(store.state.indicator(for: store.state.sessions[0]) == .unread)
  }

  /// The open card deleted elsewhere: Catch Up opens the next one after the
  /// detail reducer has run, and the stream still treats it as on screen.
  @Test
  func theCardCatchUpOpensAfterADeletionIsStreamFocused() async {
    let focus = EventStreamFocusClient.inMemory()
    let store = store(home(includeWaiting: false, catchUpQueue: ["newer", "older"], returnSessionID: "read"))
    store.dependencies.eventStreamFocus = focus
    #expect(store.state.sessionDetail?.session?.id == "newer")
    await store.send(.serverEvent(.sessionDeleted(sessionID: "newer")))
    #expect(store.state.sessionDetail?.session?.id == "older")
    #expect(focus.contains("older"))
    #expect(!focus.contains("newer"))
    await store.skipInFlightEffects()
  }

  @Test
  func catchUpCardsLeaveQuietlyAndUndoTicks() async {
    let log = LockIsolated<[String]>([])
    let store = store(home(includeWaiting: false))
    store.dependencies.haptics = .recording(log)
    await store.send(.catchUpTapped)
    // The card's own flight ticks as it crosses the threshold (CatchUpStackController).
    await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))
    #expect(log.value.isEmpty)
    await store.send(.catchUpUndoTapped)
    #expect(log.value == ["selection"])
    await store.finish()
  }

  @Test
  func markReadMovesAlongAndUndoBringsTheCardBackUnread() async {
    let receipts = LockIsolated<[String]>([])
    let store = store(home(includeWaiting: false), receipts: receipts)

    await store.send(.catchUpTapped)
    #expect(store.state.catchUp?.queue == ["newer", "older"])
    await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))
    await store.finish()
    #expect(receipts.value == ["newer"])
    #expect(store.state.catchUp?.queue == ["older"])
    #expect(store.state.sessionDetail?.session?.id == "older")
    let newer = store.state.sessions.first { $0.id == "newer" }!
    #expect(!store.state.isUnread(newer))

    await store.send(.catchUpUndoTapped)
    #expect(store.state.catchUp?.queue == ["newer", "older"])
    #expect(store.state.sessionDetail?.session?.id == "newer")
    #expect(store.state.sessionDetail?.readsOnView == false)
    #expect(store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
    await store.finish()
  }

  @Test
  func keepUnreadLeavesTheSessionUnreadAndFinishesTheStack() async {
    let store = store(home(includeWaiting: false))

    await store.send(.catchUpTapped)
    await store.send(.catchUpCardDismissed(sessionID: "newer", .keepUnread))
    await store.send(.catchUpCardDismissed(sessionID: "older", .keepUnread))
    #expect(store.state.catchUp?.queue == [])
    #expect(store.state.catchUpSessions.map(\.id) == ["newer", "older"], "still unread in the drawer")
    // A stale dismissal for a card no longer on top is ignored.
    await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))
    #expect(store.state.catchUp?.handled.count == 2)
    await store.finish()
  }

  @Test
  func cardsBehindTheOpenOneFollowReadsAndAnswersFromOtherDevices() async {
    let store = store(home())
    await store.send(.catchUpTapped)
    #expect(store.state.catchUp?.queue == ["waiting", "newer", "older"])

    // Another device reads "older" and answers the open card's request.
    var snapshot = OpenCodeHomeSnapshot(projects: [], sessions: store.state.sessions, activeSessionIDs: ["running"])
    snapshot.sessions[0].viewedMilliseconds = 2_000
    await store.send(.snapshotRefreshed(snapshot))
    await store.send(.attentionRefreshed([]))
    #expect(store.state.catchUp?.queue == ["waiting", "newer"], "the open card stays until the reader moves it along")
    #expect(store.state.sessionDetail?.session?.id == "waiting")
    await store.finish()
  }

  @Test
  func aHandledCardReturnsWhenItsSessionHasNewActivity() async {
    let store = store(home(includeWaiting: false))
    await store.send(.catchUpTapped)
    await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))

    // An unrelated refresh does not bring it back…
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: store.state.sessions, activeSessionIDs: ["running"])))
    #expect(store.state.catchUp?.queue == ["older"])

    // …but a reply that finished after the swipe does, at the back.
    var sessions = store.state.sessions
    let index = sessions.firstIndex { $0.id == "newer" }!
    sessions[index].idleMilliseconds = 5_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: sessions, activeSessionIDs: ["running"])))
    #expect(store.state.catchUp?.queue == ["older", "newer"])
    await store.finish()
  }

  @Test
  func leavingReturnsToThePreviousSessionWithItsComposer() async {
    let store = store(home())
    await store.send(.catchUpTapped)
    await store.send(.catchUpExitTapped)
    #expect(store.state.catchUp == nil)
    #expect(store.state.isDrawerOpen, "Back to the drawer Catch Up was opened from")
    #expect(store.state.sessionDetail?.session?.id == "read")
    #expect(store.state.sessionDetail?.readsOnView == true)
    #expect(store.state.sessionDetail?.draft == "half-written thought")
    await store.finish()
  }

  @Test
  func openingASessionFromANotificationLeavesTheStack() async {
    let store = store(home())
    await store.send(.catchUpTapped)
    await store.send(.sessionTapped("running"))
    #expect(store.state.catchUp == nil)
    await store.receive(\.sessionNavigationReady)
    await store.finish()
    #expect(store.state.sessionDetail?.session?.id == "running")
    #expect(store.state.sessionDetail?.readsOnView == true)
  }

  @Test
  func notificationForTheOpenCardRestoresAutomaticReadsWithoutLosingItsDraft() async {
    let receipts = LockIsolated<[String]>([])
    var state = home(includeWaiting: false, catchUpQueue: ["newer"])
    state.sessionDetail?.draft = "unfinished reply"
    let store = store(state, receipts: receipts)

    await store.send(.sessionTapped("newer"))
    #expect(store.state.catchUp == nil)
    #expect(store.state.sessionDetail?.readsOnView == true)
    #expect(store.state.sessionDetail?.draft == "unfinished reply")
    await store.finish()
    #expect(receipts.value == ["newer"])
  }

  @Test
  func browsingAChildAndReturningDoesNotReadTheCatchUpCard() async {
    var state = home(includeWaiting: false, catchUpQueue: ["newer", "older"])
    let root = state.sessionDetail!.session!
    var child = session("child", updated: 20)
    child.parentID = root.id
    state.sessionDetail?.familySessions = [root, child]
    let receipts = LockIsolated<[String]>([])
    let store = store(state, receipts: receipts)

    for target in [child, root] {
      await store.send(.sessionDetail(.presented(.familyPicked(target.id))))
      #expect(store.state.sessionDetail?.session?.viewedMilliseconds == target.viewedMilliseconds)
      #expect(store.state.isUnread(root))
    }
    await store.send(.catchUpCardDismissed(sessionID: root.id, .keepUnread))
    #expect(store.state.isUnread(root))
    await store.finish()
    #expect(receipts.value.isEmpty)
  }

  @Test
  func undoCancelsTheInFlightReadReceipt() async {
    let state = home(includeWaiting: false, catchUpQueue: ["newer", "older"])
    let (pending, continuation) = AsyncStream<Void>.makeStream()
    defer { continuation.finish() }
    let cancelled = LockIsolated(false)
    let store = store(state)
    store.dependencies.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
      for await _ in pending {}
      cancelled.setValue(Task.isCancelled)
      throw OpenCodeClientError(message: "Cancelled")
    }

    let receipt = await store.send(.catchUpCardDismissed(sessionID: "newer", .markRead))
    await store.send(.catchUpUndoTapped)
    await receipt.finish()
    #expect(cancelled.value)
    #expect(store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
    #expect(store.state.catchUp?.queue.first == "newer")
    await store.finish()
  }
  @Test
  func markAllAsReadReadsUnreadSessionsAndLeavesWaitingAndRunningOnes() async {
    let receipts = LockIsolated<[String]>([])
    var state = home()
    // Waiting and unread: what led up to the question is still unseen.
    state.sessions[1].idleMilliseconds = 2_000
    let store = store(state, receipts: receipts)
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting", "newer", "older"])

    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    #expect(Set(receipts.value) == ["newer", "older"])
    #expect(store.state.catchUpSessions.map(\.id) == ["waiting"])
    #expect(store.state.attentionSessionIDs == ["waiting"], "its pending request still needs you")
    let byID = Dictionary(uniqueKeysWithValues: store.state.sessions.map { ($0.id, $0) })
    #expect(store.state.isUnread(byID["waiting"]!))
    #expect(store.state.isUnread(byID["running"]!), "running sessions join once they finish")
    #expect(!store.state.isUnread(byID["newer"]!))
    #expect(!store.state.isUnread(byID["older"]!))
  }

  @Test
  func markAllAsReadEmptiesCatchUpWhenNothingIsWaiting() async {
    let state = home(includeWaiting: false)
    state.$manuallyUnreadSessionKeys.withLock { $0 = [state.sessionKey("read")] }
    defer { state.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    let store = store(state)
    #expect(store.state.catchUpSessions.map(\.id) == ["read", "newer", "older"])

    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    #expect(store.state.catchUpSessions.isEmpty, "the drawer row hides")
    // Nothing left to read is a no-op.
    await store.send(.catchUpMarkAllReadTapped)
  }

  @Test
  func markAllAsReadSendsAFewReceiptsAtATime() async {
    var state = home(includeWaiting: false)
    state.sessions += (0..<10).map { session("extra\($0)", updated: 50 + Double($0)) }
    let inFlight = LockIsolated((current: 0, peak: 0, delivered: [String]()))
    let store = store(state)
    store.dependencies.openCodeClient.viewSession = { _, id, _ in
      inFlight.withValue { $0.current += 1; $0.peak = max($0.peak, $0.current) }
      for _ in 0..<20 { await Task.yield() }
      inFlight.withValue { $0.current -= 1; $0.delivered.append(id) }
    }

    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    await store.skipReceivedActions()
    #expect(inFlight.value.delivered.count == 12)
    #expect(inFlight.value.peak <= HomeFeature.receiptConcurrency)
    #expect(store.state.markAllReceipts.isEmpty)
    #expect(store.state.catchUpSessions.isEmpty)
  }

  @Test
  func aFailedMarkAllReceiptPutsThatSessionBackUnread() async {
    let store = store(home(includeWaiting: false))
    store.dependencies.openCodeClient.viewSession = { _, id, _ throws(OpenCodeClientError) in
      if id == "older" { throw OpenCodeClientError(message: "Offline") }
    }

    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.catchUpSessions.map(\.id) == ["older"], "only the refused receipt comes back")
    #expect(store.state.locallyViewedMilliseconds["older"] == nil)
    #expect(store.state.locallyViewedMilliseconds["newer"] == 2_000)
    #expect(store.state.markAllReceipts.isEmpty)

    // A stale list response can't hide it again either.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: home().sessions, activeSessionIDs: ["running"])))
    #expect(store.state.catchUpSessions.map(\.id) == ["older"])
  }

  @Test
  func markAsUnreadWinsOverALateMarkAllReceipt() async {
    let store = store(home(includeWaiting: false))
    defer { store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    // Each receipt waits for its own release.
    let gates = LockIsolated<[AsyncStream<Void>.Continuation]>([])
    store.dependencies.openCodeClient.viewSession = { _, _, _ in
      let (wait, release) = AsyncStream<Void>.makeStream()
      gates.withValue { $0.append(release) }
      for await _ in wait {}
    }

    await store.send(.catchUpMarkAllReadTapped)
    await store.send(.markUnread("newer"))
    while gates.value.count < 2 { await Task.yield() }
    gates.value.forEach { $0.finish() }
    await store.finish()
    await store.skipReceivedActions()
    let newer = store.state.sessions.first { $0.id == "newer" }!
    #expect(store.state.isUnread(newer))
    #expect(store.state.locallyViewedMilliseconds["newer"] == nil)
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == "older" }!))
  }

  @Test
  func markAsUnreadCancelsARowsReceiptInFlight() async {
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let cancelled = LockIsolated(false)
    let store = store(home(includeWaiting: false))
    defer { store.state.$manuallyUnreadSessionKeys.withLock { $0 = [] } }
    store.dependencies.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in
      for await _ in gate {}
      cancelled.setValue(Task.isCancelled)
      throw OpenCodeClientError(message: "Cancelled")
    }

    await store.send(.markRead("newer"))
    await store.send(.markUnread("newer"))
    await store.finish()
    #expect(cancelled.value)
    #expect(store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
  }

  @Test
  func markAllAsReadDuringCatchUpKeepsTheOpenCard() async {
    let store = store(home(includeWaiting: false))
    await store.send(.catchUpTapped)
    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    #expect(store.state.catchUp?.queue == ["newer"], "the open card stays until the reader moves it along")
    #expect(store.state.sessionDetail?.session?.id == "newer")
  }

  @Test
  func tappingTheCardTitleOpensTheSessionAndLeavesCatchUp() async {
    let receipts = LockIsolated<[String]>([])
    var state = home(includeWaiting: false, catchUpQueue: ["newer", "older"], returnSessionID: "read")
    state.sessionDetail?.draft = "reply from the card"
    let store = store(state, receipts: receipts)

    await store.send(.catchUpOpenTapped)
    #expect(store.state.catchUp == nil)
    #expect(store.state.sessionDetail?.session?.id == "newer")
    #expect(store.state.sessionDetail?.readsOnView == true)
    #expect(store.state.sessionDetail?.draft == "reply from the card")
    #expect(store.state.lastViewedSessionIDs[store.state.server.persistenceID] == "newer")
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
    #expect(store.state.isUnread(store.state.sessions.first { $0.id == "older" }!), "the rest stay for next time")
    await store.finish()
    #expect(receipts.value == ["newer"])

    // Outside Catch Up the title has nothing to leave.
    await store.send(.catchUpOpenTapped)
  }
  @Test
  func openingFromTheTitleReadsTheNewestIdleTheCardSaw() async {
    var state = home(includeWaiting: false, catchUpQueue: ["newer", "older"])
    // A reply finished on the card after the list was read.
    state.sessionDetail?.session?.idleMilliseconds = 3_000
    let receipts = LockIsolated<[String: Int64]>([:])
    let store = store(state)
    store.dependencies.openCodeClient.viewSession = { _, id, idle in receipts.withValue { $0[id] = idle } }

    await store.send(.catchUpOpenTapped)
    await store.finish()
    await store.skipReceivedActions()
    #expect(receipts.value == ["newer": 3_000])
    #expect(store.state.sessionDetail?.session?.viewedMilliseconds == 3_000)
    #expect(store.state.locallyViewedMilliseconds["newer"] == 3_000)
    // The list catching up to that reply doesn't bring it back unread.
    var sessions = store.state.sessions
    sessions[sessions.firstIndex { $0.id == "newer" }!].idleMilliseconds = 3_000
    sessions[sessions.firstIndex { $0.id == "newer" }!].viewedMilliseconds = 1_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: sessions, activeSessionIDs: ["running"])))
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
  }

  @Test
  func openingFromTheTitleOnASubagentReadsItAndItsSession() async {
    var state = home(includeWaiting: false, catchUpQueue: ["newer", "older"])
    let root = state.sessionDetail!.session!
    var child = session("child", updated: 20, idle: 2_500, viewed: 1_000)
    child.parentID = root.id
    state.sessionDetail?.familySessions = [root, child]
    state.sessionDetail?.session = child
    let receipts = LockIsolated<[String: Int64]>([:])
    let store = store(state)
    store.dependencies.openCodeClient.viewSession = { _, id, idle in receipts.withValue { $0[id] = idle } }

    await store.send(.catchUpOpenTapped)
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.catchUp == nil)
    #expect(store.state.sessionDetail?.session?.id == "child", "the reader stays on the subagent")
    #expect(receipts.value == ["newer": 2_000, "child": 2_500])
    #expect(store.state.sessionDetail?.session?.viewedMilliseconds == 2_500)
    #expect(store.state.sessionDetail?.viewedIdle["child"] == 2_500)
    #expect(store.state.sessionDetail?.familySessions.first { $0.id == "newer" }?.viewedMilliseconds == 2_000)
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
  }

  /// A subagent's session never joins Catch Up, unread or not: it reaches
  /// the reader from its parent, as in Recents (TestFlight build 682).
  @Test
  func subagentSessionsNeverJoinCatchUp() {
    let root = session("root", updated: 10)
    let child = session("child", updated: 20, parent: root.id)
    let state = home(listing: [child, root])
    #expect(state.isUnread(state.sessions.first { $0.id == child.id }!), "its own session is genuinely unread")
    #expect(state.catchUpSessions.map(\.id) == [root.id])
    #expect(!state.statusSnapshot().needsCatchUp(child))
    let model = DrawerListModel.build(
      state: state,
      inputs: DrawerListInputs(
        selectedSessionID: nil, reducedMotion: false, increasedContrast: false,
        isDrawerVisible: true, customBottom: false, hardBottomEdge: false, topGap: 0, bottomGap: 0,
        style: DrawerListStyle()
      ),
      liftedID: nil,
      catchUpMounted: true,
      whatsNewMounted: false
    )
    #expect(model.shortcuts.catchUpCount == 1, "the drawer's Catch Up row counts roots")
  }

  /// A request inside a subagent waits in its parent's card: Home reports
  /// pending input by family root, and the child's own unread session stays
  /// behind it.
  @Test
  func aSubagentsPendingRequestWaitsInItsParentsCatchUpCard() {
    let root = session("root", updated: 10, idle: 1_000, viewed: 1_000)
    let child = session("child", updated: 20, parent: root.id)
    let state = home(listing: [child, root], attention: [root.id])
    #expect(state.catchUpSessions.map(\.id) == [root.id])
    #expect(state.indicator(for: state.sessions.first { $0.id == root.id }!) == .attention)
  }

  @Test
  func mutedSessionsStayListedButNeverJoinCatchUpOrBadges() async {
    let store = store(home())
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    func indicator(_ id: String) -> HomeFeature.State.Indicator {
      store.state.indicator(for: store.state.sessions.first { $0.id == id }!)
    }

    await store.send(.toggleMute("newer"))
    await store.send(.toggleMute("waiting"))
    #expect(store.state.isMuted("newer") && store.state.isMuted("waiting"))
    #expect(store.state.catchUpSessions.map(\.id) == ["older"], "even a waiting session stays out")
    #expect(indicator("newer") == .none, "no unread dot")
    #expect(indicator("waiting") == .attention, "its own row still shows the pending request")
    #expect(store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!), "read state is kept underneath")
    #expect(store.state.drawerBadge(excluding: "read") == .unread, "the unmuted older session still counts")
    #expect(store.state.visibleSessions.map(\.id).contains("newer"))
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("newer")))
    #expect(store.state.recentSessions.map(\.id) == ["newer"], "search still finds it")
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.search.embed("")))

    await store.send(.toggleMute("older"))
    #expect(store.state.catchUpSessions.isEmpty)
    #expect(store.state.drawerBadge(excluding: "read") == nil)

    await store.send(.toggleMute("newer"))
    #expect(!store.state.isMuted("newer"))
    #expect(store.state.catchUpSessions.map(\.id) == ["newer"])
    #expect(indicator("newer") == .unread)
    #expect(store.state.drawerBadge(excluding: "read") == .unread)
  }

  @Test
  func mutedSessionsCanStillBeOpened() async {
    let receipts = LockIsolated<[String]>([])
    let store = store(home(), receipts: receipts)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.toggleMute("newer"))
    await store.send(.sessionTapped("newer"))
    await store.finish()
    await store.skipReceivedActions()
    #expect(store.state.sessionDetail?.session?.id == "newer")
    #expect(receipts.value.contains("newer"), "opening still reads it")
  }

  @Test
  func mutingDuringCatchUpDropsQueuedCardsButKeepsTheOpenOne() async {
    let store = store(home())
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.catchUpTapped)
    #expect(store.state.catchUp?.queue == ["waiting", "newer", "older"])
    await store.send(.toggleMute("older"))
    #expect(store.state.catchUp?.queue == ["waiting", "newer"])
    await store.send(.toggleMute("waiting"))
    #expect(store.state.catchUp?.queue == ["waiting", "newer"], "the card on screen stays until moved along")
    #expect(store.state.sessionDetail?.session?.id == "waiting")
    await store.send(.catchUpCardDismissed(sessionID: "waiting", .keepUnread))
    #expect(store.state.catchUp?.queue == ["newer"])
    await store.finish()
  }

  @Test
  func markAllAsReadLeavesMutedSessionsAlone() async {
    let receipts = LockIsolated<[String]>([])
    let store = store(home(includeWaiting: false), receipts: receipts)
    defer { store.state.$mutedSessionKeys.withLock { $0 = [] } }
    await store.send(.toggleMute("older"))
    await store.send(.catchUpMarkAllReadTapped)
    await store.finish()
    await store.skipReceivedActions()
    #expect(!receipts.value.contains("older"), "no receipt is sent for a muted session")
    #expect(store.state.catchUpSessions.isEmpty)
  }

  @Test
  func projectedLandingDecidesFastShortFlicksAndSlowDrags() {
    let width: CGFloat = 440
    // Fast short flick right (only 38 pt dragged, 650 pt/s) projects past 24% (105.6 pt) and commits.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: 38, y: 4),
        velocity: CGPoint(x: 650, y: 10),
        width: width
      ) == .markRead
    )
    // Fast short flick left commits to keepUnread.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: -38, y: -4),
        velocity: CGPoint(x: -650, y: -10),
        width: width
      ) == .keepUnread
    )
    // Moderate flick (55 pt, 380 pt/s) projects to ~118 pt >= 105.6 pt and commits.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: 55, y: 0),
        velocity: CGPoint(x: 380, y: 0),
        width: width
      ) == .markRead
    )
    // Slow drag past 24% (112 pt) with zero release velocity commits.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: 112, y: 0),
        velocity: .zero,
        width: width
      ) == .markRead
    )
    // Slow short drag (70 pt, 60 pt/s) projects to ~80 pt < 105.6 pt and snaps back.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: 70, y: 0),
        velocity: CGPoint(x: 60, y: 0),
        width: width
      ) == nil
    )
    // Dragged past threshold (130 pt) then flicked back toward center (-550 pt/s) cancels commit.
    #expect(
      CatchUpSwipeMath.decision(
        translation: CGPoint(x: 130, y: 0),
        velocity: CGPoint(x: -550, y: 0),
        width: width
      ) == nil
    )
  }

  @Test
  func snapBackSpringReturnsMonotonicallyWithoutReversalFrames() {
    for initialVx in [CGFloat(0), -400, -1_200] {
      var spring = CatchUpSpring(
        position: CGPoint(x: 84, y: 18),
        velocity: CGPoint(x: initialVx, y: 0),
        target: .zero
      )
      var prevX = spring.position.x
      var settled = false
      for _ in 0..<240 {
        settled = spring.step(1.0 / 120.0)
        #expect(spring.position.x <= prevX + 1e-5, "Never reverses outward during return")
        #expect(spring.position.x >= -1e-5, "Never overshoots past zero")
        prevX = spring.position.x
        if settled { break }
      }
      #expect(settled)
      #expect(spring.position == .zero)
    }
  }

  @Test
  func previewStoresPreserveFirstFrameFlagAcrossSameSessionRefreshesAndResetOnNewSession() {
    withDependencies {
      $0.openCodeClient = .testValue
    } operation: {
      var state = home()
      let previews = CatchUpPreviewStores()
      let newer = state.sessions.first { $0.id == "newer" }!
      let older = state.sessions.first { $0.id == "older" }!

      let store1 = previews.store(for: newer, in: state)
      #expect(!store1.hasRenderedFirstContentFrame)
      store1.send(.firstContentFrameRendered)
      #expect(store1.hasRenderedFirstContentFrame)

      // Same session refreshed with updated transcript cache preserves hasRenderedFirstContentFrame.
      state.transcriptCache["newer"] = [.userText(id: "u1", text: "Updated preview")]
      let store2 = previews.store(for: newer, in: state)
      #expect(ObjectIdentifier(store1) == ObjectIdentifier(store2))
      #expect(store2.hasRenderedFirstContentFrame, "Same-session cache refresh preserves first-frame state")

      // Advancing to a different preview session resets hasRenderedFirstContentFrame for its new transcript.
      let store3 = previews.store(for: older, in: state)
      #expect(ObjectIdentifier(store1) == ObjectIdentifier(store3))
      #expect(!store3.hasRenderedFirstContentFrame)
    }
  }

  @Test
  func swipingThroughTwelveCardsAvoidsRedundantPublicationsAndMeasuresMainThreadWork() async throws {
    let sessions = (0..<12).map { index in
      session("card_\(index)", updated: Double(100 + index), idle: 2_000, viewed: 1_000)
    } + [session("read_base", updated: 50, idle: 1_000, viewed: 1_000)]
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: [])
    )
    state.hasConnected = true
    state.sessionDetail = state.makeDetail(for: sessions.last!)
    let sampleItems: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Check Catch Up swipe physics and projected landing."),
      .assistantMarkdown(
        id: "a1",
        blocks: OpenCodeMarkdownBlock.blocks(from: """
        ### Catch Up Swipe Review

        - Projected landing uses `project(initialVelocity:decelerationRate:)`
        - Commit threshold lowered from `0.30` to `0.24` of width

        ```swift
        let decision = CatchUpSwipeMath.decision(translation: total, velocity: velocity, width: width)
        ```
        """)
      ),
    ]
    for s in sessions {
      state.transcriptCache[s.id] = sampleItems
    }

    let sharePublishCount = LockIsolated(0)
    let systemPublishCount = LockIsolated(0)
    let store = store(state)
    store.dependencies.shareInbox.publishTargets = { _ in sharePublishCount.withValue { $0 += 1 } }
    store.dependencies.systemIntegration.publish = { _ in systemPublishCount.withValue { $0 += 1 } }

    let openStart = threadCPUMilliseconds()
    await store.send(.catchUpTapped)
    let openMs = threadCPUMilliseconds() - openStart
    #expect(store.state.catchUp?.queue.count == 12)

    let shareBeforeSwipes = sharePublishCount.value
    let systemBeforeSwipes = systemPublishCount.value

    var swipeMs: [Double] = []
    let queue = store.state.catchUp?.queue ?? []
    for (idx, sessionID) in queue.enumerated() {
      let disposition: HomeFeature.CatchUpDisposition = idx.isMultiple(of: 2) ? .markRead : .keepUnread
      let t0 = threadCPUMilliseconds()
      await store.send(.catchUpCardDismissed(sessionID: sessionID, disposition))
      if disposition == .markRead {
        await store.receive(\.viewAcknowledged)
      }
      swipeMs.append(threadCPUMilliseconds() - t0)
    }
    #expect(store.state.catchUp?.queue.isEmpty == true)
    #expect(sharePublishCount.value == shareBeforeSwipes, "Swiping Catch Up cards must not re-sort and write ShareTargets on every card")
    #expect(systemPublishCount.value == systemBeforeSwipes, "Marking cards read in Catch Up must not rebuild SystemPublication on every card")

    let exitStart = threadCPUMilliseconds()
    await store.send(.catchUpExitTapped)
    let exitMs = threadCPUMilliseconds() - exitStart
    #expect(store.state.catchUp == nil)
    #expect(store.state.isDrawerOpen)
    await store.finish()

    let sorted = swipeMs.sorted()
    let p50 = sorted[sorted.count / 2]
    let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    let maxMs = sorted.last ?? 0
    print(String(format: "[CatchUpPerf:Reducer] open=%.2fms swipe_p50=%.2fms swipe_p95=%.2fms swipe_max=%.2fms exit=%.2fms", openMs, p50, p95, maxMs, exitMs))
  }

  @Test
  func hostedTwelveCardCatchUpOpenSwipeAndExitProfile() async throws {
    let pgHost = PlaygroundSessionHost(initialPreset: .streaming)
    defer { pgHost.shutdown() }
    pgHost.reconfigureForDrawer(.init(preset: .dense, includesMuted: false))

    let cardItems: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Profile Catch Up card swipes across 12 unread sessions."),
      .tool(
        id: "t1",
        call: OpenCodeToolCall(
          callID: "c1",
          name: "read",
          status: .completed,
          input: .object(["path": .string("OpenCode/CatchUpStack.swift")]),
          output: ["Read 420 lines"],
          error: nil,
          metadata: [:]
        )
      ),
      .assistantMarkdown(
        id: "a1",
        blocks: OpenCodeMarkdownBlock.blocks(from: """
        ### Catch Up Swipe Summary

        - Projected landing uses `project(initialVelocity:decelerationRate:)`
        - Commit threshold lowered from `0.30` to `0.24`
        - Release velocity transfers into the commit and snap-back springs

        ```swift
        let decision = CatchUpSwipeMath.decision(translation: total, velocity: velocity, width: width)
        ```
        """)
      ),
    ]

    withDependencies {
      $0 = pgHost.dependencies
    } operation: {
      var state = pgHost.store.state
      state.activeSessionIDs = []
      state.activeSessionParents = [:]
      for s in state.sessions {
        state.transcriptCache[s.id] = cardItems
        pgHost.engine.itemsBySession[s.id] = cardItems
      }
      if let first = state.sessions.first {
        state.sessionDetail = state.makeDetail(for: first, cachedItems: cardItems)
      }
      for index in state.sessions.indices.dropFirst().prefix(12) {
        state.sessions[index].viewedMilliseconds = nil
      }
      pgHost.store.send(.playgroundReplaceState(state))
    }

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    let rootView = withDependencies {
      $0 = pgHost.dependencies
    } operation: {
      HomeView(store: pgHost.store, initiallyOpenDrawer: true)
    }
    let host = UIHostingController(rootView: rootView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(80))

    func findCatchUpController(in vc: UIViewController) -> CatchUpControllable? {
      if let controllable = vc as? CatchUpControllable { return controllable }
      for child in vc.children {
        if let found = findCatchUpController(in: child) { return found }
      }
      return nil
    }
    let catchUpController = try #require(findCatchUpController(in: host))

    func residentMemoryMB() -> Double {
      var info = mach_task_basic_info()
      var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
      let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
      }
      return kr == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0
    }

    let rssBefore = residentMemoryMB()
    let openCPU0 = threadCPUMilliseconds()
    let openWall0 = CACurrentMediaTime()
    pgHost.store.send(.catchUpTapped)
    host.view.layoutIfNeeded()
    let openCPUMs = threadCPUMilliseconds() - openCPU0
    try await Task.sleep(for: .milliseconds(60))
    host.view.layoutIfNeeded()
    let openWallMs = (CACurrentMediaTime() - openWall0) * 1000.0
    #expect((pgHost.store.state.catchUp?.queue.count ?? 0) >= 12)

    var sendCPUMs: [Double] = []
    var layoutCPUMs: [Double] = []
    var swipeCPUMs: [Double] = []
    var peakRSS = rssBefore
    for idx in 0..<12 {
      guard pgHost.store.state.catchUp?.queue.first != nil else { break }
      let disposition: HomeFeature.CatchUpDisposition = idx.isMultiple(of: 2) ? .markRead : .keepUnread
      let c0 = threadCPUMilliseconds()
      withDependencies {
        $0 = pgHost.dependencies
      } operation: {
        catchUpController.dismissCard(disposition)
      }
      let c1 = threadCPUMilliseconds()
      withDependencies {
        $0 = pgHost.dependencies
      } operation: {
        host.view.layoutIfNeeded()
      }
      let c2 = threadCPUMilliseconds()
      sendCPUMs.append(c1 - c0)
      layoutCPUMs.append(c2 - c1)
      swipeCPUMs.append(c2 - c0)
      peakRSS = max(peakRSS, residentMemoryMB())
      try await Task.sleep(for: .milliseconds(25))
    }

    let exitCPU0 = threadCPUMilliseconds()
    withDependencies {
      $0 = pgHost.dependencies
    } operation: {
      _ = pgHost.store.send(.catchUpExitTapped)
      host.view.layoutIfNeeded()
    }
    let exitCPUMs = threadCPUMilliseconds() - exitCPU0
    let rssAfter = residentMemoryMB()

    let sorted = swipeCPUMs.sorted()
    let p50 = sorted[sorted.count / 2]
    let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    let maxMs = sorted.last ?? 0
    let meanMs = sorted.reduce(0, +) / Double(max(sorted.count, 1))
    let sendMean = sendCPUMs.reduce(0, +) / Double(max(sendCPUMs.count, 1))
    let layoutMean = layoutCPUMs.reduce(0, +) / Double(max(layoutCPUMs.count, 1))
    print(String(
      format: "[CatchUpPerf:Hosted] openCPU=%.2fms openWall=%.1fms swipeCPU_mean=%.2fms (send=%.2fms layout=%.2fms) swipeCPU_p50=%.2fms swipeCPU_p95=%.2fms swipeCPU_max=%.2fms exitCPU=%.2fms rss_before=%.1fMB rss_peak=%.1fMB rss_after=%.1fMB",
      openCPUMs, openWallMs, meanMs, sendMean, layoutMean, p50, p95, maxMs, exitCPUMs, rssBefore, peakRSS, rssAfter
    ))
  }

  @Test
  func catchUpFeatureReducesUndoExitAndReceiptsExhaustively() async {
    let handled = CatchUpFeature.Stack.Handled(
      sessionID: "newer",
      disposition: .markRead,
      idleMilliseconds: 2_000,
      updatedAt: Date(timeIntervalSince1970: 20),
      neededAttention: false
    )
    let backup = CatchUpFeature.ReadBackup(
      idle: 2_000,
      viewedMilliseconds: 1_000,
      locallyViewedMilliseconds: nil,
      readDate: nil,
      wasManuallyUnread: false
    )
    let store = TestStore(
      initialState: CatchUpFeature.State(
        stack: CatchUpFeature.Stack(
          queue: ["older"],
          handled: [handled],
          returnSessionID: "read"
        ),
        markAllReceipts: ["newer": backup]
      )
    ) {
      CatchUpFeature()
    }

    await store.send(.undoTapped) {
      $0.stack?.handled = []
      $0.stack?.queue = ["newer", "older"]
      $0.lastUndone = handled
    }
    await store.send(.markAllReceiptResponse(sessionID: "newer", idle: 2_000, succeeded: true)) {
      $0.markAllReceipts = [:]
      $0.lastResolvedReceipt = CatchUpFeature.State.ResolvedReceipt(
        sessionID: "newer",
        backup: backup,
        succeeded: true
      )
    }
    let exiting = store.state.stack
    await store.send(.exitTapped) {
      $0.stack = nil
      $0.exitingStack = exiting
    }
  }

  @Test
  func catchUpPreviewRefreshesWhenPreviewTranscriptIsPrefetchedOrRefreshed() async {
    let now = Date(timeIntervalSince1970: 100)
    var initial = home()
    initial.catchUp = .init(queue: ["waiting", "newer", "older"], returnSessionID: "read")
    initial.openCatchUpCard()
    let newer = initial.sessions.first { $0.id == "newer" }!

    let store = TestStore(initialState: initial) {
      HomeFeature()
    } withDependencies: {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.continuousClock = ImmediateClock()
      $0.date.now = now
      $0.homeSnapshotDate.now = now
      $0.openCodeClient.transcript = { _, _, _ in
        [.userText(id: "u_refreshed", text: "Refreshed preview")]
      }
    }

    let previews = CatchUpPreviewStores()
    let previewInertStore = previews.store(for: newer, in: store.state)
    #expect(previewInertStore.items.isEmpty)
    #expect(store.state.previewRevision == 0)

    // 1. Prefetching a session behind the preview card ("older") does not bump previewRevision.
    let olderItems: [OpenCodeTranscriptItem] = [.userText(id: "u_older", text: "Older card")]
    await store.send(.transcriptPrefetched(sessionID: "older", items: olderItems)) {
      $0.publishTranscript(sessionID: "older", items: olderItems)
      $0.persistTranscriptCache(including: "older")
    }
    #expect(store.state.previewRevision == 0)

    // 2. Prefetching the Catch Up preview session ("newer") bumps previewRevision and notifies observers.
    let observedPrefetch = LockIsolated(false)
    _ = withObservationTracking {
      previews.store(for: newer, in: store.state)
    } onChange: {
      observedPrefetch.setValue(true)
    }

    let prefetchedItems: [OpenCodeTranscriptItem] = [.userText(id: "u_prefetched", text: "Prefetched preview")]
    await store.send(.transcriptPrefetched(sessionID: "newer", items: prefetchedItems)) {
      $0.publishTranscript(sessionID: "newer", items: prefetchedItems)
      $0.persistTranscriptCache(including: "newer")
    }
    #expect(store.state.previewRevision == 1)
    #expect(observedPrefetch.value)
    _ = previews.store(for: newer, in: store.state)
    #expect(previewInertStore.items == prefetchedItems)

    // 3. Refreshing the cached transcript for "newer" bumps previewRevision again and updates the preview store.
    let observedRefresh = LockIsolated(false)
    _ = withObservationTracking {
      previews.store(for: newer, in: store.state)
    } onChange: {
      observedRefresh.setValue(true)
    }

    let refreshedItems: [OpenCodeTranscriptItem] = [.userText(id: "u_refreshed", text: "Refreshed preview")]
    await store.send(.drawerRowPressed("newer")) {
      $0.refreshingTranscripts = ["newer"]
      $0.fetchingTranscripts = ["newer"]
    }
    await store.receive(.cachedTranscriptRefreshed(sessionID: "newer", items: refreshedItems)) {
      $0.refreshingTranscripts = []
      $0.fetchingTranscripts = []
      $0.transcriptReadAt["newer"] = now
      $0.noteUnopenedCopy(sessionID: "newer")
      $0.publishTranscript(sessionID: "newer", items: refreshedItems)
      $0.persistTranscriptCache(including: "newer")
    }
    #expect(store.state.previewRevision == 2)
    #expect(observedRefresh.value)
    _ = previews.store(for: newer, in: store.state)
    #expect(previewInertStore.items == refreshedItems)
  }
}
