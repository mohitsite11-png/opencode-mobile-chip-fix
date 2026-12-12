import ActivityKit
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

struct VoiceLiveActivityTests {
  typealias Content = VoiceCallActivityAttributes.ContentState

  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_voice", title: "Fix flaky upload test", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)
  private let t0 = Date(timeIntervalSince1970: 1_000)
  private let t1 = Date(timeIntervalSince1970: 1_060)

  private func voice(_ phase: VoiceFeature.State.Phase, _ configure: (inout VoiceFeature.State) -> Void = { _ in }) -> VoiceFeature.State {
    var state = VoiceFeature.State(server: server, session: session)
    state.phase = phase
    configure(&state)
    return state
  }

  private func content(_ phase: Content.Phase, isMuted: Bool = false, startedAt: Date? = nil) -> Content {
    Content(phase: phase, isMuted: isMuted, startedAt: startedAt)
  }

  // MARK: Mapping

  @Test func noCallAndHangUpShowNothing() {
    #expect(VoiceLiveActivity.content(for: nil as VoiceFeature.State?, previous: nil, now: t0) == nil)
    let live = content(.live, startedAt: t0)
    #expect(VoiceLiveActivity.content(for: voice(.ended), previous: live, now: t1) == nil)
  }

  @Test func phasesMapToTheActivityPhase() {
    let live = content(.live, startedAt: t0)
    let cases: [(VoiceFeature.State.Phase, Content.Phase)] = [
      (.connecting, .connecting),
      (.live, .live),
      (.endingAfterGoodbye(spoken: false), .live),
      (.endingAfterGoodbye(spoken: true), .live),
      (.dropped, .ended),
      (.failed("Couldn’t connect"), .ended),
    ]
    for (phase, expected) in cases {
      #expect(VoiceLiveActivity.content(for: voice(phase), previous: live, now: t1)?.phase == expected, "\(phase)")
    }
  }

  @Test func onlyAVisibleReconnectReadsAsReconnecting() {
    let live = content(.live, startedAt: t0)
    #expect(VoiceLiveActivity.content(for: voice(.live) { $0.isReconnecting = true }, previous: live, now: t1) == content(.reconnecting, startedAt: t0))
    #expect(VoiceLiveActivity.content(for: voice(.endingAfterGoodbye(spoken: false)) { $0.isReconnecting = true }, previous: live, now: t1)?.phase == .reconnecting)
    // A drop that couldn't be restored ends the call.
    #expect(VoiceLiveActivity.content(for: voice(.dropped) { $0.isReconnecting = true }, previous: live, now: t1)?.phase == .ended)
  }

  @Test func whatTheCallIsDoingDoesNotShow() {
    let live = content(.live, startedAt: t0)
    var tail = VoiceTranscriptTail()
    let work = VoiceFeature.State.PendingWork(callID: "c", capture: tail.capture())
    let busy = voice(.live) {
      $0.isAssistantSpeaking = true
      $0.pendingWork = [work]
      $0.targetNeedsInput = true
      $0.isAudioInterrupted = true
    }
    #expect(VoiceLiveActivity.content(for: busy, previous: live, now: t1) == live)
  }

  @Test func muteIsCarried() {
    let live = content(.live, startedAt: t0)
    #expect(VoiceLiveActivity.content(for: voice(.live) { $0.isMuted = true }, previous: live, now: t1) == content(.live, isMuted: true, startedAt: t0))
    #expect(VoiceLiveActivity.content(for: voice(.live) { $0.isReconnecting = true; $0.isMuted = true }, previous: live, now: t1) == content(.reconnecting, isMuted: true, startedAt: t0))
  }

