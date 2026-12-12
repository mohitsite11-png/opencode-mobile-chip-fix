import ComposableArchitecture
import Dependencies
import Foundation
import Sharing
import Synchronization
import UIKit

nonisolated struct CachedHomeSnapshot: Codable, Equatable, Sendable {
  var serverID: String
  var snapshot: OpenCodeHomeSnapshot
  /// When the snapshot's running state was last known live; nil in caches
  /// written before it was recorded. A cold launch shows that state only
  /// while it is fresh (`HomeFeature.lastKnownActivityLifetime`).
  var capturedAt: Date? = nil
}

nonisolated struct CachedTranscriptSnapshots: Codable, Equatable, Sendable {
  static let currentVersion = 1
  static let maximumBytes = 4_000_000
  static let maximumEntries = 16
  static let maximumAge: TimeInterval = 14 * 24 * 60 * 60

  struct Priority: Codable, Equatable, Comparable, Sendable {
    var needsInput = false
    var isWorking = false
    var isPinned = false
    var isUnread = false

    var rank: Int {
      (needsInput ? 8 : 0) | (isWorking ? 4 : 0) | (isPinned ? 2 : 0) | (isUnread ? 1 : 0)
    }

    var nonEmpty: Self? { rank == 0 ? nil : self }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
  }

  struct Entry: Codable, Equatable, Sendable {
    var serverID: String
    var sessionID: String
    var updatedAt: Date
    var items: [OpenCodeTranscriptItem]
    var lastAccessedAt: Date? = nil
    var priority: Priority? = nil

    var recencyDate: Date { lastAccessedAt ?? updatedAt }
    var effectivePriority: Priority { priority ?? Priority() }
  }

  var version = Self.currentVersion
  var entries: [Entry] = []

  mutating func upsertEntries(
    for serverID: String,
    with updates: [Entry],
    validUpdatedAt: [String: Date]? = nil,
    priorities: [String: Priority] = [:],
    now: Date? = nil
  ) {
    guard version == Self.currentVersion else {
      self = Self()
      return upsertEntries(for: serverID, with: updates, validUpdatedAt: validUpdatedAt, priorities: priorities, now: now)
    }
    for var entry in updates where entry.serverID == serverID {
      entry.priority = (priorities[entry.sessionID] ?? entry.priority)?.nonEmpty
      if let index = entries.firstIndex(where: { $0.serverID == serverID && $0.sessionID == entry.sessionID }) {
        entry.lastAccessedAt = entry.lastAccessedAt ?? entries[index].lastAccessedAt
        entries[index] = entry
      } else {
        entries.append(entry)
      }
    }
    if let validUpdatedAt {
      entries.removeAll { entry in
        entry.serverID == serverID && (validUpdatedAt[entry.sessionID].map { $0 < entry.updatedAt } ?? true)
      }
    }
    for index in entries.indices where entries[index].serverID == serverID {
      if let priority = priorities[entries[index].sessionID] {
        entries[index].priority = priority.nonEmpty
      }
    }
    evict(now: now)
  }

  mutating func replaceEntries(for serverID: String, with replacements: [Entry], now: Date? = nil) {
    guard version == Self.currentVersion else {
      self = Self()
      return replaceEntries(for: serverID, with: replacements, now: now)
    }
    entries.removeAll { $0.serverID == serverID }
    upsertEntries(for: serverID, with: replacements, now: now)
  }

  mutating func touch(serverID: String, sessionID: String, priority: Priority? = nil, at now: Date) {
    guard version == Self.currentVersion,
          let index = entries.firstIndex(where: { $0.serverID == serverID && $0.sessionID == sessionID })
    else { return }
    entries[index].lastAccessedAt = now
    if let priority { entries[index].priority = priority.nonEmpty }
    evict(now: now)
  }

  mutating func evict(now: Date? = nil) {
    if let cutoff = Self.cutoffDate(now: now) {
      entries.removeAll { $0.recencyDate < cutoff }
    }
    entries.sort(by: Self.precedes)
    if entries.count > Self.maximumEntries {
      entries.removeSubrange(Self.maximumEntries...)
    }
  }

  private static func cutoffDate(now: Date?) -> Date? {
    guard let now, now > Date(timeIntervalSince1970: 0) else { return nil }
    return now.addingTimeInterval(-maximumAge)
  }

  private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
    if lhs.effectivePriority != rhs.effectivePriority {
      return lhs.effectivePriority > rhs.effectivePriority
    }
    if lhs.recencyDate != rhs.recencyDate { return lhs.recencyDate > rhs.recencyDate }
    return lhs.updatedAt > rhs.updatedAt
  }

  /// Encodes each entry once and splices the retained ones into the empty
  /// envelope's `entries` array, so a multi-megabyte snapshot is never
  /// re-encoded while enforcing the on-disk cap.
  func encodedForPersistence() -> Data? {
    let encoder = JSONEncoder()
    guard let empty = try? encoder.encode(Self(version: version, entries: [])),
          let emptyEntries = empty.range(of: Data(#""entries":[]"#.utf8))
    else { return nil }
    var bytes = empty.count
    var retained: [Data] = []
    for entry in entries.prefix(Self.maximumEntries) {
      guard let encodedEntry = try? encoder.encode(entry) else { continue }
      let separator = retained.isEmpty ? 0 : 1
      guard bytes + encodedEntry.count + separator <= Self.maximumBytes else { break }
      retained.append(encodedEntry)
      bytes += encodedEntry.count + separator
    }
    // Entries go just before the closing bracket of `"entries":[]`.
    let insertion = emptyEntries.upperBound - 1
    var envelope = Data(capacity: bytes)
    envelope.append(empty[..<insertion])
    for (index, entry) in retained.enumerated() {
      if index > 0 { envelope.append(UInt8(ascii: ",")) }
      envelope.append(entry)
    }
    envelope.append(empty[insertion...])
    return envelope
  }

  mutating func removeEntry(serverID: String, sessionID: String) {
    entries.removeAll { $0.serverID == serverID && $0.sessionID == sessionID }
  }

  mutating func removeEntries(forServer serverID: String) {
    entries.removeAll { $0.serverID == serverID }
  }

  func validItems(
    serverID: String,
    sessions: [OpenCodeSession],
    now: Date? = nil
  ) -> [String: [OpenCodeTranscriptItem]] {
    guard version == Self.currentVersion else { return [:] }
    let cutoff = Self.cutoffDate(now: now)
    let updated = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.updatedAt) })
    return Dictionary(
      entries.compactMap { entry in
        guard entry.serverID == serverID,
              let sessionUpdatedAt = updated[entry.sessionID],
              sessionUpdatedAt >= entry.updatedAt,
              cutoff.map({ entry.recencyDate >= $0 }) ?? true
        else { return nil }
        return (entry.sessionID, entry.items)
      },
      uniquingKeysWith: { first, _ in first }
    )
  }

  func validItems(
    serverID: String,
    session: OpenCodeSession,
    now: Date? = nil
  ) -> [OpenCodeTranscriptItem]? {
    validItems(serverID: serverID, sessions: [session], now: now)[session.id]
  }
}

