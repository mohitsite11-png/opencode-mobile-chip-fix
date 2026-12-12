import Combine
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
import XCTest
@testable import OpenCode

/// Perf benchmark for the transcript load pipeline. Skipped unless BENCH=1.
/// Run:
///   xcodebuild ... test -only-testing:OpenCodeTests/TranscriptBenchmarkTests \
///     TEST_RUNNER_BENCH=1 TEST_RUNNER_OPENCODE_PASSWORD=... TEST_RUNNER_BENCH_SESSION=ses_...
struct TranscriptBenchmarkTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["BENCH"] == "1"), .timeLimit(.minutes(5)))
  func transcriptLoadStages() async throws {
    try await TestNetworkBlock.withRealNetworkAllowed {
      let env = ProcessInfo.processInfo.environment
      let password = env["OPENCODE_PASSWORD"] ?? ""
      let sessionID = env["BENCH_SESSION"] ?? ""
      let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: password)

      var url = URLComponents(string: server.url)!
      url.path = "/api/session/\(sessionID)/message"
      url.queryItems = [URLQueryItem(name: "order", value: "desc"), URLQueryItem(name: "limit", value: "60")]
      var request = URLRequest(url: url.url!)
      let credentials = Data("\(server.username):\(server.password)".utf8).base64EncodedString()
      request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")

      struct Payload: Decodable {
        var data: [Msg]
        struct Msg: Decodable {
          var id: String
          var type: String
          var text: String?
          var content: [Part]?
          struct Part: Decodable {
            var type: String
            var text: String?
            var name: String?
          }
        }
      }

      func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
      }

      var fetchMs: [Double] = []
      var decodeMs: [Double] = []
      var mapMs: [Double] = []
      var totalMs: [Double] = []
      var payloadBytes = 0

      for run in 0..<8 {
        let fetchStart = Date()
        let (data, _) = try await URLSession.shared.data(for: request)
        let fetchEnd = Date()
        payloadBytes = data.count

        let decodeStart = Date()
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let decodeEnd = Date()

        let mapStart = Date()
        var blockCount = 0
        for message in payload.data {
          for part in message.content ?? [] where part.type == "text" {
            blockCount += OpenCodeMarkdownBlock.blocks(from: part.text ?? "").count
          }
        }
        let mapEnd = Date()

        let totalStart = Date()
        _ = try await OpenCodeClient.liveValue.transcript(server, sessionID, 30)
        let totalEnd = Date()

        if run == 0 { continue } // warmup
        fetchMs.append(fetchEnd.timeIntervalSince(fetchStart) * 1000)
        decodeMs.append(decodeEnd.timeIntervalSince(decodeStart) * 1000)
        mapMs.append(mapEnd.timeIntervalSince(mapStart) * 1000)
        totalMs.append(totalEnd.timeIntervalSince(totalStart) * 1000)
        _ = blockCount
      }

      print("METRIC transcript_fetch_ms=\(median(fetchMs).rounded())")
      print("METRIC transcript_decode_ms=\(median(decodeMs).rounded())")
      print("METRIC transcript_map_ms=\(median(mapMs).rounded())")
      print("METRIC transcript_total_ms=\(median(totalMs).rounded())")
      print("METRIC transcript_payload_bytes=\(payloadBytes)")
      print("METRIC transcript_total_best_ms=\(totalMs.min()!.rounded()) worst=\(totalMs.max()!.rounded())")
    }
  }

  @Test @MainActor
  func backgroundStreamingIsolationAndScrollFastPathRegression() async {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let openProject = OpenCodeProject(id: "proj_0", name: "Proj 0", directory: "/Users/kit/code/proj_0")
    let bgProject = OpenCodeProject(id: "proj_1", name: "Proj 1", directory: "/Users/kit/code/proj_1")
    let openSession = OpenCodeSession(id: "ses_open", title: "Open", projectID: openProject.id, directory: openProject.directory, updatedAt: baseTime)
    let bgSession = OpenCodeSession(id: "ses_bg", title: "Background", projectID: bgProject.id, directory: bgProject.directory, updatedAt: baseTime.addingTimeInterval(-10))
    let initialItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Initial reply")),
    ]

    let attentionCalls = LockIsolated(0)
    let bgTranscriptCalls = LockIsolated(0)
    let clock = TestClock()

    var homeState = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var s = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [openProject, bgProject],
          sessions: [openSession, bgSession],
          activeSessionIDs: [openSession.id, bgSession.id]
        )
      )
      s.hasConnected = true
      s.connectionStatus = .connected
      s.isEventStreamLive = true
      s.noticeReadiness = .settled
      s.transcriptCache[bgSession.id] = initialItems
      var detail = s.makeDetail(for: openSession, cachedItems: initialItems, reason: "test")
      detail.isVisible = true
      detail.hasRenderedFirstContentFrame = true
      detail.initialTranscriptIsFresh = true
      detail.familyReadAt = baseTime
      detail.shells = [
        OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: openSession.id, isUserCommand: false, isListed: true, startedAt: baseTime),
      ]
      s.sessionDetail = detail
      return s
    }

    #expect(homeState.sessionDetail?.streamIsHealthy == true)

    let store = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
      $0.openCodeClient.homeAttention = { _, _, _ in
        attentionCalls.withValue { $0 += 1 }
        return []
      }
      $0.openCodeClient.transcript = { _, sessionID, _ in
        if sessionID == bgSession.id {
          bgTranscriptCalls.withValue { $0 += 1 }
        }
        return initialItems
      }
      $0.openCodeClient.homeSnapshot = { _ in
        OpenCodeHomeSnapshot(
          projects: [openProject, bgProject],
          sessions: [openSession, bgSession],
          activeSessionIDs: [openSession.id]
        )
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // 1. Background session spawning a child and starting/ending runs does not
    // invalidate open session's familyReadAt or mutate open session's transcriptSubagents.
    let subagentsBefore = store.state.sessionDetail?.transcriptSubagents
    await store.send(.serverEvent(.sessionCreated(sessionID: "ses_bg_child", parentID: bgSession.id)))
    #expect(store.state.sessionDetail?.familyReadAt == baseTime)
    await store.send(.serverEvent(.executionStarted(sessionID: "ses_bg_child")))
    #expect(store.state.sessionDetail?.transcriptSubagents == subagentsBefore)

    // 2. Cached background session streaming debounces its 2s refresh on each .contentBatch.
    await store.send(.serverEvent(.contentBatch(sessionID: bgSession.id, events: [.textDelta(messageID: "msg_b1", ordinal: 0, delta: "A")])))
    await clock.advance(by: .milliseconds(1500))
    await store.send(.serverEvent(.contentBatch(sessionID: bgSession.id, events: [.textDelta(messageID: "msg_b1", ordinal: 0, delta: "B")])))
    await clock.advance(by: .milliseconds(1500))
    #expect(bgTranscriptCalls.value == 0)
    await clock.advance(by: .milliseconds(600))
    #expect(bgTranscriptCalls.value == 1)

    // 3. Snapshot refresh while event stream is live, notices are settled, and
    // attentionDirectories is unchanged does not re-poll homeAttention.
    let unchangedSnapshot = OpenCodeHomeSnapshot(
      projects: [openProject, bgProject],
      sessions: [openSession, bgSession],
      activeSessionIDs: store.state.activeSessionIDs,
      activeSessionParents: store.state.activeSessionParents
    )
    await store.send(.snapshotRefreshed(unchangedSnapshot))
    await clock.advance(by: .milliseconds(300))
    #expect(attentionCalls.value == 0)

    // 4. Chrome properties do not register observation on `items` during streaming deltas.
    var chromeInvalidated = false
    if let detail = store.state.sessionDetail {
      withObservationTracking {
        _ = detail.errorMessage
        _ = detail.isTranscriptLoading
        _ = detail.hasBackgroundWork
        _ = detail.backgroundShells
        _ = detail.canChooseProject
      } onChange: {
        MainActor.assumeIsolated {
          chromeInvalidated = true
        }
      }
    }
    await store.send(.sessionDetail(.presented(.contentBatch(
      sessionID: openSession.id,
      events: [.textStarted(messageID: "msg_a1", ordinal: 0), .textDelta(messageID: "msg_a1", ordinal: 0, delta: " more text")]
    ))))
    #expect(!chromeInvalidated)

    // 5. ProjectionCache and Configuration tail fast-path produce identical entries to a cold build.
    let cache = SessionTranscriptView.ProjectionCache()
    let d1 = store.state.sessionDetail!
    let vis1 = cache.resolveVisibleItems(
      items: d1.items,
      visibleLimit: d1.visibleLimit,
      browsingWindowStartID: d1.browsingWindowStartID,
      revertMessageID: nil,
      compute: { d1.visibleItems }
    )
    let (entries1, _) = cache.resolveEntries(
      visibleItems: vis1,
      allItems: d1.items,
      showsWorking: true,
      failedFinale: false,
      models: [],
      sentNow: nil,
      mark: nil,
      now: baseTime
    )
    await store.send(.sessionDetail(.presented(.contentBatch(
      sessionID: openSession.id,
      events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " and tail delta")]
    ))))
    let d2 = store.state.sessionDetail!
    let vis2 = cache.resolveVisibleItems(
      items: d2.items,
      visibleLimit: d2.visibleLimit,
      browsingWindowStartID: d2.browsingWindowStartID,
      revertMessageID: nil,
      compute: { d2.visibleItems }
    )
    let (entries2, _) = cache.resolveEntries(
      visibleItems: vis2,
      allItems: d2.items,
      showsWorking: true,
      failedFinale: false,
      models: [],
      sentNow: nil,
      mark: nil,
      now: baseTime
    )
    let coldEntries2 = TranscriptTimeStamps.inserting(
      TranscriptTimeStamps.stamps(in: d2.items, sentNow: nil, now: baseTime),
      into: TranscriptEntry.build(from: d2.visibleItems, isRunning: true, models: [])
    )
    #expect(entries2 == coldEntries2)
    #expect(entries1.count == entries2.count)
    #expect(entries1.last != entries2.last)
    await store.skipInFlightEffects()
  }

  @Test @MainActor
  func appFeatureStoreBuildsReducerBodiesOncePerInstance() {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let project = OpenCodeProject(id: "proj_0", name: "Proj 0", directory: "/Users/kit/code/proj_0")
    let openSession = OpenCodeSession(id: "ses_open", title: "Open", projectID: project.id, directory: project.directory, updatedAt: baseTime)
    let initialItems: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Hello"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply")),
    ]

    let appState = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var home = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [openSession],
          activeSessionIDs: [openSession.id]
        )
      )
      home.hasConnected = true
      home.connectionStatus = .connected
      home.isEventStreamLive = true
      home.noticeReadiness = .settled
      var detail = home.makeDetail(for: openSession, cachedItems: initialItems, reason: "test")
      detail.isVisible = true
      detail.hasRenderedFirstContentFrame = true
      detail.initialTranscriptIsFresh = true
      home.sessionDetail = detail

      var app = AppFeature.State()
      app.load(server)
      app.connection = .connected
      app.home = home
      return app
    }

    let appFeature = AppFeature()
    let secondInstance = AppFeature()
    #expect(appFeature.bodyCache.buildCount == 0)
    #expect(appFeature.bodyCache.home.buildCount == 0)
    #expect(appFeature.bodyCache.home.session.buildCount == 0)

    let store = Store(initialState: appState) {
      appFeature
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    }

    for i in 0..<5 {
      store.send(.home(.serverEvent(.contentBatch(
        sessionID: openSession.id,
        events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " chunk-\(i)")]
      ))))
      store.send(.home(.sessionDetail(.presented(.contentBatch(
        sessionID: openSession.id,
        events: [.textDelta(messageID: "msg_a1", ordinal: 0, delta: " chunk-\(i)")]
      )))))
      store.send(.copyTextTapped(""))
    }

    #expect(appFeature.bodyCache.buildCount == 1)
    #expect(appFeature.bodyCache.home.buildCount == 1)
    #expect(appFeature.bodyCache.home.session.buildCount == 1)
    #expect(secondInstance.bodyCache.buildCount == 0)
    #expect(secondInstance.bodyCache.home.buildCount == 0)
    #expect(secondInstance.bodyCache.home.session.buildCount == 0)
  }

  @Test @MainActor
  func contentBatchStepStartedForInactiveSessionRunsOnChangeHooks() async {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let project = OpenCodeProject(id: "proj_0", name: "Proj 0", directory: "/Users/kit/code/proj_0")
    let openSession = OpenCodeSession(id: "ses_open", title: "Open", projectID: project.id, directory: project.directory, updatedAt: baseTime)
    let inactiveSession = OpenCodeSession(id: "ses_inactive", title: "Inactive", projectID: project.id, directory: project.directory, updatedAt: baseTime.addingTimeInterval(-10))

    let publishedBoards = LockIsolated<[VoiceSessionBoard?]>([])

    let homeState = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var s = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [openSession, inactiveSession],
          activeSessionIDs: [openSession.id]
        )
      )
      s.hasConnected = true
      s.connectionStatus = .connected
      s.isEventStreamLive = true
      s.noticeReadiness = .settled
      var detail = s.makeDetail(for: openSession, cachedItems: [], reason: "test")
      detail.voice = VoiceFeature.State(server: server, session: openSession)
      s.sessionDetail = detail
      return s
    }

    let store = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
      $0.voiceSessionBoard.publish = { board in
        publishedBoards.withValue { $0.append(board) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // A batch with .stepStarted for a session not yet in activeSessionIDs must run
    // the full reducer chain so .onChange hooks (e.g. voiceSessionBoard) fire.
    await store.send(.serverEvent(.contentBatch(
      sessionID: inactiveSession.id,
      events: [.stepStarted(messageID: "msg_1")]
    )))
    #expect(store.state.activeSessionIDs.contains(inactiveSession.id))
    #expect(publishedBoards.value.last??.busyIDs.contains(inactiveSession.id) == true)

    let publishCountAfterStart = publishedBoards.value.count
    // Once active, subsequent .contentBatch events take the fast path without firing .onChange.
    await store.send(.serverEvent(.contentBatch(
      sessionID: inactiveSession.id,
      events: [.textDelta(messageID: "msg_1", ordinal: 0, delta: "hello")]
    )))
    #expect(publishedBoards.value.count == publishCountAfterStart)
    await store.skipInFlightEffects()
  }

  @Test @MainActor
  func sameCountWindowAndMessageReplacementSyncsEarlierShellAndSubagentTools() async {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let session = OpenCodeSession(id: "ses_open", title: "Open", projectID: "proj_0", directory: "/Users/kit/code/proj_0", updatedAt: baseTime)

    let runningShellTool = OpenCodeTranscriptItem.tool(
      id: "msg_1-tool-call_sh",
      call: OpenCodeToolCall(
        callID: "call_sh",
        messageID: "msg_1",
        name: "shell",
        status: .running,
        input: .object([:]),
        output: [],
        error: nil,
        metadata: ["shellID": .string("sh_1")]
      )
    )
    let placeholderTool = OpenCodeTranscriptItem.tool(
      id: "msg_1-tool-call_sub",
      call: OpenCodeToolCall(
        callID: "call_sub",
        messageID: "msg_1",
        name: "read",
        status: .completed,
        input: .object([:]),
        output: [],
        error: nil,
        metadata: [:]
      )
    )
    let tailMarkdown = OpenCodeTranscriptItem.assistantMarkdown(
      id: "msg_1-text-0",
      blocks: OpenCodeMarkdownBlock.blocks(from: "Tail text unchanged")
    )

    var initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [runningShellTool, placeholderTool, tailMarkdown],
      isRunning: true
    )
    initialState.shells = [
      OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: session.id, isUserCommand: false, isListed: true, startedAt: baseTime),
    ]
    #expect(initialState.shellToolStatuses["sh_1"] == .running)
    #expect(initialState.backgroundShells.isEmpty)
    #expect(initialState.subagentToolSessionIDs.isEmpty)

    let store = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(baseTime)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Replace items via acceptWindow (.transcriptResponse) at the exact same count (3 items)
    // and identical tail item, settling the earlier shell tool and turning item 1 into a subagent tool.
    let completedShellTool = OpenCodeTranscriptItem.tool(
      id: "msg_1-tool-call_sh",
      call: OpenCodeToolCall(
        callID: "call_sh",
        messageID: "msg_1",
        name: "shell",
        status: .completed,
        input: .object([:]),
        output: [],
        error: nil,
        metadata: ["shellID": .string("sh_1")]
      )
    )
    let subagentTool = OpenCodeTranscriptItem.tool(
      id: "msg_1-tool-call_sub",
      call: OpenCodeToolCall(
        callID: "call_sub",
        messageID: "msg_1",
        name: "subagent",
        status: .running,
        input: .object([:]),
        output: [],
        error: nil,
        metadata: ["sessionID": .string("ses_sub_1")]
      )
    )
    await store.send(.transcriptResponse(
      sessionID: session.id,
      .success([completedShellTool, subagentTool, tailMarkdown])
    ))
    #expect(store.state.shellToolStatuses["sh_1"] == .completed)
    #expect(store.state.backgroundShells.map(\.id) == ["sh_1"])
    #expect(store.state.subagentToolSessionIDs == ["ses_sub_1"])

    // Also verify upsertLiveTool via .contentBatch updates shellToolStatuses and subagentToolSessionIDs.
    await store.send(.contentBatch(
      sessionID: session.id,
      events: [
        .toolInputStarted(messageID: "msg_1", toolID: "call_sub_live", name: "task"),
        .toolProgress(messageID: "msg_1", toolID: "call_sub_live", metadata: ["sessionID": .string("ses_sub_live")]),
      ]
    ))
    #expect(store.state.subagentToolSessionIDs.contains("ses_sub_live"))
  }

  @Test @MainActor
  func networkReroutedClearsStreamLiveAndRefreshesAttentionOnNextSnapshot() async {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let project = OpenCodeProject(id: "proj_0", name: "Proj 0", directory: "/Users/kit/code/proj_0")
    let openSession = OpenCodeSession(id: "ses_open", title: "Open", projectID: project.id, directory: project.directory, updatedAt: baseTime)

    let attentionCalls = LockIsolated(0)
    let clock = TestClock()

    let homeState = withDependencies {
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
    } operation: {
      var s = HomeFeature.State(
        server: server,
        snapshot: OpenCodeHomeSnapshot(
          projects: [project],
          sessions: [openSession],
          activeSessionIDs: [openSession.id]
        )
      )
      s.hasConnected = true
      s.connectionStatus = .connected
      s.isStreaming = true
      s.isEventStreamLive = true
      s.noticeReadiness = .settled
      s.sessionDetail = s.makeDetail(for: openSession, cachedItems: [], reason: "test")
      return s
    }

    let snapshot = OpenCodeHomeSnapshot(
      projects: [project],
      sessions: [openSession],
      activeSessionIDs: [openSession.id]
    )

    let store = TestStore(initialState: homeState) {
      HomeFeature()
    } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(baseTime)
      $0.homeSnapshotDate = .constant(baseTime)
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
      $0.openCodeClient.homeAttention = { _, _, _ in
        attentionCalls.withValue { $0 += 1 }
        return [openSession.id]
      }
      $0.openCodeClient.events = { _ in
        AsyncThrowingStream { _ in }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.networkRerouted)
    #expect(store.state.isEventStreamLive == false)
    #expect(store.state.noticeReadiness == .unsettled)

    await clock.advance(by: .milliseconds(250))
    await store.receive(\.snapshotRefreshed)
    await clock.advance(by: .milliseconds(150))
    await store.receive(\.attentionRefreshed)
    #expect(attentionCalls.value == 1)
    #expect(store.state.attentionSessionIDs == [openSession.id])
    await store.skipInFlightEffects()
  }

  @Test @MainActor
  func projectionCacheTailPathRebuildsWhenRevertBoundaryChangesTail() {
    let before: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Prompt"),
      .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello")),
    ]
    let after: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Prompt"),
      .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello world")),
    ]
    let cache = SessionTranscriptView.ProjectionCache()
    var computeCalls = 0
    _ = cache.resolveVisibleItems(items: before, visibleLimit: 50, browsingWindowStartID: nil, revertMessageID: nil) {
      computeCalls += 1
      return before
    }
    let reverted = cache.resolveVisibleItems(items: after, visibleLimit: 50, browsingWindowStartID: nil, revertMessageID: "u1") {
      computeCalls += 1
      return Array(after.prefix(0))
    }
    #expect(computeCalls == 2)
    #expect(reverted.isEmpty)
    let cleared = cache.resolveVisibleItems(items: after, visibleLimit: 50, browsingWindowStartID: nil, revertMessageID: nil) {
      computeCalls += 1
      return after
    }
    #expect(computeCalls == 3)
    #expect(cleared == after)
  }

  @Test @MainActor
  func projectionCacheTailPathAndConfigurationDiffersOnlyInTailAssistantMarkdown() {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let items1: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Prompt"),
      .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello")),
    ]
    let items2: [OpenCodeTranscriptItem] = [
      .userText(id: "u1", text: "Prompt"),
      .assistantMarkdown(id: "a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Hello world")),
    ]

    let cache = SessionTranscriptView.ProjectionCache()
    var computeCalls = 0
    let vis1 = cache.resolveVisibleItems(
      items: items1,
      visibleLimit: 20,
      browsingWindowStartID: nil,
      revertMessageID: nil,
      compute: {
        computeCalls += 1
        return items1
      }
    )
    let vis2 = cache.resolveVisibleItems(
      items: items2,
      visibleLimit: 20,
      browsingWindowStartID: nil,
      revertMessageID: nil,
      compute: {
        computeCalls += 1
        return items2
      }
    )
    #expect(computeCalls == 1, "In-place tail .assistantMarkdown update must update visibleItems in place without calling compute()")
    #expect(vis1.count == 2)
    #expect(vis2 == items2)

    let (entries1, _) = cache.resolveEntries(
      visibleItems: vis1,
      allItems: items1,
      showsWorking: true,
      failedFinale: false,
      models: [],
      sentNow: nil,
      mark: nil,
      now: baseTime
    )
    let (entries2, _) = cache.resolveEntries(
      visibleItems: vis2,
      allItems: items2,
      showsWorking: true,
      failedFinale: false,
      models: [],
      sentNow: nil,
      mark: nil,
      now: baseTime
    )

    let config1 = TranscriptListViewController.Configuration(
      server: server,
      sessionID: "ses_0",
      historyGeneration: 0,
      entries: entries1,
      hasEarlierItems: false,
      isLoadingEarlier: false,
      earlierHistoryError: nil,
      isLoading: false,
      isRunning: true,
      hasPendingRequests: false,
      isDraft: false,
      queuedInputs: [],
      sentItemID: nil,
      sendGeneration: 0
    )
    var config2 = config1
    config2.entries = entries2

    let tailDiff = config2.differsOnlyInTailAssistantMarkdown(from: config1)
    #expect(tailDiff?.entryID == "a1-text-0")
    #expect(tailDiff?.entry == entries2.last)

    // When not running, differsOnlyInTailAssistantMarkdown must return nil.
    var stoppedConfig = config2
    stoppedConfig.isRunning = false
    var stoppedPrev = config1
    stoppedPrev.isRunning = false
    #expect(stoppedConfig.differsOnlyInTailAssistantMarkdown(from: stoppedPrev) == nil)

    // When subagents differ, differsOnlyInTailAssistantMarkdown must return nil.
    var subagentChanged = config2
    subagentChanged.subagents = ["sub_1": .init(title: "Sub", agent: "general", isKnown: true, isRunning: true, needsInput: false)]
    #expect(subagentChanged.differsOnlyInTailAssistantMarkdown(from: config1) == nil)
  }

  @Test @MainActor
  func shouldForwardFamilyRunStateAndTranscriptSubagentsFiltering() {
    let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let openRoot = OpenCodeSession(id: "ses_open", title: "Open", projectID: "p", directory: "/p", updatedAt: baseTime)
    let knownChild = OpenCodeSession(id: "ses_open_child", title: "Child", projectID: "p", directory: "/p", updatedAt: baseTime, parentID: openRoot.id)
    let foreignRoot = OpenCodeSession(id: "ses_foreign", title: "Foreign", projectID: "p", directory: "/p", updatedAt: baseTime)

    let referencedSubagentTool = OpenCodeTranscriptItem.tool(
      id: "msg_1-tool-sub",
      call: OpenCodeToolCall(
        callID: "sub",
        messageID: "msg_1",
        name: "subagent",
        status: .running,
        input: .object([:]),
        output: [],
        error: nil,
        metadata: ["sessionID": .string("ses_unlisted_ref")]
      )
    )

    var screen = SessionFeature.State(
      server: server,
      session: openRoot,
      cachedItems: [referencedSubagentTool],
      isRunning: true
    )
    screen.familySessions = [openRoot, knownChild]
    screen.activeFamilySessionIDs = [openRoot.id, knownChild.id, "ses_unlisted_ref", foreignRoot.id, "ses_foreign_child"]

    let parents: [String: String] = [
      knownChild.id: openRoot.id,
      "ses_unlisted_descendant": knownChild.id,
      "ses_foreign_child": foreignRoot.id,
    ]

    #expect(HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: openRoot.id, unattributed: false, parents: parents))
    #expect(HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: knownChild.id, unattributed: false, parents: parents))
    #expect(HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: "ses_unlisted_descendant", unattributed: false, parents: parents))
    #expect(HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: "ses_brand_new", unattributed: true, parents: parents))
    #expect(!HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: foreignRoot.id, unattributed: false, parents: parents))
    #expect(!HomeFeature.shouldForwardFamilyRunState(to: screen, sessionID: "ses_foreign_child", unattributed: false, parents: parents))

    let subagents = screen.transcriptSubagents
    #expect(subagents[knownChild.id]?.isKnown == true)
    #expect(subagents["ses_unlisted_ref"]?.isKnown == false)
    #expect(subagents["ses_unlisted_ref"]?.isRunning == true)
    #expect(subagents[foreignRoot.id] == nil)
    #expect(subagents["ses_foreign_child"] == nil)
  }
}

