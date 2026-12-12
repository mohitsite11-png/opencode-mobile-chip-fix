import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

@Suite(.serialized)
@MainActor
struct ComposerPersistenceTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "opencode", password: "pw")
  private let otherServer = OpenCodeServer(url: "http://localhost:10", username: "opencode", password: "pw")
  private let project = OpenCodeProject(id: "proj_1", name: "OpenCode", directory: "/Users/kit/code/opencode")
  let session = OpenCodeSession(
    id: "ses_1",
    title: "Durable drafts",
    projectID: "proj_1",
    directory: "/Users/kit/code/opencode",
    updatedAt: Date(timeIntervalSince1970: 1_000)
  )
  let firstID = "msg_00000000000100000000000000"
  private let secondID = "msg_00000000000200000000000000"
  private let claudeModel = OpenCodeModel(modelID: "claude", providerID: "anthropic", name: "Claude")

  final class Gate: Sendable {
    private let stream = AsyncStream<Void>.makeStream()
    func wait() async { for await _ in stream.stream { break } }
    func open() {
      stream.continuation.yield()
      stream.continuation.finish()
    }
  }

  func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appending(component: "ComposerPersistenceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test
  func draftAttachmentsAndLocationSurviveTerminationAndRelaunchWithoutWritingStagedFiles() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sourceFileURL = tempDir.appending(component: "notes.txt")
    let fileBytes = Data("ship durable drafts".utf8)
    try fileBytes.write(to: sourceFileURL)

    let staged = ComposerStagedFile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
      name: "notes.txt",
      mime: "text/plain",
      size: Int64(fileBytes.count),
      url: sourceFileURL
    )
    let inFlightSourceURL = tempDir.appending(component: "trace.json")
    try Data("{}".utf8).write(to: inFlightSourceURL)
    let inFlightStaged = ComposerStagedFile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000011")!,
      name: "trace.json",
      mime: "application/json",
      size: 2,
      url: inFlightSourceURL
    )

    let imageAttachment = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!,
      data: Data([0x89, 0x50, 0x4E, 0x47]),
      mime: "image/png",
      name: "diagram.png", videoDuration: 50  // a library video's frame keeps its badge
    )
    let pastedAttachment = PastedText.attachment(
      (1...14).map { "line \($0)" }.joined(separator: "\n"),
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000021")!
    )
    let sharedLocation = SharedLocation(
      latitude: 37.7749,
      longitude: -122.4194,
      accuracy: 12,
      place: "City Hall",
      address: "San Francisco, CA",
      capturedAt: Date(timeIntervalSince1970: 1_000)
    )

    let firstLaunchPersistence = ComposerPersistence.make(
      storage: .live(tempDir),
      debounce: .seconds(60)
    )

    let (uploadStream, uploadContinuation) = AsyncThrowingStream<OpenCodeUploadEvent, any Error>.makeStream()
    defer { uploadContinuation.finish() }

    var initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initialState.models = [claudeModel]

    let firstStore = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.composerPersistence = firstLaunchPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
      $0.location.current = { sharedLocation }
      $0.openCodeClient.uploadFile = { _, _, _, name in
        if name == "notes.txt" {
          return AsyncThrowingStream { continuation in
            continuation.yield(.finished(path: "/tmp/uploaded-notes.txt"))
            continuation.finish()
          }
        }
        return uploadStream
      }
    }

    await firstStore.send(\.binding.draft, "Keep this draft across termination") {
      $0.draft = "Keep this draft across termination"
    }
    await firstStore.send(.attachmentAdded(imageAttachment)) {
      $0.pendingAttachments = [imageAttachment]
    }
    await firstStore.send(.attachmentAdded(pastedAttachment)) {
      $0.pendingAttachments = [imageAttachment, pastedAttachment]
    }
    await firstStore.send(.filesStaged([staged, inFlightStaged])) {
      $0.pendingFiles = [
        ComposerFileAttachment(staged, status: .uploading(sent: 0)),
        ComposerFileAttachment(inFlightStaged, status: .uploading(sent: 0)),
      ]
    }
    await firstStore.receive(.fileUploadFinished(id: staged.id, .success("/tmp/uploaded-notes.txt"))) {
      $0.pendingFiles[0].status = .uploaded(path: "/tmp/uploaded-notes.txt")
    }
    uploadContinuation.yield(.progress(sent: 1))
    await firstStore.receive(.fileUploadProgress(id: inFlightStaged.id, sent: 1)) {
      $0.pendingFiles[1].status = .uploading(sent: 1)
    }
    await firstStore.send(.locationTapped) {
      $0.isLocating = true
    }
    await firstStore.receive(.locationResponse(.success(sharedLocation))) {
      $0.isLocating = false
      $0.pendingLocation = sharedLocation
    }

    let stateFileURL = tempDir.appending(component: "composer-state.json")
    #expect(!FileManager.default.fileExists(atPath: stateFileURL.path), "Debounced write has not flushed to disk yet")
    #expect(!FileManager.default.fileExists(atPath: tempDir.appending(component: "ComposerFiles").path), "Non-image staged files are not copied into Application Support")

    await firstStore.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }

    #expect(FileManager.default.fileExists(atPath: stateFileURL.path), "Backgrounding flushes composer state to disk")
    let attachmentsDirURL = tempDir.appending(component: "ComposerAttachments", directoryHint: .isDirectory)
    let attachmentFileURL = attachmentsDirURL.appending(component: imageAttachment.id.uuidString)
    #expect(try stateFileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(try attachmentsDirURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(try attachmentFileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    let frozenSnapshotData = try Data(contentsOf: stateFileURL)

    // Let the first store finish its in-flight upload effect cleanly, then restore the frozen background snapshot.
    uploadContinuation.finish()
    await firstStore.receive(
      .fileUploadFinished(
        id: inFlightStaged.id,
        .failure(OpenCodeClientError(message: "The upload ended early."))
      )
    ) {
      $0.pendingFiles[1].status = .failed("Couldn’t upload")
    }
    await firstStore.finish()
    try frozenSnapshotData.write(to: stateFileURL, options: .atomic)

    // Simulate a fresh process launch reading from the same Application Support directory.
    let secondLaunchPersistence = ComposerPersistence.make(
      storage: .live(tempDir),
      debounce: .seconds(60)
    )
    var relaunchedState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    relaunchedState.models = [claudeModel]

    let secondStore = TestStore(initialState: relaunchedState) {
      SessionFeature()
    } withDependencies: {
      $0.composerPersistence = secondLaunchPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
    }

    await secondStore.send(.task) {
      $0.draft = "Keep this draft across termination"
      $0.pendingAttachments = [imageAttachment, pastedAttachment]
      $0.pendingFiles = [
        ComposerFileAttachment(
          ComposerStagedFile(
            id: staged.id,
            name: staged.name,
            mime: staged.mime,
            size: staged.size,
            url: FileManager.default.temporaryDirectory.appending(component: staged.name)
          ),
          status: .uploaded(path: "/tmp/uploaded-notes.txt")
        ),
      ]
      $0.pendingLocation = sharedLocation
    }
    await secondStore.finish()
  }

  @Test
  func answeringPermissionRequestKeepsParkedSessionDraftInPersistence() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let request = OpenCodePermissionRequest(
      id: "perm_1",
      sessionID: session.id,
      action: "bash",
      resources: ["rm -rf build"]
    )
    var initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initialState.models = [claudeModel]

    let store = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    }

    await store.send(\.binding.draft, "Real session message draft") {
      $0.draft = "Real session message draft"
    }

    // Dock a permission request: the composer becomes the request answer bar and parks the session draft.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [request], forms: [])))) {
      ($0.requestArrivalsAreLive, $0.permissionRequests) = (true, [request])
      $0.parkedComposer = .init(text: "Real session message draft")
      $0.draft = ""
      $0.answerShownTarget = "perm_1"
    }

    await store.send(\.binding.draft, "Temporary note for permission rejection") {
      $0.draft = "Temporary note for permission rejection"
    }

    let restored = persistence.loadDraft(server.persistenceID, session.id)
    #expect(restored?.draft.text == "Real session message draft")
    await store.finish()
  }

  @Test
  func sessionDeletionServerDeletionAndStalenessCleanUpPersistedState() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let currentTime = Mutex(Date(timeIntervalSince1970: 1_000_000))
    let persistence = ComposerPersistence.make(
      storage: .live(tempDir),
      debounce: .seconds(60),
      now: { currentTime.withLock { $0 } }
    )

    let attachmentA = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000031")!,
      data: Data("a".utf8),
      mime: "image/png",
      name: "a.png"
    )
    let attachmentB = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000032")!,
      data: Data("b".utf8),
      mime: "image/png",
      name: "b.png"
    )
    let attachmentStale = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000033")!,
      data: Data("stale".utf8),
      mime: "image/png",
      name: "stale.png"
    )

    persistence.scheduleDraft(
      server.persistenceID,
      session.id,
      nil,
      .init(text: "Draft in ses_1", attachments: [attachmentA])
    )
    persistence.scheduleDraft(
      otherServer.persistenceID,
      "ses_other",
      nil,
      .init(text: "Draft on other server", attachments: [attachmentB])
    )
    persistence.scheduleDraft(
      server.persistenceID,
      "ses_stale",
      nil,
      .init(text: "Stale draft", attachments: [attachmentStale])
    )
    await persistence.flush()

    let blobA = tempDir.appending(component: "ComposerAttachments/\(attachmentA.id.uuidString)")
    let blobB = tempDir.appending(component: "ComposerAttachments/\(attachmentB.id.uuidString)")
    let blobStale = tempDir.appending(component: "ComposerAttachments/\(attachmentStale.id.uuidString)")
    #expect(FileManager.default.fileExists(atPath: blobA.path))
    #expect(FileManager.default.fileExists(atPath: blobB.path))
    #expect(FileManager.default.fileExists(atPath: blobStale.path))

    // Delete session `ses_1` via HomeFeature.serverEvent(.sessionDeleted).
    var homeState = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [session], activeSessionIDs: [])
      )
    }
    homeState.sessionDetail = nil

    let homeStore = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.homeSnapshotDate = .constant(Date(timeIntervalSince1970: 1_000_000))
    }

    await homeStore.send(.serverEvent(.sessionDeleted(sessionID: session.id))) {
      $0.sessions = []
      $0.$cachedHomeSnapshots.withLock {
        $0[server.persistenceID] = CachedHomeSnapshot(
          serverID: server.persistenceID,
          snapshot: .init(projects: [project], sessions: [], activeSessionIDs: []),
          capturedAt: Date(timeIntervalSince1970: 1_000_000)
        )
      }
    }
    await homeStore.finish()
    await persistence.flush()

    #expect(persistence.loadDraft(server.persistenceID, session.id) == nil)
    #expect(!FileManager.default.fileExists(atPath: blobA.path), "Deleted session's attachment blob is cleaned up")
    #expect(persistence.loadDraft(otherServer.persistenceID, "ses_other")?.draft.text == "Draft on other server")

    // Delete `otherServer` via AppFeature.serverDeleted.
    let appState = AppFeature.State()
    appState.$savedServers.withLock { $0 = [server, otherServer] }
    defer {
      appState.$savedServers.withLock { $0 = [] }
      homeState.$cachedHomeSnapshots.withLock { $0 = [:] }
    }
    let appStore = TestStore(initialState: appState) {
      AppFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.shareInbox.removeTargets = { _ in }
      $0.systemIntegration.removeServer = { _ in }
      $0.sessionNotifications.forget = { _ in }
      $0.appIconBadge.forget = { _ in }
    }

    await appStore.send(.serverDeleted(otherServer)) {
      $0.$savedServers.withLock { $0 = [server] }
    }
    await appStore.finish()
    await persistence.flush()

    #expect(persistence.loadDraft(otherServer.persistenceID, "ses_other") == nil)
    #expect(!FileManager.default.fileExists(atPath: blobB.path), "Deleted server's attachment blob is cleaned up")

    // Advance past 30 days and reload from disk: stale entry is pruned and its attachment blob discarded.
    currentTime.withLock { $0 = Date(timeIntervalSince1970: 1_000_000 + PersistedComposerState.stalenessInterval + 60) }
    let relaunchedPersistence = ComposerPersistence.make(
      storage: .live(tempDir),
      debounce: .seconds(60),
      now: { currentTime.withLock { $0 } }
    )
    #expect(relaunchedPersistence.loadDraft(server.persistenceID, "ses_stale") == nil)
    #expect(!FileManager.default.fileExists(atPath: blobStale.path), "Stale draft's attachment blob is cleaned up")
  }

  @Test
  func pendingOutboxPromptResumesAfterRelaunchWithSameMessageIDWithoutDuplicate() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let firstGate = Gate()
    let postedIDs = LockIsolated<[String]>([])
    let firstPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))

    var initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initialState.draft = "Ship durable outbox"

    let firstStore = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = firstPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, id, _ throws(OpenCodeClientError) in
        postedIDs.withValue { $0.append(id) }
        await firstGate.wait()
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await firstStore.send(.task)
    await firstStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 1
      $0.draft = ""
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Ship durable outbox"))
      $0.lastSentItemID = firstID
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }
    await firstStore.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }

    let stateFileURL = tempDir.appending(component: "composer-state.json")
    let frozenSnapshotData = try Data(contentsOf: stateFileURL)

    // Let the first store finish its in-flight effect cleanly, then restore the frozen background snapshot.
    firstGate.open()
    await firstStore.receive(.promptAdmitted(sessionID: session.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await firstStore.finish()
    try frozenSnapshotData.write(to: stateFileURL, options: .atomic)

    // Relaunch with fresh in-memory outbox, reading persisted state from disk.
    let secondPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    #expect(secondPersistence.loadOutbox(server.persistenceID, session.id).map(\.pending.messageID) == [firstID])
    #expect(secondPersistence.loadDraft(server.persistenceID, session.id) == nil, "Sent draft was cleared on send")

    let relaunchedPosts = LockIsolated<[(id: String, text: String)]>([])
    let secondState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )

    let secondStore = TestStore(initialState: secondState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = secondPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, id, _ throws(OpenCodeClientError) in
        relaunchedPosts.withValue { $0.append((id: id, text: text)) }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await secondStore.send(.task) {
      let oldSignal = $0.workingRunSignal
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Ship durable outbox"))
      $0.isAwaitingReply = true
      $0.updateWorkingRun(from: oldSignal)
    }

    await secondStore.receive(.promptAdmitted(sessionID: session.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await secondStore.finish()

    #expect(relaunchedPosts.value.count == 1)
    #expect(relaunchedPosts.value.first?.id == firstID, "Resumed send reuses the exact client-made messageID")
    #expect(relaunchedPosts.value.first?.text == "Ship durable outbox")
    #expect(secondPersistence.loadOutbox(server.persistenceID, session.id).isEmpty, "Settled prompt is removed from persistence")
  }

  @Test
  func promptThatAlreadyLandedBeforeTerminationReconcilesWithoutResending() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let persistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let pending = SessionFeature.PendingPrompt(
      messageID: firstID,
      text: "Already reached server",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    persistence.recordOutbox(
      server.persistenceID,
      session.id,
      nil,
      session.directory,
      "ses_unused",
      nil,
      pending,
      false,
      nil
    )
    await persistence.flush()

    let relaunchedPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let sendPromptCalls = LockIsolated(0)

    let state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )

    let store = TestStore(initialState: state) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = relaunchedPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.message = { _, _, id throws(OpenCodeClientError) in
        [.userText(id: id, text: "Already reached server")]
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        sendPromptCalls.withValue { $0 += 1 }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await store.send(.task) {
      let oldSignal = $0.workingRunSignal
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Already reached server"))
      $0.isAwaitingReply = true
      $0.updateWorkingRun(from: oldSignal)
    }

    await store.receive(.promptAdmitted(sessionID: session.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await store.finish()

    #expect(sendPromptCalls.value == 0, "Reconciliation sees the message on the server and never posts a duplicate")
    #expect(relaunchedPersistence.loadOutbox(server.persistenceID, session.id).isEmpty)
  }

  @Test
  func failedPromptAndBlockedLaneSurviveRelaunchAndRetryInOrderWithSameIDs() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let firstPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let firstOutbox = PromptOutbox()
    let initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )

    let firstStore = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = firstPersistence
      $0.promptOutbox = firstOutbox
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, id, _ throws(OpenCodeClientError) in
        if id == firstID {
          throw OpenCodeClientError(message: "Bad request", statusCode: 400)
        }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await firstStore.send(.task)
    await firstStore.send(\.binding.draft, "First prompt fails") {
      $0.draft = "First prompt fails"
    }
    await firstStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 1
      $0.draft = ""
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "First prompt fails"))
      $0.lastSentItemID = firstID
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }

    let expectedFailedPending = SessionFeature.PendingPrompt(
      messageID: firstID,
      text: "First prompt fails",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    await firstStore.receive(
      .promptFailed(
        sessionID: session.id,
        OpenCodeClientError(message: "Bad request", statusCode: 400),
        expectedFailedPending
      )
    ) {
      let oldSignal = $0.workingRunSignal
      $0.promptStates[firstID] = nil
      $0.isAwaitingReply = false
      $0.failedSends = [
        SessionFeature.FailedSend(
          pending: expectedFailedPending,
          reason: "Bad request"
        )
      ]
      $0.updateWorkingRun(from: oldSignal)
    }
    await firstStore.receive(
      .acceptedTranscriptUpdated(
        sessionID: session.id,
        items: [.userText(id: "msg_existing", text: "Earlier")]
      )
    )

    // Queue a second prompt behind the held failed prompt, then terminate in background.
    await firstStore.send(\.binding.draft, "Second prompt waits behind first") {
      $0.draft = "Second prompt waits behind first"
    }
    await firstStore.send(.sendTapped) {
      $0.runWorkGeneration = 2
      $0.draft = ""
      $0.nextPromptRequestEpoch = 2
      $0.promptStates[secondID] = .init(requestEpoch: 2, admission: .sent)
      $0.optimisticPromptIDs = [firstID, secondID]
      $0.items.append(.userText(id: secondID, text: "Second prompt waits behind first"))
      $0.lastSentItemID = secondID
      $0.sendGeneration = 2
    }
    await firstStore.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }

    let stateFileURL = tempDir.appending(component: "composer-state.json")
    let frozenSnapshotData = try Data(contentsOf: stateFileURL)

    // Withdraw the queued second prompt so firstStore finishes all effects cleanly, then restore the frozen snapshot.
    _ = firstOutbox.withdraw(secondID)
    await firstStore.finish()
    try frozenSnapshotData.write(to: stateFileURL, options: .atomic)

    // Relaunch with fresh dependencies reading from disk.
    let secondPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let relaunchedSent = LockIsolated<[String]>([])
    let secondState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )

    let secondStore = TestStore(initialState: secondState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = secondPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, id, _ throws(OpenCodeClientError) in
        if id == secondID {
          for _ in 0..<5 { await Task.yield() }
        }
        relaunchedSent.withValue { $0.append(id) }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await secondStore.send(.task) {
      $0.optimisticPromptIDs = [firstID, secondID]
      $0.items.append(.userText(id: firstID, text: "First prompt fails"))
      $0.items.append(.userText(id: secondID, text: "Second prompt waits behind first"))
      $0.failedSends = [
        SessionFeature.FailedSend(
          pending: expectedFailedPending,
          reason: "Bad request"
        )
      ]
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[secondID] = .init(requestEpoch: 1, admission: .sent)
    }

    #expect(relaunchedSent.value.isEmpty, "Blocked second prompt waits until the failed first prompt is retried")
    #expect(secondStore.state.deliveryNotes == [secondID: SessionFeature.DeliveryNote.waiting])

    // Tap Retry on the first prompt: both deliver in order under their original client IDs.
    await secondStore.send(.failedSendRetryTapped(firstID)) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 1
      $0.failedSends = []
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 2
      $0.promptStates[firstID] = .init(requestEpoch: 2, admission: .sent)
      $0.updateWorkingRun(from: oldSignal)
    }

    await secondStore.receive(.promptAdmitted(sessionID: session.id, messageID: firstID, requestEpoch: 2)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await secondStore.receive(.promptAdmitted(sessionID: session.id, messageID: secondID, requestEpoch: 1)) {
      $0.promptStates[secondID]?.admission = .admitted
    }
    await secondStore.finish()

    #expect(relaunchedSent.value == [firstID, secondID])
    #expect(secondPersistence.loadOutbox(server.persistenceID, session.id).isEmpty)
    #expect(secondPersistence.loadUndelivered(server.persistenceID, session.id).isEmpty)
  }

  @Test
  func newSessionDraftSendPreservesDirectoryRestoresInProcessLaneAndReconcilesAfterCreateSession() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let secondProject = OpenCodeProject(id: "proj_2", name: "Second", directory: "/Users/kit/code/second")
    let createdSession = OpenCodeSession(
      id: "ses_new_2",
      title: "New Session",
      projectID: secondProject.id,
      directory: secondProject.directory,
      updatedAt: Date(timeIntervalSince1970: 2_000)
    )

    let firstGate = Gate()
    let persistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let sharedOutbox = PromptOutbox()
    let sharedUndelivered = UndeliveredPrompts()

    var draftState = SessionFeature.State(
      server: server,
      draftProject: secondProject,
      projects: [project, secondProject]
    )
    draftState.models = [claudeModel]
    draftState.draft = "Start in second project"

    let firstStore = TestStore(initialState: draftState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = persistence
      $0.promptOutbox = sharedOutbox
      $0.undeliveredPrompts = sharedUndelivered
      $0.dictation.prepare = {}
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, directory, _ throws(OpenCodeClientError) in
        await firstGate.wait()
        return OpenCodeSession(
          id: createdSession.id,
          title: createdSession.title,
          projectID: secondProject.id,
          directory: directory,
          updatedAt: createdSession.updatedAt
        )
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Bad gateway", statusCode: 400)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in [] }
    }

    await firstStore.send(.task)
    await firstStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 1
      $0.draft = ""
      $0.outboxDraftID = firstID
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Start in second project"))
      $0.lastSentItemID = firstID
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }

    // While the send is still in flight in-process (`alreadyInOutbox == true`), reopening a New Session
    // draft where `draftProject` defaulted to `projects.first` must restore `outboxDraftID` before the
    // `alreadyInOutbox` guard and let the persisted entry's directory win over `projects.first`.
    var probeState = SessionFeature.State(
      server: server,
      draftProject: project,
      projects: [project, secondProject]
    )
    probeState.models = [claudeModel]
    #expect(probeState.draftProject == project)
    withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = sharedOutbox
      $0.undeliveredPrompts = sharedUndelivered
    } operation: {
      SessionFeature().restorePersistedComposer(&probeState)
    }
    #expect(probeState.outboxDraftID == firstID, "outboxDraftID restores even when alreadyInOutbox is true")
    #expect(probeState.draftProject == secondProject, "Persisted entry's directory wins over projects.first")

    await firstStore.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }

    // Freeze the pre-createSession on-disk snapshot so we can test relaunch reconciliation when `created != nil`.
    let stateFileURL = tempDir.appending(component: "composer-state.json")
    let frozenPreCreateData = try Data(contentsOf: stateFileURL)

    // Let firstStore finish its attempt (which fails after createSession) cleanly.
    firstStore.exhaustivity = .off(showSkippedAssertions: false)
    firstGate.open()
    let expectedPending = SessionFeature.PendingPrompt(
      messageID: firstID,
      text: "Start in second project",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    await firstStore.receive(.sessionCreated(createdSession)) {
      $0.draftBecameSessionID = createdSession.id
      $0.session = createdSession
      $0.familySessions = [createdSession]
      $0.familyRootID = createdSession.id
      $0.pendingModel = nil
      $0.requestLoadAttempt = .initial
      // Backgrounded: it reads its pending work once; the return polls.
    }
    await firstStore.receive(
      .promptFailed(
        sessionID: createdSession.id,
        OpenCodeClientError(message: "Bad gateway", statusCode: 400),
        expectedPending
      )
    ) {
      let oldSignal = $0.workingRunSignal
      $0.promptStates[firstID] = nil
      $0.isAwaitingReply = false
      $0.failedSends = [
        SessionFeature.FailedSend(
          pending: expectedPending,
          reason: "Bad gateway"
        )
      ]
      $0.updateWorkingRun(from: oldSignal)
    }
    await firstStore.receive(.acceptedTranscriptUpdated(sessionID: createdSession.id, items: []))
    await firstStore.skipInFlightEffects()

    // Restore the pre-createSession snapshot where `sessionID == nil` and `createdSession == nil`,
    // and simulate that the server already received both `createSession` and `sendPrompt(firstID)` before termination.
    try frozenPreCreateData.write(to: stateFileURL, options: .atomic)
    let relaunchedPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let createdDirectories = LockIsolated<[String]>([])
    let sendPromptCalls = LockIsolated(0)

    var relaunchedDraftState = SessionFeature.State(
      server: server,
      draftProject: project,
      projects: [project, secondProject]
    )
    relaunchedDraftState.models = [claudeModel]

    let relaunchedStore = TestStore(initialState: relaunchedDraftState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = relaunchedPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, directory, _ throws(OpenCodeClientError) in
        createdDirectories.withValue { $0.append(directory) }
        return createdSession
      }
      $0.openCodeClient.message = { _, sessionID, id throws(OpenCodeClientError) in
        #expect(sessionID == createdSession.id)
        return [.userText(id: id, text: "Start in second project")]
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        sendPromptCalls.withValue { $0 += 1 }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        return []
      }
    }

    await relaunchedStore.send(.task) {
      let oldSignal = $0.workingRunSignal
      $0.outboxDraftID = firstID
      $0.draftProject = secondProject
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Start in second project"))
      $0.isAwaitingReply = true
      $0.updateWorkingRun(from: oldSignal)
    }

    await relaunchedStore.receive(.sessionCreated(createdSession)) {
      $0.draftBecameSessionID = createdSession.id
      $0.initialTranscriptIsFresh = true
      $0.outboxDraftID = nil
      $0.session = createdSession
      $0.familySessions = [createdSession]
      $0.familyRootID = createdSession.id
      $0.pendingModel = nil
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    await relaunchedStore.receive(.promptAdmitted(sessionID: createdSession.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await relaunchedStore.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestLoadAttempt = nil
      $0.requestFailureAwaitingReconnect = true
      $0.pendingWorkPollSeconds = nil
    }
    await relaunchedStore.finish()

    #expect(createdDirectories.value == [secondProject.directory], "Persisted directory wins over projects.first")
    #expect(sendPromptCalls.value == 0, "reconcileFirst checks serverHas even when created != nil and skips duplicate sendPrompt")
  }

  @Test
  func newSessionDraftKilledBetweenCreateSessionAndSettlementResumesCreatedSessionOnRelaunch() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let secondProject = OpenCodeProject(id: "proj_2", name: "Second", directory: "/Users/kit/code/second")
    let createdSession = OpenCodeSession(
      id: "ses_created_after_post",
      title: "New Session",
      projectID: secondProject.id,
      directory: secondProject.directory,
      updatedAt: Date(timeIntervalSince1970: 2_500)
    )

    let sendGate = Gate()
    let firstPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))

    var initialDraftState = SessionFeature.State(
      server: server,
      draftProject: secondProject,
      projects: [project, secondProject]
    )
    initialDraftState.models = [claudeModel]
    initialDraftState.draft = "Created before crash"

    let firstStore = TestStore(initialState: initialDraftState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = firstPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
        createdSession
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        await sendGate.wait()
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        try? await Task.sleep(for: .seconds(60))
        return []
      }
    }

    await firstStore.send(.task)
    await firstStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 1
      $0.draft = ""
      $0.outboxDraftID = firstID
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Created before crash"))
      $0.lastSentItemID = firstID
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }

    // Wait until createSession has recorded createdSession into persistence while sendPrompt is blocked.
    for _ in 0..<10 { await Task.yield() }
    await firstStore.send(.sceneEnteredBackground) {
      $0.isBackgrounded = true
    }

    let stateFileURL = tempDir.appending(component: "composer-state.json")
    let frozenMidSendData = try Data(contentsOf: stateFileURL)

    // Let firstStore finish cleanly, then restore the mid-send snapshot where `createdSession` was persisted.
    sendGate.open()
    await firstStore.receive(.sessionCreated(createdSession)) {
      $0.draftBecameSessionID = createdSession.id
      $0.initialTranscriptIsFresh = true
      $0.outboxDraftID = nil
      $0.session = createdSession
      $0.familySessions = [createdSession]
      $0.familyRootID = createdSession.id
      $0.pendingModel = nil
      $0.requestLoadAttempt = .initial
      // Backgrounded: it reads its pending work once; the return polls.
    }
    await firstStore.receive(.promptAdmitted(sessionID: createdSession.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await firstStore.send(.requestsConnectionChanged(false)) {
      $0.requestsConnectionIsAvailable = false
      $0.requestLoadAttempt = nil
      $0.requestFailureAwaitingReconnect = true
      $0.pendingWorkPollSeconds = nil
    }
    await firstStore.finish()
    try frozenMidSendData.write(to: stateFileURL, options: .atomic)

    // Relaunch with a New Session draft state: it must adopt `createdSession` and send to `createdSession.id`
    // without calling `createSession` again.
    let secondPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let createSessionCalls = LockIsolated(0)
    let postedSessions = LockIsolated<[String]>([])

    var relaunchedState = SessionFeature.State(
      server: server,
      draftProject: project,
      projects: [project, secondProject]
    )
    relaunchedState.models = [claudeModel]
    relaunchedState.initialTranscriptRequestIsExternal = true

    let secondStore = TestStore(initialState: relaunchedState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = secondPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
        createSessionCalls.withValue { $0 += 1 }
        return createdSession
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, sessionID, _, _, _, _, _ throws(OpenCodeClientError) in
        postedSessions.withValue { $0.append(sessionID) }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await secondStore.send(.task) {
      let oldSignal = $0.workingRunSignal
      $0.draftBecameSessionID = createdSession.id
      $0.session = createdSession
      $0.familySessions = [createdSession]
      $0.familyRootID = createdSession.id
      $0.outboxDraftID = nil
      $0.pendingModel = nil
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [firstID]
      $0.items.append(.userText(id: firstID, text: "Created before crash"))
      $0.isAwaitingReply = true
      $0.updateWorkingRun(from: oldSignal)
    }

    await secondStore.receive(.promptAdmitted(sessionID: createdSession.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[firstID]?.admission = .admitted
    }
    await secondStore.finish()

    #expect(createSessionCalls.value == 0, "Resumed send uses the already-created session without calling createSession again")
    #expect(postedSessions.value == [createdSession.id])
  }

  @Test
  func incomingShareAndKeepDraftMergeIntoPersistedDraftAndDisarmSendLater() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let targetSession = OpenCodeSession(
      id: "ses_target",
      title: "Target",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 500)
    )
    persistence.scheduleDraft(
      server.persistenceID,
      targetSession.id,
      nil,
      .init(text: "Persisted draft before launch")
    )

    var homeState = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session, targetSession],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [session.id: [], targetSession.id: []]
      return state
    }
    homeState.snapshotLoaded = true

    let store = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // 1. A Send Later share arrives for `targetSession`, which has a persisted draft on disk.
    let sendLaterShare = ReceivedShare(
      handoff: .init(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000090")!,
        createdAt: Date(timeIntervalSince1970: 2_000),
        serverID: server.persistenceID,
        target: .session(id: targetSession.id, projectID: project.id),
        text: "https://example.com/shared",
        delivery: .send,
        messageID: "msg_shared_send"
      ),
      images: []
    )

    await store.send(.sharesReceived([sendLaterShare])) {
      $0.shareNavigationTarget = .session(targetSession.id)
    }
    await store.receive(.sessionTapped(targetSession.id))
    #expect(store.state.sessionDetail?.session?.id == targetSession.id)
    #expect(store.state.sessionDetail?.draft == "Persisted draft before launch\n\nhttps://example.com/shared")
    #expect(store.state.sessionDetail?.composerFocusRequest == 1)
    #expect(store.state.sessionDetail?.sharedSend == nil, "Send Later is disarmed when a persisted draft already existed")
    #expect(store.state.shareNavigationTarget == nil)

    // 2. Seed a persisted draft on `session` and deliver `.keepDraft` dictation while `targetSession` is open.
    persistence.scheduleDraft(
      server.persistenceID,
      session.id,
      nil,
      .init(text: "Earlier session notes")
    )

    await store.send(
      .sessionDetail(
        .presented(
          .delegate(
            .keepDraft(
              .session(session.id),
              SharedComposerDraft(text: "dictated addition")
            )
          )
        )
      )
    )
    #expect(persistence.loadDraft(server.persistenceID, session.id)?.draft.text == "Earlier session notes\n\ndictated addition")

    await store.send(.sessionTapped(session.id))
    #expect(store.state.sessionDetail?.session?.id == session.id)
    #expect(store.state.sessionDetail?.draft == "Earlier session notes\n\ndictated addition")
    await store.finish()
  }

  @Test
  func parkDraftFamilyDraftsAndCatchUpPreserveAttachmentsAndNeverDuplicateOrResurrectDrafts() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    var childSession = OpenCodeSession(
      id: "ses_child",
      title: "Subagent",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_200)
    )
    childSession.parentID = session.id

    let unreadSession = OpenCodeSession(
      id: "ses_unread",
      title: "Unread",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_800),
      idleMilliseconds: 5_000
    )

    let stagedFile = ComposerStagedFile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000095")!,
      name: "report.txt",
      mime: "text/plain",
      size: 42,
      url: URL.temporaryDirectory.appending(component: "report.txt")
    )
    let uploadedFile = ComposerFileAttachment(stagedFile, status: .uploaded(path: "/tmp/report.txt"))
    let location = SharedLocation(
      latitude: 37.7749,
      longitude: -122.4194,
      accuracy: 10,
      place: "Ferry Building",
      address: "San Francisco, CA",
      capturedAt: Date(timeIntervalSince1970: 1_500)
    )

    // 1. Subagent push -> type draft with file + location -> pop (`parkDraft`) -> push again:
    // preserves file & location and restores text once without duplicating.
    var homeState = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session, childSession, unreadSession],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [session.id: [], childSession.id: [], unreadSession.id: []]
      state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
      state.sessionDetail?.familySessions = [session, childSession]
      state.pushSubagent(childSession)
      state.subagentStack[0].draft = "Subagent draft"
      state.subagentStack[0].pendingFiles = [uploadedFile]
      state.subagentStack[0].pendingLocation = location
      state.popSubagents(toDepth: 0)
      state.pushSubagent(childSession)
      return state
    }

    #expect(homeState.subagentStack.count == 1)
    #expect(homeState.subagentStack[0].draft == "Subagent draft", "Subagent draft restores once without duplication")
    #expect(homeState.subagentStack[0].pendingFiles == [uploadedFile], "parkDraft preserves staged files")
    #expect(homeState.subagentStack[0].pendingLocation == location, "parkDraft preserves shared location")

    // 2. Family switch in SessionFeature: sending a draft in childSession clears it in ComposerPersistence
    // so switching back to root and then back to childSession never resurrects the sent draft.
    var familyState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [],
      initialTranscriptRequestIsExternal: true
    )
    familyState.familySessions = [session, childSession]
    familyState.familyRootID = session.id
    familyState.familyTranscriptCache = [session.id: [], childSession.id: []]

    let familyStore = TestStore(initialState: familyState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = persistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
      $0.openCodeClient.getSession = { [childSession] _, id throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return id == childSession.id ? childSession : self.session
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
    }
    familyStore.exhaustivity = .off(showSkippedAssertions: false)

    await familyStore.send(.familyPicked(childSession.id)) {
      $0.session = childSession
      $0.runWorkGeneration = 1
      $0.draft = "Subagent draft"
      $0.pendingFiles = [uploadedFile]
      $0.pendingLocation = location
      $0.historyGeneration = 1
      $0.earlierHistoryGeneration = 1
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }

    await familyStore.send(.familyPicked(session.id)) {
      $0.session = self.session
      $0.runWorkGeneration = 2
      $0.draft = ""
      $0.pendingFiles = []
      $0.pendingLocation = nil
      $0.historyGeneration = 2
      $0.earlierHistoryGeneration = 2
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    #expect(persistence.loadDraft(server.persistenceID, childSession.id)?.draft.text == "Subagent draft")

    await familyStore.send(.familyPicked(childSession.id)) {
      $0.session = childSession
      $0.runWorkGeneration = 3
      $0.draft = "Subagent draft"
      $0.pendingFiles = [uploadedFile]
      $0.pendingLocation = location
      $0.historyGeneration = 3
      $0.earlierHistoryGeneration = 3
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }

    await familyStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.runWorkGeneration = 4
      $0.draft = ""
      $0.pendingFiles = []
      $0.pendingLocation = nil
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates[self.firstID] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = [self.firstID]
      $0.items = [
        .userFiles(
          id: "\(self.firstID)-files",
          files: [
            OpenCodeTranscriptFile(
              id: "\(self.firstID)-file-0",
              name: "report.txt",
              mime: "text/plain",
              path: "/tmp/report.txt"
            )
          ]
        ),
        .userText(
          id: self.firstID,
          text: location.prompt(with: "Subagent draft")
        )
      ]
      $0.lastSentItemID = self.firstID
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }
    await familyStore.receive(.promptAdmitted(sessionID: childSession.id, messageID: firstID, requestEpoch: 1)) {
      $0.promptStates[self.firstID]?.admission = .admitted
    }
    #expect(persistence.loadDraft(server.persistenceID, childSession.id) == nil, "Sending clears the family draft from persistence")

    await familyStore.send(.familyPicked(session.id)) {
      let oldSignal = $0.workingRunSignal
      $0.session = self.session
      $0.items = []
      $0.runWorkGeneration = 5
      $0.isAwaitingReply = false
      $0.promptStates = [:]
      $0.historyGeneration = 4
      $0.earlierHistoryGeneration = 4
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
      $0.updateWorkingRun(from: oldSignal)
    }

    await familyStore.send(.familyPicked(childSession.id)) {
      $0.session = childSession
      $0.runWorkGeneration = 6
      $0.draft = ""
      $0.pendingFiles = []
      $0.pendingLocation = nil
      $0.historyGeneration = 5
      $0.earlierHistoryGeneration = 5
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    #expect(familyStore.state.draft == "", "Sent draft never comes back from familyDrafts")
    await familyStore.skipInFlightEffects(strict: false)

    // 3. Catch Up card with `readsOnView == false` does not restore persisted draft on `.task`,
    // and leaving Catch Up restores the return composer's text, files, and location once.
    persistence.scheduleDraft(
      server.persistenceID,
      unreadSession.id,
      nil,
      .init(text: "Persisted unread draft")
    )
    homeState.popSubagents(toDepth: 0)
    homeState.sessionDetail?.draft = "Return composer text"
    homeState.sessionDetail?.pendingFiles = [uploadedFile]
    homeState.sessionDetail?.pendingLocation = location

    let catchUpStore = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }

    await catchUpStore.send(.catchUp(.tapped)) {
      let queue = $0.catchUpSessions.map(\.id)
      $0.isDrawerOpen = false
      $0.catchUp = CatchUpFeature.Stack(
        queue: queue,
        returnSessionID: self.session.id,
        returnComposer: .init(
          text: "Return composer text",
          files: [uploadedFile],
          location: location
        )
      )
      _ = $0.openCatchUpCard()
      #expect($0.sessionDetail?.session?.id == unreadSession.id)
      #expect($0.sessionDetail?.readsOnView == false)
      #expect($0.sessionDetail?.draft == "", "Catch Up card starts with an empty composer")
    }

    // Verify `restorePersistedComposer` on the Catch Up card guards on `readsOnView`.
    var catchUpCardProbe = catchUpStore.state.sessionDetail!
    withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    } operation: {
      SessionFeature().restorePersistedComposer(&catchUpCardProbe)
    }
    #expect(catchUpCardProbe.draft == "", "restorePersistedComposer does not load persisted draft when readsOnView is false")

    await catchUpStore.send(.catchUp(.exitTapped)) {
      if let exiting = $0.catchUp {
        $0.catchUp = nil
        $0.catchUpState.exitingStack = exiting
      }
      $0.returnFromCatchUp()
      if $0.showsDrawerLabel { $0.isDrawerOpen = true }
      #expect($0.sessionDetail?.session?.id == self.session.id)
      #expect($0.sessionDetail?.draft == "Return composer text", "Return composer restores once without duplication")
      #expect($0.sessionDetail?.pendingFiles == [uploadedFile], "Return composer keeps its files")
      #expect($0.sessionDetail?.pendingLocation == location, "Return composer keeps its location")
    }
    await catchUpStore.finish()
  }

  @Test
  func familySwitchDeduplicationSessionCreatedOutboxPromotionAndSubagentCatchUpParking() async throws {
    let persistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let outbox = PromptOutbox()
    let undelivered = UndeliveredPrompts()
    outbox.bind(persistence)
    undelivered.bind(persistence)

    var childSession = OpenCodeSession(
      id: "ses_child",
      title: "Subagent",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_100)
    )
    childSession.parentID = session.id

    let unreadSession = OpenCodeSession(
      id: "ses_unread",
      title: "Unread root",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_200),
      idleMilliseconds: 2_000
    )
    var unreadChild = OpenCodeSession(
      id: "ses_unread_child",
      title: "Unread child",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_250),
      idleMilliseconds: 2_500
    )
    unreadChild.parentID = unreadSession.id

    // 1. Duplicate draft on .familyPicked: neither parkDraft nor setSharedDraft duplicates into the composer.
    let homeState = withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [unreadSession, session, childSession],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [session.id: [], childSession.id: [], unreadSession.id: []]
      state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
      state.sessionDetail?.familySessions = [session, childSession]
      state.sessionDetail?.familyRootID = session.id
      state.pushSubagent(childSession)
      return state
    }

    let familyDedupStore = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
      $0.openCodeClient.getSession = { [childSession] _, id throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return id == childSession.id ? childSession : self.session
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    familyDedupStore.exhaustivity = .off(showSkippedAssertions: false)

    func setDraft(_ text: String) -> SessionFeature.Action {
      .binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed(text))
    }

    let pushedID = try #require(familyDedupStore.state.subagentStack.last?.id)
    await familyDedupStore.send(.subagentStack(.element(id: pushedID, action: setDraft("Parked subagent draft"))))
    await familyDedupStore.send(.subagentsPopped(toDepth: 0))
    let parkedSubagentShare = withDependencies {
      $0.composerPersistence = persistence
    } operation: {
      familyDedupStore.state.sharedDrafts[.session(childSession.id)]?.text
    }
    #expect(parkedSubagentShare == "Parked subagent draft")

    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    #expect(
      familyDedupStore.state.sessionDetail?.draft == "Parked subagent draft",
      "Picking a family session after parkDraft loads the draft once without appending waitingShares again"
    )

    await familyDedupStore.send(.sessionDetail(.presented(setDraft(""))))
    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(session.id))))
    await familyDedupStore.send(
      .sessionDetail(.presented(.delegate(.keepDraft(.session(childSession.id), SharedComposerDraft(text: "Shared to child")))))
    )
    await familyDedupStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    #expect(
      familyDedupStore.state.sessionDetail?.draft == "Shared to child",
      "Picking a family session with a waiting share absorbs it once without pre-loading from current.drafts"
    )
    await familyDedupStore.skipInFlightEffects(strict: false)

    // 2. .sessionCreated promotes the draft outbox and clears outboxDraftID, and restorePersistedDraft migrates nil-session drafts.
    let createdSession = OpenCodeSession(
      id: "ses_created_from_draft",
      title: "Created session",
      projectID: project.id,
      directory: project.directory,
      updatedAt: Date(timeIntervalSince1970: 1_300)
    )
    let draftHomeState = withDependencies {
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session],
          activeSessionIDs: []
        )
      )
      state.sessionDetail = state.makeDraft()
      return state
    }

    let sendAttempt = LockIsolated(0)
    let draftCreatedStore = TestStore(initialState: draftHomeState) {
      HomeFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.composerPersistence = persistence
      $0.promptOutbox = outbox
      $0.undeliveredPrompts = undelivered
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in createdSession }
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in createdSession }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
        let attempt = sendAttempt.withValue { value -> Int in
          value += 1
          return value
        }
        if attempt > 1 {
          throw OpenCodeClientError(message: "Second prompt failed on aliased draft lane", statusCode: 400)
        }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in .init(models: [], defaultModel: nil) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in [] }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    draftCreatedStore.exhaustivity = .off(showSkippedAssertions: false)

    await draftCreatedStore.send(.sessionDetail(.presented(setDraft("First prompt in new session"))))
    await draftCreatedStore.send(.sessionDetail(.presented(.sendTapped)))
    await draftCreatedStore.receive(.sessionDetail(.presented(.sessionCreated(createdSession))))
    #expect(draftCreatedStore.state.sessionDetail?.session?.id == createdSession.id)
    #expect(draftCreatedStore.state.sessionDetail?.outboxDraftID == nil, "sessionCreated clears outboxDraftID")
    await draftCreatedStore.receive {
      guard case .sessionDetail(.presented(.promptAdmitted)) = $0 else { return false }
      return true
    }

    // Now send a second prompt on `.session(createdSession.id)` (which aliases to the unpruned draft lane) and fail:
    await draftCreatedStore.send(.sessionDetail(.presented(setDraft("Second prompt in created session"))))
    await draftCreatedStore.send(.sessionDetail(.presented(.sendTapped)))
    await draftCreatedStore.receive {
      guard case .sessionDetail(.presented(.promptFailed)) = $0 else { return false }
      return true
    }
    #expect(
      persistence.loadOutbox(server.persistenceID, nil).isEmpty,
      "Later send or failure on the aliased session lane never writes draftID back into the nil-session outbox"
    )
    #expect(persistence.loadOutbox(server.persistenceID, createdSession.id).count == 1)

    await draftCreatedStore.send(.newSessionTapped)
    #expect(draftCreatedStore.state.sessionDetail?.session == nil, "Later New Session tap starts fresh instead of adopting the old session")
    #expect(draftCreatedStore.state.sessionDetail?.outboxDraftID == nil)
    await draftCreatedStore.skipInFlightEffects(strict: false)

    // Cold restore when createSession succeeded before termination and a follow-up draft was typed under nil sessionID:
    let coldPersistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let coldPending = SessionFeature.PendingPrompt(
      messageID: secondID,
      text: "Created before crash",
      attachments: [],
      files: [],
      wasRunning: false,
      delivery: .steer,
      requestEpoch: 1,
      model: nil
    )
    coldPersistence.recordOutbox(
      server.persistenceID,
      nil,
      secondID,
      project.directory,
      secondID,
      createdSession,
      coldPending,
      false,
      "\(server.persistenceID)|draft:\(secondID)"
    )
    coldPersistence.scheduleDraft(
      server.persistenceID,
      nil,
      project,
      .init(text: "Follow-up typed before create settled")
    )
    let coldRestoredHome = withDependencies {
      $0.composerPersistence = coldPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    } operation: {
      HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [session],
          activeSessionIDs: []
        )
      )
    }
    #expect(coldRestoredHome.sessionDetail?.session?.id == createdSession.id)
    #expect(
      coldRestoredHome.sessionDetail?.draft == "Follow-up typed before create settled",
      "restorePersistedDraft migrates the nil-session follow-up draft to created.id"
    )
    #expect(coldPersistence.loadDraft(server.persistenceID, nil) == nil)
    #expect(coldPersistence.loadDraft(server.persistenceID, createdSession.id)?.draft.text == "Follow-up typed before create settled")

    // 3. Catch Up entered from a subagent parks the subagent composer under the subagent ID without overwriting the root draft,
    // and promoteCatchUpDetail migrates catchUpFamilyDrafts.
    let catchUpPersistence = ComposerPersistence.inMemory(debounce: .seconds(60))
    let subagentCatchUpHome = withDependencies {
      $0.composerPersistence = catchUpPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
    } operation: {
      var state = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [unreadSession, session],
          activeSessionIDs: []
        )
      )
      state.transcriptCache = [
        session.id: [],
        childSession.id: [],
        unreadSession.id: [],
        unreadChild.id: [],
      ]
      state.sessionDetail = state.makeDetail(for: session, cachedItems: [])
      state.sessionDetail?.familySessions = [session, childSession]
      state.sessionDetail?.familyRootID = session.id
      return state
    }

    let subagentCatchUpStore = TestStore(initialState: subagentCatchUpHome) {
      HomeFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 2_000)
      $0.composerPersistence = catchUpPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.getSession = { [childSession, unreadChild] _, id throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return switch id {
        case childSession.id: childSession
        case unreadSession.id: unreadSession
        case unreadChild.id: unreadChild
        default: self.session
        }
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(models: [], defaultModel: nil)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        return []
      }
      $0.openCodeClient.viewSession = { _, _, _ throws(OpenCodeClientError) in }
    }
    subagentCatchUpStore.exhaustivity = .off(showSkippedAssertions: false)

    catchUpPersistence.scheduleDraft(
      server.persistenceID,
      unreadSession.id,
      nil,
      .init(text: "Earlier unread root draft")
    )
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Root draft stays intact"))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(childSession.id))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Subagent draft before Catch Up"))))
    #expect(catchUpPersistence.loadDraft(server.persistenceID, session.id)?.draft.text == "Root draft stays intact")

    await subagentCatchUpStore.send(.catchUp(.tapped))
    #expect(subagentCatchUpStore.state.catchUp?.returnSessionID == session.id)
    #expect(subagentCatchUpStore.state.catchUp?.returnComposerSessionID == childSession.id)

    await subagentCatchUpStore.send(
      .sessionDetail(
        .presented(
          .familyResponse(
            .success(
              OpenCodeSessionFamily(
                sessions: [unreadSession, unreadChild],
                activeSessionIDs: []
              )
            )
          )
        )
      )
    )
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Unread root card draft"))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(unreadChild.id))))
    await subagentCatchUpStore.send(.sessionDetail(.presented(setDraft("Unread child card draft"))))

    await subagentCatchUpStore.send(.catchUp(.openTapped))
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, session.id)?.draft.text == "Root draft stays intact",
      "Leaving Catch Up entered from a subagent does not overwrite the root session's draft"
    )
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, childSession.id)?.draft.text == "Subagent draft before Catch Up",
      "Leaving Catch Up parks the subagent's composer under the subagent's own session ID"
    )
    #expect(
      catchUpPersistence.loadDraft(server.persistenceID, unreadSession.id)?.draft.text == "Earlier unread root draft\n\nUnread root card draft",
      "promoteCatchUpDetail merges drafts typed on other family members of the Catch Up card after any existing draft"
    )
    #expect(subagentCatchUpStore.state.sessionDetail?.session?.id == unreadChild.id)
    #expect(subagentCatchUpStore.state.sessionDetail?.draft == "Unread child card draft")
    await subagentCatchUpStore.send(.sessionDetail(.presented(.familyPicked(unreadSession.id))))
    #expect(subagentCatchUpStore.state.sessionDetail?.draft == "Earlier unread root draft\n\nUnread root card draft")
    await subagentCatchUpStore.skipInFlightEffects(strict: false)
  }
}