  @Test func theTimerStartsWhenTheCallConnectsAndSurvivesReconnects() {
    let connecting = VoiceLiveActivity.content(for: voice(.connecting), previous: nil, now: t0)
    #expect(connecting?.startedAt == nil)
    let live = VoiceLiveActivity.content(for: voice(.live), previous: connecting, now: t0)
    #expect(live?.startedAt == t0)
    let reconnecting = VoiceLiveActivity.content(for: voice(.live) { $0.isReconnecting = true }, previous: live, now: t1)
    #expect(reconnecting?.startedAt == t0)
    let ended = VoiceLiveActivity.content(for: voice(.dropped), previous: reconnecting, now: t1)
    #expect(ended == content(.ended, startedAt: t0))
    // Rejoin starts a new call and a new timer.
    let rejoining = VoiceLiveActivity.content(for: voice(.connecting), previous: ended, now: t1)
    #expect(rejoining?.startedAt == nil)
    #expect(VoiceLiveActivity.content(for: voice(.live), previous: rejoining, now: t1)?.startedAt == t1)
    // A call that never connected has no timer to show.
    #expect(VoiceLiveActivity.content(for: voice(.failed("No key")), previous: connecting, now: t1)?.startedAt == nil)
  }

  @Test func theAttributesNameTheCallsSession() {
    let state = voice(.live)
    #expect(VoiceLiveActivity.attributes(for: VoiceLiveActivity.Call(state)).sessionID == session.id)
    #expect(VoiceLiveActivity.attributes(for: VoiceLiveActivity.Call(state)).serverID == server.id)

    let draft = VoiceFeature.State(server: server, draftDirectory: "/x", model: nil)
    #expect(VoiceLiveActivity.attributes(for: VoiceLiveActivity.Call(draft)).sessionID == "")
  }

  // MARK: Pushing from Home

  @Test func homePushesOnlyWhenWhatTheActivityShowsChanges() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    let pushes = LockIsolated<[Content?]>([])
    let clock = TestClock()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = t0
      $0.continuousClock = clock
      $0.voiceCall.setMuted = { _ in }
      $0.voiceCall.end = {}
      $0.voiceLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    func voiceAction(_ action: VoiceFeature.Action) async {
      await store.send(.sessionDetail(.presented(.voice(.presented(action)))))
    }