/// Deterministic CPU benchmarks: no server, sleeps, or UI polling. One warmup
/// followed by seven samples; checksums keep all of the output observable.
nonisolated final class TranscriptCPUBenchmarkTests: XCTestCase {
  func testTranscriptCPU() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["TRANSCRIPT_CPU_BENCH"] == "1")
    await Task.detached { TranscriptCPUBenchmarkTests.runBenchmarks() }.value
    await TranscriptCPUBenchmarkTests.runMainActorBenchmarks()
  }

  /// The per-delta reducer benchmark alone (`reducer_stream_4000_words*`).
  func testStreamDeltaCPU() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["STREAM_DELTA_BENCH"] == "1")
    await TranscriptCPUBenchmarkTests.runMainActorBenchmarks(onlyStreamDeltas: true)
  }

  private static func runBenchmarks() {
    let section = """
    ## Streaming response

    Keep **stable identities** while the reply grows. Read `Sources/Session.swift` and [the spec](docs/spec.pdf).

    - Preserve the reader's position
      - Reconcile the authoritative snapshot

    ```swift
    struct Response: Sendable {
      let value: String
      func render() -> String { return "Hello" + value } // streamed output
    }
    ```

    | Stage | State |
    |---|---|
    | Decode | Complete |
    | Render | Working |

    """
    let document = String(repeating: section + "\n", count: 24)
    let code = String(repeating: "let answer: String = render(value: 42) // next value\n", count: 200)
    let blocks = OpenCodeMarkdownBlock.blocks(from: section)
    let items: [OpenCodeTranscriptItem] = (0..<120).flatMap { index in
      [
        .userText(id: "user-\(index)", text: "Review the next section"),
        .assistantMarkdown(id: "reply-\(index)", blocks: blocks),
      ]
    }
    let entries = TranscriptEntry.build(from: items)
    let identities = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.id) })
    let streamingEntries = TranscriptEntry.build(from: items, isRunning: true)
    var updatedItems = items
    updatedItems[updatedItems.count - 1] = .assistantMarkdown(
      id: "reply-119", blocks: blocks + OpenCodeMarkdownBlock.blocks(from: "The latest streamed paragraph")
    )
    benchmark("markdown_document_ms") { OpenCodeMarkdownBlock.blocks(from: document, inlineCache: .init()).count }
    benchmark("highlight_200_lines_ms") { SyntaxHighlighter.highlight(code, language: "swift").runs.count }
    benchmark("entry_build_240_items_ms") { TranscriptEntry.build(from: items, isRunning: true).count }
    benchmark("entry_build_20_items_ms") { TranscriptEntry.build(from: Array(items.suffix(20)), isRunning: true).count }
    benchmark("entry_update_240_items_ms") {
      let updated = TranscriptEntry.build(from: updatedItems, isRunning: true)
      return updated.count + (updated == streamingEntries ? 1 : 0)
    }
    benchmark("row_identity_240_items_ms") {
      TranscriptRowIdentityPlan.make(
        previousEntries: entries, previousQueued: [], previousEntryStableIDs: identities,
        previousQueuedStableIDs: [:], entries: entries, queued: []
      ).entryStableIDs.count
    }
    // 64 successive flushes of the same growing reply, including closed code
    // fences, links and tables. This is the parser called by upsertLiveText.
    let characters = Array(document)
    let prefixes = (1...64).map { String(characters.prefix(characters.count * $0 / 64)) }
    benchmark("stream_64_flushes_ms") {
      let cache = OpenCodeMarkdownBlock.InlineCache()
      var previous: [OpenCodeMarkdownBlock] = []
      return prefixes.reduce(0) { count, text in
        previous = autoreleasepool { OpenCodeMarkdownBlock.blocks(from: text, inlineCache: cache, reusing: previous) }
        return count + previous.count
      }
    }

    // Unique sections keep a reuse optimization honest: each reply starts
    // cold, and only earlier flushes of this reply can provide useful work.
    let unique = (0..<48).map { index in
      """
      ## Finding \(index)

      The **result \(index)** references `Sources/Feature\(index).swift` and [report \(index)](reports/result-\(index).pdf). Keep the reader’s position while more text arrives 🧑🏽‍💻.

      - Check the boundary for case \(index)
        - Preserve its identity \(index)

      ```swift
      struct Response\(index): Sendable {
        let value = \(index)
        func render() -> String { return "Result \(index)" }
      }
      ```

      | Stage \(index) | Result \(index) |
      |---|---|
      | Decode \(index) | Complete \(index) |

      """
    }.joined(separator: "\n")
    for (name, source) in [("ascii", document), ("unicode", unique)] {
      let expected = source.components(separatedBy: "```").map { Data($0.utf8) }
      XCTAssertEqual(OpenCodeMarkdownBlock.codeFenceSegments(in: source).map { Data($0.utf8) }, expected)
      benchmark("fences_\(name)_foundation_50x_ms") {
        (0..<50).reduce(0) { count, _ in
          count + autoreleasepool { source.components(separatedBy: "```").count }
        }
      }
      benchmark("fences_\(name)_candidate_50x_ms") {
        (0..<50).reduce(0) { count, _ in
          count + autoreleasepool { OpenCodeMarkdownBlock.codeFenceSegments(in: source).count }
        }
      }
    }
    let table = "| File | Status |\n|---|---|\n" + (0..<128).map {
      "| `Sources/Feature\($0).swift` | **Result \($0)** |\n"
    }.joined()
    let prose = (0..<96).map {
      "Paragraph \($0): preserve **formatting \($0)**, [reference \($0)](https://example.com/\($0)), and `value_\($0)` as the response grows.\n\n"
    }.joined()
    benchmark("unique_document_ms") { OpenCodeMarkdownBlock.blocks(from: unique, inlineCache: .init()).count }
    for (name, text) in [("unique", unique), ("table", table), ("prose", prose)] {
      let characters = Array(text)
      let prefixes = (1...128).map { String(characters.prefix(characters.count * $0 / 128)) }
      for reuse in [false, true] {
        benchmark("stream_\(name)_\(reuse ? "" : "uncached_")128_flushes_ms") {
          let cache: OpenCodeMarkdownBlock.InlineCache? = reuse ? .init() : nil
          var previous: [OpenCodeMarkdownBlock] = []
          return prefixes.reduce(0) { count, text in
            previous = autoreleasepool {
              OpenCodeMarkdownBlock.blocks(from: text, inlineCache: cache, reusing: reuse ? previous : [])
            }
            return count + previous.count
          }
        }
      }
    }

    // Open code fence streaming: 3 completed sections followed by a 200-line
    // Swift code fence streamed across 64 flushes while the fence stays open,
    // closing on the final flush.
    let openCodePrefix = Self.makeOpenCodePrefix()
    let openCodeLines = Self.makeOpenCodeLines()
    let openCodeCharacters = Array(openCodeLines)
    let openCodeFlushes: [String] = (1...64).map { step in
      if step == 64 {
        return openCodePrefix + openCodeLines + "```\n\nDone."
      }
      let slice = String(openCodeCharacters.prefix(openCodeCharacters.count * step / 64))
      return openCodePrefix + slice
    }
    for reuse in [false, true] {
      benchmark("stream_open_code_\(reuse ? "" : "uncached_")64_flushes_ms") {
        let cache: OpenCodeMarkdownBlock.InlineCache? = reuse ? .init() : nil
        var previous: [OpenCodeMarkdownBlock] = []
        return openCodeFlushes.reduce(0) { count, text in
          previous = autoreleasepool {
            OpenCodeMarkdownBlock.blocks(from: text, inlineCache: cache, reusing: reuse ? previous : [])
          }
          return count + previous.count
        }
      }
    }

    // 500-item session with realistic OpenCode timestamped IDs, tool groups,
    // model switches, and markdown replies.
    let session500Items = Self.makeSession500Items(blocks: blocks)
    XCTAssertEqual(session500Items.count, 500)

    let streamMessageID = Self.openCodeID(Double(125 * 900 + 30), counter: 3)
    // View-body + controller diff/identity projection across 64 streaming
    // updates on the 500-item session (default 20-item visible window).
    let streamedTailItems: [OpenCodeTranscriptItem] = openCodeFlushes.map { text in
      .assistantMarkdown(id: "\(streamMessageID)-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: text))
    }
    benchmark("view_projection_64_flushes_500_items_ms") {
      var allItems = session500Items + [streamedTailItems[0]]
      var previousEntries = SessionTranscriptView.buildEntries(
        visibleItems: Array(allItems.suffix(20)),
        allItems: allItems,
        isRunning: true
      )
      var stableIDs = Dictionary(uniqueKeysWithValues: previousEntries.map { ($0.id, $0.id) })
      var changedCount = 0
      for item in streamedTailItems {
        autoreleasepool {
          allItems[allItems.count - 1] = item
          let visible = Array(allItems.suffix(20))
          let entries = SessionTranscriptView.buildEntries(
            visibleItems: visible,
            allItems: allItems,
            isRunning: true
          )
          let plan = TranscriptRowIdentityPlan.make(
            previousEntries: previousEntries,
            previousQueued: [],
            previousEntryStableIDs: stableIDs,
            previousQueuedStableIDs: [:],
            entries: entries,
            queued: []
          )
          stableIDs = plan.entryStableIDs
          for (old, new) in zip(previousEntries, entries) where old != new {
            changedCount += 1
          }
          previousEntries = entries
        }
      }
      return changedCount + previousEntries.count
    }

    // View-body + controller diff/identity projection when all 500+ items are
    // in visibleItems (scrolled up through history while streaming or toggling
    // Jump to latest).
    benchmark("view_projection_500_visible_ms") {
      var allItems = session500Items + [streamedTailItems[0]]
      var previousEntries = SessionTranscriptView.buildEntries(
        visibleItems: allItems,
        allItems: allItems,
        isRunning: true
      )
      var stableIDs = Dictionary(uniqueKeysWithValues: previousEntries.map { ($0.id, $0.id) })
      var changedCount = 0
      for step in 0..<10 {
        autoreleasepool {
          allItems[allItems.count - 1] = streamedTailItems[step]
          let entries = SessionTranscriptView.buildEntries(
            visibleItems: allItems,
            allItems: allItems,
            isRunning: true
          )
          let plan = TranscriptRowIdentityPlan.make(
            previousEntries: previousEntries,
            previousQueued: [],
            previousEntryStableIDs: stableIDs,
            previousQueuedStableIDs: [:],
            entries: entries,
            queued: []
          )
          stableIDs = plan.entryStableIDs
          for (old, new) in zip(previousEntries, entries) where old != new {
            changedCount += 1
          }
          previousEntries = entries
        }
      }
      return changedCount + previousEntries.count
    }

    // Real heavy session fixture (3.2 MB, 200 messages, 252 parts).
    if let heavyData = try? Data(contentsOf: Self.heavyFixtureURL()),
       let heavyDecoded = try? OpenCodeClient.decodeTranscriptPage(heavyData).items {
      benchmark("heavy_session_decode_ms") {
        OpenCodeMarkdownBlock.InlineCache.shared.clear(); OpenCodeClient.clearParsedMessages()
        return (try? OpenCodeClient.decodeTranscriptPage(heavyData).items.count) ?? 0
      }
      benchmark("heavy_session_projection_ms") {
        let entries = SessionTranscriptView.buildEntries(
          visibleItems: heavyDecoded,
          allItems: heavyDecoded,
          isRunning: false
        )
        let identities = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.id) })
        let plan = TranscriptRowIdentityPlan.make(
          previousEntries: entries,
          previousQueued: [],
          previousEntryStableIDs: identities,
          previousQueuedStableIDs: [:],
          entries: entries,
          queued: []
        )
        return entries.count + plan.entryStableIDs.count
      }
    }

    let workloadURL = URL(fileURLWithPath: "/Users/kit/code/home/artifacts/workload-recordings/workload-2026-10-13-20m.json")
    if let workloadData = try? Data(contentsOf: workloadURL),
       let root = try? JSONSerialization.jsonObject(with: workloadData) as? [String: Any],
       let rawEvents = root["events"] as? [[String: Any]] {
      let frames: [Data] = rawEvents.compactMap { item in
        guard let event = item["event"] else { return nil }
        return try? JSONSerialization.data(withJSONObject: event)
      }
      benchmark("workload_20m_sse_decode_ms") {
        let decoder = JSONDecoder()
        var emitted = 0
        for frame in frames {
          if (try? OpenCodeClient.decodeStreamFrame(frame, decoder: decoder)) != nil {
            emitted += 1
          }
        }
        return emitted
      }
    }
  }

  private static func heavyFixtureURL() -> URL {
    let relative = "perf/fixtures/heavy-session-messages.json"
    if let env = ProcessInfo.processInfo.environment["HEAVY_FIXTURE_PATH"] {
      return URL(fileURLWithPath: env)
    }
    let fromFile = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent(relative)
    if FileManager.default.fileExists(atPath: fromFile.path) { return fromFile }
    // Under mac-remote prefix mapping (#filePath -> /^src/...), derive the
    // worker's source checkout from DYLD_FRAMEWORK_PATH or the bundle path.
    var searchStarts: [URL] = [Bundle.main.bundleURL]
    if let dyld = ProcessInfo.processInfo.environment["DYLD_FRAMEWORK_PATH"]?.split(separator: ":").map(String.init) {
      searchStarts.append(contentsOf: dyld.map(URL.init(fileURLWithPath:)))
    }
    for start in searchStarts {
      var dir = start
      for _ in 0..<8 {
        if dir.lastPathComponent == "dd" {
          let slotSrc = dir.deletingLastPathComponent().appendingPathComponent("src").appendingPathComponent(relative)
          if FileManager.default.fileExists(atPath: slotSrc.path) { return slotSrc }
        }
        let parent = dir.deletingLastPathComponent()
        if parent.lastPathComponent == "dd" {
          let candidate = parent.deletingLastPathComponent()
            .appendingPathComponent("src")
            .appendingPathComponent(dir.lastPathComponent)
            .appendingPathComponent(relative)
          if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        dir = parent
      }
    }
    return fromFile
  }

  static let benchBaseTime = Date(timeIntervalSince1970: 1_760_000_000)

  static func openCodeID(_ offsetSeconds: Double, counter: UInt64) -> String {
    let ms = UInt64((benchBaseTime.timeIntervalSince1970 + offsetSeconds) * 1000)
    let value = (ms &* 0x1000 &+ counter) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + "BenchFixture01"
  }

  static func makeSession500Items(
    blocks: [OpenCodeMarkdownBlock],
    includeBackgroundShellAtTurn120: Bool = false
  ) -> [OpenCodeTranscriptItem] {
    (0..<125).flatMap { turn -> [OpenCodeTranscriptItem] in
      let t = Double(turn * 900)
      let uID = openCodeID(t, counter: 1)
      let aID = openCodeID(t + 15, counter: 2)
      let toolID = "\(aID)-tool-call_\(turn)"
      return [
        .userText(id: uID, text: "Inspect section \(turn) and update the implementation"),
        .tool(id: toolID, call: OpenCodeToolCall(
          callID: "call_\(turn)",
          messageID: aID,
          name: turn.isMultiple(of: 2) ? "read" : "shell",
          status: .completed,
          input: .object(["command": .string("git status --short")]),
          output: ["M OpenCode/SessionFeature.swift"],
          error: nil,
          metadata: includeBackgroundShellAtTurn120 && turn == 120 ? ["shellID": .string("sh_bg_1")] : [:]
        )),
        .tool(id: "\(toolID)_2", call: OpenCodeToolCall(
          callID: "call_\(turn)_2",
          messageID: aID,
          name: "edit",
          status: .completed,
          input: .object(["path": .string("OpenCode/SessionFeature.swift")]),
          output: ["Edited 1 replacement"],
          error: nil,
          metadata: [:]
        )),
        .assistantMarkdown(id: "\(aID)-text-0", blocks: blocks),
      ]
    }
  }

  private static func makeOpenCodePrefix(sections: Int = 3) -> String {
    (0..<sections).map { index in
      """
      ## Section \(index)

      Update `Sources/Feature\(index).swift` and check [report \(index)](reports/result-\(index).pdf).

      ```swift
      struct Helper\(index): Sendable {
        let id = \(index)
      }
      ```

      """
    }.joined(separator: "\n") + "\n```swift\n"
  }

  private static func makeOpenCodeLines(count: Int = 200) -> String {
    (0..<count).map { line in
      "  let result\(line): String = computeValue(index: \(line), label: \"item-\(line)\") // step \(line)\n"
    }.joined()
  }

  static func makeOpenCodeStreamDeltas(sections: Int = 3, lines: Int = 200, steps: Int = 64) -> [String] {
    let prefix = makeOpenCodePrefix(sections: sections)
    let characters = Array(makeOpenCodeLines(count: lines))
    return (0..<steps).map { step in
      let start = characters.count * step / steps
      let end = characters.count * (step + 1) / steps
      let chunk = String(characters[start..<end])
      if step == 0 { return prefix + chunk }
      if step == steps - 1 { return chunk + "```\n\nDone." }
      return chunk
    }
  }

  static func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
  }

  @MainActor
  private static func runMainActorBenchmarks(onlyStreamDeltas: Bool = false) async {
    let section = """
    ## Streaming response

    Keep **stable identities** while the reply grows. Read `Sources/Session.swift` and [the spec](docs/spec.pdf).
    """
    let blocks = OpenCodeMarkdownBlock.blocks(from: section)
    let baseTime = benchBaseTime
    let session500Items = makeSession500Items(blocks: blocks)
    let streamMessageID = openCodeID(Double(125 * 900 + 30), counter: 3)
    let streamDeltas = makeOpenCodeStreamDeltas()
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let session = OpenCodeSession(id: "ses_bench_500", title: "Bench 500", projectID: "proj_bench", directory: "/Users/kit/code/app", updatedAt: baseTime)

    await benchmarkMainActor("reducer_stream_64_flushes_500_items_ms") {
      OpenCodeMarkdownBlock.InlineCache.shared.clear()
      return withDependencies {
        $0.continuousClock = ImmediateClock()
        $0.date = .constant(baseTime)
        // Each sample is a new reply, as InlineCache's clear above.
        $0.markdownStream = MarkdownStreamClient(store: MarkdownStreamStore())
      } operation: {
        var state = SessionFeature.State(server: server, session: session, cachedItems: session500Items, isRunning: true)
        let reducer = SessionFeature()
        for delta in streamDeltas {
          _ = autoreleasepool {
            reducer.body.reduce(
              into: &state,
              action: .contentBatch(
                sessionID: session.id,
                events: [.textDelta(messageID: streamMessageID, ordinal: 0, delta: delta)]
              )
            )
          }
        }
        return state.items.count
      }
    }

    // Main-thread time per text delta of a 4,000-word reply streamed into the
    // reducer (perf audit 2026-10-20, #4). `prepared` first projects each text
    // the way the event batcher does off the main thread.
    let reply = MarkdownStreamTests.reply(words: 4_000)
    let replyMessageID = openCodeID(Double(125 * 900 + 60), counter: 4)
    let replyDeltas: [String] = {
      var random = SplitMix(seed: 9)
      let scalars = Array(reply.unicodeScalars)
      var deltas: [String] = []
      var index = 0
      while index < scalars.count {
        let end = min(scalars.count, index + 8 + Int(random.next() % 32))
        var chunk = ""
        chunk.unicodeScalars.append(contentsOf: scalars[index..<end])
        deltas.append(chunk)
        index = end
      }
      return deltas
    }()
    for prepared in [false, true] {
      var samples: [Double] = []
      var checksum = 0
      for pass in 0..<4 {
        OpenCodeMarkdownBlock.InlineCache.shared.clear()
        let client = MarkdownStreamClient(store: MarkdownStreamStore())
        await Task.yield()
        withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
          $0.markdownStream = client
        } operation: {
          var state = SessionFeature.State(server: server, session: session, cachedItems: session500Items, isRunning: true)
          let reducer = SessionFeature()
          var text = ""
          for delta in replyDeltas {
            text += delta
            if prepared { client.prepare("\(replyMessageID)-text-0", OpenCodeMarkdownBlock.holdingPendingMarker(text), true) }
            let start = ContinuousClock.now
            _ = autoreleasepool {
              reducer.body.reduce(
                into: &state,
                action: .contentBatch(sessionID: session.id, events: [.textDelta(messageID: replyMessageID, ordinal: 0, delta: delta)])
              )
            }
            let elapsed = start.duration(to: .now).components
            if pass > 0 { samples.append(Double(elapsed.seconds) * 1e6 + Double(elapsed.attoseconds) / 1e12) }
          }
          checksum += state.items.count
        }
      }
      reportDeltas(prepared ? "reducer_stream_4000_words_prepared" : "reducer_stream_4000_words", samples, deltas: replyDeltas.count, checksum: checksum)
    }

    if onlyStreamDeltas { return }

    if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      await benchmarkMainActor("view_geometry_64_updates_500_items_ms") {
        withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
        } operation: {
          var initialState = SessionFeature.State(server: server, session: session, cachedItems: session500Items, isRunning: true)
          initialState.visibleLimit = 500
          let store = Store(initialState: initialState) {
            Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
          }
          let bridge = SessionScrollEdgeBridge()
          let projectionCache = SessionTranscriptView.ProjectionCache()
          let transcriptView = SessionTranscriptView(
            store: store,
            scrollEdgeBridge: bridge,
            dismissKeyboard: {},
            onPreviewImage: { _ in },
            onOpenFile: { _ in },
            top: .init()
          )
          let initialConfig = transcriptView.configuration(using: projectionCache)
          let controller = TranscriptListViewController(
            configuration: initialConfig,
            composerHeight: 80,
            scrollEdgeBridge: bridge,
            top: .init(),
            reduceMotion: true,
            setShowsJumpButton: { bridge.setShowsJumpButton($0) },
            dismissKeyboard: {},
            onPreviewImage: { _ in },
            send: { store.send($0) }
          )
          let window = UIWindow(windowScene: scene)
          window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
          window.rootViewController = controller
          window.makeKeyAndVisible()
          controller.view.layoutIfNeeded()
          defer { window.isHidden = true }
          var count = 0
          for step in 0..<64 {
            autoreleasepool {
              let height = CGFloat(80 + (step % 24))
              bridge.composerHeight = height
              let config = transcriptView.configuration(using: projectionCache)
              controller.update(
                configuration: config,
                composerHeight: bridge.composerHeight,
                top: .init(),
                reduceMotion: true,
                jumpRequest: bridge.jumpRequest
              )
              count += config.entries.count
            }
          }
          return count
        }
      }

      await benchmarkMainActor("controller_stream_64_flushes_500_items_ms") {
        OpenCodeMarkdownBlock.InlineCache.shared.clear()
        return withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
        } operation: {
          let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: session500Items, isRunning: true)) {
            SessionFeature()
          }
          let bridge = SessionScrollEdgeBridge()
          let projectionCache = SessionTranscriptView.ProjectionCache()
          let transcriptView = SessionTranscriptView(
            store: store,
            scrollEdgeBridge: bridge,
            dismissKeyboard: {},
            onPreviewImage: { _ in },
            onOpenFile: { _ in },
            top: .init()
          )
          let initialConfig = transcriptView.configuration(using: projectionCache)
          let controller = TranscriptListViewController(
            configuration: initialConfig,
            composerHeight: 80,
            scrollEdgeBridge: bridge,
            top: .init(),
            reduceMotion: true,
            setShowsJumpButton: { _ in },
            dismissKeyboard: {},
            onPreviewImage: { _ in },
            send: { store.send($0) }
          )
          let window = UIWindow(windowScene: scene)
          window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
          window.rootViewController = controller
          window.makeKeyAndVisible()
          controller.view.layoutIfNeeded()
          defer { window.isHidden = true }
          var total = 0
          for delta in streamDeltas {
            autoreleasepool {
              store.send(.contentBatch(
                sessionID: session.id,
                events: [.textDelta(messageID: streamMessageID, ordinal: 0, delta: delta)]
              ))
              let config = transcriptView.configuration(using: projectionCache)
              controller.update(
                configuration: config,
                composerHeight: 80,
                top: .init(),
                reduceMotion: true,
                jumpRequest: 0
              )
              controller.view.layoutIfNeeded()
              total += config.entries.count
            }
          }
          return total
        }
      }
    }

    let streamedBlocks: [[OpenCodeMarkdownBlock]] = {
      var running = ""
      let cache = OpenCodeMarkdownBlock.InlineCache()
      var prev: [OpenCodeMarkdownBlock] = []
      return streamDeltas.map { delta in
        running += delta
        prev = OpenCodeMarkdownBlock.blocks(from: running, inlineCache: cache, reusing: prev)
        return prev
      }
    }()

    // Paired before/after benchmark of streamed text reveal preparation
    // (`TranscriptTextReveal.arrivals` + `AttributedString` slicing) across 64
    // streaming flushes at 30 ms intervals (up to 7 overlapping chunks in the
    // 200 ms reveal window).
    await benchmarkMainActor("text_reveal_legacy_n_copies_64_flushes_ms") {
      let reveal = TranscriptTextReveal()
      var now = 100.0
      var totalChars = 0
      for blocks in streamedBlocks {
        autoreleasepool {
          let arrivals = reveal.arrivals(item: "bench", blocks: blocks, now: now, useCache: false)
          if let last = blocks.last, let active = arrivals[last.id]?.filter({ $0.offset > 0 && now - $0.time < 0.2 }), !active.isEmpty {
            let text: AttributedString = switch last.kind {
            case let .code(c): c.text
            case let .paragraph(t): t
            default: AttributedString()
            }
            let base = ArrivingText<Text>.legacyShowing(text, arrival: nil, of: active)
            totalChars &+= base.runs.count
            for arrival in active {
              let over = ArrivingText<Text>.legacyShowing(text, arrival: arrival, of: active)
              totalChars &+= over.runs.count
            }
          }
          now += 0.03
        }
      }
      return totalChars
    }

    await benchmarkMainActor("text_reveal_single_overlay_64_flushes_ms") {
      let reveal = TranscriptTextReveal()
      var now = 100.0
      var totalChars = 0
      for blocks in streamedBlocks {
        autoreleasepool {
          let arrivals = reveal.arrivals(item: "bench", blocks: blocks, now: now)
          if let last = blocks.last, let active = arrivals[last.id]?.filter({ $0.offset > 0 && now - $0.time < 0.2 }), !active.isEmpty {
            let text: AttributedString = switch last.kind {
            case let .code(c): c.text
            case let .paragraph(t): t
            default: AttributedString()
            }
            let known = reveal.length(item: "bench", blockID: last.id)
            let split = ArrivingText<Text>.split(text, at: active[0].offset, knownLength: known)
            totalChars &+= split.count &+ split.base.runs.count &+ split.overlay.runs.count
          }
          now += 0.03
        }
      }
      return totalChars
    }

    // Paired before/after benchmark of full `@MainActor` `UIHostingController.sizeThatFits`
    // layout across 64 streaming flushes at 30 ms intervals (6–7 overlapping chunks).
    await benchmarkMainActor("text_reveal_hosting_legacy_n_copies_64_flushes_ms") {
      let reveal = TranscriptTextReveal()
      var now = 100.0
      let host = UIHostingController(rootView: AnyView(EmptyView()))
      var heightSum = 0
      for blocks in streamedBlocks {
        autoreleasepool {
          let arrivals = reveal.arrivals(item: "bench-host-old", blocks: blocks, now: now)
          if let last = blocks.last, case let .code(code) = last.kind {
            let active = (arrivals[last.id] ?? []).filter { $0.offset > 0 && now - $0.time < 0.2 }
            let view = ZStack(alignment: .topLeading) {
              Text(ArrivingText<Text>.legacyShowing(code.text, arrival: nil, of: active))
                .font(TranscriptMetrics.codeFont)
              ForEach(active, id: \.time) { arrival in
                Text(ArrivingText<Text>.legacyShowing(code.text, arrival: arrival, of: active))
                  .font(TranscriptMetrics.codeFont)
              }
            }
            host.rootView = AnyView(view)
            let size = host.sizeThatFits(in: CGSize(width: 390, height: 10_000))
            heightSum &+= Int(size.height)
          }
          now += 0.03
        }
      }
      return heightSum
    }

    await benchmarkMainActor("text_reveal_hosting_single_overlay_64_flushes_ms") {
      let reveal = TranscriptTextReveal()
      var now = 100.0
      reveal.now = { now }
      let host = UIHostingController(rootView: AnyView(EmptyView()))
      var heightSum = 0
      for blocks in streamedBlocks {
        autoreleasepool {
          let arrivals = reveal.arrivals(item: "bench-host-new", blocks: blocks, now: now)
          if let last = blocks.last, case let .code(code) = last.kind {
            let active = (arrivals[last.id] ?? []).filter { $0.offset > 0 }
            let known = reveal.length(item: "bench-host-new", blockID: last.id)
            let view = ArrivingText(text: code.text, arrivals: active, knownLength: known) {
              $0.font(TranscriptMetrics.codeFont)
            }
            .environment(\.transcriptTextReveal, reveal)
            host.rootView = AnyView(view)
            let size = host.sizeThatFits(in: CGSize(width: 390, height: 10_000))
            heightSum &+= Int(size.height)
          }
          now += 0.03
        }
      }
      return heightSum
    }
  }

  @MainActor
  @nonobjc static func benchmarkMainActor(_ name: String, operation: () -> Int) async {
    var samples: [Double] = []
    var checksum = 0
    for run in 0..<8 {
      await Task.yield()
      let start = ContinuousClock.now
      checksum += autoreleasepool(invoking: operation)
      let elapsed = start.duration(to: .now).components
      if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
    }
    let sorted = samples.sorted()
    let median = sorted[sorted.count / 2]
    let mad = samples.map { abs($0 - median) }.sorted()[samples.count / 2]
    print("METRIC \(name)=\(median) mad=\(mad) min=\(sorted.first!) max=\(sorted.last!) checksum=\(checksum)")
    XCTAssertGreaterThan(checksum, 0)
  }

  /// Per-delta samples in microseconds, pooled over the measured passes.
  private static func reportDeltas(_ name: String, _ samples: [Double], deltas: Int, checksum: Int) {
    let sorted = samples.sorted()
    func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
    let passes = max(1, samples.count / max(deltas, 1))
    let totalMs = samples.reduce(0, +) / 1_000 / Double(passes)
    print(String(format: "METRIC %@_delta_us=%.1f p95=%.1f p99=%.1f max=%.1f total_ms=%.1f deltas=%d checksum=%d",
                 name, percentile(0.5), percentile(0.95), percentile(0.99), sorted.last ?? 0, totalMs, deltas, checksum))
    XCTAssertGreaterThan(checksum, 0)
  }

  static func benchmark(_ name: String, operation: () -> Int) {
    var samples: [Double] = []
    var checksum = 0
    for run in 0..<8 {
      let start = ContinuousClock.now
      checksum += autoreleasepool(invoking: operation)
      let elapsed = start.duration(to: .now).components
      if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
    }
    let sorted = samples.sorted()
    let median = sorted[sorted.count / 2]
    let mad = samples.map { abs($0 - median) }.sorted()[samples.count / 2]
    print("METRIC \(name)=\(median) mad=\(mad) min=\(sorted.first!) max=\(sorted.last!) checksum=\(checksum)")
    XCTAssertGreaterThan(checksum, 0)
  }
}
