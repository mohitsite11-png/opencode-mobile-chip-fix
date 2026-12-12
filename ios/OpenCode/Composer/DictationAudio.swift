import AVFoundation
import ComposableArchitecture
import Foundation
import Synchronization
import UIKit

/// How a recording ended, which decides how long its audio session stays
/// ready for the next press (`DictationHoldPolicy`).
nonisolated enum DictationEnd: String, Equatable, Sendable {
  /// Cancelled or discarded: nothing was kept.
  case cancel
  /// Stopped into the draft, to edit or send later.
  case insert
  /// Sent as a message.
  case send
  /// Interrupted (a phone call, Siri, a route change) or the recognizer
  /// failed: never held.
  case failed
}

/// Why a held session ends before its time runs out.
nonisolated enum DictationHoldRelease: String, Equatable, Sendable {
  /// The composer sent a message. Ends only a hold kept after an insert.
  case sent
  /// The person left the session. Ends only a hold kept after an insert.
  case left
  /// A call is starting.
  case call
  case expired
  case background
  /// Another app started playing (`silenceSecondaryAudioHintNotification`).
  case silenced
  /// Someone else claimed the shared session (`AudioSessionGeneration`).
  case claimed
  case interrupted

  /// Whether it ends a hold kept after `end`.
  func ends(_ end: DictationEnd) -> Bool {
    switch self {
    case .sent, .left: end == .insert
    default: true
    }
  }
}

/// How long the audio session stays ready after a recording, in seconds.
nonisolated enum DictationAudioTunables {
  static let cancelHold = Tunable<Double>("composer.dictationAudio.cancelHold", "Hold after a cancel or short press (s)", default: 10, in: 0...60, step: 1)
  static let insertHold = Tunable<Double>("composer.dictationAudio.insertHold", "Hold after an insert (s)", default: 15, in: 0...60, step: 1)
  static let insertMediaHold = Tunable<Double>("composer.dictationAudio.insertMediaHold", "Hold after an insert, media playing (s)", default: 8, in: 0...60, step: 1)
  static let sendHold = Tunable<Double>("composer.dictationAudio.sendHold", "Hold after a send (s)", default: 12, in: 0...60, step: 1)
  static let sendMediaHold = Tunable<Double>("composer.dictationAudio.sendMediaHold", "Hold after a send, media playing (s)", default: 0, in: 0...60, step: 1)
  static let sendMediaRepeatHold = Tunable<Double>("composer.dictationAudio.sendMediaRepeatHold", "Hold after a second send, media playing (s)", default: 6, in: 0...60, step: 1)
  static let shortPress = Tunable<Double>("composer.dictationAudio.shortPress", "Short press (s)", default: 1.5, in: 0...5, step: 0.1)
  static let repeatWindow = Tunable<Double>("composer.dictationAudio.repeatWindow", "Second press window (s)", default: 15, in: 0...60, step: 1)
}

/// Activating or deactivating play-and-record makes iOS reconfigure the
/// route, and on AirPods that restarts the Bluetooth stream: whatever is
/// playing drops out for about half a second. Keeping the session active
/// (mic off, nothing recorded) for a while after a recording means the next
/// press reconfigures nothing, but a hold that outlives its use only moves
/// the blip later, onto the song. So the hold fits how the press ended.
nonisolated enum DictationHoldPolicy {
  static func seconds(
    for end: DictationEnd,
    recorded: TimeInterval,
    otherAudio: Bool,
    backToBack: Bool
  ) -> TimeInterval {
    typealias T = DictationAudioTunables
    switch end {
    case .failed: return 0
    case .cancel: return T.cancelHold.value
    case .insert where recorded < T.shortPress.value,
         .send where recorded < T.shortPress.value:
      // A cancel or a quick press is usually followed by another try.
      return T.cancelHold.value
    case .insert: return otherAudio ? T.insertMediaHold.value : T.insertHold.value
    case .send:
      guard otherAudio else { return T.sendHold.value }
      return backToBack ? T.sendMediaRepeatHold.value : T.sendMediaHold.value
    }
  }
}

