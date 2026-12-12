import AVFoundation
import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

extension SoundEffectsClient {
  /// Records each sound as `sound.<name>` into the haptics log, so a test
  /// sees the sound land beside its haptic.
  static func recording(_ log: LockIsolated<[String]>) -> Self {
    Self(
      play: { effect in log.withValue { $0.append("sound.\(effect.rawValue)") } },
      prepare: { log.withValue { $0.append("sound.prepare") } }
    )
  }
}

/// Sound Effects (experimental, OC-588): which events play which sound, and
/// when they stay silent (`SoundEffectsClient.swift`).
@MainActor
struct SoundEffectsTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
  private var permission: OpenCodePermissionRequest {
    try! JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_1","sessionID":"ses_1","action":"shell","resources":["git status"],
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"}}
    """#.utf8))
  }

  private func features(_ on: Bool) -> ExperimentalFeatures { .enabling(on ? [.soundEffects] : []) }

  private func calling(_ state: inout SessionFeature.State) {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.voice = voice
  }

  private func sessionStore(
    _ state: SessionFeature.State? = nil,
    on: Bool,
    _ log: LockIsolated<[String]>,
    defaults: UserDefaults? = nil
  ) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state ?? SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.haptics = .recording(log)
      $0.soundEffects = .recording(log)
      $0.experimentalFeatures = features(on)
      if let defaults { $0.defaultAppStorage = defaults }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  // MARK: Needs Input

  @Test(arguments: [(true, false, ["attention", "sound.needsInput"]), (false, false, ["attention"]), (true, true, [])])
  func aDockedRequestPlaysNeedsInputWithItsAttention(on: Bool, inCall: Bool, expected: [String]) async {
    let log = LockIsolated<[String]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    if inCall { calling(&state) }
    let store = sessionStore(state, on: on, log)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: []))))
    #expect(log.value == expected)
    await store.skipInFlightEffects(strict: false)
  }

  private var cleanup: OpenCodePermissionRequest {
    try! JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_2","sessionID":"ses_1","action":"shell","resources":["rm -rf build"],
     "source":{"type":"tool","messageID":"msg_2","id":"call_2"}}
    """#.utf8))
  }

  private func exhaustiveSessionStore(on: Bool, _ log: LockIsolated<[String]>) -> TestStoreOf<SessionFeature> {
    TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(log)
      $0.soundEffects = .recording(log)
      $0.experimentalFeatures = features(on)
    }
  }

  /// What's waiting when the screen opens is the baseline: its haptic, no
  /// sound. A request new after it arrived live and plays Needs Input.
  @Test func requestsWaitingAtOpenPlayNoSoundButOneArrivingAfterDoes() async {
    let log = LockIsolated<[String]>([])
    let store = exhaustiveSessionStore(on: true, log)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: [])))) {
      $0.permissionRequests = [permission]
      $0.requestArrivalsAreLive = true
      $0.beginAnswering()
    }
    #expect(log.value == ["attention"])

    // The same snapshot again (a later poll): nothing new.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: []))))
    #expect(log.value == ["attention"])

    // An event's reread brings a new one.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission, cleanup], forms: [])))) {
      $0.permissionRequests = [permission, cleanup]
    }
    #expect(log.value == ["attention", "attention", "sound.needsInput"])
  }

  /// Losing the connection drops the baseline: the reconnect's snapshot
  /// lists what arrived in the gap as already waiting, without a sound.
  @Test func aReconnectSnapshotPlaysNoSound() async {
    let log = LockIsolated<[String]>([])
    let store = exhaustiveSessionStore(on: true, log)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }
    await store.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestFailureAwaitingReconnect = true
      $0.requestArrivalsAreLive = false
    }
    // The reconnect's poll delivers this read (driven end to end below).
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: [])))) {
      $0.permissionRequests = [permission]
      $0.requestFailureAwaitingReconnect = false
      $0.requestArrivalsAreLive = true
      $0.beginAnswering()
    }
    #expect(log.value == ["attention"])
  }

  @Test func aReconnectThroughThePollPlaysNoSound() async {
    let log = LockIsolated<[String]>([])
    let requests = LockIsolated(OpenCodePendingRequests(permissions: [], forms: []))
    let store = sessionStore(on: true, log)
    store.dependencies.openCodeClient.familyPendingRequests = { _, _, _ in requests.value }
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    await store.send(.requestsConnectionChanged(false))
    let waiting = OpenCodePendingRequests(permissions: [permission], forms: [])
    requests.setValue(waiting)
    await store.send(.requestsConnectionChanged(true))
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.permissionRequests == [permission])
    #expect(!log.value.contains("sound.needsInput"))
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Error

  @Test(arguments: [(true, false, ["error", "sound.error"]), (false, false, ["error"]), (true, true, ["error"])])
  func aFailedSendPlaysErrorWithItsHaptic(on: Bool, inCall: Bool, expected: [String]) async {
    let log = LockIsolated<[String]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    if inCall { calling(&state) }
    let store = sessionStore(state, on: on, log)
    await store.send(.promptFailed(
      sessionID: session.id,
      OpenCodeClientError(message: "Offline"),
      .init(messageID: "msg_1", text: "Ship it", attachments: [], requestEpoch: 1)
    ))
    #expect(log.value == expected)
  }

  // MARK: Send

  @Test(arguments: [(true, true, ["tap", "sound.send"]), (true, false, ["tap"]), (false, true, ["tap"])])
  func sendPlaysOnlyWithSendSound(on: Bool, sendSound: Bool, expected: [String]) async {
    let defaults = UserDefaults(suiteName: "sound-effects-\(UUID().uuidString)")!
    withDependencies { $0.defaultAppStorage = defaults } operation: {
      @Shared(.soundEffectsSend) var send
      $send.withLock { $0 = sendSound }
    }
    let log = LockIsolated<[String]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Ship it"
    let store = sessionStore(state, on: on, log, defaults: defaults)
    await store.send(.sendTapped)
    #expect(log.value == expected)
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Reply Done and Needs Input notices

  private func home(inCall: Bool = false, settled: Bool = true) -> HomeFeature.State {
    let sessions = [
      OpenCodeSession(id: "upload", title: "Upload tests", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 1_000, viewedMilliseconds: 1_000),
      OpenCodeSession(id: "login", title: "Fix login flow", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), idleMilliseconds: 1_000, viewedMilliseconds: 1_000),
    ]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.hasConnected = true
    state.noticeReadiness = settled ? .settled : .unsettled
    state.sessionDetail = state.makeDraft()
    state.sessionDetail?.isVisible = true
    if inCall, var detail = state.sessionDetail {
      calling(&detail)
      state.sessionDetail = detail
    }
    return state
  }

  private func homeStore(_ state: HomeFeature.State, on: Bool, _ log: LockIsolated<[String]>) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date = .constant(Date(timeIntervalSince1970: 100))
      $0.inAppNoticeSettings = .constant(.all)
      $0.haptics = .recording(log)
      $0.soundEffects = .recording(log)
      $0.experimentalFeatures = features(on)
      $0.accessibilityAnnouncer = .init { _, _ in }
      $0.deliveredNotifications = .init(removeAll: { _ in }, removeNeedsInput: { _ in })
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "offline") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func finishLogin(in store: TestStoreOf<HomeFeature>) async {
    var sessions = store.state.sessions
    let index = sessions.firstIndex { $0.id == "login" }!
    sessions[index].idleMilliseconds = 2_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: sessions, activeSessionIDs: [])))
  }

  @Test(arguments: [(true, false, ["sound.replyDone"]), (false, false, []), (true, true, [])])
  func aDoneNoticePlaysReplyDone(on: Bool, inCall: Bool, expected: [String]) async {
    let log = LockIsolated<[String]>([])
    let store = homeStore(home(inCall: inCall), on: on, log)
    await finishLogin(in: store)
    #expect(store.state.inAppNotice?.status == "Done")
    #expect(log.value == expected)
    await store.skipInFlightEffects()
  }

  @Test(arguments: [(true, false, ["attention", "sound.needsInput"]), (false, false, ["attention"]), (true, true, [])])
  func aNeedsInputNoticePlaysNeedsInputWithItsAttention(on: Bool, inCall: Bool, expected: [String]) async {
    let log = LockIsolated<[String]>([])
    let store = homeStore(home(inCall: inCall), on: on, log)
    await store.send(.attentionRefreshed(["upload"]))
    #expect(store.state.inAppNotice?.status == "Needs your input")
    #expect(log.value == expected)
    await store.skipInFlightEffects()
  }

  /// What finished while away (launch, reconnect) shows no notice and plays nothing.
  @Test func theBacklogBeforeNoticesSettleIsSilent() async {
    let log = LockIsolated<[String]>([])
    let store = homeStore(home(settled: false), on: true, log)
    await finishLogin(in: store)
    await store.send(.attentionRefreshed(["upload"]))
    #expect(store.state.inAppNotice == nil)
    #expect(log.value.isEmpty)
    await store.skipInFlightEffects()
  }

  // MARK: Catch Up Done

  @Test(arguments: [(true, ["success", "sound.catchUpDone"]), (false, ["success"])])
  func finishingCatchUpPlaysCatchUpDoneWithItsSuccess(on: Bool, expected: [String]) async {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let stack = CatchUpFeature.Stack(queue: [], returnSessionID: "read")
    let store = TestStore(initialState: CatchUpFeature.State(stack: stack)) { CatchUpFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics = .recording(log)
      $0.soundEffects = .recording(log)
      $0.experimentalFeatures = features(on)
    }
    let timeline = CatchUpFinishTimeline.current(reducedMotion: false)

    await store.send(.finished(reducedMotion: false)) {
      $0.stack = nil
      $0.exitingStack = stack
      $0.justFinished = true
      $0.finishes = 1
    }
    await clock.advance(by: .seconds(timeline.checkTime))
    await store.receive(\.finishChecked)
    #expect(log.value == expected)
    await clock.advance(by: .seconds(timeline.restEnd))
    await store.receive(\.finishRested) {
      $0.justFinished = false
    }
    #expect(log.value == expected)
  }

  // MARK: Settings

  @Test func settingsPrepareTheSoundsAndSampleTheVolume() async {
    let defaults = UserDefaults(suiteName: "sound-effects-settings-\(UUID().uuidString)")!
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: HomeSettingsFeature.State(server: server, isSidebarShown: Shared(value: false))) {
      HomeSettingsFeature()
    } withDependencies: {
      $0.defaultAppStorage = defaults
      $0.haptics = .recording(log)
      $0.soundEffects = .recording(log)
    }

    await store.send(.experimentalFeatureChanged(.soundEffects, true))
    #expect(log.value == ["sound.prepare"])
    #expect(defaults.bool(forKey: "experimental-sound-effects"))

    await store.send(.soundEffectsVolumeChanged(0.4))
    #expect(log.value == ["sound.prepare", "sound.replyDone"])
    #expect(defaults.double(forKey: "sound-effects-volume") == 0.4)
    await store.send(.soundEffectsVolumeChanged(0.4))
    #expect(log.value == ["sound.prepare", "sound.replyDone"], "an unchanged level plays no sample")
    await store.send(.soundEffectsVolumeChanged(3))
    #expect(defaults.double(forKey: "sound-effects-volume") == 1)

    await store.send(.soundEffectsSendChanged(true))
    #expect(defaults.bool(forKey: "sound-effects-send"))

    await store.send(.experimentalFeatureChanged(.soundEffects, false))
    #expect(log.value == ["sound.prepare", "sound.replyDone", "sound.replyDone"])
  }

  @Test func soundEffectsAreOffByDefault() {
    let defaults = UserDefaults(suiteName: "sound-effects-default-\(UUID().uuidString)")!
    withDependencies { $0.defaultAppStorage = defaults } operation: {
      #expect(ExperimentalFeatures.liveValue(.soundEffects) == false)
      @Shared(.soundEffectsSend) var send
      @Shared(.soundEffectsVolume) var volume
      #expect(send == false)
      #expect(volume == 1)
    }
  }

  // MARK: The live gate

  private final class Output: SoundEffectOutput, @unchecked Sendable {
    let played = LockIsolated<[String]>([])
    func prepare() {}
    func play(_ effect: SoundEffect, volume: Float) {
      played.withValue { $0.append("\(effect.rawValue)@\(volume)") }
    }
  }

  private final class Moment {
    var volume = 1.0
    var now = ContinuousClock.now
  }

  private func live(_ moment: Moment, _ output: Output) -> LiveSoundEffects {
    LiveSoundEffects(
      now: { moment.now },
      volume: { moment.volume },
      output: output
    )
  }

  @Test func theLiveGateStaysSilentAtZeroVolume() {
    let moment = Moment(), output = Output()
    let sounds = live(moment, output)

    moment.volume = 0
    #expect(!sounds.play(.needsInput), "at zero volume")
    #expect(output.played.value.isEmpty)

    moment.volume = 0.5
    #expect(sounds.play(.needsInput))
    #expect(output.played.value == ["needsInput@0.5"])
  }

  /// One sound per burst: inside a second only a more urgent one plays.
  @Test func burstsPlayOneSoundUnlessAMoreUrgentOneArrives() {
    let moment = Moment(), output = Output()
    let sounds = live(moment, output)

    #expect(sounds.play(.replyDone))
    moment.now += .milliseconds(200)
    #expect(!sounds.play(.replyDone), "two replies in a burst play once")
    moment.now += .milliseconds(100)
    #expect(sounds.play(.needsInput), "a request outranks a reply")
    moment.now += .milliseconds(200)
    #expect(!sounds.play(.error), "an error doesn't outrank a request")
    #expect(!sounds.play(.needsInput))
    moment.now += .milliseconds(900)
    #expect(sounds.play(.replyDone), "a second after the last sound, a reply plays again")
    #expect(output.played.value == ["replyDone@1.0", "needsInput@1.0", "replyDone@1.0"])
  }

  @Test func priorityRunsFromSendToNeedsInput() {
    let order = SoundEffect.allCases.sorted { $0.priority < $1.priority }
    #expect(order == [.send, .replyDone, .catchUpDone, .error, .needsInput])
  }
}