    await store.send(.sessionDetail(.presented(.voiceTapped)))
    await voiceAction(.callEvent(.connected))
    await voiceAction(.callEvent(.assistantDelta(itemID: "a", delta: "Sure.")))
    await voiceAction(.callEvent(.assistantDelta(itemID: "a", delta: " The upload")))
    await voiceAction(.callEvent(.userTranscript(itemID: "u", text: "hm", final: false)))
    await voiceAction(.muteTapped)
    // A reconnect shows only once it passes a second.
    await voiceAction(.callEvent(.reconnecting))
    await clock.advance(by: .milliseconds(500))
    await voiceAction(.callEvent(.reconnected))
    await clock.advance(by: .seconds(1))
    await voiceAction(.callEvent(.reconnecting))
    await clock.advance(by: .seconds(1))
    await store.receive(\.sessionDetail.presented.voice.presented.reconnectingShown)
    await voiceAction(.callEvent(.reconnected))
    await voiceAction(.endTapped)
    await store.skipReceivedActions(strict: false)
    // Hung up: dismissed at once, though the call stays while its bar sweeps out.
    #expect(store.state.sessionDetail?.voice?.phase == .ended)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(pushes.value.last == .some(nil))
    await clock.advance(by: .seconds(DotScopeSimulation.exitDuration))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.sessionDetail?.voice == nil)
    try? await Task.sleep(for: .milliseconds(50))

    // Speech, captions, and a reconnect too short to show push nothing.
    #expect(pushes.value == [
      content(.connecting),
      content(.live, startedAt: t0),
      content(.live, isMuted: true, startedAt: t0),
      content(.reconnecting, isMuted: true, startedAt: t0),
      content(.live, isMuted: true, startedAt: t0),
      nil,
    ])
    #expect(store.state.voiceCallActivity == nil)
    await store.skipInFlightEffects()
  }

  // MARK: Commands

  @Test func commandsReachEveryListener() async {
    let commands = VoiceCallCommands()
    let first = commands.stream()
    let second = commands.stream()
    commands.send(.toggleMute)
    commands.send(.end)
    var a = first.makeAsyncIterator()
    var b = second.makeAsyncIterator()
    #expect(await a.next() == .toggleMute)
    #expect(await a.next() == .end)
    #expect(await b.next() == .toggleMute)
    #expect(await b.next() == .end)
  }

  @Test func aCommandNobodyReceivesEndsTheActivities() async {
    let ends = LockIsolated(0)
    let commands = VoiceCallCommands { ends.withValue { $0 += 1 } }
    #expect(commands.send(.end) == false)
    await commands.perform(.toggleMute)
    #expect(ends.value == 1)

    let listener = Task {
      var received: [VoiceCallCommand] = []
      for await command in commands.stream() { received.append(command) }
      return received
    }
    while !commands.send(.toggleMute) { await Task.yield() }
    await commands.perform(.end)
    #expect(ends.value == 1)

    // A listener that went away (Home left mid-call) no longer counts.
    listener.cancel()
    _ = await listener.value
    await commands.perform(.end)
    #expect(ends.value == 2)
  }

  @Test func homeWithoutACallEndsAStrayActivity() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    home.voiceCallActivity = content(.live, startedAt: t0)
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = t0
      $0.voiceLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceCallCommand(.toggleMute))
    await store.finish()
    #expect(pushes.value == [nil])
    #expect(store.state.voiceCallActivity == nil)
  }

  @Test func intentsSendTheirCommand() async throws {
    var commands = VoiceCallCommands.shared.stream().makeAsyncIterator()
    _ = try await ToggleVoiceMuteIntent().perform()
    _ = try await EndVoiceCallIntent().perform()
    #expect(await commands.next() == .toggleMute)
    #expect(await commands.next() == .end)
  }

  @Test func homeForwardsCommandsToTheCall() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    let clock = TestClock()
    let ends = LockIsolated(0)
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = t0
      $0.continuousClock = clock
      $0.voiceCall.setMuted = { _ in }
      $0.voiceCall.end = { ends.withValue { $0 += 1 } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Without a call the commands only end the activity they came from.
    await store.send(.voiceCallCommand(.end))

    await store.send(.sessionDetail(.presented(.voiceTapped)))
    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.connected))))))
    await store.send(.voiceCallCommand(.toggleMute))
    await store.receive(\.sessionDetail.presented.voice.presented.muteTapped)
    #expect(store.state.sessionDetail?.voice?.isMuted == true)
    await store.send(.voiceCallCommand(.end))
    await store.receive(\.sessionDetail.presented.voice.presented.endTapped)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.sessionDetail?.voice?.phase == .ended)
    // The ended call sweeping out ignores the activity's buttons.
    await store.send(.voiceCallCommand(.toggleMute))
    await store.send(.voiceCallCommand(.end))
    #expect(store.state.sessionDetail?.voice?.isMuted == true)
    await clock.advance(by: .seconds(DotScopeSimulation.exitDuration))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.sessionDetail?.voice == nil)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(ends.value == 1)
    await store.skipInFlightEffects()
  }

  @Test func aDroppedOrFailedCallIgnoresTheButtons() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    home.sessionDetail?.voice = voice(.dropped)
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = t0
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.voiceCallCommand(.toggleMute))
    await store.send(.voiceCallCommand(.end))
    // The card stays until the user closes or rejoins it.
    #expect(store.state.sessionDetail?.voice?.phase == .dropped)
    #expect(store.state.sessionDetail?.voice?.isMuted == false)
    await store.skipInFlightEffects()
  }

  // MARK: Leaving Home

  @Test func leavingHomeMidCallEndsTheActivity() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    home.sessionDetail?.voice = voice(.live)
    home.voiceCallActivity = content(.live, startedAt: t0)
    var app = AppFeature.State()
    app.connection = .connected
    app.home = home
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.voiceLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pairingCodeScanned("not a pairing code"))
    await store.finish()
    #expect(store.state.home == nil)
    #expect(pushes.value == [nil])
  }

  @Test func leavingHomeWithoutACallLeavesActivitiesAlone() async {
    var app = AppFeature.State()
    app.connection = .connected
    app.home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.voiceLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pairingCodeScanned("not a pairing code"))
    await store.finish()
    #expect(store.state.home == nil)
    #expect(pushes.value.isEmpty)
  }

  // MARK: The activity

  private final class FakeActivities {
    var showing: Set<String> = []
    /// States that differ from what `showing` implies.
    var states: [String: LiveVoiceActivity.State] = [:]
    var isEnabled = true
    var refusal: (any Error)?
    var requested: [String] = []
    var updates: [(id: String, content: Content)] = []
    var ended: [String] = []
    var recorded: [String] = []
    var reports: [LiveActivityStatus] = []
    let enablement = AsyncStream<Bool>.makeStream()
    let foreground = AsyncStream<Void>.makeStream()
    var stateUpdates: [String: AsyncStream<LiveVoiceActivity.State>.Continuation] = [:]

    func system(clock: some Clock<Duration>) -> LiveVoiceActivity.System {
      LiveVoiceActivity.System(
        areActivitiesEnabled: { [unowned self] in isEnabled },
        state: { [unowned self] id in states[id] ?? (showing.contains(id) ? .active : nil) },
        request: { [unowned self] _, _, _ in
          if let refusal { throw refusal }
          let id = "activity-\(requested.count + 1)"
          requested.append(id)
          showing.insert(id)
          return id
        },
        update: { [unowned self] id, content, _ in updates.append((id, content)) },
        end: { [unowned self] id, _ in
          ended.append(id)
          showing.remove(id)
        },
        endAll: { [unowned self] in
          ended.append(contentsOf: showing.sorted())
          showing = []
        },
        clock: clock,
        enablementUpdates: { [enablement] in enablement.stream },
        foregroundEntries: { [foreground] in foreground.stream },
        stateUpdates: { [unowned self] id in
          let (stream, continuation) = AsyncStream<LiveVoiceActivity.State>.makeStream()
          stateUpdates[id] = continuation
          return stream
        },
        record: { [unowned self] name, detail in recorded.append("\(name) \(detail)") },
        report: { [unowned self] status in reports.append(status) }
      )
    }

    func recorded(_ name: String) -> [String] {
      recorded.filter { $0.hasPrefix(name + " ") }
    }
  }

  private var attributes: VoiceCallActivityAttributes {
    VoiceCallActivityAttributes(serverID: server.id, sessionID: session.id)
  }

  @Test func theHeartbeatStopsWithoutACall() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(activity.isHeartbeating)
    await activity.enqueue(.update(nil, nil))
    #expect(!activity.isHeartbeating)

    // Swiped away mid-call: the next beat finds nothing to keep fresh.
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(activity.isHeartbeating)
    fake.showing.removeAll()
    let updates = fake.updates.count
    await activity.enqueue(.refresh)
    #expect(!activity.isHeartbeating)
    #expect(fake.updates.count == updates)
  }

  @Test func aSwipedAwayCallStaysHiddenButARejoinStartsAfresh() async {
    let fake = FakeActivities()
    let clock = TestClock()
    let activity = LiveVoiceActivity(system: fake.system(clock: clock))

    // Swiped away during the call: it doesn't come back for this call.
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    fake.showing.removeAll()
    await activity.enqueue(.update(content(.live, isMuted: true, startedAt: t0), attributes))
    #expect(fake.requested == ["activity-1"])

    // Its end has nothing to show “Call ended” on.
    await activity.enqueue(.update(content(.ended, startedAt: t0), nil))
    #expect(!fake.updates.contains { $0.content.phase == .ended })

    // The rejoined call gets its own.
    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(fake.requested == ["activity-1", "activity-2"])

    // “Call ended” swiped away during its linger, then a rejoin.
    await activity.enqueue(.update(content(.ended, startedAt: t0), nil))
    #expect(fake.updates.last?.id == "activity-2")
    #expect(fake.updates.last?.content.phase == .ended)
    fake.showing.removeAll()
    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(fake.requested == ["activity-1", "activity-2", "activity-3"])
    #expect(activity.isHeartbeating)

    // The cancelled linger never ends the rejoined call's activity.
    await clock.advance(by: .seconds(LiveVoiceActivity.endedLinger))
    await activity.enqueue(.refresh)
    #expect(fake.ended.isEmpty)
    #expect(fake.showing == ["activity-3"])
    await activity.enqueue(.update(nil, nil))
  }

  // MARK: Background intent

  @Test func theCallTakesOverABackgroundIntentsActivity() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    #expect(await activity.prestart(attributes))
    #expect(fake.requested == ["activity-1"])

    async let started = activity.awaitCall(timeout: .seconds(8))
    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(await started)
    // The same activity, never a second request from the background.
    #expect(fake.requested == ["activity-1"])
    #expect(fake.updates.last?.id == "activity-1")
    await activity.enqueue(.update(nil, nil))
  }

  @Test func aCallThatNeverStartsEndsTheIntentsActivity() async {
    let fake = FakeActivities()
    let clock = TestClock()
    let activity = LiveVoiceActivity(system: fake.system(clock: clock))
    #expect(await activity.prestart(attributes))

    async let started = activity.awaitCall(timeout: .seconds(8))
    // Lets the timeout's sleep start before the clock moves.
    for _ in 0..<20 { await Task.yield() }
    await clock.advance(by: .seconds(8))
    #expect(await started == false)
    #expect(fake.ended == ["activity-1"])
    #expect(fake.showing.isEmpty)
  }

  @Test func aRefusedPrestartLeavesNothingWaiting() async {
    let fake = FakeActivities()
    fake.refusal = ActivityAuthorizationError.denied
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    #expect(await activity.prestart(attributes) == false)
    #expect(await activity.awaitCall(timeout: .seconds(8)) == false)
  }

  @Test func aCallAlreadyShowingCountsAsStarted() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(await activity.prestart(attributes))
    #expect(await activity.awaitCall(timeout: .seconds(8)))
    #expect(fake.requested == ["activity-1"])
    await activity.enqueue(.update(nil, nil))
  }

  // MARK: Settings and diagnostics

  @Test func aCallAsksEvenWhenSettingsReadsOffAndRecordsWhy() async {
    let fake = FakeActivities()
    fake.isEnabled = false
    fake.refusal = ActivityAuthorizationError.denied
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    #expect(fake.recorded == ["live_activity_enablement off"])

    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(fake.recorded("live_activity_failed") == ["live_activity_failed enabled=false error=ActivityAuthorizationError.denied"])
    #expect(fake.reports.last == LiveActivityStatus(isEnabled: false, last: "Couldn’t start: ActivityAuthorizationError.denied"))
    #expect(fake.reports.last?.summary == "Off in Settings · Couldn’t start: ActivityAuthorizationError.denied")
    #expect(!activity.isHeartbeating)

    // The call's updates don't ask again while nothing changed.
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    await activity.enqueue(.update(content(.live, isMuted: true, startedAt: t0), attributes))
    #expect(fake.recorded("live_activity_failed").count == 1)

    // Turned on in Settings mid-call: the call's activity starts.
    fake.isEnabled = true
    fake.refusal = nil
    await activity.enqueue(.enablementChanged(true))
    #expect(fake.requested == ["activity-1"])
    #expect(fake.recorded("live_activity_retry") == ["live_activity_retry enabled"])
    #expect(fake.recorded("live_activity_started") == ["live_activity_started id=activity-1 enabled=true phase=live"])
    #expect(fake.reports.last == LiveActivityStatus(isEnabled: true, last: "Started"))
    #expect(activity.isHeartbeating)
    await activity.enqueue(.update(nil, nil))
    #expect(fake.recorded("live_activity_ended") == ["live_activity_ended id=activity-1"])
  }

  @Test func anUpdateAsksAgainOnceSettingsChanged() async {
    let fake = FakeActivities()
    fake.isEnabled = false
    fake.refusal = ActivityAuthorizationError.denied
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.connecting), attributes))

    // No enablement update arrived (the app was suspended), but Settings now allows it.
    fake.isEnabled = true
    fake.refusal = nil
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(fake.requested == ["activity-1"])
    await activity.enqueue(.update(nil, nil))
  }

  @Test func returningToTheForegroundRetriesAFailedStart() async {
    let fake = FakeActivities()
    // Started in the background: ActivityKit only starts activities in the foreground.
    fake.refusal = ActivityAuthorizationError.visibility
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))

    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(fake.recorded("live_activity_failed") == ["live_activity_failed enabled=true error=ActivityAuthorizationError.visibility"])

    fake.refusal = nil
    fake.foreground.continuation.yield()
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { !fake.requested.isEmpty }
    #expect(fake.requested == ["activity-1"])
    #expect(fake.recorded("live_activity_retry") == ["live_activity_retry foreground"])

    // Once it shows, coming back again doesn't start another.
    fake.foreground.continuation.yield()
    await activity.enqueue(.refresh)
    #expect(fake.requested == ["activity-1"])
    await activity.enqueue(.update(nil, nil))
  }

  @Test func settingsChangesArriveFromTheSystem() async {
    let fake = FakeActivities()
    fake.isEnabled = false
    fake.refusal = ActivityAuthorizationError.denied
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.connecting), attributes))

    fake.isEnabled = true
    fake.refusal = nil
    fake.enablement.continuation.yield(true)
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { !fake.requested.isEmpty }
    #expect(fake.requested == ["activity-1"])
    #expect(fake.recorded("live_activity_enablement") == ["live_activity_enablement off", "live_activity_enablement on"])
    await activity.enqueue(.update(nil, nil))
  }

  @Test func aDismissalTheSystemReportsKeepsTheCallsActivityAway() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(fake.requested == ["activity-1"])

    fake.showing.removeAll()
    fake.stateUpdates["activity-1"]?.yield(.dismissed)
    await eventually(timeout: .seconds(1), step: .milliseconds(5)) { !fake.recorded("live_activity_state").isEmpty }
    await activity.enqueue(.refresh)
    #expect(fake.recorded("live_activity_state") == ["live_activity_state dismissed id=activity-1"])
    #expect(fake.reports.last?.last == "dismissed during the call")
    #expect(!activity.isHeartbeating)

    // Neither the call's updates nor a return to the foreground bring it back.
    await activity.enqueue(.update(content(.live, isMuted: true, startedAt: t0), attributes))
    await activity.enqueue(.retry)
    #expect(fake.requested == ["activity-1"])

    // The next call gets its own.
    await activity.enqueue(.update(nil, nil))
    await activity.enqueue(.update(content(.connecting), attributes))
    #expect(fake.requested == ["activity-1", "activity-2"])
    await activity.enqueue(.update(nil, nil))
  }

  @Test func aPendingActivityIsStillTheCalls() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.connecting), attributes))
    fake.states["activity-1"] = .pending
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    #expect(fake.requested == ["activity-1"])
    #expect(fake.updates.last?.id == "activity-1")
    #expect(fake.recorded("live_activity_dismissed").isEmpty)
    #expect(fake.recorded("live_activity_update") == ["live_activity_update phase=live id=activity-1"])
    await activity.enqueue(.update(nil, nil))
  }

  @Test func aSwipeTheAppNoticesIsRecorded() async {
    let fake = FakeActivities()
    let activity = LiveVoiceActivity(system: fake.system(clock: TestClock()))
    await activity.enqueue(.update(content(.live, startedAt: t0), attributes))
    fake.showing.removeAll()
    await activity.enqueue(.update(content(.live, isMuted: true, startedAt: t0), attributes))
    #expect(fake.recorded("live_activity_dismissed") == ["live_activity_dismissed state=gone id=activity-1"])
    await activity.enqueue(.update(nil, nil))
  }

  // MARK: Renames

  @Test func renamingTheCallsSessionRenamesTheCallButPushesNothing() async {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    home.sessionDetail?.voice = voice(.live)
    // A draft call's new session may not be discovered as family yet.
    home.sessionDetail?.familySessions = []
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = t0
      $0.voiceLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.sessionRenamed(sessionID: session.id, title: "Upload retries")))
    await store.receive(\.sessionDetail.presented.familySessionRenamed)
    #expect(store.state.sessionDetail?.voice?.sessionTitle == "Upload retries")

    // Another session's rename leaves the call alone.
    await store.send(.sessionDetail(.presented(.familySessionRenamed(sessionID: "ses_other", title: "Other"))))
    #expect(store.state.sessionDetail?.voice?.sessionTitle == "Upload retries")

    try? await Task.sleep(for: .milliseconds(50))
    // The activity shows no title.
    #expect(pushes.value.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func anObservedTitleRenamesTheCall() {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    var detail = home.makeDetail(for: session)
    detail.voice = voice(.live)
    var renamed = session
    // The server's automatic title for the session a draft call created.
    renamed.title = "Upload retries"
    detail.updateObservedSession(renamed)
    #expect(detail.voice?.sessionTitle == "Upload retries")

    var other = session
    other.id = "ses_other"
    other.title = "Other"
    detail.updateObservedSession(other)
    #expect(detail.voice?.sessionTitle == "Upload retries")
  }
}