nonisolated protocol DictationAudioSessionControlling: Sendable {
  var category: AVAudioSession.Category { get }
  var mode: AVAudioSession.Mode { get }
  var categoryOptions: AVAudioSession.CategoryOptions { get }
  var isOtherAudioPlaying: Bool { get }
  var sampleRate: Double { get }
  var ioBufferDuration: TimeInterval { get }
  var preferredSampleRate: Double { get }
  var preferredIOBufferDuration: TimeInterval { get }
  var allowHapticsAndSystemSoundsDuringRecording: Bool { get }
  var prefersNoInterruptionsFromSystemAlerts: Bool { get }
  var preferredInputPortType: AVAudioSession.Port? { get }
  var availableInputPortTypes: [AVAudioSession.Port] { get }
  /// The current route, for content-free logging.
  var outputPortTypes: [AVAudioSession.Port] { get }
  var inputPortTypes: [AVAudioSession.Port] { get }

  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws
  func setPreferredSampleRate(_ sampleRate: Double) throws
  func setPreferredIOBufferDuration(_ duration: TimeInterval) throws
  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws
  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws
  func setPreferredInput(_ portType: AVAudioSession.Port) throws
  func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

nonisolated struct LiveDictationAudioSession: DictationAudioSessionControlling {
  private var session: AVAudioSession { .sharedInstance() }

  var category: AVAudioSession.Category { session.category }
  var mode: AVAudioSession.Mode { session.mode }
  var categoryOptions: AVAudioSession.CategoryOptions { session.categoryOptions }
  var isOtherAudioPlaying: Bool { session.isOtherAudioPlaying }
  var sampleRate: Double { session.sampleRate }
  var ioBufferDuration: TimeInterval { session.ioBufferDuration }
  var preferredSampleRate: Double { session.preferredSampleRate }
  var preferredIOBufferDuration: TimeInterval { session.preferredIOBufferDuration }
  var allowHapticsAndSystemSoundsDuringRecording: Bool { session.allowHapticsAndSystemSoundsDuringRecording }
  var prefersNoInterruptionsFromSystemAlerts: Bool { session.prefersNoInterruptionsFromSystemAlerts }
  var preferredInputPortType: AVAudioSession.Port? { session.preferredInput?.portType }
  var availableInputPortTypes: [AVAudioSession.Port] { session.availableInputs?.map(\.portType) ?? [] }
  var outputPortTypes: [AVAudioSession.Port] { session.currentRoute.outputs.map(\.portType) }
  var inputPortTypes: [AVAudioSession.Port] { session.currentRoute.inputs.map(\.portType) }

  func setCategory(
    _ category: AVAudioSession.Category,
    mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws {
    try session.setCategory(category, mode: mode, options: options)
  }

  func setPreferredSampleRate(_ sampleRate: Double) throws {
    try session.setPreferredSampleRate(sampleRate)
  }

  func setPreferredIOBufferDuration(_ duration: TimeInterval) throws {
    try session.setPreferredIOBufferDuration(duration)
  }

  func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {
    try session.setAllowHapticsAndSystemSoundsDuringRecording(value)
  }

  func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {
    try session.setPrefersNoInterruptionsFromSystemAlerts(value)
  }

  func setPreferredInput(_ portType: AVAudioSession.Port) throws {
    guard let port = session.availableInputs?.first(where: { $0.portType == portType }) else { return }
    try session.setPreferredInput(port)
  }

  func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
    if active {
      try session.setActive(true)
    } else {
      try session.setActive(false, options: options)
    }
  }
}

nonisolated enum DictationAudioSession {
  /// A call that just ended deactivates the shared session a moment later
  /// (after its hang-up tail and haptics); claiming it first keeps that from
  /// cutting off dictation mid-recording. Bumps `AudioSessionGeneration`.
  static func claim() {
    VoiceCallSounds.shared.cancelActiveTail()
  }

  private static let recording = Mutex(false)

  /// The dictation mic is live, for diagnostics.
  static var isRecording: Bool {
    get { recording.withLock { $0 } }
    set { recording.withLock { $0 = newValue } }
  }
}

/// Dictation's use of the shared audio session: set up for a recording, then
/// held ready for a while after it (`DictationHoldPolicy`) or deactivated.
///
/// Dictation listens alongside whatever is playing, and never as a call.
/// `.record` would silence other apps (music stops in the car). Bluetooth
/// HFP, which a call uses, would switch a car or headset into hands-free
/// mode and take over its audio. So: play-and-record that mixes with others,
/// Bluetooth only as A2DP output, the speaker rather than the earpiece on a
/// bare iPhone, and a wired or USB mic if there is one, else the iPhone's own.
///
/// Every change to the session runs in order on one serial queue, never on
/// the main thread: deactivating can block for a while.
nonisolated final class DictationAudio: @unchecked Sendable {
  struct Environment: @unchecked Sendable {
    var session: any DictationAudioSessionControlling
    /// Who owns the shared session (`AudioSessionGeneration`): a call or a
    /// press claiming it bumps it.
    var generation: @Sendable () -> Int
    /// Seconds on a monotonic clock.
    var uptime: @Sendable () -> TimeInterval
    var sleep: @Sendable (Duration) async throws -> Void
    var notifications: NotificationCenter
    /// Where the session is changed, in order. `nil` changes it on the
    /// calling thread.
    var queue: DispatchQueue?
    /// One content-free line: port types, counts, durations.
    var log: @Sendable (String) -> Void
    /// Shared activation with calls and media. `nil` acts directly in tests.
    var owner: AudioSessionOwner? = nil

    static var live: Self {
      @Dependency(\.audioSessionOwner) var owner
      return Self(
        session: LiveDictationAudioSession(),
        generation: { AudioSessionGeneration.value },
        uptime: { ProcessInfo.processInfo.systemUptime },
        sleep: { try await Task.sleep(for: $0) },
        notifications: .default,
        queue: DispatchQueue(label: "ai.opencode.dictation-audio", qos: .userInitiated),
        log: { line in
          AppLog.voice.info(line)
          LabMarks.mark(line)
        },
        owner: owner
      )
    }
  }

  static let categoryOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]

  /// The sample rate and I/O buffer dictation asked for; `0` asks for none.
  struct Preferred: Equatable, Sendable {
    var rate: Double
    var buffer: TimeInterval
  }

  /// A session kept active after a recording.
  struct Hold: Equatable, Sendable {
    var id: Int
    var end: DictationEnd
    var seconds: TimeInterval
    var otherAudio: Bool
    var generation: Int
    var startedAt: TimeInterval
    var preferred: Preferred
  }

  private struct Recording {
    var id: Int
    var generation: Int
    var startedAt: TimeInterval
    var stoppedAt: TimeInterval?
    var backToBack: Bool
    var preferred: Preferred
    /// What happened while it ran or finalized that rules out a hold after
    /// it (`DictationHoldRelease.ends`).
    var pending: [DictationHoldRelease] = []
  }

  private let environment: Environment
  /// Recursive: AVAudioSession may post a notification on the calling thread.
  private let lock = NSRecursiveLock()
  private var recording: Recording?
  private var held: Hold?
  private var audioHolder: AudioSessionOwner.Holder?
  private var timer: Task<Void, Never>?
  private var lastEnded: TimeInterval?
  private var nextID = 0
  private var isBackground = false
  private var observers: [any NSObjectProtocol] = []

  init(_ environment: Environment) {
    self.environment = environment
    // Up front: a recording interrupted, or the app leaving, before any
    // hold must rule one out.
    observe()
  }

  deinit {
    timer?.cancel()
    observers.forEach(environment.notifications.removeObserver)
  }

  /// The session held now, if any.
  var hold: Hold? { lock.withLock { held } }

  /// Recording, finalizing, or holding the session: a call starting waits
  /// for dictation to let go of it (`endHoldAndWait`).
  var isInUse: Bool { lock.withLock { recording != nil || held != nil } }

  /// Runs `work` in order with every other change to the session.
  private func perform(_ work: @escaping @Sendable () -> Void) {
    guard let queue = environment.queue else { return lock.withLock(work) }
    queue.async { self.lock.withLock(work) }
  }

  // MARK: Recording

  /// Sets the session up for a recording and activates it, then picks the
  /// mic. A held session is taken as it is: each step is skipped when it's
  /// already in place, so nothing is reconfigured. Returns the recording's
  /// token for `recordingStopped`. Never call it on the main thread.
  func activate() throws -> Int {
    guard let queue = environment.queue else { return try lock.withLock { try activateNow() } }
    return try queue.sync { try lock.withLock { try activateNow() } }
  }

  private func activateNow() throws -> Int {
    let session = environment.session
    let claimed = environment.generation()
    if audioHolder == nil, let owner = environment.owner {
      let log = environment.log
      audioHolder = owner.holder { try Self.deactivate(session, log: log) }
    }
    if let hold = takeHold() {
      environment.log("dictation_session_reused end=\(hold.end.rawValue) held=\(seconds(since: hold.startedAt))")
    }
    // Asks for the sample rate and I/O buffer the hardware is already
    // running for what's playing, so activating changes neither (on AirPods
    // a change restarts the Bluetooth stream). With nothing playing, `0`, so
    // a stale call rate (16 or 24 kHz) is never pinned.
    let otherAudio = session.isOtherAudioPlaying
    let preferred = Preferred(rate: otherAudio ? session.sampleRate : 0, buffer: otherAudio ? session.ioBufferDuration : 0)
    // Configured inside the holder's activation, so another holder's
    // release can't deactivate between the category and the activation.
    let configure = {
      if session.category != .playAndRecord || session.mode != .default || session.categoryOptions != Self.categoryOptions {
        try session.setCategory(.playAndRecord, mode: .default, options: Self.categoryOptions)
      }
      if session.preferredSampleRate != preferred.rate { try? session.setPreferredSampleRate(preferred.rate) }
      if session.preferredIOBufferDuration != preferred.buffer { try? session.setPreferredIOBufferDuration(preferred.buffer) }
      // The bar's own controls (lock, cancel, send) tick while it records,
      // and a system alert doesn't cut into it.
      if !session.allowHapticsAndSystemSoundsDuringRecording { try? session.setAllowHapticsAndSystemSoundsDuringRecording(true) }
      if !session.prefersNoInterruptionsFromSystemAlerts { try? session.setPrefersNoInterruptionsFromSystemAlerts(true) }
      try session.setActive(true, options: [])
    }
    do {
      if let audioHolder {
        try audioHolder.activate(configure)
      } else {
        try configure()
      }
    } catch {
      deactivateSession(lease: claimed)
      throw error
    }
    // The input is chosen once active (QA1799): what's available depends
    // on the active route.
    selectInput(session)
    let now = environment.uptime()
    nextID += 1
    recording = Recording(
      id: nextID,
      generation: environment.generation(),
      startedAt: now,
      backToBack: lastEnded.map { now - $0 < DictationAudioTunables.repeatWindow.value } ?? false,
      preferred: preferred
    )
    environment.log("dictation_route out=\(Self.describe(session.outputPortTypes)) in=\(Self.describe(session.inputPortTypes))"
      + " other=\(otherAudio ? 1 : 0) preferred=\(Self.format(rate: preferred.rate, buffer: preferred.buffer))"
      + " format=\(Self.format(rate: session.sampleRate, buffer: session.ioBufferDuration))")
    return nextID
  }

  /// A wired or USB mic when one is plugged in, otherwise the iPhone's own.
  /// Bluetooth mics never appear: they'd need HFP.
  private func selectInput(_ session: any DictationAudioSessionControlling) {
    let available = session.availableInputPortTypes
    let port = [AVAudioSession.Port.headsetMic, .usbAudio].first(where: available.contains) ?? .builtInMic
    guard available.contains(port), session.preferredInputPortType != port else { return }
    try? session.setPreferredInput(port)
  }

  /// Recording `id`'s mic stopped. Alerts may interrupt again; the session
  /// itself stays as it is until `release`.
  func recordingStopped(_ id: Int) {
    let now = environment.uptime()
    perform { [self] in
      guard var current = recording, current.id == id, current.stoppedAt == nil else { return }
      current.stoppedAt = now
      recording = current
      // Only while dictation still owns the session: a call that took it
      // set its own.
      guard environment.generation() == current.generation else { return }
      if environment.session.prefersNoInterruptionsFromSystemAlerts {
        try? environment.session.setPrefersNoInterruptionsFromSystemAlerts(false)
      }
    }
  }

  /// A recording is over. `owner` is the session token its press claimed
  /// (`AudioSessionGeneration`). While that's still current, dictation owns
  /// the session: it holds it for as long as `DictationHoldPolicy` says, or
  /// deactivates it now. Once a call or a newer press has claimed it, only
  /// what dictation asked for (sample rate, buffer) is cleared.
  func release(_ end: DictationEnd, owner: Int) {
    let now = environment.uptime()
    perform { [self] in releaseNow(end, owner: owner, at: now) }
  }

  private func releaseNow(_ end: DictationEnd, owner: Int, at now: TimeInterval) {
    let ended = recording.flatMap { $0.generation == owner ? $0 : nil }
    let otherAudio = environment.session.isOtherAudioPlaying
    guard environment.generation() == owner else {
      guard let ended else { return }
      recording = nil
      lastEnded = now
      releaseHolder()
      resetPreferences(ended.preferred)
      environment.log("dictation_session_released reason=claimed end=\(end.rawValue) held=0s other=\(otherAudio ? 1 : 0)")
      return
    }
    recording = nil
    lastEnded = now
    guard let ended else {
      // It never got to the mic.
      _ = takeHold()
      deactivateSession(lease: owner)
      return
    }
    // A call is about to configure the session: dictation lets go of what
    // it asked for and leaves the rest to the call.
    if ended.pending.contains(.call) {
      releaseHolder()
      resetPreferences(ended.preferred)
      environment.log("dictation_session_released reason=call end=\(end.rawValue) held=0s other=\(otherAudio ? 1 : 0)")
      return
    }
    // Interrupted, left in the background, or the composer moved on
    // meanwhile: nothing to stay ready for.
    let stopper: DictationHoldRelease? = isBackground ? .background : ended.pending.first { $0.ends(end) }
    let recorded = (ended.stoppedAt ?? now) - ended.startedAt
    let seconds = stopper == nil
      ? DictationHoldPolicy.seconds(for: end, recorded: recorded, otherAudio: otherAudio, backToBack: ended.backToBack)
      : 0
    guard seconds > 0 else {
      deactivateSession(lease: owner)
      environment.log("dictation_session_released reason=\(stopper?.rawValue ?? "immediate") end=\(end.rawValue) held=0s other=\(otherAudio ? 1 : 0)")
      return
    }
    _ = takeHold()
    nextID += 1
    let hold = Hold(
      id: nextID, end: end, seconds: seconds, otherAudio: otherAudio,
      generation: environment.generation(), startedAt: now, preferred: ended.preferred
    )
    held = hold
    let sleep = environment.sleep
    timer = Task { [weak self] in
      try? await sleep(.milliseconds(Int64((seconds * 1000).rounded())))
      guard !Task.isCancelled else { return }
      self?.expire(hold.id)
    }
    environment.log("dictation_session_held end=\(end.rawValue) hold=\(Self.format(seconds)) other=\(otherAudio ? 1 : 0)"
      + " recorded=\(Self.format(recorded))\(ended.backToBack ? " repeat=1" : "")")
  }

  /// A new press takes a held session as it is.
  func cancelHold() {
    perform { [self] in _ = takeHold() }
  }

  /// Ends a held session early, if `reason` applies to it. A recording still
  /// running or finalizing remembers it, and its release honours it.
  func endHold(_ reason: DictationHoldRelease) {
    perform { [self] in endHoldNow(reason) }
  }

  /// `endHold`, returning once it's done: a call starts only after.
  func endHoldAndWait(_ reason: DictationHoldRelease) async {
    guard let queue = environment.queue else { return lock.withLock { endHoldNow(reason) } }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async {
        self.lock.withLock { self.endHoldNow(reason) }
        continuation.resume()
      }
    }
  }

  private func endHoldNow(_ reason: DictationHoldRelease) {
    // The app leaving counts only if it's still away at the release.
    if var current = recording, reason != .background, reason != .expired {
      current.pending.append(reason)
      recording = current
    }
    guard let hold = held, reason.ends(hold.end) else { return }
    _ = takeHold()
    // Deactivated only while still dictation's: not under a call (which
    // bumped the generation), a recording, or a player that changed the
    // category. Otherwise only what dictation asked for is cleared.
    let owned = reason != .claimed
      && environment.generation() == hold.generation
      && recording == nil
      && environment.session.category == .playAndRecord
    if owned {
      deactivateSession(lease: hold.generation)
    } else {
      releaseHolder()
      resetPreferences(hold.preferred)
    }
    environment.log("dictation_session_released reason=\(reason.rawValue) end=\(hold.end.rawValue)"
      + " held=\(seconds(since: hold.startedAt)) other=\(environment.session.isOtherAudioPlaying ? 1 : 0)")
  }

  /// Capture couldn't start: lets the session go at once.
  func deactivate() {
    perform { [self] in
      let lease = recording?.generation ?? environment.generation()
      recording = nil
      _ = takeHold()
      deactivateSession(lease: lease)
    }
  }

  private func expire(_ id: Int) {
    perform { [self] in
      guard held?.id == id else { return }
      endHoldNow(.expired)
    }
  }

  private func takeHold() -> Hold? {
    defer {
      held = nil
      timer?.cancel()
      timer = nil
    }
    return held
  }

  /// Deactivates first, then clears what dictation preferred: preferences
  /// changed on an inactive session move no hardware, so nothing blips.
  /// Shared activation remains while a call or media player still holds it.
  /// A refused deactivation leaves the session active, so nothing is
  /// cleared then: turning haptics off on an active recording session mutes
  /// the app's haptics.
  private func deactivateSession(lease: Int) {
    let session = environment.session
    if environment.owner != nil {
      guard releaseHolder() else { return }
      // A newer press/call owns the preferences, independently of activation.
      guard environment.generation() == lease else { return }
    } else {
      do { try Self.deactivate(session, log: environment.log) } catch { return }
    }
    if session.preferredSampleRate != 0 { try? session.setPreferredSampleRate(0) }
    if session.preferredIOBufferDuration != 0 { try? session.setPreferredIOBufferDuration(0) }
    if session.prefersNoInterruptionsFromSystemAlerts { try? session.setPrefersNoInterruptionsFromSystemAlerts(false) }
    if session.allowHapticsAndSystemSoundsDuringRecording { try? session.setAllowHapticsAndSystemSoundsDuringRecording(false) }
  }

  private static func deactivate(_ session: any DictationAudioSessionControlling, log: @escaping @Sendable (String) -> Void) throws {
    do {
      try session.setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      let code = (error as NSError).code
      AppLog.voice.error("Couldn’t release dictation audio (\(code))")
      log("audio_session_deactivate_failed source=dictation code=\(code)")
      throw error
    }
  }

  @discardableResult
  private func releaseHolder() -> Bool {
    let last = audioHolder?.release() ?? false
    audioHolder = nil
    return last
  }

  /// Clears the sample rate and buffer dictation asked for while they're
  /// still what it asked: never another owner's.
  private func resetPreferences(_ preferred: Preferred) {
    let session = environment.session
    if preferred.rate != 0, session.preferredSampleRate == preferred.rate { try? session.setPreferredSampleRate(0) }
    if preferred.buffer != 0, session.preferredIOBufferDuration == preferred.buffer { try? session.setPreferredIOBufferDuration(0) }
  }

  // MARK: What ends a hold from outside

  private func observe() {
    let center = environment.notifications
    let names: [Notification.Name] = [
      UIApplication.didEnterBackgroundNotification,
      UIApplication.willEnterForegroundNotification,
      AVAudioSession.silenceSecondaryAudioHintNotification,
      AVAudioSession.routeChangeNotification,
      AVAudioSession.interruptionNotification,
      AVAudioSession.mediaServicesWereResetNotification,
    ]
    observers = names.map { name in
      center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
        self?.handle(notification)
      }
    }
  }

  /// Leaving the app, another app starting to play, an interruption, and
  /// anyone else claiming the session each end a hold at once, and rule one
  /// out after a recording still under way.
  func handle(_ notification: Notification) {
    switch notification.name {
    case UIApplication.didEnterBackgroundNotification:
      perform { [self] in
        isBackground = true
        endHoldNow(.background)
      }
    case UIApplication.willEnterForegroundNotification:
      perform { [self] in isBackground = false }
    case AVAudioSession.silenceSecondaryAudioHintNotification:
      let type = (notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt)
        .flatMap(AVAudioSession.SilenceSecondaryAudioHintType.init(rawValue:))
      if type == .begin { endHold(.silenced) }
    case AVAudioSession.interruptionNotification:
      let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
        .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
      if type == .began { endHold(.interrupted) }
    case AVAudioSession.mediaServicesWereResetNotification:
      perform { [self] in resetNow() }
    default:
      // A route or category change: a call configuring the session has
      // bumped the generation by then.
      checkOwner()
    }
  }

  /// The media server restarted: the session's setup and activation are
  /// gone. Forgets the hold and the holder, and rules out a hold after a
  /// recording under way, so the next press sets everything up again.
  private func resetNow() {
    if var current = recording {
      current.pending.append(.interrupted)
      recording = current
    }
    let hold = takeHold()
    releaseHolder()
    environment.log("dictation_session_reset held=\(hold == nil ? 0 : 1) recording=\(recording == nil ? 0 : 1)")
  }

  /// Forgets a hold whose session someone else has claimed, clearing only
  /// what dictation asked for.
  func checkOwner() {
    perform { [self] in
      guard let hold = held, environment.generation() != hold.generation else { return }
      endHoldNow(.claimed)
    }
  }

  // MARK: Log formatting

  private func seconds(since start: TimeInterval) -> String {
    Self.format(environment.uptime() - start)
  }

  private static func format(_ seconds: TimeInterval) -> String {
    "\(seconds.formatted(.number.precision(.fractionLength(0...1)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))))s"
  }

  /// `48000Hz/23ms`.
  private static func format(rate: Double, buffer: TimeInterval) -> String {
    "\(Int(rate))Hz/\(Int((buffer * 1000).rounded()))ms"
  }

  private static func describe(_ ports: [AVAudioSession.Port]) -> String {
    ports.isEmpty ? "none" : ports.map(\.rawValue).joined(separator: "+")
  }
}

