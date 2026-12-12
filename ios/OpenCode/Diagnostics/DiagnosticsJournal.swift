import Foundation
import os

/// Debug and TestFlight builds: diagnostics record by default and problem
/// reports are available. App Store builds are unchanged: the `APP_STORE`
/// build never counts as TestFlight, since App Review's install carries a
/// sandbox receipt too.
nonisolated enum InternalBuild {
#if DEBUG
  static let isDebug = true
#else
  static let isDebug = false
#endif
#if APP_STORE
  static let isTestFlight = false
#else
  /// Synchronous, unlike StoreKit's `AppTransaction`, so launch can decide.
  static let isTestFlight = detect(isDebug: false, receiptURL: Bundle.main.appStoreReceiptURL)
#endif
  static let isEnabled = isDebug || isTestFlight

  /// TestFlight installs carry a sandbox receipt; the App Store's is `receipt`.
  static func detect(isDebug: Bool, receiptURL: URL?) -> Bool {
    isDebug || receiptURL?.lastPathComponent == "sandboxReceipt"
  }
}

/// The diagnostics timeline on disk: an append-only JSON-lines file per run
/// that rotates into one older segment, so a run keeps at most two segments.
/// Events are written in batches, at most `writeInterval` apart, and at once
/// when the app backgrounds or something reads the segments, so the tail
/// survives a crash or a kill to within that window. At launch the previous
/// run's segments are set aside on the journal's queue, and a mark written on
/// activation and cleared on backgrounding tells whether that run ended while
/// it was in the foreground.
nonisolated final class DiagnosticsJournal: @unchecked Sendable {
  nonisolated struct PreviousRun: Equatable, Sendable {
    /// The run ended in the foreground without backgrounding first: a crash,
    /// a watchdog kill, or a debugger stop.
    var endedUnexpectedly: Bool
  }

  let directory: URL
  let segmentBytes: Int
  /// "version (build)", written into the foreground marker.
  let build: String
  /// How long an event waits for the write that carries it.
  static let writeInterval: TimeInterval = 0.25
  /// A batch this large is written at once, whatever the interval.
  static let batchBytes = 64 * 1_024
  private let queue = DispatchQueue(label: "opencode.diagnostics.journal")
  /// Confined to `queue`.
  private var handle: FileHandle?
  private var bytes = 0
  private var isRecording = false
  /// Lines waiting for the next write, confined to `queue`.
  private var pending = Data()
  /// A write is already scheduled on `queue`.
  private var writeScheduled = false
  private var observers: [NSObjectProtocol] = []
#if DEBUG
  /// Batches written to disk, for tests: events are batched, not one per write.
  private var batches = 0
#endif

  private var current: URL { directory.appending(component: "current.jsonl") }
  private var older: URL { directory.appending(component: "current.1.jsonl") }
  private var previous: [URL] {
    [directory.appending(component: "previous.1.jsonl"), directory.appending(component: "previous.jsonl")]
  }
  private var marker: URL { directory.appending(component: "foreground") }

  init(directory: URL, segmentBytes: Int = 768 * 1_024, build: String = DiagnosticsJournal.currentBuild) {
    self.directory = directory
    self.segmentBytes = segmentBytes
    self.build = build
  }

  static let currentBuild: String = {
    let info = Bundle.main.infoDictionary ?? [:]
    return "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
  }()

  deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
    try? handle?.close()
  }

  /// Application Support/OpenCode/Diagnostics, following the app's
  /// foreground state for the unclean-exit marker.
  static func live() -> DiagnosticsJournal {
    let journal = DiagnosticsJournal(
      directory: .applicationSupportDirectory
        .appending(component: "OpenCode", directoryHint: .isDirectory)
        .appending(component: "Diagnostics", directoryHint: .isDirectory)
    )
    journal.followApplicationState()
    return journal
  }

  /// Sets the previous run aside and starts this one. Call once, before appending.
  ///
  /// The marker is a few bytes, read here because launch asks whether the last
  /// run ended unexpectedly; the directory and the last run's files are set
  /// aside on the queue, ahead of every append this run makes.
  @discardableResult
  func open(recording: Bool) -> PreviousRun {
    let manager = FileManager.default
    let markedBuild = (try? Data(contentsOf: marker)).map { String(decoding: $0, as: UTF8.self) }
    let hadEvents = [older, current].contains { manager.fileExists(atPath: $0.path) }
    queue.async { [self] in
      let manager = FileManager.default
      try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
      try? manager.removeItem(at: marker)
      if hadEvents {
        for (source, destination) in zip([older, current], previous) {
          try? manager.removeItem(at: destination)
          try? manager.moveItem(at: source, to: destination)
        }
      }
      isRecording = recording
    }
    return PreviousRun(endedUnexpectedly: markedBuild == build && hadEvents)
  }

  func append(_ event: DiagnosticsEvent) {
    queue.async { [self] in
      isRecording = true
      guard var line = try? Self.encoder.encode(event) else { return }
      line.append(UInt8(ascii: "\n"))
      // A segment never takes a batch it can't hold: what's waiting goes first.
      if pending.count + line.count > segmentBytes { write() }
      pending.append(line)
      if pending.count >= Self.batchBytes {
        write()
      } else if !writeScheduled {
        writeScheduled = true
        queue.asyncAfter(deadline: .now() + Self.writeInterval) { [self] in
          writeScheduled = false
          write()
        }
      }
    }
  }

  /// Writes what's waiting, rotating first if the segment has no room. Runs on
  /// `queue`.
  private func write() {
    guard !pending.isEmpty else { return }
    let batch = pending
    pending = Data()
    if bytes + batch.count > segmentBytes, handle != nil { rotate() }
    guard let handle = handle ?? openCurrent() else { return }
    do {
      try handle.write(contentsOf: batch)
      bytes += batch.count
#if DEBUG
      batches += 1
#endif
    } catch {
      try? handle.close()
      self.handle = nil
    }
  }

  /// Forgets this run and the previous one.
  func clear() {
    queue.async { [self] in
      try? handle?.close()
      handle = nil
      bytes = 0
      pending = Data()
      isRecording = false
      for url in [current, older] + previous { try? FileManager.default.removeItem(at: url) }
    }
  }

  /// Rewrites every segment without voice excerpts: Include Transcripts was turned off.
  func removeExcerpts() {
    queue.async { [self] in
      write()
      try? handle?.close()
      handle = nil
      for url in [older, current] + previous {
        let events = Self.events(in: url)
        guard events.contains(where: { $0.excerpt != nil }) else { continue }
        var data = Data()
        for var event in events {
          event.excerpt = nil
          guard let line = try? Self.encoder.encode(event) else { continue }
          data.append(line)
          data.append(UInt8(ascii: "\n"))
        }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      }
      bytes = 0
    }
  }

  /// The previous run's events, oldest first. Reads up to two segments, so
  /// call it when building a report, not at launch.
  func previousRunEvents() -> [DiagnosticsEvent] {
    queue.sync { previous.flatMap(Self.events(in:)) }
  }

  /// This run's events as written, oldest first.
  func currentRunEvents() -> [DiagnosticsEvent] {
    queue.sync {
      write()
      try? handle?.synchronize()
      return [older, current].flatMap(Self.events(in:))
    }
  }

  /// Writes what's waiting; tests and teardown use it.
  func flush() {
    queue.sync { write() }
  }

