import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Multiple Windows on iPad (OC-512).
struct MultipleWindowsTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")

  /// An upstream the test feeds by hand, counting how often it is opened.
  private nonisolated final class Upstream: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [SharedEventStreams.Stream.Continuation] = []
    private var terminated = false
    var opened: Int { lock.withLock { continuations.count } }
    var isTerminated: Bool { lock.withLock { terminated } }

    func make() -> SharedEventStreams.Stream {
      SharedEventStreams.Stream { continuation in
        continuation.onTermination = { [weak self] _ in self?.markTerminated() }
        lock.withLock { continuations.append(continuation) }
      }
    }

    private func markTerminated() {
      lock.withLock { terminated = true }
    }

    func send(_ event: OpenCodeServerEvent) {
      lock.withLock { continuations.last }?.yield(event)
    }

    func end() {
      lock.withLock { continuations.last }?.finish()
    }
  }

  @Test func windowsShareOneUpstream() async throws {
    let upstream = Upstream()
    let hub = SharedEventStreams { _ in upstream.make() }
    var first = hub.subscribe(server).makeAsyncIterator()
    var second = hub.subscribe(server).makeAsyncIterator()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 1 }

    upstream.send(.executionStarted(sessionID: "a"))
    #expect(try await first.next() == .executionStarted(sessionID: "a"))
    #expect(try await second.next() == .executionStarted(sessionID: "a"))
    #expect(upstream.opened == 1)
    #expect(hub.upstreamCount == 1)
  }

  @Test func aLateWindowHearsConnectedAtOnce() async throws {
    let upstream = Upstream()
    let hub = SharedEventStreams { _ in upstream.make() }
    var first = hub.subscribe(server).makeAsyncIterator()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 1 }
    upstream.send(.connected)
    #expect(try await first.next() == .connected)

    var late = hub.subscribe(server).makeAsyncIterator()
    #expect(try await late.next() == .connected)
    #expect(upstream.opened == 1)
  }

  @Test func aStalledWindowOverflowsWithoutDroppingTheOtherWindow() async throws {
    let upstream = Upstream()
    let hub = SharedEventStreams { _ in upstream.make() }
    let stalled = hub.subscribe(server)
    var healthy = hub.subscribe(server).makeAsyncIterator()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 1 }
    upstream.send(.connected)
    #expect(try await healthy.next() == .connected)
    // Read each event in the healthy window while the other never reads.
    for index in 0..<129 {
      let event = OpenCodeServerEvent.executionEnded(sessionID: "s\(index)")
      upstream.send(event)
      #expect(try await healthy.next() == event)
    }
    do {
      for try await _ in stalled {}
      Issue.record("A stalled subscriber must report the gap")
    } catch {
      #expect(error is EventStreamOverflow)
    }
    #expect(hub.upstreamCount == 1)
    var recovered = hub.subscribe(server).makeAsyncIterator()
    #expect(try await recovered.next() == .connected, "Resubscription must trigger REST hydration")
    #expect(upstream.opened == 1)
    upstream.end()
  }

  @Test(arguments: ["boundary", "sessionFlush", "allFlush"])
  func batcherOverflowFinishesAndCancelsFurtherEmission(path: String) async throws {
    let pair = AsyncThrowingStream<OpenCodeServerEvent, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let batcher = EventBatcher(continuation: pair.continuation, markdown: .testValue)
    await batcher.receive(.connected)
    if path == "boundary" {
      await batcher.receive(.executionEnded(sessionID: "s"))
    } else {
      await batcher.receive(.contentBatch(sessionID: "s", events: [.textDelta(messageID: "m", ordinal: 0, delta: "part")]))
      if path == "sessionFlush" {
        await batcher.receive(.executionEnded(sessionID: "s"))
      } else {
        await batcher.flush()
      }
    }
    await batcher.receive(.executionStarted(sessionID: "must-not-arrive"))
    do {
      for try await event in pair.stream {
        #expect(event != .executionStarted(sessionID: "must-not-arrive"))
      }
      Issue.record("The direct stream must report overflow")
    } catch {
      #expect(error is EventStreamOverflow)
    }
  }

  @Test func theLastWindowLeavingCancelsTheUpstream() async {
    let upstream = Upstream()
    let hub = SharedEventStreams { _ in upstream.make() }
    let first = Task { for try await _ in hub.subscribe(server) {} }
    let second = Task { for try await _ in hub.subscribe(server) {} }
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 1 }

    first.cancel()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { hub.upstreamCount == 0 }
    #expect(hub.upstreamCount == 1)
    second.cancel()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { hub.upstreamCount == 0 && upstream.isTerminated }
    #expect(hub.upstreamCount == 0)
    #expect(upstream.isTerminated)
  }

  @Test func anEndedUpstreamEndsEveryWindowAndReopensOnTheNextSubscribe() async throws {
    let upstream = Upstream()
    let hub = SharedEventStreams { _ in upstream.make() }
    var first = hub.subscribe(server).makeAsyncIterator()
    var second = hub.subscribe(server).makeAsyncIterator()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 1 }

    upstream.end()
    var ended = 0
    do { _ = try await first.next() } catch { ended += 1 }
    do { _ = try await second.next() } catch { ended += 1 }
    #expect(ended == 2)

    var again = hub.subscribe(server).makeAsyncIterator()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { upstream.opened == 2 }
    upstream.send(.executionEnded(sessionID: "b"))
    #expect(try await again.next() == .executionEnded(sessionID: "b"))
  }

  @Test func onlyTheFirstWindowDoesAppWideWork() {
    #expect(AppFeature.Action.systemActionsTask.isAppWide)
    #expect(AppFeature.Action.pendingSharesRequested.isAppWide)
    #expect(AppFeature.Action.home(.systemPublishRequested(voiceAvailable: true)).isAppWide)
    #expect(!AppFeature.Action.home(.sessionTapped("a")).isAppWide)
  }

  @Test func windowsReadingTogetherShareOneRequest() async throws {
    let reads = SharedReads<Int>(joinWindow: .seconds(5))
    let gate = AsyncStream<Void>.makeStream()
    let read: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      for await _ in gate.stream { break }
      return 7
    }
    async let first = reads.run("server", read)
    async let second = reads.run("server", read)
    try? await Task.sleep(for: .milliseconds(50))
    gate.continuation.yield()
    #expect(try await first == 7)
    #expect(try await second == 7)
    #expect(reads.sent == 1)
  }

  @Test func aLaterReadSendsItsOwnRequest() async throws {
    // Joined only within the window: an older request may predate the change.
    let reads = SharedReads<Int>(joinWindow: .zero)
    let count = LockIsolated(0)
    let read: SharedReads<Int>.Read = { () throws(OpenCodeClientError) in
      count.withValue { $0 += 1 }
      return count.value
    }
    _ = try await reads.run("server", read)
    _ = try await reads.run("server", read)
    #expect(reads.sent == 2)
    _ = try await reads.run("other", read)
    #expect(reads.sent == 3)
  }

  @MainActor @Test func aCallBelongsToOneWindow() {
    let first = SceneWindow()
    let second = SceneWindow()
    SceneWindows.noteCall(first, active: true)
    defer { SceneWindows.noteCall(first, active: false) }
    #expect(SceneWindows.callIsElsewhere(second))
    #expect(!SceneWindows.callIsElsewhere(first))
    SceneWindows.noteCall(second, active: true)
    #expect(SceneWindows.callIsElsewhere(second), "The first call keeps the line")
    SceneWindows.noteCall(first, active: false)
    #expect(!SceneWindows.callIsElsewhere(second))
  }

  @MainActor @Test func oneWindowIsAlwaysTheFrontWindow() {
    // Untracked (no touch noted, as on iPhone): every lookup is the legacy one.
    #expect(ActiveScene.current == nil)
    #expect(SceneWindow().isFront)
  }

  @MainActor @Test func aFurtherWindowKeepsItsOwnSidebar() async {
    // A further window's Home holds its sidebar in memory (`State(window:)`);
    // toggling it leaves the saved setting the first window reads alone.
    let store = TestStore(
      initialState: HomeSettingsFeature.State(server: server, isSidebarShown: Shared(value: true))
    ) {
      HomeSettingsFeature()
    }
    await store.send(.sidebarToggled) {
      $0.$isSidebarShown.withLock { $0 = false }
    }
    @Shared(.sidebarShown) var saved
    #expect(saved == true)
  }

  @Test func windowTargetRoundTripsThroughItsActivity() {
    let target = SessionWindowTarget(serverID: "server", sessionID: "ses_1")
    let activity = target.userActivity
    #expect(activity.activityType == SessionWindowTarget.activityType)
    #expect(SessionWindowTarget(activity: activity) == target)
    #expect(SessionWindowTarget(activity: NSUserActivity(activityType: "other")) == nil)
  }

  @Test func activityTypeIsDeclaredInInfoPlist() throws {
    let types = try #require(Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])
    #expect(types.contains(SessionWindowTarget.activityType))
    #expect(types.contains("INSendMessageIntent"))
  }
}

