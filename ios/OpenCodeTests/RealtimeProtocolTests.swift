import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct RealtimeProtocolTests {
  @Test func preflightErrorsAreReadable() {
    #expect(RealtimePreflightError.response(statusCode: 401, data: Data()) == .rejectedAPIKey)
    let quota = Data(#"{"error":{"message":"Your project has no remaining quota.","type":"insufficient_quota"}}"#.utf8)
    #expect(RealtimePreflightError.response(statusCode: 429, data: quota) == .service("Your project has no remaining quota."))
    #expect(RealtimePreflightError.transport(URLError(.notConnectedToInternet)) == .noConnection)
  }

  /// xAI's answers to `GET /v1/api-key`, as the live service sent them.
  @Test func xaiPreflightReadsTheKeyCheck() throws {
    let working = Data(#"{"redacted_api_key":"xai-…","acls":["api-key:endpoint:*"],"team_blocked":false,"api_key_blocked":false,"api_key_disabled":false}"#.utf8)
    try RealtimePreflightError.checkXAI(statusCode: 200, data: working)
    let incorrect = Data(#"{"code":"invalid-argument","error":"Incorrect API key provided. You can obtain an API key from https://console.x.ai."}"#.utf8)
    #expect(throws: RealtimePreflightError.service("xAI rejected the API key.")) {
      try RealtimePreflightError.checkXAI(statusCode: 400, data: incorrect)
    }
    let disabled = Data(#"{"team_blocked":false,"api_key_blocked":false,"api_key_disabled":true}"#.utf8)
    #expect(throws: RealtimePreflightError.service("This xAI API key is disabled.")) {
      try RealtimePreflightError.checkXAI(statusCode: 200, data: disabled)
    }
    let blocked = Data(#"{"team_blocked":true,"api_key_blocked":false,"api_key_disabled":false}"#.utf8)
    #expect(throws: RealtimePreflightError.service("This xAI API key is blocked.")) {
      try RealtimePreflightError.checkXAI(statusCode: 200, data: blocked)
    }
    #expect(throws: RealtimePreflightError.service("xAI couldn’t verify this key (HTTP 503).")) {
      try RealtimePreflightError.checkXAI(statusCode: 503, data: Data())
    }
  }

  /// Grok Voice's documented `session.update`, checked against the live
  /// service: it delegated through these tools and spoke the result.
  @Test func grokSessionUpdateUsesXAIsShape() throws {
    let config = RealtimeSessionConfig(
      engine: .grok,
      model: VoiceEngine.grok.modelID,
      voice: .eve,
      instructions: "Be brief.",
      tools: VoiceInstructions.tools
    )
    #expect(config.webSocketURL?.absoluteString == "wss://api.x.ai/v1/realtime?model=grok-voice-3.0")
    #expect(RealtimeSessionConfig(instructions: "", tools: []).webSocketURL?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
    let json = try JSONDecoder().decode(RealtimeJSON.self, from: try RealtimeCommand.sessionUpdate(config).encoded())
    #expect(json["type"] == .string("session.update"))
    let session = try #require(json["session"])
    #expect(session["type"] == nil)
    #expect(session["model"] == nil, "The model rides in the socket's query")
    #expect(session["voice"] == .string("eve"))
    #expect(session["instructions"] == .string("Be brief."))
    #expect(session["turn_detection"] == .object(["type": .string("server_vad")]))
    #expect(session["audio"]?["input"]?["format"] == .object(["type": .string("audio/pcm"), "rate": .number(24_000)]))
    #expect(session["audio"]?["output"]?["format"] == .object(["type": .string("audio/pcm"), "rate": .number(24_000)]))
    #expect(session["audio"]?["input"]?["transcription"] == nil, "Grok transcribes the user's turns without it")
    guard case let .array(tools)? = session["tools"] else { Issue.record("tools missing"); return }
    #expect(tools.map { $0["name"] } == [.string("delegate"), .string("end_voice_session")])
    #expect(tools.allSatisfy { $0["type"] == .string("function") })
    #expect(config.sessionUpdate(includeAudioFormat: false) == config.sessionUpdate)
  }

  @Test func decodesTheEventsTheCallDependsOn() throws {
    let cases: [(String, RealtimeServerEvent)] = [
      (#"{"type":"session.created","session":{}}"#, .sessionCreated(expiresAt: nil)),
      (#"{"type":"session.created","session":{"expires_at":1756324625}}"#, .sessionCreated(expiresAt: Date(timeIntervalSince1970: 1756324625))),
      (#"{"type":"input_audio_buffer.speech_stopped"}"#, .speechStopped),
      (#"{"type":"input_audio_buffer.speech_started","item_id":"item_1","audio_start_ms":10}"#, .speechStarted),
      (#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"hello"}"#, .inputTranscript(itemID: "item_1", text: "hello", final: true)),
      (#"{"type":"response.output_audio.delta","response_id":"resp_1","item_id":"item_2","delta":"AAD//w=="}"#, .outputAudio(responseID: "resp_1", itemID: "item_2", pcm: Data([0, 0, 255, 255]))),
      (#"{"type":"response.output_audio_transcript.done","response_id":"resp_1","item_id":"item_2","transcript":"On it."}"#, .outputTranscriptDone(itemID: "item_2", text: "On it.")),
      (#"{"type":"response.function_call_arguments.done","call_id":"call_1","name":"delegate","arguments":"{\"text\":\"Inspect the test\"}"}"#, .functionCall(callID: "call_1", name: "delegate", arguments: .object(["text": .string("Inspect the test")]))),
      (#"{"type":"response.done","response":{"id":"resp_1","status":"cancelled"}}"#, .responseDone(id: "resp_1")),
      (#"{"type":"error","error":{"message":"bad","code":"bad_state","type":"invalid_request_error"}}"#, .error(RealtimeServerError(message: "bad", code: "bad_state", type: "invalid_request_error"))),
      (#"{"type":"session.updated","session":{}}"#, .ignored),
      (#"{"type":"rate_limits.updated"}"#, .ignored),
    ]
    for (json, expected) in cases {
      #expect(try RealtimeServerEvent.decode(Data(json.utf8)) == expected)
    }
  }

  @Test func sessionUpdateUsesGAShapeWithServerDrivenTurns() throws {
    let config = RealtimeSessionConfig(instructions: "Be brief.", tools: VoiceInstructions.tools)
    let data = try RealtimeCommand.sessionUpdate(config).encoded()
    let json = try JSONDecoder().decode(RealtimeJSON.self, from: data)
    let session = try #require(json["session"])
    #expect(session["type"] == .string("realtime"))
    #expect(session["model"] == .string("gpt-realtime-2.1"))
    #expect(session["audio"]?["input"]?["format"]?["rate"] == .number(24_000))
    #expect(session["audio"]?["input"]?["turn_detection"]?["create_response"] == .bool(true))
    #expect(session["audio"]?["input"]?["transcription"]?["model"] == .string("gpt-live-transcribe"))
    guard case let .array(tools)? = session["tools"] else { Issue.record("tools missing"); return }
    #expect(tools.map { $0["name"] } == [
      .string("delegate"),
      .string("end_voice_session"),
    ])

    let truncate = try JSONDecoder().decode(RealtimeJSON.self, from: try RealtimeCommand.truncate(itemID: "item_2", audioEndMilliseconds: 1_250).encoded())
    #expect(truncate["audio_end_ms"] == .number(1_250))
    #expect(truncate["content_index"] == .number(0))
  }

  @Test func sessionUpdateWaitsForAFinishedThoughtInEnglish() throws {
    let update = RealtimeSessionConfig(instructions: "Be brief.", tools: []).sessionUpdate
    let input = update["session"]?["audio"]?["input"]
    #expect(input?["turn_detection"]?["type"] == .string("semantic_vad"))
    #expect(input?["turn_detection"]?["eagerness"] == .string("low"))
    #expect(input?["turn_detection"]?["interrupt_response"] == .bool(true))
    #expect(input?["transcription"]?["languages"] == .array([.string("en")]))
    #expect(input?["noise_reduction"] == nil, "The device's voice processing already cleans the input")
  }

  @Test func playbackBufferScalesInt16ToFloat() throws {
    var pcm = Data()
    for sample in [Int16(0), Int16.max, Int16.min] {
      withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
    }
    let buffer = try #require(PCM.playbackBuffer(from: pcm))
    #expect(buffer.frameLength == 3)
    let channel = try #require(buffer.floatChannelData?[0])
    #expect(channel[0] == 0)
    #expect(channel[1] == 1)
    #expect(channel[2] < -0.99)
  }

  @Test func playbackTimeIsPerItemAndClampedToEnqueuedAudio() {
    var tracker = PlayedAudioTracker()
    tracker.enqueue(itemID: "long", frames: 331_200, playerSampleTime: 0) // 13.8s
    #expect(tracker.playedMilliseconds(playerSampleTime: 331_200, sampleRate: 24_000, outputLatency: 0) == 13_800)

    tracker.reset() // natural drain
    tracker.enqueue(itemID: "short", frames: 20_400, playerSampleTime: 331_200) // 850ms
    #expect(tracker.playedMilliseconds(playerSampleTime: 351_600, sampleRate: 24_000, outputLatency: 0) == 850)
    #expect(tracker.playedMilliseconds(playerSampleTime: 500_000, sampleRate: 24_000, outputLatency: 0) == 850)
  }

  @Test func playbackTimeStartsAtEachNewItemEvenWhenAlreadyQueued() {
    var tracker = PlayedAudioTracker()
    tracker.enqueue(itemID: "first", frames: 24_000, playerSampleTime: 0)
    tracker.enqueue(itemID: "second", frames: 12_000, playerSampleTime: 6_000)

    #expect(tracker.playedMilliseconds(playerSampleTime: 24_000, sampleRate: 24_000, outputLatency: 0) == 0)
    #expect(tracker.playedMilliseconds(playerSampleTime: 30_000, sampleRate: 24_000, outputLatency: 0) == 250)
    #expect(tracker.playedMilliseconds(playerSampleTime: 40_000, sampleRate: 24_000, outputLatency: 0) == 500)
  }

  /// Measured against gpt-live-1 (`scripts/live-audio-pacing.ts`): 100 ms
  /// frames arrive in real time, each up to ~150 ms late, in order. Between
  /// sentences the speech gate lets the player run dry, so every sentence is
  /// a new run: 20 sentences of 30 frames, 1.5 s apart.
  private func realTimeSentences() -> [(frame: Int64, sentence: Int)] {
    var seed: UInt64 = 12_345
    var arrivals: [(frame: Int64, sentence: Int)] = []
    var origin: Int64 = 10_000
    for sentence in 0..<20 {
      var previous: Int64 = 0
      for index in 0..<30 {
        seed = (seed &* 1_103_515_245 &+ 12_345) % (1 << 31)
        let late = index == 0 ? 0 : Int64(seed % 3_601)
        let arrival = max(previous, origin + Int64(index) * 2_400 + late)
        arrivals.append((arrival, sentence))
        previous = arrival
      }
      origin += 30 * 2_400 + 36_000
    }
    return arrivals
  }

  /// Gaps a listener hears mid-sentence when each frame plays as it arrives.
  private func gapsWithoutPreroll(_ arrivals: [(frame: Int64, sentence: Int)]) -> Int {
    var end: Int64?
    var sentence: Int?
    var gaps = 0
    for arrival in arrivals {
      if let current = end, arrival.frame < current {
        end = current + 2_400
      } else {
        if end != nil, sentence == arrival.sentence { gaps += 1 }
        end = arrival.frame + 2_400
      }
      sentence = arrival.sentence
    }
    return gaps
  }

  @Test func realTimeAudioStartsBehindAPrerollThatAbsorbsJitter() {
    let arrivals = realTimeSentences()
    #expect(gapsWithoutPreroll(arrivals) > 50, "Scheduling on arrival chops this stream")

    var scheduler = PlaybackScheduler()
    var underruns = 0
    var starts = 0
    for arrival in arrivals {
      let decision = scheduler.schedule(frames: 2_400, itemID: "live-a-\(arrival.sentence)", hasSpeech: true, now: arrival.frame)
      if decision.underrunFrames != nil { underruns += 1 }
      if case .start = decision.placement { starts += 1 }
    }
    #expect(starts == 20, "One run a sentence, each 200 ms behind its first frame")
    #expect(underruns == 0)
    #expect(scheduler.preroll == PlaybackScheduler.initialPreroll)
  }

  @Test func aFrameLateMidSpeechRestartsBehindALongerPreroll() {
    var scheduler = PlaybackScheduler()
    #expect(scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 0).placement == .start(atFrame: 4_800))
    let queued = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 2_400)
    #expect(queued == .init(placement: .queued, aheadFrames: 4_800))
    // Queued audio ran out at 9,600; the next frame lands 50 ms after.
    let late = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 10_800)
    #expect(late.underrunFrames == 1_200)
    #expect(late.placement == .start(atFrame: 10_800 + 7_200))
    #expect(scheduler.preroll == 7_200)

    for step in 0..<10 {
      let now = Int64(1_000_000 + step * 30_000)
      _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: now)
      _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: now + 23_000)
    }
    #expect(scheduler.preroll == PlaybackScheduler.maximumPreroll)

    scheduler.stop()
    #expect(scheduler.preroll == PlaybackScheduler.maximumPreroll, "A flush keeps what the call learned")
  }

  @Test func pausesNewRepliesAndStallsAreNotUnderruns() {
    var scheduler = PlaybackScheduler()
    _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 0)
    // The hangover's silence ends the run: what follows is a pause.
    _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: false, now: 2_400)
    #expect(scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 20_000).underrunFrames == nil)
    // A new reply.
    #expect(scheduler.schedule(frames: 2_400, itemID: "b", hasSpeech: true, now: 40_000).underrunFrames == nil)
    // A stream that stopped for over a second stalled; that's not jitter.
    #expect(scheduler.schedule(frames: 2_400, itemID: "b", hasSpeech: true, now: 80_000).underrunFrames == nil)
    #expect(scheduler.preroll == PlaybackScheduler.initialPreroll)
  }

  /// Plays `frames` (50 ms each, arriving in real time) through the scheduler
  /// and returns where each lands on the player's timeline.
  private func playbackStarts(_ frames: [(arrival: Int64, speech: Bool)], scheduler: inout PlaybackScheduler) -> [Int64] {
    var end: Int64 = 0
    return frames.map { frame in
      let decision = scheduler.schedule(frames: 1_200, itemID: "a", hasSpeech: frame.speech, now: frame.arrival)
      let start: Int64 = switch decision.placement {
      case .queued: end
      case let .start(atFrame): atFrame
      }
      end = start + 1_200
      return start
    }
  }

  @Test func aPauseLongerThanTheHangoverPlaysAtItsRealLength() {
    // 500 ms of speech, then a 450 ms pause: the coordinator sends the first
    // 300 ms as silence and drops the rest, then speech resumes.
    var frames: [(arrival: Int64, speech: Bool)] = []
    for index in 0..<10 { frames.append((Int64(index) * 1_200, true)) }
    for index in 10..<16 { frames.append((Int64(index) * 1_200, false)) }
    for index in 19..<22 { frames.append((Int64(index) * 1_200, true)) }
    var scheduler = PlaybackScheduler()
    let starts = playbackStarts(frames, scheduler: &scheduler)

    let speechEnds = starts[9] + 1_200
    let resumes = starts[16]
    #expect(resumes - speechEnds == 10_800, "The listener hears the whole 450 ms pause")
    #expect(resumes - frames[16].arrival == PlaybackScheduler.initialPreroll, "The next sentence starts with the full pre-roll ahead")
    #expect(starts[17] == resumes + 1_200 && starts[18] == resumes + 2_400, "and plays on without a gap")
    #expect(scheduler.preroll == PlaybackScheduler.initialPreroll, "A pause is not an underrun")
  }

  @Test func aShortPauseQueuesStraightOn() {
    // A 100 ms pause inside the hangover: the stream sent all of it as silence.
    var frames: [(arrival: Int64, speech: Bool)] = []
    for index in 0..<4 { frames.append((Int64(index) * 1_200, true)) }
    for index in 4..<6 { frames.append((Int64(index) * 1_200, false)) }
    frames.append((6 * 1_200, true))
    var scheduler = PlaybackScheduler()
    let starts = playbackStarts(frames, scheduler: &scheduler)
    #expect(starts[6] - (starts[3] + 1_200) == 2_400)
    #expect(starts[6] - frames[6].arrival == PlaybackScheduler.initialPreroll)
  }

  @Test func aLateSilentFrameIsNotAnUnderrun() {
    var scheduler = PlaybackScheduler()
    _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 0)
    // The run ends at 7,200; the hangover's first silent frame lands 50 ms after.
    let silence = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: false, now: 8_400)
    #expect(silence.underrunFrames == nil)
    #expect(scheduler.preroll == PlaybackScheduler.initialPreroll)
  }

  @Test func aRestartedPlayerTimelineStartsANewRun() {
    var scheduler = PlaybackScheduler()
    _ = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 500_000)
    // The engine restarted: player time is back near zero.
    let decision = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: true, now: 1_000)
    #expect(decision.placement == .start(atFrame: 5_800))
    #expect(decision.underrunFrames == nil)
  }

  @Test func renderedGapsCountSilenceInsideSpeechOnly() {
    var counter = RenderedGapCounter()
    let tone = (1...2_400).map { Float(sin(Double($0) * 0.0576)) * 0.1 }
    func feed(_ samples: [Float]) { samples.withUnsafeBufferPointer { counter.add($0) } }
    feed([Float](repeating: 0, count: 4_800)) // pre-roll before the first word
    feed(tone)
    feed([Float](repeating: 0, count: 480)) // the player starved for 20 ms
    feed(tone)
    feed([Float](repeating: 0, count: 24_000)) // a pause between turns
    feed(tone)
    #expect(counter.gaps == 1)
    #expect(counter.gapSamples == 480)
  }

  @Test func realtimeErrorsAreRacesExpiryOrFatal() {
    #expect(RealtimeServerError(
      message: "Audio content of 850ms is already shorter than 13859ms",
      code: "invalid_value",
      type: "invalid_request_error"
    ).disposition == .harmless)
    #expect(RealtimeServerError(
      message: "Conversation already has an active response",
      code: "conversation_already_has_active_response",
      type: "invalid_request_error"
    ).disposition == .harmless)
    #expect(RealtimeServerError(
      message: "Your session hit the maximum duration of 60 minutes.",
      code: "session_expired",
      type: "invalid_request_error"
    ).disposition == .sessionExpired)
    #expect(RealtimeServerError(
      message: "You exceeded your current quota",
      code: "insufficient_quota",
      type: "insufficient_quota"
    ).disposition == .fatal)
  }

  private struct CoordinatorHarness {
    let serverContinuation: AsyncThrowingStream<RealtimeServerEvent, any Error>.Continuation
    let audioEvents: AsyncStream<VoiceAudioEvent>.Continuation
    let teardowns: AsyncStream<Void>
    let commands = LockIsolated<[RealtimeCommand]>([])
    let flushes = LockIsolated(0)
    let enqueues = LockIsolated(0)
    let closed = LockIsolated(0)
    let stopped = LockIsolated(0)
    let coordinator = VoiceCallCoordinator()

    static func start(flushMilliseconds: Int = 0) async throws -> (CoordinatorHarness, AsyncThrowingStream<VoiceCallEvent, any Error>) {
      let (serverEvents, serverContinuation) = AsyncThrowingStream<RealtimeServerEvent, any Error>.makeStream()
      let (teardowns, teardown) = AsyncStream<Void>.makeStream()
      let (audioEventStream, audioEvents) = AsyncStream<VoiceAudioEvent>.makeStream()
      let harness = CoordinatorHarness(serverContinuation: serverContinuation, audioEvents: audioEvents, teardowns: teardowns)
      let commands = harness.commands
      let closed = harness.closed
      let enqueues = harness.enqueues
      let flushes = harness.flushes
      let stopped = harness.stopped
      let realtime = RealtimeClient(connect: { _, _ in
        RealtimeConnection(
          events: serverEvents,
          send: { command in commands.withValue { $0.append(command) } },
          close: {
            closed.withValue { $0 += 1 }
            teardown.yield()
          }
        )
      })
      let audio = VoiceAudioClient(start: {
        VoiceAudioSession(
          capture: AsyncStream { _ in },
          events: audioEventStream,
          enqueue: { _, _ in enqueues.withValue { $0 += 1 } },
          flush: {
            flushes.withValue { $0 += 1 }
            return flushMilliseconds
          },
          setMuted: { _ in },
          stop: {
            stopped.withValue { $0 += 1 }
            teardown.yield()
          }
        )
      })
      let events = try await harness.coordinator.start(
        apiKey: "test",
        config: RealtimeSessionConfig(instructions: "", tools: []),
        realtime: realtime,
        audio: audio
      )
      // Replies and tool results wait for a confirmed session.
      serverContinuation.yield(.sessionCreated(expiresAt: nil))
      var iterator = events.makeAsyncIterator()
      _ = try await iterator.next()
      return (harness, events)
    }
  }

  private func responseCreates(_ harness: CoordinatorHarness) -> Int {
    harness.commands.value.filter { $0 == .responseCreate }.count
  }

  private func settle() async {
    for _ in 0..<20 { await Task.yield() }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDelegateResultNeverStartsAReplyWhileTheUserIsTalking() async throws {
    let (harness, events) = try await CoordinatorHarness.start()
    var iterator = events.makeAsyncIterator()
    harness.serverContinuation.yield(.speechStarted)
    #expect(try await iterator.next() == .userSpeechStarted)

    await harness.coordinator.completeFunction(callID: "call_1", output: "[COMPLETE] Done.")
    await harness.coordinator.completeFunction(callID: "call_2", output: "[COMPLETE] Also done.")
    #expect(harness.commands.value.filter { if case .functionOutput = $0 { true } else { false } }.count == 2)
    #expect(responseCreates(harness) == 0, "No reply over the user's voice")

    // The user finishes; server VAD answers the turn, covering both results.
    harness.serverContinuation.yield(.speechStopped)
    harness.serverContinuation.yield(.responseCreated(id: "response_1"))
    harness.serverContinuation.yield(.responseDone(id: "response_1"))
    await settle()
    #expect(responseCreates(harness) == 0, "The server's own reply covers the owed results")

    harness.serverContinuation.finish()
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func aResultThatArrivesMidReplyIsQueuedBehindIt() async throws {
    let (harness, events) = try await CoordinatorHarness.start()
    harness.serverContinuation.yield(.responseCreated(id: "response_1"))
    harness.serverContinuation.yield(.outputAudio(responseID: "response_1", itemID: "item_1", pcm: Data([0, 0])))
    harness.serverContinuation.yield(.responseDone(id: "response_1"))
    await settle()

    await harness.coordinator.completeFunction(callID: "call_1", output: "[COMPLETE] Second result.")
    #expect(responseCreates(harness) == 0, "Doesn't cut into the reply still playing")
    harness.audioEvents.yield(.playbackDrained)
    var iterator = events.makeAsyncIterator()
    #expect(try await iterator.next() == .assistantPlaybackFinished)
    await settle()
    #expect(responseCreates(harness) == 1, "Spoken once the first reply finishes")

    harness.serverContinuation.finish()
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func bargeInAfterGenerationEndedStillTruncatesWhatWasHeard() async throws {
    let (harness, events) = try await CoordinatorHarness.start(flushMilliseconds: 1_200)
    var iterator = events.makeAsyncIterator()
    harness.serverContinuation.yield(.responseCreated(id: "response_1"))
    harness.serverContinuation.yield(.outputAudio(responseID: "response_1", itemID: "item_1", pcm: Data([0, 0])))
    harness.serverContinuation.yield(.responseDone(id: "response_1"))
    harness.serverContinuation.yield(.speechStarted)
    #expect(try await iterator.next() == .userSpeechStarted)

    #expect(harness.flushes.value == 1, "The speaker stops")
    #expect(harness.commands.value.contains(.truncate(itemID: "item_1", audioEndMilliseconds: 1_200)))
    #expect(!harness.commands.value.contains(.responseCancel), "Nothing left to cancel")

    harness.serverContinuation.finish()
    await harness.coordinator.end()
  }

  @Test func bargeInFlushesTruncatesCancelsAndDropsLateAudio() async throws {
    let (harness, events) = try await CoordinatorHarness.start(flushMilliseconds: 850)
    var iterator = events.makeAsyncIterator()

    harness.serverContinuation.yield(.responseCreated(id: "response_1"))
    harness.serverContinuation.yield(.outputAudio(responseID: "response_1", itemID: "item_1", pcm: Data([0, 0])))
    harness.serverContinuation.yield(.speechStarted)
    #expect(try await iterator.next() == .userSpeechStarted)
    harness.serverContinuation.yield(.responseCreated(id: "response_2"))
    harness.serverContinuation.yield(.outputAudio(responseID: "response_1", itemID: "item_1", pcm: Data([0, 0])))
    await Task.yield()

    #expect(harness.flushes.value == 1)
    #expect(harness.enqueues.value == 1)
    #expect(harness.commands.value.contains(.truncate(itemID: "item_1", audioEndMilliseconds: 850)))
    #expect(harness.commands.value.contains(.responseCancel))

    harness.serverContinuation.finish()
    await harness.coordinator.end()
  }

  @Test func bargeInRacesStaySilent() async throws {
    let (harness, events) = try await CoordinatorHarness.start()
    var iterator = events.makeAsyncIterator()

    // The cancel lost the race with response.done: no event reaches the call.
    harness.serverContinuation.yield(.error(RealtimeServerError(
      message: "Cancellation failed: no active response found",
      code: "response_cancel_not_active",
      type: "invalid_request_error"
    )))
    harness.serverContinuation.yield(.speechStarted)
    #expect(try await iterator.next() == .userSpeechStarted)
    harness.serverContinuation.finish()
    await harness.coordinator.end()
  }

  @Test(.timeLimit(.minutes(1)))
  func abandonedEventStreamHangsUpTheCall() async throws {
    let (harness, events) = try await CoordinatorHarness.start()

    // The reducer effect that consumes the events is cancelled when the
    // chat is left; nobody calls `end`.
    let consumer = Task { [events = consume events] in
      for try await _ in events {}
    }
    await Task.yield()
    consumer.cancel()
    _ = try? await consumer.value

    // Wait for both teardown callbacks: closing the socket and stopping audio.
    var iterator = harness.teardowns.makeAsyncIterator()
    _ = await iterator.next()
    _ = await iterator.next()
    #expect(harness.closed.value == 1)
    #expect(harness.stopped.value == 1)

    // A later explicit end is a no-op, not a second teardown.
    await harness.coordinator.end()
    #expect(harness.closed.value == 1)
    #expect(harness.stopped.value == 1)
    harness.serverContinuation.finish()
  }
}
