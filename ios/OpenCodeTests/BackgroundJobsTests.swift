import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
private let root = OpenCodeSession(id: "ses_root", title: "Root", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 100))
private let child = OpenCodeSession(
  id: "ses_child", title: "Explore", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 100), parentID: "ses_root"
)
private let grandchild = OpenCodeSession(
  id: "ses_grand", title: "Render", projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 100), parentID: "ses_child"
)

private func job(
  _ id: String, _ kind: OpenCodeJob.Kind?, session: String = "ses_root", child: String? = nil,
  running: Bool = true, started: TimeInterval = 1
) -> OpenCodeJob {
  OpenCodeJob(
    id: id, kind: kind, sessionID: session, childSessionID: child, isRunning: running,
    startedAt: Date(timeIntervalSince1970: started)
  )
}

private func execute(jobID: String, code: String) -> OpenCodeToolCall {
  OpenCodeToolCall(
    callID: "call_\(jobID)", messageID: "msg_a", name: "execute", status: .completed,
    input: .object(["code": .string(code)]), output: [], error: nil,
    metadata: ["jobID": .string(jobID)]
  )
}

private func familyState(items: [OpenCodeTranscriptItem] = []) -> SessionFeature.State {
  var state = SessionFeature.State(server: server, session: root, cachedItems: items)
  state.familySessions = [root, child, grandchild]
  return state
}

/// `experimental.job.*`: decoding, routes, what the pill lists, Stop, and
/// the list racing its events.
struct BackgroundJobsTests {
  // MARK: Decoding