/// `WindowRoster`: roles follow scenes connecting and disconnecting, never a
/// window's state going away, so no window is left blank or without the
/// app-wide work.
@MainActor
struct WindowRosterTests {
  final class Member: WindowRosterMember {
    var role: WindowRoster.Role?
    var ownsAppWide = false

    func rosterAssigned(_ role: WindowRoster.Role) { self.role = role }
    func rosterOwnsAppWideWork(_ owns: Bool) { ownsAppWide = owns }

    func join(_ roster: WindowRoster) {
      role = roster.join(self)
      roster.attached(self, replacing: [])
    }
  }

  @Test func anIPhoneSceneDisconnectedAndReconnectedShowsTheApp() {
    let roster = WindowRoster(multipleWindows: false)
    let old = Member()
    old.join(roster)
    #expect(old.role == .primary)
    #expect(old.ownsAppWide)
    // Reclaimed in the background; SwiftUI keeps the old window's state.
    roster.detached(old)
    #expect(!old.ownsAppWide)
    // The app comes back in a new scene with new window state.
    let new = Member()
    new.join(roster)
    #expect(new.role == .primary, "The new window shows the app, not a blank")
    #expect(new.ownsAppWide)
    #expect(roster.primary === new)
  }

  @Test func anIPhoneSceneReconnectingWithItsOldStateKeepsItsRole() {
    let roster = WindowRoster(multipleWindows: false)
    let window = Member()
    window.join(roster)
    roster.detached(window)
    roster.attached(window, replacing: [])
    #expect(window.role == .primary)
    #expect(window.ownsAppWide)
  }

