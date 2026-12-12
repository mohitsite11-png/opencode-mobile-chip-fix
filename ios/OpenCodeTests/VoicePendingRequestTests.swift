import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// From a call log: a session sat on a question form while the delegator
/// steered two more messages into it, each stuck behind the form.
struct VoicePendingRequestTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let abattoir = OpenCodeSession(id: "ses_abattoir", title: "ABATTOIR", projectID: "p", directory: "/Users/kit/abattoir", updatedAt: .distantPast)
  private var iconForm: OpenCodeFormRequest {
    OpenCodeFormRequest(
      id: "form_icon", sessionID: abattoir.id, title: "Banshee icon",
      fields: [OpenCodeFormField(key: "q0", type: .string, title: "Which icon should ship?", options: [.init(value: "a", label: "Wail"), .init(value: "b", label: "Veil")])],
      metadata: ["kind": .string("question")]
    )
  }

  private func workspace(_ client: OpenCodeClient, viewingNeedsInput: Bool = false, board: VoiceSessionBoard? = nil) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server, viewing: abattoir, draftDirectory: abattoir.directory, draftModel: nil, transcriptDelta: [], explained: [],
        board: { board }, viewingNeedsInput: viewingNeedsInput
      ),
      effects: .init(open: { _ in }, explained: { _ in }, note: { _ in })
    )
  }

  private func object(_ output: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
  }

  @Test func aSteerIntoASessionWaitingOnAQuestionIsntSent() async throws {
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { [iconForm] _, ids, _ in
      #expect(ids == ["ses_abattoir"], "Only the target is read")
      return .init(permissions: [], forms: [iconForm])
    }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    let tools = workspace(client, viewingNeedsInput: true)

    let held = try object(await tools.run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Make more icon prototypes"}"#)))
    #expect(held["not_sent"] as? Bool == true)
    #expect((held["questions"] as? [[String: Any]])?.first?["form_id"] as? String == "form_icon")
    #expect((held["note"] as? String)?.contains("dismiss_question") == true)
    #expect((held["note"] as? String)?.contains("A message never answers it. When the user approved, picked, or answered, that is the answer: answer_question") == true)
    #expect((held["note"] as? String)?.contains("A request for more or other work isn't an answer") == true)
    #expect(prompts.value == 0)

    // A deliberate queue waits behind the form anyway.
    let queued = try object(await tools.run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Then tidy up","delivery":"queue"}"#)))
    #expect(queued["not_sent"] == nil)
    #expect(prompts.value == 1)
  }

  @Test func aGlobalFormDoesntHoldASteer() async throws {
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { _, _, _ in
      .init(permissions: [], forms: [OpenCodeFormRequest(id: "form_mcp", sessionID: "global", title: "Sign in to Linear", fields: [OpenCodeFormField(key: "token", type: .string)])])
    }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    let sent = try object(await workspace(client).run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Make more icon prototypes"}"#)))
    #expect(sent["not_sent"] == nil)
    #expect(prompts.value == 1)
  }

  @Test func aSessionHomeFlagsStaysHeldWhenItsRequestsCantBeRead() async throws {
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    let board = VoiceSessionBoard(
      serverID: server.persistenceID, sessions: [abattoir], busyIDs: [abattoir.id], attentionIDs: [abattoir.id],
      unreadIDs: [], pinnedIDs: [], attentionDirectories: [abattoir.directory], isLive: true, attentionKnown: true
    )
    let held = try object(await workspace(client, board: board).run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Pick b"}"#)))
    #expect(held["not_sent"] as? Bool == true)
    #expect((held["note"] as? String)?.contains("list_requests") == true)
    #expect(prompts.value == 0)
  }

  /// From a call log: Kit approved a cleanup form's choices by voice, and
  /// each approval was steered into HOME as a message. The form stayed
  /// pending until the delegator finally used answer_question.
  @Test func aSpokenApprovalIsHeldEvenWhenHomeHasntSeenTheRequest() async throws {
    let reads = LockIsolated(0)
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { [iconForm] _, _, _ in reads.withValue { $0 += 1 }; return .init(permissions: [], forms: [iconForm]) }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    // Home's flags lag: no attention on the session yet.
    let board = VoiceSessionBoard(
      serverID: server.persistenceID, sessions: [abattoir], busyIDs: [abattoir.id], attentionIDs: [],
      unreadIDs: [], pinnedIDs: [], attentionDirectories: [abattoir.directory], isLive: true, attentionKnown: true
    )
    let tools = workspace(client, board: board)

    let steered = try object(await tools.run(.init(callID: "c", name: "send_message", arguments: #"{"text":"User approves Wail"}"#)))
    #expect(steered["not_sent"] as? Bool == true)
    #expect((steered["questions"] as? [[String: Any]])?.first?["form_id"] as? String == "form_icon")
    let log = try object(await tools.run(.init(callID: "c", name: "send_call_log", arguments: #"{"note":"Approved Wail"}"#)))
    #expect(log["not_sent"] as? Bool == true)
    #expect(reads.value == 2)
    #expect(prompts.value == 0)
  }

  @Test func aSessionWithNoRequestsIsSentAfterOneRead() async throws {
    let reads = LockIsolated(0)
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { _, ids, _ in
      #expect(ids == ["ses_abattoir"], "Only the target is read")
      reads.withValue { $0 += 1 }
      return .init(permissions: [], forms: [])
    }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    let board = VoiceSessionBoard(
      serverID: server.persistenceID, sessions: [abattoir], busyIDs: [], attentionIDs: [],
      unreadIDs: [], pinnedIDs: [], attentionDirectories: [abattoir.directory], isLive: true, attentionKnown: true
    )
    let sent = try object(await workspace(client, board: board).run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Ship it"}"#)))
    #expect(sent["message_id"] as? String == "msg_1")
    #expect(reads.value == 1)
    #expect(prompts.value == 1)
  }

  @Test func anUnflaggedSessionWhoseRequestsCantBeReadIsStillSent() async throws {
    let prompts = LockIsolated(0)
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
    client.sendDeliveredPrompt = { _, _, _, _ in prompts.withValue { $0 += 1 }; return "msg_1" }
    let board = VoiceSessionBoard(
      serverID: server.persistenceID, sessions: [abattoir], busyIDs: [], attentionIDs: [],
      unreadIDs: [], pinnedIDs: [], attentionDirectories: [abattoir.directory], isLive: true, attentionKnown: true
    )
    let sent = try object(await workspace(client, board: board).run(.init(callID: "c", name: "send_message", arguments: #"{"text":"Ship it"}"#)))
    #expect(sent["message_id"] as? String == "msg_1")
    #expect(prompts.value == 1)
  }

  @Test func theDelegatorIsToldAnApprovalIsAnAnswerNeverAMessage() {
    #expect(VoiceDelegator.instructions.contains("The user's approval, pick, or answer to a pending request goes only through answer_question or reply_permission, never send_message"))
    let watch = ReplyWatch(callPhase: .live)
    #expect(watch.statusSummary(viewing: abattoir, needsInput: true, draftDirectory: abattoir.directory)
      .contains("It is waiting on a pending request: the user's approval or answer goes through list_requests and answer_question or reply_permission, never send_message."))
  }

  @Test func dismissingAQuestionOrRejectingAPermissionCarriesTheUsersNote() async throws {
    let cancelled = LockIsolated<[String?]>([])
    let replies = LockIsolated<[String?]>([])
    var client = OpenCodeClient.testValue
    client.getSession = { [abattoir] _, _ in abattoir }
    client.cancelForm = { _, _, _, message in cancelled.withValue { $0.append(message) } }
    client.replyPermission = { _, _, _, _, message in replies.withValue { $0.append(message) } }
    let tools = workspace(client)

    _ = await tools.run(.init(callID: "c", name: "dismiss_question", arguments: #"{"form_id":"form_icon","note":"  Show me more icon prototypes first "}"#))
    _ = await tools.run(.init(callID: "c", name: "dismiss_question", arguments: #"{"form_id":"form_icon"}"#))
    #expect(cancelled.value == ["Show me more icon prototypes first", nil])

    _ = await tools.run(.init(callID: "c", name: "reply_permission", arguments: #"{"request_id":"perm_1","decision":"reject","note":"Use the staging bucket"}"#))
    _ = await tools.run(.init(callID: "c", name: "reply_permission", arguments: #"{"request_id":"perm_1","decision":"once","note":"ignored"}"#))
    #expect(replies.value == ["Use the staging bucket", nil])
  }
}
