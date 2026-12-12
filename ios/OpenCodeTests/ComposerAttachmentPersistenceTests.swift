import Dispatch
import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// Counts what `ComposerPersistence` asks of disk: an attachment's bytes are
/// written once, the blob directory is only scanned when the references
/// change, and nothing a draft, outbox or failed send refers to is lost.
@Suite
nonisolated struct ComposerAttachmentPersistenceTests {
  nonisolated struct Counts: Equatable, Sendable {
    var writeAttempts: [UUID] = []
    var scans = 0
    var manifests = 0
  }

  nonisolated enum Point: Sendable { case write, scan }

  /// Holds one storage call mid-way until the test lets it go.
  nonisolated final class Hold: Sendable {
    let point: Point
    private let entered = AsyncStream<Void>.makeStream()
    private let release = DispatchSemaphore(value: 0)

    init(_ point: Point) { self.point = point }

    func waitUntilEntered() async { for await _ in entered.stream { break } }
    func letGo() { release.signal() }

    fileprivate func pause() {
      entered.continuation.yield()
      release.wait()
    }
  }

  /// An in-memory disk that counts its work, can fail blob writes, and can
  /// hold a write or scan.
  nonisolated final class CountingDisk: Sendable {
    private let memory = Mutex<[UUID: Data]>([:])
    private let manifest = Mutex<Data?>(nil)
    let counts = Mutex(Counts())
    let failWrites = Mutex(false)
    let failManifest = Mutex(false)
    /// Reads fail the way a protected file does before first unlock.
    let denyReads = Mutex(false)
    private let hold = Mutex<Hold?>(nil)

    func holdNext(_ point: Point) -> Hold {
      let next = Hold(point)
      hold.withLock { $0 = next }
      return next
    }

    var blobs: [UUID: Data] { memory.withLock { $0 } }

    func resetCounts() { counts.withLock { $0 = Counts() } }

    private func pause(at point: Point) {
      let held = hold.withLock { hold -> Hold? in
        guard let current = hold, current.point == point else { return nil }
        hold = nil
        return current
      }
      held?.pause()
    }

    var storage: ComposerPersistenceStorage {
      ComposerPersistenceStorage(
        identity: "counting",
        readStateData: {
          if self.denyReads.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
          return self.manifest.withLock { $0 }
        },
        writeStateData: { data in
          self.counts.withLock { $0.manifests += 1 }
          guard !self.failManifest.withLock({ $0 }) else { return false }
          self.manifest.withLock { $0 = data }
          return true
        },
        readAttachment: { id in self.memory.withLock { $0[id] } },
        writeAttachment: { id, data in
          self.counts.withLock { $0.writeAttempts.append(id) }
          self.pause(at: .write)
          guard !self.failWrites.withLock({ $0 }) else { return false }
          self.memory.withLock { $0[id] = data }
          return true
        },
        removeAttachments: { keeping in
          self.counts.withLock { $0.scans += 1 }
          self.pause(at: .scan)
          return self.memory.withLock { memory in
            memory = memory.filter { keeping.contains($0.key) }
            return Set(memory.keys)
          }
        },
        removeAll: {
          self.memory.withLock { $0 = [:] }
          self.manifest.withLock { $0 = nil }
        }
      )
    }

    /// A fresh writer over the same disk, as after a relaunch.
    func launch() -> ComposerPersistence {
      ComposerPersistence.make(storage: storage, debounce: .seconds(60))
    }
  }

  private let serverID = "srv"
  private let sessionID = "ses_1"

  private func attachment(_ byte: UInt8, size: Int = 512 * 1024) -> OpenCodeOutgoingAttachment {
    OpenCodeOutgoingAttachment(data: Data(repeating: byte, count: size), mime: "image/jpeg")
  }

  private func pending(_ messageID: String, _ attachments: [OpenCodeOutgoingAttachment]) -> SessionFeature.PendingPrompt {
    SessionFeature.PendingPrompt(messageID: messageID, text: "Look", attachments: attachments, requestEpoch: 1)
  }

  @Test
  func typingWritesEachAttachmentOnceAndNeverScansTheDirectory() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let a = attachment(1)
    let b = attachment(2)

    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "h", attachments: [a, b]))
    await persistence.flush()
    #expect(Set(disk.counts.withLock { $0.writeAttempts }) == [a.id, b.id])
    #expect(disk.counts.withLock { $0.writeAttempts }.count == 2)
    #expect(disk.blobs.count == 2)

    disk.resetCounts()
    for edit in 1...20 {
      persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "hello \(edit)", attachments: [a, b]))
      await persistence.flush()
    }
    #expect(disk.counts.withLock { $0 } == Counts(writeAttempts: [], scans: 0, manifests: 20))

    let restored = disk.launch().loadDraft(serverID, sessionID)
    #expect(restored?.draft.text == "hello 20")
    #expect(restored?.draft.attachments.map(\.data) == [a.data, b.data])
  }

  @Test
  func bytesStayFromDraftToOutboxToFailedSendAndGoAtSettlement() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let photo = attachment(3, size: 2 * 1024 * 1024)

    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [photo]))
    await persistence.flush()
    #expect(persistence.retainedAttachmentBytes() == photo.data.count)

    // Send: the draft clears and the prompt goes to the outbox with the same attachment.
    let prompt = pending("msg_1", [photo])
    persistence.clearDraft(serverID, sessionID, false)
    persistence.recordOutbox(serverID, sessionID, nil, "/repo", "ses_new", nil, prompt, false, nil)
    await persistence.flush()
    #expect(persistence.retainedAttachmentBytes() == photo.data.count)
    #expect(disk.blobs[photo.id] == photo.data)

    persistence.markUndelivered(prompt, "Couldn’t send message", serverID, sessionID)
    await persistence.flush()
    #expect(persistence.retainedAttachmentBytes() == photo.data.count)
    #expect(disk.counts.withLock { $0.writeAttempts } == [photo.id], "Moving between draft, outbox and failed send never rewrites it")
    #expect(disk.launch().loadUndelivered(serverID, sessionID).first?.pending.attachments.first?.data == photo.data)

    persistence.settlePrompts(["msg_1"])
    await persistence.flush()
    #expect(persistence.retainedAttachmentBytes() == 0)
    #expect(disk.blobs.isEmpty)
  }

  @Test
  func aFailedBlobWriteKeepsThePreviousStateUntilARetryLands() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let a = attachment(4)
    let b = attachment(10)
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Before", attachments: [a]))
    await persistence.flush()

    disk.failWrites.withLock { $0 = true }
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "After", attachments: [a, b]))
    await persistence.flush()
    #expect(disk.blobs[b.id] == nil)
    #expect(persistence.retainedAttachmentBytes() == a.data.count + b.data.count, "The failed bytes are kept for the retry")

    // Killed before the retry: the manifest still names only what's on disk.
    let killed = disk.launch().loadDraft(serverID, sessionID)
    #expect(killed?.draft.text == "Before")
    #expect(killed?.draft.attachments.map(\.data) == [a.data])

    disk.failWrites.withLock { $0 = false }
    await persistence.flush()
    #expect(disk.counts.withLock { $0.writeAttempts } == [a.id, b.id, b.id])
    let restored = disk.launch().loadDraft(serverID, sessionID)
    #expect(restored?.draft.text == "After")
    #expect(restored?.draft.attachments.map(\.data) == [a.data, b.data])
  }

  @Test
  func oldBlobsStayUntilTheManifestWithoutThemLands() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let a = attachment(11)
    let b = attachment(12)
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [a]))
    await persistence.flush()

    disk.failManifest.withLock { $0 = true }
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [b]))
    await persistence.flush()
    #expect(disk.counts.withLock { $0.scans } == 1, "No clean after a manifest that didn't land")
    #expect(disk.launch().loadDraft(serverID, sessionID)?.draft.attachments.map(\.data) == [a.data])

    disk.failManifest.withLock { $0 = false }
    await persistence.flush()
    #expect(Set(disk.blobs.keys) == [b.id])
    #expect(disk.launch().loadDraft(serverID, sessionID)?.draft.attachments.map(\.data) == [b.data])
  }

  @Test
  func aStateFileThatCantBeReadYetIsNeverWrittenOver() async {
    let disk = CountingDisk()
    let photo = attachment(13)
    let first = disk.launch()
    first.scheduleDraft(serverID, sessionID, nil, .init(text: "Keep me", attachments: [photo]))
    first.recordOutbox(serverID, sessionID, nil, "/repo", "ses_new", nil, pending("msg_1", [photo]), false, nil)
    await first.flush()
    disk.resetCounts()

    // Launched before first unlock: an edit to another session writes and cleans nothing.
    disk.denyReads.withLock { $0 = true }
    let locked = disk.launch()
    #expect(locked.loadDraft(serverID, sessionID) == nil)
    locked.scheduleDraft(serverID, "ses_2", nil, .init(text: "Other"))
    await locked.flush()
    #expect(disk.counts.withLock { $0 } == Counts())

    // Unlocked: the next edit reads the real state first.
    disk.denyReads.withLock { $0 = false }
    locked.scheduleDraft(serverID, "ses_2", nil, .init(text: "Other again"))
    await locked.flush()
    let relaunched = disk.launch()
    #expect(relaunched.loadDraft(serverID, sessionID)?.draft.attachments.map(\.data) == [photo.data])
    #expect(relaunched.loadDraft(serverID, sessionID)?.draft.text == "Keep me")
    #expect(relaunched.loadOutbox(serverID, sessionID).map(\.pending.messageID) == ["msg_1"])
    #expect(relaunched.loadDraft(serverID, "ses_2")?.draft.text == "Other again")
    #expect(Set(disk.blobs.keys) == [photo.id])
  }

  @Test
  func anAttachmentAddedWhileAFlushIsWritingIsWrittenNext() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let a = attachment(5)
    let b = attachment(6)

    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "one", attachments: [a]))
    let hold = disk.holdNext(.write)
    let flushing = Task.detached { await persistence.flush() }
    await hold.waitUntilEntered()
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "two", attachments: [a, b]))
    hold.letGo()
    await flushing.value
    await persistence.flush()

    #expect(disk.counts.withLock { $0.writeAttempts } == [a.id, b.id])
    let restored = disk.launch().loadDraft(serverID, sessionID)
    #expect(restored?.draft.text == "two")
    #expect(restored?.draft.attachments.map(\.data) == [a.data, b.data])
  }

  @Test
  func anAttachmentPutBackWhileItsBlobIsCleanedAwayIsWrittenAgain() async {
    let disk = CountingDisk()
    let persistence = disk.launch()
    let photo = attachment(7)

    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [photo]))
    await persistence.flush()

    // Removed, and the clean that deletes its blob is under way when undo puts it back.
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look"))
    let hold = disk.holdNext(.scan)
    let flushing = Task.detached { await persistence.flush() }
    await hold.waitUntilEntered()
    persistence.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [photo]))
    hold.letGo()
    await flushing.value
    #expect(disk.blobs.isEmpty)

    await persistence.flush()
    #expect(disk.blobs[photo.id] == photo.data)
    #expect(disk.launch().loadDraft(serverID, sessionID)?.draft.attachments.first?.data == photo.data)
  }

  @Test
  func aRelaunchCleansOrphansOnceAndKeepsBlobsAlreadyOnDisk() async {
    let disk = CountingDisk()
    let photo = attachment(8)
    let first = disk.launch()
    first.scheduleDraft(serverID, sessionID, nil, .init(text: "Look", attachments: [photo]))
    await first.flush()
    let orphan = UUID()
    _ = disk.storage.writeAttachment(orphan, Data("left behind".utf8))
    disk.resetCounts()

    // The relaunched screen restores the draft, then edits it; the blob is already there.
    let relaunched = disk.launch()
    #expect(relaunched.loadDraft(serverID, sessionID)?.draft.attachments.first?.data == photo.data)
    for edit in 1...5 {
      relaunched.scheduleDraft(serverID, sessionID, nil, .init(text: "Look \(edit)", attachments: [photo]))
      await relaunched.flush()
    }
    #expect(disk.counts.withLock { $0 } == Counts(writeAttempts: [], scans: 1, manifests: 5))
    #expect(Set(disk.blobs.keys) == [photo.id])
  }

  @Test
  func aDeliveredSendLetsGoOfItsBytesOnceItsNoLongerShown() {
    let clock = Mutex(Date(timeIntervalSince1970: 1_000))
    let outbox = PromptOutbox(now: { clock.withLock { $0 } })
    let photo = attachment(9)

    outbox.recordAdmitted(pending("msg_1", [photo]), sessionID: sessionID, serverKey: serverID)
    #expect(outbox.retainedAttachmentBytes == photo.data.count)
    #expect(outbox.contents(serverKey: serverID, sessionID: sessionID).admitted.count == 1)

    clock.withLock { $0 = $0.addingTimeInterval(PromptOutbox.admittedMemory + 1) }
    #expect(outbox.contents(serverKey: serverID, sessionID: sessionID).admitted.isEmpty)
    #expect(outbox.retainedAttachmentBytes == 0)
  }
}