extension SharedKey where Self == ProtectedTranscriptCacheKey.Default {
  static var cachedTranscriptSnapshots: Self {
    Self[ProtectedTranscriptCacheKey(), default: CachedTranscriptSnapshots()]
  }
}

nonisolated struct ProtectedTranscriptCacheKey: SharedKey {
  private let persistence: TranscriptCachePersistence

  init() {
    @Dependency(\.transcriptCachePersistence) var transcriptCachePersistence
    persistence = transcriptCachePersistence
  }

  var id: String { persistence.identity }

  func load(
    context: LoadContext<CachedTranscriptSnapshots>,
    continuation: LoadContinuation<CachedTranscriptSnapshots>
  ) {
    #if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_RESET_TRANSCRIPT_CACHE"] == "1" {
      persistence.remove()
    }
    #endif
    continuation.resume(with: persistence.load(), context: context)
  }

  func subscribe(
    context _: LoadContext<CachedTranscriptSnapshots>,
    subscriber _: SharedSubscriber<CachedTranscriptSnapshots>
  ) -> SharedSubscription {
    SharedSubscription {}
  }

  func save(
    _ value: CachedTranscriptSnapshots,
    context _: SaveContext,
    continuation: SaveContinuation
  ) {
    persistence.schedule(value)
    continuation.resume()
  }
}

@DependencyClient
nonisolated struct TranscriptCachePersistence: Sendable {
  var identity: String
  var load: @Sendable () -> CachedTranscriptSnapshots? = { nil }
  /// Reads and decodes the file off the main thread for the next `load`
  /// (`OpenCodeApp.init`, while UIKit connects the scene).
  var prefetch: @Sendable () -> Void = {}
  var schedule: @Sendable (_ snapshot: CachedTranscriptSnapshots) -> Void
  var flush: @Sendable () async -> Void
  var remove: @Sendable () -> Void
}