/// The session side of Sound Effects (`SoundEffectsPlayback.swift`): never
/// activated by a preload, borrowed only while idle, given back as a sound
/// ends, and given up at once when anything else needs the audio.
@MainActor
struct SoundEffectsPlaybackTests {
  private final class Audio: SoundEffectsAudio, @unchecked Sendable {
    let log: LockIsolated<[String]>
    let finishes = LockIsolated<[@Sendable () -> Void]>([])
    private let loaded = LockIsolated(false)

    init(_ log: LockIsolated<[String]>) { self.log = log }

    func load() {
      guard !loaded.value else { return }
      loaded.setValue(true)
      log.withValue { $0.append("load") }
    }
    func activate() throws { log.withValue { $0.append("activate") } }
    func deactivate() throws { log.withValue { $0.append("deactivate") } }
    func start(_ effect: SoundEffect, volume: Float, finished: @escaping @Sendable () -> Void) -> Bool {
      log.withValue { $0.append("start \(effect.rawValue)@\(volume)") }
      finishes.withValue { $0.append(finished) }
      return true
    }
    func stop() { log.withValue { $0.append("stop") } }
    /// The `n`th sound started plays out.
    func finish(_ n: Int) { finishes.value[n]() }
  }

  private struct Rig {
    let log = LockIsolated<[String]>([])
    let owner = AudioSessionOwner()
    let center = NotificationCenter()
    let audio: Audio
    let playback: SoundEffectsPlayback

