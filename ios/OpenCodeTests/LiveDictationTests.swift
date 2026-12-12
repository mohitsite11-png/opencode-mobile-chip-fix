import AVFoundation
import ComposableArchitecture
import Testing
@testable import OpenCode

/// Presses, stops and cancels against a fake microphone and model: each only
/// ever touches its own recording, and the shared audio session is released
/// only while dictation still owns it.
struct LiveDictationTests {
  /// Holds an async step until the test opens it.
  actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(open: Bool = false) { isOpen = open }

    func wait() async {
      if isOpen { return }
      await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
      isOpen = true
      waiters.forEach { $0.resume() }
      waiters = []
    }
  }

  nonisolated final class Fake: Sendable {
    /// The shared session's owner: dictation's claims and a call's both bump it.
    let owner = LockIsolated(0)
    let claims = LockIsolated(0)
    let releases = LockIsolated(0)
    let releasedEnds = LockIsolated<[DictationEnd]>([])
    /// Record permission already granted: the press skips the async ask.
    let granted = LockIsolated(false)
    let loadsStarted = LockIsolated(0)
    let captures = LockIsolated(0)
    let micsStopped = LockIsolated(0)
    let permissionsAsked = LockIsolated(0)
    let started = LockIsolated<[Int]>([])
    let finished = LockIsolated<[Int]>([])
    /// What each capture hears from outside: fire `.interrupted` on it.
    let events = LockIsolated<[@Sendable (DictationCaptureEvent) -> Void]>([])
    let loadGate: Gate
    let finishGate: Gate
    let permissionGate: Gate
    private let results = LockIsolated<[Int: AsyncThrowingStream<DictationResult, Error>.Continuation]>([:])

    init(loads: Bool = true, finishes: Bool = true, permits: Bool = true) {
      loadGate = Gate(open: loads)
      finishGate = Gate(open: finishes)
      permissionGate = Gate(open: permits)
    }

    var engine: DictationEngine {
      DictationEngine(
        isPermissionGranted: { self.granted.value },
        requestPermission: {
          self.permissionsAsked.withValue { $0 += 1 }
          await self.permissionGate.wait()
          return true
        },
        claimSession: {
          self.claims.withValue { $0 += 1 }
          return self.owner.withValue { $0 += 1; return $0 }
        },
        sessionOwner: { self.owner.value },
        startCapture: { _, onEvent in
          self.captures.withValue { $0 += 1 }
          self.events.withValue { $0.append(onEvent) }
          return DictationCapture(format: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!) {
            self.micsStopped.withValue { $0 += 1 }
          }
        },
        releaseSession: { end, owner in
          // A call or a newer press claimed the session since: theirs.
          guard owner == self.owner.value else { return }
          self.releases.withValue { $0 += 1 }
          self.releasedEnds.withValue { $0.append(end) }
        },
        loadModel: {
          let id = self.loadsStarted.withValue { $0 += 1; return $0 }
          await self.loadGate.wait()
          return self.model(id)
        }
      )
    }

    private func model(_ id: Int) -> DictationModel {
      DictationModel(
        start: { _, _ in
          let (stream, continuation) = AsyncThrowingStream<DictationResult, Error>.makeStream()
          self.results.withValue { $0[id] = continuation }
          self.started.withValue { $0.append(id) }
          return stream
        },
        finish: {
          await self.finishGate.wait()
          self.finished.withValue { $0.append(id) }
          self.results.withValue { $0[id]?.finish() }
        },
        cancel: { self.results.withValue { $0[id]?.finish() } }
      )
    }

    func say(_ text: String, model id: Int) {
      results.withValue { _ = $0[id]?.yield(DictationResult(text: text, isFinal: true)) }
    }

    /// Mic on and not yet stopped.
    var micIsOn: Bool { captures.value > micsStopped.value }
  }

  private func until(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
  }

  /// Lets queued actor work run, for checks that something never happens.
  private func settle() async {
    try? await Task.sleep(for: .milliseconds(60))
  }

  /// Whether a transcript stream has ended, read in the background.
  private func watch(_ stream: AsyncThrowingStream<String, Error>) -> LockIsolated<Bool> {
    let ended = LockIsolated(false)
    Task {
      do { for try await _ in stream {} } catch {}
      ended.setValue(true)
    }
    return ended
  }

  /// A press as the reducer makes one: begun from the touch, then adopted.
  private func press(_ dictation: LiveDictation) async throws -> (Int, AsyncThrowingStream<String, Error>) {
    let press = dictation.begin()
    return (press, try await dictation.start(press))
  }

  /// A stop still waiting on its model while a new press records finishes
  /// its own model, never the newer one's, and leaves the newer stream open.
  @Test func aStopOnlyFinishesItsOwnRecording() async throws {
    let fake = Fake(loads: false)
    let dictation = LiveDictation(engine: fake.engine)
    let (firstPress, firstStream) = try await press(dictation)
    let first = watch(firstStream)
    await until { fake.loadsStarted.value == 1 }
    let stopping = Task { await dictation.stop(firstPress) }
    // The stop has turned the first mic off and waits on its model.
    await until { fake.micsStopped.value == 1 }
    let (secondPress, secondStream) = try await press(dictation)
    let second = watch(secondStream)
    await until { fake.loadsStarted.value == 2 }
    await fake.loadGate.open()
    await stopping.value
    await until { first.value }
    #expect(first.value)
    #expect(fake.finished.value.count == 1)
    await until { fake.started.value.count == 2 }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!second.value, "the older stop ended the newer recording")
    await dictation.stop(secondPress)
    await until { second.value }
    #expect(Set(fake.finished.value) == [1, 2])
  }

  /// Finalizing takes a while; a call (or a press) that claims the audio
  /// session meanwhile keeps it.
  @Test func aFinishingStopLeavesANewerOwnersSession() async throws {
    let fake = Fake(finishes: false)
    let dictation = LiveDictation(engine: fake.engine)
    let (press, stream) = try await press(dictation)
    _ = watch(stream)
    await until { fake.started.value.count == 1 }
    let stopping = Task { await dictation.stop(press) }
    try await Task.sleep(for: .milliseconds(20))
    fake.owner.withValue { $0 += 1 }  // a voice call starts
    await dictation.cancel(press)  // the call's start stops dictation, which is already stopping
    await fake.finishGate.open()
    await stopping.value
    #expect(fake.releases.value == 0, "the stop deactivated the call's session")
  }

  @Test func aStopReleasesTheSessionItOwns() async throws {
    let fake = Fake()
    let dictation = LiveDictation(engine: fake.engine)
    let (press, stream) = try await press(dictation)
    _ = watch(stream)
    await until { fake.started.value.count == 1 }
    await dictation.stop(press)
    #expect(fake.releases.value == 1)
    await dictation.cancel(press)
    #expect(fake.releases.value == 1)
  }

  /// The session is released with how each press ended: a stop is an insert
  /// unless the reducer said send, and a cancel is a cancel.
  @Test func theSessionIsReleasedWithHowThePressEnded() async throws {
    let fake = Fake()
    let dictation = LiveDictation(engine: fake.engine)

    let (inserted, insertedStream) = try await press(dictation)
    _ = watch(insertedStream)
    await until { fake.started.value.count == 1 }
    await dictation.stop(inserted)

    let (sent, sentStream) = try await press(dictation)
    _ = watch(sentStream)
    await until { fake.started.value.count == 2 }
    dictation.ends(sent, .send)
    await dictation.stop(sent)

    // Send after Stop, then the Live Activity's Stop: the last word wins.
    let (changed, changedStream) = try await press(dictation)
    _ = watch(changedStream)
    await until { fake.started.value.count == 3 }
    dictation.ends(changed, .send)
    dictation.ends(changed, .insert)
    await dictation.stop(changed)

    let (cancelled, cancelledStream) = try await press(dictation)
    _ = watch(cancelledStream)
    await until { fake.captures.value == 4 }
    await dictation.cancel(cancelled)

    #expect(fake.releasedEnds.value == [.insert, .send, .insert, .cancel])
  }

  /// With record permission already granted, a press never asks.
  @Test func aGrantedPressSkipsThePermissionAsk() async throws {
    let fake = Fake(permits: false)
    fake.granted.setValue(true)
    let dictation = LiveDictation(engine: fake.engine)
    let (press, stream) = try await press(dictation)
    _ = watch(stream)
    #expect(fake.captures.value == 1)
    #expect(fake.permissionsAsked.value == 0)
    await dictation.cancel(press)
  }

  /// Every press starts warm: ending one starts loading the next model.
  @Test func endingARecordingWarmsTheNextModel() async throws {
    let fake = Fake()
    let dictation = LiveDictation(engine: fake.engine)
    await dictation.prepare()
    #expect(fake.loadsStarted.value == 1)
    let (first, firstStream) = try await press(dictation)
    _ = watch(firstStream)
    await until { fake.started.value.count == 1 }
    #expect(fake.loadsStarted.value == 1, "the press took the warm model")
    await dictation.stop(first)
    await until { fake.loadsStarted.value == 2 }
    #expect(fake.loadsStarted.value == 2)
    let (second, secondStream) = try await press(dictation)
    _ = watch(secondStream)
    await until { fake.started.value.count == 2 }
    #expect(fake.loadsStarted.value == 2, "the second press took the rewarmed model")
    await dictation.cancel(second)
  }

  /// A press cancelled while its model loads used to start loading another
  /// at once, preparing two speech models side by side. The one in flight
  /// goes back to warm and the next press takes it.
  @Test func aPressCancelledWhileItsModelLoadsLoadsNoSecond() async throws {
    let fake = Fake(loads: false)
    let dictation = LiveDictation(engine: fake.engine)
    let (first, firstStream) = try await press(dictation)
    _ = watch(firstStream)
    await until { fake.loadsStarted.value == 1 }
    await dictation.cancel(first)
    await settle()
    #expect(fake.loadsStarted.value == 1)
    await fake.loadGate.open()
    await settle()
    let (second, secondStream) = try await press(dictation)
    _ = watch(secondStream)
    await until { fake.started.value.count == 1 }
    #expect(fake.started.value == [1], "The next press takes the model the cancelled one loaded")
    #expect(fake.loadsStarted.value == 1)
    await dictation.cancel(second)
  }

  /// Pressing again while the cancelled press's load is still under way
  /// joins that load: the next press used to start a second one.
  @Test func aPressAfterACancelJoinsTheLoadStillUnderWay() async throws {
    let fake = Fake(loads: false)
    let dictation = LiveDictation(engine: fake.engine)
    let (first, firstStream) = try await press(dictation)
    _ = watch(firstStream)
    await until { fake.loadsStarted.value == 1 }
    await dictation.cancel(first)
    let (second, secondStream) = try await press(dictation)
    _ = watch(secondStream)
    await settle()
    #expect(fake.loadsStarted.value == 1, "The load is still held: no second one starts")
    await fake.loadGate.open()
    await until { fake.started.value.count == 1 }
    #expect(fake.started.value == [1])
    #expect(fake.loadsStarted.value == 1)
    await dictation.cancel(second)
  }

  /// A press while the session screen's prepare is still loading joins that
  /// load instead of starting another.
  @Test func aPressDuringPrepareJoinsItsLoad() async throws {
    let fake = Fake(loads: false)
    let dictation = LiveDictation(engine: fake.engine)
    let preparing = Task { await dictation.prepare() }
    await until { fake.loadsStarted.value == 1 }
    let (press, transcript) = try await press(dictation)
    await fake.loadGate.open()
    await preparing.value
    await until { fake.started.value.count == 1 }
    #expect(fake.loadsStarted.value == 1)
    fake.say("first words", model: 1)
    var iterator = transcript.makeAsyncIterator()
    #expect(try await iterator.next() == "first words")
    await dictation.cancel(press)
  }

  /// The touch starts the mic itself; the press's effect, which runs later,
  /// adopts that recording rather than starting a second one.
  @Test func startAdoptsTheRecordingTheTouchBegan() async throws {
    let fake = Fake(loads: false)
    let dictation = LiveDictation(engine: fake.engine)
    let press = dictation.begin()
    await until { fake.captures.value == 1 }
    #expect(fake.captures.value == 1, "the mic is live before any start")
    let transcript = try await dictation.start(press)
    #expect(fake.captures.value == 1)
    await fake.loadGate.open()
    await until { fake.started.value.count == 1 }
    fake.say("first words", model: 1)
    var iterator = transcript.makeAsyncIterator()
    #expect(try await iterator.next() == "first words")
    await dictation.cancel(press)
    #expect(!fake.micIsOn)
  }

  /// Stopped or cancelled before its recording even ran: the mic and the
  /// session are never touched, and the press's start ends at once.
  @Test func endingAPressBeforeItRecordsNeverCaptures() async throws {
    for end in ["stop", "cancel"] {
      // Held at the prompt if it got that far, so the end lands first either way.
      let fake = Fake(permits: false)
      let dictation = LiveDictation(engine: fake.engine)
      let press = dictation.begin()
      if end == "stop" { await dictation.stop(press) } else { await dictation.cancel(press) }
      await fake.permissionGate.open()
      await settle()
      #expect(fake.claims.value == 0, "\(end) left the session claimed")
      #expect(fake.captures.value == 0, "\(end) left the mic on")
      await #expect(throws: CancellationError.self) { _ = try await dictation.start(press) }
    }
  }

  /// Ended while the permission prompt is up: once it's answered, nothing
  /// starts. The press's start, already waiting on it, ends quietly.
  @Test func endingAPressDuringThePermissionPromptNeverCaptures() async throws {
    for end in ["stop", "cancel"] {
      let fake = Fake(permits: false)
      let dictation = LiveDictation(engine: fake.engine)
      let press = dictation.begin()
      let adopting = Task { try await dictation.start(press) }
      await until { fake.permissionsAsked.value == 1 }
      if end == "stop" { await dictation.stop(press) } else { await dictation.cancel(press) }
      await fake.permissionGate.open()
      await #expect(throws: CancellationError.self) { _ = try await adopting.value }
      await settle()
      #expect(fake.claims.value == 0, "\(end) during the prompt claimed the session")
      #expect(fake.captures.value == 0, "\(end) during the prompt started the mic")
    }
  }

  /// The previous press's cancel or stop arriving after a new press began
  /// only ever ends its own press.
  @Test func aLateEndForAnEarlierPressLeavesTheNewOneRecording() async throws {
    for end in ["stop", "cancel"] {
      let fake = Fake()
      let dictation = LiveDictation(engine: fake.engine)
      let (first, firstStream) = try await press(dictation)
      _ = watch(firstStream)
      let second = dictation.begin()
      if end == "stop" { await dictation.stop(first) } else { await dictation.cancel(first) }
      let stream = try await dictation.start(second)
      let ended = watch(stream)
      await settle()
      #expect(fake.captures.value == 2)
      #expect(fake.micIsOn, "press 1's late \(end) stopped press 2's mic")
      #expect(!ended.value)
      await dictation.cancel(second)
      #expect(!fake.micIsOn)
    }
  }

  /// A voice call that claims the session while a press waits to record
  /// wins it: dictation never claims it, never starts the mic, and never
  /// deactivates the call's session.
  @Test func aCallStartingDuringABeginKeepsTheSession() async throws {
    let fake = Fake(permits: false)
    let dictation = LiveDictation(engine: fake.engine)
    let press = dictation.begin()
    let adopting = Task { try await dictation.start(press) }
    await until { fake.permissionsAsked.value == 1 }
    fake.owner.withValue { $0 += 1 }  // the call's start claims the session
    await fake.permissionGate.open()
    await #expect(throws: CancellationError.self) { _ = try await adopting.value }
    await dictation.cancel(press)
    await settle()
    #expect(fake.claims.value == 0)
    #expect(fake.captures.value == 0)
    #expect(fake.releases.value == 0, "dictation deactivated the call's session")
  }

  /// The press's effect cancelled (leaving the screen) as its recording got
  /// going: the recording ends with it, and the mic never stays on.
  @Test func cancellingTheAdoptingStartCancelsTheRecording() async throws {
    let fake = Fake(permits: false)
    let dictation = LiveDictation(engine: fake.engine)
    let press = dictation.begin()
    let adopting = Task { try await dictation.start(press) }
    await until { fake.permissionsAsked.value == 1 }
    adopting.cancel()
    await fake.permissionGate.open()
    _ = await adopting.result
    await settle()
    #expect(!fake.micIsOn, "the mic outlived its cancelled press")
  }
}