nonisolated extension TranscriptCachePersistence: DependencyKey, TestDependencyKey {
  static let liveValue = make(storage: .live(
    .applicationSupportDirectory
      .appending(component: "OpenCode", directoryHint: .isDirectory)
      .appending(component: "transcript-snapshots.json")
  ))
  static var testValue: Self {
    #if DEBUG
    ProcessInfo.processInfo.environment["OPENCODE_LAB_MARKS_URL"] == nil
      ? make(storage: .inMemory())
      : liveValue
    #else
    make(storage: .inMemory())
    #endif
  }

  static func make(storage: ProtectedFileStorage, notifications: NotificationCenter = .default) -> Self {
    let writer = TranscriptCacheWriter(storage: storage, notifications: notifications)
    let prefetched = TranscriptCachePrefetch()
    let read: @Sendable () -> CachedTranscriptSnapshots? = {
      storage.data().flatMap { try? JSONDecoder().decode(CachedTranscriptSnapshots.self, from: $0) }
    }
    return Self(
      identity: storage.identity,
      load: { prefetched.take() ?? read() },
      prefetch: { prefetched.start(read) },
      schedule: { snapshot in
        prefetched.discard()
        writer.schedule(snapshot)
      },
      flush: { writer.flush() },
      remove: {
        prefetched.discard()
        storage.remove()
      }
    )
  }
}

/// One early read of the transcript cache, taken by the first `load`. A write
/// or removal first discards it, and a read that found nothing (a missing or
/// still-protected file) isn't used, so `load` reads the file itself then:
/// a prefetch never hands the store an older or emptier cache than a direct
/// read would (the cold-storage invariant in docs/performance.md).
nonisolated private final class TranscriptCachePrefetch: Sendable {
  private struct State {
    var started = false
    var spent = false
    var value: CachedTranscriptSnapshots?
  }

  private let state = Mutex(State())
  private let done = DispatchGroup()

  func start(_ read: @escaping @Sendable () -> CachedTranscriptSnapshots?) {
    let begins = state.withLock { state -> Bool in
      guard !state.started, !state.spent else { return false }
      state.started = true
      return true
    }
    guard begins else { return }
    done.enter()
    // The main thread may wait for it in `take`.
    DispatchQueue.global(qos: .userInteractive).async {
      let value = read()
      self.state.withLock { state in
        if !state.spent { state.value = value }
      }
      self.done.leave()
    }
  }

  func take() -> CachedTranscriptSnapshots? {
    let waits = state.withLock { state -> Bool in
      defer { if !state.started { state.spent = true } }
      return state.started && !state.spent
    }
    guard waits else { return nil }
    done.wait()
    return state.withLock { state in
      defer {
        state.spent = true
        state.value = nil
      }
      return state.value
    }
  }

  func discard() {
    state.withLock { state in
      state.spent = true
      state.value = nil
    }
  }
}

nonisolated extension DependencyValues {
  var transcriptCachePersistence: TranscriptCachePersistence {
    get { self[TranscriptCachePersistence.self] }
    set { self[TranscriptCachePersistence.self] = newValue }
  }
}

/// Writes the transcript cache at most every 500 ms. The file is
/// `.completeFileProtection`, so while the phone is locked a write fails:
/// later snapshots then only replace the pending one, encoding nothing,
/// until protected data is available again or the app becomes active.
nonisolated private final class TranscriptCacheWriter: @unchecked Sendable {
  private struct State {
    var pending: CachedTranscriptSnapshots?
    var generation = 0
    var task: Task<Void, Never>?
    var blocked = false
    /// Counts protected data coming back (and the app becoming active).
    var unlocks = 0

    /// Supersedes any write still waiting.
    mutating func nextGeneration() -> Int {
      generation += 1
      task?.cancel()
      task = nil
      return generation
    }
  }

  private let storage: ProtectedFileStorage
  private let state = Mutex(State())
  private let notifications: NotificationCenter
  private var observers: [any NSObjectProtocol] = []

  init(storage: ProtectedFileStorage, notifications: NotificationCenter) {
    self.storage = storage
    self.notifications = notifications
    observers = [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification].map { name in
      notifications.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.resume() }
    }
  }

  deinit { observers.forEach(notifications.removeObserver) }

  func schedule(_ snapshot: CachedTranscriptSnapshots) {
    let generation = state.withLock { state -> Int? in
      state.pending = snapshot
      return state.blocked ? nil : state.nextGeneration()
    }
    if let generation { scheduleWrite(generation) }
  }

  private func scheduleWrite(_ generation: Int) {
    let task = Task.detached { [weak self] in
      try? await Task.sleep(for: .milliseconds(500))
      guard !Task.isCancelled else { return }
      self?.writePending(generation: generation)
    }
    state.withLock { state in
      guard state.generation == generation else { task.cancel(); return }
      state.task = task
    }
  }

  /// Protected data is back: the snapshot held while locked writes now.
  private func resume() {
    let generation = state.withLock { state -> Int? in
      state.unlocks += 1
      guard state.blocked else { return nil }
      state.blocked = false
      return state.pending == nil ? nil : state.nextGeneration()
    }
    if let generation { scheduleWrite(generation) }
  }

  func flush() {
    let pending = state.withLock { state -> CachedTranscriptSnapshots? in
      state.task?.cancel()
      state.task = nil
      guard !state.blocked else { return nil }
      defer { state.pending = nil }
      return state.pending
    }
    write(pending)
  }

  private func writePending(generation: Int) {
    let pending = state.withLock { state -> CachedTranscriptSnapshots? in
      guard state.generation == generation, !state.blocked else { return nil }
      state.task = nil
      defer { state.pending = nil }
      return state.pending
    }
    write(pending)
  }

  private func write(_ snapshot: CachedTranscriptSnapshots?) {
    guard let snapshot else { return }
    guard let data = snapshot.encodedForPersistence() else { return storage.remove() }
    let unlocks = state.withLock { $0.unlocks }
    guard !storage.set(data) else { return }
    let retry = state.withLock { state -> Int? in
      if state.pending == nil { state.pending = snapshot }
      // Unlocked while this write was refused: that notification has come
      // and gone, so waiting for it would block until the next one.
      guard state.unlocks == unlocks else { return state.nextGeneration() }
      state.blocked = true
      return nil
    }
    if let retry { scheduleWrite(retry) }
  }
}