    init() {
      audio = Audio(log)
      playback = SoundEffectsPlayback(owner: owner, audio: audio, notifications: center, appIsActive: true) { $0() }
    }

    func holder() -> AudioSessionOwner.Holder {
      let log = log
      return owner.holder { log.withValue { $0.append("holder.deactivate") } }
    }

    func post(_ name: Notification.Name, _ userInfo: [AnyHashable: Any]? = nil) {
      center.post(name: name, object: nil, userInfo: userInfo)
    }
  }

  @Test func preloadingNeverTouchesTheSession() {
    let rig = Rig()
    rig.playback.prepare()
    #expect(rig.log.value == ["load"])
  }

  @Test func aPermittedSoundActivatesAmbientThenGivesTheSessionBack() {
    let rig = Rig()
    rig.playback.play(.replyDone, volume: 0.5)
    #expect(rig.log.value == ["load", "activate", "start replyDone@0.5"])
    #expect(rig.playback.isPlaying)
    rig.audio.finish(0)
    #expect(rig.log.value == ["load", "activate", "start replyDone@0.5", "deactivate"])
    #expect(!rig.playback.isPlaying)
  }

  @Test func aHeldSessionIsNeverActivated() throws {
    let rig = Rig()
    let holder = rig.holder()
    try holder.activate { rig.log.withValue { $0.append("holder.activate") } }
    rig.playback.play(.needsInput, volume: 1)
    #expect(rig.log.value == ["holder.activate", "load"])
    holder.release()
    #expect(rig.log.value == ["holder.activate", "load", "holder.deactivate"])
  }

