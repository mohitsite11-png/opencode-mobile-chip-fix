import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct RequestReviewTests {
  private var session: OpenCodeSession {
    .init(id: "ses_review", title: "Review", projectID: "proj", directory: "/tmp/review", updatedAt: .now)
  }
  private func decodeForm(_ json: String) -> OpenCodeFormRequest {
    try! JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(json.utf8))
  }
  /// A question the agent asked, as current V2 sends it: a form.
  private func question(
    _ id: String = "frm_review",
    sessionID: String = "ses_review",
    metadataExtra: String = ""
  ) -> OpenCodeFormRequest {
    decodeForm(
      #"{"id":"\#(id)","sessionID":"\#(sessionID)","title":"Questions","metadata":{"kind":"question"\#(metadataExtra)},"fields":[{"key":"q0","type":"string","title":"Approach","description":"Which approach?","options":[{"value":"Native","label":"Native"}],"custom":true}]}"#
    )
  }
  private var request: OpenCodeFormRequest { question() }
  private var state: SessionFeature.State {
    var state = SessionFeature.State(server: .init(url: "http://127.0.0.1:4105", username: "", password: ""), session: session, cachedItems: [])
    state.formRequests = [request]
    state.formAnswers[request.id] = ["q0": .string("Native")]
    state.selectedRequestID = request.id
    state.activePicker = .requests
    return state
  }

  @Test func successfulReplyCannotBeResubmittedThroughStalePoll() async {
    let pending = OpenCodePendingRequests(permissions: [], forms: [request])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in pending }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil))
    #expect(store.state.activePicker == nil)
    #expect(store.state.selectedRequestID == nil)
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.activePicker == nil)
    #expect(store.state.selectedRequestID == nil)
    // An unimplemented network dependency fails the test if a second reply is attempted.
    await store.send(.formSubmitTapped(request.id))
  }

  @Test func successfulReplyDismissesReviewWhileOtherRequestsRemainPending() async {
    let permission = OpenCodePermissionRequest(id: "per_pending", sessionID: session.id, action: "shell", resources: ["git status"], save: nil)
    var initial = state
    initial.permissionRequests = [permission]
    let pending = OpenCodePendingRequests(permissions: [permission], forms: [request])
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in pending }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil))
    #expect(store.state.activePicker == nil)
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.reviewRequestIDs == [permission.id])
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.activePicker == nil)
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.reviewRequestIDs == [permission.id])
    // The dock moves on to what's still waiting.
    #expect(store.state.dockRequestID == permission.id)
  }

  @Test func successfulReplyDoesNotDismissUnrelatedPicker() async {
    var initial = state
    initial.activePicker = .model
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil))
    #expect(store.state.activePicker == .model)
    #expect(store.state.selectedRequestID == nil)
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.activePicker == .model)
  }

  @Test func expiredRequestLeavesTheDockWithoutClaimingSuccess() async {
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: []))))
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.dockRequestID == nil)
    #expect(store.state.activePicker == nil)
    #expect(store.state.completedRequestIDs.isEmpty)
    await store.send(.formSubmitTapped(request.id))
  }

  @Test func newRequestDocksWithoutOpeningASheet() async {
    var initial = state
    initial.formRequests = []
    initial.activePicker = nil
    initial.selectedRequestID = nil
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let snapshot = OpenCodePendingRequests(permissions: [], forms: [request])
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(snapshot)))
    #expect(store.state.activePicker == nil)
    #expect(store.state.dockRequestID == request.id)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(snapshot)))
    #expect(store.state.activePicker == nil)
  }

  @Test func settledRetryFailureIsVisibleEvenWithoutPendingRequests() async {
    var initial = state
    initial.formRequests = []
    initial.selectedRequestID = nil
    initial.activePicker = nil
    initial.requestLoadAttempt = .reconnect
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .failure(.init(message: "Could not load requests"))))
    #expect(store.state.requestLoadError == "Could not load requests")
  }

  @Test func modernQuestionFormDocksAndKeepsItsToolIdentity() async throws {
    let form = question("frm_question", metadataExtra: #","tool":{"messageID":"msg_1","id":"call_1"}"#)
    var initial = state
    initial.formRequests = []
    initial.activePicker = nil
    initial.selectedRequestID = nil
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [form]))))
    #expect(form.isQuestion)
    #expect(store.state.activePicker == nil)
    #expect(store.state.dockRequestID == form.id)
    #expect(store.state.reviewRequestIDs == [form.id])
  }

  @Test func failureRetainsAnswerAndIsNotClearedByImmediateRefresh() async {
    let pending = OpenCodePendingRequests(permissions: [], forms: [request])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in pending }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestResponseFinished(sessionID: session.id, requestID: request.id, .init(message: "Offline")))
    #expect(store.state.activePicker == .requests)
    #expect(store.state.selectedRequestID == request.id)
    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.activePicker == .requests)
    #expect(store.state.selectedRequestID == request.id)
    #expect(store.state.formAnswers[request.id] == ["q0": .string("Native")])
    #expect(store.state.requestErrors[request.id] == "Offline")
    #expect(store.state.requestDock.requestFailures == [request.id: .reply])
    #expect(store.state.completedRequestIDs.isEmpty)
  }

  @Test func settledReplyAndStalePollPruneOnlyRequestsNoLongerPending() async {
    let other = question("frm_other")
    var initial = state
    initial.formRequests = [request, other]
    initial.formAnswers[other.id] = ["q0": .string("Keep me")]
    initial.questionPageIndices = [request.id: 0, other.id: 0]
    initial.requestErrors[request.id] = "Offline"
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil))
    #expect(store.state.formAnswers == [other.id: ["q0": .string("Keep me")]])
    #expect(store.state.questionPageIndices == [other.id: 0])
    #expect(store.state.requestErrors.isEmpty)

    await store.receive(\.pendingRequestsResponse)
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.formAnswers.isEmpty)
    #expect(store.state.questionPageIndices.isEmpty)
  }

  @Test func typedNumbersReadMidEntryTextAndLocaleSeparators() {
    let us = Locale(identifier: "en_US")
    let de = Locale(identifier: "de_DE")
    let fr = Locale(identifier: "fr_FR")
    #expect(OpenCodeFormValue.typedNumber("1.", locale: us) == .number(1))
    #expect(OpenCodeFormValue.typedNumber("1.5", locale: us) == .number(1.5))
    #expect(OpenCodeFormValue.typedNumber("1,234.5", locale: us) == .number(1234.5))
    #expect(OpenCodeFormValue.typedNumber("1,", locale: de) == .number(1))
    #expect(OpenCodeFormValue.typedNumber("1.234,5", locale: de) == .number(1234.5))
    #expect(OpenCodeFormValue.typedNumber(1234.5.formatted(.number.locale(fr)), locale: fr) == .number(1234.5))
    #expect(OpenCodeFormValue.typedNumber(1234.5.formatted()) == .number(1234.5))
    #expect(OpenCodeFormValue.typedNumber("", locale: us) == nil)
    #expect(OpenCodeFormValue.typedNumber("abc", locale: us) == nil)
  }

  @Test func inFlightAnswersCannotBeEditedOrSubmittedAgain() async {
    var initial = state
    initial.respondingRequestIDs = [request.id]
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.formValueChanged(formID: request.id, key: "q0", value: .string("Changed")))
    await store.send(.formSubmitTapped(request.id))
    await store.send(.formCancelTapped(request.id))
    await store.send(.formCancelTapped(request.id, message: "Not now"))
  }

  @Test func alwaysAllowRequiresServerSuppliedSavePatterns() async {
    let permission = OpenCodePermissionRequest(id: "per_1", sessionID: session.id, action: "shell", resources: ["git status"], save: nil)
    var initial = state
    initial.permissionRequests = [permission]
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.permissionReplyTapped(permission.id, .always))
  }

  @Test func keyboardSendCannotTurnAPendingAnswerIntoChatInput() async {
    var initial = state
    initial.draft = "Yes, you may"
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.sendTapped)
  }

  @Test func globalFormCompletionIsRetiredLikeSessionForms() async throws {
    let form = decodeForm(#"{"id":"frm_global","sessionID":"global","title":"Confirm","fields":[{"key":"confirm","type":"boolean"}]}"#)
    var initial = state
    initial.formRequests = [form]
    initial.selectedRequestID = form.id
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.requestResponseFinished(sessionID: "global", requestID: form.id, nil))
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.completedRequestIDs.contains(form.id))
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.activePicker == nil)
    await store.receive(\.pendingRequestsResponse)
  }

  @Test func globalMcpFormSubmitsAndDismissesInSessionDirectoryAndLabelsServer() async throws {
    let mcpForm = decodeForm(#"""
      {"id":"frm_mcp","sessionID":"global","title":"context7 is requesting input","metadata":{"kind":"mcp-elicitation","server":"context7","message":"How would you like to continue?"},"fields":[{"key":"mode","type":"string","title":"How would you like to continue?","options":[{"value":"anon","label":"Continue anonymously with smaller limits"}]}]}
      """#)
    let plainGlobal = decodeForm(#"{"id":"frm_signin","sessionID":"global","title":"Sign in","fields":[{"key":"token","type":"string","title":"Token"}]}"#)
    let child = OpenCodeSession(id: "ses_child", title: "UI checks", projectID: "proj", directory: "/tmp/review", updatedAt: .now, parentID: session.id)

    #expect(
      RequestDockAnswer.caption(
        mcpForm.title,
        sessionID: mcpForm.sessionID,
        mcpServer: mcpForm.mcpServer,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == "context7 is requesting input"
    )
    #expect(
      RequestDockAnswer.caption(
        "Sign in",
        sessionID: mcpForm.sessionID,
        mcpServer: mcpForm.mcpServer,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == "context7 · Sign in"
    )
    #expect(
      RequestDockAnswer.caption(
        "",
        sessionID: mcpForm.sessionID,
        mcpServer: mcpForm.mcpServer,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == "context7"
    )
    #expect(
      RequestDockAnswer.caption(
        plainGlobal.title,
        sessionID: plainGlobal.sessionID,
        mcpServer: plainGlobal.mcpServer,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == "Sign in"
    )
    #expect(
      RequestDockAnswer.origin(
        for: mcpForm,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == "context7"
    )
    #expect(
      RequestDockAnswer.origin(
        for: plainGlobal,
        currentSessionID: session.id,
        familySessions: [session, child]
      ) == nil
    )

    var initial = dockState
    initial.formRequests = [mcpForm, plainGlobal]
    initial.formAnswers = [mcpForm.id: ["mode": .string("anon")], plainGlobal.id: ["token": .string("secret")]]
    #expect(initial.waitingSessionIDs.isEmpty)
    #expect(initial.transcriptSubagents["global"] == nil)

    let recordedCalls = LockIsolated<[String]>([])
    let firstRefreshStarted = AsyncStream<Void>.makeStream()
    let firstRefreshCancelled = AsyncStream<Void>.makeStream()
    let refreshAttempt = LockIsolated(0)

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        let directory = FormLocationDirectory.current ?? "nil"
        recordedCalls.withValue { $0.append("reply:\(sessionID):\(formID):\(directory)") }
        #expect(answer == ["mode": .string("anon")])
      }
      $0.openCodeClient.cancelForm = { _, sessionID, formID, message in
        let directory = FormLocationDirectory.current ?? "nil"
        recordedCalls.withValue { $0.append("cancel:\(sessionID):\(formID):\(directory):\(message ?? "nil")") }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, directory throws(OpenCodeClientError) in
        #expect(directory == "/tmp/review")
        let count = refreshAttempt.withValue { $0 += 1; return $0 }
        if count == 1 {
          firstRefreshStarted.continuation.yield()
          await withTaskCancellationHandler {
            try? await Task.sleep(for: .seconds(60))
          } onCancel: {
            firstRefreshCancelled.continuation.yield()
          }
          return .init(permissions: [], forms: [])
        }
        return .init(permissions: [], forms: [])
      }
    }

    await store.send(.formSubmitTapped(mcpForm.id)) {
      $0.respondingRequestIDs = [mcpForm.id]
    }
    await store.receive(.requestResponseFinished(sessionID: "global", requestID: mcpForm.id, nil)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [mcpForm.id]
      $0.formRequests = [plainGlobal]
      $0.formAnswers = [plainGlobal.id: ["token": OpenCodeFormValue.string("secret")]]
      $0.beginAnswering()
    }
    for await _ in firstRefreshStarted.stream { break }

    await store.send(.formCancelTapped(plainGlobal.id, message: " Skip token ")) {
      $0.respondingRequestIDs = [plainGlobal.id]
    }
    await store.receive(.requestResponseFinished(sessionID: "global", requestID: plainGlobal.id, nil, dismissal: true)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [mcpForm.id, plainGlobal.id]
      $0.formRequests = []
      $0.formAnswers = [:]
      $0.endAnswering()
    }
    for await _ in firstRefreshCancelled.stream { break }
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }

    #expect(recordedCalls.value == [
      "reply:global:frm_mcp:/tmp/review",
      "cancel:global:frm_signin:/tmp/review:Skip token",
    ])
  }

  // MARK: The dock

  /// A docked request, as it arrives: nothing selected, no sheet.
  private var dockState: SessionFeature.State {
    var state = state
    state.selectedRequestID = nil
    state.activePicker = nil
    return state
  }

  private var shellDockState: SessionFeature.State {
    var initial = dockState
    initial.formRequests = []
    initial.formAnswers = [:]
    initial.permissionRequests = [shell]
    return initial
  }

  private var threeQuestions: OpenCodeFormRequest {
    decodeForm(#"""
    {"id":"frm_three","sessionID":"ses_review","title":"Questions","metadata":{"kind":"question"},"fields":[
      {"key":"q0","type":"string","title":"Send in Slack","description":"May I bring Slack forward?","options":[{"value":"Bring Slack forward","label":"Bring Slack forward"}],"custom":true},
      {"key":"q1","type":"multiselect","title":"Menu notes","description":"Which notes?","options":[{"value":"Parking","label":"Parking"},{"value":"Allergies","label":"Allergies"}],"custom":true},
      {"key":"q2","type":"string","title":"ETA","description":"What ETA?","options":[],"custom":true}
    ]}
    """#)
  }

  private var shell: OpenCodePermissionRequest {
    .init(id: "per_shell", sessionID: session.id, action: "shell", resources: ["rm -rf .lab-output"], save: ["rm *"])
  }

  @Test func anAnswerSubmitsTheDockedQuestion() async {
    let store = TestStore(initialState: dockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        #expect(sessionID == "ses_review")
        #expect(formID == "frm_review")
        #expect(answer == ["q0": .string("Native")])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    #expect(store.state.dockRequestID == request.id)
    await store.send(.formSubmitTapped(request.id)) {
      $0.respondingRequestIDs = [request.id]
    }
    await store.receive(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [request.id]
      $0.formRequests = []
      $0.formAnswers = [:]
    }
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }
    #expect(store.state.dockRequestID == nil)
    #expect(store.state.activePicker == nil)
  }

  @Test func denyingWithAReasonSendsItSoTheAgentCarriesOn() async {
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: shellDockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyPermission = { _, sessionID, requestID, reply, message in
        #expect(sessionID == "ses_review")
        #expect(requestID == "per_shell")
        sent.withValue { $0.append("\(reply.rawValue):\(message ?? "nil")") }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.permissionReplyTapped(shell.id, .reject, message: "  Write to run-2 instead\n"))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == ["reject:Write to run-2 instead"])
    #expect(store.state.permissionRequests.isEmpty)
    #expect(store.state.completedRequestIDs == [shell.id])
  }

  @Test(arguments: [
    (OpenCodePermissionReply.reject, "   ", "reject:nil"),
    (.once, "Ignored", "once:nil"),
    (.always, "Ignored", "always:nil"),
  ])
  func onlyADenialCarriesAReason(reply: OpenCodePermissionReply, message: String, expected: String) async {
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: shellDockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyPermission = { _, _, _, reply, message in
        sent.withValue { $0.append("\(reply.rawValue):\(message ?? "nil")") }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.permissionReplyTapped(shell.id, reply, message: message))
    await store.receive(\.requestResponseFinished)
    #expect(sent.value == [expected])
  }

  @Test func dismissingWithAReasonSendsItWithTheCancellation() async {
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: dockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelForm = { _, sessionID, formID, message in
        #expect(sessionID == "ses_review")
        #expect(formID == "frm_review")
        sent.withValue { $0.append(message ?? "nil") }
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    await store.send(.formCancelTapped(request.id, message: " Draft it instead ")) {
      $0.respondingRequestIDs = [request.id]
    }
    await store.receive(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil, dismissal: true)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [request.id]
      $0.formRequests = []
      $0.formAnswers = [:]
    }
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [])))) {
      $0.requestArrivalsAreLive = true
    }
    #expect(sent.value == ["Draft it instead"])
  }

  @Test func aFailedReplyShowsUntilTheRetrySucceeds() async {
    let attempts = LockIsolated(0)
    let store = TestStore(initialState: dockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, _ throws(OpenCodeClientError) in
        let attempt = attempts.withValue { $0 += 1; return $0 }
        if attempt == 1 { throw OpenCodeClientError(message: "HTTP 503") }
      }
      $0.openCodeClient.familyPendingRequests = { [request] _, _, _ in
        attempts.value < 2 ? .init(permissions: [], forms: [request]) : .init(permissions: [], forms: [])
      }
    }
    await store.send(.formSubmitTapped(request.id)) {
      $0.respondingRequestIDs = [request.id]
    }
    await store.receive(.requestResponseFinished(sessionID: session.id, requestID: request.id, OpenCodeClientError(message: "HTTP 503"))) {
      $0.respondingRequestIDs = []
      $0.requestErrors[request.id] = "HTTP 503"
      $0.requestDock.requestFailures = [request.id: .reply]
    }
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [request])))) {
      $0.requestArrivalsAreLive = true
    }
    // The dock keeps the answer for the retry.
    #expect(store.state.formAnswers[request.id] == ["q0": .string("Native")])
    await store.send(.formSubmitTapped(request.id)) {
      $0.respondingRequestIDs = [request.id]
      $0.requestErrors = [:]
      $0.requestDock.requestFailures = [:]
    }
    await store.receive(.requestResponseFinished(sessionID: session.id, requestID: request.id, nil)) {
      $0.respondingRequestIDs = []
      $0.completedRequestIDs = [request.id]
      $0.formRequests = []
      $0.formAnswers = [:]
    }
    await store.receive(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    #expect(attempts.value == 2)
  }

  @Test func severalQuestionsPageAndSubmitTogether() async {
    let form = threeQuestions
    var initial = dockState
    initial.formRequests = [form]
    initial.formAnswers = [form.id: [:]]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, _, _, answer in
        #expect(answer == [
          "q0": .string("Bring Slack forward"),
          "q1": .strings(["Parking", "Sam: tree nuts"]),
          "q2": .string("7:50"),
        ])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.formValueChanged(formID: form.id, key: "q0", value: .string("Bring Slack forward")))
    await store.send(.questionPageChanged(requestID: form.id, index: 1))
    #expect(store.state.questionPageIndices[form.id] == 1)
    await store.send(.formValueChanged(formID: form.id, key: "q1", value: .strings(["Parking", "Sam: tree nuts"])))
    await store.send(.questionPageChanged(requestID: form.id, index: 2))
    // Past the last page is ignored.
    await store.send(.questionPageChanged(requestID: form.id, index: 3))
    #expect(store.state.questionPageIndices[form.id] == 2)
    await store.send(.formValueChanged(formID: form.id, key: "q2", value: .string("7:50")))
    await store.send(.formSubmitTapped(form.id))
    await store.receive(\.requestResponseFinished)
    #expect(store.state.formRequests.isEmpty)
  }

  @Test func aSubagentsQuestionDocksAndAnswersItsOwner() async throws {
    let child = OpenCodeSession(id: "ses_child", title: "UI checks", projectID: "proj", directory: "/tmp/review", updatedAt: .now, parentID: session.id)
    let form = question("frm_child", sessionID: "ses_child")
    var initial = dockState
    initial.formRequests = []
    initial.formAnswers = [:]
    initial.familySessions = [child]
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyForm = { _, sessionID, formID, answer in
        #expect(sessionID == "ses_child")
        #expect(formID == "frm_child")
        #expect(answer == ["q0": .string("Native")])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [form]))))
    #expect(store.state.dockRequestID == form.id)
    #expect(store.state.activePicker == nil)
    #expect(store.state.waitingSessionIDs == ["ses_child"])
    await store.send(.formValueChanged(formID: form.id, key: "q0", value: .string("Native")))
    await store.send(.formSubmitTapped(form.id))
    await store.receive(\.requestResponseFinished)
    #expect(store.state.completedRequestIDs == [form.id])
  }

  @Test func theDockShowsTheSelectedRequestAndFallsBackWhenItLeaves() async {
    var initial = dockState
    initial.permissionRequests = [shell]
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.dockRequestID == request.id)
    await store.send(.reviewRequestSelected(shell.id))
    #expect(store.state.dockRequestID == shell.id)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [request]))))
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.dockRequestID == request.id)
  }

  @Test func theDockedRequestStaysUntilItsAnsweredWhileNewerOnesQueue() async {
    let store = TestStore(initialState: shellDockState) { SessionFeature() } withDependencies: {
      $0.openCodeClient.replyPermission = { _, _, _, _, _ in }
      $0.openCodeClient.familyPendingRequests = { [request] _, _, _ in .init(permissions: [], forms: [request]) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.dockRequestID == shell.id)
    // A question arrives mid-permission; forms sort first, but it queues.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: [request]))))
    #expect(store.state.dockRequestID == shell.id)
    #expect(store.state.reviewRequestIDs.count == 2)
    // A later poll leaves it there too.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: [request]))))
    #expect(store.state.dockRequestID == shell.id)
    // Answered, it gives way to the queued question.
    await store.send(.permissionReplyTapped(shell.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(store.state.dockRequestID == request.id)
  }

  @Test func aDeletedSubagentsRequestsLeaveTheDock() async {
    let child = OpenCodeSession(id: "ses_child", title: "UI checks", projectID: "proj", directory: "/tmp/review", updatedAt: .now, parentID: session.id)
    let childPermission = OpenCodePermissionRequest(id: "per_child", sessionID: child.id, action: "shell", resources: ["ls"], save: nil)
    let childForm = question("frm_child", sessionID: "ses_child")
    var initial = dockState
    initial.familySessions = [session, child]
    initial.formRequests = [childForm]
    initial.formAnswers = [childForm.id: ["q0": .string("Draft")]]
    initial.questionPageIndices = [childForm.id: 0]
    initial.permissionRequests = [childPermission, shell]
    initial.selectedRequestID = childPermission.id
    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.openCodeClient.familyPendingRequests = { [shell] _, _, _ in .init(permissions: [shell], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.familySessionDeleted(child.id))
    #expect(store.state.permissionRequests == [shell])
    #expect(store.state.formRequests.isEmpty)
    #expect(store.state.formAnswers.isEmpty)
    #expect(store.state.questionPageIndices.isEmpty)
    #expect(store.state.selectedRequestID == nil)
    #expect(store.state.dockRequestID == shell.id)
    // The surviving family's snapshot no longer lists the child; its
    // requests must not come back as an undiscovered owner's.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: []))))
    #expect(store.state.reviewRequestIDs == [shell.id])
    await store.skipInFlightEffects()
  }

  @Test func pickingAnotherRequestMovesThePin() async {
    var initial = dockState
    initial.permissionRequests = [shell]
    let store = TestStore(initialState: initial) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.dockRequestID == request.id)
    await store.send(.reviewRequestSelected(shell.id))
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [shell], forms: [request]))))
    #expect(store.state.dockRequestID == shell.id)
  }

  @Test func onlyALargeFormOpensTheSheet() async throws {
    let large = decodeForm(#"""
    {"id":"frm_deploy","sessionID":"ses_review","title":"Deploy","fields":[
      {"key":"env","type":"string","title":"Environment"},{"key":"note","type":"string","title":"Note"}
    ]}
    """#)
    #expect(!large.fitsDock)
    #expect(request.fitsDock)
    var initial = dockState
    initial.formRequests = [large]
    let store = TestStore(initialState: initial) { SessionFeature() }
    await store.send(.requestSheetTapped(large.id)) {
      $0.selectedRequestID = large.id
      $0.activePicker = .requests
    }
    // Permissions never open it.
    await store.send(.requestSheetTapped("per_missing"))
  }

  // MARK: Reading answers

  @Test func dockAnswersReadOtherAndReadiness() {
    let options: [OpenCodeFormOption] = [.init(value: "Parking", label: "Parking")]
    #expect(RequestDockAnswer.customText(.string("7:50"), options: options) == "7:50")
    #expect(RequestDockAnswer.customText(.string("Parking"), options: options) == "")
    #expect(RequestDockAnswer.customText(.strings(["Parking", "Sam"]), options: options) == "Sam")
    #expect(!RequestDockAnswer.hasAnswer(.string("  ")))
    #expect(!RequestDockAnswer.hasAnswer(.strings([])))
    #expect(!RequestDockAnswer.hasAnswer(nil))
    #expect(RequestDockAnswer.hasAnswer(.strings(["Parking"])))
    #expect(RequestDockAnswer.isSelected("true", in: .boolean(true)))
  }

  @Test func settledQuestionsReadAsOneQuietRow() throws {
    func call(_ json: String) throws -> OpenCodeToolCall {
      let items = try OpenCodeClient.decodeTranscript(Data(#"{"data":[{"id":"msg_a","type":"assistant","content":[\#(json)]}]}"#.utf8))
      guard case let .tool(_, call)? = items.first else { throw CancellationError() }
      return call
    }
    let question = #"{"question":"May I bring Slack forward?","header":"Send in Slack","options":[]}"#
    let answered = try call(#"{"type":"tool","id":"c1","name":"question","state":{"status":"completed","input":{"questions":[\#(question)]},"metadata":{"answers":[["Bring Slack forward"]]}}}"#)
    let summary = QuestionRowSummary(questions: try #require(answered.questions), call: answered)
    #expect(summary.spoken == "Send in Slack, Bring Slack forward")
    #expect(summary.answer(at: 0) == "Bring Slack forward")

    let dismissed = try call(#"{"type":"tool","id":"c2","name":"question","state":{"status":"error","input":{"questions":[\#(question),\#(question)]},"error":{"type":"tool.execution","message":"Draft it instead"}}}"#)
    let declined = QuestionRowSummary(questions: try #require(dismissed.questions), call: dismissed)
    #expect(declined.spoken == "2 questions, Dismissed")
    #expect(declined.answer(at: 1) == "Draft it instead")

    let pending = try call(#"{"type":"tool","id":"c3","name":"question","state":{"status":"running","input":{"questions":[\#(question)]}}}"#)
    let entries = TranscriptEntry.build(from: [.tool(id: "t3", call: pending), .tool(id: "t1", call: answered)])
    #expect(entries.map(\.id) == ["t1"])
  }
}