nonisolated struct ProtectedFileStorage: Hashable, Sendable {
  let identity: String
  private let url: URL?
  private let memory: Memory?

  static func live(_ url: URL) -> Self { Self(identity: url.path, url: url, memory: nil) }
  static func inMemory(_ memory: Memory = Memory()) -> Self { Self(identity: UUID().uuidString, url: nil, memory: memory) }

  func data() -> Data? {
    if let memory { return memory.value }
    return url.flatMap { try? Data(contentsOf: $0) }
  }

  /// Whether it was written. Fails while the phone is locked.
  @discardableResult
  func set(_ data: Data) -> Bool {
    if let memory { return memory.write(data) }
    guard let url else { return false }
    var directory = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    do {
      try data.write(to: url, options: [.atomic, .completeFileProtection])
    } catch {
      AppLog.app.error("Couldn’t write shared value (\(data.count) bytes): \((error as NSError).domain) \((error as NSError).code)")
      return false
    }
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
    var fileURL = url
    try? fileURL.setResourceValues(values)
    return true
  }

  func remove() {
    if let memory { memory.value = nil; return }
    if let url { try? FileManager.default.removeItem(at: url) }
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
  func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  final class Memory: Sendable {
    private let storage = Mutex<Data?>(nil)
    private let refusing = Mutex(false)
    private let attempts = Mutex(0)
    var value: Data? {
      get { storage.withLock { $0 } }
      set { storage.withLock { $0 = newValue } }
    }
    /// Fails writes, as a locked phone does.
    var refusesWrites: Bool {
      get { refusing.withLock { $0 } }
      set { refusing.withLock { $0 = newValue } }
    }
    var writeAttempts: Int { attempts.withLock { $0 } }
    private let refused = Mutex<(@Sendable () -> Void)?>(nil)
    /// Runs as a write is refused, before the writer hears of it.
    var onRefusal: (@Sendable () -> Void)? {
      get { refused.withLock { $0 } }
      set { refused.withLock { $0 = newValue } }
    }

    fileprivate func write(_ data: Data) -> Bool {
      attempts.withLock { $0 += 1 }
      guard !refusesWrites else {
        onRefusal?()
        return false
      }
      value = data
      return true
    }
  }
}

// swift-sharing persistence keys. `@Shared` replaces the hand-rolled
// UserDefaults clients: state reads stay synchronous, writes persist
// automatically, and tests get isolated in-memory storage for free.
//
// Anything carrying a password uses `.keychain` (see Keychain.swift);
// only non-secret preferences use file storage.

extension SharedKey where Self == KeychainKey<OpenCodeServer?>.Default {
  /// The last successfully connected server, restored on launch.
  static var savedServer: Self {
    Self[.keychain("saved-server"), default: nil]
  }
}

extension SharedKey where Self == KeychainKey<[OpenCodeServer]>.Default {
  /// Every server you've connected to, most recent first, so switching between
  /// a laptop and a tailnet box doesn't mean retyping credentials.
  static var savedServers: Self {
    Self[.keychain("saved-servers"), default: []]
  }
}

extension OpenCodeServer {
  /// Saves this as the last-used server at the top of the list. Unchanged
  /// values are not rewritten, so routine refreshes leave the keychain alone.
  /// An edited address no longer shares an ID with its old saved entry; replace
  /// that entry explicitly after the new connection has loaded.
  /// An entry already saved under the same addresses keeps its address order:
  /// the address that answered this time is `ServerLinkClient`'s, in memory,
  /// so a LAN address that won at home is never saved as the one to try first.
  func remember(replacing original: OpenCodeServer? = nil) {
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    @Shared(.installHistory) var installHistory
    // What's on disk first: an edit's `original` came from Home, whose copy
    // may be at the address in use.
    let existing = savedServers.first { $0.persistenceID == persistenceID }
      ?? savedServer.flatMap { $0.persistenceID == persistenceID ? $0 : nil }
      ?? original.flatMap { $0.persistenceID == persistenceID ? $0 : nil }
    let entry = keepingAddressOrder(of: existing)
    if installHistory != .paired { $installHistory.withLock { $0 = .paired } }
    if savedServer != entry { $savedServer.withLock { $0 = entry } }
    guard savedServers.first != entry || original != nil else { return }
    $savedServers.withLock { servers in
      servers.removeAll { entry.supersedes($0) || $0.persistenceID == original?.persistenceID }
      servers.insert(entry, at: 0)
    }
  }

  /// Renames the saved entries for this server in place: a name is this
  /// iPhone's own label, so it never needs a reconnect or reorders the list.
  func rememberName() {
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    if savedServer?.persistenceID == persistenceID, savedServer?.name != name {
      $savedServer.withLock { $0?.name = name }
    }
    guard savedServers.contains(where: { $0.persistenceID == persistenceID && $0.name != name }) else { return }
    $savedServers.withLock { servers in
      for index in servers.indices where servers[index].persistenceID == persistenceID {
        servers[index].name = name
      }
    }
  }
}

extension SharedKey where Self == AppStorageKey<Date?> {
  /// When the app last went to the background, cleared once it's back. A
  /// long enough gap opens a new session (`HomeFeature.newSessionAfterAway`),
  /// even when the system ended the app meanwhile.
  static var appLeftAt: Self {
    .appStorage("app-left-at")
  }
}

extension SharedKey where Self == AppStorageKey<String>.Default {
  /// Send Feedback's install ID: a random UUID made the first time feedback
  /// is sent with an email, so the team sees one install's reports together.
  /// Never a hardware or advertising ID.
  static var feedbackInstallID: Self {
    Self[.appStorage("feedback-install-id"), default: ""]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Whether an iPad-wide window shows the sessions sidebar. On by default.
  static var sidebarShown: Self {
    Self[.appStorage("sidebar-shown"), default: true]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Whether the Return key sends the message (`true`) or inserts a
  /// new line (`false`, default). On a hardware keyboard, Command-Return always sends
  /// and Shift-Return always inserts a new line.
  nonisolated static var returnKeySends: Self {
    Self[.appStorage("return-key-sends"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// The file viewer's Wrap Lines choice, kept across files and launches.
  /// Off by default.
  static var fileViewerWrapsLines: Self {
    Self[.appStorage("file-viewer-wraps-lines"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Gates experimental Voice Mode inside Settings → Experimental. Off by default.
  static var voiceModeEnabled: Self {
    Self[.appStorage("voice-mode-enabled"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Developer Mode: upload voice calls and traces to the log server. Off by
  /// default. Keeps the key the voice-only switch used.
  nonisolated static var developerMode: Self {
#if APP_STORE
    // A key nothing in the App Store build sets: a switch a TestFlight
    // install left on stays off.
    Self[.appStorage("app-store-developer-mode"), default: false]
#else
    Self[.appStorage("voice-call-uploads"), default: false]
#endif
  }

  /// Developer Mode's Motion Watch: watches transcript and drawer motion
  /// while moving and records jumps with 2 s of surrounding frames. Off by
  /// default; ignored outside Debug and TestFlight with Developer Mode on.
  nonisolated static var motionWatch: Self {
    Self[.appStorage("developer-motion-watch"), default: false]
  }

  /// Touch Probe: records each touch on the session screen (views under the
  /// finger, gesture recognizer states, transcript movement) into the
  /// diagnostics timeline. Off by default; ignored outside Debug and TestFlight.
  nonisolated static var touchProbe: Self {
    Self[.appStorage("diagnostics-touch-probe"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Demo Mode: voice calls play as media so a Mac recording the phone over
  /// USB captures them. Off by default.
  nonisolated static var voiceDemoMode: Self {
    Self[.appStorage("voice-demo-mode"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Raise to Talk: raising the phone to your ear on a session starts a call
  /// that plays from the earpiece. Off by default.
  static var raiseToTalk: Self {
    Self[.appStorage("raise-to-talk"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<NewSessionStart>.Default {
  /// Settings › Sessions › Start In. Defaults to the server's default
  /// directory, as on Rune desktop.
  static var newSessionStart: Self {
    Self[.appStorage("new-session-start"), default: .defaultDirectory]
  }
}

extension SharedKey where Self == AppStorageKey<VoiceEngine>.Default {
  /// Voice engine for new calls. Defaults to GPT-Live, including for users
  /// upgrading from builds that only had Realtime.
  static var voiceEngine: Self {
    Self[.appStorage("voice-engine"), default: .gptLive]
  }
}

extension SharedKey where Self == AppStorageKey<ServerVoiceProvider>.Default {
  /// The provider a server brokers calls on (Voice Provider). Defaults to OpenAI.
  static var serverVoiceProvider: Self {
    Self[.appStorage("server-voice-provider"), default: .openAI]
  }
}

extension SharedKey where Self == InMemoryKey<[String: ServerVoiceSupport]>.Default {
  /// Whether each connected server (by `persistenceID`) offers `POST /api/experimental/voice/session`.
  static var serverVoiceSupportByServer: Self {
    Self[.inMemory("server-voice-support"), default: [:]]
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Whether the one-time migration moving saved voice engines to GPT-Live
  /// has run on this install.
  static var voiceEngineMigratedToGPTLive: Self {
    Self[.appStorage("voice-engine-migrated-to-gpt-live"), default: false]
  }

  /// Whether the OpenCode Console sign-in earlier builds kept in the keychain
  /// has been deleted on this install.
  static var consoleSignInRemoved: Self {
    Self[.appStorage("console-sign-in-removed"), default: false]
  }
}

extension SharedKey where Self == AppStorageKey<CallVoice>.Default {
  /// The voice new calls speak with. A call on an engine that doesn't offer
  /// it uses the default instead (`CallVoice.resolved(for:)`).
  static var callVoice: Self {
    Self[.appStorage("voice-call-voice"), default: .default]
  }
}

extension SharedKey where Self == KeychainKey<String?>.Default {
  /// Your own OpenAI project key for voice calls; never sent to the OpenCode
  /// server. Empty/nil disables Voice.
  static var openAIAPIKey: Self {
#if APP_STORE
    // The App Store build keeps no keys on the phone (calls use Server Voice):
    // an item nothing writes, so a key a TestFlight install saved is never read.
    Self[.keychain("app-store-no-openai-key"), default: nil]
#else
    Self[.keychain("openai-api-key"), default: nil]
#endif
  }

  /// Your own xAI key for Grok Voice calls; never sent to the OpenCode server.
  static var xaiAPIKey: Self {
#if APP_STORE
    Self[.keychain("app-store-no-xai-key"), default: nil]
#else
    Self[.keychain("xai-api-key"), default: nil]
#endif
  }
}

extension SharedKey where Self == KeychainKey<String?>.Default {

  /// The random key that owns this iPhone's uploaded voice calls; whoever
  /// has it can view them. Made on first upload.
  static var developerModeOwner: Self {
    Self[.keychain("voice-call-upload-owner"), default: nil]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String: VoiceTranscriptRecord]>.Default {
  /// Phone-local voice transcripts keyed by `serverID:sessionID`. Written
  /// off the main actor: a call's every move and its hang-up save it.
  static var voiceTranscripts: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "voice-transcripts.json")), default: [:]]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String: CachedHomeSnapshot]>.Default {
  /// Each saved server's last Home snapshot, keyed by its persistence ID.
  /// Written off the main actor: every refresh and run start or end saves it.
  static var cachedHomeSnapshots: Self {
    Self[BackgroundFileStorageKey(.cachesDirectory.appending(component: "home-snapshots.json")), default: [:]]
  }
}

/// `.fileStorage(url)` (same file, same JSON, same `defaultFileStorage`)
/// whose writes never encode or touch the disk on the caller's thread.
/// `FileStorageKey` encodes on every change and writes its first one at
/// once, on the main actor mid-reducer. Here a change only records the
/// newest value; `BackgroundFileWriter` writes it within 500 ms, off the main
/// actor. A load before then reads the value still waiting, never the file
/// behind it, so the newest value always wins. Nothing else writes these
/// files, so there's no file watching.
nonisolated struct BackgroundFileStorageKey<Value: Codable & Sendable>: SharedKey {
  struct ID: Hashable, @unchecked Sendable {
    // `FileStorageKeyID` is a URL and a `FileStorage`, both `Sendable`.
    fileprivate let file: FileStorageKeyID
  }

  private let file: FileStorageKey<Value>

  init(_ url: URL) {
    file = .fileStorage(url)
  }

  var id: ID { ID(file: file.id) }

  func load(context: LoadContext<Value>, continuation: LoadContinuation<Value>) {
    if let waiting: Value = BackgroundFileWriter.shared.waiting(for: id) {
      continuation.resume(returning: waiting)
      return
    }
    file.load(context: context, continuation: continuation)
  }

  func subscribe(context _: LoadContext<Value>, subscriber _: SharedSubscriber<Value>) -> SharedSubscription {
    SharedSubscription {}
  }

  func save(_ value: Value, context _: SaveContext, continuation: SaveContinuation) {
    let file = file
    BackgroundFileWriter.shared.schedule(value, for: id) {
      // `.userInitiated` encodes and writes now, on this (the writer's) queue.
      file.save(value, context: .userInitiated, continuation: SaveContinuation("background file write") { _ in })
    }
    continuation.resume()
  }
}

/// Writes `BackgroundFileStorageKey` values on one utility queue: per file,
/// the newest value, at most every 500 ms. `BackgroundFileWrites.flush`
/// writes everything waiting now (the app leaving the foreground).
nonisolated final class BackgroundFileWriter: Sendable {
  fileprivate static let shared = BackgroundFileWriter()

  private struct Entry {
    var value: any Sendable
    var write: @Sendable () -> Void
    var generation: Int
  }

  /// A key's `id`; every `BackgroundFileStorageKey.ID` is `Sendable`.
  private struct FileKey: Hashable, @unchecked Sendable {
    let id: AnyHashable
  }

  private struct State {
    var entries: [FileKey: Entry] = [:]
    var scheduled: Set<FileKey> = []
    var generation = 0
    var writes = 0
    var writesOnMain = 0
  }

  private let state = Mutex(State())
  private let queue = DispatchQueue(label: "opencode.background-file-writes", qos: .utility)
  private let delay: DispatchTimeInterval = .milliseconds(500)

  fileprivate func waiting<Value>(for key: some Hashable & Sendable) -> Value? {
    let key = FileKey(id: AnyHashable(key))
    return state.withLock { $0.entries[key]?.value } as? Value
  }

  fileprivate func schedule(_ value: some Sendable, for key: some Hashable & Sendable, write: @escaping @Sendable () -> Void) {
    let key = FileKey(id: AnyHashable(key))
    let starts = state.withLock { state -> Bool in
      state.generation += 1
      state.entries[key] = Entry(value: value, write: write, generation: state.generation)
      return state.scheduled.insert(key).inserted
    }
    guard starts else { return }
    queue.asyncAfter(deadline: .now() + delay) { [self] in drain(key) }
  }

  /// Everything waiting, written now (on the queue, whoever asks).
  func flush() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      queue.async { [self] in
        let keys = state.withLock { Array($0.entries.keys) }
        for key in keys { drain(key) }
        done.resume()
      }
    }
  }

  /// Writes made, and how many ran on the main thread (none should).
  var counts: (writes: Int, onMain: Int) {
    state.withLock { ($0.writes, $0.writesOnMain) }
  }

  private func drain(_ key: FileKey) {
    let entry = state.withLock { state -> Entry? in
      state.scheduled.remove(key)
      return state.entries[key]
    }
    guard let entry else { return }
    entry.write()
    let onMain = Thread.isMainThread
    state.withLock { state in
      state.writes += 1
      if onMain { state.writesOnMain += 1 }
      // A newer value that arrived meanwhile stays waiting for its own write.
      if state.entries[key]?.generation == entry.generation { state.entries[key] = nil }
    }
  }
}

/// Flushes `BackgroundFileStorageKey` writes (the app leaving the foreground).
nonisolated struct BackgroundFileWrites: Sendable {
  var flush: @Sendable () async -> Void
  /// Writes made so far, and how many ran on the main thread.
  var counts: @Sendable () -> (writes: Int, onMain: Int)
}

nonisolated extension BackgroundFileWrites: DependencyKey {
  static let liveValue = Self(
    flush: { await BackgroundFileWriter.shared.flush() },
    counts: { BackgroundFileWriter.shared.counts }
  )
  // Writes go to `defaultFileStorage`, in memory under test.
  static let testValue = liveValue
}

nonisolated extension DependencyValues {
  var backgroundFileWrites: BackgroundFileWrites {
    get { self[BackgroundFileWrites.self] }
    set { self[BackgroundFileWrites.self] = newValue }
  }
}

extension SharedKey where Self == FileStorageKey<CachedHomeSnapshot?>.Default {
  /// The single snapshot builds before `cachedHomeSnapshots` kept; read once
  /// at launch to carry it over.
  static var legacyCachedHomeSnapshot: Self {
    Self[.fileStorage(.cachesDirectory.appending(component: "home-snapshot.json")), default: nil]
  }
}

extension SharedKey where Self == FileStorageKey<String?>.Default {
  /// SHA-256 fingerprint of the last voice key and model (OpenAI's or xAI's)
  /// accepted by the preflight. This is not a credential and only avoids
  /// redundant checks. The file keeps its OpenAI-only name from before Grok Voice.
  static var verifiedVoiceKeyFingerprint: Self {
    Self[.fileStorage(.cachesDirectory.appending(component: "verified-openai-key.json")), default: nil]
  }
}

extension SharedKey where Self == FileStorageKey<Set<String>>.Default {
  /// Starred models pinned to the top of the model picker.
  static var favoriteModelIDs: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "favorite-models.json")), default: []]
  }

  static var manuallyUnreadSessionKeys: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "manually-unread-sessions.json")), default: []]
  }

  static var initializedInboxServerIDs: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "initialized-inbox-servers.json")), default: []]
  }

}

extension SharedKey where Self == BackgroundFileStorageKey<Set<String>>.Default {
  /// Phone-local, server-scoped (`serverID|sessionID`) like pins: muted
  /// sessions stay listed but never reach Catch Up or an unread badge.
  static var mutedSessionKeys: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "muted-sessions.json")), default: []]
  }

  /// Phone-local, server-scoped (`serverID|sessionID`) like pins: hidden
  /// sessions leave the drawer's list but still turn up in search.
  static var hiddenSessionKeys: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "hidden-sessions.json")), default: []]
  }
}