  /// A call, dictation or media stops the sound before it touches the
  /// session, and keeps the session: no deactivation under it.
  @Test func aHolderActivatingStopsTheSoundFirst() throws {
    let rig = Rig()
    rig.playback.play(.catchUpDone, volume: 1)
    let holder = rig.holder()
    try holder.activate { rig.log.withValue { $0.append("holder.activate") } }
    #expect(rig.log.value == ["load", "activate", "start catchUpDone@1.0", "stop", "holder.activate"])
    #expect(!rig.playback.isPlaying)
    rig.audio.finish(0)
    #expect(rig.log.value.last == "holder.activate", "a late finish leaves the holder's session alone")
    holder.release()
  }

  @Test(arguments: [
    (UIApplication.didEnterBackgroundNotification, nil),
    (AVAudioSession.routeChangeNotification, AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue),
    (AVAudioSession.routeChangeNotification, AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue),
  ] as [(Notification.Name, UInt?)])
  func leavingOrARouteChangeStopsAndGivesTheSessionBack(name: Notification.Name, reason: UInt?) {
    let rig = Rig()
    rig.playback.play(.replyDone, volume: 1)
    rig.post(name, reason.map { [AVAudioSessionRouteChangeReasonKey: $0] })
    #expect(rig.log.value == ["load", "activate", "start replyDone@1.0", "stop", "deactivate"])
    #expect(!rig.playback.isPlaying)
    rig.audio.finish(0)
    #expect(rig.log.value.count == 5, "no second deactivation")
  }