  @Test func anIPhoneReloadNeverMakesASecondWindow() {
    let roster = WindowRoster(multipleWindows: false)
    let old = Member()
    old.join(roster)
    // New state for the one scene, while the old is still connected.
    let new = Member()
    #expect(roster.join(new) == .primary, "One scene: never a secondary with a store of its own")
    #expect(roster.members.count == 1)
    #expect(new.ownsAppWide)
  }

  @Test func aStaleWindowReattachingAfterANewOneDoesNotTakeTheAppBack() {
    let roster = WindowRoster(multipleWindows: true)
    let old = Member()
    old.join(roster)
    roster.detached(old)
    let new = Member()
    new.join(roster)
    #expect(new.role == .primary)
    roster.attached(old, replacing: [])
    #expect(old.role == .secondary)
    #expect(new.role == .primary)
    #expect(new.ownsAppWide && !old.ownsAppWide)
  }

  @Test func closingTheFirstIPadWindowHandsTheAppWideWorkOver() {
    let roster = WindowRoster(multipleWindows: true)
    let first = Member()
    let second = Member()
    first.join(roster)
    second.join(roster)
    #expect(second.role == .secondary)
    #expect(first.ownsAppWide && !second.ownsAppWide)
    roster.detached(first)
    #expect(second.ownsAppWide, "The survivor takes the inbox, shares and publishing")
    // Reopened from the Dock: the new window shows the app's store again.
    let reopened = Member()
    reopened.join(roster)
    #expect(reopened.role == .primary)
    #expect(reopened.ownsAppWide && !second.ownsAppWide)
  }

  @Test func aReloadReplacesTheWindowStateInTheSameScene() {
    let roster = WindowRoster(multipleWindows: true)
    let old = Member()
    old.join(roster)
    let new = Member()
    new.role = roster.join(new)
    #expect(new.role == .secondary)
    roster.attached(new, replacing: [old])
    #expect(new.role == .primary)
    #expect(new.ownsAppWide)
    #expect(roster.members.count == 1)
  }

  @Test func aWindowWhoseStateWentAwayLeaves() {
    let roster = WindowRoster(multipleWindows: true)
    var first: Member? = Member()
    let second = Member()
    first?.join(roster)
    second.join(roster)
    first = nil
    roster.left()
    #expect(second.role == .secondary)
    #expect(second.ownsAppWide)
  }
}

/// `AppWideWork` with real windows and stores: the system action inbox is
/// drained by whichever store the owning window shows, through every
/// handover, and never by two.
@MainActor
struct AppWideWorkTests {
  /// `AppFeature`, noting which store each intent reached.
  struct Recording: Reducer {
    typealias State = AppFeature.State
    typealias Action = AppFeature.Action
    let name: String
    let handled: LockIsolated<[String]>

    var body: some Reducer<State, Action> {
      Reduce { _, action in
        if case .systemActionReceived = action { handled.withValue { $0.append(name) } }
        return .none
      }
      AppFeature()
    }
  }

  let inbox = SystemActionInbox()
  let handled = LockIsolated<[String]>([])
  let listens = LockIsolated(0)
  let made = LockIsolated(0)

  func store(_ name: String) -> StoreOf<AppFeature> {
    Store(initialState: AppFeature.State()) {
      Recording(name: name, handled: handled)
    } withDependencies: { [inbox, listens] in
      $0.systemIntegration.actions = {
        listens.withValue { $0 += 1 }
        return inbox.actions()
      }
    }
  }

