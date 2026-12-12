import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// D-31 B: a pending request's panel grows out of the composer, and the
/// composer's row is your own answer.
@MainActor
struct RequestAnswerTests {
  private let session = OpenCodeSession(id: "ses_answer", title: "Answer", projectID: "proj", directory: "/tmp/answer", updatedAt: .now)

  private func form(_ id: String = "frm_answer", fields: String) -> OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"\#(id)","sessionID":"ses_answer","title":"Questions","metadata":{"kind":"question"},"fields":\#(fields)}"#.utf8))
  }

  private var slack: OpenCodeFormRequest {
    form(fields: #"[{"key":"q0","type":"string","title":"Send in Slack","description":"May I bring Slack forward?","options":[{"value":"Bring Slack forward","label":"Bring Slack forward"},{"value":"Draft it instead","label":"Draft it instead"}],"custom":true}]"#)
  }

  private var twoQuestions: OpenCodeFormRequest {
    form(fields: #"[{"key":"q0","type":"string","title":"Interface","description":"Which?","options":[{"value":"Native","label":"Native"}],"custom":true},{"key":"q1","type":"multiselect","title":"Notes","description":"Which notes?","options":[{"value":"Parking","label":"Parking"}],"custom":true}]"#)
  }

  private let shell = OpenCodePermissionRequest(id: "per_answer", sessionID: "ses_answer", action: "shell", resources: ["rm -rf .lab-output"], save: ["rm *"])

  private func state(draft: String = "", forms: [OpenCodeFormRequest] = [], permissions: [OpenCodePermissionRequest] = [], answering: Bool = true) -> SessionFeature.State {
    var state = SessionFeature.State(server: .init(url: "http://127.0.0.1:4105", username: "", password: ""), session: session, cachedItems: [])
    state.draft = draft
    state.formRequests = forms
    state.permissionRequests = permissions
    for form in forms { state.formAnswers[form.id] = form.defaultAnswers }
    if answering { state.beginAnswering() }
    return state
  }

  @Test func aRequestTakesTheComposerAndGivesItBackAsItWas() async {
    let store = TestStore(initialState: state(draft: "Half a message", answering: false)) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [slack]))))
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.parkedComposer?.text == "Half a message")
    #expect(store.state.draft == "")
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: false, isCustom: false))
    // Saved elsewhere, the session keeps its own message, not the answer.
    #expect(store.state.sessionComposer.text == "Half a message")

    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Bring Slack forward")))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(!store.state.isAnsweringRequest)
    #expect(store.state.draft == "Half a message")
  }

  @Test func typingInTheBarAnswersAndTheMarkSetsItAside() async {
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "Text them I’m 10 minutes out")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Text them I’m 10 minutes out"))
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: true, isCustom: true))
    // A choice wins; the words stay in the bar, set aside.
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Draft it instead")))
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: true, isCustom: false))
    #expect(store.state.draft == "Text them I’m 10 minutes out")
    // The mark takes them back as the answer, and sets them aside again.
    await store.send(.requestCustomMarkTapped)
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Text them I’m 10 minutes out"))
    await store.send(.requestCustomMarkTapped)
    #expect(store.state.formAnswers[slack.id]?["q0"] == nil)
    #expect(store.state.requestBar?.isReady == false)
  }

  @Test func dictatingInTheBarAnswersAndItsSendSends() async {
    var initial = state(forms: [slack])
    // The composer's held mic, recording; its words show in the scope bar.
    initial.dictationPhase = .recording
    initial.dictationHold = .init(text: "", isLocked: true)
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictationUpdated("Draft it and I’ll post it after lunch", recording: initial.dictationRecording))
    #expect(store.state.dictationHold?.text == "Draft it and I’ll post it after lunch")
    // The bar's ↑: the last words land, then the answer goes.
    await store.send(.dictationSendTapped)
    await store.send(.dictationStopped(errorMessage: nil, recording: store.state.dictationRecording))
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Draft it and I’ll post it after lunch"))
    // Bound to the request it was recorded for.
    await store.receive(\.requestBarSent)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Draft it and I’ll post it after lunch")])
    #expect(!store.state.isAnsweringRequest)
  }

  @Test func denyingWithTheBarsWordsIsOneStep() async {
    var initial = state(permissions: [shell])
    initial.draft = "Write the new run to .lab-output/run-2"
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyPermission = { _, _, _, reply, message in
        sent.withValue { $0.append("\(reply.rawValue):\(message ?? "nil")") }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.requestBar == .decline(.deny))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["reject:Write the new run to .lab-output/run-2"])
    // The composer comes back empty: the reason went with the denial.
    #expect(store.state.draft == "")
  }

  @Test func questionsPageAndEachPageKeepsItsWords() async {
    let store = TestStore(initialState: state(forms: [twoQuestions])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.requestBar?.isLast == false)
    // Send waits for an answer, then moves on.
    await store.send(.sendTapped)
    #expect(store.state.questionPageIndices[twoQuestions.id] ?? 0 == 0)
    await store.send(\.binding.draft, "My own way")
    await store.send(.sendTapped)
    #expect(store.state.questionPageIndices[twoQuestions.id] == 1)
    #expect(store.state.draft == "")
    #expect(store.state.requestBar == .answer(multiple: true, isLast: true, ready: false, isCustom: false))
    await store.send(.formValueChanged(formID: twoQuestions.id, key: "q1", value: .strings(["Parking"])))
    await store.send(\.binding.draft, "Sam: tree nuts")
    #expect(store.state.formAnswers[twoQuestions.id]?["q1"] == .strings(["Parking", "Sam: tree nuts"]))
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 0))
    #expect(store.state.draft == "My own way")
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 1))
    #expect(store.state.draft == "Sam: tree nuts")
  }

  @Test func closeDismissesAtOnceWithTheBarsWords() async {
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelForm = { _, _, _, message in sent.withValue { $0.append(message ?? "nil") } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["nil"])
    #expect(!store.state.isAnsweringRequest)
  }

  @Test func aDictatedMessageOnItsWayIsNeverAnAnswer() async {
    // The words finish into the draft to be sent just as a request lands:
    // they stay the message, and the request waits for them.
    var initial = state(draft: "", answering: false)
    initial.dictationPhase = .finishing(send: .steer)
    initial.dictationHold = .init(text: "Ship it", isLocked: true)
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: []))))
    #expect(!store.state.isAnsweringRequest)
    await store.send(.dictationStopped(errorMessage: nil, recording: initial.dictationRecording))
    #expect(!store.state.isAnsweringRequest)
    #expect(store.state.dictationSendPending)
    await store.receive(\.deferredSendReady)
    // Unsent behind the request (as before), it waits with the message.
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.parkedComposer?.text == "Ship it")
    #expect(store.state.permissionRequests.map(\.id) == [shell.id])
  }

  // MARK: The parked message is a composer of its own

  private func file(_ name: String, id: Int = 1, status: ComposerFileAttachment.Status = .uploading(sent: 0)) -> ComposerFileAttachment {
    ComposerFileAttachment(
      ComposerStagedFile(id: UUID(id), name: name, mime: "application/pdf", size: 100, url: URL(filePath: "/nonexistent/\(name)")),
      status: status
    )
  }

  @Test func anUploadFinishingWhileParkedLandsAndItsMessageGoesAfter() async {
    var initial = state(draft: "Report attached", forms: [slack], answering: false)
    initial.pendingFiles = [file("Report.pdf")]
    initial.sendAfterUploads = .steer
    initial.beginAnswering()
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.fileUploadFinished(id: UUID(1), .success("/tmp/u/Report.pdf")))
    #expect(store.state.parkedComposer?.files.first?.status == .uploaded(path: "/tmp/u/Report.pdf"))
    // The message waits while the bar answers.
    #expect(store.state.sendAfterUploads == .steer)
    #expect(sent.value.isEmpty)
    await store.send(.requestResponseFinished(sessionID: session.id, requestID: slack.id, nil))
    #expect(!store.state.isAnsweringRequest)
    await store.receive(\.deferredSendReady)
    await store.receive(\.promptAdmitted)
    #expect(sent.value == ["Report attached"])
  }

  @Test func anUploadFailingWhileParkedFailsThereAndStopsTheWaitingSend() async {
    var initial = state(draft: "Report attached", forms: [slack], answering: false)
    initial.pendingFiles = [file("Report.pdf")]
    initial.sendAfterUploads = .steer
    initial.beginAnswering()
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.fileUploadFinished(id: UUID(1), .failure(OpenCodeClientError(message: "HTTP 500", statusCode: 500))))
    #expect(store.state.parkedComposer?.files.first?.isFailed == true)
    #expect(store.state.sendAfterUploads == nil)
  }

  @Test func aShareWhileAnsweringWaitsWithTheMessageAndUploads() async {
    var initial = state(draft: "Half a message", forms: [slack])
    let staged = ComposerStagedFile(id: UUID(7), name: "Shot.pdf", mime: "application/pdf", size: 10, url: URL(filePath: "/nonexistent/Shot.pdf"))
    initial.absorb(SharedComposerDraft(text: "From Safari", files: [staged]))
    #expect(initial.draft == "", "The answer bar stays as it was")
    #expect(initial.parkedComposer?.text == "Half a message\n\nFrom Safari" || initial.parkedComposer?.text.hasSuffix("From Safari") == true)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in
        AsyncThrowingStream { $0.yield(.finished(path: "/tmp/u/Shot.pdf")); $0.finish() }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queuedUploadsStarted)
    await store.receive(\.fileUploadFinished)
    #expect(store.state.parkedComposer?.files.first?.status == .uploaded(path: "/tmp/u/Shot.pdf"))
    #expect(store.state.pendingFiles.isEmpty)
  }

  @Test func aLocationAskedForTheMessageWaitsWithIt() async {
    var initial = state(forms: [slack])
    initial.isLocating = true
    let place = SharedLocation(latitude: 1, longitude: 2, capturedAt: Date(timeIntervalSince1970: 0))
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelForm = { _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.locationResponse(.success(place)))
    #expect(store.state.parkedComposer?.location == place)
    #expect(store.state.pendingLocation == nil)
    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(store.state.pendingLocation == place, "Giving the composer back keeps the location")
  }

  @Test func anImportFinishingWhileAnsweringWaitsWithTheMessage() async {
    let store = TestStore(initialState: state(draft: "Half a message", forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.uploadFile = { _, _, _, _ in AsyncThrowingStream { $0.finish() } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let photo = OpenCodeOutgoingAttachment(id: UUID(9), data: Data([1]), mime: "image/png", name: "Photo.png")
    await store.send(.attachmentAdded(photo))
    #expect(store.state.pendingAttachments.isEmpty, "Never part of the answer")
    #expect(store.state.parkedComposer?.attachments == [photo])
    let staged = ComposerStagedFile(id: UUID(10), name: "Notes.zip", mime: "application/zip", size: 10, url: URL(filePath: "/nonexistent/Notes.zip"))
    await store.send(.filesStaged([staged]))
    #expect(store.state.pendingFiles.isEmpty)
    #expect(store.state.parkedComposer?.files.map(\.id) == [UUID(10)])
    #expect(store.state.sessionComposer.attachments == [photo], "Saved with the session on a switch")
  }

  @Test func aPreparedPhotoBatchFinishingWhileAnsweringWaitsWithTheMessage() async {
    let photos = [1, 2].map {
      OpenCodeOutgoingAttachment(data: Data([UInt8($0)]), mime: "image/jpeg")
    }
    let store = TestStore(initialState: state(draft: "Half a message", forms: [slack])) {
      SessionFeature()
    }
    await store.send(.composerAttachments(.attachmentLanded(photos[0]))) {
      $0.parkedComposer?.attachments = [photos[0]]
    }
    await store.send(.composerAttachments(.attachmentLanded(photos[1]))) {
      $0.parkedComposer?.attachments = photos
    }
    #expect(store.state.pendingAttachments.isEmpty)
    #expect(store.state.sessionComposer.attachments == photos)
    await store.finish()
  }

  @Test func wordsKeptAsADraftWhileAnsweringWaitWithTheMessage() {
    var answering = state(draft: "Half a message", forms: [slack])
    answering.keepAsDraft(.init(text: "Dictated words"))
    #expect(answering.draft == "")
    #expect(answering.parkedComposer?.text.hasSuffix("Dictated words") == true)
  }

  // MARK: Dictation and the answer

  @Test func cancellingAHeldRecordingLeavesTheChoiceAsItWas() async {
    var initial = state(forms: [slack])
    initial.formAnswers[slack.id]?["q0"] = .string("Bring Slack forward")
    initial.dictationPhase = .recording
    initial.dictationHold = .init(text: "")
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.dictationUpdated("Actually draft it", recording: initial.dictationRecording))
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Bring Slack forward"), "A held mic's words stay in its bar")
    await store.send(.micPressCancelled)
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Bring Slack forward"))
    #expect(store.state.draft == "")
    #expect(store.state.requestBar == .answer(multiple: false, isLast: true, ready: true, isCustom: false))
  }

  @Test func pagingDuringALockedRecordingKeepsItsWordsOnTheirPage() async {
    var initial = state(forms: [twoQuestions])
    initial.dictationPhase = .recording
    initial.dictationHold = .init(text: "Native, mostly", isLocked: true)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.dictation.cancel = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 1))
    #expect(!store.state.hasLiveDictation)
    #expect(store.state.draft == "")
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 0))
    #expect(store.state.draft == "Native, mostly")
  }

  @Test func closeDuringALockedRecordingSendsItsWordsAsTheReason() async {
    var initial = state(forms: [slack])
    initial.dictationPhase = .recording
    initial.dictationHold = .init(text: "I’ll post it myself", isLocked: true)
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelForm = { _, _, _, message in sent.withValue { $0.append(message ?? "nil") } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestDismissTapped)
    #expect(!store.state.hasLiveDictation)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["I’ll post it myself"])
  }

  @Test func returnSendsTheChosenAnswerWithoutRewritingIt() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    var initial = state(forms: [slack])
    initial.formAnswers[slack.id]?["q0"] = .string("Bring Slack forward")
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    // The text view appends Return's newline, then the view sends Return.
    await store.send(\.binding.draft, "\n")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Bring Slack forward"))
    await store.send(.returnKeyTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Bring Slack forward")])
  }

  @Test func returnAfterTypingSendsTheTypedAnswer() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "Text them")
    await store.send(\.binding.draft, "Text them\n")
    await store.send(.returnKeyTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Text them")])
  }

  @Test func returnKeyWhenOffKeepsNewlineInAnswerBarAndCommandReturnSendsAnswer() async {
    @Shared(.returnKeySends) var returnKeySends
    #expect(!returnKeySends)
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "Line one")
    await store.send(\.binding.draft, "Line one\n")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Line one\n"))
    await store.send(.returnKeyTapped)
    #expect(sent.value == nil)
    await store.send(\.binding.draft, "Line one\nLine two")
    await store.send(.commandReturnTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Line one\nLine two")])
  }

  @Test func shiftReturnThenTextThenReturnSubmitsMultiLineAnswer() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    var initial = state(forms: [slack])
    initial.formAnswers[slack.id]?["q0"] = .string("Bring Slack forward")
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(\.binding.draft, "First line")
    // ⇧↩ records the non-send newline draft before the binding updates.
    await store.send(.nonSendNewlineInserted("First line\n"))
    await store.send(\.binding.draft, "First line\n")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("First line\n"))
    #expect(store.state.answerBarBaseline == "First line\n")
    // Even if Return were dispatched on that newline, it does not submit.
    await store.send(.returnKeyTapped)
    #expect(sent.value == nil)

    // Typing the second line and pressing Return submits the full multi-line answer.
    await store.send(\.binding.draft, "First line\nSecond line")
    await store.send(\.binding.draft, "First line\nSecond line\n")
    await store.send(.returnKeyTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("First line\nSecond line")])
  }

  @Test func shiftReturnThenBackspaceThenChoosingChipAndReturnKeepsTheChoice() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // ⇧↩ inserts a newline, then Backspace removes it: baseline and formAnswers clear.
    await store.send(.nonSendNewlineInserted("\n"))
    await store.send(\.binding.draft, "\n")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("\n"))
    await store.send(\.binding.draft, "")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string(""))
    #expect(store.state.answerBarBaseline == "")

    // Choosing a chip and pressing Return keeps the chosen chip.
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Bring Slack forward")))
    await store.send(\.binding.draft, "\n")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Bring Slack forward"))
    await store.send(.returnKeyTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Bring Slack forward")])
  }

  @Test func commandReturnAnswersRequestWhileParkedUploadIsLoading() async {
    let stagedFile = ComposerStagedFile(
      id: UUID(1),
      name: "clip.mov",
      mime: "video/quicktime",
      size: 100,
      url: URL(filePath: "/nonexistent/clip.mov")
    )
    var initial = state(draft: "Message waiting on upload", answering: false)
    initial.pendingFiles = [ComposerFileAttachment(stagedFile)]
    initial.sendAfterUploads = .steer
    let sent = LockIsolated<[String: OpenCodeFormValue]?>(nil)
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in sent.setValue(answer) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [slack]))))
    #expect(store.state.isAnsweringRequest)
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Bring Slack forward")))
    await store.send(.commandReturnTapped)
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["q0": .string("Bring Slack forward")])
  }

  @Test func anAnswersRecordingNeverFollowsToAnotherSession() {
    var answering = state(forms: [slack])
    answering.dictationPhase = .recording
    answering.dictationHold = .init(text: "My own answer", isLocked: true)
    answering.dictationPress = 4
    let carried = answering.carriedDictation
    #expect(carried?.isAnswer == true)
    var next = SessionFeature.State(
      server: answering.server,
      session: .init(id: "ses_other", title: "Other", projectID: "proj", directory: "/tmp/other", updatedAt: .now),
      cachedItems: []
    )
    next.draft = "Typed there"
    next.adoptDictation(carried!)
    #expect(next.dictationPhase == .idle)
    #expect(next.dictationHold == nil)
    #expect(next.draft == "Typed there")
    #expect(next.discardedDictation == .init(recording: answering.dictationRecording, press: 4))
  }

  @Test func aMessageRecordingCarriedOntoAnAnsweringScreenEndsTheAnswerFirst() {
    var recording = state(draft: "", answering: false)
    recording.dictationPhase = .recording
    recording.dictationHold = .init(text: "Ship it", isLocked: true)
    var next = state(draft: "Typed there", forms: [slack])
    #expect(next.isAnsweringRequest)
    next.adoptDictation(recording.carriedDictation!)
    // The words are a message: the request waits for them.
    #expect(!next.isAnsweringRequest)
    #expect(next.dictationHold?.isLocked == true)
    #expect(!next.wantsRequestDock)
  }

  @Test func aMessageFinalizingToSendGoesAsAMessageBeforeTheRequestDocks() async {
    var initial = state(draft: "", answering: false)
    initial.sendingDictation = .init(
      recording: 2, draft: .init(text: "Ship it"), delivery: .steer, sessionID: session.id
    )
    initial.dictationRecording = 3
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: []))))
    #expect(!store.state.isAnsweringRequest, "The request waits for the message")
    await store.send(.dictationStopped(errorMessage: nil, recording: 2))
    await store.receive(\.promptAdmitted)
    #expect(sent.value == ["Ship it"])
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.parkedComposer?.text == "")
  }

  @Test func aDictatedAnswerWhoseRequestWentSendsNothing() async {
    // The bar's ↑ ends in a send bound to the request it answered…
    var answering = state(draft: "Half a message", forms: [slack], answering: false)
    answering.beginAnswering()
    answering.dictationPhase = .finishing(send: .steer)
    answering.dictationHold = .init(text: "Draft it", isLocked: true)
    let bound = TestStore(initialState: answering) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    bound.exhaustivity = .off(showSkippedAssertions: false)
    await bound.send(.dictationStopped(errorMessage: nil, recording: answering.dictationRecording))
    await bound.receive(.requestBarSent(requestID: slack.id))
    await bound.receive(\.requestResponseFinished)

    // …so landing after that request went (answered elsewhere, the message
    // back in the composer), or once another took its place, sends nothing.
    var gone = state(draft: "Half a message", answering: false)
    gone.formRequests = []
    let store = TestStore(initialState: gone) { SessionFeature() }
    await store.send(.requestBarSent(requestID: slack.id))
    var other = state(permissions: [shell])
    other.draft = "Not for this one"
    let replaced = TestStore(initialState: other) { SessionFeature() }
    await replaced.send(.requestBarSent(requestID: slack.id))
  }

  @Test func restoringASnapshotAnswersFromTheFirstFrame() {
    let saved = SessionFeature.SwitchSnapshot(state(forms: [slack]))!
    var screen = state(draft: "Typed before", answering: false)
    saved.restore(into: &screen)
    #expect(screen.isAnsweringRequest)
    #expect(screen.parkedComposer?.text == "Typed before")
    #expect(screen.requestBar != nil)
    // Catch Up giving its composer back lands with the message.
    screen.restoreDraft(.init(text: "From Catch Up"))
    #expect(screen.parkedComposer?.text == "From Catch Up")
    #expect(screen.draft == "")
    // Without a request, it's the composer.
    var plain = state(draft: "", answering: false)
    plain.restoreDraft(.init(text: "From Catch Up"))
    #expect(plain.draft == "From Catch Up")
  }

  @Test func requestDockFeatureReducesSelectionPagingAndAnswerEditsExhaustively() async {
    let store = TestStore(
      initialState: RequestDockFeature.State(
        permissionRequests: [shell],
        formRequests: [twoQuestions],
        formAnswers: [twoQuestions.id: twoQuestions.defaultAnswers],
        requestErrors: [twoQuestions.id: "Required"],
        requestFailures: [twoQuestions.id: .reply]
      )
    ) {
      RequestDockFeature()
    }

    await store.send(.reviewRequestSelected(shell.id)) {
      $0.selectedRequestID = shell.id
    }
    await store.send(.reviewRequestSelected(twoQuestions.id)) {
      $0.selectedRequestID = twoQuestions.id
    }
    await store.send(.questionPageChanged(requestID: twoQuestions.id, index: 1)) {
      $0.questionPageIndices[twoQuestions.id] = 1
    }
    await store.send(.formValueChanged(formID: twoQuestions.id, key: "q1", value: .strings(["Parking"]))) {
      $0.formAnswers[twoQuestions.id]?["q1"] = .strings(["Parking"])
      $0.requestErrors[twoQuestions.id] = nil
      $0.requestFailures.removeValue(forKey: twoQuestions.id)
    }
  }

  @Test func aDockedQuestionFoldsToItsBarAndBackExhaustively() async {
    let store = TestStore(
      initialState: RequestDockFeature.State(
        permissionRequests: [shell],
        formRequests: [twoQuestions],
        formAnswers: [twoQuestions.id: twoQuestions.defaultAnswers]
      )
    ) {
      RequestDockFeature()
    }
    await store.send(.collapseChanged(requestID: twoQuestions.id, collapsed: true)) {
      $0.collapsedRequestIDs = [twoQuestions.id]
    }
    // Already folded, a permission (its Allow would hide), or gone: nothing.
    await store.send(.collapseChanged(requestID: twoQuestions.id, collapsed: true))
    await store.send(.collapseChanged(requestID: shell.id, collapsed: true))
    await store.send(.collapseChanged(requestID: "frm_gone", collapsed: true))
    await store.send(.collapseChanged(requestID: twoQuestions.id, collapsed: false)) {
      $0.collapsedRequestIDs = []
    }
  }

  @Test func aFoldedQuestionStaysFoldedAcrossASwitchUntilItSettles() async {
    var left = state(forms: [twoQuestions])
    left.requestDock.collapsedRequestIDs = [twoQuestions.id]
    let saved = SessionFeature.SwitchSnapshot(left)!
    #expect(saved.collapsedRequests == [twoQuestions.id])
    var screen = state(answering: false)
    saved.restore(into: &screen)
    #expect(screen.requestDock.collapsedRequestIDs == [twoQuestions.id])

    // Answered elsewhere, its fold goes with it, in the snapshot and on screen.
    var pruned = saved
    pruned.pruneRequests { $0.id == twoQuestions.id }
    #expect(pruned.collapsedRequests.isEmpty)
    screen.pruneRequests(removing: { $0.id == twoQuestions.id })
    #expect(screen.requestDock.collapsedRequestIDs.isEmpty)
  }

  @Test func aFailedSendsReasonFitsItsOneLine() {
    #expect(RequestErrorLine.brief("The server returned HTTP 500.") == "HTTP 500")
    #expect(RequestErrorLine.brief("Request timed out.") == "Request timed out")
    #expect(RequestErrorLine("Couldn’t send answer", detail: OpenCodeClientError.unreachableMessage).detail == nil)
  }

  @Test func aFailedAnswerTurnsSendIntoRetryAndTheBarSendsItAgain() async {
    let attempts = LockIsolated(0)
    let slack = slack
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ throws(OpenCodeClientError) in
        if attempts.withValue({ $0 += 1; return $0 }) == 1 {
          throw OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in
        .init(permissions: [], forms: attempts.value < 2 ? [slack] : [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Draft it instead")))
    await store.send(.requestCollapseChanged(requestID: slack.id, collapsed: true))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(store.state.requestDock.dockReplyFailed)
    #expect(store.state.requestErrors[slack.id] == OpenCodeClientError.unreachableMessage)
    // Still docked, unfolded to show the error, the answer kept and the bar ready.
    #expect(store.state.isAnsweringRequest)
    #expect(store.state.requestDock.collapsedRequestIDs.isEmpty)
    #expect(store.state.requestBar?.isReady == true)

    await store.send(.sendTapped)
    #expect(!store.state.requestDock.dockReplyFailed)
    await store.receive(\.requestResponseFinished)
    #expect(attempts.value == 2)
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.requestDock.collapsedRequestIDs.isEmpty)
    #expect(!store.state.isAnsweringRequest)
  }

  @Test func aFailedDismissalReadsAsOneAndLeavesSendAlone() async {
    let slack = slack
    let store = TestStore(initialState: state(forms: [slack])) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelForm = { _, _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: [slack]) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Draft it instead")))
    await store.send(.requestCollapseChanged(requestID: slack.id, collapsed: true))
    await store.send(.requestDismissTapped)
    await store.receive(\.requestResponseFinished)
    #expect(store.state.requestDock.requestFailures == [slack.id: .dismissal])
    #expect(!store.state.requestDock.dockReplyFailed)
    #expect(store.state.requestDock.replyFailureTitle(slack.id, isForm: true) == "Couldn’t dismiss request")
    // Folded, it opens to show the line.
    #expect(store.state.requestDock.collapsedRequestIDs.isEmpty)
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.formRequests.map(\.id) == [slack.id])
  }

  @Test func anAnswerTheServerHadAlreadySettledStaysUntilDismissedLocally() async {
    let slack = slack
    let sends = LockIsolated(0)
    let dismissals = LockIsolated(0)
    var initial = state(forms: [slack])
    initial.familySessions = [session]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ throws(OpenCodeClientError) in
        sends.withValue { $0 += 1 }
        throw OpenCodeClientError(message: "Already answered elsewhere", statusCode: 409, requestSettled: true)
      }
      $0.openCodeClient.cancelForm = { _, _, _, _ in dismissals.withValue { $0 += 1 } }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Draft it instead")))
    await store.send(.sendTapped)
    await store.receive(\.requestResponseFinished)
    #expect(store.state.requestDock.requestFailures == [slack.id: .settled])
    #expect(!store.state.requestDock.dockReplyFailed)
    #expect(store.state.requestDock.replyFailureTitle(slack.id, isForm: true) == "Couldn’t send answer")
    // The refresh no longer lists it, but it stays with its error and words.
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.formRequests.map(\.id) == [slack.id])
    #expect(store.state.requestErrors[slack.id] == "Already answered elsewhere")
    #expect(store.state.formAnswers[slack.id]?["q0"] == .string("Draft it instead"))
    // An edit keeps the error, and nothing sends again.
    await store.send(.formValueChanged(formID: slack.id, key: "q0", value: .string("Bring Slack forward")))
    #expect(store.state.requestErrors[slack.id] == "Already answered elsewhere")
    await store.send(.sendTapped)
    #expect(sends.value == 1)
    // × clears it here, with no DELETE.
    await store.send(.requestDismissTapped)
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.requestDock.requestFailures.isEmpty)
    #expect(dismissals.value == 0)
  }

  @Test func aFoldedFormsValidationErrorUnfoldsIt() async throws {
    let required = form("frm_required", fields: #"[{"key":"answer","type":"string","title":"Name","required":true}]"#)
    let store = TestStore(initialState: state(forms: [required])) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestCollapseChanged(requestID: required.id, collapsed: true))
    await store.send(.formSubmitTapped(required.id))
    #expect(store.state.requestErrors[required.id] != nil)
    #expect(store.state.requestDock.collapsedRequestIDs.isEmpty)
  }

  @Test func aSubagentsFoldedQuestionStaysFoldedWhenOpened() throws {
    let server = OpenCodeServer(url: "https://stack.example", username: "", password: "")
    let root = OpenCodeSession(id: "root", title: "root", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), parentID: nil)
    let child = OpenCodeSession(id: "child", title: "child", projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 20), parentID: "root")
    let question = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_child","sessionID":"child","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","title":"A","options":[{"value":"x","label":"x"}]},{"key":"q1","type":"string","title":"B","options":[{"value":"y","label":"y"}]}]}"#.utf8))
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, child], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [])
    home.sessionDetail?.familySessions = [root, child]
    home.sessionDetail?.formRequests = [question]
    home.sessionDetail?.formAnswers = [question.id: question.defaultAnswers]
    home.sessionDetail?.questionPageIndices = [question.id: 1]
    home.sessionDetail?.requestDock.collapsedRequestIDs = [question.id]

    home.pushSubagent(child)
    let detail = try #require(home.subagentStack.last)
    #expect(detail.formRequests.map(\.id) == [question.id])
    #expect(detail.requestDock.collapsedRequestIDs == [question.id])
    #expect(detail.questionPageIndices == [question.id: 1])
    // Docked and folded in its first state: its screen mounts on the bar,
    // and the dock draws that fold from its first pass (#359,
    // `RequestDockGlassTests`).
    #expect(detail.isAnsweringRequest)
    #expect(detail.dockRequestID == question.id)
  }

  @Test func thePanelGestureResets() {
    let gesture = RequestPanelGesture()
    gesture.isTracking = true
    #expect(gesture.isTracking)
    #expect(gesture.takeFollows())
    // A still finger keeps holding; only the drag's end or a reset lets go.
    gesture.reset()
    #expect(!gesture.isTracking)
    gesture.settling(to: 1)
    #expect(gesture.takeFollows())
    gesture.reset()
    #expect(!gesture.takeFollows())
    gesture.presented = 0.5
    #expect(gesture.isMidway)
    gesture.presented = 1
    #expect(!gesture.isMidway)
  }

  @Test func theKeyboardsSwipeYieldsToTheDockedPanel() {
    #expect(SessionView.composerSwipeYields(requestPanelTracking: true))
    #expect(SessionView.composerSwipeYields(requestPanelBottom: 600, start: CGPoint(x: 100, y: 500)))
    #expect(!SessionView.composerSwipeYields(requestPanelBottom: 600, start: CGPoint(x: 100, y: 700)))
    #expect(!SessionView.composerSwipeYields(start: CGPoint(x: 100, y: 500)))
  }

  @Test func theFoldFollowsTheFingerAndSettlesPastItsThreshold() {
    #expect(RequestCollapse.progress(start: 0, translation: 50, travel: 200) == 0.25)
    #expect(RequestCollapse.progress(start: 1, translation: 40, travel: 200) == 1)
    #expect(RequestCollapse.progress(start: 1, translation: -300, travel: 200) == 0)
    // Open: past 30% folds, short of it snaps back; a flick goes its way.
    #expect(RequestCollapse.settlesCollapsed(progress: 0.35, velocity: 0, startedCollapsed: false, threshold: 0.3, flick: 700))
    #expect(!RequestCollapse.settlesCollapsed(progress: 0.2, velocity: 0, startedCollapsed: false, threshold: 0.3, flick: 700))
    #expect(RequestCollapse.settlesCollapsed(progress: 0.1, velocity: 900, startedCollapsed: false, threshold: 0.3, flick: 700))
    #expect(!RequestCollapse.settlesCollapsed(progress: 0.5, velocity: -900, startedCollapsed: false, threshold: 0.3, flick: 700))
    // Folded: dragged up past 30% opens.
    #expect(!RequestCollapse.settlesCollapsed(progress: 0.6, velocity: 0, startedCollapsed: true, threshold: 0.3, flick: 700))
    #expect(RequestCollapse.settlesCollapsed(progress: 0.8, velocity: 0, startedCollapsed: true, threshold: 0.3, flick: 700))
    // The settle carries on at the finger's speed, in distances per second.
    #expect(RequestCollapse.settleVelocity(400, from: 0.5, to: 1, travel: 200) == 4)
    #expect(RequestCollapse.remaining(twoQuestions, answers: ["q0": .string("Native")]) == 1)
  }

  @Test func inlineRequestBarMultilineDictationKeepsTopAscendersAndPinsToTheEndWithoutStep() async throws {
    let font = UIFont.preferredFont(forTextStyle: .body)
    let lineStride = ceil(font.lineHeight + max(0, font.leading))

    var text = ""
    var isFocused = false
    let makeInput = { (currentText: String) in
      ComposerTextInput(
        text: Binding(get: { currentText }, set: { text = $0 }),
        isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
        expanded: false,
        textStyle: .body,
        topInset: ComposerTextInput.expandedTopInset,
        onImagePaste: { _ in },
        lineLimit: 4,
        accessibilityLabel: "Reason"
      )
      .frame(width: 245)
    }

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let host = UIHostingController(rootView: makeInput(text))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()

    func findTextView(in root: UIView) -> ImagePasteTextView? {
      if let tv = root as? ImagePasteTextView { return tv }
      for child in root.subviews {
        if let found = findTextView(in: child) { return found }
      }
      return nil
    }

    let textView = try #require(findTextView(in: host.view))
    #expect(abs(textView.bounds.height - lineStride) <= 0.5, "Single-line inline RequestBar matches the TextKit line stride")

    // Dictating 10 sentences into a permission's 4-line inline RequestBar caps
    // at 4 full line fragments (`4 * lineStride`) and pins to the bottom on the
    // very first layout pass without clipping top-line ascenders or stepping later.
    let multiline = (1...10)
      .map { "Dictated sentence number \($0) keeps the composer growing." }
      .joined(separator: " ") + "\nFinal dictated line"
    text = multiline
    host.rootView = makeInput(multiline)
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()

    #expect(textView.isScrollEnabled)
    #expect(abs(textView.bounds.height - lineStride * 4) <= 0.5, "4-line inline cap fits 4 full TextKit line fragments")

    let firstOffsetY = textView.contentOffset.y
    let expectedBottom = max(-textView.adjustedContentInset.top, textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom)
    #expect(abs(firstOffsetY - expectedBottom) <= 0.5, "Pins to the true bottom on the first layout pass")

    if let tlm = textView.textLayoutManager {
      var visibleLines: [CGRect] = []
      tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
        for line in fragment.textLineFragments {
          let frame = line.typographicBounds.offsetBy(
            dx: fragment.layoutFragmentFrame.minX,
            dy: fragment.layoutFragmentFrame.minY
          )
          if frame.maxY > textView.bounds.minY + 1, frame.minY < textView.bounds.maxY - 1 {
            visibleLines.append(frame)
          }
        }
        return true
      }
      #expect(visibleLines.count == 4, "Exactly 4 lines occupy the 4-line viewport")
      if let topVisible = visibleLines.first, let bottomVisible = visibleLines.last {
        #expect(topVisible.minY >= textView.bounds.minY - 0.5, "Top visible line's ascenders are never clipped above bounds.minY")
        #expect(bottomVisible.maxY <= textView.bounds.maxY + 0.5, "Final dictated line sits completely inside the viewport")
      }
    }

    // A later layout pass (such as when `settledRecording` finishes 320 ms later)
    // must not step `contentOffset.y` by more than 1.5 pt.
    try await Task.sleep(for: .milliseconds(350))
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    #expect(abs(textView.contentOffset.y - firstOffsetY) <= 1.5, "No delayed scroll step after dictation stops")

    // Appending another dictated line while already pinned at the bottom must
    // re-measure `contentSize.height` before comparing and advance to the new line.
    let appended = multiline + "\nAnother dictated line at the tail"
    text = appended
    host.rootView = makeInput(appended)
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    #expect(textView.contentOffset.y >= firstOffsetY + lineStride - 1.5, "Appended line advances contentOffset.y on the first layout pass")

    // Large drafts (> 4,000 UTF-16 units) lay out the tail in reverse and pin to the bottom.
    let longDraft = String(repeating: "Dictated benchmark line for reverse tail layout check.\n", count: 85) + "Tail sentinel line"
    #expect((longDraft as NSString).length > 4_000)
    text = longDraft
    host.rootView = makeInput(longDraft)
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    let longBottom = max(-textView.adjustedContentInset.top, textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom)
    #expect(abs(textView.contentOffset.y - longBottom) <= 1.0, "4,000+ UTF-16 draft pins to the tail")
  }

  @Test func disabledQuestionBarTrailingControlHasReadableLightContrast() {
    let disabled = ComposerTrailingControl.send(enabled: false)
    let lightTraits = UITraitCollection(userInterfaceStyle: .light)
    let resolved = UIColor(disabled.foreground).resolvedColor(with: lightTraits)
    var white: CGFloat = 0
    var alpha: CGFloat = 0
    resolved.getWhite(&white, alpha: &alpha)
    #expect(alpha >= 0.55, "Disabled Send/Next foreground uses secondaryLabel in light mode so it stays legible over secondarySystemFill")
  }

  @Test func requestBarDictationFoldAndUnfoldTraceHasNoStepOrOpaqueControlCollision() async throws {
    let store = Store(initialState: state(permissions: [shell])) {
      SessionFeature()
    } withDependencies: {
      $0.date = .constant(.now)
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.getSession = { [session] _, _ in session }
      $0.openCodeClient.contextUsage = { _, _ in .inconclusive }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [shell], forms: []) }
      $0.dictation.prepare = {}
      $0.dictation.begin = { 0 }
      $0.dictation.start = { _ in AsyncThrowingStream { _ in } }
      $0.dictation.stop = { _ in }
      $0.dictation.cancel = { _ in }
    }

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let host = UIHostingController(rootView: SessionView(store: store))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(100))

    func findTextView(in root: UIView) -> ImagePasteTextView? {
      if let tv = root as? ImagePasteTextView { return tv }
      for child in root.subviews {
        if let found = findTextView(in: child) { return found }
      }
      return nil
    }

    func effectiveAlpha(of view: UIView, in window: UIWindow) -> CGFloat {
      var alpha: CGFloat = 1
      var current: CALayer? = view.layer
      while let node = current {
        let presentation = node.presentation() ?? node
        alpha *= CGFloat(presentation.opacity)
        if presentation.isHidden { return 0 }
        if node === window.layer { break }
        current = node.superlayer
      }
      return alpha
    }

    let textView = try #require(findTextView(in: host.view))
    let initialFrame = try #require(textView.superview).convert(textView.frame, to: window)
    #expect(effectiveAlpha(of: textView, in: window) >= 0.99)

    // Start dictation and lock it; trace frame-by-frame geometry to ensure the
    // inline field does not jump horizontally by 34 pt or step vertically > 1.5 pt,
    // and fades out cleanly under the dictation bar.
    store.send(.micPressBegan)
    store.send(.micPressLocked)
    let dictated = (1...8)
      .map { "Dictated sentence number \($0) keeps the composer growing." }
      .joined(separator: " ") + "\nFinal dictated line"
    store.send(.dictationUpdated(dictated, recording: store.dictationRecording))

    var prevMinX = initialFrame.minX
    var prevMaxY = initialFrame.maxY
    for _ in 0..<26 {
      try await Task.sleep(for: .milliseconds(16))
      host.view.layoutIfNeeded()
      let current = try #require(textView.superview).convert(textView.frame, to: window)
      #expect(abs(current.minX - prevMinX) <= 1.5, "Inline RequestBar text field never jumps horizontally during dictation fold")
      #expect(abs(current.maxY - prevMaxY) <= 1.5, "Inline RequestBar text field bottom never steps > 1.5 pt during dictation fold")
      prevMinX = current.minX
      prevMaxY = current.maxY
    }
    #expect(effectiveAlpha(of: textView, in: window) <= 0.05, "Folded RequestBar field is transparent while dictation is active")

    // Stop dictation into the RequestBar and trace every frame across the unfold
    // and the 320 ms `settledRecording` settle window.
    store.send(.dictationInsertTapped)
    store.send(.dictationStopped(errorMessage: nil, recording: store.dictationRecording))
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    #expect(effectiveAlpha(of: textView, in: window) < 0.25, "Unfolding RequestBar never pops in opaque on the first frame while the dictation bar is still leaving")

    // The last line as laid out (the end-of-text caret), not `contentSize`:
    // TextKit 2 refines its estimated content height between layout passes
    // (it reads 88 pt tall mid-unfold while the line itself stays put), so a
    // sample landing mid-refinement read a step that never reached the screen.
    func lastLineBottomY() -> CGFloat {
      let caret = textView.caretRect(for: textView.endOfDocument)
      return textView.convert(CGPoint(x: 0, y: caret.maxY), to: window).y
    }
    var prevBottomTextY = lastLineBottomY()
    for _ in 0..<28 {
      try await Task.sleep(for: .milliseconds(16))
      host.view.layoutIfNeeded()
      let current = try #require(textView.superview).convert(textView.frame, to: window)
      let bottomTextY = lastLineBottomY()
      #expect(abs(current.minX - prevMinX) <= 1.5, "Inline RequestBar text field never jumps horizontally during dictation unfold")
      #expect(abs(current.maxY - prevMaxY) <= 1.5, "Inline RequestBar text field bottom never steps > 1.5 pt during dictation unfold")
      #expect(abs(bottomTextY - prevBottomTextY) <= 1.5, "Dictated last line stays pinned in window space with no step > 1.5 pt across unfold and settle")
      prevMinX = current.minX
      prevMaxY = current.maxY
      prevBottomTextY = bottomTextY
    }
    #expect(effectiveAlpha(of: textView, in: window) >= 0.99, "Unfolded RequestBar settles fully opaque")
  }
}
