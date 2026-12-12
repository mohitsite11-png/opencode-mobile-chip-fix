import ComposableArchitecture
import Foundation
import Synchronization
import Testing
@testable import OpenCode

@Suite(.serialized)
struct VoiceCallLogLiveTests {
  private nonisolated final class Uploads: Sendable {
    private let ids = Mutex<[UUID]>([])
    var all: [UUID] { ids.withLock { $0 } }
    func add(_ log: VoiceCallLog) { ids.withLock { $0.append(log.id) } }
    func wait(for count: Int) async {
      for _ in 0..<200 where all.count < count { try? await Task.sleep(for: .milliseconds(10)) }
    }
  }

  private nonisolated final class Flag: Sendable {
    private let value: Mutex<Bool>
    init(_ value: Bool) { self.value = Mutex(value) }
    var isOn: Bool { value.withLock { $0 } }
    func set(_ on: Bool) { value.withLock { $0 = on } }
  }

  private nonisolated final class Counter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
  }

  private struct WriteRefused: Error {}

  private func makeRecorder(
    _ directory: URL,
    developerMode: Bool = true,
    uploads: Uploads = Uploads(),
    interval: TimeInterval = 0,
    failSavedWrites: Flag = Flag(false),
    readFile: (@Sendable (URL) throws -> Data)? = nil
  ) -> VoiceCallLogRecorder {
    VoiceCallLogRecorder(
      directory: directory, liveInterval: interval, watchesNetwork: false,
      isDeveloperMode: { developerMode },
      upload: { uploads.add($0); return true },
      writeFile: { data, url in
        if failSavedWrites.isOn, url.deletingLastPathComponent().lastPathComponent != "InProgress" {
          throw WriteRefused()
        }
        try data.write(to: url, options: [.atomic])
      },
      readFile: readFile ?? { try Data(contentsOf: $0) }
    )
  }

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "voice-live-\(UUID().uuidString)")
  }

  private func liveFiles(_ directory: URL) -> [URL] {
    let live = directory.appending(path: "InProgress")
    return ((try? FileManager.default.contentsOfDirectory(at: live, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.pathExtension == "json" }
  }

  /// A previous launch's call, left in progress: its recorder is gone.
  private func leaveInterruptedCall(in directory: URL, id: UUID = UUID()) -> UUID {
    let old = makeRecorder(directory)
    old.begin(id, title: "Voice lab", engine: "gptLive", at: Date(timeIntervalSince1970: 100))
    old.span(id, track: .voice, spanID: "a1", label: "Working", at: Date(timeIntervalSince1970: 105))
    old.waitForLiveWrites()
    return id
  }

  @Test func midCallLogIsPersistedWithoutHangUp() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = makeRecorder(directory)
    let id = UUID()
    recorder.begin(id, title: "Voice lab", engine: "gptLive", at: Date(timeIntervalSince1970: 0))
    recorder.span(id, track: .user, spanID: "u1", label: "Check it", at: Date(timeIntervalSince1970: 1))
    recorder.waitForLiveWrites()

    let file = try #require(liveFiles(directory).first)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let live = try decoder.decode(VoiceCallLog.self, from: Data(contentsOf: file))
    #expect(live.id == id)
    #expect(live.spans.map(\.label) == ["Check it"])
    #expect(live.endedAt == nil)
    #expect(recorder.list().isEmpty, "Only the in-progress copy exists mid-call")
    recorder.finish(id)
  }

  @Test func throttleCoalescesBurstsAndBackgroundFlushWritesNow() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = makeRecorder(directory, interval: 60)
    let id = UUID()
    recorder.begin(id, title: "Voice lab", engine: "gptLive")
    recorder.waitForLiveWrites()
    recorder.note(id, .marker, "later")
    recorder.waitForLiveWrites()
    let file = try #require(liveFiles(directory).first)
    let first = try Data(contentsOf: file)
    #expect(!String(decoding: first, as: UTF8.self).contains("later"), "The second change waits inside the window")

    await recorder.persistOpenCalls()
    #expect(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("later"))
    recorder.finish(id)
  }

  @Test func launchRecoversAnInterruptedCallAndUploadsOnce() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let id = leaveInterruptedCall(in: directory)

    let uploads = Uploads()
    let next = makeRecorder(directory, uploads: uploads)
    let recovered = await next.recoverInterrupted()
    #expect(recovered.map(\.id) == [id])
    #expect(uploads.all == [id])

    let saved = try #require(next.list().first)
    #expect(saved.id == id)
    #expect(saved.endedAt != nil)
    #expect(saved.spans.allSatisfy { $0.end != nil })
    #expect(saved.notes.last?.text.contains("interrupted") == true)
    #expect(liveFiles(directory).isEmpty)

    #expect(await next.recoverInterrupted().isEmpty, "Recovery runs once per launch")
    #expect(await makeRecorder(directory, uploads: uploads).recoverInterrupted().isEmpty, "The next launch finds nothing")
    #expect(uploads.all == [id])
  }

  @Test func cleanHangUpLeavesNothingToRecoverAndUploadsOnce() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let uploads = Uploads()
    let recorder = makeRecorder(directory, uploads: uploads)
    let id = UUID()
    recorder.begin(id, title: "Voice lab", engine: "gptLive")
    recorder.note(id, .marker, "hello")
    recorder.finish(id)
    recorder.note(id, .marker, "after hang-up")
    recorder.waitForLiveWrites()
    await uploads.wait(for: 1)

    #expect(liveFiles(directory).isEmpty)
    #expect(await makeRecorder(directory, uploads: uploads).recoverInterrupted().isEmpty)
    #expect(uploads.all == [id])
    #expect(recorder.list().count == 1)
  }

  @Test func developerModeOffSavesRecoveredLogButNeverUploads() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = leaveInterruptedCall(in: directory)

    let uploads = Uploads()
    let next = makeRecorder(directory, developerMode: false, uploads: uploads)
    #expect(await next.recoverInterrupted().count == 1)
    #expect(uploads.all.isEmpty)
    #expect(next.list().count == 1)
  }

  // MARK: Review findings

  /// Finding 1: recovery never touches a call begun in this process, running
  /// or just hung up (its file can outlive `open` for a moment).
  @Test func recoveryLeavesThisLaunchsCallsAlone() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let uploads = Uploads()
    let recorder = makeRecorder(directory, uploads: uploads)
    let hungUp = UUID()
    recorder.begin(hungUp, title: "Voice lab", engine: "gptLive")
    recorder.note(hungUp, .marker, "done")
    recorder.waitForLiveWrites()
    let hungUpFile = try #require(liveFiles(directory).first)
    let hungUpData = try Data(contentsOf: hungUpFile)
    recorder.finish(hungUp)
    recorder.waitForLiveWrites()
    await uploads.wait(for: 1)

    let running = UUID()
    recorder.begin(running, title: "Voice lab", engine: "gptLive")
    recorder.note(running, .marker, "live")
    recorder.waitForLiveWrites()
    // As if recovery scanned between hang-up's removal from `open` and its delete.
    try hungUpData.write(to: hungUpFile)

    #expect(await recorder.recoverInterrupted().isEmpty)
    #expect(uploads.all == [hungUp], "Hang-up's upload is the only one")
    #expect(liveFiles(directory).count == 2, "Neither this launch's running call nor its stray copy is touched")
    #expect(recorder.list().map(\.id) == [hungUp])
    recorder.finish(running)
  }

  /// Finding 2: a save that fails (locked phone) keeps the in-progress file
  /// for the next launch, as does a read refused for data protection.
  @Test func failedSaveOrProtectedReadKeepsTheInProgressFile() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let id = leaveInterruptedCall(in: directory)

    let uploads = Uploads()
    let locked = makeRecorder(directory, uploads: uploads, readFile: { _ in
      throw CocoaError(.fileReadNoPermission)
    })
    #expect(await locked.recoverInterrupted().isEmpty)
    #expect(liveFiles(directory).count == 1)

    let refusing = makeRecorder(directory, uploads: uploads, failSavedWrites: Flag(true))
    #expect(await refusing.recoverInterrupted().isEmpty)
    #expect(liveFiles(directory).count == 1)
    #expect(uploads.all.isEmpty)

    let unlocked = makeRecorder(directory, uploads: uploads)
    #expect(await unlocked.recoverInterrupted().map(\.id) == [id])
    #expect(liveFiles(directory).isEmpty)
    #expect(uploads.all == [id])
  }

  @Test func liveCopiesAreWrittenAtMostEveryTenSeconds() {
    // A long call's log re-encodes whole on every write; background and hang-up still write at once.
    #expect(VoiceCallLogRecorder.liveWriteInterval == 10)
  }

  @Test func protectedDataErrorsAreRecognised() {
    #expect(VoiceCallLogRecorder.isProtectedData(CocoaError(.fileReadNoPermission)))
    #expect(VoiceCallLogRecorder.isProtectedData(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
    #expect(!VoiceCallLogRecorder.isProtectedData(CocoaError(.fileReadCorruptFile)))
  }

  /// Finding 3: launch reads nothing when there's nothing to recover, and
  /// a leftover whose log was already saved is deleted unread.
  @Test func launchReadsNothingItDoesNotNeed() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let reads = Counter()
    let counting: @Sendable (URL) throws -> Data = { reads.increment(); return try Data(contentsOf: $0) }

    #expect(await makeRecorder(directory, readFile: counting).recoverInterrupted().isEmpty)
    #expect(reads.count == 0)

    let id = leaveInterruptedCall(in: directory)
    let leftover = try #require(liveFiles(directory).first)
    try Data(contentsOf: leftover).write(to: directory.appending(path: "\(id.uuidString).json"))
    let uploads = Uploads()
    #expect(await makeRecorder(directory, uploads: uploads, readFile: counting).recoverInterrupted().isEmpty)
    #expect(reads.count == 0)
    #expect(liveFiles(directory).isEmpty)
    #expect(uploads.all.isEmpty)
  }

  /// Finding 4: a new call saves one that was torn down without hanging up.
  @Test func beginSavesAStrandedCall() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let uploads = Uploads()
    let recorder = makeRecorder(directory, uploads: uploads)
    let stranded = UUID()
    recorder.begin(stranded, title: "Voice lab", engine: "gptLive")
    recorder.note(stranded, .marker, "torn down")
    let next = UUID()
    recorder.begin(next, title: "Voice lab", engine: "gptLive")
    recorder.waitForLiveWrites()
    await uploads.wait(for: 1)

    #expect(recorder.list().map(\.id) == [stranded])
    #expect(recorder.list().first?.endedAt != nil)
    #expect(liveFiles(directory).map { $0.deletingPathExtension().lastPathComponent } == [next.uuidString])
    #expect(uploads.all == [stranded])
    recorder.finish(next)
  }

  /// Hang-up does no file work on the main actor: the save and the retention
  /// past `keep` run on the log's queue, and retention deletes the oldest
  /// by start. Until then the finished log reads from memory.
  @MainActor
  @Test func hangUpSavesAndPrunesOffTheMainActor() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var oldest: UUID?
    for index in 0..<VoiceCallLogRecorder.keep {
      // Written newest first, so file dates don't match call start order.
      let log = VoiceCallLog(
        id: UUID(), startedAt: Date(timeIntervalSince1970: Double(1_000 - index)), title: "Call \(index)", engine: "gptLive",
        notes: [.init(id: 0, t: 0, kind: .marker, text: "hi")]
      )
      if index == VoiceCallLogRecorder.keep - 1 { oldest = log.id }
      try encoder.encode(log).write(to: directory.appending(path: "\(log.id.uuidString).json"))
    }

    let mainReads = Counter(), mainWrites = Counter(), reads = Counter()
    let gate = DispatchSemaphore(value: 0)
    let recorder = VoiceCallLogRecorder(
      directory: directory, liveInterval: 0, watchesNetwork: false,
      isDeveloperMode: { false }, upload: { _ in true },
      writeFile: { data, url in
        if Thread.isMainThread { mainWrites.increment() }
        // Hang-up's save waits here, so it is still pending when read.
        if url.deletingLastPathComponent().lastPathComponent != "InProgress" { gate.wait() }
        try data.write(to: url, options: [.atomic])
      },
      readFile: { url in
        if Thread.isMainThread { mainReads.increment() }
        reads.increment()
        return try Data(contentsOf: url)
      }
    )
    let id = UUID()
    recorder.begin(id, title: "Newest", engine: "gptLive", at: Date(timeIntervalSince1970: 2_000))
    recorder.waitForLiveWrites()
    for index in 0..<100 {
      recorder.span(id, track: .voice, spanID: "a1", label: "word \(index)", at: Date(timeIntervalSince1970: 2_001))
    }
    recorder.finish(id, at: Date(timeIntervalSince1970: 2_010))
    #expect(mainWrites.count == 0 && mainReads.count == 0, "Hang-up touches no file on the main actor")
    let pending = try #require(recorder.snapshot(id, at: Date(timeIntervalSince1970: 2_010)))
    #expect(pending.spans.map(\.label) == ["word 99"], "One span, edited in place")
    #expect(reads.count == 0, "A pending log reads from memory")
    gate.signal()
    recorder.waitForLiveWrites()

    #expect(mainWrites.count == 0 && mainReads.count == 0)
    let saved = recorder.list()
    #expect(saved.count == VoiceCallLogRecorder.keep)
    #expect(saved.first?.id == id)
    #expect(!saved.contains { $0.id == oldest }, "The oldest by start went")
    #expect(liveFiles(directory).isEmpty)

    recorder.deleteAll()
    #expect(recorder.list().isEmpty)
  }

  /// Finding 4: leaving Home mid-call (a server switch, pairing) saves the
  /// call's log, which no terminal phase will.
  @MainActor
  @Test func leavingHomeMidCallSavesTheCallLog() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = makeRecorder(directory, developerMode: false)
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_1", title: "Live call", projectID: "p", directory: "/project", updatedAt: .distantPast)
    let callLogID = UUID()
    recorder.begin(callLogID, title: "Live call", engine: "gptLive")
    recorder.note(callLogID, .marker, "connected")

    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    var detail = SessionFeature.State(server: server, session: session)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.callLogID = callLogID
    detail.voice = voice
    home.sessionDetail = detail
    var initial = AppFeature.State()
    initial.home = home

    let store = TestStore(initialState: initial) {
      AppFeature().endingLiveActivitiesWithHome(Reduce<AppFeature.State, AppFeature.Action> { state, _ in
        state.home = nil
        return .none
      })
    } withDependencies: {
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
    }
    await store.send(.scannerDismissed) { $0.home = nil }
    await store.finish()
    recorder.waitForLiveWrites()

    #expect(!recorder.hasOpenCalls)
    #expect(recorder.list().map(\.id) == [callLogID])
    #expect(liveFiles(directory).isEmpty)
  }
}
