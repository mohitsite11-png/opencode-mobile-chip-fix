import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// A session has one `/wait` however many wait on it: its reply watches and
/// the delegator's `wait_for_session` share it, each leaves on its own, and
/// the poll stops with the last of them or with the call.
@MainActor
struct VoiceSharedWaitTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let otherServer = OpenCodeServer(url: "http://studio:4096", username: "", password: "")
  private let home = OpenCodeSession(id: "ses_home", title: "HOME", projectID: "home", directory: "/Users/kit/code/home", updatedAt: Date(timeIntervalSince1970: 400))

  /// A `/wait` stub that runs until its session's outcome is set or it's cancelled.
  private final class Poll: Sendable {
    let calls = LockIsolated<[String]>([])
    let cancelled = LockIsolated<[String]>([])
    let outcomes = LockIsolated<[String: Result<Void, OpenCodeClientError>]>([:])

    func settle(_ sessionID: String, _ result: Result<Void, OpenCodeClientError> = .success(())) {
      outcomes.withValue { $0[sessionID] = result }
    }

    var client: OpenCodeClient {
      var client = OpenCodeClient.testValue
      client.waitForIdle = { [calls, cancelled, outcomes] _, sessionID throws(OpenCodeClientError) in
        calls.withValue { $0.append(sessionID) }
        while true {
          if Task.isCancelled {
            cancelled.withValue { $0.append(sessionID) }
            throw OpenCodeClientError(message: "Cancelled")
          }
          if let result = outcomes.value[sessionID] { return try result.get() }
          try? await Task.sleep(for: .milliseconds(5))
        }
      }
      return client
    }
  }

  private func until(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
  }

  /// The same session ID on two servers: the local server's settlement and
  /// active-session snapshot end only the local wait, never the remote one
  /// (which would read as `finished: true` before it finished).
  @Test func aSettlementEndsOnlyItsOwnServersWait() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    let client = poll.client
    let localDone = LockIsolated(false)
    let remoteDone = LockIsolated(false)
    let local = Task { [server] in
      try await coordinator.waitForIdleOrSettlement(server, sessionID: "ses_home", client: client)
      localDone.setValue(true)
    }
    let remote = Task { [otherServer] in
      try await coordinator.waitForIdleOrSettlement(otherServer, sessionID: "ses_home", client: client)
      remoteDone.setValue(true)
    }
    #expect(await until { await coordinator.openWaitCount == 2 })

    await coordinator.noteActiveSessions(server, ["ses_other"])
    try await local.value
    #expect(localDone.value)
    await coordinator.noteSessionSettled(server, "ses_home")
    try? await Task.sleep(for: .milliseconds(100))
    #expect(!remoteDone.value)
    #expect(await coordinator.waiterCount(otherServer, sessionID: "ses_home") == 1)

    await coordinator.noteActiveSessions(otherServer, ["ses_home"])
    try? await Task.sleep(for: .milliseconds(50))
    #expect(!remoteDone.value)
    await coordinator.noteSessionSettled(otherServer, "ses_home")
    try await remote.value
    #expect(remoteDone.value)
    #expect(await until { await coordinator.openWaitCount == 0 })
  }

  @Test func waitsOnOneSessionShareOneWait() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    let client = poll.client
    let first = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    let second = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 2 })
    #expect(poll.calls.value == ["ses_home"])

    poll.settle("ses_home")
    try await first.value
    try await second.value
    #expect(await coordinator.openWaitCount == 0)
    #expect(poll.cancelled.value.isEmpty)

    // A wait after it settled is a fresh one.
    try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client)
    #expect(poll.calls.value == ["ses_home", "ses_home"])
    #expect(await coordinator.openWaitCount == 0)
  }

  @Test func aFailedWaitFailsEveryoneOnIt() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    let client = poll.client
    let first = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    let second = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 2 })

    poll.settle("ses_home", .failure(OpenCodeClientError(message: "HTTP 500")))
    let results = [await first.result, await second.result]
    #expect(results.map { result -> String? in
      guard case let .failure(error) = result else { return nil }
      return (error as? OpenCodeClientError)?.message
    } == ["HTTP 500", "HTTP 500"])
    #expect(poll.calls.value == ["ses_home"])
    #expect(await coordinator.openWaitCount == 0)
  }

  @Test func eachWaiterLeavesOnItsOwnAndTheLastStopsThePoll() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    let client = poll.client
    let first = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    let second = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 2 })

    // One leaving returns at once and leaves the other waiting.
    first.cancel()
    await #expect(throws: (any Error).self) { try await first.value }
    #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 1 })
    try? await Task.sleep(for: .milliseconds(50))
    #expect(poll.cancelled.value.isEmpty)

    // The last one leaving stops the poll.
    second.cancel()
    await #expect(throws: (any Error).self) { try await second.value }
    #expect(await until { poll.cancelled.value == ["ses_home"] })
    #expect(await coordinator.openWaitCount == 0)
    #expect(poll.calls.value == ["ses_home"])

    // Already cancelled: it never opens a wait.
    let late = Task { [server] in
      withUnsafeCurrentTask { $0?.cancel() }
      try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client)
    }
    await #expect(throws: (any Error).self) { try await late.value }
    #expect(poll.calls.value == ["ses_home"])
    #expect(await coordinator.openWaitCount == 0)
  }

  @Test func otherSessionsAndServersWaitApart() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    let client = poll.client
    let home = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_home", client: client) }
    let ios = Task { [server] in try await coordinator.sharedWaitForIdle(server, sessionID: "ses_ios", client: client) }
    let studioHome = Task { [otherServer] in try await coordinator.sharedWaitForIdle(otherServer, sessionID: "ses_home", client: client) }
    #expect(await until { await coordinator.openWaitCount == 3 })
    #expect(poll.calls.value.sorted() == ["ses_home", "ses_home", "ses_ios"])

    poll.settle("ses_ios")
    try await ios.value
    #expect(await coordinator.openWaitCount == 2)
    #expect(await coordinator.waiterCount(server, sessionID: "ses_home") == 1)
    #expect(await coordinator.waiterCount(otherServer, sessionID: "ses_home") == 1)

    poll.settle("ses_home")
    try await home.value
    try await studioHome.value
    #expect(await coordinator.openWaitCount == 0)
  }

  /// The report's case: a reply watch and the delegator's `wait_for_session`
  /// on one session made two `/wait`s. Now both ride one.
  @Test func aReplyWatchAndWaitForSessionShareOneWait() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    var client = poll.client
    client.assistantReply = { _, _, promptID in promptID == "msg_inbox" ? "Inbox is clear." : nil }
    let work = VoiceWorkClient.live(coordinator)
    try await withDependencies {
      $0.openCodeClient = client
      $0.continuousClock = ImmediateClock()
    } operation: { [server] in
      async let reply = work.awaitReply(server, "ses_home", "msg_inbox")
      async let idle: Void = work.awaitIdle(server, "ses_home")
      #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 2 })
      #expect(poll.calls.value == ["ses_home"])
      poll.settle("ses_home")
      #expect(try await reply == "Inbox is clear.")
      try await idle
    }
    #expect(poll.calls.value == ["ses_home"])
    #expect(await coordinator.openWaitCount == 0)
  }

  /// `wait_for_session` waits through the call's shared wait, not a `/wait`
  /// of its own.
  @Test func waitForSessionUsesTheCallsWait() async throws {
    var client = OpenCodeClient.testValue
    client.getSession = { [home] _, _ in home }
    client.waitForIdle = { _, _ in Issue.record("wait_for_session made its own /wait") }
    client.transcript = { _, _, _ in [.assistantMarkdown(id: "msg_reply", blocks: OpenCodeMarkdownBlock.blocks(from: "Inbox is clear."))] }
    let waited = LockIsolated<[String]>([])
    let workspace = VoiceDelegatorWorkspace(
      client: client,
      start: .init(server: server, viewing: home, draftDirectory: home.directory, draftModel: nil, transcriptDelta: [], explained: []),
      effects: .init(
        open: { _ in },
        explained: { _ in },
        awaitIdle: { _, sessionID in waited.withValue { $0.append(sessionID) } },
        note: { _ in }
      )
    )
    let output = await workspace.run(.init(callID: "c", name: "wait_for_session", arguments: "{}"))
    #expect(output.contains(#""finished":true"#))
    #expect(waited.value == ["ses_home"])
  }

  /// Two watched prompts in one session make one `/wait`, and ending the call
  /// stops it: no effect is left running and the poll is cancelled.
  @Test func endingTheCallStopsTheSessionsWait() async throws {
    let coordinator = VoiceWorkCoordinator()
    let poll = Poll()
    var voice = VoiceFeature.State(server: server, session: home)
    voice.phase = .live
    voice.$apiKey.withLock { $0 = "sk-test" }
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.openCodeClient = poll.client
      var work = VoiceWorkClient.live(coordinator)
      work.activeSessionIDs = { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline") }
      work.checkSessionActive = { _, _ in true }
      work.recentMessages = { _, _, _ in [] }
      $0.voiceWork = work
      $0.voiceCall.announce = { _, _, _ in Issue.record("nothing settled, so nothing is said") }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.replyWatch(.sent([
      .init(promptID: "msg_inbox", sessionID: "ses_home", title: "HOME", topic: "Check my inbox"),
      .init(promptID: "msg_dms", sessionID: "ses_home", title: "HOME", topic: "Read my DMs"),
    ])))
    #expect(await until { await coordinator.waiterCount(server, sessionID: "ses_home") == 2 })
    #expect(poll.calls.value == ["ses_home"])

    await store.send(.callDropped)
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = .on
    await store.finish(timeout: .seconds(3))
    #expect(await until { poll.cancelled.value == ["ses_home"] })
    #expect(await coordinator.openWaitCount == 0)
    #expect(poll.calls.value == ["ses_home"])
  }
}