#if DEBUG
  /// Batches written to disk, for tests: events are batched, not one per write.
  var writeBatches: Int { queue.sync { batches } }
#endif

  func markForeground() {
    queue.async { [self] in
      guard isRecording else { return }
      FileManager.default.createFile(atPath: marker.path, contents: Data(build.utf8))
    }
  }

  /// `waits` only at termination, where an async removal might never run.
  func markBackground(waits: Bool = false) {
    let leave: @Sendable () -> Void = { [self] in
      // The next event may never come: what's waiting goes now.
      write()
      _ = try? FileManager.default.removeItem(at: marker)
    }
    if waits { queue.sync(execute: leave) } else { queue.async(execute: leave) }
  }

  private func followApplicationState() {
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: .init("UIApplicationDidBecomeActiveNotification"), object: nil, queue: nil) { [weak self] _ in
      self?.markForeground()
    })
    observers.append(center.addObserver(forName: .init("UIApplicationDidEnterBackgroundNotification"), object: nil, queue: nil) { [weak self] _ in
      self?.markBackground()
    })
    observers.append(center.addObserver(forName: .init("UIApplicationWillTerminateNotification"), object: nil, queue: nil) { [weak self] _ in
      self?.markBackground(waits: true)
    })
  }

  private func rotate() {
    try? handle?.close()
    handle = nil
    bytes = 0
    try? FileManager.default.removeItem(at: older)
    try? FileManager.default.moveItem(at: current, to: older)
  }

  private func openCurrent() -> FileHandle? {
    let manager = FileManager.default
    try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
    if !manager.fileExists(atPath: current.path) {
      // Readable in the background, where a voice call keeps recording.
      manager.createFile(atPath: current.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
    guard let opened = try? FileHandle(forWritingTo: current) else { return nil }
    bytes = Int((try? opened.seekToEnd()) ?? 0)
    handle = opened
    return opened
  }

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()

  private static func events(in url: URL) -> [DiagnosticsEvent] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    // A torn last line from a crash is skipped, not fatal.
    return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(DiagnosticsEvent.self, from: Data($0)) }
  }
}
