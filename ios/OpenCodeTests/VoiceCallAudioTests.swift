import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct VoiceCallAudioTests {
  private let connection = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
  private let song = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, title: "Song", duration: 192)
  private let clip = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!, title: "Clip", duration: 4)

  private func play(_ id: Int, url: String? = "https://example.com/song.mp3", title: String? = "Song") -> ClientToolCall {
    ClientToolCall(connection: connection, id: .number(id), tool: .voicePlayAudio, sessionID: "ses_agent", url: url, title: title)
  }

  private func control(_ id: Int, _ action: String) -> ClientToolCall {
    ClientToolCall(connection: connection, id: .number(id), tool: .voiceAudioControl, action: action)
  }

  /// The player's side: what was asked of it, its events, and what `play`
  /// returns; and the socket's, which takes one reply per call (`replies`
  /// holds those that went out) and none once it's `gone`.
  private nonisolated final class Player: Sendable {
    let calls = LockIsolated<[String]>([])
    let replies = LockIsolated<[ClientToolResult]>([])
    let answered = LockIsolated<Set<JSONRPCID>>([])
    let gone = LockIsolated(false)
    let haptics = LockIsolated<[String]>([])
    let results: LockIsolated<[Result<CallAudioTrack, CallAudioFailure>]>
    private let listener = LockIsolated<AsyncStream<CallAudioEvent>.Continuation?>(nil)

    init(_ results: [Result<CallAudioTrack, CallAudioFailure>]) {
      self.results = LockIsolated(results)
    }

    /// A fresh stream per listen, as the live player's.
    func events() -> AsyncStream<CallAudioEvent> {
      let (stream, continuation) = AsyncStream<CallAudioEvent>.makeStream()
      listener.setValue(continuation)
      return stream
    }

    func reply(_ call: ClientToolCall, _ result: ClientToolResult) -> Bool {
      guard !gone.value, answered.withValue({ $0.insert(call.id).inserted }) else { return false }
      replies.withValue { $0.append(result) }
      return true
    }

    func client() -> CallAudioClient {
      CallAudioClient(
        play: { url, title in
          self.calls.withValue { $0.append("play \(url.absoluteString) \(title ?? "-")") }
          return self.results.withValue { $0.removeFirst() }
        },
        pause: { self.calls.withValue { $0.append("pause") } },
        resume: { self.calls.withValue { $0.append("resume") } },
        stop: { self.calls.withValue { $0.append("stop") } },
        stopTrack: { id in self.calls.withValue { $0.append("stop \(id.uuidString.suffix(2))") } },
        events: { self.events() }
      )
    }

    func yield(_ event: CallAudioEvent) async {
      for _ in 0..<1_000 where listener.value == nil { await Task.yield() }
      listener.value?.yield(event)
    }
  }

  /// Holds a download until the test opens it, cancelled or not.
  private nonisolated final class Gate: Sendable {
    private let state = LockIsolated<(isOpen: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    func wait() async {
      await withCheckedContinuation { continuation in
        let isOpen = state.withValue { state in
          if !state.isOpen { state.waiter = continuation }
          return state.isOpen
        }
        if isOpen { continuation.resume() }
      }
    }

    func open() {
      let waiter = state.withValue { state in
        state.isOpen = true
        defer { state.waiter = nil }
        return state.waiter
      }
      waiter?.resume()
    }
  }

  private func until(_ condition: () -> Bool) async {
    for _ in 0..<10_000 where !condition() { await Task.yield() }
  }

  private func makeStore(
    _ player: Player,
    initialState: VoiceCallAudioFeature.State = .init(),
    play: (@Sendable (URL, String?) async -> Result<CallAudioTrack, CallAudioFailure>)? = nil
  ) -> TestStoreOf<VoiceCallAudioFeature> {
    TestStore(initialState: initialState) { VoiceCallAudioFeature() } withDependencies: {
      $0.haptics = .recording(player.haptics)
      $0.clientTools.reply = { call, result in player.reply(call, result) }
      $0.callAudio = player.client()
      if let play { $0.callAudio.play = play }
    }
  }

  private var playing: VoiceCallAudioFeature.State {
    var state = VoiceCallAudioFeature.State()
    state.track = song
    return state
  }

  @Test func playStartsAndRepliesWithTheTrack() async {
    let player = Player([.success(song)])
    let store = makeStore(player)
    let call = play(1)

    await store.send(.playRequested(call)) { $0.loading = call }
    await store.receive(.started(call, .success(song), replied: true)) {
      $0.loading = nil
      $0.track = song
    }
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()

    #expect(player.calls.value == ["play https://example.com/song.mp3 Song", "stop"])
    #expect(player.replies.value == [ClientToolResult(content: [.text(
      "Playing “Song” on the call (3:12). It ducks while anyone speaks; use ios_voice_audio_control to pause, resume or stop it."
    )])])
  }

  @Test func duckAndUnduckFollowThePlayer() async {
    let player = Player([.success(song)])
    let store = makeStore(player)
    let call = play(1)

    await store.send(.playRequested(call)) { $0.loading = call }
    await store.receive(.started(call, .success(song), replied: true)) {
      $0.loading = nil
      $0.track = song
    }
    await player.yield(.ducked(true))
    await store.receive(.player(.ducked(true))) { $0.isDucked = true }
    await player.yield(.ducked(false))
    await store.receive(.player(.ducked(false))) { $0.isDucked = false }
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()
  }

  @Test func pauseAndResumeFromTheRowAndFromTheAgent() async {
    let player = Player([])
    let store = makeStore(player, initialState: playing)

    await store.send(.pauseTapped) { $0.isPaused = true }
    // Already paused: nothing to do, no haptic.
    await store.send(.pauseTapped)
    await store.send(.resumeTapped) { $0.isPaused = false }
    await store.send(.controlRequested(control(2, "pause"))) { $0.isPaused = true }
    await store.send(.controlRequested(control(3, "resume"))) { $0.isPaused = false }
    await store.send(.controlRequested(control(4, "rewind")))
    await store.finish()

    #expect(player.haptics.value == ["tap", "tap"])
    #expect(player.calls.value == ["pause", "resume", "pause", "resume"])
    #expect(player.replies.value == [
      ClientToolResult(content: [.text("Paused.")]),
      ClientToolResult(content: [.text("Resumed.")]),
      .failure(VoiceCallAudioFeature.Reply.badAction),
    ])
  }

  @Test func stopFromTheRowClearsIt() async {
    let player = Player([])
    let store = makeStore(player, initialState: playing)

    await store.send(.stopTapped) { $0.track = nil }
    // Nothing left to control.
    await store.send(.controlRequested(control(2, "resume")))
    await store.finish()

    #expect(player.haptics.value == ["cancel"])
    #expect(player.calls.value == ["stop"])
    #expect(player.replies.value == [.failure(VoiceCallAudioFeature.Reply.nothingPlaying)])
  }

  @Test func stopFromTheAgent() async {
    let player = Player([])
    let store = makeStore(player, initialState: playing)

    await store.send(.controlRequested(control(2, "stop"))) { $0.track = nil }
    await store.finish()

    #expect(player.haptics.value.isEmpty)
    #expect(player.replies.value == [ClientToolResult(content: [.text("Stopped.")])])
  }

  @Test func aTrackThatFinishesClearsTheRow() async {
    let player = Player([.success(clip)])
    let store = makeStore(player)
    let call = play(1, url: "https://example.com/clip.wav", title: nil)

    await store.send(.playRequested(call)) { $0.loading = call }
    await store.receive(.started(call, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
    }
    // A replaced track's end is ignored.
    await player.yield(.finished(song.id))
    await store.receive(.player(.finished(song.id)))
    await player.yield(.finished(clip.id))
    await store.receive(.player(.finished(clip.id))) { $0.track = nil }
    await store.finish()

    #expect(player.calls.value == ["play https://example.com/clip.wav -"])
  }

  @Test func callEndStopsItAndRefusesADownloadInFlightOnce() async {
    let player = Player([])
    let gate = Gate()
    var state = playing
    state.isPaused = true
    // The download finishes after the call ended: it stops what it started.
    let store = makeStore(player, initialState: state) { _, _ in
      await gate.wait()
      return .success(self.clip)
    }
    let call = play(1)

    await store.send(.playRequested(call)) { $0.loading = call }
    await store.send(.callEnded) {
      $0.loading = nil
      $0.track = nil
      $0.isPaused = false
    }
    await until { !player.replies.value.isEmpty }
    gate.open()
    await until { player.calls.value.count == 2 }
    await store.finish()

    #expect(player.calls.value == ["stop", "stop A2"])
    // The cancelled load's own refusal found it answered.
    #expect(player.replies.value == [.failure(VoiceCallAudioFeature.Reply.callEnded)])
  }

  @Test func aCancelledLoadThatNobodyAnsweredStillReplies() async {
    let player = Player([])
    let gate = Gate()
    let store = makeStore(player) { _, _ in
      await gate.wait()
      return .failure(.download("cancelled"))
    }
    let call = play(1)

    // Torn down with no reply of its own, as when its feature goes away.
    let task = await store.send(.playRequested(call)) { $0.loading = call }
    await task.cancel()
    gate.open()
    await until { !player.replies.value.isEmpty }

    #expect(player.replies.value == [.failure(VoiceCallAudioFeature.Reply.cancelled)])
  }

  @Test func aPlayWhoseSocketWentFirstStopsItsTrack() async {
    let player = Player([.success(clip)])
    player.gone.setValue(true)
    let store = makeStore(player, initialState: playing)
    let call = play(2, url: "https://example.com/clip.wav", title: "Clip")

    await store.send(.playRequested(call)) { $0.loading = call }
    // The socket refused it as it closed; the clip had replaced the song.
    await store.receive(.started(call, .success(clip), replied: false)) {
      $0.loading = nil
      $0.track = nil
    }
    await store.finish()

    #expect(player.calls.value == ["play https://example.com/clip.wav Clip", "stop A2"])
    #expect(player.replies.value.isEmpty)
  }

  @Test func aBadURLIsRefusedWithoutDownloading() async {
    let player = Player([])
    let store = makeStore(player)

    await store.send(.playRequested(play(1, url: "http://example.com/song.mp3")))
    await store.send(.playRequested(play(2, url: "not a url")))
    await store.send(.playRequested(play(3, url: nil)))
    await store.finish()

    #expect(player.calls.value.isEmpty)
    #expect(player.replies.value == Array(repeating: .failure(VoiceCallAudioFeature.Reply.badURL), count: 3))
  }

  @Test func aFailedDownloadKeepsWhatWasPlaying() async {
    let player = Player([.failure(.download("HTTP 404"))])
    let store = makeStore(player, initialState: playing)
    let call = play(2, url: "https://example.com/missing.mp3")

    await store.send(.playRequested(call)) { $0.loading = call }
    await store.receive(.started(call, .failure(.download("HTTP 404")), replied: true)) { $0.loading = nil }
    #expect(store.state.track == song)
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()

    #expect(player.replies.value == [.failure(CallAudioFailure.download("HTTP 404").message)])
  }

  @Test func aSecondPlayReplacesTheFirst() async {
    let player = Player([.success(song), .success(clip)])
    let store = makeStore(player)
    let first = play(1)
    let second = play(2, url: "https://example.com/clip.wav", title: "Clip")

    await store.send(.playRequested(first)) { $0.loading = first }
    await store.receive(.started(first, .success(song), replied: true)) {
      $0.loading = nil
      $0.track = song
    }
    await store.send(.pauseTapped) { $0.isPaused = true }
    await store.send(.playRequested(second)) { $0.loading = second }
    await store.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
      $0.isPaused = false
    }
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()

    #expect(player.replies.value.count == 2)
  }

  @Test func aSecondPlayWhileTheFirstDownloadsRefusesTheFirstOnce() async {
    let player = Player([])
    let gate = Gate()
    let song = song, clip = clip
    let store = makeStore(player) { url, _ in
      guard url.lastPathComponent == "slow.mp3" else { return .success(clip) }
      await gate.wait()
      return .success(song)
    }
    let first = play(1, url: "https://example.com/slow.mp3")
    let second = play(2, url: "https://example.com/clip.wav", title: "Clip")

    await store.send(.playRequested(first)) { $0.loading = first }
    await store.send(.playRequested(second)) { $0.loading = second }
    await store.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
    }
    // The first download lands late: it stops only its own track, never the clip.
    await until { player.replies.value.count == 2 }
    gate.open()
    await until { player.calls.value == ["stop A1"] }
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()

    #expect(player.calls.value == ["stop A1", "stop"])
    #expect(Set(player.answered.value) == [.number(1), .number(2)])
    #expect(player.replies.value.contains(.failure(VoiceCallAudioFeature.Reply.replaced)))
    #expect(player.replies.value.contains(ClientToolResult(content: [.text(VoiceCallAudioFeature.Reply.playing(clip))])))
    #expect(player.replies.value.count == 2)
  }

  // MARK: Ducking curve

  @Test func duckingRampsDownOnSpeechHoldsThenComesBack() {
    let settings = CallAudioDucker.Settings(duckLevel: 0.2, attack: 0.15, release: 0.8, hold: 0.6, userLevel: 0.35, agentLevel: 0.2)
    var ducker = CallAudioDucker()
    let dt = 0.025
    var time = 0.0
    func run(_ seconds: Double, user: Float = 0, assistant: Float = 0) -> Double {
      var gain = ducker.gain
      for _ in 0..<Int((seconds / dt).rounded()) {
        time += dt
        gain = ducker.step(at: time, dt: dt, user: user, assistant: assistant, settings: settings)
      }
      return gain
    }

    #expect(run(1) == 1)
    #expect(!ducker.isDucked)
    // The user speaks: 95% of the way down within the attack, never a jump.
    let first = run(dt, user: 0.5)
    #expect(ducker.isDucked)
    #expect(first < 1 && first > 0.5)
    #expect(abs(run(0.125, user: 0.5) - 0.2) < 0.06)
    // Quiet again: it holds, then comes back over the release.
    #expect(abs(run(0.5) - 0.2) < 0.01)
    #expect(ducker.isDucked)
    _ = run(0.15)
    #expect(!ducker.isDucked)
    #expect(run(0.8) > 0.95)
    // The voice agent speaking ducks it too.
    _ = run(0.3, assistant: 0.4)
    #expect(ducker.isDucked)
    #expect(ducker.gain < 0.25)
  }

  @Test func leakWindowSummarisesTheMicWhileMusicPlays() {
    var window = CallAudioLeakWindow()
    #expect(window.summary == nil)
    for level in [Float(0.05), 0.1, 0.2, 0.6] { window.add(user: level, assistant: 0, ducked: level > 0.35, agentLevel: 0.2) }
    window.add(user: 0.9, assistant: 0.5, ducked: true, agentLevel: 0.2)
    #expect(window.summary == "Music: ducked 40% of window · mic while agent quiet p50 0.20 p90 0.60")
  }
}
