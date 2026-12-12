import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
private let session = OpenCodeSession(id: "ses_bg", title: "Background", projectID: "p", directory: "/project", updatedAt: .now)

private func runningTool(
  _ key: String = "msg_a-tool-call_1",
  name: String = "shell",
  status: OpenCodeToolCall.Status = .running,
  startedAt: Date? = nil
) -> OpenCodeTranscriptItem {
  .tool(id: key, call: OpenCodeToolCall(
    callID: "call_1", messageID: "msg_a", name: name, status: status,
    input: .object(["command": .string("bun run build --watch")]), output: [], error: nil,
    metadata: ["shellID": .string("sh_1")], startedAt: startedAt
  ))
}

/// A shell's capture file: ASCII bytes the mock pages like the server does.
nonisolated private final class Capture: Sendable {
  let bytes = LockIsolated<[UInt8]>([])
  let status = LockIsolated(OpenCodeShell.Status.running)
  let reads = LockIsolated<[(cursor: Int, limit: Int)]>([])
  let stops = LockIsolated(0)

  func append(_ text: String) { bytes.withValue { $0 += Array(text.utf8) } }

  func page(_ cursor: Int, _ limit: Int) -> OpenCodeShellOutputPage {
    reads.withValue { $0.append((cursor, limit)) }
    let all = bytes.value
    guard cursor < all.count else { return OpenCodeShellOutputPage(output: "", cursor: all.count, size: all.count) }
    let end = min(all.count, cursor + limit)
    return OpenCodeShellOutputPage(output: String(decoding: all[cursor..<end], as: UTF8.self), cursor: end, size: all.count)
  }

  func shell() -> OpenCodeShell {
    OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: "ses_bg", status: status.value, exitCode: status.value == .exited ? 0 : nil)
  }

  func install(_ client: inout OpenCodeClient) {
    client.shellOutput = { _, directory, id, cursor, limit in
      #expect(directory == "/project" && id == "sh_1")
      return self.page(cursor, limit)
    }
    client.shell = { _, _, _ in self.shell() }
    client.stopShell = { _, _, _ in self.stops.withValue { $0 += 1 } }
  }
}

private func outputState(status: OpenCodeShell.Status = .running) -> ShellOutputFeature.State {
  ShellOutputFeature.State(
    server: server, directory: "/project",
    shell: OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: session.id, status: status)
  )
}

/// Delivers a REST window, the way a refresh changes the transcript.
@MainActor
private func show(
  _ items: [OpenCodeTranscriptItem],
  in store: TestStoreOf<SessionFeature>,
  _ assert: ((inout SessionFeature.State) -> Void)? = nil
) async {
  await store.send(.transcriptResponse(sessionID: session.id, .success(items))) {
    $0.items = items
    $0.syncShellToolStatuses()
    assert?(&$0)
  }
  await store.receive(.acceptedTranscriptUpdated(sessionID: session.id, items: items))
}

@MainActor
struct BackgroundWorkTests {
  @Test func glassRadiusFitsCapsuleAndPanelThroughoutMorph() {
    // The 44 pt target contains 34 pt of glass: its end caps are 17, not 28.
    let capsuleHeight: CGFloat = 44 - 2 * BackgroundWorkMotion.capsuleInset
    #expect(GlassGeometry.radius(BackgroundWorkMotion.panelRadius, height: capsuleHeight) == 17)
    #expect(GlassGeometry.radius(BackgroundWorkMotion.panelRadius, height: 160) == BackgroundWorkMotion.panelRadius)
    for height in stride(from: CGFloat(0), through: 320, by: 0.5) {
      let radius = GlassGeometry.radius(BackgroundWorkMotion.panelRadius, height: height)
      #expect(radius >= 0)
      #expect(radius <= height / 2)
      #expect(radius <= BackgroundWorkMotion.panelRadius)
    }
  }

  // MARK: Move to Background

