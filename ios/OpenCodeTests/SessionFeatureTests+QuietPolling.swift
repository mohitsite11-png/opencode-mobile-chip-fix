import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Timed reads (the pending-work polls and the watchdog) go quiet while the
/// server isn't answering and while the app is in the background: traffic
/// into a dead route can stall a whole VPN tunnel (tailscale/tailscale#21773).
/// A reconnect and the return start them again at once.
@MainActor
extension SessionFeatureTests {
  /// Every read the session makes is logged and then held open until it's
  /// cancelled, so a test sees which reads started and which were stopped.
  nonisolated private func holdReads(_ values: inout DependencyValues, gate: TestClock<Duration>, log: LockIsolated<[String]>) {
    @Sendable func hold(_ name: String) async throws(OpenCodeClientError) -> Never {
      log.withValue { $0.append(name) }
      do { try await gate.sleep(for: .seconds(1)) } catch { log.withValue { $0.append("\(name) cancelled") } }
      throw OpenCodeClientError(message: "Held")
    }
    values.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in try await hold("requests") }
    values.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in try await hold("inbox") }
    values.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in try await hold("session") }
    values.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in try await hold("transcript") }
  }

  nonisolated private func count(_ name: String, in log: LockIsolated<[String]>) -> Int {
    log.value.filter { $0 == name }.count
  }

  /// As `holdReads`, but the request and inbox reads answer at once (with
  /// nothing pending), so their loops tick on the clock.
  nonisolated private func answerPendingWork(_ values: inout DependencyValues, gate: TestClock<Duration>, log: LockIsolated<[String]>) {
    holdReads(&values, gate: gate, log: log)
    values.openCodeClient.familyPendingRequests = { _, _, _ in
      log.withValue { $0.append("requests") }
      return .init(permissions: [], forms: [])
    }
    values.openCodeClient.pendingInputs = { _, _ in
      log.withValue { $0.append("inbox") }
      return []
    }
  }

  /// A settled session on a healthy stream used to ask for its requests and
  /// inbox every 12 s and re-read its transcript every 20–36 s. The stream
  /// brings those changes, so the timers are only a safety net: one poll a
  /// minute and one transcript read every two. A run starting goes back to
  /// the 12 s cadence at once, with a read.
  @Test func aSettledSessionOnAHealthyStreamPollsOnlyAsASafetyNet() async {
    let session = testSession(id: "ses_settled", title: "Settled")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      answerPendingWork(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let watchdog = 120 + abs(session.id.hashValue % 25)

    await store.send(.requestsConnectionChanged(true))
    #expect(store.state.pendingWorkPollSeconds == 60)
    #expect(store.state.watchdogSchedule?.interval == .seconds(watchdog))
    #expect(await eventually { self.count("requests", in: log) == 1 && self.count("inbox", in: log) == 1 })

    await clock.advance(by: .seconds(59))
    #expect(count("requests", in: log) == 1)
    #expect(count("inbox", in: log) == 1)
    await clock.advance(by: .seconds(1))
    #expect(await eventually { self.count("requests", in: log) == 2 && self.count("inbox", in: log) == 2 })
    await clock.advance(by: .seconds(watchdog - 61))
    #expect(count("transcript", in: log) == 0)
    await clock.advance(by: .seconds(1))
    #expect(await eventually { self.count("transcript", in: log) == 1 })
    // Two minutes and more: 3 polls and 1 transcript read, not 11 and 4–6.
    #expect(count("requests", in: log) == 3)

    await store.send(.externalRunStateChanged(isRunning: true))
    #expect(store.state.pendingWorkPollSeconds == 12)
    #expect(store.state.watchdogSchedule?.interval == .seconds(20 + abs(session.id.hashValue % 5)))
    #expect(await eventually { self.count("requests", in: log) == 4 && self.count("inbox", in: log) == 4 })
    await clock.advance(by: .seconds(12))
    #expect(await eventually { self.count("requests", in: log) == 5 })
    await store.skipInFlightEffects(strict: false)
  }

  /// A pending request or a queued message keeps the 12 s cadence, settled
  /// or not; an unproven stream keeps 2 s.
  @Test func pendingWorkKeepsTheActiveCadences() {
    var state = makeState(session: testSession(id: "ses_cadence", title: "Cadence"))
    #expect(state.pendingWorkPollCadence == 2)
    #expect(state.watchdogSeconds == 30)
    state.streamIsHealthy = true
    #expect(state.pendingWorkPollCadence == 60)
    #expect(state.watchdogSeconds == 120)
    state.queuedInputs = [OpenCodePendingInput(id: "in_1", text: "Later", delivery: .queue)]
    #expect(state.pendingWorkPollCadence == 12)
    #expect(state.watchdogSeconds == 30)
    state.queuedInputs = []
    state.activeFamilySessionIDs = ["ses_child"]
    #expect(state.pendingWorkPollCadence == 12)
    state.activeFamilySessionIDs = []
    state.isExternallyActive = true
    state.streamSupportsProjection = true
    #expect(state.pendingWorkPollCadence == 12)
    #expect(state.watchdogSeconds == 20)
    state.streamSupportsProjection = false
    #expect(state.watchdogSeconds == 3)
  }

  /// A covered screen (a subagent pushed over it, its browser, Settings)
  /// stops its timers, a read in flight included. Back on top after its
  /// watchdog came due, it reads its pending work and its transcript at once
  /// and the timers start again.
  @Test func aCoveredScreenStopsItsTimersAndUncoveringReadsAtOnce() async {
    let session = testSession(id: "ses_cover", title: "Cover")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, isRunning: true, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      answerPendingWork(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestsConnectionChanged(true))
    #expect(await eventually { self.count("requests", in: log) == 1 && self.count("inbox", in: log) == 1 })

    await store.send(.pollingPauseChanged(true))
    #expect(!store.state.pollsServer)
    #expect(store.state.pendingWorkPollSeconds == nil)
    #expect(store.state.watchdogSchedule == nil)
    await clock.advance(by: .seconds(120))
    #expect(count("requests", in: log) == 1)
    #expect(count("inbox", in: log) == 1)
    #expect(count("transcript", in: log) == 0)
    // A live event still reads what it invalidates.
    await store.send(.requestsChanged)
    #expect(await eventually { self.count("requests", in: log) == 2 })

    await store.send(.pollingPauseChanged(false))
    #expect(store.state.pendingWorkPollSeconds == 12)
    #expect(store.state.watchdogSchedule != nil)
    #expect(await eventually {
      self.count("requests", in: log) == 3 && self.count("inbox", in: log) == 2 && self.count("transcript", in: log) == 1
    })
    await store.skipInFlightEffects(strict: false)
  }

  /// A look at Settings, shorter than the watchdog's quiet time, reads no
  /// transcript on the way back: the stream kept it current. Pending work
  /// is still read at once, and the watchdog starts over.
  @Test func aBriefCoverReadsNoTranscriptOnTheWayBack() async {
    let session = testSession(id: "ses_brief", title: "Brief")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      answerPendingWork(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestsConnectionChanged(true))
    #expect(await eventually { self.count("requests", in: log) == 1 && self.count("inbox", in: log) == 1 })

    for _ in 0..<2 {
      await store.send(.pollingPauseChanged(true))
      await clock.advance(by: .seconds(2))
      await store.send(.pollingPauseChanged(false))
    }
    #expect(store.state.watchdogSchedule != nil)
    #expect(await eventually { self.count("requests", in: log) == 3 && self.count("inbox", in: log) == 3 })
    #expect(count("transcript", in: log) == 0)
    await store.skipInFlightEffects(strict: false)
  }

  /// Home pauses every screen something covers, unless a live call is on
  /// it or an Ask answers in its browser, and tells each one that changed.
  @Test func homePausesTheTimersOfCoveredScreens() {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", parentID: root.id)
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [], reason: "test")
    #expect(!home.pollingPauseIsStale)

    home.pushSubagent(child)
    let top = home.subagentStack.last!.id
    #expect(home.pollingPauseIsStale)
    _ = home.syncPollingPause()
    #expect(home.sessionDetail?.isPollingPaused == true, "The parent under the subagent waits")
    #expect(home.subagentStack[id: top]?.isPollingPaused == false)
    #expect(!home.pollingPauseIsStale)

    home.isSettingsShown = true
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == true, "Settings covers the top screen")
    // A call on the subagent keeps it current, and the root holding it.
    var call = VoiceFeature.State(server: testServer, session: child)
    call.phase = .live
    home.sessionDetail?.voice = call
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == false)
    #expect(home.sessionDetail?.isPollingPaused == false)
    home.sessionDetail?.voice?.phase = .ended
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == true)

    // Its browser covers it too, unless an Ask is still under way there:
    // queued, or its turn running. Answered, it covers again.
    home.isSettingsShown = false
    home.subagentStack[id: top]?.browser.pageID = UUID()
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == true)
    home.subagentStack[id: top]?.browser.peekMessageID = "msg_ask"
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == true, "An Ask that's done keeps nothing awake")
    home.subagentStack[id: top]?.queuedInputs = [OpenCodePendingInput(id: "msg_ask", text: "Ask", delivery: .queue)]
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == false, "Queued")
    home.subagentStack[id: top]?.queuedInputs = []
    home.subagentStack[id: top]?.isExternallyActive = true
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == false, "Its turn runs")
    home.subagentStack[id: top]?.cancelledInputIDs = ["msg_ask"]
    _ = home.syncPollingPause()
    #expect(home.subagentStack[id: top]?.isPollingPaused == true, "Cancelled")

    home.popSubagents(toDepth: 0)
    _ = home.syncPollingPause()
    #expect(home.sessionDetail?.isPollingPaused == false)
  }

  /// Opening Settings tells the screen under it, which stops its timers;
  /// closing it starts them again.
  @Test func settingsPausesTheOpenScreensTimers() async {
    let session = testSession(id: "ses_settings", title: "Settings")
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: [session.id]))
    var detail = home.makeDetail(for: session, cachedItems: [], reason: "test")
    detail.hasRenderedFirstContentFrame = true
    home.sessionDetail = detail
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.sessionTimers.watchdog = true
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      answerPendingWork(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.requestsConnectionChanged(false))))
    await store.send(.sessionDetail(.presented(.requestsConnectionChanged(true))))
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds != nil)

    await store.send(.settingsTapped)
    await store.receive(.sessionDetail(.presented(.pollingPauseChanged(true))))
    #expect(store.state.sessionDetail?.isPollingPaused == true)
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds == nil)
    #expect(store.state.sessionDetail?.watchdogSchedule == nil)

    let before = count("requests", in: log)
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false)))
    await store.receive(.sessionDetail(.presented(.pollingPauseChanged(false))))
    #expect(store.state.sessionDetail?.isPollingPaused == false)
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds != nil)
    #expect(await eventually { self.count("requests", in: log) == before + 1 })
    await store.skipInFlightEffects(strict: false)
  }

  /// Home's list can be the first to show a known subagent running. Heard
  /// through the parent's reducer, that moves its timers to the running
  /// cadence at once; the subagent's own start, arriving later, keeps it.
  @Test func aSubagentTheListShowsRunningFirstPutsItsParentOnTheRunningCadence() async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_kid", title: "Kid", parentID: root.id)
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
    home.activeSessionParents[child.id] = root.id
    var detail = home.makeDetail(for: root, cachedItems: [], reason: "test")
    detail.familySessions = [root, child]
    detail.familyRootID = root.id
    detail.hasRenderedFirstContentFrame = true
    detail.streamIsHealthy = true
    detail.pendingWorkPollSeconds = 60
    home.sessionDetail = detail
    #expect(detail.pendingWorkPollCadence == 60)
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      answerPendingWork(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [child.id])))
    await store.receive(.sessionDetail(.presented(.activeSessionsRead([child.id]))))
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds == 12)
    #expect(await eventually { self.count("requests", in: log) == 1 }, "The new cadence reads at once")

    await store.send(.sessionDetail(.presented(.familyRunStateChanged(sessionID: child.id, isRunning: true))))
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds == 12)
    await store.skipInFlightEffects(strict: false)
  }

  /// A read that lands during a glance at Control Center sends its receipt
  /// on the return, for what it showed: a newer watermark Home's list
  /// brought meanwhile isn't marked read. A read still out at the return
  /// sends its own when it lands.
  @Test func theReturnFromAGlanceMarksOnlyWhatAReadShowed() async {
    let shown = testSession(id: "ses_receipt", title: "Receipt", updatedAt: .distantPast, idleMilliseconds: 100, viewedMilliseconds: 50)
    var later = shown
    later.idleMilliseconds = 200
    for landsDuringGlance in [true, false] {
      let gate = AsyncStream<Void>.makeStream()
      let receipts = LockIsolated<[Int64]>([])
      var state = makeState(session: shown, cachedItems: [.userText(id: "m1", text: "Hi")], hasRenderedFirstContentFrame: true)
      state.isVisible = true
      let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.openCodeClient.getSession = { _, _ in shown }
        $0.openCodeClient.transcript = { _, _, _ in
          for await _ in gate.stream { break }
          return [.userText(id: "m1", text: "Hi")]
        }
        $0.openCodeClient.contextUsage = { _, _ in .empty }
        $0.openCodeClient.viewSession = { _, _, idle in receipts.withValue { $0.append(idle) } }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.refreshRequested(.open))

      await store.send(.sceneActiveChanged(false))
      await store.send(.visibilityChanged(false))
      // Home's list says the session went idle again, unseen.
      await store.send(.sessionSnapshotUpdated(later))
      if landsDuringGlance {
        gate.continuation.finish()
        await store.receive(\.refreshResponse)
        #expect(store.state.glanceReceipt == .init(sessionID: shown.id, idle: 100))
      }
      #expect(receipts.value.isEmpty, "Nothing is marked while hidden")

      await store.send(.sceneActiveChanged(true))
      await store.send(.visibilityChanged(true))
      if !landsDuringGlance {
        #expect(receipts.value.isEmpty, "Nothing landed yet, so nothing is owed")
        gate.continuation.finish()
        await store.receive(\.refreshResponse)
      }
      #expect(await eventually { receipts.value == [100] }, "landsDuringGlance: \(landsDuringGlance)")
      #expect(store.state.glanceReceipt == nil)
      await store.skipInFlightEffects(strict: false)
    }
  }

  /// The inbox poll waits for its read: a slow server used to have each
  /// tick cancel the read before it, so it never answered.
  @Test func theInboxPollNeverCancelsItsOwnSlowRead() async {
    let session = testSession(id: "ses_slow", title: "Slow")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      holdReads(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestsConnectionChanged(true))
    #expect(store.state.pendingWorkPollSeconds == 2)
    #expect(await eventually { self.count("inbox", in: log) == 1 })
    // Three 2 s ticks pass while the read is out: none asks again.
    await clock.advance(by: .seconds(6))
    #expect(count("inbox", in: log) == 1)
    #expect(count("inbox cancelled", in: log) == 0)
    // It answers (here, with a failure); the next tick reads again.
    await gate.advance(by: .seconds(1))
    await clock.advance(by: .seconds(2))
    #expect(await eventually { self.count("inbox", in: log) == 2 })
    await store.skipInFlightEffects(strict: false)
  }

  /// Control Center or a system alert (inactive, not background) used to
  /// cancel the reads in flight and reload the session on the return. Now
  /// the reads carry on and the return reads nothing; going on into the
  /// background leaves, and coming back reads once.
  @Test func aGlanceAtControlCenterReloadsNothing() async {
    let session = testSession(id: "ses_glance", title: "Glance")
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, cachedItems: [.userText(id: "m1", text: "Hi")], hasRenderedFirstContentFrame: true)
    state.isVisible = true
    state.streamIsHealthy = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      holdReads(&$0, gate: gate, log: log)
      // The return's resume also reads the family and the shells.
      $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
      $0.openCodeClient.sessionFamily = { _, _ in .init(sessions: [session], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.refreshRequested(.open))
    #expect(await eventually { self.count("transcript", in: log) == 1 })

    // What the view sends for Control Center coming and going.
    await store.send(.sceneActiveChanged(false))
    await store.send(.visibilityChanged(false))
    #expect(store.state.isHiddenForGlance)
    await store.send(.sceneActiveChanged(true))
    await store.send(.visibilityChanged(true))
    #expect(store.state.isVisible)
    #expect(!store.state.isHiddenForGlance)
    #expect(store.state.refresh?.reason == .open, "The read in flight carries on")
    #expect(count("transcript cancelled", in: log) == 0)
    #expect(count("transcript", in: log) == 1)

    // Into the background, and back.
    await store.send(.sceneActiveChanged(false))
    await store.send(.visibilityChanged(false))
    await store.send(.sceneEnteredBackground)
    #expect(await eventually { self.count("transcript cancelled", in: log) == 1 })
    #expect(store.state.refresh == nil)
    await store.send(.sceneActiveChanged(true))
    await store.send(.visibilityChanged(true))
    #expect(await eventually { self.count("transcript", in: log) == 2 })
    await store.skipInFlightEffects(strict: false)
  }

  /// Home's first read for the open session carries on through a glance,
  /// and stops when the app goes on into the background.
  @Test func aGlanceKeepsTheOpenSessionsFirstRead() async {
    let session = testSession(id: "ses_first_read", title: "First Read")
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [], reason: "test")
    home.sessionDetail?.isVisible = true
    home.selectedTranscriptFetch = .init(sessionID: session.id, transition: home.detailGeneration)
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.sceneActiveChanged(false))))
    await store.send(.sessionDetail(.presented(.visibilityChanged(false))))
    #expect(store.state.selectedTranscriptFetch != nil)
    await store.send(.sessionDetail(.presented(.sceneEnteredBackground)))
    #expect(store.state.selectedTranscriptFetch == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// A running session whose stream drops used to re-read the server every
  /// 3 s on top of Home's reconnects. Now nothing asks until Home hears from
  /// the server again; then the polls and the 3 s watchdog start at once.
  @Test func aServerThatStopsAnsweringGetsNoTimedReadsUntilItAnswersAgain() async {
    let session = testSession(id: "ses_quiet", title: "Quiet")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    let state = makeState(session: session, cachedItems: [.userText(id: "m1", text: "Hi")], isRunning: true, hasRenderedFirstContentFrame: true)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      holdReads(&$0, gate: gate, log: log)
    }
    let start = AnyClock(clock).now

    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestFailureAwaitingReconnect = true
    }
    // A long outage: no watchdog, no polls.
    await clock.advance(by: .seconds(120))
    #expect(log.value.isEmpty)

    // Home heard from the server: the request read it was owed, the polls
    // and the watchdog at the running cadence (3 s; jitter is 0 at 3 s).
    await store.send(.requestsConnectionChanged(true)) {
      $0.requestsConnectionIsAvailable = true
      $0.requestLoadAttempt = .reconnect
      $0.pendingWorkPollSeconds = 2
      $0.watchdogSchedule = .init(sessionID: session.id, interval: .seconds(3), deadline: start.advanced(by: .seconds(123)))
      $0.watchdogGeneration = 1
    }
    #expect(await eventually { self.count("requests", in: log) == 1 && self.count("inbox", in: log) == 1 })
    await clock.advance(by: .seconds(3))
    await store.receive(.watchdogElapsed(generation: 1)) {
      $0.watchdogSchedule?.deadline = start.advanced(by: .seconds(126))
    }
    await store.receive(.refreshRequested(.watchdog)) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .watchdog)
    }
    #expect(await eventually { self.count("transcript", in: log) == 1 })
    await store.skipInFlightEffects()
  }

  /// The background stops the polls and the watchdog, a read in flight
  /// included; a glance at Control Center doesn't. The return starts them
  /// again at once.
  @Test func theBackgroundStopsTimedReadsAndTheReturnStartsThemAgain() async {
    let session = testSession(id: "ses_away", title: "Away")
    let clock = TestClock()
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    var state = makeState(session: session, isRunning: true, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    state.streamIsHealthy = true
    state.streamSupportsProjection = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      holdReads(&$0, gate: gate, log: log)
    }
    let start = AnyClock(clock).now
    let interval = Duration.seconds(20 + abs(session.id.hashValue % 5))

    await store.send(.requestsConnectionChanged(true)) {
      $0.requestsConnectionIsAvailable = true
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 12
      $0.watchdogSchedule = .init(sessionID: session.id, interval: interval, deadline: start.advanced(by: interval))
      $0.watchdogGeneration = 1
    }
    #expect(await eventually { self.count("requests", in: log) == 1 && self.count("inbox", in: log) == 1 })

    // Control Center comes and goes: nothing restarts.
    await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
    await store.send(.sceneActiveChanged(true)) { $0.isSceneActive = true }

    await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
    await store.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
      $0.newMessagesBaseline = []
      $0.pendingWorkPollSeconds = nil
      $0.watchdogSchedule = nil
      $0.watchdogGeneration = 2
    }
    #expect(await eventually { self.count("requests cancelled", in: log) == 1 && self.count("inbox cancelled", in: log) == 1 })
    // Away for a while: no watchdog read, no poll.
    await clock.advance(by: .seconds(120))
    #expect(count("requests", in: log) == 1)
    #expect(count("transcript", in: log) == 0)

    await store.send(.sceneActiveChanged(true)) {
      $0.isSceneActive = true
      $0.isBackgrounded = false
      $0.pendingWorkPollSeconds = 12
      $0.watchdogSchedule = .init(sessionID: session.id, interval: interval, deadline: start.advanced(by: .seconds(120) + interval))
      $0.watchdogGeneration = 3
    }
    #expect(await eventually { self.count("requests", in: log) == 2 && self.count("inbox", in: log) == 2 })
    await store.skipInFlightEffects()
  }

  /// A reconnect while in the background (a call keeps the app running)
  /// reads pending work once, so the call hears of a request, and starts no
  /// timer: those reads finish and nothing is left running. The return
  /// starts the polls and the watchdog.
  @Test func aReconnectInTheBackgroundReadsOnceAndTheReturnStartsTheTimers() async {
    let session = testSession(id: "ses_call", title: "Call")
    let clock = TestClock()
    let gate = TestClock()
    let reads = LockIsolated<[String]>([])
    var state = makeState(session: session, isRunning: true, hasRenderedFirstContentFrame: true)
    state.requestsConnectionIsAvailable = false
    state.isBackgrounded = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.sessionTimers.watchdog = true
      // The request read answers when the gate opens, so its answer lands
      // after the inbox's and the order is fixed.
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        reads.withValue { $0.append("requests") }
        try? await gate.sleep(for: .seconds(1))
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        reads.withValue { $0.append("inbox") }
        return []
      }
    }
    let start = AnyClock(clock).now

    await store.send(.requestsConnectionChanged(true)) {
      $0.requestsConnectionIsAvailable = true
      $0.requestLoadAttempt = .initial
    }
    await store.receive(.pendingInputsResponse(sessionID: session.id, []))
    await gate.advance(by: .seconds(1))
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestLoadAttempt = nil
      $0.requestArrivalsAreLive = true
    }
    // One read each, and nothing left running: no poll, no watchdog.
    await store.finish()
    #expect(reads.value.sorted() == ["inbox", "requests"])

    await store.send(.sceneActiveChanged(true)) {
      $0.isBackgrounded = false
      $0.pendingWorkPollSeconds = 2
      $0.watchdogSchedule = .init(sessionID: session.id, interval: .seconds(3), deadline: start.advanced(by: .seconds(3)))
      $0.watchdogGeneration = 1
    }
    await store.receive(.pendingInputsResponse(sessionID: session.id, []))
    #expect(await eventually { reads.value.filter { $0 == "requests" }.count == 2 })
    await store.skipInFlightEffects()
  }

  /// A screen swapped in while the app is away inherits the background and
  /// the inactive scene, so the return restarts its polls and watchdog; so
  /// does a backgrounded screen that never saw the scene go inactive.
  @Test func aSessionSwappedInWhileAwayStartsItsTimersOnTheReturn() async {
    let first = testSession(id: "ses_first", title: "First")
    let second = testSession(id: "ses_second", title: "Second")
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [first, second], activeSessionIDs: []))
    var away = home.makeDetail(for: first, cachedItems: [], reason: "test")
    away.isSceneActive = false
    away.isBackgrounded = true
    home.sessionDetail = away
    var swapped = home.makeDetail(for: second, cachedItems: [], reason: "a notification")
    #expect(!swapped.isSceneActive)
    #expect(swapped.isBackgrounded)
    #expect(!swapped.pollsServer)

    // The return, and the same for a screen whose scene still reads active.
    for sceneWasActive in [false, true] {
      swapped.isSceneActive = sceneWasActive
      swapped.hasRenderedFirstContentFrame = true
      let gate = TestClock()
      let log = LockIsolated<[String]>([])
      let store = TestStore(initialState: swapped) { SessionFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.sessionTimers.watchdog = true
        holdReads(&$0, gate: gate, log: log)
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.sceneActiveChanged(true))
      #expect(store.state.pollsServer)
      #expect(store.state.pendingWorkPollSeconds != nil, "sceneWasActive: \(sceneWasActive)")
      #expect(store.state.watchdogSchedule != nil, "sceneWasActive: \(sceneWasActive)")
      #expect(await eventually { self.count("requests", in: log) == 1 })
      await store.skipInFlightEffects(strict: false)
    }
  }

  /// A draft opened while Home can't reach the server hears it's back with
  /// Home's first snapshot, so the session it becomes polls from the start.
  @Test func aDraftPromotedAfterAReconnectPolls() async {
    let session = testSession(id: "ses_new", title: "New")
    var state = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    state.connectionStatus = .disconnected
    state.sessionDetail = state.makeDraft()
    #expect(state.sessionDetail?.requestsConnectionIsAvailable == false)
    let gate = TestClock()
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      holdReads(&$0, gate: gate, log: log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [session], activeSessionIDs: [])))
    await store.receive(.sessionDetail(.presented(.requestsConnectionChanged(true))))
    #expect(store.state.sessionDetail?.requestsConnectionIsAvailable == true)

    await store.send(.sessionDetail(.presented(.sessionCreated(session))))
    #expect(store.state.sessionDetail?.session?.id == session.id)
    #expect(store.state.sessionDetail?.pendingWorkPollSeconds == 2)
    #expect(await eventually { self.count("requests", in: log) == 1 })
    await store.skipInFlightEffects(strict: false)
  }

  /// An open shell sheet asks a failing server less and less often (3, 6,
  /// 12, 24, then every 30 s) and goes back to every second once it answers.
  @Test func aShellSheetBacksOffAServerThatKeepsFailing() async {
    #expect((1...6).map { ShellOutputFeature.retryDelay(afterFailures: $0) } == [3, 6, 12, 24, 30, 30].map { Duration.seconds($0) })
    let clock = TestClock()
    let failure = OpenCodeClientError(message: "Offline", statusCode: 503)
    let reads = LockIsolated(0)
    var state = ShellOutputFeature.State(
      server: testServer, directory: "/project",
      shell: OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: "ses_shell", status: .running)
    )
    state.endCursor = 0
    let store = TestStore(initialState: state) { ShellOutputFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.shell = { _, _, _ throws(OpenCodeClientError) in
        reads.withValue { $0 += 1 }
        throw failure
      }
    }
    let task = await store.send(.task)
    await store.receive(.pollFailed(failure)) { $0.errorMessage = "Couldn’t refresh output" }
    for delay in [3, 6, 12] {
      await clock.advance(by: .seconds(delay - 1))
      #expect(reads.value == 1 + [3, 6, 12].prefix { $0 < delay }.count, "No read before \(delay) s")
      await clock.advance(by: .seconds(1))
      await store.receive(.pollFailed(failure))
    }
    await task.cancel()
  }

  /// The shell glyph's rate probe stops while the server isn't answering;
  /// the glyph keeps moving on what it last measured.
  @Test func theShellGlyphProbesOnlyWhileTheServerAnswers() {
    var state = makeState(session: testSession(id: "ses_glyph", title: "Glyph"))
    #expect(state.shellGlyphProbe != nil)
    state.requestsConnectionIsAvailable = false
    #expect(state.shellGlyphProbe == nil)
  }

  /// A session opened while Home can't reach the server starts quiet, as a
  /// cold launch's restored one does; a subagent pushed from it inherits it.
  @Test func aSessionOpenedWhileOfflineStartsWithoutTimedReads() {
    let session = testSession(id: "ses_offline", title: "Offline")
    var home = HomeFeature.State(server: testServer, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    #expect(home.makeDetail(for: session, cachedItems: [], reason: "test").requestsConnectionIsAvailable)
    home.connectionStatus = .disconnected
    var detail = home.makeDetail(for: session, cachedItems: [], reason: "test")
    #expect(!detail.requestsConnectionIsAvailable)
    #expect(!detail.pollsServer)
    detail.isBackgrounded = true
    home.sessionDetail = detail
    #expect(home.makeDetail(for: session, cachedItems: [], reason: "test").isBackgrounded, "A swap in the background stays in the background")
  }
}
