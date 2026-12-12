import AVFoundation
import Foundation
import Synchronization

/// Recording, one press at a time. The mic goes live first, so a press
/// feels immediate and its first words are never clipped; the model loads
/// alongside (usually already loaded: one is kept warm for the next press)
/// and takes the audio heard meanwhile from `DictationInput`.
actor LiveDictation {
  /// One press's resources. A stop or cancel only ever reaches its own
  /// recording; a newer press has a new one. Touched only on the actor.
  private final class Recording: @unchecked Sendable {
    let press: Int
    let input = DictationInput()
    let output: AsyncThrowingStream<String, Error>.Continuation
    let sessionToken: Int
    var capture: DictationCapture?
    var recognition: Task<Void, Never>?
    var model: DictationModel?
    /// The model load this press took, until its model is in hand.
    var load: Task<DictationModel, Error>?
    var results: Task<Void, Never>?
    var isReleased = false
    /// Interrupted, or the recognizer failed: never held after.
    var failed = false
    /// Its stream has finished: nothing left to discard.
    var delivered = false

    init(press: Int, output: AsyncThrowingStream<String, Error>.Continuation, sessionToken: Int) {
      self.press = press
      self.output = output
      self.sessionToken = sessionToken
    }
  }

  /// Every press's place in its lifecycle. Behind a lock because `begin`
  /// runs synchronously from the touch, before any actor call.
  private struct Presses {
    var last = 0
    /// The newest press. An older one still waiting to capture never does.
    var newest = 0
    /// Stopped or cancelled: these never capture, whenever their recording
    /// gets to run.
    var ended: Set<Int> = []
    /// Each press's recording, started by `begin`, until its `start` has
    /// adopted it or a cancel drops it.
    var begun: [Int: Task<AsyncThrowingStream<String, Error>, Error>] = [:]
    /// Who owned the audio session as each press began. Anyone claiming it
    /// since (a voice call starting) makes the press yield it.
    var sessionOwner: [Int: Int] = [:]
    /// How each press ended, as the reducer said (`ends`).
    var ends: [Int: DictationEnd] = [:]

    /// Forgets presses long over.
    mutating func prune() {
      let oldest = newest - 16
      ended = ended.filter { $0 > oldest }
      begun = begun.filter { $0.key > oldest }
      sessionOwner = sessionOwner.filter { $0.key > oldest }
      ends = ends.filter { $0.key > oldest }
    }
  }

  private let engine: DictationEngine
  private var current: Recording?
  /// Stopped recordings still finalizing, by press: a cancel (a call
  /// starting) discards them too.
  private var finishing: [Int: Recording] = [:]
  private nonisolated let presses = Mutex(Presses())
  /// The next press's model, loading or loaded. A press takes it, and its
  /// end starts loading the next.
  private var warm: Task<DictationModel, Error>?
  /// When background prewarming (`prepare()`) fails with `localeUnsupported`,
  /// skip repeating the `supportedLocales` XPC query on every session switch
  /// while `Locale.current.identifier` is unchanged; explicit mic presses
  /// still call `warmModel()` directly and can recover.
  private var prepareUnsupportedLocale: String?

  init(engine: DictationEngine) {
    self.engine = engine
  }

  /// Loads the next press's model, or joins the load under way. Never
  /// touches the audio session: this runs on every session switch, and a
  /// voice call may own the session then (TestFlight 177).
  func prepare() async {
    let locale = Locale.current.identifier
    guard prepareUnsupportedLocale != locale else { return }
    do {
      _ = try await warmModel().value
      prepareUnsupportedLocale = nil
    } catch DictationError.localeUnsupported {
      prepareUnsupportedLocale = locale
    } catch {}
  }

  private func warmModel() -> Task<DictationModel, Error> {
    if let warm { return warm }
    let task = Task { [engine] in try await engine.loadModel() }
    keepWarm(task)
    return task
  }

  private func keepWarm(_ task: Task<DictationModel, Error>) {
    warm = task
    // A failed load is forgotten, so the next attempt retries.
    Task { [weak self] in
      if case .failure = await task.result { await self?.forget(task) }
    }
  }

  private func forget(_ task: Task<DictationModel, Error>) {
    if warm == task { warm = nil }
  }

  /// A new press: its recording starts now, off the main actor, and
  /// `start` adopts it. Returns the press's token.
  nonisolated func begin() -> Int {
    let owner = engine.sessionOwner()
    return presses.withLock { presses in
      presses.last += 1
      let press = presses.last
      presses.newest = press
      presses.sessionOwner[press] = owner
      presses.begun[press] = Task { try await self.record(press) }
      presses.prune()
      return press
    }
  }

  /// How `press` ends, for the hold after it; the last word before its
  /// session is released wins.
  nonisolated func ends(_ press: Int, _ end: DictationEnd) {
    presses.withLock { $0.ends[press] = end }
  }

  /// Adopts `press`'s recording, never another press's.
  func start(_ press: Int) async throws -> AsyncThrowingStream<String, Error> {
    guard let task = presses.withLock({ $0.begun[press] }) else { throw CancellationError() }
    defer { presses.withLock { _ = $0.begun.removeValue(forKey: press) } }
    // The press's effect cancelled (leaving the screen): so is its recording.
    let transcripts = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    // Cancelled just as it started: nobody will read it, so end it here.
    if Task.isCancelled {
      await cancel(press)
      throw CancellationError()
    }
    return transcripts
  }

  /// Whether `press` still wants the mic: not stopped, cancelled or
  /// overtaken by a newer press.
  private func isLive(_ press: Int) -> Bool {
    !Task.isCancelled && presses.withLock { $0.newest == press && !$0.ended.contains(press) }
  }

  /// Whether `press` may claim the audio session: still live, and nobody
  /// else (a voice call starting or running) has claimed it since the press
  /// began.
  private func mayClaimSession(_ press: Int) -> Bool {
    isLive(press) && presses.withLock { $0.sessionOwner[press] } == engine.sessionOwner()
  }

  private func record(_ press: Int) async throws -> AsyncThrowingStream<String, Error> {
    DictationLatency.mark("client_start")
    guard isLive(press) else { throw CancellationError() }
    // A recording still running finishes on its own; the press doesn't wait.
    if let previous = current {
      current = nil
      Task { await self.finish(previous) }
    }
    // Already granted (nearly always): straight on, with no hop off the actor.
    if !engine.isPermissionGranted() {
      guard await engine.requestPermission() else { throw DictationError.microphoneDenied }
    }
    // Stopped, cancelled or overtaken while the prompt was up, or a voice
    // call took the session: never claim it from under the call.
    guard mayClaimSession(press) else { throw CancellationError() }

    let (transcripts, output) = AsyncThrowingStream<String, Error>.makeStream()
    let recording = Recording(press: press, output: output, sessionToken: engine.claimSession())
    guard isLive(press) else {
      // Releases the session only while this press still owns it.
      release(recording)
      throw CancellationError()
    }
    recording.capture = try engine.startCapture(recording.input) { [weak self, weak recording] event in
      switch event {
      case .interrupted:
        // Finalizing what was heard ends the stream, so the reducer leaves
        // the dictating state with the words in the draft, unsent. Leaving
        // the app is no interruption: background audio keeps the mic on.
        guard let recording else { return }
        Task { await self?.interrupt(recording) }
      }
    }
    current = recording
    DictationLatency.mark("mic_live")
    // When the consuming effect is cancelled without calling stop() (leaving
    // Home), discard capture so the mic does not outlive it.
    output.onTermination = { [weak self] termination in
      guard case .cancelled = termination else { return }
      Task { await self?.discard(recording) }
    }
    recording.recognition = Task { await self.recognize(recording) }
    return transcripts
  }

  /// Takes the warm model, hands it the audio heard so far, then streams the
  /// transcript so far: finalized text plus the current volatile tail.
  private func recognize(_ recording: Recording) async {
    // Cancelled before it took a model: the next press takes it.
    guard !recording.input.isDiscarded else { return deliver(recording) }
    let load = warmModel()
    warm = nil
    recording.load = load
    do {
      let model = try await load.value
      prepareUnsupportedLocale = nil
      // Cancelled while it loaded: `release` handed the load back for the
      // next press, which may be using its model already.
      guard recording.load == load, !recording.input.isDiscarded, let format = recording.capture?.format else {
        if recording.load == load { handBack(recording) }
        return deliver(recording)
      }
      recording.load = nil
      recording.model = model
      let results = try await model.start(recording.input, format)
      guard !recording.input.isDiscarded else { return deliver(recording) }
      DictationLatency.mark("model_ready")
      recording.results = Task {
        var finalized = ""
        do {
          for try await result in results {
            DictationLatency.mark("first_words")
            if result.isFinal {
              finalized += result.text
              recording.output.yield(finalized)
            } else {
              recording.output.yield(finalized + result.text)
            }
          }
          self.deliver(recording)
        } catch {
          self.deliver(recording, failure: error)
        }
      }
    } catch {
      if recording.load == load { recording.load = nil }
      deliver(recording, failure: error)
    }
  }

  /// Gives the load `recording` took and never used back as the warm model,
  /// still loading or not, so the next press joins it.
  private func handBack(_ recording: Recording) {
    guard let load = recording.load else { return }
    recording.load = nil
    if warm == nil { keepWarm(load) }
  }

  /// Ends `recording`'s stream; a failure means no hold after it.
  private func deliver(_ recording: Recording, failure: (any Error)? = nil) {
    recording.delivered = true
    guard let failure else { return recording.output.finish() }
    if !recording.input.isDiscarded { recording.failed = true }
    recording.output.finish(throwing: failure)
  }

  /// Something outside stalled or changed the mic: what was heard is
  /// finalized, and the session isn't held after.
  private func interrupt(_ recording: Recording) async {
    if !recording.input.isDiscarded { recording.failed = true }
    await finish(ifCurrent: recording)
  }

  /// Stops capture and finalizes: the last words arrive on the stream,
  /// which then finishes.
  func stop(_ press: Int) async {
    // Its `start` still adopts the recording, if it got going, for the last
    // words; one that hadn't reached the mic never will.
    let begun = presses.withLock { presses in
      presses.ended.insert(press)
      return presses.begun[press]
    }
    begun?.cancel()
    guard let recording = current, recording.press == press else { return }
    current = nil
    await finish(recording)
  }

  /// Finalizes `recording` if a newer press hasn't replaced it.
  private func finish(ifCurrent recording: Recording) async {
    guard current === recording else { return }
    current = nil
    await finish(recording)
  }

  /// Stops capture at once and throws the audio away.
  func cancel(_ press: Int) async {
    let begun = presses.withLock { presses in
      presses.ended.insert(press)
      return presses.begun.removeValue(forKey: press)
    }
    begun?.cancel()
    // Kept until the discard is done, so dropping its stream can't race it.
    defer { withExtendedLifetime(begun) {} }
    if let recording = current, recording.press == press {
      current = nil
      await discard(recording)
    } else if let recording = finishing[press], !recording.delivered {
      // Stopped and still finalizing (a call starting): its last words
      // would land after the call took the mic.
      await discard(recording)
    }
  }

  private func finish(_ recording: Recording) async {
    finishing[recording.press] = recording
    defer { if finishing[recording.press] === recording { finishing[recording.press] = nil } }
    recording.capture?.stop()
    // No more audio. A model still loading gets everything heard so far:
    // letting go right after speaking doesn't lose the words.
    recording.input.end()
    await recording.recognition?.value
    await recording.model?.finish()
    // Finishing ends the results; drain rather than cancel so a routine stop
    // can't inject a CancellationError into the transcript.
    await recording.results?.value
    release(recording)
  }

  private func discard(_ recording: Recording) async {
    if current === recording { current = nil }
    recording.capture?.stop()
    recording.input.discard()
    recording.recognition?.cancel()
    recording.results?.cancel()
    await recording.model?.cancel()
    recording.output.finish()
    release(recording)
  }

  private func release(_ recording: Recording) {
    guard !recording.isReleased else { return }
    recording.isReleased = true
    // Finalizing can take a second: a newer press or a call that claimed
    // the session meanwhile owns it now, and keeps it (`releaseSession`).
    let end: DictationEnd = if recording.input.isDiscarded {
      .cancel
    } else if recording.failed {
      .failed
    } else {
      presses.withLock { $0.ends[recording.press] } ?? .insert
    }
    engine.releaseSession(end, recording.sessionToken)
    // The next press starts warm. A load this press took and never used
    // (cancelled while it loaded) goes back at once, so a press now joins it
    // rather than preparing a second speech model alongside.
    if recording.load != nil { handBack(recording) } else { _ = warmModel() }
  }
}
