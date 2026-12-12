import ComposableArchitecture
import Foundation
import Synchronization
import Testing
@testable import OpenCode

/// p229: form replies and dismissals read the form back before failing.
extension NetworkRetryWireTests {
  nonisolated static func formReply(_ status: String, extra: String? = nil) -> WireFixture.Reply {
    let settled = extra ?? (status == "answered" ? #","answer":{"q0":"Yes"}"# : "")
    return .json(status: 200, body: #"{"data":{"id":"frm_1","sessionID":"ses_1","title":"Q","fields":[],"state":{"status":"\#(status)"\#(settled)}}}"#)
  }

  @Test func aFormReplyOnADeadConnectionIsReadBackAndSentAgainOnlyWhilePending() async throws {
    // p229: a pooled connection the phone's sleep left dead fails the first
    // POST while the event stream stays up. The form, still pending, gets
    // the reply once more.
    let status = LockIsolated("pending")
    let posts = LockIsolated(0)
    let stale = WireFixture { request in
      switch request.route {
      case "POST /api/session/ses_1/form/frm_1/reply":
        guard posts.withValue({ $0 += 1; return $0 }) > 1 else { return .failure(.networkConnectionLost) }
        status.setValue("answered")
        return .status(204)
      case "GET /api/session/ses_1/form/frm_1":
        return Self.formReply(status.value)
      default:
        return .status(404)
      }
    }
    defer { stale.close() }
    try await retrying { try await OpenCodeClient.liveValue.replyForm(stale.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
    #expect(stale.requests.map(\.route) == [
      "POST /api/session/ses_1/form/frm_1/reply", "GET /api/session/ses_1/form/frm_1", "POST /api/session/ses_1/form/frm_1/reply",
    ])

    // The reply landed and only its answer was lost: read back, not repeated.
    let lost = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1" ? Self.formReply("answered") : .failure(.timedOut)
    }
    defer { lost.close() }
    try await retrying { try await OpenCodeClient.liveValue.replyForm(lost.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
    #expect(lost.requests.filter { $0.method == "POST" }.count == 1)

    // A 409 for a form answered meanwhile is settled; for one dismissed, a failure.
    let answered = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1" ? Self.formReply("answered") : .json(status: 409, body: "{}")
    }
    defer { answered.close() }
    try await retrying { try await OpenCodeClient.liveValue.replyForm(answered.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
    let dismissed = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1" ? Self.formReply("cancelled") : .json(status: 409, body: "{}")
    }
    defer { dismissed.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.replyForm(dismissed.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
    }
    #expect(dismissed.requests.filter { $0.method == "POST" }.count == 1)
  }

  @Test func aFormSettledWithAnotherAnswerIsAFinalFailure() async throws {
    // p229 review: a 409 is success only when the form holds what we sent.
    let elsewhere = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1"
        ? Self.formReply("answered", extra: #","answer":{"q0":"No"}"#) : .json(status: 409, body: "{}")
    }
    defer { elsewhere.close() }
    do {
      try await retrying { try await OpenCodeClient.liveValue.replyForm(elsewhere.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
      Issue.record("an answer settled elsewhere counted as sent")
    } catch let error as OpenCodeClientError {
      #expect(error.requestSettled)
      #expect(error.message == "Already answered elsewhere")
    }
    #expect(elsewhere.requests.filter { $0.method == "POST" }.count == 1)

    // A form already gone answers 404: final, and nothing reads it back.
    let gone = WireFixture { _ in .json(status: 404, body: "{}") }
    defer { gone.close() }
    do {
      try await retrying { try await OpenCodeClient.liveValue.replyForm(gone.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
      Issue.record("a gone form counted as answered")
    } catch let error as OpenCodeClientError {
      #expect(error.requestSettled)
    }
    #expect(gone.requests.map(\.method) == ["POST"])

    // A dismissal: the same reason (or none) is success, another is final.
    let sameReason = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1"
        ? Self.formReply("cancelled", extra: #","message":"Later""#) : .json(status: 409, body: "{}")
    }
    defer { sameReason.close() }
    try await retrying { try await OpenCodeClient.liveValue.cancelForm(sameReason.server, "ses_1", "frm_1", "Later") }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.cancelForm(sameReason.server, "ses_1", "frm_1", nil) }
    }
  }

  @Test func aFormReplyStillPendingAfterTwoDeadConnectionsStaysAFailure() async {
    let fixture = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1" ? Self.formReply("pending") : .failure(.networkConnectionLost)
    }
    defer { fixture.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await retrying { try await OpenCodeClient.liveValue.replyForm(fixture.server, "ses_1", "frm_1", ["q0": .string("Yes")]) }
    }
    #expect(fixture.requests.filter { $0.method == "POST" }.count == 2)
  }

  @Test func aDismissalWhoseResponseWasLostIsReadBack() async throws {
    let fixture = WireFixture { request in
      request.route == "GET /api/session/ses_1/form/frm_1" ? Self.formReply("cancelled") : .failure(.networkConnectionLost)
    }
    defer { fixture.close() }
    try await retrying { try await OpenCodeClient.liveValue.cancelForm(fixture.server, "ses_1", "frm_1", nil) }
    #expect(fixture.requests.map(\.route) == ["DELETE /api/session/ses_1/form/frm_1", "GET /api/session/ses_1/form/frm_1"])
  }
}