  func window(_ roster: WindowRoster, _ work: AppWideWork, secondary: String = "secondary") -> WindowStore {
    WindowStore(roster: roster, appWideWork: work) { [made] _, _ in
      made.withValue { $0 += 1 }
      return store(secondary)
    }
  }

  /// Posts an intent once the app-wide work has moved, and waits until a store handles it.
  func intent() async throws {
    try await Task.sleep(for: .milliseconds(100))
    let before = handled.value.count
    inbox.post(SystemAction(serverKey: nil, destination: .lastViewed))
    for _ in 0..<100 where handled.value.count == before {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test func closingAndReopeningTheFirstIPadWindowMovesTheInboxBothWays() async throws {
    let roster = WindowRoster(multipleWindows: true)
    let work = AppWideWork(roster: roster)
    let primary = store("primary")
    let first = window(roster, work)
    let second = window(roster, work)
    _ = first.resolve(target: nil, primary: primary)
    _ = second.resolve(target: nil, primary: primary)
    #expect(second.role == .secondary)
    try await intent()

    // The first window closes: Siri still lands, in the survivor.
    roster.detached(first)
    try await intent()

    // Reopened from the Dock: the new window shows the app's store, and the inbox goes with it.
    let reopened = window(roster, work)
    _ = reopened.resolve(target: nil, primary: primary)
    #expect(reopened.role == .primary)
    try await intent()

    #expect(handled.value == ["primary", "secondary", "primary"])
    _ = (first, second, reopened)
  }

  @Test func aReloadKeepsTheInboxInThePrimaryStoreWithoutRestartingIt() async throws {
    let roster = WindowRoster(multipleWindows: true)
    let work = AppWideWork(roster: roster)
    let primary = store("primary")
    let old = window(roster, work)
    _ = old.resolve(target: nil, primary: primary)
    try await intent()

    // New state for the same scene inherits the primary and its store.
    let new = window(roster, work)
    _ = new.resolve(target: nil, primary: primary)
    roster.attached(new, replacing: [old])
    #expect(new.role == .primary)
    #expect(new.store === primary)
    try await intent()

    #expect(handled.value == ["primary", "primary"])
    #expect(listens.value == 1, "The work carried on; no view going away stranded or restarted it")
    _ = (old, new)
  }

  @Test func theInboxListensFromTheFirstWindowAndThroughADisconnect() async throws {
    let roster = WindowRoster(multipleWindows: false)
    let work = AppWideWork(roster: roster)
    let primary = store("primary")
    let window = window(roster, work)
    _ = window.resolve(target: nil, primary: primary)
    #expect(work.store === primary, "Listening as soon as the window joins, not on a later turn")
    // Disconnected before anything else ran: no owner now, but the work stays.
    roster.detached(window)
    try await intent()
    #expect(handled.value == ["primary"], "An intent running in the background is handled with no scene connected")
    #expect(listens.value == 1)
    _ = window
  }

  @Test func aNotificationNeverGoesToAClosedWindow() {
    let server = OpenCodeServer(url: "https://saved.example", username: "kit", password: "test")
    let session = OpenCodeSession(id: "ses_shown", title: "Shown", projectID: "prj_app", directory: "/work/app", updatedAt: Date(timeIntervalSince1970: 300))
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    let showing = Store(initialState: state) { AppFeature() }

    let roster = WindowRoster(multipleWindows: true)
    let work = AppWideWork(roster: roster)
    let primary = store("primary")
    let first = window(roster, work)
    let second = WindowStore(roster: roster, appWideWork: work) { _, _ in showing }
    _ = first.resolve(target: nil, primary: primary)
    _ = second.resolve(target: nil, primary: primary)
    let destination = NotificationDestination(serverKey: server.persistenceID, sessionID: session.id)
    #expect(SceneWindows.store(for: destination, roster: roster, work: work, active: nil) === showing)

    // Closed; SwiftUI keeps its state. The tap goes to the window doing the app-wide work.
    roster.detached(second)
    #expect(SceneWindows.store(for: destination, roster: roster, work: work, active: nil) === primary)
    _ = (first, second)
  }

  @Test func anIPhoneKeepsOneStoreThroughADisconnectAndReturn() async throws {
    let roster = WindowRoster(multipleWindows: false)
    let work = AppWideWork(roster: roster)
    let primary = store("primary")
    let old = window(roster, work)
    _ = old.resolve(target: nil, primary: primary)
    roster.detached(old)
    try await intent()

    let new = window(roster, work)
    #expect(new.resolve(target: nil, primary: primary) === primary)
    try await intent()

    #expect(handled.value == ["primary", "primary"])
    #expect(made.value == 0, "An iPhone never makes a second store")
    #expect(listens.value == 1)
    _ = (old, new)
  }
}
