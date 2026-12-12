import Dependencies
import Foundation
import Sharing
import Synchronization

/// One voice call as four timeline tracks (the user dictating, the voice agent
/// speaking, the delegator working, its tool calls) plus notes (delegations,
/// moves, what the delegator was handed, context given to the voice agent),
/// saved on this iPhone so a call can be replayed. Nothing leaves the phone.
nonisolated struct VoiceCallLog: Codable, Equatable, Identifiable, Sendable {
  enum Track: String, Codable, CaseIterable, Sendable {
    case user, voice, delegator, tool
  }

  struct Span: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var track: Track
    /// Seconds since the call started.
    var start: Double
    var end: Double?
    var label: String
    var detail: String?
    var failed = false
  }

  struct Note: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
      /// A moment: a delegation, a move, a result.
      case marker
      /// Everything the delegator was handed for a request.
      case received
      /// Context given straight to the voice agent.
      case injected
      /// Audio quality: route, dropouts, late or dropped chunks.
      case audio
    }
    var id: Int
    var t: Double
    var kind: Kind
    var text: String
  }

  var id: UUID
  var startedAt: Date
  var endedAt: Date?
  var title: String
  var engine: String
  var spans: [Span] = []
  var notes: [Note] = []

  /// The last moment anything happened.
  var duration: Double {
    max(
      endedAt.map { $0.timeIntervalSince(startedAt) } ?? 0,
      spans.map { $0.end ?? $0.start }.max() ?? 0,
      notes.map(\.t).max() ?? 0
    )
  }

  /// Keeps the most recent `window` seconds of spans and notes, preserving open
  /// spans (`end == nil`) so stuck waits or tool calls remain visible.
  func trimmed(
    at date: Date = .now,
    window: TimeInterval = 600,
    maxFieldBytes: Int = 4_000
  ) -> VoiceCallLog {
    var copy = self
    let nowT = max(duration, date.timeIntervalSince(startedAt))
    let cutoff = max(0, nowT - window)
    copy.spans = spans
      .filter { ($0.end ?? nowT) >= cutoff }
      .map { span in
        var item = span
        item.label = Self.capUTF8(item.label, maxBytes: maxFieldBytes)
        item.detail = item.detail.map { Self.capUTF8($0, maxBytes: maxFieldBytes) }
        return item
      }
    copy.notes = notes
      .filter { $0.t >= cutoff }
      .map { note in
        var item = note
        item.text = Self.capUTF8(item.text, maxBytes: maxFieldBytes)
        return item
      }
    return copy
  }

  /// Scrubs API keys, bearer/basic credentials, pairing tokens, and embedded
  /// URL credentials before attaching a call log to a session.
  func redacted() -> VoiceCallLog {
    var copy = self
    copy.title = Self.redactText(title)
    copy.spans = spans.map { span in
      var item = span
      item.label = Self.redactText(item.label)
      item.detail = item.detail.map(Self.redactText)
      return item
    }
    copy.notes = notes.map { note in
      var item = note
      item.text = Self.redactText(item.text)
      return item
    }
    return copy
  }

  func boundedJSON(maxBytes: Int = 512_000) -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    var current = self
    var data = (try? encoder.encode(current)) ?? Data("{}".utf8)
    while data.count > maxBytes, (!current.spans.isEmpty || !current.notes.isEmpty) {
      if !current.spans.isEmpty {
        current.spans.removeFirst(max(1, current.spans.count / 4))
      }
      if !current.notes.isEmpty {
        current.notes.removeFirst(max(1, current.notes.count / 4))
      }
      data = (try? encoder.encode(current)) ?? Data("{}".utf8)
    }
    return data
  }

  private static func capUTF8(_ text: String, maxBytes: Int) -> String {
    guard text.utf8.count > maxBytes else { return text }
    return String(decoding: text.utf8.prefix(maxBytes), as: UTF8.self) + "…"
  }

  private static let redactionRules: [(NSRegularExpression, String)] = [
    (#"sk-[A-Za-z0-9_-]{8,}"#, "sk-<redacted>"),
    (#"(?i)(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+"#, "$1 <redacted>"),
    (#"\b[0-9]{10,}\.[A-Za-z0-9_-]{20,}\b"#, "<redacted-token>"),
    (#"((?:https?|wss?)://)[^/\s?#@"'`]+@"#, "$1<redacted>@"),
    (#"(/auth/connect/)[^/\s?#@"'`]+"#, "$1<redacted>"),
    (#"(?i)([?&](?:token|key|api_key|password)=)[^&\s#"'`]+"#, "$1<redacted>"),
  ].compactMap { pattern, template in
    (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
  }

  static func redactText(_ text: String) -> String {
    var result = text
    for (regex, template) in redactionRules {
      let range = NSRange(result.startIndex..<result.endIndex, in: result)
      result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
    }
    return result
  }
}

/// Builds logs as calls happen and keeps the newest on disk.
nonisolated final class VoiceCallLogRecorder: Sendable {
  fileprivate static let shared = VoiceCallLogRecorder()
  static let keep = 40

  private struct Open {
    var log: VoiceCallLog
    var nextNote = 0
    /// The voice agent's utterance still being spoken, for a done without an ID.
    var openVoiceSpan: String?

    mutating func span(
      track: VoiceCallLog.Track, spanID: String, label: String?, detail: String?, end: Bool, failed: Bool, at date: Date
    ) {
      let t = date.timeIntervalSince(log.startedAt)
      // The span being updated is almost always the newest.
      if let index = log.spans.lastIndex(where: { $0.id == spanID }) {
        if let label { log.spans[index].label = label }
        if let detail { log.spans[index].detail = detail }
        if end { log.spans[index].end = max(t, log.spans[index].start) }
        if failed { log.spans[index].failed = true }
      } else {
        log.spans.append(.init(id: spanID, track: track, start: t, end: end ? t : nil, label: label ?? "", detail: detail, failed: failed))
      }
      if track == .voice { openVoiceSpan = end ? nil : spanID }
    }

    mutating func note(_ kind: VoiceCallLog.Note.Kind, _ text: String, at date: Date) {
      log.notes.append(.init(id: nextNote, t: date.timeIntervalSince(log.startedAt), kind: kind, text: text))
      nextNote += 1
    }
  }

  /// Edited in place (`calls[id]?.…`): copying a call out and back would
  /// copy all its spans and notes on every caption delta.
  private let open = Mutex<[UUID: Open]>([:])
  /// Hung-up calls whose save is still queued on `liveQueue`, so reads right
  /// after hang-up find them.
  private let finished = Mutex<[UUID: VoiceCallLog]>([:])
  /// Every call begun in this process. Launch recovery never touches their
  /// in-progress files, even after hang-up removes them from `open`.
  private let startedHere = Mutex<Set<UUID>>([])
  private let recoveryRan = Mutex(false)
  private let directory: URL?
  private let liveInterval: TimeInterval
  /// Each write re-encodes the whole growing log; backgrounding and hang-up
  /// write at once, so this only bounds what a crash can lose.
  static let liveWriteInterval: TimeInterval = 10
  private let watchesNetwork: Bool
  private let isDeveloperMode: @Sendable () -> Bool
  private let upload: @Sendable (VoiceCallLog) async -> Bool
  private let writeFile: @Sendable (Data, URL) throws -> Void
  private let readFile: @Sendable (URL) throws -> Data
  /// Serial: live writes, the delete after a hang-up, and launch recovery's
  /// claim never overtake each other.
  private let liveQueue = DispatchQueue(label: "voice-call-log-live", qos: .utility)

  private struct Throttle {
    var lastWrite: Date?
    var pending = false
  }
  private let throttles = Mutex<[UUID: Throttle]>([:])

  init(
    directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appending(path: "VoiceCallLogs", directoryHint: .isDirectory),
    liveInterval: TimeInterval = VoiceCallLogRecorder.liveWriteInterval,
    watchesNetwork: Bool = true,
    isDeveloperMode: @escaping @Sendable () -> Bool = { DeveloperMode.isEnabled },
    upload: @escaping @Sendable (VoiceCallLog) async -> Bool = { await DeveloperMode.upload($0) },
    writeFile: @escaping @Sendable (Data, URL) throws -> Void = {
      try $0.write(to: $1, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    },
    readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
  ) {
    self.directory = directory
    self.liveInterval = liveInterval
    self.watchesNetwork = watchesNetwork
    self.isDeveloperMode = isDeveloperMode
    self.upload = upload
    self.writeFile = writeFile
    self.readFile = readFile
  }

  deinit {
    networkWatches.withLock { watches in
      for watch in watches.values { watch.cancel() }
    }
  }

  func begin(_ id: UUID, title: String, engine: String, at date: Date = .now) {
    // A call torn down without hanging up (its window closed) is saved now.
    let stale = open.withLock { $0.keys.filter { $0 != id } }
    for other in stale { finish(other, at: date) }
    startedHere.withLock { _ = $0.insert(id) }
    open.withLock { $0[id] = Open(log: VoiceCallLog(id: id, startedAt: date, title: title, engine: engine)) }
    if watchesNetwork { watchNetwork(id) }
    markDirty(id)
  }

  var hasOpenCalls: Bool { !open.withLock { $0.isEmpty } }

  // MARK: Network

  private let networkWatches = Mutex<[UUID: Task<Void, Never>]>([:])

  /// Notes the network the call starts on and every change after, so a call
  /// that goes bad shows whether it was on Wi-Fi, cellular, or moving
  /// between them. Reads the app's one path monitor (`NetworkPathMonitor`).
  private func watchNetwork(_ id: UUID) {
    let updates = NetworkPathMonitor.shared.updates()
    let watch = Task { [weak self] in
      var last: String?
      for await snapshot in updates {
        let text = Self.describe(snapshot)
        guard text != last else { continue }
        last = text
        self?.note(id, .audio, "Network: \(text)")
      }
    }
    networkWatches.withLock { $0[id]?.cancel(); $0[id] = watch }
  }

  private func stopWatchingNetwork(_ id: UUID) {
    networkWatches.withLock { $0.removeValue(forKey: id)?.cancel() }
  }

  static func describe(_ path: NetworkPathMonitor.Snapshot) -> String {
    guard path.status == .satisfied else {
      return path.status == .requiresConnection ? "waiting for a connection" : "no connection"
    }
    let kind = switch path.interfaces.first?.type {
    case "wifi": "Wi-Fi"
    case "cellular": "cellular"
    case "wiredEthernet": "wired"
    default: "other"
    }
    var parts = [kind]
    if path.routeSignature.count > 1 { parts.append("VPN") }
    if path.isExpensive { parts.append("expensive") }
    if path.isConstrained { parts.append("Low Data Mode") }
    return parts.joined(separator: " · ")
  }

  /// Creates or updates a span: a new ID starts at `at`; `end` closes it there.
  func span(
    _ id: UUID, track: VoiceCallLog.Track, spanID: String,
    label: String? = nil, detail: String? = nil, end: Bool = false, failed: Bool = false, at date: Date = .now
  ) {
    open.withLock { calls in
      calls[id]?.span(track: track, spanID: spanID, label: label, detail: detail, end: end, failed: failed, at: date)
    }
    markDirty(id)
  }

  /// Closes the voice agent's open utterance (its done may carry no ID).
  func endVoice(_ id: UUID, label: String?, at date: Date = .now) {
    guard let spanID = open.withLock({ $0[id]?.openVoiceSpan }) else { return }
    span(id, track: .voice, spanID: spanID, label: label, end: true, at: date)
  }

  func note(_ id: UUID, _ kind: VoiceCallLog.Note.Kind, _ text: String, at date: Date = .now) {
    open.withLock { calls in
      calls[id]?.note(kind, text, at: date)
    }
    markDirty(id)
  }

  /// A note for whichever call is open (there is at most one), from code that
  /// doesn't know its ID, like the audio engine.
  func noteCurrent(_ kind: VoiceCallLog.Note.Kind, _ text: String, at date: Date = .now) {
    guard let id = open.withLock({ $0.keys.first }) else { return }
    note(id, kind, text, at: date)
  }

  func setTitle(_ id: UUID, _ title: String) {
    open.withLock { $0[id]?.log.title = title }
    markDirty(id)
  }

  func setEngine(_ id: UUID, _ engine: String) {
    open.withLock { $0[id]?.log.engine = engine }
    markDirty(id)
  }

  /// Non-destructive snapshot of an in-progress (or recently finished) call log,
  /// trimmed to the recent window and redacted for safe session attachment.
  func snapshot(_ id: UUID, at date: Date = .now, window: TimeInterval = 600) -> VoiceCallLog? {
    let raw = open.withLock({ $0[id]?.log }) ?? finished.withLock({ $0[id] }) ?? load(id)
    return raw?.trimmed(at: date, window: window).redacted()
  }

  /// Closes everything still open and saves the call. Hang-up only closes
  /// it here; encoding, writing and retention run on `liveQueue`, off the
  /// main actor, and its in-progress copy goes only once it's saved.
  func finish(_ id: UUID, at date: Date = .now) {
    stopWatchingNetwork(id)
    let removed = open.withLock { $0.removeValue(forKey: id)?.log }
    throttles.withLock { _ = $0.removeValue(forKey: id) }
    guard var log = removed else { return removeLive(id) }
    let t = date.timeIntervalSince(log.startedAt)
    log.endedAt = date
    for index in log.spans.indices where log.spans[index].end == nil {
      log.spans[index].end = max(t, log.spans[index].start)
    }
    guard !log.spans.isEmpty || !log.notes.isEmpty else { return removeLive(id) }
    finished.withLock { $0[id] = log }
    liveQueue.async { [self] in
      // Gone if it was deleted before its turn.
      if let log = finished.withLock({ $0[id] }) {
        // A save that fails (locked phone) keeps the in-progress copy for
        // the next launch to recover.
        if save(log), let url = liveURL(id) { Self.removeFile(url) }
      } else if let url = liveURL(id) {
        Self.removeFile(url)
      }
      finished.withLock { _ = $0.removeValue(forKey: id) }
    }
    if directory != nil, isDeveloperMode() {
      let upload = upload
      Task.detached(priority: .utility) { _ = await upload(log) }
    }
  }

  // MARK: In-progress copy

  /// A call's log is also kept in `InProgress/` while it runs, so an app
  /// update or crash mid-call doesn't lose it. Hang-up deletes it.
  private var liveDirectory: URL? { directory?.appending(path: "InProgress", directoryHint: .isDirectory) }

  private func liveURL(_ id: UUID) -> URL? { liveDirectory?.appending(path: "\(id.uuidString).json") }

  private func savedURL(_ id: UUID) -> URL? { directory?.appending(path: "\(id.uuidString).json") }

  /// Writes the open call's log at most every `liveInterval` seconds; a
  /// change inside the window schedules one trailing write.
  private func markDirty(_ id: UUID, at now: Date = .now) {
    guard directory != nil else { return }
    enum Action { case now, later(TimeInterval), skip }
    let action = throttles.withLock { states -> Action in
      var state = states[id] ?? Throttle()
      defer { states[id] = state }
      if state.pending { return .skip }
      let wait = state.lastWrite.map { liveInterval - now.timeIntervalSince($0) } ?? 0
      if wait <= 0 {
        state.lastWrite = now
        return .now
      }
      state.pending = true
      return .later(wait)
    }
    switch action {
    case .skip: break
    case .now: liveQueue.async { [self] in writeLive(id) }
    case .later(let wait):
      liveQueue.asyncAfter(deadline: .now() + wait) { [self] in
        throttles.withLock {
          $0[id]?.pending = false
          $0[id]?.lastWrite = .now
        }
        writeLive(id)
      }
    }
  }

  /// Runs on `liveQueue`, reading the log at write time: after a hang-up it
  /// finds nothing and writes nothing.
  private func writeLive(_ id: UUID) {
    guard let url = liveURL(id), let directory = liveDirectory,
          let log = open.withLock({ $0[id]?.log }) else { return }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try writeFile(encoder.encode(log), url)
    } catch {
      AppLog.voice.error("Couldn’t save the in-progress call log (\(OpenCodeClient.logDescription(error)))")
    }
  }

  private static func removeFile(_ url: URL) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    do { try FileManager.default.removeItem(at: url) } catch {
      AppLog.voice.error("Couldn’t delete a call log file (\(OpenCodeClient.logDescription(error)))")
    }
  }

  /// Writes every open call now (the app is going to the background) and
  /// returns once they're on disk.
  func persistOpenCalls() async {
    guard directory != nil else { return }
    let ids = open.withLock { Array($0.keys) }
    guard !ids.isEmpty else { return }
    throttles.withLock { states in
      for id in ids { states[id, default: Throttle()].lastWrite = .now }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      liveQueue.async { [self] in
        for id in ids { writeLive(id) }
        continuation.resume()
      }
    }
  }

  /// Blocks until queued live writes are done.
  func waitForLiveWrites() {
    liveQueue.sync {}
  }

  private func removeLive(_ id: UUID) {
    guard let url = liveURL(id) else { return }
    liveQueue.async { Self.removeFile(url) }
  }

  /// At launch, once: saves each call log a previous run left in progress as
  /// interrupted, and uploads it once when Developer Mode is on. Returns the
  /// recovered logs.
  @discardableResult
  func recoverInterrupted() async -> [VoiceCallLog] {
    let first = recoveryRan.withLock { ran in
      defer { ran = true }
      return !ran
    }
    guard first, directory != nil else { return [] }
    let recovered = await withCheckedContinuation { (continuation: CheckedContinuation<[VoiceCallLog], Never>) in
      liveQueue.async { [self] in continuation.resume(returning: claimInterrupted()) }
    }
    guard !recovered.isEmpty else { return [] }
    var uploaded = 0
    if isDeveloperMode() {
      for log in recovered where await upload(log) { uploaded += 1 }
    }
    AppLog.voice.notice("Recovered \(recovered.count) interrupted call logs, uploaded \(uploaded)")
    return recovered
  }

  /// Runs on `liveQueue`. Leaves alone any call begun in this process, and
  /// keeps a file it couldn't read (the phone is locked) or save for the
  /// next launch.
  private func claimInterrupted() -> [VoiceCallLog] {
    guard let liveDirectory,
          let files = try? FileManager.default.contentsOfDirectory(at: liveDirectory, includingPropertiesForKeys: nil)
    else { return [] }
    let candidates = files.filter { $0.pathExtension == "json" }
    guard !candidates.isEmpty else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var recovered: [VoiceCallLog] = []
    var kept = 0
    for file in candidates {
      guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else {
        Self.removeFile(file)
        continue
      }
      if startedHere.withLock({ $0.contains(id) }) { continue }
      if let saved = savedURL(id), FileManager.default.fileExists(atPath: saved.path) {
        Self.removeFile(file)
        continue
      }
      let data: Data
      do {
        data = try readFile(file)
      } catch {
        if Self.isProtectedData(error) {
          kept += 1
        } else {
          AppLog.voice.error("Couldn’t read an in-progress call log (\(OpenCodeClient.logDescription(error)))")
          Self.removeFile(file)
        }
        continue
      }
      guard var log = try? decoder.decode(VoiceCallLog.self, from: data), log.id == id,
            !log.spans.isEmpty || !log.notes.isEmpty else {
        Self.removeFile(file)
        continue
      }
      let last = log.duration
      log.endedAt = log.startedAt.addingTimeInterval(last)
      for index in log.spans.indices where log.spans[index].end == nil {
        log.spans[index].end = max(last, log.spans[index].start)
      }
      log.notes.append(.init(
        id: (log.notes.map(\.id).max() ?? -1) + 1, t: last, kind: .marker,
        text: "⚠︎ Call interrupted: the app quit before hang-up"
      ))
      guard save(log) else {
        kept += 1
        continue
      }
      Self.removeFile(file)
      recovered.append(log)
    }
    if kept > 0 { AppLog.voice.notice("Kept \(kept) in-progress call logs for the next launch") }
    return recovered
  }

  /// A read refused because the file is protected while the phone is locked.
  static func isProtectedData(_ error: any Error) -> Bool {
    let error = error as NSError
    let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
    for candidate in [error, underlying].compactMap({ $0 }) {
      if candidate.domain == NSCocoaErrorDomain, candidate.code == NSFileReadNoPermissionError { return true }
      if candidate.domain == NSPOSIXErrorDomain, candidate.code == Int(EPERM) || candidate.code == Int(EACCES) { return true }
    }
    return false
  }

  // MARK: Storage

  @discardableResult
  private func save(_ log: VoiceCallLog) -> Bool {
    guard let directory, let url = savedURL(log.id) else { return false }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try writeFile(encoder.encode(log), url)
    } catch {
      AppLog.voice.error("Couldn’t save a call log (\(OpenCodeClient.logDescription(error)))")
      return false
    }
    pruneOldest(in: directory)
    return true
  }

  /// When there are more than `keep`, deletes the oldest by start, decoding
  /// only each log's start, never its spans and notes. A file it can't read
  /// is left alone. Runs on `liveQueue`.
  private func pruneOldest(in directory: URL) {
    let files = savedFiles(in: directory)
    guard files.count > Self.keep else { return }
    struct Header: Decodable { var startedAt: Date }
    let decoder = Self.decoder
    let dated = files.compactMap { file -> (URL, Date)? in
      guard let data = try? readFile(file), let header = try? decoder.decode(Header.self, from: data) else { return nil }
      return (file, header.startedAt)
    }
    for (file, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.keep) { Self.removeFile(file) }
  }

  private func savedFiles(in directory: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.pathExtension == "json" }
  }

  private static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  /// Newest first, hung-up calls still being saved included. Reads and
  /// decodes every saved log: call it off the main actor
  /// (`VoiceCallLogClient.savedLogs()`).
  func list() -> [VoiceCallLog] {
    let pending = finished.withLock { Array($0.values) }
    let decoder = Self.decoder
    let saved = directory.map(savedFiles) ?? []
    var logs = pending
    for file in saved {
      guard let log = (try? readFile(file)).flatMap({ try? decoder.decode(VoiceCallLog.self, from: $0) }),
            !pending.contains(where: { $0.id == log.id }) else { continue }
      logs.append(log)
    }
    return logs.sorted { $0.startedAt > $1.startedAt }
  }

  /// One saved log, read alone.
  private func load(_ id: UUID) -> VoiceCallLog? {
    guard let url = savedURL(id), let data = try? readFile(url) else { return nil }
    return try? Self.decoder.decode(VoiceCallLog.self, from: data)
  }

  func delete(_ id: UUID) {
    _ = finished.withLock { $0.removeValue(forKey: id) }
    guard let url = savedURL(id) else { return }
    Self.removeFile(url)
  }

  /// Deletes every saved log by its file name, reading none of them.
  func deleteAll() {
    finished.withLock { $0.removeAll() }
    guard let directory else { return }
    for file in savedFiles(in: directory) { Self.removeFile(file) }
  }
}

nonisolated struct VoiceCallLogClient: Sendable {
  var recorder: VoiceCallLogRecorder?

  func noteCurrent(_ kind: VoiceCallLog.Note.Kind, _ text: String, at date: Date = .now) {
    recorder?.noteCurrent(kind, text, at: date)
  }

  func list() -> [VoiceCallLog] {
    recorder?.list() ?? []
  }

  /// `list()`, read and decoded off the main actor.
  func savedLogs() async -> [VoiceCallLog] {
    guard let recorder else { return [] }
    return await Task.detached(priority: .userInitiated) { recorder.list() }.value
  }

  func finish(_ id: UUID) {
    recorder?.finish(id)
  }

  /// Saves the open call's log before the app is suspended, under a
  /// background task so the write completes.
  func persistOpenCalls() async {
    guard let recorder, recorder.hasOpenCalls else { return }
    @Dependency(\.backgroundTask) var backgroundTask
    let end = await backgroundTask.begin("Save call log")
    await recorder.persistOpenCalls()
    end()
  }

  func recoverInterrupted() async {
    await recorder?.recoverInterrupted()
  }

  func delete(_ id: UUID) {
    recorder?.delete(id)
  }

  func deleteAll() {
    recorder?.deleteAll()
  }
}

nonisolated extension VoiceCallLogClient: DependencyKey {
  static let liveValue = Self(recorder: .shared)
  static let testValue = Self(recorder: nil)
}

nonisolated extension DependencyValues {
  var voiceCallLog: VoiceCallLogClient {
    get { self[VoiceCallLogClient.self] }
    set { self[VoiceCallLogClient.self] = newValue }
  }
}
