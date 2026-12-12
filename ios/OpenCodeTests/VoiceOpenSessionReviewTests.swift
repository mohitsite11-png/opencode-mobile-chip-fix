import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct VoiceOpenSessionReviewTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  let root = OpenCodeSession(id: "ses_root", title: "Root", projectID: "p", directory: "/project", updatedAt: .distantPast)
  var child: OpenCodeSession {
    var child = root
    child.id = "ses_child"
    child.parentID = root.id
    return child
  }

  /// End-to-end: a real app tool request, lookup, Home navigation, drawer
  /// arrival and MCP reply. The dock stays up because it is the destination.
  @Test func opensUnderSettingsAndAcknowledgesThePendingRequestDock() async throws {
    try await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let root = root
      let call = ClientToolCall(connection: UUID(), id: .number(1), tool: .voiceOpenSession,
        sessionID: "ses_voice", targetSessionID: root.id, toolCallID: "tool_open")
      let lookup = AsyncStream<Void>.makeStream()
      let clock = TestClock()
      let replies = LockIsolated<[ClientToolResult]>([])
      var state = AppFeature.State()
      state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root], activeSessionIDs: []))
      var detail = SessionFeature.State(server: server, session: root, cachedItems: [])
      var voice = VoiceFeature.State(server: server, session: root)
      voice.phase = .live
      voice.usesSessionDelegator = true
      detail.voice = voice
      detail.formRequests = [try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_question","sessionID":"ses_root","title":"Choose","metadata":{"kind":"question"},"fields":[{"key":"q","type":"string","title":"Continue?"}]}"#.utf8))]
      detail.beginAnswering()
      detail.reconcileInvariants()
      detail.activePicker = .session
      detail.folderBrowser = .init(server: server)
      detail.shellOutput = .init(server: server, directory: root.directory,
        shell: .init(id: "sh_output", command: "ls", sessionID: root.id))
      detail.browser.pageID = UUID()
      state.home?.sessionDetail = detail
      state.home?.isSettingsShown = true
      state.home?.whatsNew.isPresented = true
      state.home?.whatsNew.$seenIDs.withLock { $0 = Set(WhatsNewEntry.all.map(\.id)) }
      state.home?.pendingDeletion = root
      state.home?.isDrawerOpen = true
      state.home?.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = root.id }
      state.home?.$sessionReadDates.withLock { $0[state.home!.sessionKey(root.id)] = root.updatedAt }
      state.clientTools.target = state.clientToolsTarget
      let navigationID = detail.navigationID
      let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
        $0.date.now = now
        $0.continuousClock = clock
        $0.openCodeClient.getSession = { _, _ in
          for await _ in lookup.stream { break }
          return root
        }
        $0.clientTools.reply = { _, result in replies.withValue { $0.append(result) }; return true }
      }
      // The shared coordinator is tested exhaustively separately; here the
      // whole app proves the covering sheets, dock and transport integration.
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.clientTools(.delegate(.toolCalled(call))))
      lookup.continuation.finish()
      await store.receive(.home(.sessionDetail(.presented(.delegate(.openSession(root, toolID: "tool_open"))))))
      #expect(replies.value.isEmpty)
      await store.send(.home(.sessionDrawerArrived(isOpen: false)))
      await store.receive(.voiceOpenSession(.replied(call)))
      await store.send(.voiceOpenSession(.fallback(toolID: "tool_open", targetID: root.id, server: server)))
      await store.finish()
      await store.skipReceivedActions(strict: false)
      #expect(store.state.home?.sessionDetail?.requestDock.isAnswering == true)
      #expect(store.state.home?.sessionDetail?.voice?.phase == .live)
      #expect(store.state.home?.sessionDetail?.navigationID == navigationID)
      #expect(store.state.home?.sessionDetail?.shellOutput == nil)
      #expect(store.state.home?.sessionDetail?.activePicker == nil)
      #expect(store.state.home?.sessionDetail?.folderBrowser == nil)
      #expect(store.state.home?.sessionDetail?.browser.isOpen == false)
      #expect(store.state.home?.isSettingsShown == false)
      #expect(store.state.home?.whatsNew.isPresented == false)
      #expect(store.state.home?.pendingDeletion == nil)
      #expect(store.state.home?.drawerCloseRequests == 1)
      #expect(replies.value == [.init(content: [.text("{\"ok\":true,\"status\":\"opened\"}")])])
    }
  }

  enum Destination: CaseIterable { case rootFromSubagent, newSubagent, alreadyPushedSubagent }

  @Test(arguments: [false, true])
  func aPushedSubagentsPendingDockAllowsAcknowledgement(permission: Bool) async throws {
    try await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      var app = AppFeature.State()
      var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, child], activeSessionIDs: []))
      home.sessionDetail = home.makeDetail(for: root, cachedItems: [], now: now)
      var voice = VoiceFeature.State(server: server, session: root)
      voice.phase = .live
      home.sessionDetail?.voice = voice
      home.pushSubagent(child, now: now)
      let id = home.subagentStack.last!.id
      if permission {
        home.subagentStack[id: id]?.permissionRequests = [.init(id: "per_child", sessionID: child.id, action: "shell", resources: ["ls"], save: nil)]
      } else {
        home.subagentStack[id: id]?.formRequests = [try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"{"id":"frm_child","sessionID":"ses_child","title":"Choose","metadata":{"kind":"question"},"fields":[{"key":"q","type":"string","title":"Continue?"}]}"#.utf8))]
      }
      home.subagentStack[id: id]?.beginAnswering()
      home.subagentStack[id: id]?.reconcileInvariants()
      app.home = home
      #expect(app.home?.topDetail?.requestDock.isAnswering == true)
      #expect(app.openSessionEnvironment.screen.visible)
      #expect(app.screenRequestRefusal != nil, "Consent cards must still be refused under the dock")
      let call = ClientToolCall(connection: UUID(), id: .number(1), tool: .voiceOpenSession,
        sessionID: "ses_voice", targetSessionID: child.id)
      let replies = LockIsolated<[ClientToolResult]>([])
      let key = VoiceOpenSessionFeature.State.key(call)
      var coordinator = VoiceOpenSessionFeature.State()
      coordinator.environment = app.openSessionEnvironment
      coordinator.records[key] = .init(owner: .mcp)
      coordinator.active = .init(id: key, targetID: child.id, generation: 0, stage: .navigating, waiters: [call], committed: true)
      let store = TestStore(initialState: coordinator) {
        VoiceOpenSessionFeature()
      } withDependencies: {
        $0.clientTools.reply = { _, result in replies.withValue { $0.append(result) }; return true }
      }
      await store.send(.environmentChanged) {
        $0.active = nil
        $0.records[key]?.outcome = "opened"
        $0.replies = [call]
      }
      await store.receive(.replied(call)) { $0.replies = [] }
      await store.finish()
      #expect(replies.value == [.init(content: [.text("{\"ok\":true,\"status\":\"opened\"}")])])
    }
  }

  @Test(arguments: Destination.allCases)
  func subagentMovesKeepTheAgentReasonAndDeduplicate(destination: Destination) async {
    await withDependencies {
      $0.defaultInMemoryStorage = InMemoryStorage()
      $0.defaultFileStorage = .inMemory
    } operation: {
      let target = destination == .rootFromSubagent ? root : child
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, child], activeSessionIDs: []))
      state.sessionDetail = state.makeDetail(for: root, cachedItems: [], now: now)
      var voice = VoiceFeature.State(server: server, session: root)
      voice.phase = .live
      voice.usesSessionDelegator = true
      state.sessionDetail?.voice = voice
      if destination != .newSubagent { state.pushSubagent(child, now: now) }
      let navigationID = state.sessionDetail?.navigationID
      // Both mounted destinations carry a sheet/browser before reopening.
      state.sessionDetail?.activePicker = .session
      state.sessionDetail?.browser.pageID = UUID()
      if let id = state.subagentStack.last?.id {
        state.subagentStack[id: id]?.activePicker = .model
        state.subagentStack[id: id]?.folderBrowser = .init(server: server)
        state.subagentStack[id: id]?.browser.pageID = UUID()
      }
      state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = target.id }
      state.$sessionReadDates.withLock { $0[state.sessionKey(target.id)] = target.updatedAt }
      state.syncTranscriptCover()
      let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
        $0.date.now = now
        $0.voiceCall.retarget = {}
        $0.voiceCall.updateInstructions = { _, _ in }
      }
      await store.send(.sessionDetail(.presented(.delegate(.openSession(target))))) {
        $0.clearSessionCovers(target.id)
        $0.nextMoveReason = VoiceFeature.State.MoveReason.agentSwitched
        $0.drawerCloseRequests += 1
        // The synchronous navigation effect records the departing session
        // before send returns, alongside its queued value-state action.
        if destination != .alreadyPushedSubagent {
          let leaving = destination == .rootFromSubagent ? child.id : root.id
          $0.sessionDetail?.voice?.$transcripts.withLock {
            $0["\(server.id):\(leaving)"] = VoiceTranscriptRecord(endedAt: now, tail: [], log: [])
          }
        }
      }
      await store.receive(.sessionTapped(target.id)) {
        $0.nextMoveReason = nil
        switch destination {
        case .rootFromSubagent:
          $0.markReadLocally(target)
          $0.popSubagents(toDepth: 0, reason: VoiceFeature.State.MoveReason.agentSwitched, now: now)
        case .newSubagent:
          $0.pushSubagent(target, reason: VoiceFeature.State.MoveReason.agentSwitched, now: now)
        case .alreadyPushedSubagent:
          break
        }
        if destination != .alreadyPushedSubagent {
          $0.voiceCallActivity = .init(phase: .live, isMuted: false, startedAt: now)
        }
        $0.syncTranscriptCover()
      }
      if destination != .alreadyPushedSubagent {
        await store.receive(.sessionDetail(.presented(.voice(.presented(.targetChanged)))))
        #expect(store.state.sessionDetail?.voice?.moveReason == VoiceFeature.State.MoveReason.agentSwitched)
      }
      #expect(store.state.topDetail?.session?.id == target.id)
      #expect(store.state.topDetail?.activePicker == nil)
      #expect(store.state.topDetail?.folderBrowser == nil)
      #expect(store.state.topDetail?.browser.isOpen == false)
      #expect(store.state.sessionDetail?.activePicker == nil, "A parent sheet still covers its pushed child")
      #expect(store.state.sessionDetail?.navigationID == navigationID)
      #expect(store.state.nextMoveReason == nil)
      await store.finish()
      #expect(store.state.drawerCloseRequests == 1)
    }
  }
}