/// The microphone: the shared session set up for dictation, an engine with a
/// tap feeding `DictationInput`, and the observers that end it from outside.
nonisolated enum LiveCapture {
  static func start(
    audio: DictationAudio,
    input: DictationInput,
    onEvent: @escaping @Sendable (DictationCaptureEvent) -> Void
  ) throws -> DictationCapture {
    let session = AVAudioSession.sharedInstance()
    let recording = try audio.activate()
    DictationLatency.mark("session_active")

    let engine = AVAudioEngine()
    let format = engine.inputNode.outputFormat(forBus: 0)
    // No input at all (a simulator without a microphone, a route with
    // none): installing a tap would raise.
    guard format.sampleRate > 0, format.channelCount > 0 else {
      audio.deactivate()
      throw DictationError.audioFormatUnavailable
    }
    // Small buffers: the scope moves (and the first words are captured)
    // as soon as the mic delivers, not after a 4096-frame (~85 ms) wait.
    let firstAudio = LockIsolated(false)
    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      DictationLevels.shared.update(buffer)
      input.append(buffer)
      if firstAudio.withValue({ seen in defer { seen = true }; return !seen }) {
        DictationLatency.mark("first_audio")
      }
    }
    engine.prepare()
    do {
      try engine.start()
    } catch {
      engine.inputNode.removeTap(onBus: 0)
      audio.deactivate()
      throw error
    }
    DictationAudioSession.isRecording = true
    // Phone calls and Siri stall the engine, and route changes (AirPods)
    // change the input format mid-tap. Background audio (UIBackgroundModes)
    // keeps the tap, and so the recording, alive when the app leaves.
    let observers = [
      NotificationCenter.default.addObserver(
        forName: AVAudioSession.interruptionNotification, object: session, queue: nil
      ) { notification in
        // Only a beginning: an end (with no recording left) changes nothing.
        let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
          .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
        if type != .ended { onEvent(.interrupted) }
      },
      NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
      ) { _ in onEvent(.interrupted) },
      // The media server restarted: this engine will never deliver again.
      NotificationCenter.default.addObserver(
        forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
      ) { _ in onEvent(.interrupted) },
    ]
    let running = Running(engine: engine, observers: observers) { audio.recordingStopped(recording) }
    return DictationCapture(format: format) { running.stop() }
  }

  /// The engine and its observers, stopped once. The session stays as it
  /// is, sample rate and buffer included, until dictation releases it.
  final class Running: @unchecked Sendable {
    private let lock = NSLock()
    private var tearDown: (() -> Void)?
    private let observers: [any NSObjectProtocol]
    private let onStop: @Sendable () -> Void

    convenience init(
      engine: AVAudioEngine,
      observers: [any NSObjectProtocol],
      onStop: @escaping @Sendable () -> Void
    ) {
      self.init(
        observers: observers,
        onStop: onStop,
        tearDown: {
          engine.inputNode.removeTap(onBus: 0)
          engine.stop()
        }
      )
    }

    init(
      observers: [any NSObjectProtocol] = [],
      onStop: @escaping @Sendable () -> Void = {},
      tearDown: @escaping () -> Void = {}
    ) {
      self.tearDown = tearDown
      self.observers = observers
      self.onStop = onStop
    }

    func stop() {
      guard let tearDown = lock.withLock({ defer { self.tearDown = nil }; return self.tearDown }) else { return }
      observers.forEach(NotificationCenter.default.removeObserver)
      tearDown()
      DictationAudioSession.isRecording = false
      onStop()
      DictationLevels.shared.set(0)
    }
  }
}

nonisolated private enum DictationAudioKey: DependencyKey {
  static let liveValue = DictationAudio(.live)
  static let testValue = DictationAudio(.live)
}

nonisolated extension DependencyValues {
  /// Dictation's use of the shared audio session; one per process.
  var dictationAudio: DictationAudio {
    get { self[DictationAudioKey.self] }
    set { self[DictationAudioKey.self] = newValue }
  }
}