  /// Hidden for now (`MoveToBackground.showsManualAction`): blocking work
  /// arms no hint, nothing offers the move, and a steer still moves it.
  @Test func manualMoveToBackgroundIsHiddenByDefault() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    #expect(!state.offersManualMoveToBackground)
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in calls.withValue { $0.append("background:\(id)") } }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    await show([runningTool()], in: store)
    #expect(store.state.foregroundWork?.key == "msg_a-tool-call_1")
    await clock.advance(by: .seconds(10))
    #expect(store.state.movableWorkKey == nil)
    #expect(!store.state.showsMoveToBackground)
    await store.send(.moveToBackgroundTapped)
    #expect(calls.value.isEmpty)

    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "Check the failing snapshot")
    await store.send(.sendTapped)
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", nil, isAutomatic: true))
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["background:ses_bg", "prompt:ses_bg:steer:Check the failing snapshot"])
    await store.skipInFlightEffects()
  }

  @Test func cachedBlockingWorkArmsItsHintOnActivation() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 100)
    var state = SessionFeature.State(server: server, session: session,
      cachedItems: [runningTool(startedAt: now.addingTimeInterval(-2.5))], isRunning: true)
    state.initialTranscriptIsFresh = true
    state.offersManualMoveToBackground = true
    state.familyReadAt = now
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(now)
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.firstContentFrameRendered)
    await clock.advance(by: .milliseconds(500))
    await store.receive(.backgroundHintElapsed("msg_a-tool-call_1"))
    #expect(store.state.showsMoveToBackground)
    await store.skipInFlightEffects()
  }

  @Test func blockingShellOffersMoveToBackgroundAfterThreeSecondsAndMovesIt() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    let moved = LockIsolated<[String]>([])
    let listed = OpenCodeShell(id: "sh_1", command: "bun run build --watch", sessionID: session.id, isListed: true)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.moveToBackground = { _, id in moved.withValue { $0.append(id) } }
      $0.openCodeClient.runningShells = { _, directory in
        #expect(directory == "/project")
        return [listed]
      }
    }
    let tool = runningTool()
    await show([tool], in: store)
    #expect(store.state.foregroundWork?.key == "msg_a-tool-call_1")
    await clock.advance(by: .milliseconds(2_900))
    #expect(!store.state.showsMoveToBackground, "The TUI waits three seconds before offering")
    await clock.advance(by: .milliseconds(100))
    await store.receive(.backgroundHintElapsed("msg_a-tool-call_1")) { $0.movableWorkKey = "msg_a-tool-call_1" }
    #expect(store.state.showsMoveToBackground)

    await store.send(.moveToBackgroundTapped) { $0.movedWorkKeys = ["msg_a-tool-call_1"] }
    #expect(!store.state.showsMoveToBackground, "The offer leaves as soon as it is taken")
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", nil))
    await store.receive(\.shellsResponse) { $0.shells = [listed] }
    await store.receive(\.jobsResponse)
    #expect(moved.value == [session.id])

    // The server settles the tool; the shell now outlives it in the capsule.
    let settled = runningTool(status: .completed)
    await show([settled], in: store) { $0.movableWorkKey = nil }
    #expect(store.state.backgroundShells == [listed])
  }

  @Test func serverStartTimeShortensTheWaitForAShell() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(now)
    }
    let shell = runningTool(startedAt: now.addingTimeInterval(-2.5))
    await show([shell], in: store)
    await clock.advance(by: .milliseconds(500))
    await store.receive(.backgroundHintElapsed("msg_a-tool-call_1")) { $0.movableWorkKey = "msg_a-tool-call_1" }

    // A refresh that only learns the start time keeps the offer up.
    let refreshed = runningTool(startedAt: now.addingTimeInterval(-10))
    await show([refreshed], in: store)
    #expect(store.state.showsMoveToBackground)
  }

  @Test func quickToolsAndIdleSessionsNeverOfferIt() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    let tool = runningTool()
    await show([tool], in: store)
    await clock.advance(by: .seconds(1))
    let done = runningTool(status: .completed)
    await show([done], in: store)
    await clock.advance(by: .seconds(5))

    let read = runningTool(name: "read")
    await show([read], in: store)
    #expect(store.state.foregroundWork == nil, "Only shells can move")

    var idle = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    idle.isExternallyActive = false
    #expect(idle.foregroundWork == nil, "An idle session has nothing blocking it")
  }

  @Test func failedMoveRestoresTheOffer() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.movableWorkKey = "msg_a-tool-call_1"
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Not found", statusCode: 404)
      }
    }
    await store.send(.moveToBackgroundTapped) { $0.movedWorkKeys = ["msg_a-tool-call_1"] }
    let error = OpenCodeClientError(message: "Not found", statusCode: 404)
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", error)) {
      $0.movedWorkKeys = []
      $0.items.append(.info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t move to background: Not found"))
    }
    #expect(store.state.showsMoveToBackground)
  }

  @Test func steeringWithBlockingShellOverThreeSecondsMovesItToBackgroundThenSteersInOrder() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.draft = "Check the failing snapshot"
    let calls = LockIsolated<[String]>([])
    let listed = OpenCodeShell(id: "sh_1", command: "bun run build --watch", sessionID: session.id, isListed: true)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(now)
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in
        calls.withValue { $0.append("background:\(id)") }
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.runningShells = { _, _ in [listed] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await show([runningTool()], in: store)
    await clock.advance(by: .seconds(3))
    await store.receive(.backgroundHintElapsed("msg_a-tool-call_1"))
    #expect(store.state.showsMoveToBackground)

    await store.send(.sendTapped)
    #expect(!store.state.showsMoveToBackground)
    #expect(store.state.movedWorkKeys == ["msg_a-tool-call_1"])
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", nil, isAutomatic: true))
    await store.receive(\.promptAdmitted)
    await store.receive(\.shellsResponse) { $0.shells = [listed] }
    #expect(calls.value == ["background:ses_bg", "prompt:ses_bg:steer:Check the failing snapshot"])
    await store.skipInFlightEffects()
  }

  /// The three seconds only gate the Working line's action: a steer moves
  /// the work as soon as it runs, and only once for two steers.
  @Test func steeringBeforeTheHintMovesTheWorkOnceForTwoSteers() async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isExternallyActive = true
    state.draft = "Quick follow-up"
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(now)
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in
        calls.withValue { $0.append("background:\(id)") }
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await show([runningTool(startedAt: now.addingTimeInterval(-1.5))], in: store)
    await clock.advance(by: .seconds(1))
    #expect(!store.state.showsMoveToBackground)

    await store.send(.sendTapped)
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", nil, isAutomatic: true))
    await store.receive(\.promptAdmitted)
    await store.send(\.binding.draft, "And the header")
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == [
      "background:ses_bg", "prompt:ses_bg:steer:Quick follow-up", "prompt:ses_bg:steer:And the header",
    ])
    #expect(store.state.movedWorkKeys == ["msg_a-tool-call_1"])
    await store.skipInFlightEffects()
  }

  @Test func steeringWithNothingRunningInTheForegroundMovesNothing() async {
    var state = SessionFeature.State(
      server: server, session: session,
      cachedItems: [runningTool(status: .completed), runningTool("msg_a-tool-call_2", status: .running)]
    )
    state.isExternallyActive = true
    // The running one was already moved from the Working line.
    state.movedWorkKeys = ["msg_a-tool-call_2"]
    state.draft = "Keep going"
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in calls.withValue { $0.append("background:\(id)") } }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, _, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue)") }
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt:ses_bg:steer"])
    await store.skipInFlightEffects()
  }

  @Test func queuingAMessageDoesNotMoveToBackground() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.movableWorkKey = "msg_a-tool-call_1"
    state.draft = "After the watcher finishes"
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in
        calls.withValue { $0.append("background:\(id)") }
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.queueTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt:ses_bg:queue:After the watcher finishes"])
    #expect(store.state.movedWorkKeys.isEmpty)
    #expect(store.state.showsMoveToBackground)
    await store.skipInFlightEffects()
  }

  @Test(arguments: ["read", "subagent", "task"])
  func steeringWithNonShellToolDoesNotMoveToBackground(_ name: String) async {
    let clock = TestClock()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var state = SessionFeature.State(
      server: server, session: session,
      cachedItems: [runningTool(name: name, startedAt: now.addingTimeInterval(-10))]
    )
    state.isExternallyActive = true
    state.draft = "Also check the header"
    #expect(state.foregroundWork == nil)
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(now)
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in
        calls.withValue { $0.append("background:\(id)") }
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["prompt:ses_bg:steer:Also check the header"])
    #expect(store.state.movedWorkKeys.isEmpty)
    await store.skipInFlightEffects()
  }

  @Test func backgroundFailureStillSendsTheSteerAndKeepsTheFallback() async {
    let clock = TestClock()
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.movableWorkKey = "msg_a-tool-call_1"
    state.draft = "Stop watching and run once"
    let calls = LockIsolated<[String]>([])
    let error = OpenCodeClientError(message: "Not found", statusCode: 404)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id throws(OpenCodeClientError) in
        calls.withValue { $0.append("background:\(id)") }
        throw error
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, id, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(id):\(delivery.rawValue):\(text)") }
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sendTapped)
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", error, isAutomatic: true))
    await store.receive(\.promptAdmitted)
    #expect(calls.value == ["background:ses_bg", "prompt:ses_bg:steer:Stop watching and run once"])
    #expect(store.state.showsMoveToBackground, "The manual fallback stays when auto-backgrounding fails")
    #expect(store.state.queuedInputs.map(\.text) == ["Stop watching and run once"])
    #expect(!store.state.items.contains { if case .info = $0 { true } else { false } })
    await store.skipInFlightEffects()
  }

  /// A steer waiting behind another send claims the work; moved to the
  /// queue before it's posted, it lets the claim go, so the Working line
  /// offers the move again and nothing is moved.
  @Test func aSteerMovedToTheQueueBeforeItsPostReleasesItsClaim() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.movableWorkKey = "msg_a-tool-call_1"
    let calls = LockIsolated<[String]>([])
    let gate = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in calls.withValue { $0.append("background:\(id)") } }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, delivery in
        calls.withValue { $0.append("prompt:\(delivery.rawValue):\(text)") }
        if text == "First" { for await _ in gate.stream { break } }
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "First")
    await store.send(.queueTapped)
    await store.send(\.binding.draft, "Second")
    await store.send(.sendTapped)
    #expect(store.state.movedWorkKeys == ["msg_a-tool-call_1"])
    #expect(!store.state.showsMoveToBackground)
    let steer = try? #require(store.state.queuedInputs.last { $0.text == "Second" })
    await store.send(.pendingInputMoveToQueueTapped(steer?.id ?? ""))
    #expect(store.state.movedWorkKeys.isEmpty)
    #expect(store.state.autoBackgroundClaims.isEmpty)
    #expect(store.state.showsMoveToBackground, "The Working line offers it again")

    // Send Now claims it afresh, and the steer moves it when it's posted.
    await store.send(.pendingInputSendNowTapped(steer?.id ?? ""))
    #expect(store.state.autoBackgroundClaims == [steer?.id ?? "": "msg_a-tool-call_1"])
    gate.continuation.finish()
    // The first send's admission and the steer's move race to the store.
    for _ in 0..<200 where calls.value.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
    try? await Task.sleep(for: .milliseconds(50))
    await store.skipReceivedActions(strict: false)
    #expect(calls.value == ["prompt:queue:First", "background:ses_bg", "prompt:steer:Second"])
    #expect(store.state.autoBackgroundClaims.isEmpty)
    #expect(store.state.movedWorkKeys == ["msg_a-tool-call_1"])
    await store.skipInFlightEffects()
  }

  /// A steer deleted before it's posted lets its claim go too.
  @Test func aSteerDeletedBeforeItsPostReleasesItsClaim() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.movableWorkKey = "msg_a-tool-call_1"
    let gate = AsyncStream<Void>.makeStream()
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.uuid = .incrementing
      $0.openCodeClient.moveToBackground = { _, id in calls.withValue { $0.append("background:\(id)") } }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        if text == "First" { for await _ in gate.stream { break } }
      }
      $0.openCodeClient.cancelPendingInput = { _, _, _ in }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.waitForIdle = { _, _ in try? await Task.sleep(for: .seconds(3600)) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(\.binding.draft, "First")
    await store.send(.queueTapped)
    await store.send(\.binding.draft, "Second")
    await store.send(.sendTapped)
    #expect(store.state.autoBackgroundClaims.count == 1)
    let steer = try? #require(store.state.queuedInputs.last { $0.text == "Second" })
    await store.send(.pendingInputCancelTapped(steer?.id ?? ""))
    #expect(store.state.movedWorkKeys.isEmpty)
    #expect(store.state.autoBackgroundClaims.isEmpty)
    #expect(calls.value.isEmpty)
    gate.continuation.finish()
    await store.skipInFlightEffects()
  }

  @Test func sendNowToSteeringMovesBlockingWorkToBackgroundFirst() async {
    let clock = TestClock()
    let queued = OpenCodePendingInput(id: "msg_queued", text: "Run this now", delivery: .queue)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [runningTool()])
    state.isExternallyActive = true
    state.offersManualMoveToBackground = true
    state.movableWorkKey = "msg_a-tool-call_1"
    state.queuedInputs = [queued]
    let calls = LockIsolated<[String]>([])
    let listed = OpenCodeShell(id: "sh_1", command: "bun run build --watch", sessionID: session.id, isListed: true)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.moveToBackground = { _, id in
        calls.withValue { $0.append("background:\(id)") }
      }
      $0.openCodeClient.setPendingInputDelivery = { _, id, inputID, delivery in
        calls.withValue { $0.append("delivery:\(id):\(inputID):\(delivery.rawValue)") }
      }
      $0.openCodeClient.runningShells = { _, _ in
        calls.withValue { $0.append("shells") }
        return [listed]
      }
      $0.openCodeClient.pendingInputs = { _, _ in [.init(id: queued.id, text: queued.text, delivery: .steer)] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pendingInputSendNowTapped(queued.id))
    #expect(!store.state.showsMoveToBackground)
    await store.receive(.moveToBackgroundFinished(sessionID: session.id, key: "msg_a-tool-call_1", nil, isAutomatic: true))
    await store.finish()
    // The shells re-list (racing the PATCH) once the work has moved.
    #expect(calls.value.first == "background:ses_bg")
    #expect(Set(calls.value.dropFirst()) == ["shells", "delivery:ses_bg:msg_queued:steer"])
  }

  @Test func tappingAShellOpensItsOutput() async {
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    let shell = OpenCodeShell(id: "sh_1", command: "bun dev", sessionID: session.id, isListed: true)
    state.shells = [shell]
    let store = TestStore(initialState: state) { SessionFeature() }
    await store.send(.shellOutputTapped("sh_missing"))
    await store.send(.shellOutputTapped("sh_1")) {
      $0.shellOutput = ShellOutputFeature.State(server: server, directory: "/project", shell: shell)
    }
  }

  // MARK: Shell output

  @Test func tailsGrowingOutputUntilTheCommandExits() async {
    let clock = TestClock()
    let capture = Capture()
    capture.append("$ bun dev\n")
    let store = TestStore(initialState: outputState()) { ShellOutputFeature() } withDependencies: {
      $0.continuousClock = clock
      capture.install(&$0.openCodeClient)
    }
    let task = await store.send(.task)
    await store.receive(.tailLocated(start: 0)) {
      $0.endCursor = 0
    }
    await store.receive(\.statusReceived)
    await store.receive(.outputReceived(OpenCodeShellOutputPage(output: "$ bun dev\n", cursor: 10, size: 10))) {
      $0.output = "$ bun dev\n"
      $0.endCursor = 10
    }

    capture.append("ready on :3000\n")
    await clock.advance(by: ShellOutputFeature.pollInterval)
    await store.receive(\.statusReceived)
    await store.receive(\.outputReceived) {
      $0.output = "$ bun dev\nready on :3000\n"
      $0.endCursor = 25
    }

    capture.append("bye\n")
    capture.status.setValue(.exited)
    await clock.advance(by: ShellOutputFeature.pollInterval)
    await store.receive(\.statusReceived) {
      $0.shell.status = .exited
      $0.shell.exitCode = 0
    }
    await store.receive(\.outputReceived) {
      $0.output = "$ bun dev\nready on :3000\nbye\n"
      $0.endCursor = 29
    }
    // Exited and drained: the poll ends by itself.
    await task.finish()
    #expect(!store.state.isRunning)
  }

  @Test func firstReadShowsOnlyTheTailInPages() async {
    let capture = Capture()
    capture.append(String(repeating: "0123456789abcde\n", count: 20_000)) // 320,000 bytes
    capture.status.setValue(.exited)
    let store = TestStore(initialState: outputState()) { ShellOutputFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      capture.install(&$0.openCodeClient)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.task).finish()
    await store.skipReceivedActions()
    let start = 320_000 - ShellOutputFeature.initialTailBytes
    #expect(store.state.startCursor == start)
    #expect(store.state.endCursor == 320_000)
    #expect(store.state.output.utf8.count == ShellOutputFeature.initialTailBytes)
    #expect(store.state.hasEarlierOutput)
    #expect(capture.reads.value.first?.cursor == ShellOutputFeature.endOfCapture, "The first read only learns the size")
    #expect(capture.reads.value.dropFirst().allSatisfy { $0.limit == ShellOutputFeature.pageBytes })
  }

  @Test func pollingStopsWhenTheViewGoesAway() async {
    let clock = TestClock()
    let capture = Capture()
    capture.append("x\n")
    let store = TestStore(initialState: outputState()) { ShellOutputFeature() } withDependencies: {
      $0.continuousClock = clock
      capture.install(&$0.openCodeClient)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let task = await store.send(.task)
    await store.receive(\.outputReceived)
    let reads = capture.reads.value.count
    await task.cancel()
    capture.append("more\n")
    await clock.advance(by: .seconds(10))
    #expect(capture.reads.value.count == reads)
    #expect(store.state.output == "x\n")
  }

  @Test func retainedOutputDropsWholeLinesOffTheFront() async {
    var state = outputState()
    let line = String(repeating: "a", count: 99) + "\n"
    state.output = String(repeating: line, count: ShellOutputFeature.retainedBytes / 100)
    state.startCursor = 5_000
    state.endCursor = 5_000 + state.output.utf8.count
    let end = state.endCursor!
    let store = TestStore(initialState: state) { ShellOutputFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.outputReceived(OpenCodeShellOutputPage(output: String(repeating: "b", count: 149) + "\n", cursor: end + 150, size: end + 150)))
    #expect(store.state.output.utf8.count <= ShellOutputFeature.retainedBytes)
    #expect(store.state.output.hasPrefix(line), "The cut lands on a line boundary")
    #expect(store.state.startCursor + store.state.output.utf8.count == end + 150)
    // A stale page never re-appends bytes already shown.
    let output = store.state.output
    await store.send(.outputReceived(OpenCodeShellOutputPage(output: "dup", cursor: end + 150, size: end + 150)))
    #expect(store.state.output == output)
  }

  @Test func loadEarlierPrependsTheBytesBeforeTheWindow() async {
    let capture = Capture()
    capture.append(String(repeating: "e", count: 300_000))
    var state = outputState(status: .exited)
    state.startCursor = 300_000
    state.endCursor = 300_010
    state.output = "tail line\n"
    let store = TestStore(initialState: state) { ShellOutputFeature() } withDependencies: {
      capture.install(&$0.openCodeClient)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.loadEarlierTapped) { $0.isLoadingEarlier = true }
    await store.receive(\.earlierOutputReceived)
    let start = 300_000 - ShellOutputFeature.initialTailBytes
    #expect(capture.reads.value.last?.cursor == start)
    #expect(capture.reads.value.last?.limit == ShellOutputFeature.initialTailBytes)
    #expect(store.state.startCursor == start)
    #expect(store.state.output.hasSuffix("eeee" + "tail line\n"))
    #expect(!store.state.isLoadingEarlier)

    // A page that no longer joins the window is dropped.
    await store.send(.earlierOutputReceived(start: 0, .success(OpenCodeShellOutputPage(output: "zz", cursor: 2, size: 300_000))))
    #expect(!store.state.output.hasPrefix("zz"))
  }

  @Test func stopConfirmsReadsTheLastBytesThenEndsTheShell() async {
    let capture = Capture()
    capture.append("serving\n")
    var state = outputState()
    state.output = "serving\n"
    state.endCursor = 8
    let store = TestStore(initialState: state) { ShellOutputFeature() } withDependencies: {
      capture.install(&$0.openCodeClient)
    }
    capture.append("^C\n")
    await store.send(.stopTapped) { $0.isConfirmingStop = true }
    await store.send(.stopConfirmed) {
      $0.isConfirmingStop = false
      $0.isStopping = true
    }
    await store.receive(.outputReceived(OpenCodeShellOutputPage(output: "^C\n", cursor: 11, size: 11))) {
      $0.output = "serving\n^C\n"
      $0.endCursor = 11
    }
    await store.receive(.stopFinished(nil)) {
      $0.isStopping = false
      $0.shell.status = .killed
      $0.isUnavailable = true
    }
    #expect(capture.stops.value == 1)
    #expect(!store.state.isRunning)
    await store.send(.stopTapped)
  }

  @Test func exitingOrRemovedShellDismissesStopConfirmation() async {
    var running = outputState()
    running.endCursor = 0
    let exited = OpenCodeShell(id: "sh_1", command: "bun dev", isListed: true, status: .exited, exitCode: 0)
    let store = TestStore(initialState: running) { ShellOutputFeature() }
    await store.send(.stopTapped) { $0.isConfirmingStop = true }
    await store.send(.statusReceived(exited)) {
      $0.shell.status = .exited
      $0.shell.exitCode = 0
      $0.isConfirmingStop = false
    }

    var vanishing = outputState()
    vanishing.endCursor = 0
    let vanishingStore = TestStore(initialState: vanishing) { ShellOutputFeature() }
    await vanishingStore.send(.stopTapped) { $0.isConfirmingStop = true }
    await vanishingStore.send(.pollFailed(OpenCodeClientError(message: "Shell command not found", statusCode: 404))) {
      $0.isUnavailable = true
      $0.isConfirmingStop = false
    }
  }

  @Test func failedStopKeepsTheShellRunning() async {
    let capture = Capture()
    var state = outputState()
    state.endCursor = 0
    let failure = OpenCodeClientError(message: "Offline", statusCode: 500)
    let store = TestStore(initialState: state) { ShellOutputFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      capture.install(&$0.openCodeClient)
      $0.openCodeClient.stopShell = { _, _, _ throws(OpenCodeClientError) in throw failure }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.stopConfirmed) { $0.isStopping = true }
    await store.receive(.stopFinished(failure)) {
      $0.isStopping = false
      $0.errorMessage = "Couldn’t stop shell"
    }
    #expect(store.state.shell.status == .running)
    await store.skipInFlightEffects()
  }

  @Test func removedShellIsUnavailable() async {
    let store = TestStore(initialState: outputState()) { ShellOutputFeature() } withDependencies: {
      $0.openCodeClient.shellOutput = { _, _, _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Shell command not found", statusCode: 404)
      }
    }
    await store.send(.task).finish()
    await store.receive(\.pollFailed) {
      $0.isUnavailable = true
      $0.endCursor = 0
    }
    #expect(!store.state.isRunning)
  }

  @Test func copyOutputWritesRetainedOutputAndPollingRecordsMeterSize() async {
    let copied = LockIsolated<[String]>([])
    let metered = LockIsolated<[(String, Int)]>([])
    var state = outputState(status: .exited)
    state.output = "hello\n"
    state.endCursor = 6
    let store = TestStore(initialState: state) { ShellOutputFeature() } withDependencies: {
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.shellOutputMeter.record = { id, size in metered.withValue { $0.append((id, size)) } }
      $0.openCodeClient.shellOutput = { _, _, _, cursor, _ in
        OpenCodeShellOutputPage(output: cursor == 6 ? "world\n" : "", cursor: 12, size: 12)
      }
    }
    await store.send(.copyOutputTapped)
    await store.finish()
    #expect(copied.value == ["hello\n"])

    var unseeded = outputState(status: .exited)
    unseeded.endCursor = nil
    let unseededShell = unseeded.shell
    let pollStore = TestStore(initialState: unseeded) { ShellOutputFeature() } withDependencies: {
      $0.shellOutputMeter.record = { id, size in metered.withValue { $0.append((id, size)) } }
      $0.openCodeClient.shell = { _, _, _ in unseededShell }
      $0.openCodeClient.shellOutput = { _, _, _, cursor, _ in
        cursor == ShellOutputFeature.endOfCapture
          ? OpenCodeShellOutputPage(output: "", cursor: 6, size: 6)
          : OpenCodeShellOutputPage(output: "hello\n", cursor: 6, size: 6)
      }
    }
    await pollStore.send(.task).finish()
    await pollStore.receive(.tailLocated(start: 0)) {
      $0.endCursor = 0
    }
    await pollStore.receive(.outputReceived(OpenCodeShellOutputPage(output: "hello\n", cursor: 6, size: 6))) {
      $0.output = "hello\n"
      $0.endCursor = 6
    }
    #expect(metered.value.map { $0.0 } == ["sh_1", "sh_1"])
    #expect(metered.value.map { $0.1 } == [6, 6])
  }

  // MARK: Panel Drag Dismissal & Return

  @Test func panelDragTracksFingerScalesTowardCapsuleAndDismissesPastDistanceOrVelocity() {
    let panel = CGRect(x: 20, y: 480, width: 390, height: 260)
    let pill = CGRect(x: 20, y: 706, width: 196, height: 34)
    let log = LockIsolated<[String]>([])
    let controller = BackgroundWorkDragController(haptics: .recording(log))

    // First sample after gesture recognition starts at zero offset (no grab jump).
    controller.update(translation: 8, velocity: 120)
    #expect(controller.drag.offset == 0)
    #expect(controller.drag.placed(panel: panel, pill: pill, reduceMotion: false).frame == panel)
    #expect(log.value.isEmpty)

    // Dragging down 40 pt (below the 56 pt threshold) translates down and scales slightly toward the capsule.
    controller.update(translation: 48, velocity: 120)
    #expect(controller.drag.offset == 40)
    let mid = controller.drag.placed(panel: panel, pill: pill, reduceMotion: false)
    #expect(mid.frame.minX == panel.minX)
    #expect(mid.frame.minY == panel.minY + 40)
    #expect(mid.scale < 1 && mid.scale > BackgroundWorkTunables.dragMinScale.value)
    #expect(mid.frame.width < panel.width && mid.frame.width > pill.width)
    #expect(log.value.isEmpty, "Below threshold stays quiet")

    // Under Reduce Motion the panel follows the finger 1:1 without scaling.
    let reduced = controller.drag.placed(panel: panel, pill: pill, reduceMotion: true)
    #expect(reduced.scale == 1)
    #expect(reduced.frame == panel.offsetBy(dx: 0, dy: 40))

    // Releasing below distance and velocity thresholds springs back to the open panel.
    let belowDecision = controller.end(velocity: 90)
    #expect(belowDecision == .returnToPanel(velocity: 90))
    #expect(controller.drag.isReturning)

    // Crossing the distance threshold plays `.threshold` once, and releasing dismisses from where it is.
    controller.reset()
    controller.update(translation: 6, velocity: 180)
    controller.update(translation: 40, velocity: 180)
    #expect(log.value.isEmpty)
    controller.update(translation: 66, velocity: 180)
    #expect(controller.drag.offset == 60)
    #expect(log.value == ["threshold"])
    controller.update(translation: 80, velocity: 180)
    #expect(log.value == ["threshold"], "Staying past threshold does not repeat the haptic")

    // Backing above the threshold and crossing again ticks `.threshold` again.
    controller.update(translation: 50, velocity: -120)
    #expect(!controller.drag.isPastThreshold)
    controller.update(translation: 74, velocity: 200)
    #expect(log.value == ["threshold", "threshold"])

    let dismissDecision = controller.end(velocity: 220)
    #expect(dismissDecision == .dismissToCapsule(velocity: 220))
    #expect(controller.drag.offset == 68, "Offset stays at release position so the capsule morph starts there")

    // A fast downward flick dismisses even before the distance threshold.
    controller.reset()
    controller.update(translation: 6, velocity: 720)
    controller.update(translation: 30, velocity: 720)
    #expect(controller.drag.offset == 24)
    #expect(controller.end(velocity: 720) == .dismissToCapsule(velocity: 720))
    #expect(controller.drag.offset == 24)
  }

  @Test func panelDragRubberBandsUpwardAndArbitratesScrolledListBeforeTakingOver() {
    var drag = BackgroundWorkDrag()
    drag.beginOrUpdate(translation: -6, velocity: -200)
    #expect(drag.offset == 0, "Grab frame has zero jump")
    drag.beginOrUpdate(translation: -46, velocity: -200)
    #expect(drag.offset < 0 && drag.offset > -BackgroundWorkTunables.upwardRubberBand.value)
    let roundTrip = BackgroundWorkDrag.rubberBandedOffset(forRawPull: BackgroundWorkDrag.rawPull(forOffset: drag.offset))
    #expect(abs(roundTrip - drag.offset) < 0.001)
    #expect(drag.end(velocity: -200) == .returnToPanel(velocity: drag.velocity))

    // When the list is scrolled (`scrollOffset > 0`), dragging down scrolls the list first
    // and only moves the panel once the list reaches its top (`scrollOffset <= 0`).
    var scrolled = BackgroundWorkDrag()
    scrolled.beginOrUpdate(translation: 12, velocity: 240, scrollOffset: 48, isScrollable: true)
    #expect(!scrolled.isDragging && scrolled.offset == 0)
    scrolled.beginOrUpdate(translation: 36, velocity: 240, scrollOffset: 24, isScrollable: true)
    #expect(!scrolled.isDragging && scrolled.offset == 0)
    scrolled.beginOrUpdate(translation: 60, velocity: 240, scrollOffset: 0, isScrollable: true)
    #expect(scrolled.isDragging && scrolled.offset == 0, "Takes over at the top with zero jump")
    scrolled.beginOrUpdate(translation: 84, velocity: 240, scrollOffset: -12, isScrollable: true)
    #expect(scrolled.offset == 24)
  }

  @Test func panelDragMovesContinuouslyAcrossGrabReleaseAndMidFlightRegrab() {
    let panel = CGRect(x: 20, y: 480, width: 390, height: 260)
    let pill = CGRect(x: 20, y: 706, width: 196, height: 34)
    let controller = BackgroundWorkDragController(haptics: HapticsClient())
    var frames: [CGRect] = [panel]

    func currentFrame() -> CGRect {
      controller.drag.placed(panel: panel, pill: pill, reduceMotion: false).frame
    }
    func maxEdgeDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
      [abs(b.minX - a.minX), abs(b.maxX - a.maxX), abs(b.minY - a.minY), abs(b.maxY - a.maxY)].max() ?? 0
    }

    // Grab and drag down in 1 pt finger increments to 24 pt.
    for step in 0...24 {
      controller.update(translation: CGFloat(6 + step), velocity: 60)
      frames.append(currentFrame())
    }
    #expect(abs(controller.drag.offset - 24) < 0.001)

    // Release below threshold: step 120 Hz return partway (10 frames), then regrab mid-return.
    let decision = controller.end(velocity: 0)
    #expect(decision == .returnToPanel(velocity: 0))
    for _ in 0..<10 {
      _ = controller.stepReturn(dt: 1.0 / 120.0)
      frames.append(currentFrame())
    }
    let caughtOffset = controller.drag.offset
    #expect(caughtOffset > 4 && caughtOffset < 22, "Caught in flight at \(caughtOffset)")

    // Regrab mid-return and drag 6 pt down, then release to settle back at `panel`.
    for delta in 0...6 {
      controller.update(translation: CGFloat(10 + delta), velocity: 60)
      frames.append(currentFrame())
    }
    #expect(abs(controller.drag.offset - (caughtOffset + 6)) < 0.001)
    _ = controller.end(velocity: 0)
    var safety = 0
    while controller.drag.isReturning, safety < 240 {
      _ = controller.stepReturn(dt: 1.0 / 120.0)
      frames.append(currentFrame())
      safety += 1
    }
    #expect(!controller.drag.isReturning && controller.drag.offset == 0)
    #expect(frames.last == panel)

    // Every single frame-to-frame transition across grab, drag, release, regrab, and settle
    // moves by at most 2.5 pt on every edge: no jump, only the release spring's
    // peak speed (24 pt back at ω 28.5 peaks near 250 pt/s, 2.1 pt a frame at 120 Hz).
    var maxStep: CGFloat = 0
    for (a, b) in zip(frames, frames.dropFirst()) {
      maxStep = max(maxStep, maxEdgeDelta(a, b))
    }
    #expect(maxStep <= 2.5, "Largest frame-to-frame edge step was \(maxStep) pt")

    // Grabbing during the open morph (where `open()` resets the controller) starts at
    // offset 0 with zero jump, and `stopReturn()` at the start of `close()` stops any
    // in-flight return or active drag without leaving `isDragging` stuck.
    controller.reset()
    controller.update(translation: 6, velocity: 120)
    #expect(controller.drag.isDragging)
    #expect(controller.drag.offset == 0, "No jump on grab during the open morph")
    #expect(currentFrame() == panel)
    controller.update(translation: 7, velocity: 120)
    #expect(abs(controller.drag.offset - 1) < 0.001)
    #expect(maxEdgeDelta(panel, currentFrame()) <= 1.5)

    // If `close()` starts while a drag or return spring is active, `stopReturn()` clears
    // `isDragging` and `isReturning` while keeping `offset` for the close morph.
    controller.update(translation: 26, velocity: 120)
    #expect(abs(controller.drag.offset - 20) < 0.001)
    var dismissedVelocity: CGFloat?
    let cancelledBelow = controller.end(velocity: 0) { dismissedVelocity = $0 }
    #expect(cancelledBelow == .returnToPanel(velocity: 0))
    #expect(dismissedVelocity == nil && controller.drag.isReturning)
    controller.stopReturn()
    #expect(!controller.drag.isReturning && !controller.drag.isDragging)
    #expect(abs(controller.drag.offset - 20) < 0.001)

    // A cancelled drag (`isGestureActive` reset -> `end(velocity: 0, onDismiss:)`) past
    // `dragCloses` invokes `onDismiss` so the panel closes instead of sticking partway down.
    controller.reset()
    controller.update(translation: 6, velocity: 120)
    controller.update(translation: 76, velocity: 120)
    #expect(controller.drag.isDragging && controller.drag.offset == 70)
    let cancelledPast = controller.end(velocity: 0) { dismissedVelocity = $0 }
    #expect(cancelledPast == .dismissToCapsule(velocity: 0))
    #expect(dismissedVelocity == 0)
    #expect(!controller.drag.isDragging && !controller.drag.isReturning)
    #expect(controller.drag.offset == 70)
  }
}