  /// An interruption has already taken the session: stop, nothing to give back.
  @Test func anInterruptionStopsWithoutDeactivating() {
    let rig = Rig()
    rig.playback.play(.error, volume: 1)
    rig.post(AVAudioSession.interruptionNotification, [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
    #expect(rig.log.value == ["load", "activate", "start error@1.0", "stop"])
    #expect(!rig.playback.isPlaying)
  }

  /// Activating for a sound posts a category change; it and an interruption
  /// ending leave the sound playing.
  @Test func ourOwnCategoryChangeKeepsPlaying() {
    let rig = Rig()
    rig.playback.play(.replyDone, volume: 1)
    rig.post(AVAudioSession.routeChangeNotification, [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue])
    rig.post(AVAudioSession.routeChangeNotification, [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue])
    rig.post(AVAudioSession.interruptionNotification, [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
    #expect(rig.log.value == ["load", "activate", "start replyDone@1.0"])
    #expect(rig.playback.isPlaying)
  }

  /// Leaving lands between `play` and its queued work: the work rechecks
  /// and never activates, so nothing plays in the background.
  @Test func leavingBeforeTheQueuedPlayRunsKeepsItSilent() {
    let log = LockIsolated<[String]>([])
    let queued = LockIsolated<[@Sendable () -> Void]>([])
    let center = NotificationCenter()
    let playback = SoundEffectsPlayback(owner: AudioSessionOwner(), audio: Audio(log), notifications: center, appIsActive: true) { work in
      queued.withValue { $0.append(work) }
    }
    let runQueued = { queued.withValue { work in work.forEach { $0() }; work = [] } }

    playback.play(.needsInput, volume: 1)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    runQueued()
    #expect(log.value == ["load"])
    #expect(!playback.isPlaying)

    // Back in front, sounds play again.
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    playback.play(.needsInput, volume: 1)
    runQueued()
    #expect(log.value == ["load", "activate", "start needsInput@1.0"])
  }

  /// Inactive (Control Center, a system alert) holds new sounds too.
  @Test func anInactiveAppPlaysNothing() {
    let log = LockIsolated<[String]>([])
    let playback = SoundEffectsPlayback(owner: AudioSessionOwner(), audio: Audio(log), notifications: NotificationCenter(), appIsActive: false) { $0() }
    playback.play(.replyDone, volume: 1)
    #expect(log.value == ["load"])
  }

  @Test func nothingPlayingMeansNothingToStop() {
    let rig = Rig()
    rig.post(UIApplication.didEnterBackgroundNotification)
    #expect(rig.log.value.isEmpty)
  }

  /// A more urgent sound inside a burst replaces the first; only the last
  /// one's end gives the session back.
  @Test func aSecondSoundReplacesTheFirst() {
    let rig = Rig()
    rig.playback.play(.replyDone, volume: 1)
    rig.playback.play(.needsInput, volume: 1)
    #expect(rig.log.value == ["load", "activate", "start replyDone@1.0", "stop", "activate", "start needsInput@1.0"])
    rig.audio.finish(0)
    #expect(rig.log.value.last == "start needsInput@1.0", "the replaced sound's end changes nothing")
    rig.audio.finish(1)
    #expect(rig.log.value.last == "deactivate")
    #expect(!rig.playback.isPlaying)
  }
}