  @Test func jobUpdatedDecodesEveryKind() throws {
    func decode(_ info: String) throws -> OpenCodeServerEvent? {
      let frame = #"{"type":"experimental.job.updated","data":{"info":"# + info + #"}}"#
      return try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: JSONDecoder())
    }
    #expect(try decode(#"{"kind":"shell","id":"j1","sessionID":"ses_root","status":"running","time":{"started":1000},"shellID":"sh_1","command":"ls"}"#)
      == .jobUpdated(job("j1", .shell)))
    #expect(try decode(#"{"kind":"subagent","id":"j2","sessionID":"ses_root","status":"running","time":{"started":1000},"childSessionID":"ses_child","agent":"explore","description":"Look"}"#)
      == .jobUpdated(job("j2", .subagent, child: "ses_child")))
    #expect(try decode(#"{"kind":"image","id":"j3","sessionID":"ses_child","status":"running","time":{"started":1000},"path":"/a.png","model":"m"}"#)
      == .jobUpdated(job("j3", .image, session: "ses_child")))
    #expect(try decode(#"{"kind":"video","id":"j4","sessionID":"ses_child","status":"running","time":{"started":1000},"path":"/a.mp4"}"#)
      == .jobUpdated(job("j4", .video, session: "ses_child")))
    #expect(try decode(#"{"kind":"codemode","id":"cm_1","sessionID":"ses_root","status":"running","time":{"started":1000}}"#)
      == .jobUpdated(job("cm_1", .codemode)))
    // A kind this app doesn't know still decodes, and is never listed on its own.
    #expect(try decode(#"{"kind":"future","id":"j5","sessionID":"ses_root","status":"running","time":{"started":1000}}"#)
      == .jobUpdated(job("j5", nil)))
    #expect(try decode(#"{"kind":"codemode","id":"cm_1","sessionID":"ses_root","status":"cancelled","time":{"started":1000,"completed":2000}}"#)
      == .jobUpdated(job("cm_1", .codemode, running: false)))
    #expect(try decode(#"{"kind":"codemode","id":"cm_1"}"#) == nil)
  }

  // MARK: Routes

  @Test func runningJobsListTheTreeAndCancelPostsTheJob() async throws {
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("GET", "/api/experimental/job"):
        .json(status: 200, body: #"{"data":[{"kind":"codemode","id":"cm_1","sessionID":"ses_root","status":"running","time":{"started":1000}},{"kind":"image","id":"j2","sessionID":"ses_child","status":"completed","time":{"started":1000,"completed":2000},"path":"/a.png","model":"m"}]}"#)
      default:
        .json(status: 204, body: "")
      }
    }
    defer { fixture.close() }

    let jobs = try await OpenCodeClient.liveValue.runningJobs(fixture.server, "ses_root")
    try await OpenCodeClient.liveValue.cancelJob(fixture.server, "cm_1")

    #expect(jobs == [job("cm_1", .codemode)])
    let requests = fixture.requests
    #expect(requests.map(\.route) == ["GET /api/experimental/job", "POST /api/experimental/job/cm_1/cancel"])
    #expect(requests.first?.queryItems == [
      URLQueryItem(name: "sessionID", value: "ses_root"),
      URLQueryItem(name: "descendants", value: "true"),
      URLQueryItem(name: "status", value: "running"),
    ])
  }

  // MARK: What the pill lists

  @Test func jobsAnywhereInASubtreeKeepItsSubagentListed() {
    var state = familyState()
    state.jobs = ["j1": job("j1", .image, session: "ses_grand")]
    #expect(state.activeSubagents.map(\.id) == ["ses_child", "ses_grand"])

    // A subagent job belongs to the child it runs, not the session that started it.
    state.jobs = ["j2": job("j2", .subagent, session: "ses_root", child: "ses_child")]
    #expect(state.activeSubagents.map(\.id) == ["ses_child"])
    #expect(state.runningJobIDs(inTreeOf: "ses_child") == ["j2"])

    state.jobs = [:]
    state.activeFamilySessionIDs = ["ses_grand"]
    #expect(state.activeSubagents.map(\.id) == ["ses_grand"])
  }

  @Test func imageAndVideoJobsNeverShowOnTheirOwn() {
    var state = familyState()
    state.jobs = [
      "j1": job("j1", .image),
      "j2": job("j2", .video),
      "j3": job("j3", nil),
    ]
    #expect(state.activeSubagents.isEmpty)
    #expect(state.backgroundScripts.isEmpty)
    #expect(!state.hasBackgroundWork)
  }

  @Test func scriptsAreTheSessionsOwnNamedByTheirFirstLine() {
    let item = OpenCodeTranscriptItem.tool(
      id: "msg_a-call", call: execute(jobID: "cm_named", code: "\n  \r\n  const r = await tools.shell()  \nreturn r")
    )
    var state = familyState(items: [item])
    state.jobs = [
      "cm_named": job("cm_named", .codemode, started: 20),
      "cm_bare": job("cm_bare", .codemode, started: 10),
      "cm_child": job("cm_child", .codemode, session: "ses_child", started: 5),
    ]
    #expect(state.backgroundScripts == [
      BackgroundScript(id: "cm_bare", title: "cm_bare", startedAt: Date(timeIntervalSince1970: 10)),
      BackgroundScript(id: "cm_named", title: "const r = await tools.shell()", startedAt: Date(timeIntervalSince1970: 20)),
    ])
    #expect(state.hasBackgroundWork)
    // The child's script keeps its subagent listed instead.
    #expect(state.activeSubagents.map(\.id) == ["ses_child"])
  }

  @Test func aScriptLabelNeedsItsJobAndSomeCode() {
    #expect(SessionFeature.State.scriptLabel(execute(jobID: "", code: "x")) == nil)
    #expect(SessionFeature.State.scriptLabel(execute(jobID: "cm_1", code: " \n\t\n")) == nil)
    #expect(SessionFeature.State.scriptLabel(execute(jobID: "cm_1", code: "a\r\nb"))?.label == "a")
  }

  // MARK: Stop

  @Test func stoppingAScriptCancelsItsJob() async {
    let cancels = LockIsolated<[String]>([])
    let haptics = LockIsolated<[String]>([])
    var state = familyState()
    state.jobs = ["cm_1": job("cm_1", .codemode)]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.openCodeClient.cancelJob = { _, id in cancels.withValue { $0.append(id) } }
    }

    await store.send(.stopScriptTapped("cm_1")) { $0.stoppingIDs = ["cm_1"] }
    await store.receive(.stopFinished(id: "cm_1", failure: nil)) { $0.stoppingIDs = [] }
    #expect(cancels.value == ["cm_1"])
    #expect(haptics.value == ["cancel"])
  }

  @Test func aStopOnItsWayTakesNoSecondTap() async {
    var state = familyState()
    state.stoppingIDs = ["cm_1", "ses_child"]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.cancelJob = { _, _ in Issue.record("Stop is already on its way") }
      $0.openCodeClient.interrupt = { _, _ in Issue.record("Stop is already on its way"); return false }
    }

    await store.send(.stopScriptTapped("cm_1"))
    await store.send(.stopSubagentTapped("ses_child"))
  }

  @Test func stoppingASubagentInterruptsItAndCancelsItsTreesJobs() async {
    let calls = LockIsolated<[String]>([])
    var state = familyState()
    state.activeFamilySessionIDs = ["ses_child"]
    state.jobs = [
      "j1": job("j1", .image, session: "ses_grand"),
      "j2": job("j2", .subagent, session: "ses_root", child: "ses_child"),
      "cm_root": job("cm_root", .codemode),
    ]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(LockIsolated([]))
      $0.openCodeClient.interrupt = { _, id in
        calls.withValue { $0.append("interrupt \(id)") }
        return true
      }
      $0.openCodeClient.cancelJob = { _, id in calls.withValue { $0.append("cancel \(id)") } }
    }

    await store.send(.stopSubagentTapped("ses_child")) { $0.stoppingIDs = ["ses_child"] }
    await store.receive(.stopFinished(id: "ses_child", failure: nil)) { $0.stoppingIDs = [] }
    #expect(calls.value.sorted() == ["cancel j1", "cancel j2", "interrupt ses_child"])
  }

  @Test func aFailedStopSaysSo() async {
    let haptics = LockIsolated<[String]>([])
    var state = familyState()
    state.jobs = ["cm_1": job("cm_1", .codemode)]
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(haptics)
      $0.uuid = .incrementing
      $0.openCodeClient.cancelJob = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "offline") }
    }
    // `items` mints a new revision on every change.
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.stopScriptTapped("cm_1")) { $0.stoppingIDs = ["cm_1"] }
    await store.receive(.stopFinished(id: "cm_1", failure: "Couldn’t stop script")) { $0.stoppingIDs = [] }
    #expect(store.state.items.last == .info(id: "info-00000000-0000-0000-0000-000000000000", text: "Couldn’t stop script"))
    #expect(haptics.value == ["cancel", "error"])
  }

  // MARK: The list racing its events

  @Test func aJobStartedDuringTheReadSurvivesItsOlderList() async {
    let started = job("cm_new", .codemode)
    let store = TestStore(initialState: familyState()) { SessionFeature() }

    await store.send(.jobUpdated(started)) {
      $0.jobs = ["cm_new": started]
      $0.jobChangesDuringRefresh = ["cm_new": started]
    }
    await store.send(.jobsResponse(sessionID: root.id, .success([]))) {
      $0.jobChangesDuringRefresh = [:]
    }
    #expect(store.state.jobs == ["cm_new": started])
  }

  @Test func aJobEndedDuringTheReadStaysGoneThoughItsListHasIt() async {
    let running = job("cm_old", .codemode)
    let ended = job("cm_old", .codemode, running: false)
    let store = TestStore(initialState: familyState()) { SessionFeature() }

    await store.send(.jobUpdated(ended)) {
      $0.jobChangesDuringRefresh = ["cm_old": OpenCodeJob?.none]
    }
    await store.send(.jobsResponse(sessionID: root.id, .success([running, job("j_done", .image, running: false)]))) {
      $0.jobChangesDuringRefresh = [:]
    }
    #expect(store.state.jobs.isEmpty)
  }

  // MARK: Reconnects

  /// The server's open stream with its reconnect's transcript read already out,
  /// so `eventStreamConnected` re-lists only shells and jobs.
  private func reconnecting() -> SessionFeature.State {
    var state = familyState()
    state.hasRenderedFirstContentFrame = true
    state.streamIsHealthy = true
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .reconnect)
    return state
  }

  @Test func aSettleMissedWhileTheStreamWasDownIsGoneAfterTheReconnect() async {
    var state = reconnecting()
    state.jobs = ["cm_1": job("cm_1", .codemode)]
    #expect(state.backgroundScripts.map(\.id) == ["cm_1"])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.runningShells = { _, _ in [] }
      // The script ended while the stream was down: the server no longer lists it.
      $0.openCodeClient.runningJobs = { _, _ in [] }
    }

    await store.send(.eventStreamConnected(server))
    await store.receive(.shellsResponse(sessionID: root.id, .success([])))
    await store.receive(.jobsResponse(sessionID: root.id, .success([]))) {
      $0.jobs = [:]
    }
    #expect(store.state.backgroundScripts.isEmpty)
    #expect(!store.state.hasBackgroundWork)
  }

  @Test func eventsDuringTheReconnectsListWinOverItsStaleResponse() async {
    var state = reconnecting()
    let running = job("cm_1", .codemode)
    state.jobs = ["cm_1": running]
    let listed = AsyncStream.makeStream(of: [OpenCodeJob].self)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.runningJobs = { _, _ in
        for await jobs in listed.stream { return jobs }
        return []
      }
    }

    await store.send(.eventStreamConnected(server))
    await store.receive(.shellsResponse(sessionID: root.id, .success([])))
    // While the list is out, the script settles and another starts.
    let started = job("cm_2", .codemode, started: 2)
    await store.send(.jobUpdated(job("cm_1", .codemode, running: false))) {
      $0.jobs = [:]
      $0.jobChangesDuringRefresh = ["cm_1": OpenCodeJob?.none]
    }
    await store.send(.jobUpdated(started)) {
      $0.jobs = ["cm_2": started]
      $0.jobChangesDuringRefresh = ["cm_1": OpenCodeJob?.none, "cm_2": started]
    }
    // The list was read before either: it still has the script and not the new one.
    listed.continuation.yield([running])
    listed.continuation.finish()
    await store.receive(.jobsResponse(sessionID: root.id, .success([running]))) {
      $0.jobChangesDuringRefresh = [:]
    }
    #expect(store.state.backgroundScripts.map(\.id) == ["cm_2"])
  }

  @Test func jobsOutsideTheTreeOrForAnotherSessionAreIgnored() async {
    let store = TestStore(initialState: familyState()) { SessionFeature() }
    await store.send(.jobUpdated(job("j_other", .codemode, session: "ses_elsewhere")))
    await store.send(.jobsResponse(sessionID: "ses_stale", .success([job("cm_1", .codemode)])))
  }
}
