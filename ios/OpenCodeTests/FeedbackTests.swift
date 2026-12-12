import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Send Feedback (docs/drawer-and-settings.md#send-feedback).
@MainActor
struct FeedbackTests {
  private let environment = FeedbackEnvironment(version: "0.512.10", build: "37", commit: "abc1234", os: "iOS 27.2", model: "iPhone18,1", locale: "en-US")
  private let context = FeedbackContext(screen: "Session", instance: "Ryan’s Mac", model: "opencode/big-pickle", agent: "build")

  private func json(_ request: FeedbackRequest) throws -> [String: Any] {
    let body = String(decoding: request.body, as: UTF8.self)
    let start = try #require(body.range(of: "Content-Type: application/json\r\n\r\n")).upperBound
    let end = try #require(body.range(of: "\r\n--", range: start..<body.endIndex)).lowerBound
    return try #require(JSONSerialization.jsonObject(with: Data(body[start..<end].utf8)) as? [String: Any])
  }

  @Test func aSendWithAnEmailCarriesWhoAndWhere() throws {
    var draft = FeedbackDraft()
    draft.subject = "  [test] Export  "
    draft.message = "It does nothing.\n"
    draft.email = " dana@example.com "
    let payload = FeedbackPayload(draft: draft, context: context, environment: environment, installID: "install-1")
    let request = try FeedbackRequest(payload: payload, images: [Data([0xFF, 0xD8])], id: UUID(0))
    let sent = try json(request)

    #expect(sent["category"] as? String == "bug")
    #expect(sent["subject"] as? String == "[test] Export")
    #expect(sent["message"] as? String == "It does nothing.")
    #expect(sent["email"] as? String == "dana@example.com")
    #expect(sent["anonymous"] as? Bool == false)
    #expect(sent["install_id"] as? String == "install-1")
    #expect(sent["app"] as? [String: String] == ["name": "OpenCode iOS", "version": "0.512.10", "build": "37"])
    #expect(sent["device"] as? [String: String] == ["platform": "ios", "os": "iOS 27.2", "model": "iPhone18,1", "locale": "en-US"])
    #expect(sent["metadata"] as? [String: String] == [
      "screen": "Session", "instance": "Ryan’s Mac", "model": "opencode/big-pickle", "agent": "build", "commit": "abc1234",
    ])
    // The server rejects unknown fields.
    #expect(Set(sent.keys) == ["category", "subject", "message", "email", "anonymous", "install_id", "app", "device", "metadata"])

    let body = String(decoding: request.body, as: UTF8.self)
    #expect(body.contains("name=\"payload\"\r\nContent-Type: application/json"))
    #expect(body.contains("name=\"screenshot\"; filename=\"screenshot-1.jpg\"\r\nContent-Type: image/jpeg"))
    #expect(body.hasSuffix("--\(request.boundary)--\r\n"))
    let urlRequest = request.urlRequest(key: "bh_pub_test")
    #expect(urlRequest.value(forHTTPHeaderField: "Authorization") == "Bearer bh_pub_test")
    #expect(urlRequest.value(forHTTPHeaderField: "Idempotency-Key") == request.idempotencyKey)
    #expect(urlRequest.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=\(request.boundary)")
  }

  @Test func aSendWithoutAnEmailIsAnonymous() throws {
    var draft = FeedbackDraft()
    draft.message = "Hello"
    draft.email = "  "
    let payload = FeedbackPayload(draft: draft, context: context, environment: environment, installID: "install-1")
    let sent = try json(FeedbackRequest(payload: payload, images: [], id: UUID(0)))

    #expect(sent["anonymous"] as? Bool == true)
    #expect(sent["email"] == nil)
    #expect(sent["install_id"] == nil)
    #expect(sent["user"] == nil)
    #expect(sent["logs"] == nil)
    #expect(sent["metadata"] as? [String: String] == ["screen": "Session", "model": "opencode/big-pickle", "agent": "build", "commit": "abc1234"])
  }

  private func response(_ status: Int, _ body: String, retryAfter: String? = nil) -> (Data, HTTPURLResponse) {
    let headers = retryAfter.map { ["Retry-After": $0] }
    return (Data(body.utf8), HTTPURLResponse(url: FeedbackConfiguration.endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
  }

  @Test func retriesRepeatTheSameRequest() async throws {
    let request = try FeedbackRequest(
      payload: FeedbackPayload(draft: FeedbackDraft(message: "Hello"), context: context, environment: environment, installID: "install-1"),
      images: [], id: UUID(7)
    ).urlRequest(key: "bh_pub_test")
    let seen = LockIsolated<[URLRequest]>([])
    let waits = LockIsolated<[Double]>([])
    let created = response(201, #"{"number": 12, "received_at": "2026-11-23T18:04:11.532Z", "email": "pending"}"#)
    let limited = response(429, #"{"error": {"code": "rate_limited", "message": "Slow down"}}"#, retryAfter: "3")
    let result = await FeedbackSender.send(request) { attempt in
      let count = seen.withValue { $0.append(attempt); return $0.count }
      switch count {
      case 1: throw URLError(.networkConnectionLost)
      case 2: return limited
      default: return created
      }
    } sleep: { seconds in
      waits.withValue { $0.append(seconds) }
    }

    #expect(result == .success(FeedbackReceipt(number: 12, email: "pending")))
    #expect(seen.value.count == 3)
    #expect(Set(seen.value.map(\.httpBody)).count == 1)
    #expect(Set(seen.value.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
    #expect(waits.value == [1, 3])
  }

  @Test func otherClientErrorsAreNotRetried() async throws {
    let request = URLRequest(url: FeedbackConfiguration.endpoint)
    for (status, failure) in [(413, FeedbackFailure.tooLarge), (415, .badImage), (403, .unavailable), (400, .rejected)] {
      let calls = LockIsolated(0)
      let refused = response(status, #"{"error": {"code": "x", "message": "y"}}"#)
      let result = await FeedbackSender.send(request) { _ in
        calls.withValue { $0 += 1 }
        return refused
      } sleep: { _ in }
      #expect(result == .failure(failure))
      #expect(calls.value == 1)
    }
  }

  @Test func theFormOpensWithTheWindowSendsAndSaysWhatHappensNext() async {
    let screenshot = Data([0xFF, 0xD8, 0xFF, 0xD9])
    let sent = LockIsolated<[FeedbackRequest]>([])
    let played = LockIsolated<[Haptic]>([])
    let environment = environment
    let store = TestStore(initialState: FeedbackFeature.State()) {
      FeedbackFeature()
    } withDependencies: {
      $0.defaultAppStorage = UserDefaults(suiteName: "feedback-tests-\(UUID().uuidString)")!
      $0.uuid = .incrementing
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
      $0.feedback.isAvailable = { true }
      $0.feedback.environment = { environment }
      $0.feedback.send = { request in
        sent.withValue { $0.append(request) }
        return sent.value.count == 1 ? .failure(.offline) : .success(FeedbackReceipt(number: 9, email: "pending"))
      }
      $0.feedbackCapture.capture = { .init(screenshot: screenshot, screen: "Session · subagent") }
    }
    var form = FeedbackFeature.Form(context: context)
    form.context.screen = "Session · subagent"
    form.images = [.init(id: UUID(0), jpeg: screenshot)]

    await store.send(.requested(context))
    await store.receive(\.opened) { $0.form = form }

    var draft = FeedbackDraft(message: "It froze")
    draft.email = "dana@example"
    await store.send(.draftChanged(draft)) { $0.form?.draft = draft }
    await store.send(.sendTapped) {
      $0.form?.phase = .failed("That email address doesn’t look right. Fix it, or clear it to send without one.")
    }
    draft.email = "dana@example.com"
    await store.send(.draftChanged(draft)) {
      $0.form?.draft = draft
      $0.form?.phase = .composing
    }

    // The install's ID is made for the first send with an email, then the request's key.
    await store.send(.sendTapped) {
      let payload = FeedbackPayload(draft: draft, context: form.context, environment: environment, installID: UUID(1).uuidString.lowercased())
      $0.form?.request = try? FeedbackRequest(payload: payload, images: [screenshot], id: UUID(2))
      $0.form?.phase = .sending
    }
    await store.receive(\.sendFinished.failure) { $0.form?.phase = .failed(FeedbackFailure.offline.message) }

    // Nothing changed: Try Again is the same send.
    await store.send(.sendTapped) { $0.form?.phase = .sending }
    await store.receive(\.sendFinished.success) {
      $0.form?.request = nil
      $0.form?.phase = .sent(emailPending: true)
    }
    #expect(sent.value.count == 2)
    #expect(sent.value[0] == sent.value[1])
    #expect(played.value == [.warning, .confirm, .error, .confirm, .success])

    await store.send(.doneTapped) { $0.form = nil }
  }

  @Test func withoutAnEmailNoInstallIDIsMade() async {
    let sent = LockIsolated<[FeedbackRequest]>([])
    let environment = environment
    let store = TestStore(initialState: FeedbackFeature.State()) {
      FeedbackFeature()
    } withDependencies: {
      $0.defaultAppStorage = UserDefaults(suiteName: "feedback-tests-\(UUID().uuidString)")!
      $0.uuid = .incrementing
      $0.feedback.isAvailable = { true }
      $0.feedback.environment = { environment }
      $0.feedback.send = { request in
        sent.withValue { $0.append(request) }
        return .success(FeedbackReceipt(number: 10, email: "none"))
      }
    }
    await store.send(.requested(context))
    await store.receive(\.opened) { $0.form = FeedbackFeature.Form(context: context) }
    let draft = FeedbackDraft(message: "Hello")
    await store.send(.draftChanged(draft)) { $0.form?.draft = draft }
    await store.send(.sendTapped) {
      // The first UUID is the request's key: none went to an install ID.
      let payload = FeedbackPayload(draft: draft, context: context, environment: environment, installID: nil)
      $0.form?.request = try? FeedbackRequest(payload: payload, images: [], id: UUID(0))
      $0.form?.phase = .sending
    }
    await store.receive(\.sendFinished.success) {
      $0.form?.request = nil
      $0.form?.phase = .sent(emailPending: false)
    }
    let body = String(decoding: sent.value[0].body, as: UTF8.self)
    #expect(body.contains("\"anonymous\":true"))
    #expect(!body.contains("install_id"))
    #expect(!body.contains("instance"))
  }

  @Test func withoutAReportKeyThereIsNoForm() async {
    let store = TestStore(initialState: FeedbackFeature.State()) { FeedbackFeature() }
    await store.send(.requested(context))
  }
}