extension SharedKey where Self == InMemoryKey<Set<String>>.Default {
  /// Servers (by persistence ID) whose upload route is missing this launch.
  /// In memory only, so an updated server gets another chance next launch.
  static var uploadUnsupportedServerIDs: Self {
    Self[.inMemory("upload-unsupported-servers"), default: []]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String: Date]>.Default {
  /// Written off the main actor: launch marks the remembered session read
  /// while Home's state is built.
  static var sessionReadDates: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "session-read-dates.json")), default: [:]]
  }
}

nonisolated struct SessionSeenWatermark: Codable, Equatable, Sendable {
  var itemID: String?
  var viewedMilliseconds: Int64?
  var acknowledgedViewedMilliseconds: Int64?

  init(
    itemID: String? = nil,
    viewedMilliseconds: Int64? = nil,
    acknowledgedViewedMilliseconds: Int64? = nil
  ) {
    self.itemID = itemID
    self.viewedMilliseconds = viewedMilliseconds
    self.acknowledgedViewedMilliseconds = acknowledgedViewedMilliseconds
  }

  func isOlder(thanServerViewed serverViewed: Int64) -> Bool {
    guard serverViewed > 0 else { return false }
    let knownServerViewed = max(viewedMilliseconds ?? 0, acknowledgedViewedMilliseconds ?? 0)
    if knownServerViewed >= serverViewed {
      return false
    }
    if let itemID, let itemIsBefore = TranscriptTimeStamps.isBefore(serverViewed, id: itemID) {
      return itemIsBefore
    }
    if knownServerViewed > 0 {
      return serverViewed > knownServerViewed
    }
    return false
  }
}

