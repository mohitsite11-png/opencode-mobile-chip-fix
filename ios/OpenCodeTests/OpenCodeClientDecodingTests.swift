import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct OpenCodeClientDecodingTests {
  private let rootSession = OpenCodeSession(
    id: "ses_root",
    title: "Root",
    projectID: "p",
    directory: "/project",
    updatedAt: Date(timeIntervalSince1970: 1)
  )
  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCODE_LIVE_SERVER"] != nil))
  func liveServerReadContract() async throws {
    try await TestNetworkBlock.withRealNetworkAllowed {
      let environment = ProcessInfo.processInfo.environment
      let url = try #require(environment["OPENCODE_LIVE_SERVER"])
      let password = try #require(environment["OPENCODE_LIVE_PASSWORD"])
      let sessionID = try #require(environment["OPENCODE_LIVE_SESSION_ID"])
      let directory = try #require(environment["OPENCODE_LIVE_DIRECTORY"])
      let server = OpenCodeServer(url: url, username: "opencode", password: password)
      let client = OpenCodeClient.liveValue
      try await client.health(server)
      let snapshot = try await client.homeSnapshot(server)
      #expect(snapshot.sessions.allSatisfy { $0.parentID == nil })
      let session = try await client.getSession(server, sessionID)
      #expect(session.directory == directory)
      _ = try await client.familyPendingRequests(server, [session.id], session.directory)
      _ = try await client.pendingInputs(server, session.id)
      _ = try await client.contextUsage(server, session.id)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCODE_LIVE_TRANSFER_TEST"] == "1"))
  func liveServerTransferDiagnostics() async throws {
    try await TestNetworkBlock.withRealNetworkAllowed {
      let environment = ProcessInfo.processInfo.environment
      let server = OpenCodeServer(
        url: try #require(environment["OPENCODE_LIVE_SERVER"]),
        username: "opencode",
        password: try #require(environment["OPENCODE_LIVE_PASSWORD"])
      )
      let sessionID = try #require(environment["OPENCODE_LIVE_SESSION_ID"])
      let recorder = DiagnosticsRecorder.shared
      recorder.clear()
      recorder.setEnabled(true)
      defer {
        recorder.clear()
        recorder.setEnabled(false)
      }

      _ = try await OpenCodeClient.liveValue.transcript(server, sessionID, 30)
      let events = recorder.snapshot()
      let end = try #require(events.last { $0.kind == .requestEnd && $0.path?.contains("/message") == true })
      let metrics = try #require(events.last { $0.kind == .networkMetrics && $0.requestID == end.requestID })
      #expect(end.contentEncoding?.lowercased() == "gzip")
      #expect((end.decodedBytes ?? 0) > 300_000)
      #expect((metrics.wireBytes ?? .max) < (end.decodedBytes ?? 0))
      #expect(metrics.protocolName != nil)
      print("LIVE_TRANSFER protocol=\(metrics.protocolName ?? "unknown") wire=\(metrics.wireBytes ?? 0) decoded=\(end.decodedBytes ?? 0) encoding=\(end.contentEncoding ?? "identity")")
    }
  }

  @Test
  func viewedProtocolUsesExactIdleWatermark() async throws {
    let fixture = WireFixture { request in
      request.method == "POST" ? .status(204) : .json(status: 200, body: #"{"data":{"id":"ses_view","projectID":"p","title":"Viewed","location":{"directory":"/project"},"time":{"updated":1789440123999,"idle":1789440123456,"viewed":1789440000000}}}"#)
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    let session = try await client.getSession(fixture.server, "ses_view")
    #expect(session.idleMilliseconds == 1789440123456)
    #expect(session.viewedMilliseconds == 1789440000000)
    try await client.viewSession(fixture.server, session.id, try #require(session.idleMilliseconds))

    #expect(fixture.requests.map(\.route) == ["GET /api/session/ses_view", "POST /api/session/ses_view/view"])
    #expect(try fixture.requests[1].json() == ["idle": 1789440123456] as NSDictionary)
  }

  @Test func archivedTimeDecodes() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"data":{"id":"ses_archived","projectID":"p","title":"Archived","location":{"directory":"/project"},"time":{"updated":1789440123999,"archived":1789440124000}}}"#)
    }
    defer { fixture.close() }
    let session = try await OpenCodeClient.liveValue.getSession(fixture.server, "ses_archived")
    #expect(session.archivedMilliseconds == 1789440124000)
  }

  /// Recents and search ask for unarchived roots, and drop any archived one
  /// a server that ignores `archived=false` still lists.
  @Test func homeSnapshotAndSearchLeaveArchivedSessionsOut() async throws {
    let archived = #"{"id":"ses_archived","projectID":"p","title":"Old","location":{"directory":"/project"},"time":{"updated":2000,"archived":1500}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/project": .json(status: 200, body: "[]")
      case "GET /api/session/active": .json(status: 200, body: #"{"data":{}}"#)
      case "GET /api/session": .json(status: 200, body: "{\"data\":[\(archived),\(sessionJSON("ses_live"))]}")
      default: .status(404)
      }
    }
    defer { fixture.close() }
    let snapshot = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(snapshot.sessions.map(\.id) == ["ses_live"])
    let found = try await OpenCodeClient.liveValue.searchSessions(fixture.server, "o", 20)
    #expect(found.map(\.id) == ["ses_live"])
    let lists = fixture.requests.filter { $0.route == "GET /api/session" }
    #expect(lists.count == 2)
    #expect(lists.allSatisfy { $0.queryValue("archived") == "false" })

    let fetched = WireFixture { _ in .json(status: 200, body: "{\"data\":\(archived)}") }
    defer { fetched.close() }
    #expect(try await OpenCodeClient.liveValue.getSession(fetched.server, "ses_archived").isArchived)
  }

  @Test func homeActivityResolvesOnlyActiveAncestorsIncludingNestedChildren() async throws {
    let responses: [String: String] = [
      "GET /api/project": "[]",
      "GET /api/session": "{\"data\":[\(sessionJSON("ses_root"))]}",
      "GET /api/session/active": #"{"data":{"ses_deep":{"type":"busy"},"ses_sibling":{"type":"busy"}}}"#,
      "GET /api/session/ses_deep": "{\"data\":\(sessionJSON("ses_deep", parentID: "ses_child"))}",
      "GET /api/session/ses_child": "{\"data\":\(sessionJSON("ses_child", parentID: "ses_root"))}",
      "GET /api/session/ses_sibling": "{\"data\":\(sessionJSON("ses_sibling", parentID: "ses_root"))}",
    ]
    let fixture = WireFixture { request in
      responses[request.route].map { .json(status: 200, body: $0) } ?? .status(404)
    }
    defer { fixture.close() }
    let snapshot = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(snapshot.sessions.map(\.id) == ["ses_root"])
    #expect(snapshot.activeSessionIDs == ["ses_deep", "ses_sibling"])
    #expect(snapshot.activeSessionParents == nil, "Snapshot publishes without blocking on unknown ancestry lookups")
    #expect(fixture.requests.count == 3)
    #expect(Set(fixture.requests.map(\.route)) == ["GET /api/project", "GET /api/session", "GET /api/session/active"])

    let parents = try await OpenCodeClient.liveValue.activeSessionParents(
      fixture.server,
      snapshot.activeSessionIDs,
      snapshot.sessions.map(\.id)
    )
    #expect(parents == ["ses_deep": "ses_child", "ses_child": "ses_root", "ses_sibling": "ses_root"])
    #expect(fixture.requests.count == 6)
    #expect(Set(fixture.requests.map(\.route)) == Set(responses.keys))

    // Parents never change: the next refresh is one wave, with no lookups.
    let again = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(again.activeSessionParents == parents)
    #expect(fixture.requests.count == 9)
    #expect(Set(fixture.requests.dropFirst(6).map(\.route)) == ["GET /api/project", "GET /api/session", "GET /api/session/active"])
  }

  @Test func completeHomeSnapshotResolvesActiveAncestryForOtherServersAndVoiceListing() async throws {
    let responses: [String: String] = [
      "GET /api/project": "[]",
      "GET /api/session": "{\"data\":[\(sessionJSON("ses_root")),\(sessionJSON("ses_idle"))]}",
      "GET /api/session/active": #"{"data":{"ses_deep":{"type":"busy"}}}"#,
      "GET /api/session/ses_deep": "{\"data\":\(sessionJSON("ses_deep", parentID: "ses_child"))}",
      "GET /api/session/ses_child": "{\"data\":\(sessionJSON("ses_child", parentID: "ses_root"))}",
    ]
    let fixture = WireFixture { request in
      responses[request.route].map { .json(status: 200, body: $0) } ?? .status(404)
    }
    defer { fixture.close() }

    // 1. Complete snapshot resolves unknown active ancestry in one step so
    // `ses_root` is marked busy.
    let snapshot = try await OpenCodeClient.liveValue.completeHomeSnapshot(fixture.server)
    #expect(snapshot.activeSessionParents == ["ses_deep": "ses_child", "ses_child": "ses_root"])
    let busy = SessionActivity.ancestors(of: snapshot.activeSessionIDs, parents: snapshot.activeSessionParents ?? [:])
    #expect(busy.contains("ses_root"))
    #expect(!busy.contains("ses_idle"))

    // 2. Voice session listing (`VoiceDelegatorWorkspace` `list_sessions` with no live board)
    // uses `completeHomeSnapshot` on a cold server cache and reports `ses_root` as running.
    let voiceFixture = WireFixture { request in
      responses[request.route].map { .json(status: 200, body: $0) } ?? .status(404)
    }
    defer { voiceFixture.close() }
    let workspace = VoiceDelegatorWorkspace(
      client: .liveValue,
      start: .init(
        server: voiceFixture.server,
        viewing: nil,
        draftDirectory: "/project",
        draftModel: nil,
        transcriptDelta: [],
        explained: [],
        pinned: [],
        pinnedOrder: [],
        board: { nil },
        viewingNeedsInput: false
      ),
      effects: .init(
        open: { _ in },
        explained: { _ in },
        note: { _ in }
      )
    )
    let jsonString = await workspace.run(.init(callID: "c1", name: "list_sessions", arguments: "{}"))
    let parsed = try #require(
      JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [[String: Any]]
    )
    let rootEntry = try #require(parsed.first { ($0["id"] as? String) == "ses_root" })
    let idleEntry = try #require(parsed.first { ($0["id"] as? String) == "ses_idle" })
    #expect(rootEntry["working"] as? Bool == true)
    #expect(idleEntry["working"] as? Bool == false)
  }

  @Test func sessionFamilyCommitsSixItemAncestryBatchWhenSeventhFails() async throws {
    let activeEntries = (1...7).map { "\"ses_sub_\($0)\":{\"type\":\"busy\"}" }.joined(separator: ",")
    let subPayloads = Dictionary(uniqueKeysWithValues: (1...6).map { index in
      (
        "GET /api/session/ses_sub_\(index)",
        "{\"data\":\(sessionJSON("ses_sub_\(index)", parentID: "ses_root"))}"
      )
    })
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/session":
        return .json(status: 200, body: "{\"data\":[]}")
      case "GET /api/session/active":
        return .json(status: 200, body: "{\"data\":{\(activeEntries)}}")
      case "GET /api/session/ses_sub_7":
        return .status(500)
      default:
        if let body = subPayloads[request.route] {
          return .json(status: 200, body: body)
        }
        return .status(404)
      }
    }
    defer { fixture.close() }

    let family = try await OpenCodeClient.liveValue.sessionFamily(fixture.server, rootSession)
    #expect(
      family.sessions.map(\.id) == [
        "ses_root",
        "ses_sub_1",
        "ses_sub_2",
        "ses_sub_3",
        "ses_sub_4",
        "ses_sub_5",
        "ses_sub_6",
      ]
    )
  }

  @Test func ancestryLookupsSurviveAFailedRefresh() async throws {
    let root = sessionJSON("ses_root")
    let deep = sessionJSON("ses_deep", parentID: "ses_child")
    let child = sessionJSON("ses_child", parentID: "ses_root")
    let failChild = LockIsolated(true)
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/project": .json(status: 200, body: "[]")
      case "GET /api/session": .json(status: 200, body: "{\"data\":[\(root)]}")
      case "GET /api/session/active": .json(status: 200, body: #"{"data":{"ses_deep":{"type":"busy"}}}"#)
      case "GET /api/session/ses_deep": .json(status: 200, body: "{\"data\":\(deep)}")
      case "GET /api/session/ses_child":
        failChild.value ? .status(503) : .json(status: 200, body: "{\"data\":\(child)}")
      default: .status(404)
      }
    }
    defer { fixture.close() }
    let snapshot = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(snapshot.activeSessionIDs == ["ses_deep"])
    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.activeSessionParents(
        fixture.server,
        snapshot.activeSessionIDs,
        snapshot.sessions.map(\.id)
      )
    }
    failChild.setValue(false)
    let parents = try await OpenCodeClient.liveValue.activeSessionParents(
      fixture.server,
      snapshot.activeSessionIDs,
      snapshot.sessions.map(\.id)
    )
    #expect(parents == ["ses_deep": "ses_child", "ses_child": "ses_root"])
    // The first attempt's answer about ses_deep was kept.
    #expect(fixture.requests.filter { $0.route == "GET /api/session/ses_deep" }.count == 1)
  }

  @Test(arguments: [404, 503])
  func activeAncestryOnlyIgnoresDeletedSessions(_ status: Int) async throws {
    let rootJSON = sessionJSON("ses_root")
    let childJSON = sessionJSON("ses_child", parentID: "ses_root")
    let childAvailable = LockIsolated(false)
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/project": .json(status: 200, body: "[]")
      case "GET /api/session": .json(status: 200, body: "{\"data\":[\(rootJSON)]}")
      case "GET /api/session/active": .json(status: 200, body: #"{"data":{"ses_child":{"type":"busy"}}}"#)
      case "GET /api/session/ses_child":
        childAvailable.value ? .json(status: 200, body: "{\"data\":\(childJSON)}") : .status(status)
      default: .status(status)
      }
    }
    defer { fixture.close() }
    let snapshot = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
    #expect(snapshot.activeSessionIDs == ["ses_child"])
    do {
      let parents = try await OpenCodeClient.liveValue.activeSessionParents(
        fixture.server,
        snapshot.activeSessionIDs,
        snapshot.sessions.map(\.id)
      )
      #expect(status == 404)
      #expect(parents.isEmpty)
      // Within the same active epoch (before negative-cache expiry), a 404 is not hammered again.
      let repeatParents = try await OpenCodeClient.liveValue.activeSessionParents(
        fixture.server,
        snapshot.activeSessionIDs,
        snapshot.sessions.map(\.id)
      )
      #expect(repeatParents.isEmpty)
      #expect(fixture.requests.filter { $0.route == "GET /api/session/ses_child" }.count == 1)

      // A 404 is never cached forever as a root: when a later active snapshot epoch
      // sees `ses_child` still active and the server now returns it, ancestry revalidates.
      childAvailable.setValue(true)
      let laterSnapshot = try await OpenCodeClient.liveValue.homeSnapshot(fixture.server)
      #expect(laterSnapshot.activeSessionParents == nil)
      let resolvedParents = try await OpenCodeClient.liveValue.activeSessionParents(
        fixture.server,
        laterSnapshot.activeSessionIDs,
        laterSnapshot.sessions.map(\.id)
      )
      #expect(resolvedParents == ["ses_child": "ses_root"])
      #expect(fixture.requests.filter { $0.route == "GET /api/session/ses_child" }.count == 2)
    } catch {
      #expect(status == 503)
      #expect(error.statusCode == 503)
    }
  }

  @Test func activeAncestryBoundsConcurrencyToTwoAcrossDisjointAndOverlappingTraversals() async throws {
    // 1. Disjoint Home + family traversals share the per-server permit pool of 2.
    let disjointHost = "ancestry-disjoint-\(UUID().uuidString.lowercased()).test"
    let disjointServer = OpenCodeServer(url: "https://\(disjointHost)", username: "opencode", password: "secret")
    DelayedAncestryProtocol.register(host: disjointHost, familyActiveIDs: ["ses_b1", "ses_b2", "ses_b3"])
    defer { DelayedAncestryProtocol.unregister(host: disjointHost) }

    async let disjointHome = OpenCodeClient.liveValue.activeSessionParents(
      disjointServer,
      ["ses_a1", "ses_a2", "ses_a3"],
      [rootSession.id]
    )
    async let disjointFamily = OpenCodeClient.liveValue.sessionFamily(disjointServer, rootSession)
    let (disjointParents, disjointFamilyResult) = try await (disjointHome, disjointFamily)
    #expect(disjointParents == [
      "ses_a1": "ses_root",
      "ses_a2": "ses_root",
      "ses_a3": "ses_root",
    ])
    #expect(Set(disjointFamilyResult.sessions.map(\.id)) == ["ses_root", "ses_b1", "ses_b2", "ses_b3"])
    let disjointMetrics = DelayedAncestryProtocol.metrics(for: disjointHost)
    #expect(disjointMetrics.maxInFlight <= OpenCodeClient.activeAncestryConcurrency)
    #expect(disjointMetrics.requestCount == 6)

    // 2. Partially overlapping Home + family traversals deduplicate shared IDs and bound total in-flight requests to 2.
    let overlapHost = "ancestry-overlap-\(UUID().uuidString.lowercased()).test"
    let overlapServer = OpenCodeServer(url: "https://\(overlapHost)", username: "opencode", password: "secret")
    DelayedAncestryProtocol.register(host: overlapHost, familyActiveIDs: ["ses_shared_1", "ses_shared_2", "ses_b1"])
    defer { DelayedAncestryProtocol.unregister(host: overlapHost) }

    async let overlapHome = OpenCodeClient.liveValue.activeSessionParents(
      overlapServer,
      ["ses_shared_1", "ses_shared_2", "ses_a1"],
      [rootSession.id]
    )
    async let overlapFamily = OpenCodeClient.liveValue.sessionFamily(overlapServer, rootSession)
    let (overlapParents, overlapFamilyResult) = try await (overlapHome, overlapFamily)
    #expect(overlapParents == [
      "ses_shared_1": "ses_root",
      "ses_shared_2": "ses_root",
      "ses_a1": "ses_root",
    ])
    #expect(Set(overlapFamilyResult.sessions.map(\.id)) == ["ses_root", "ses_shared_1", "ses_shared_2", "ses_b1"])
    let overlapMetrics = DelayedAncestryProtocol.metrics(for: overlapHost)
    #expect(overlapMetrics.maxInFlight <= OpenCodeClient.activeAncestryConcurrency)
    #expect(overlapMetrics.requestCount == 4, "Overlapping Home and family lookups share in-flight requests")

    // 3. The shared deduped lookup task runs its network attempt under `.once`
    // (policy-independent), while each caller owns its own retry around awaiting
    // the shared result. If a `.once` caller starts a shared lookup that fails
    // with 503 while a `.request` caller (`sessionFamily`) joins it, the `.once`
    // caller fails after 1 attempt while `sessionFamily` retries and succeeds.
    let retryHost = "ancestry-retry-\(UUID().uuidString.lowercased()).test"
    let retryServer = OpenCodeServer(url: "https://\(retryHost)", username: "opencode", password: "secret")
    DelayedAncestryProtocol.register(
      host: retryHost,
      familyActiveIDs: ["ses_shared_retry"],
      transient503IDs: ["ses_shared_retry"]
    )
    defer { DelayedAncestryProtocol.unregister(host: retryHost) }

    async let onceAncestry: Result<[String: String], Error> = {
      do {
        return .success(try await NetworkRetry.$policy.withValue(.once) {
          try await OpenCodeClient.liveValue.activeSessionParents(
            retryServer,
            ["ses_shared_retry"],
            [rootSession.id]
          )
        })
      } catch {
        return .failure(error)
      }
    }()
    async let retryingFamily = NetworkRetry.$policy.withValue(.request) {
      try await NetworkRetry.$clock.withValue(ImmediateClock()) {
        try await OpenCodeClient.liveValue.sessionFamily(retryServer, rootSession)
      }
    }
    let (onceResult, familyAfterRetry) = try await (onceAncestry, retryingFamily)
    #expect(throws: OpenCodeClientError.self) { try onceResult.get() }
    #expect(Set(familyAfterRetry.sessions.map(\.id)) == ["ses_root", "ses_shared_retry"])
    let retryMetrics = DelayedAncestryProtocol.metrics(for: retryHost)
    #expect(retryMetrics.requestCount == 2, "Shared attempt 1 failed once under .once, and the .request caller retried once")
  }

  @Test func sessionLookupRegistryPreservesRemainingWaitersOnCancelAndRestartsWhenAllWaitersCancel() async throws {
    let serverKey = "lookup-registry-\(UUID().uuidString.lowercased())"
    let expected = OpenCodeSession(
      id: "ses_target",
      title: "Target",
      projectID: "p",
      directory: "/project",
      updatedAt: Date(timeIntervalSince1970: 1),
      parentID: "ses_root"
    )

    // 1. Two waiters share one lookup; cancelling Waiter 1 ends only Waiter 1's wait,
    // keeps the underlying operation alive, and delivers the result to Waiter 2.
    let firstGate = AsyncStream<Void>.makeStream()
    let firstStarted = AsyncStream<Void>.makeStream()
    let firstCancelled = LockIsolated(false)
    let firstCallCount = LockIsolated(0)

    let waiter1 = Task {
      await OpenCodeReadCache.shared.lookupSession(server: serverKey, sessionID: "ses_shared") {
        firstCallCount.withValue { $0 += 1 }
        firstStarted.continuation.yield()
        await withTaskCancellationHandler {
          for await _ in firstGate.stream { break }
        } onCancel: {
          firstCancelled.setValue(true)
        }
        return .success(expected)
      }
    }
    for await _ in firstStarted.stream { break }

    let waiter2 = Task {
      await OpenCodeReadCache.shared.lookupSession(server: serverKey, sessionID: "ses_shared") {
        firstCallCount.withValue { $0 += 1 }
        return .success(nil)
      }
    }
    try? await Task.sleep(for: .milliseconds(20))

    waiter1.cancel()
    let result1 = await waiter1.value
    #expect(throws: OpenCodeClientError.self) { try result1.get() }
    #expect(!firstCancelled.value, "Underlying lookup stays alive while another waiter remains")

    firstGate.continuation.yield()
    firstGate.continuation.finish()
    let result2 = try await waiter2.value.get()
    #expect(result2 == expected)
    #expect(firstCallCount.value == 1)

    // 2. When the only waiter cancels, the underlying task is cancelled and removed,
    // so a subsequent caller starts a fresh lookup and receives its result.
    let soloStarted = AsyncStream<Void>.makeStream()
    let soloCancelled = AsyncStream<Void>.makeStream()
    let soloCallCount = LockIsolated(0)

    let soloWaiter = Task {
      await OpenCodeReadCache.shared.lookupSession(server: serverKey, sessionID: "ses_solo") {
        soloCallCount.withValue { $0 += 1 }
        soloStarted.continuation.yield()
        await withTaskCancellationHandler {
          try? await Task.sleep(for: .seconds(60))
        } onCancel: {
          soloCancelled.continuation.yield()
        }
        return .success(nil)
      }
    }
    for await _ in soloStarted.stream { break }
    soloWaiter.cancel()
    for await _ in soloCancelled.stream { break }
    let soloResult = await soloWaiter.value
    #expect(throws: OpenCodeClientError.self) { try soloResult.get() }

    let freshResult = try await OpenCodeReadCache.shared.lookupSession(server: serverKey, sessionID: "ses_solo") {
      soloCallCount.withValue { $0 += 1 }
      return .success(expected)
    }.get()
    #expect(freshResult == expected)
    #expect(soloCallCount.value == 2)
  }

  @Test func syntheticInboxNeverRendersModelFacingShellPayloadAsUserText() async throws {
    let fixture = pendingRequestsFixture([
      "GET /api/session/ses_child/inbox": .json(status: 200, body: #"{"data":[{"id":"msg_user","type":"user","payload":{"text":"Queued user prompt"}},{"id":"msg_shell","type":"synthetic","payload":{"text":"<shell>model-facing result</shell>","description":"xcodebuild build-for-testing","metadata":{"source":"shell","state":"completed"}}},{"id":"msg_invisible","type":"synthetic","payload":{"text":"hidden instruction"}}]}"#),
    ])
    defer { fixture.close() }

    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_child")
    #expect(inputs.map(\.id) == ["msg_user", "msg_shell"])
    #expect(inputs[0].text == "Queued user prompt")
    #expect(inputs[1].text.isEmpty)
    #expect(inputs[1].notice == .notice(id: "msg_shell", text: "Shell finished · xcodebuild build-for-testing", kind: .init(source: .shell, outcome: .finished)))

    let transcript = try OpenCodeClient.decodeTranscript(Data(#"{"data":[{"id":"msg_shell","type":"synthetic","text":"<shell state=\"completed\">raw tool output</shell>","description":"xcodebuild build-for-testing","metadata":{"source":"shell","state":"completed"}}]}"#.utf8))
    #expect(transcript == [.notice(id: "msg_shell", text: "Shell finished · xcodebuild build-for-testing", kind: .init(source: .shell, outcome: .finished))])
  }

  /// A subagent's completion, as a live V2 server reported it: first in the
  /// parent's inbox for about 30 s while the parent was busy, then in history
  /// under the same ID. Both decode to the same notice, so the row it folds
  /// into never changes on delivery.
  @Test func subagentCompletionDecodesToOneNoticeBeforeAndAfterDelivery() async throws {
    let fixture = pendingRequestsFixture([
      "GET /api/session/ses_parent/inbox": .json(status: 200, body: Self.pendingSubagentNotice),
    ])
    defer { fixture.close() }
    let notice = OpenCodeTranscriptItem.notice(
      id: "msg_11a3e095b001b2ncKsYKEYDBv2",
      text: "General finished · Small fixes: labels, rename test, awake",
      kind: .init(source: .subagent, outcome: .finished)
    )

    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_parent")
    #expect(inputs.count == 1)
    #expect(inputs[0].notice == notice)
    #expect(inputs[0].text.isEmpty)

    let history = try OpenCodeClient.decodeTranscript(Data(Self.deliveredSubagentNotice.utf8))
    #expect(history == [notice])
  }

  @Test(arguments: [
    (#"{"source":"subagent","childID":"ses_child","agent":"General","state":"error"}"#, "General failed · Review", true),
    (#"{"source":"subagent","childID":"ses_child","agent":"explore","state":"cancelled"}"#, "Explore interrupted · Review", false),
    (#"{"source":"subagent","childID":"ses_child","agent":"code-reviewer","state":"completed"}"#, "Code-Reviewer finished · Review", false),
    (#"{"source":"subagent","childID":"ses_child","state":"completed"}"#, "Subagent finished · Review", false),
    (#"{"source":"subagent","childID":"ses_child","agent":"","state":"error"}"#, "Subagent failed · Review", true),
    (#"{"source":"shell","shellID":"sh_1","state":"completed","truncated":false,"exit":0}"#, "Shell finished · Review", false),
    (#"{"source":"shell","shellID":"sh_1","state":"completed","truncated":false,"exit":1}"#, "Shell failed · Review", true),
    (#"{"source":"shell","shellID":"sh_1","state":"completed","truncated":false,"timeout":true}"#, "Shell failed · Review", true),
    (#"{"source":"shell","state":"error"}"#, "Shell failed · Review", true),
  ])
  func syntheticNoticesSayHowTheWorkEnded(metadata: String, text: String, isError: Bool) throws {
    let history = try OpenCodeClient.decodeTranscript(Data(#"{"data":[{"id":"msg_n","type":"synthetic","text":"<raw>model-facing</raw>","description":"Review","metadata":\#(metadata)}]}"#.utf8))
    guard case let .notice("msg_n", shown, error, kind?)? = history.first, history.count == 1 else {
      Issue.record("Expected one notice: \(history)")
      return
    }
    #expect(shown == text)
    #expect(error == isError)
    #expect(kind.outcome == (isError ? .failed : text.contains("interrupted") ? .cancelled : .finished))
  }

  /// Captured from `GET /api/session/<id>/inbox` on October 7, 2026; the
  /// subagent's model-facing report is shortened.
  private static let pendingSubagentNotice = #"{"data":[{"id":"msg_11a3e095b001b2ncKsYKEYDBv2","sessionID":"ses_parent","time":{"created":1791442444550},"type":"synthetic","payload":{"text":"<subagent sessionID=\"ses_child\" state=\"completed\" description=\"Small fixes: labels, rename test, awake\">\nThe baseline rename UI run on unmodified main is still going.\n</subagent>","description":"Small fixes: labels, rename test, awake","metadata":{"source":"subagent","childID":"ses_child","agent":"General","state":"completed"}},"delivery":"steer"}]}"#

  /// The same notice in `GET /api/session/<id>/message` once delivered.
  private static let deliveredSubagentNotice = #"{"data":[{"id":"msg_11a3e095b001b2ncKsYKEYDBv2","metadata":{"source":"subagent","childID":"ses_child","agent":"General","state":"completed"},"time":{"created":1791442474575},"text":"<subagent sessionID=\"ses_child\" state=\"completed\" description=\"Small fixes: labels, rename test, awake\">\nThe baseline rename UI run on unmodified main is still going.\n</subagent>","description":"Small fixes: labels, rename test, awake","type":"synthetic"}]}"#

  /// Prompts another session's agent forwarded, and a subagent's first
  /// prompt from its parent, are known as agents' messages; typed ones aren't.
  @Test func userMessagesKnowWhenAnAgentSentThem() async throws {
    let transcript = try OpenCodeClient.decodeTranscript(Data(#"{"data":[{"id":"msg_typed","type":"user","text":"Typed here","metadata":{"notification":{"callbackURL":"https://relay"}}},{"id":"msg_forwarded","type":"user","text":"Rerun the tests","metadata":{"anomaly.session":{"originSessionID":"ses_other"}}},{"id":"msg_spawned","type":"user","text":"You are a subagent spawned by another session.\nAudit the spacing."}]}"#.utf8))
    // Pages arrive newest first; only each message's source matters here.
    let byID = Dictionary(uniqueKeysWithValues: transcript.map { ($0.id, $0) })
    #expect(byID.count == 3)
    #expect(byID["msg_typed"] == .userText(id: "msg_typed", text: "Typed here"))
    #expect(byID["msg_forwarded"] == .userText(id: "msg_forwarded", text: "Rerun the tests", source: .session(id: "ses_other")))
    #expect(byID["msg_spawned"] == .userText(
      id: "msg_spawned", text: "You are a subagent spawned by another session.\nAudit the spacing.", source: .parentAgent
    ))

    let fixture = pendingRequestsFixture([
      "GET /api/session/ses_child/inbox": .json(status: 200, body: #"{"data":[{"id":"msg_typed","type":"user","payload":{"text":"Typed"}},{"id":"msg_forwarded","type":"user","delivery":"queue","payload":{"text":"From another session","metadata":{"anomaly.session":{"originSessionID":"ses_other"}}}}]}"#),
    ])
    defer { fixture.close() }
    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_child")
    #expect(inputs.map(\.source) == [nil, .session(id: "ses_other")])
  }

  @Test func transcriptSnapshotsSavedBeforeMessageSourcesStillLoad() throws {
    let saved = Data(#"{"userText":{"id":"msg_old","text":"Saved before sources"}}"#.utf8)
    #expect(try JSONDecoder().decode(OpenCodeTranscriptItem.self, from: saved) == .userText(id: "msg_old", text: "Saved before sources"))
  }

  @Test func inboxRetainsDeliveryModeForPresentation() async throws {
    let fixture = pendingRequestsFixture([
      "GET /api/session/ses_child/inbox": .json(status: 200, body: #"{"data":[{"id":"msg_steer","type":"user","delivery":"steer","payload":{"text":"Use this approach"}},{"id":"msg_queue","type":"user","delivery":"queue","payload":{"text":"Do this afterwards"}}]}"#),
    ])
    defer { fixture.close() }
    let inputs = try await OpenCodeClient.liveValue.pendingInputs(fixture.server, "ses_child")
    #expect(inputs.map(\.delivery) == [.steer, .queue])
  }

  @Test
  func currentServerStatusAndRenamedRequests() async throws {
    let fixture = pendingRequestsFixture([
      "GET /api/info": .json(status: 200, body: #"{"version":"test-current","pid":123,"urls":[],"paths":{"tmp":"/tmp"}}"#),
      "GET /api/form": .json(status: 200, body: Self.forms),
      "GET /api/session/ses_child/inbox": .json(status: 200, body: #"{"data":[{"id":"msg_queued","type":"user","payload":{"text":"Queued message"}}]}"#),
      "POST /api/experimental/session/ses_child/wait": .status(204),
      "DELETE /api/session/ses_child/form/frm_child": .status(204),
      "DELETE /api/session/ses_child": .status(204),
    ])
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue
    try await client.health(fixture.server)
    let pending = try await client.familyPendingRequests(fixture.server, ["ses_root", "ses_child"], "/project")
    #expect(pending.forms.map(\.id) == ["frm_root", "frm_child", "frm_global"])
    #expect(pending.permissions.map(\.id) == ["per_child"])
    let inputs = try await client.pendingInputs(fixture.server, "ses_child")
    #expect(inputs.first?.text == "Queued message")
    try await client.waitForIdle(fixture.server, "ses_child")
    try await client.cancelForm(fixture.server, "ses_child", "frm_child", nil)
    try await client.deleteSession(fixture.server, "ses_child")

    // Each call is one request to the current route.
    #expect(fixture.requests.map(\.route).sorted() == [
      "DELETE /api/session/ses_child",
      "DELETE /api/session/ses_child/form/frm_child",
      "GET /api/form",
      "GET /api/info",
      "GET /api/permission/request",
      "GET /api/session/ses_child/inbox",
      "POST /api/experimental/session/ses_child/wait",
    ])
  }

  @Test
  func pendingSnapshotFiltersFormsAndPermissionsToTheFamily() async throws {
    let fixture = pendingRequestsFixture()
    defer { fixture.close() }

    let pending = try await OpenCodeClient.liveValue.familyPendingRequests(fixture.server, ["ses_root", "ses_child"], "/project")

    #expect(pending.permissions.map(\.id) == ["per_child"])
    #expect(pending.forms.map(\.id) == ["frm_root", "frm_child", "frm_global"])
    #expect(pending.forms.first(where: { $0.id == "frm_child" })?.sessionID == "ses_child")
    let field = try #require(pending.forms.first?.fields.first)
    #expect(field.options?.first?.description == nil)
  }

  @Test(arguments: [
    ("GET /api/form", WireFixture.Reply.status(401), "The server rejected these credentials."),
    ("GET /api/form", .status(500), "The server returned HTTP 500."),
    ("GET /api/form", .json(status: 200, body: #"{"data":[{"id":"frm_bad"}]}"#), "The server response does not match the current OpenCode V2 contract."),
    ("GET /api/permission/request", .status(404), "The server returned HTTP 404."),
  ])
  func pendingSnapshotDoesNotTreatRealFailuresAsEmpty(route: String, reply: WireFixture.Reply, message: String) async {
    let fixture = pendingRequestsFixture([route: reply])
    defer { fixture.close() }

    do throws(OpenCodeClientError) {
      _ = try await OpenCodeClient.liveValue.familyPendingRequests(fixture.server, ["ses_root", "ses_child"], "/project")
      Issue.record("Expected the pending snapshot to fail when \(route) fails")
    } catch {
      #expect(error.message == message)
    }
  }

  @Test
  func formAndPermissionRepliesUseTheirOwningChildSession() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    try await client.replyPermission(fixture.server, "ses_child", "per_child", .once, nil)
    try await client.replyForm(fixture.server, "ses_child", "frm_child", ["q0": .string("Ship")])
    try await client.cancelForm(fixture.server, "ses_child", "frm_child", nil)

    #expect(fixture.requests.map(\.route) == [
      "POST /api/session/ses_child/permission/per_child/reply",
      "POST /api/session/ses_child/form/frm_child/reply",
      "DELETE /api/session/ses_child/form/frm_child",
    ])
    #expect(try fixture.requests[0].json() == ["decision": "once"] as NSDictionary)
    #expect(try fixture.requests[1].json() == ["answer": ["q0": "Ship"]] as NSDictionary)
    #expect(fixture.requests[2].queryValue("message") == nil)
  }

  @Test
  func denialsAndDismissalsCarryTheirReason() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    try await client.replyPermission(fixture.server, "ses_child", "per_child", .reject, "Write to run-2 instead")
    try await client.cancelForm(fixture.server, "ses_child", "frm_child", "Don’t ask, draft it")
    try await client.replyPermission(fixture.server, "ses_child", "per_child", .reject, "")

    #expect(try fixture.requests[0].json() == ["decision": "reject", "message": "Write to run-2 instead"] as NSDictionary)
    #expect(fixture.requests[1].route == "DELETE /api/session/ses_child/form/frm_child")
    #expect(fixture.requests[1].queryValue("message") == "Don’t ask, draft it")
    #expect(try fixture.requests[2].json() == ["decision": "reject"] as NSDictionary)
  }

  @Test
  func globalFormRepliesAndCancellationsScopeToLocationDirectory() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    try await client.replyForm(fixture.server, "global", "frm_global", ["mode": .string("anon")], directory: "/project")
    try await client.cancelForm(fixture.server, "global", "frm_global", "Skip for now", directory: "/project")
    try await client.replyForm(fixture.server, "ses_child", "frm_child", ["q0": .string("Ship")], directory: "/project")

    #expect(fixture.requests.map(\.route) == [
      "POST /api/session/global/form/frm_global/reply",
      "DELETE /api/session/global/form/frm_global",
      "POST /api/session/ses_child/form/frm_child/reply",
    ])
    #expect(fixture.requests[0].queryValue("location[directory]") == "/project")
    #expect(try fixture.requests[0].json() == ["answer": ["mode": "anon"]] as NSDictionary)
    #expect(fixture.requests[1].queryValue("location[directory]") == "/project")
    #expect(fixture.requests[1].queryValue("message") == "Skip for now")
    #expect(fixture.requests[2].queryValue("location[directory]") == nil)
  }

  @Test
  func permissionRequestsDecodeTheirSourceAndEditPreview() throws {
    let json = #"""
    {"id":"per_edit","sessionID":"ses_child","action":"edit","resources":["App.swift"],"save":["*"],
     "metadata":{"files":[{"file":"App.swift","patch":"@@ -1 +1 @@\n-old\n+new","additions":1,"deletions":1,"status":"modified"}]},
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"},"message":"ignored"}
    """#
    let request = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(json.utf8))
    #expect(request.source == .init(messageID: "msg_1", id: "call_1"))
    #expect(request.filePreview?.file == "App.swift")
    #expect(request.filePreview?.patch.contains("+new") == true)
  }

  @Test
  func declinesReadAsAnswersNotFailures() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[{"id":"msg_a","type":"assistant","content":[
      {"type":"tool","id":"call_q","name":"question","state":{"status":"completed","input":{"questions":[{"question":"Bring Slack forward?","header":"Send in Slack","options":[]}]},"metadata":{"answers":[["Bring Slack forward"]]}}},
      {"type":"tool","id":"call_d","name":"shell","state":{"status":"error","input":{"command":"rm -rf .lab-output"},"error":{"type":"aborted","message":"The user declined this tool call"}}},
      {"type":"tool","id":"call_r","name":"shell","state":{"status":"error","input":{"command":"rm -rf .lab-output"},"error":{"type":"permission.rejected","message":"Use run-2"}}},
      {"type":"tool","id":"call_x","name":"question","state":{"status":"error","input":{"questions":[{"question":"Which?","header":"","options":[]}]},"error":{"type":"aborted","message":"The user dismissed this question"}}},
      {"type":"tool","id":"call_f","name":"shell","state":{"status":"error","input":{"command":"false"},"error":{"type":"tool.execution","message":"exit 1"}}}
    ]}]}
    """#.utf8))
    let calls = items.compactMap { item -> OpenCodeToolCall? in
      if case let .tool(_, call) = item { return call } else { return nil }
    }
    #expect(calls.map(\.decline) == [nil, .denied, .denied, .dismissed, nil])
    #expect(calls[0].questionAnswers == [["Bring Slack forward"]])
    #expect(calls[1].declineReason == nil)
    #expect(calls[2].declineReason == "Use run-2")
    #expect(calls[3].declineReason == nil)
  }

  @Test
  func decodesDetailedToolStatesAndShellOutput() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[
      {"id":"msg_shell","type":"shell","shellID":"sh_1","command":"git status","status":"exited","exit":0,"output":{"output":"clean"}},
      {"id":"msg_failed_shell","type":"shell","shellID":"sh_2","command":"false","status":"exited","exit":1,"output":{"output":""}},
      {"id":"msg_assistant","type":"assistant","content":[
        {"type":"reasoning","text":"Thinking","state":{"itemId":"reasoning_1","reasoningEncryptedContent":"opaque"}},
        {"type":"tool","id":"call_1","name":"edit","state":{"status":"completed","input":{"path":"App.swift"},"content":[{"type":"text","text":"Edited App.swift"}],"metadata":{"files":[{"file":"App.swift","patch":"@@ -1 +1 @@"}]}}},
        {"type":"tool","id":"call_2","name":"shell","state":{"status":"error","input":{"command":"false"},"error":{"type":"tool.execution","message":"Exited 1"},"content":[{"type":"text","text":"partial"}]}}
      ]}
    ]}
    """#.utf8))

    #expect(items.count == 4)
    let calls = items.compactMap { item -> OpenCodeToolCall? in
      guard case let .tool(_, call) = item else { return nil }
      return call
    }
    guard let shell = calls.first(where: { $0.callID == "sh_1" }),
          let failedShell = calls.first(where: { $0.callID == "sh_2" }),
          let edit = calls.first(where: { $0.callID == "call_1" }),
          let failed = calls.first(where: { $0.callID == "call_2" }) else {
      Issue.record("Expected three tool transcript items")
      return
    }
    #expect(shell.subtitle == "git status")
    #expect(shell.output == ["clean"])
    #expect(failedShell.status == .error)
    #expect(failedShell.error == "Command exited with code 1")
    #expect(edit.callID == "call_1")
    #expect(edit.messageID == "msg_assistant")
    #expect(edit.subtitle == "App.swift")
    #expect(edit.output == ["Edited App.swift"])
    #expect(edit.metadata["files"] != nil)
    #expect(failed.status == .error)
    #expect(failed.error == "Exited 1")
    #expect(failed.output == ["partial"])
  }

  @Test func toolRowsUseDesktopNamesDetailsAndReadableArguments() {
    func call(_ name: String, _ input: [String: OpenCodeJSONValue]) -> OpenCodeToolCall {
      .test(callID: "c", name: name, input: .object(input))
    }
    let shell = call("shell", [
      "command": .string("swift test --filter Layout\necho done"),
      "description": .string("Check session layout"),
      "timeout": .number(120_000),
    ])
    #expect(shell.displayName == "Shell")
    #expect(call("bash", [:]).displayName == "Shell")
    #expect(shell.subtitle == "swift test --filter Layout", "Shell rows show the command, like the desktop app")
    #expect(shell.arguments.map(\.key) == ["timeout"], "The command and description are not repeated as arguments")
    #expect(shell.arguments.first?.value == "120000")

    let read = call("read", ["path": .string("/repo/OpenCode/SessionView.swift"), "offset": .number(40)])
    #expect(read.subtitle == "SessionView.swift")
    #expect(read.arguments.map(\.key) == ["offset", "path"])
    #expect(call("todo_write", [:]).displayName == "Todo write")
    #expect(call("grep", ["pattern": .string("TODO"), "include": .array([.string("*.swift")])]).arguments.first { $0.key == "include" }?.value == #"["*.swift"]"#)

    var streaming = call("edit", [:])
    streaming.input = .string(#"{"path": "a.sw"#)
    #expect(streaming.arguments.map(\.key) == ["input"], "Partial streamed input stays readable text")
  }

  @Test func toolResultFileBlocksProjectImageAttachments() throws {
    let png = try #require(UIImage(systemName: "photo")?.pngData())
    let image = ["type": "file", "mime": "image/png", "name": "preview.png",
                 "uri": "data:image/png;base64,\(png.base64EncodedString())"]
    let upperImage = ["type": "file", "mime": "IMAGE/PNG", "name": "preview-upper.png",
                      "uri": "data:IMAGE/PNG;base64,\(png.base64EncodedString())"]
    let content: [[String: String]] = [
      ["type": "text", "text": "Image read successfully"],
      image,
      ["type": "file", "mime": "application/pdf", "uri": "data:application/pdf;base64,AA=="],
      upperImage,
      ["type": "file", "mime": "image/png", "uri": "https://example.test/remote.png"],
    ]
    let payload: [String: Any] = ["data": [[
      "id": "msg_reply", "type": "assistant", "content": [[
        "type": "tool", "id": "call_read", "name": "read", "state": [
          "status": "completed", "input": ["path": "preview.png"], "content": content,
        ],
      ]],
    ]]]
    let items = try OpenCodeClient.decodeTranscript(JSONSerialization.data(withJSONObject: payload))
    let call = try #require(items.compactMap { item -> OpenCodeToolCall? in
      guard case let .tool(_, call) = item else { return nil }
      return call
    }.first)
    #expect(call.output == ["Image read successfully"])
    #expect(call.imageAttachments.map(\.id) == [
      "msg_reply-tool-call_read-image-1", "msg_reply-tool-call_read-image-3",
    ])
    #expect(call.imageAttachments.map(\.data) == [png, png])

    // Old persisted transcript snapshots have no `images` key.
    let old = try JSONEncoder().encode(OpenCodeToolCall(
      callID: "call_old", name: "read", status: .completed, input: .null,
      output: ["Done"], error: nil, metadata: [:]
    ))
    let legacy = try JSONDecoder().decode(OpenCodeToolCall.self, from: old)
    #expect(legacy.imageAttachments.isEmpty)
  }

  @Test func transcriptPageKeepsOpaqueCursorAndChronologicalItems() throws {
    let page = try OpenCodeClient.decodeTranscriptPage(Data(#"{"data":[{"id":"newer","type":"user","text":"Newer"},{"id":"older","type":"user","text":"Older"}],"cursor":{"previous":"newer-page","next":"opaque/older+page="}}"#.utf8))
    #expect(page.items == [.userText(id: "older", text: "Older"), .userText(id: "newer", text: "Newer")])
    #expect(page.next == "opaque/older+page=")
    let last = try OpenCodeClient.decodeTranscriptPage(Data(#"{"data":[],"cursor":{}}"#.utf8))
    #expect(last.next == nil)
  }

  @Test func boundedJSONKeepsSmallValuesAndTrimsLargeOnesDeterministically() {
    // Multi-byte text is bounded by characters, not bytes.
    #expect(OpenCodeJSONValue.string("ééé").bounded(stringLimit: 3) == .string("ééé"))
    #expect(OpenCodeJSONValue.string("abcd").bounded(stringLimit: 3) == .string("abc\n… output truncated"))

    let small = OpenCodeJSONValue.object(["b": .array([.string("abcd"), .null]), "a": .bool(true)])
    #expect(small.bounded(stringLimit: 3, collectionLimit: 2)
      == .object(["b": .array([.string("abc\n… output truncated"), .null]), "a": .bool(true)]))

    let large = OpenCodeJSONValue.object(Dictionary(uniqueKeysWithValues: (0..<5).map { ("k\($0)", .number(Double($0))) }))
    #expect(large.bounded(collectionLimit: 3) == .object(["k0": .number(0), "k1": .number(1), "k2": .number(2)]))
    #expect(OpenCodeJSONValue.array((0..<5).map { .number(Double($0)) }).bounded(collectionLimit: 3)
      == .array([.number(0), .number(1), .number(2)]))
  }

  @Test func runErrorsReadInPlainWordsWithTheirRawCodeKept() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[
      {"id":"msg_idle","type":"idle","outcome":"failed","error":{"type":"provider.no-route","message":"Model unavailable: fixture/x"}},
      {"id":"msg_dropped","type":"assistant","content":[],"error":{"type":"provider.transport","message":"Connection lost while reading the response: ECONNRESET"}},
      {"id":"msg_filter","type":"assistant","content":[],"error":{"type":"provider.content-filter","message":"Provider blocked the response"}},
      {"id":"msg_long","type":"assistant","content":[],"error":{"type":"provider.invalid-request","message":"prompt is too long: 214733 tokens > 200000 maximum","status":400}},
      {"id":"msg_rate","type":"assistant","content":[],"error":{"type":"provider.rate-limit","message":"Rate limited {\"code\":429}","status":429}},
      {"id":"msg_stopped","type":"assistant","content":[],"error":{"type":"aborted","message":"Step interrupted"}},
      {"id":"msg_ok","type":"idle","outcome":"succeeded"}
    ]}
    """#.utf8))
    let errors = items.compactMap { item -> (String, OpenCodeRunError)? in
      guard case let .runError(id, error) = item else { return nil }
      return (id, error)
    }
    // The server lists newest first; the transcript is chronological.
    #expect(errors.map(\.0) == ["msg_stopped-error", "msg_rate-error", "msg_long-error", "msg_filter-error", "msg_dropped-error", "msg_idle"])
    #expect(errors.map(\.1.line) == [
      "Interrupted",
      "Rate limit reached",
      "Session too long for this model",
      "Safety filter blocked the reply",
      "Connection to the model dropped",
      "This model isn’t available",
    ])
    #expect(errors.map(\.1.action) == [nil, .tryAgain, .compact, .edit, .tryAgain, .switchModel])
    #expect(errors[1].1.details == "provider.rate-limit · 429\nRate limited {\"code\":429}")
    #expect(errors[5].1.beforeReply)
    #expect(errors[0].1.isStop && errors[0].1.actions.isEmpty)
  }

  @Test func aRetryingStepCountsDownOnTheWorkingLine() throws {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[
      {"id":"msg_a","type":"assistant","content":[],"retry":{"attempt":2,"at":1760000030000,"error":{"type":"provider.rate-limit","message":"Rate limited","status":429}}}
    ]}
    """#.utf8))
    guard case let .runRetry(id, retry) = items.last else { Issue.record("no retry: \(items)"); return }
    #expect(id == "msg_a-retry")
    #expect(retry.attempt == 2)
    #expect(retry.title(at: Date(timeIntervalSince1970: 1_760_000_026)) == "Rate limit reached · retrying in 4 s")
    #expect(retry.title(at: Date(timeIntervalSince1970: 1_760_000_031)) == "Rate limit reached · retrying")
    // Nothing of its own in the transcript.
    #expect(TranscriptEntry.build(from: items).isEmpty)
    let working = WorkingActivity(retry: WorkingActivity.retry(in: items))
    #expect(working.title(at: Date(timeIntervalSince1970: 1_760_000_020)) == "Rate limit reached · retrying in 10 s")
    #expect(working.title(at: Date(timeIntervalSince1970: 1_760_000_040)) == "Working")
  }

  @Test func aFailedRunShowsItsStepsErrorOnceNotTheIdleRepeat() {
    let error = OpenCodeRunError(type: "provider.content-filter", message: "Provider blocked the response")
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u", text: "Fix it"),
      .runError(id: "msg_a-error", error: error),
      .runError(id: "msg_idle", error: OpenCodeRunError(type: error.type, message: error.message, beforeReply: true)),
      .userText(id: "msg_u2", text: "Try another way"),
      .runError(id: "msg_idle2", error: OpenCodeRunError(type: "provider.no-route", message: "", beforeReply: true)),
    ]
    let ids = TranscriptEntry.build(from: items).compactMap { entry -> String? in
      if case let .single(.runError(id, _)) = entry { id } else { nil }
    }
    #expect(ids == ["msg_a-error", "msg_idle2"])
  }

  @Test func decodesCompactionStatesLikeTheTUI() throws {
    let tokens = #""tokens":{"input":1000,"output":200,"reasoning":50,"cache":{"read":300,"write":0}}"#
    let json = """
    {"data":[
      {"id":"c_run","type":"compaction","status":"running","reason":"auto","summary":"","recent":""},
      {"id":"c_done","type":"compaction","status":"completed","reason":"manual","summary":"  ## Summary\\nKept the plan.  ","recent":"",\(tokens)},
      {"id":"c_provider","type":"compaction","status":"completed","reason":"auto","summary":"","recent":"","providerContext":{"id":"ctx"}},
      {"id":"c_abort","type":"compaction","status":"failed","reason":"manual","error":{"type":"aborted","message":"Aborted"}},
      {"id":"c_fail","type":"compaction","status":"failed","reason":"auto","error":{"type":"unknown","message":"Summary hit the output limit"},\(tokens)}
    ]}
    """
    let items = try OpenCodeClient.decodeTranscript(Data(json.utf8))
    let infos = items.compactMap { item -> OpenCodeCompaction? in
      guard case let .compaction(_, info) = item else { return nil }
      return info
    }
    // The server lists newest first; the transcript is chronological.
    #expect(Array(infos.reversed()) == [
      .init(status: .running),
      .init(status: .completed, summary: OpenCodeMarkdownBlock.blocks(from: "## Summary\nKept the plan."), inputTokens: 1300, outputTokens: 250),
      .init(status: .completed, isProvider: true),
      .init(status: .cancelled),
      .init(status: .failed, errorMessage: "Summary hit the output limit", inputTokens: 1300, outputTokens: 250),
    ])
    #expect(OpenCodeMarkdownBlock.markdown(from: Array(infos.reversed())[1].summary) == "## Summary\n\nKept the plan.")

    // A snapshot persisted before compaction states still decodes.
    let legacy = try JSONDecoder().decode(OpenCodeTranscriptItem.self, from: Data(#"{"compaction":{"id":"old"}}"#.utf8))
    #expect(legacy == .compaction(id: "old"))
  }

  @Test
  func questionToolInputSupportsChoiceMultipleAndFreeResponsePrompts() throws {
    let input = try JSONDecoder().decode(OpenCodeJSONValue.self, from: Data(#"""
    {"questions":[
      {"header":"Scope","question":"What should ship?","multiple":false,"options":[
        {"label":"App only","description":"Smallest change"},
        {"label":"Everything","description":"Include related work"}
      ]},
      {"header":"Checks","question":"Which checks should run?","multiple":true,"custom":true,"options":[
        {"label":"Unit tests","description":"Fast"},
        {"label":"Simulator","description":"Full UI"}
      ]},
      {"question":"Anything else?","custom":true}
    ]}
    """#.utf8))
    let call = OpenCodeToolCall.test(callID: "call_question", name: "question", status: .running, input: input)

    let questions = try #require(call.questions)
    #expect(questions == [
      OpenCodeQuestion(question: "What should ship?", header: "Scope"),
      OpenCodeQuestion(question: "Which checks should run?", header: "Checks"),
      OpenCodeQuestion(question: "Anything else?", header: ""),
    ])
  }

  @Test
  func malformedQuestionToolInputFallsBackToGenericToolUI() throws {
    let input = try JSONDecoder().decode(OpenCodeJSONValue.self, from: Data(#"""
    {"questions":[{"header":"Missing question"},{"question":"  "}]}
    """#.utf8))
    let call = OpenCodeToolCall.test(callID: "call_question", name: "question", status: .running, input: input)

    #expect(call.questions == nil)
  }

  @Test
  func formConditionsAndAcknowledgementsFollowV2Semantics() throws {
    let fields = try JSONDecoder().decode([OpenCodeFormField].self, from: Data(#"""
    [
      {"key":"conditional","type":"string","when":[{"key":"choice","op":"neq","value":"skip"}]},
      {"key":"member","type":"string","when":[{"key":"choices","op":"eq","value":"one"}]},
      {"key":"external","type":"external","url":"https://example.com"},
      {"key":"boolean","type":"boolean","required":true}
    ]
    """#.utf8))

    #expect(!fields[0].isVisible(answers: [:]))
    #expect(fields[0].isVisible(answers: ["choice": .string("other")]))
    #expect(fields[1].isVisible(answers: ["choices": .strings(["one", "two"])]))
    #expect(fields[2].validationError(value: .boolean(false)) == "Complete this step")
    #expect(fields[2].validationError(value: .boolean(true)) == nil)
    #expect(fields[3].validationError(value: .boolean(false)) == nil)
  }

  @Test
  func formVisibilityIsProgressiveAcrossHiddenFields() throws {
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
    {"id":"frm_1","sessionID":"ses_1","title":"Conditional","fields":[
      {"key":"a","type":"boolean"},
      {"key":"b","type":"string","when":[{"key":"a","op":"eq","value":true}]},
      {"key":"c","type":"string","when":[{"key":"b","op":"eq","value":"show"}]},
      {"key":"external","type":"external","url":"https://example.com"}
    ]}
    """#.utf8))
    let answers: [String: OpenCodeFormValue] = ["a": .boolean(false), "b": .string("show")]
    #expect(form.activeFields(answers: answers).map(\.key) == ["a", "external"])
    #expect(form.defaultAnswers["external"] == .boolean(false))
  }

  // MARK: Pending-request server

  nonisolated private static let forms = #"{"data":[{"id":"frm_root","sessionID":"ses_root","title":"Questions","metadata":{"kind":"question"},"fields":[{"key":"q0","type":"string","options":[{"value":"Ship","label":"Ship"}],"custom":true}]},{"id":"frm_child","sessionID":"ses_child","title":"Child questions","fields":[{"key":"q0","type":"string"}]},{"id":"frm_global","sessionID":"global","title":"Sign in","fields":[{"key":"token","type":"string"}]},{"id":"frm_other","sessionID":"ses_other","title":"Other session","fields":[{"key":"q0","type":"string"}]}]}"#

  /// The server's pending requests for `/project`. Each `overrides` entry
  /// replaces one route's reply, keyed by `Request.route`.
  private func pendingRequestsFixture(_ overrides: [String: WireFixture.Reply] = [:]) -> WireFixture {
    WireFixture { request in
      let locationReads = ["/api/permission/request", "/api/form"]
      if locationReads.contains(request.path), request.method != "GET" || request.queryValue("location[directory]") != "/project" {
        return .status(400)
      }
      if let reply = overrides[request.route] { return reply }
      switch request.route {
      case "GET /api/permission/request":
        return .json(status: 200, body: #"{"data":[{"id":"per_child","sessionID":"ses_child","action":"shell","resources":["git status"]},{"id":"per_other","sessionID":"ses_other","action":"shell","resources":["pwd"]}]}"#)
      case "GET /api/form":
        return .json(status: 200, body: Self.forms)
      default:
        return .status(404)
      }
    }
  }
}

nonisolated private final class DelayedAncestryProtocol: URLProtocol, @unchecked Sendable {
  struct Metrics: Sendable {
    var requestCount = 0
    var inFlight = 0
    var maxInFlight = 0
    var familyActiveIDs: [String] = []
    var transient503IDs: Set<String> = []
    var attemptsByID: [String: Int] = [:]
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var hosts: [String: Metrics] = [:]
  private static let registered = URLProtocol.registerClass(DelayedAncestryProtocol.self)

  static func register(
    host: String,
    familyActiveIDs: [String] = [],
    transient503IDs: Set<String> = []
  ) {
    _ = registered
    TestNetworkBlock.registerMockHost(host)
    lock.withLock {
      hosts[host] = Metrics(familyActiveIDs: familyActiveIDs, transient503IDs: transient503IDs)
    }
  }

  static func unregister(host: String) {
    TestNetworkBlock.unregisterMockHost(host)
    _ = lock.withLock { hosts.removeValue(forKey: host) }
  }

  static func metrics(for host: String) -> Metrics {
    lock.withLock { hosts[host] ?? Metrics() }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    guard let host = request.url?.host else { return false }
    return lock.withLock { hosts[host] != nil }
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let host = url.host else { return }
    let path = url.path
    if path == "/api/session" {
      respond(url: url, body: #"{"data":[]}"#)
      return
    }
    if path == "/api/session/active" {
      let activeIDs = Self.lock.withLock { Self.hosts[host]?.familyActiveIDs ?? [] }
      let entries = activeIDs.map { "\"\($0)\":{\"type\":\"busy\"}" }.joined(separator: ",")
      respond(url: url, body: "{\"data\":{\(entries)}}")
      return
    }
    let id = String(path.dropFirst("/api/session/".count))
    let shouldFail503 = Self.lock.withLock { () -> Bool in
      guard var entry = Self.hosts[host] else { return false }
      entry.requestCount += 1
      entry.inFlight += 1
      entry.maxInFlight = max(entry.maxInFlight, entry.inFlight)
      let attempt = (entry.attemptsByID[id] ?? 0) + 1
      entry.attemptsByID[id] = attempt
      Self.hosts[host] = entry
      return entry.transient503IDs.contains(id) && attempt == 1
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(35)) { [self] in
      Self.lock.withLock {
        Self.hosts[host]?.inFlight -= 1
      }
      if shouldFail503 {
        respond(url: url, statusCode: 503, body: #"{"error":{"message":"Unavailable"}}"#)
        return
      }
      respond(url: url, body: "{\"data\":\(sessionJSON(id, parentID: "ses_root"))}")
    }
  }

  private func respond(url: URL, statusCode: Int = 200, body: String) {
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

nonisolated private func sessionJSON(_ id: String, parentID: String? = nil) -> String {
  let parentFragment = parentID.map { ",\"parentID\":\"\($0)\"" } ?? ""
  return "{\"id\":\"\(id)\",\"projectID\":\"p\",\"title\":\"\(id)\",\"location\":{\"directory\":\"/project\"},\"time\":{\"updated\":1000}\(parentFragment)}"
}
