import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A failed run's line (D-41 2): what it offers, Edit's undo through V2's
/// revert, Redo, and how prompting again leaves only the quiet record.
@MainActor
struct RunErrorTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let filter = OpenCodeRunError(type: "provider.content-filter", message: "Provider blocked the response")

  private func state(_ items: [OpenCodeTranscriptItem], draft: String = "") -> SessionFeature.State {
    var state = SessionFeature.State(
      server: server,
      session: OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now),
      cachedItems: items
    )
    state.draft = draft
    return state
  }

  private var failedTurn: [OpenCodeTranscriptItem] {
    [
      .userText(id: "msg_earlier", text: "Hi"),
      .assistantMarkdown(id: "msg_hello-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello")),
      .userText(id: "msg_ask", text: "Tighten the drawer"),
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "On it")),
      .runError(id: "msg_reply-error", error: filter),
      .runError(id: "msg_idle", error: OpenCodeRunError(type: filter.type, message: filter.message, beforeReply: true)),
    ]
  }

  @Test func theNewestErrorOffersItsActionUntilThereIsSomethingNewer() {
    var state = state(failedTurn)
    #expect(state.actionableRunErrorID == "msg_reply-error")
    #expect(state.actionableRunErrorActions == [.edit, .tryAgain, .switchModel])
    #expect(state.editableLastMessage?.id == "msg_ask")

    state.items.append(.userText(id: "msg_next", text: "Never mind"))
    #expect(state.actionableRunErrorID == nil, "Prompting again leaves only the record")
    state.items.removeLast()

    state.isAwaitingReply = true
    #expect(state.actionableRunErrorID == nil, "Nothing to act on while a run goes")
    state.isAwaitingReply = false

    // A stop is no failure: nothing to do about it.
    state.items[4] = .runError(id: "msg_reply-error", error: OpenCodeRunError(type: "aborted", message: "Aborted"))
    state.items.removeLast()
    #expect(state.actionableRunErrorID == nil)
  }

  @Test func editIsOfferedOnlyForTheReadersOwnWords() {
    var withImage = state(failedTurn)
    withImage.items.insert(.userImages(id: "msg_ask-images", images: []), at: 2)
    #expect(withImage.editableLastMessage == nil, "An image couldn't come back with the words")
    #expect(withImage.actionableRunErrorActions == [.tryAgain, .switchModel])

    var fromAgent = state(failedTurn)
    fromAgent.items[2] = .userText(id: "msg_ask", text: "Tighten the drawer", source: .session(id: "ses_other"))
    #expect(fromAgent.editableLastMessage == nil)
  }

  @Test func editUndoesTheMessageAndGivesItsWordsBack() async {
    let staged = LockIsolated<[String]>([])
    let store = TestStore(initialState: state(failedTurn, draft: "")) { SessionFeature() } withDependencies: {
      $0.openCodeClient.stageRevert = { _, sessionID, messageID in staged.withValue { $0.append("\(sessionID) \(messageID)") } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.runErrorActionTapped(.edit)) { $0.isUndoingLastMessage = true }
    await store.receive(\.lastMessageUndone) {
      $0.isUndoingLastMessage = false
      $0.session?.revertMessageID = "msg_ask"
    }
    #expect(staged.value == ["ses_1 msg_ask"])
    #expect(store.state.draft == "Tighten the drawer")
    #expect(store.state.undoSnapshot?.restoredDraft == "Tighten the drawer")
    // The message and what followed it give way to one row offering Redo.
    #expect(store.state.visibleItems.map(\.id) == ["msg_earlier", "msg_hello-text-0", "undone-msg_ask"])
    #expect(store.state.actionableRunErrorID == nil)
  }

  @Test func redoBringsBackWhatTheUndoHid() async {
    let cleared = LockIsolated(0)
    var initial = state(failedTurn, draft: "Tighten the drawer")
    initial.session?.revertMessageID = "msg_ask"
    initial.undoSnapshot = .init(restoredDraft: "Tighten the drawer")
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.clearRevert = { _, _ in cleared.withValue { $0 += 1 } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.session?.revertMessageID = nil
      $0.undoSnapshot = nil
    }
    #expect(cleared.value == 1)
    #expect(store.state.draft.isEmpty, "The untouched words leave the composer with the turn back")
    #expect(store.state.visibleItems.map(\.id) == failedTurn.map(\.id))
  }

  @Test func aFailedUndoSaysSoAndChangesNothing() async {
    let store = TestStore(initialState: state(failedTurn)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.stageRevert = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Session is busy", statusCode: 409)
      }
      $0.uuid = .incrementing
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.runErrorActionTapped(.edit))
    await store.receive(\.lastMessageUndone)
    #expect(store.state.session?.revertMessageID == nil)
    #expect(store.state.draft.isEmpty)
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t undo the message: Session is busy"))
  }

  @Test func anotherClientsUndoAndItsCommitReachTheScreen() async {
    let store = TestStore(initialState: state(failedTurn)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        throw OpenCodeClientError(message: "Cancelled")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.revertChanged(sessionID: "ses_1", messageID: "msg_ask", committed: false)) {
      $0.session?.revertMessageID = "msg_ask"
    }
    await store.send(.revertChanged(sessionID: "ses_1", messageID: nil, committed: true)) {
      $0.session?.revertMessageID = nil
      $0.items = Array(self.failedTurn.prefix(2))
    }
    await store.skipInFlightEffects()
  }

  @Test func onlyActionsTheErrorOffersRun() async {
    let store = TestStore(initialState: state(failedTurn)) { SessionFeature() }
    // Compact isn't one of a content filter's actions.
    await store.send(.runErrorActionTapped(.compact))
  }

  @Test func eachKindNamesItsWayForward() {
    func error(_ type: String, _ message: String = "", status: Int? = nil) -> OpenCodeRunError {
      OpenCodeRunError(type: type, message: message, status: status)
    }
    #expect(error("provider.quota").action == .switchModel)
    #expect(error("provider.auth").action == .switchModel)
    #expect(error("provider.invalid-request", "Bad tool schema").action == .edit)
    #expect(error("provider.invalid-request", "This model's maximum context length is 200000 tokens").action == .compact)
    #expect(error("provider.internal", "Overloaded", status: 529).line == "The model is overloaded")
    #expect(error("provider.internal", "Internal server error", status: 500).line == "The provider had a problem")
    #expect(error("provider.timeout").action == .tryAgain)
    #expect(error("something.new").line == "The run stopped with an error")
    #expect(error("permission.rejected").isStop)
  }

  @Test func revertToHereStagesRevertRestoresPromptAndFocusesComposer() async {
    let staged = LockIsolated<[String]>([])
    let hapticsLog = LockIsolated<[String]>([])
    let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
    let items: [OpenCodeTranscriptItem] = [
      .userImages(
        id: "msg_earlier-images",
        images: [OpenCodeImageAttachment(id: "img_1", data: pngData)]
      ),
      .userFiles(
        id: "msg_earlier-files",
        files: [
          OpenCodeTranscriptFile(
            id: "file_pasted",
            name: "Pasted text",
            mime: "text/plain",
            text: "line 1\nline 2"
          ),
          OpenCodeTranscriptFile(
            id: "file_pdf",
            name: "spec.pdf",
            mime: "application/pdf",
            path: "/project/spec.pdf"
          ),
        ]
      ),
      .userText(id: "msg_earlier", text: "Hi"),
      .assistantMarkdown(id: "msg_hello-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello")),
      .userText(id: "msg_ask", text: "Tighten the drawer"),
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "On it")),
    ]
    let store = TestStore(initialState: state(items)) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, sessionID, messageID in
        staged.withValue { $0.append("\(sessionID) \(messageID)") }
      }
    }

    let expectedImageID = UUID(0)
    let expectedPastedID = UUID(1)
    let expectedFileID = UUID(2)
    let expectedRestored = SessionFeature.PendingPrompt(
      messageID: "msg_earlier",
      text: "Hi",
      attachments: [
        OpenCodeOutgoingAttachment(id: expectedImageID, data: pngData, mime: "image/png"),
        PastedText.attachment("line 1\nline 2", id: expectedPastedID),
      ],
      files: [
        ComposerFileAttachment(
          id: expectedFileID,
          uploaded: OpenCodeFileReference(name: "spec.pdf", mime: "application/pdf", path: "/project/spec.pdf")
        ),
      ],
      requestEpoch: 0
    )

    await store.send(.revertToHereTapped("msg_earlier")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_earlier")
      $0.draft = "Hi"
      $0.pendingAttachments = expectedRestored.attachments
      $0.pendingFiles = expectedRestored.files
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Hi",
        priorDraft: "",
        priorLocation: nil,
        attachmentIDs: [expectedImageID, expectedPastedID],
        fileIDs: [expectedFileID]
      )
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    #expect(staged.value == ["ses_1 msg_earlier"])
    #expect(hapticsLog.value == ["confirm"])
    #expect(store.state.visibleItems.map(\.id) == ["undone-msg_earlier"])
  }

  @Test func undoAfterRevertToHereRestoresPriorDraftAndTranscript() async {
    let cleared = LockIsolated(0)
    let hapticsLog = LockIsolated<[String]>([])
    let store = TestStore(initialState: state(failedTurn, draft: "My earlier draft")) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in cleared.withValue { $0 += 1 } }
    }

    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "My earlier draft\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nTighten the drawer",
        priorDraft: "My earlier draft"
      )
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // Reverting an earlier turn before touching the draft replaces the previous
    // revert's words while still preserving the original pre-revert draft.
    await store.send(.revertToHereTapped("msg_earlier")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_earlier")
      $0.draft = "My earlier draft\n\nHi"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nHi",
        priorDraft: "My earlier draft"
      )
      $0.composerFocusRequest = 2
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "My earlier draft"
      $0.undoSnapshot = nil
    }
    await store.receive(\.acceptedTranscriptUpdated)

    #expect(cleared.value == 1)
    #expect(hapticsLog.value == ["confirm", "confirm", "tap"])
    #expect(store.state.visibleItems.map(\.id) == failedTurn.map(\.id))
  }

  @Test func undoLastMessageAlsoPreservesPriorDraftOnRedo() async {
    let store = TestStore(initialState: state(failedTurn, draft: "My earlier draft")) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    await store.send(.runErrorActionTapped(.edit)) { $0.isUndoingLastMessage = true }
    await store.receive(\.lastMessageUndone) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "My earlier draft\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nTighten the drawer",
        priorDraft: "My earlier draft"
      )
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "My earlier draft"
      $0.undoSnapshot = nil
    }
    await store.receive(\.acceptedTranscriptUpdated)
  }

  @Test func revertToHerePrefersRevertedLocationAndUndoRestoresPriorLocation() async {
    let priorSpot = SharedLocation(
      latitude: 37.7749, longitude: -122.4194, accuracy: 10,
      place: "Ferry Building", address: "1 Ferry Building, San Francisco, CA",
      capturedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let revertedSpot = SharedLocation(
      latitude: 37.3349, longitude: -122.00902, accuracy: 12,
      place: "Apple Park", address: "1 Apple Park Way, Cupertino, CA",
      capturedAt: Date(timeIntervalSince1970: 1_800_000_500)
    )
    let attachedAfterRevertSpot = SharedLocation(
      latitude: 37.8024, longitude: -122.4058, accuracy: 8,
      place: "Coit Tower", address: "1 Telegraph Hill Blvd, San Francisco, CA",
      capturedAt: Date(timeIntervalSince1970: 1_800_001_000)
    )
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_loc", text: revertedSpot.prompt(with: "Find coffee nearby")),
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Found one")),
    ]
    var initial = state(items, draft: "My earlier draft")
    initial.pendingLocation = priorSpot

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.location.current = { attachedAfterRevertSpot }
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    await store.send(.revertToHereTapped("msg_loc")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_loc")
      $0.draft = "My earlier draft\n\nFind coffee nearby"
      $0.pendingLocation = revertedSpot
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nFind coffee nearby",
        priorDraft: "My earlier draft",
        restoredLocation: revertedSpot,
        priorLocation: priorSpot
      )
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "My earlier draft"
      $0.pendingLocation = priorSpot
      $0.undoSnapshot = nil
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // When no location was staged before the revert, Undo clears the reverted
    // message's location so it doesn't stay stuck in the composer.
    await store.send(.composerAttachments(.locationRemoved)) {
      $0.pendingLocation = nil
    }
    await store.send(.revertToHereTapped("msg_loc")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_loc")
      $0.draft = "My earlier draft\n\nFind coffee nearby"
      $0.pendingLocation = revertedSpot
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nFind coffee nearby",
        priorDraft: "My earlier draft",
        restoredLocation: revertedSpot,
        priorLocation: nil
      )
      $0.composerFocusRequest = 2
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "My earlier draft"
      $0.pendingLocation = nil
      $0.undoSnapshot = nil
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // Attaching a new location after reverting is preserved on Undo instead
    // of being clobbered by priorLocation.
    await store.send(.revertToHereTapped("msg_loc")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_loc")
      $0.draft = "My earlier draft\n\nFind coffee nearby"
      $0.pendingLocation = revertedSpot
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "My earlier draft\n\nFind coffee nearby",
        priorDraft: "My earlier draft",
        restoredLocation: revertedSpot,
        priorLocation: nil
      )
      $0.composerFocusRequest = 3
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.locationTapped) {
      $0.isLocating = true
    }
    await store.receive(\.locationResponse) {
      $0.isLocating = false
      $0.pendingLocation = attachedAfterRevertSpot
    }
    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "My earlier draft"
      $0.undoSnapshot = nil
    }
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.pendingLocation == attachedAfterRevertSpot)
  }

  @Test func undoSnapshotClearsOnDraftEditQuoteAndCommitFromAnotherClient() async {
    // 1. dropUndone() clears undoSnapshot unconditionally even when revertMessageID is nil.
    var standalone = state(failedTurn, draft: "Tighten the drawer")
    standalone.undoSnapshot = SessionFeature.State.UndoSnapshot(
      restoredDraft: "Tighten the drawer",
      priorDraft: "Earlier"
    )
    standalone.session?.revertMessageID = nil
    standalone.dropUndone()
    #expect(standalone.undoSnapshot == nil)

    // 2. Editing the draft away from restoredDraft clears undoSnapshot immediately.
    var initial = state(failedTurn, draft: "Earlier")
    initial.streamIsHealthy = true
    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in
        OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
      }
      $0.openCodeClient.transcript = { _, _, _ in
        for await _ in AsyncStream<Never>.makeStream().stream {}
        return []
      }
    }

    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "Earlier\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Earlier\n\nTighten the drawer",
        priorDraft: "Earlier"
      )
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Tighten the drawer and add tests"))) {
      $0.draft = "Tighten the drawer and add tests"
      $0.undoSnapshot = nil
    }
    // Even if edited back to match the original restored text later, Undo leaves it alone.
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Earlier\n\nTighten the drawer"))) {
      $0.draft = "Earlier\n\nTighten the drawer"
    }
    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
    }
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.draft == "Earlier\n\nTighten the drawer")

    // 3. Quoting text into the composer clears undoSnapshot.
    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "Earlier\n\nTighten the drawer\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Earlier\n\nTighten the drawer\n\nTighten the drawer",
        priorDraft: "Earlier\n\nTighten the drawer"
      )
      $0.composerFocusRequest = 2
    }
    await store.receive(\.acceptedTranscriptUpdated)

    await store.send(.quoteTextTapped("Hello")) {
      $0.draft = "Earlier\n\nTighten the drawer\n\nTighten the drawer\n\n> Hello\n\n"
      $0.undoSnapshot = nil
      $0.composerFocusRequest = 3
    }
    await store.send(.binding(BindingAction<SessionFeature.State>.allCasePaths.draft.embed("Earlier"))) {
      $0.draft = "Earlier"
    }
    await store.send(.redoTapped)
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // 4. External revert clear (`session.revert.cleared` or session snapshot with nil)
    // and external commit (`committed: true`) restore the untouched pre-revert draft.
    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "Earlier\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Earlier\n\nTighten the drawer",
        priorDraft: "Earlier"
      )
      $0.composerFocusRequest = 4
    }
    await store.receive(\.acceptedTranscriptUpdated)

    let clearedSnapshot = OpenCodeSession(
      id: "ses_1",
      title: "Chat",
      projectID: "p",
      directory: "/project",
      updatedAt: store.state.session!.updatedAt,
      revertMessageID: nil
    )
    await store.send(.sessionSnapshotUpdated(clearedSnapshot)) {
      $0.updateObservedSession(clearedSnapshot)
    }

    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "Earlier\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Earlier\n\nTighten the drawer",
        priorDraft: "Earlier"
      )
      $0.composerFocusRequest = 5
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // Another client commits the revert by sending a message: untouched reverted
    // words leave this composer before `dropUndone()` trims the transcript.
    await store.send(.revertChanged(sessionID: "ses_1", messageID: nil, committed: true)) {
      $0.setRevertMessageID(nil)
      $0.draft = "Earlier"
      $0.undoSnapshot = nil
      $0.items = Array(self.failedTurn.prefix(2))
    }
    await store.receive(\.refreshRequested) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .invalidation)
    }
    await store.skipInFlightEffects()
  }

  @Test func revertToHereBlocksUnrestorableInlineBinaryAttachment() async {
    let staged = LockIsolated<[String]>([])
    let hapticsLog = LockIsolated<[String]>([])
    let inlinePDF = OpenCodeTranscriptFile(id: "msg_pdf-file-0", name: "inline.pdf", mime: "application/pdf")
    let items: [OpenCodeTranscriptItem] = [
      .userFiles(id: "msg_pdf-files", files: [inlinePDF]),
      .userText(id: "msg_pdf", text: "Summarize this PDF"),
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Done")),
    ]
    let initial = state(items)
    #expect(initial.restoredPrompt(for: "msg_pdf", uuid: .incrementing) == nil)
    let entry = TranscriptEntry.build(from: items).first!
    #expect(TranscriptUserMessage(entry: entry)?.canRestoreToComposer == false)

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, sessionID, messageID in
        staged.withValue { $0.append("\(sessionID) \(messageID)") }
      }
    }

    await store.send(.revertToHereTapped("msg_pdf"))
    #expect(staged.value.isEmpty)
    #expect(hapticsLog.value.isEmpty)
  }

  @Test func failedRevertPlaysErrorReadsCouldntRevertAndLeavesTranscriptWhole() async {
    let hapticsLog = LockIsolated<[String]>([])
    let store = TestStore(initialState: state(failedTurn, draft: "Untouched")) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Session is busy", statusCode: 409)
      }
    }

    await store.send(.revertToHereTapped("msg_earlier")) {
      $0.isUndoingLastMessage = true
    }
    // While in flight, the transcript is never half-removed.
    #expect(store.state.visibleItems.map(\.id) == failedTurn.map(\.id))

    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.items.append(.info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t revert: Session is busy"))
    }

    #expect(hapticsLog.value == ["confirm", "error"])
    #expect(store.state.session?.revertMessageID == nil)
    #expect(store.state.draft == "Untouched")
    #expect(store.state.composerFocusRequest == 0)
  }

  @Test func revertToHereIsDisabledWhileWorkingOrWhenFlagIsOffOrForNonUserMessages() async {
    let hapticsLog = LockIsolated<[String]>([])
    let staged = LockIsolated<[String]>([])
    var initial = state(failedTurn)
    initial.items.append(.userText(id: "msg_agent", text: "From subagent", source: .session(id: "ses_child")))
    initial.items.append(.userText(id: "msg_pending", text: "Still sending"))
    initial.optimisticPromptIDs.insert("msg_pending")
    initial.isAwaitingReply = true

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, sessionID, messageID in
        staged.withValue { $0.append("\(sessionID) \(messageID)") }
      }
    }

    // Disabled while Working (`isRunning == true`).
    await store.send(.revertToHereTapped("msg_earlier"))
    #expect(staged.value.isEmpty)
    #expect(hapticsLog.value.isEmpty)

    // Disabled on optimistic/pending or agent-authored messages even when idle.
    var idleState = initial
    idleState.isAwaitingReply = false
    let idleStore = TestStore(initialState: idleState) {
      SessionFeature()
    } withDependencies: {
      $0.haptics = .recording(hapticsLog)
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, sessionID, messageID in
        staged.withValue { $0.append("\(sessionID) \(messageID)") }
      }
    }
    await idleStore.send(.revertToHereTapped("msg_pending"))
    await idleStore.send(.revertToHereTapped("msg_agent"))
    #expect(staged.value.isEmpty)
    #expect(hapticsLog.value.isEmpty)
  }

  @Test func inFlightPageRefreshDoesNotClobberRevertMessageID() async {
    var initial = state(failedTurn, draft: "Earlier")
    initial.refresh = SessionFeature.State.Refresh(id: 1, reason: .open)

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    // 1. A revert lands while a `.page` refresh (whose `getSession` read nil
    // before the revert) is still in flight.
    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_ask")
      $0.draft = "Earlier\n\nTighten the drawer"
      $0.undoSnapshot = SessionFeature.State.UndoSnapshot(
        restoredDraft: "Earlier\n\nTighten the drawer",
        priorDraft: "Earlier"
      )
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    var staleNilRead = store.state.session!
    staleNilRead.revertMessageID = nil
    await store.send(
      .refreshResponse(
        sessionID: "ses_1",
        requestID: 1,
        .success(SessionFeature.AuthoritativeRefresh(
          observed: staleNilRead,
          items: failedTurn,
          scope: .page,
          observedIsRead: true
        ))
      )
    ) {
      $0.refresh = nil
      $0.initialTranscriptIsFresh = true
    }
    await store.receive(\.acceptedTranscriptUpdated)
    #expect(store.state.session?.revertMessageID == "msg_ask")
    #expect(store.state.draft == "Earlier\n\nTighten the drawer")
    #expect(store.state.undoSnapshot != nil)

    // 2. An Undo (`redoTapped`) lands while another `.page` refresh (whose
    // `getSession` read the stale non-nil `revertMessageID`) is in flight.
    var withSecondRefresh = store.state
    withSecondRefresh.refresh = SessionFeature.State.Refresh(id: 2, reason: .watchdog)
    let secondStore = TestStore(initialState: withSecondRefresh) {
      SessionFeature()
    } withDependencies: {
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    await secondStore.send(.redoTapped)
    await secondStore.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "Earlier"
      $0.undoSnapshot = nil
    }
    await secondStore.receive(\.acceptedTranscriptUpdated)

    var staleRevertRead = secondStore.state.session!
    staleRevertRead.revertMessageID = "msg_ask"
    await secondStore.send(
      .refreshResponse(
        sessionID: "ses_1",
        requestID: 2,
        .success(SessionFeature.AuthoritativeRefresh(
          observed: staleRevertRead,
          items: failedTurn,
          scope: .page,
          observedIsRead: true
        ))
      )
    ) {
      $0.refresh = nil
    }
    await secondStore.receive(\.acceptedTranscriptUpdated)
    #expect(secondStore.state.session?.revertMessageID == nil)
    #expect(secondStore.state.draft == "Earlier")
  }

  @Test func undoSnapshotAndUploadedFilesSurviveSessionSwitchFamilySwitchAndRelaunch() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appending(component: "RunErrorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let firstPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let pngData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
    let items: [OpenCodeTranscriptItem] = [
      .userImages(
        id: "msg_earlier-images",
        images: [OpenCodeImageAttachment(id: "img_1", data: pngData)]
      ),
      .userFiles(
        id: "msg_earlier-files",
        files: [
          OpenCodeTranscriptFile(
            id: "file_pdf",
            name: "spec.pdf",
            mime: "application/pdf",
            path: "/project/spec.pdf"
          ),
        ]
      ),
      .userText(id: "msg_earlier", text: "Hi"),
      .assistantMarkdown(id: "msg_hello-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello")),
      .userText(id: "msg_ask", text: "Tighten the drawer"),
      .assistantMarkdown(id: "msg_reply-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "On it")),
    ]

    let sibling = OpenCodeSession(
      id: "ses_2",
      title: "Subagent",
      projectID: "p",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 1_000),
      parentID: "ses_1"
    )
    var initial = state(items, draft: "Earlier")
    initial.session?.updatedAt = Date(timeIntervalSince1970: 1_000)
    initial.familySessions = [initial.session!, sibling]
    initial.familyRootID = "ses_1"
    initial.familyTranscriptCache = ["ses_1": items, "ses_2": []]

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.composerPersistence = firstPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.openCodeClient.stageRevert = { _, _, _ in }
      $0.openCodeClient.clearRevert = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in sibling }
      $0.openCodeClient.transcript = { _, _, _ in
        for await _ in AsyncStream<Never>.makeStream().stream {}
        return []
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        for await _ in AsyncStream<Never>.makeStream().stream {}
        return .init(permissions: [], forms: [])
      }
      $0.openCodeClient.pendingInputs = { _, _ in
        for await _ in AsyncStream<Never>.makeStream().stream {}
        return []
      }
      $0.openCodeClient.runningShells = { _, _ in
        for await _ in AsyncStream<Never>.makeStream().stream {}
        return []
      }
    }

    let expectedImageID = UUID(0)
    let expectedFileID = UUID(1)
    let expectedAttachments = [OpenCodeOutgoingAttachment(id: expectedImageID, data: pngData, mime: "image/png")]
    let expectedFiles = [
      ComposerFileAttachment(
        id: expectedFileID,
        uploaded: OpenCodeFileReference(name: "spec.pdf", mime: "application/pdf", path: "/project/spec.pdf")
      ),
    ]
    let expectedSnapshot = SessionFeature.State.UndoSnapshot(
      restoredDraft: "Earlier\n\nHi",
      priorDraft: "Earlier",
      attachmentIDs: [expectedImageID],
      fileIDs: [expectedFileID]
    )

    await store.send(.revertToHereTapped("msg_earlier")) {
      $0.isUndoingLastMessage = true
    }
    await store.receive(\.messageReverted) {
      $0.isUndoingLastMessage = false
      $0.setRevertMessageID("msg_earlier")
      $0.draft = "Earlier\n\nHi"
      $0.pendingAttachments = expectedAttachments
      $0.pendingFiles = expectedFiles
      $0.undoSnapshot = expectedSnapshot
      $0.composerFocusRequest = 1
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // 1. Switch to a sibling in the family and back: `familySessions` keeps
    // `revertMessageID` and `familyDrafts` preserves `undoSnapshot`.
    await store.send(.familyPicked("ses_2")) {
      $0.familyTranscriptCache["ses_1"] = items
      $0.session = sibling
      $0.items = []
      $0.currentModel = nil
      $0.runWorkGeneration = 1
      $0.draft = ""
      $0.pendingAttachments = []
      $0.pendingFiles = []
      $0.undoSnapshot = nil
      $0.historyGeneration = 1
      $0.earlierHistoryGeneration = 1
      $0.requestLoadAttempt = .initial
      $0.pendingWorkPollSeconds = 2
    }
    await store.receive(\.refreshRequested) {
      $0.nextRefreshID = 1
      $0.refresh = .init(id: 1, reason: .open)
    }
    await store.receive(.jobsResponse(sessionID: "ses_2", .success([])))

    await store.send(.familyPicked("ses_1")) {
      var restoredSession = initial.session!
      restoredSession.revertMessageID = "msg_earlier"
      $0.familyTranscriptCache["ses_2"] = []
      $0.session = restoredSession
      $0.items = items
      $0.newMessagesBaseline = Set(items.map(\.id))
      $0.runWorkGeneration = 2
      $0.draft = "Earlier\n\nHi"
      $0.pendingAttachments = expectedAttachments
      $0.pendingFiles = expectedFiles
      $0.undoSnapshot = expectedSnapshot
      $0.historyGeneration = 2
      $0.earlierHistoryGeneration = 2
      $0.refresh = nil
      $0.requestLoadAttempt = .initial
    }
    await store.receive(\.refreshRequested) {
      $0.nextRefreshID = 2
      $0.refresh = .init(id: 2, reason: .open)
    }
    await store.receive(.jobsResponse(sessionID: "ses_1", .success([])))
    await store.skipInFlightEffects()
    // From here this store only supplies a snapshot. Its pending-work poll
    // sleeps for real, so a slow run sees another poll tick before the end.
    store.exhaustivity = .off(showSkippedAssertions: false)

    // 2. Capture SwitchSnapshot (with equal `updatedAt`) and flush persistence to disk,
    // then restore into a fresh relaunched store: `revertMessageID`, `undoSnapshot`,
    // and uploaded files all survive, and Undo removes the reverted items cleanly.
    let switchSnapshot = try #require(SessionFeature.SwitchSnapshot(store.state))
    await firstPersistence.flush()

    let relaunchedPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    var relaunchedState = state(items, draft: "")
    relaunchedState.session?.updatedAt = Date(timeIntervalSince1970: 1_000)
    relaunchedState.session?.revertMessageID = nil
    relaunchedState.initialTranscriptRequestIsExternal = true
    switchSnapshot.restore(into: &relaunchedState)
    #expect(relaunchedState.session?.revertMessageID == "msg_earlier")

    let relaunchedStore = TestStore(initialState: relaunchedState) {
      SessionFeature()
    } withDependencies: {
      $0.composerPersistence = relaunchedPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.dictation.prepare = {}
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    let expectedRelaunchedFiles = [
      ComposerFileAttachment(
        ComposerStagedFile(
          id: expectedFileID,
          name: "spec.pdf",
          mime: "application/pdf",
          size: 0,
          url: FileManager.default.temporaryDirectory.appending(component: "spec.pdf")
        ),
        status: .uploaded(path: "/project/spec.pdf")
      ),
    ]

    await relaunchedStore.send(.task) {
      $0.draft = "Earlier\n\nHi"
      $0.pendingAttachments = expectedAttachments
      $0.pendingFiles = expectedRelaunchedFiles
      $0.undoSnapshot = expectedSnapshot
    }

    await relaunchedStore.send(.redoTapped)
    await relaunchedStore.receive(\.redone) {
      $0.setRevertMessageID(nil)
      $0.draft = "Earlier"
      $0.pendingAttachments = []
      $0.pendingFiles = []
      $0.undoSnapshot = nil
    }
    await relaunchedStore.receive(\.acceptedTranscriptUpdated)
  }

  @Test func revertAndRedoCancelInFlightEffectsAndGuardAgainstRunningSession() async {
    let revertGate = AsyncStream<Void>.makeStream()
    let clearGate = AsyncStream<Void>.makeStream()

    var initial = state(failedTurn, draft: "Earlier")
    initial.setRevertMessageID("msg_ask")
    initial.refresh = nil

    let store = TestStore(initialState: initial) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in
        for await _ in revertGate.stream { break }
      }
      $0.openCodeClient.clearRevert = { _, _ in }
    }

    // 1. `revertToHereTapped` starts a cancellable `CancelID.revert` effect, and
    // `redoTapped` cancels it in flight while resetting `isUndoingLastMessage`.
    await store.send(.revertToHereTapped("msg_earlier")) {
      $0.isUndoingLastMessage = true
    }
    await store.send(.redoTapped) {
      $0.isUndoingLastMessage = false
    }
    revertGate.continuation.yield()
    revertGate.continuation.finish()
    await store.receive(\.redone) {
      $0.setRevertMessageID(nil)
    }
    await store.receive(\.acceptedTranscriptUpdated)

    // 2. Sending a message cancels an in-flight `redoTapped` (`CancelID.revert`).
    var sendState = state(failedTurn, draft: "Send now")
    sendState.setRevertMessageID("msg_ask")
    sendState.refresh = nil
    let sendStore = TestStore(initialState: sendState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.clearRevert = { _, _ in
        for await _ in clearGate.stream { break }
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }

    await sendStore.send(.redoTapped)
    await sendStore.send(.sendTapped) {
      let oldSignal = $0.workingRunSignal
      $0.setRevertMessageID(nil)
      $0.items = Array(self.failedTurn.prefix(2)) + [
        .userText(id: "msg_00000000000100000000000000", text: "Send now"),
      ]
      $0.draft = ""
      $0.runWorkGeneration = 1
      $0.isAwaitingReply = true
      $0.nextPromptRequestEpoch = 1
      $0.promptStates["msg_00000000000100000000000000"] = .init(requestEpoch: 1, admission: .sent)
      $0.optimisticPromptIDs = ["msg_00000000000100000000000000"]
      $0.lastSentItemID = "msg_00000000000100000000000000"
      $0.sendGeneration = 1
      $0.updateWorkingRun(from: oldSignal)
    }
    clearGate.continuation.yield()
    clearGate.continuation.finish()
    await sendStore.receive(\.promptAdmitted) {
      $0.promptStates["msg_00000000000100000000000000"]?.admission = .admitted
    }

    // 3. `messageReverted` and `lastMessageUndone` are ignored when `isRunning`
    // or when `isUndoingLastMessage` is false.
    var runningState = state(failedTurn, draft: "Untouched")
    runningState.isUndoingLastMessage = true
    runningState.isExternallyActive = true
    let guardStore = TestStore(initialState: runningState) {
      SessionFeature()
    }
    let dummyRestored = SessionFeature.PendingPrompt(
      messageID: "msg_ask",
      text: "Tighten the drawer",
      attachments: [],
      requestEpoch: 0
    )
    await guardStore.send(.messageReverted(sessionID: "ses_1", messageID: "msg_ask", restored: dummyRestored, nil)) {
      $0.isUndoingLastMessage = false
    }
    #expect(guardStore.state.session?.revertMessageID == nil)
    #expect(guardStore.state.draft == "Untouched")

    await guardStore.send(.lastMessageUndone(sessionID: "ses_1", messageID: "msg_ask", text: "Tighten the drawer", nil))
    #expect(guardStore.state.session?.revertMessageID == nil)
    #expect(guardStore.state.draft == "Untouched")
  }

  @Test func slashCommandSentWhileRevertIsStagingCancelsTheRevert() async {
    let stageGate = AsyncStream<Void>.makeStream()
    let idleGate = AsyncStream<Void>.makeStream()
    let commandSent = LockIsolated(0)
    let command = OpenCodeAutocompleteCommand(name: "review", description: "Review changes")
    var initial = state(failedTurn, draft: "/review check")
    initial.autocomplete.chips = [ComposerAutocompleteChip(id: UUID(0), item: .command(command))]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.stageRevert = { _, _, _ in
        for await _ in stageGate.stream { break }
      }
      $0.openCodeClient.sendCommand = { _, _, _, _, _, _ in commandSent.withValue { $0 += 1 } }
      $0.openCodeClient.waitForIdle = { _, _ in for await _ in idleGate.stream { break } }
      $0.openCodeClient.getSession = { _, _ in
        OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
    }

    await store.send(.revertToHereTapped("msg_ask")) {
      $0.isUndoingLastMessage = true
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    #expect(!store.state.isUndoingLastMessage)

    stageGate.continuation.yield()
    stageGate.continuation.finish()
    idleGate.continuation.finish()
    await store.finish()

    #expect(commandSent.value == 1)
    #expect(store.state.session?.revertMessageID == nil)
    #expect(store.state.undoSnapshot == nil)
    #expect(store.state.draft == "")
  }
}