nonisolated struct SessionSeenWatermarks: Codable, Equatable, Sendable {
  static let maximumEntries = 64

  var entries: [String: SessionSeenWatermark] = [:]
  var order: [String] = []

  subscript(key: String) -> SessionSeenWatermark? {
    entries[key]
  }

  mutating func set(_ watermark: SessionSeenWatermark, for key: String) {
    entries[key] = watermark
    order.removeAll { $0 == key }
    order.append(key)
    while order.count > Self.maximumEntries {
      let evicted = order.removeFirst()
      entries[evicted] = nil
    }
    if entries.count > order.count {
      let retained = Set(order)
      entries = entries.filter { retained.contains($0.key) }
    }
  }

  mutating func removeValue(forKey key: String) {
    entries[key] = nil
    order.removeAll { $0 == key }
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<SessionSeenWatermarks>.Default {
  /// Compact read watermark per session (`serverID|sessionID` -> last seen item
  /// ID or timestamp), capped to recent sessions with LRU eviction so a cold
  /// launch into a session with new messages since it was last viewed still
  /// marks what arrived meanwhile. Written off the main actor: every switch
  /// and stream settlement can move it.
  static var sessionSeenWatermarks: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "session-seen-watermarks.json")), default: SessionSeenWatermarks()]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String: String]>.Default {
  /// Last root chat opened on each server. The transcript cache provides its
  /// first frame while the server snapshot revalidates in the background.
  /// Written off the main actor: a drawer tap saves it on its first frame.
  static var lastViewedSessionIDs: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "last-viewed-sessions.json")), default: [:]]
  }

  /// #381's Open at Launch (server persistence ID → session ID), read as
  /// `OpenAtLaunch.session` until `openAtLaunchChoices` holds the server.
  static var openAtLaunchSessionIDs: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "open-at-launch-sessions.json")), default: [:]]
  }

  /// Remembered reasoning variant per model (`model.id` → variant), restored
  /// when picking that model again. Saved as One Picker starts closing.
  static var modelVariants: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "model-variants.json")), default: [:]]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String: OpenAtLaunch]>.Default {
  /// Settings › Sessions › Open at Launch, per server persistence ID. A
  /// server with no entry reads `OpenAtLaunch.defaultChoice`.
  static var openAtLaunchChoices: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "open-at-launch.json")), default: [:]]
  }
}

extension SharedKey where Self == BackgroundFileStorageKey<[String]>.Default {
  static var pinnedSessionKeys: Self {
    // Keep the existing file so previously followed chats become pins on upgrade.
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "followed-sessions.json")), default: []]
  }

  /// Recently picked models (`model.id`), most recent first.
  static var recentModelIDs: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "recent-models.json")), default: []]
  }
}
