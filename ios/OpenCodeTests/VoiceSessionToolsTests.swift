import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

/// The delegator's session discovery tools: `list_sessions` with the drawer's
/// unread, waiting and running state, and `search_sessions`.
struct VoiceSessionToolsTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let earpiece = OpenCodeSession(id: "ses_ear", title: "Fix the earpiece routing", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: Date(timeIntervalSince1970: 400))
  private let upload = OpenCodeSession(id: "ses_upload", title: "Upload retries", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: Date(timeIntervalSince1970: 300))
  private let docs = OpenCodeSession(id: "ses_docs", title: "Docs refresh", projectID: "web", directory: "/Users/kit/website", updatedAt: Date(timeIntervalSince1970: 200))
  private let math = OpenCodeSession(id: "ses_math", title: "Math bug", projectID: "math", directory: "/Users/kit/math", updatedAt: Date(timeIntervalSince1970: 100))

  private var sessions: [OpenCodeSession] { [earpiece, upload, docs, math] }

  /// Earpiece and upload run; upload waits on a permission; docs is
  /// unread; math and earpiece are pinned, math first. Only the iOS folder
  /// is in Home's attention set.
  private func board(attentionKnown: Bool = true, isLive: Bool = true, directories: Set<String> = ["/Users/kit/opencode-ios"]) -> VoiceSessionBoard {
    VoiceSessionBoard(
      serverID: server.persistenceID,
      sessions: sessions,
      busyIDs: [earpiece.id, upload.id],
      attentionIDs: [upload.id],
      unreadIDs: [docs.id],
      pinnedIDs: [math.id, earpiece.id],
      attentionDirectories: directories,
      isLive: isLive,
      attentionKnown: attentionKnown
    )
  }

  /// Counts every read, so tests can prove the tools never fan
  /// location-scoped reads out over the session history.
  nonisolated private final class Reads: @unchecked Sendable {
    let counts = LockIsolated<[String: Int]>([:])
    func hit(_ name: String) { counts.withValue { $0[name, default: 0] += 1 } }
    subscript(_ name: String) -> Int { counts.value[name] ?? 0 }
    var locationScoped: Int { self["homeAttention"] + self["familyPendingRequests"] + self["runningShells"] + self["modelCatalog"] }
  }

  private func client(_ reads: Reads, active: Set<String> = ["ses_ear", "ses_upload"], search: @escaping @Sendable (String) throws(OpenCodeClientError) -> [OpenCodeSession] = { _ in [] }) -> OpenCodeClient {
    var client = OpenCodeClient.testValue
    let sessions = sessions
    client.homeSnapshot = { _ in
      reads.hit("homeSnapshot")
      return OpenCodeHomeSnapshot(projects: [], sessions: sessions, activeSessionIDs: active)
    }
    client.searchSessions = { _, query, _ throws(OpenCodeClientError) in
      reads.hit("searchSessions")
      reads.counts.withValue { $0["search:" + query, default: 0] += 1 }
      return try search(query)
    }
    client.homeAttention = { _, _, _ in reads.hit("homeAttention"); return [] }
    client.familyPendingRequests = { _, _, _ in reads.hit("familyPendingRequests"); return OpenCodePendingRequests(permissions: [], forms: []) }
    client.runningShells = { _, _ in reads.hit("runningShells"); return [] }
    client.modelCatalog = { _, _ throws(OpenCodeClientError) in reads.hit("modelCatalog"); throw OpenCodeClientError(message: "unused") }
    client.getSession = { _, id throws(OpenCodeClientError) in reads.hit("getSession"); throw OpenCodeClientError(message: "unused \(id)") }
    client.transcript = { _, _, _ in reads.hit("transcript"); return [] }
    client.isSessionActive = { _, _ in reads.hit("isSessionActive"); return false }
    return client
  }

  private func workspace(
    _ client: OpenCodeClient,
    board: VoiceSessionBoard?,
    viewing: OpenCodeSession? = nil,
    viewingNeedsInput: Bool = false,
    pinnedOrder: [String] = []
  ) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server,
        viewing: viewing,
        draftDirectory: "/Users/kit/opencode-ios",
        draftModel: nil,
        transcriptDelta: [],
        explained: [],
        pinned: Set(pinnedOrder),
        pinnedOrder: pinnedOrder,
        board: { board },
        viewingNeedsInput: viewingNeedsInput
      ),
      effects: .init(open: { _ in }, explained: { _ in }, note: { _ in })
    )
  }

  private func rows(_ workspace: VoiceDelegatorWorkspace, _ name: String, _ arguments: String = "{}") async throws -> [[String: Any]] {
    let output = await workspace.run(.init(callID: "c", name: name, arguments: arguments))
    return try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]], "\(output)")
  }

  private func row(_ rows: [[String: Any]], _ id: String) throws -> [String: Any] {
    try #require(rows.first { $0["id"] as? String == id })
  }

  // MARK: Schemas

  @Test func schemasAddFiltersAndSearchWithoutDroppingAnyTool() throws {
    let tools = VoiceDelegator.tools
    let names = tools.compactMap { $0["name"] as? String }
    for name in [
      "list_sessions", "pin_session", "unpin_session", "new_session_draft", "list_projects", "open_session",
      "read_session", "send_message", "send_call_log", "list_queued", "steer_queued", "cancel_queued",
      "list_requests", "reply_permission", "answer_question", "dismiss_question", "end_call",
      "create_session", "wait_for_session", "interrupt_session", "search_sessions", "list_servers",
    ] {
      #expect(names.contains(name), "\(name)")
    }
    let list = try #require(tools.first { $0["name"] as? String == "list_sessions" })
    let listProperties = try #require((list["parameters"] as? [String: Any])?["properties"] as? [String: Any])
    #expect(listProperties["limit"] != nil)
    #expect(listProperties["pinned_only"] != nil)
    let filter = try #require(listProperties["filter"] as? [String: Any])
    #expect(filter["enum"] as? [String] == ["pinned", "unread", "needs_input", "running"])
    let description = try #require(list["description"] as? String)
    for field in ["working", "unread", "needs_input", "pinned_order", "on_screen", "unknown"] {
      #expect(description.contains(field), "\(field)")
    }

    let search = try #require(tools.first { $0["name"] as? String == "search_sessions" })
    let searchParameters = try #require(search["parameters"] as? [String: Any])
    #expect(searchParameters["required"] as? [String] == ["query"])
    #expect((searchParameters["properties"] as? [String: Any])?.keys.sorted() == ["limit", "query", "server_id"])
    #expect(VoiceDelegator.instructions.contains("search_sessions"))
    #expect(VoiceDelegator.instructions.contains("list_sessions with that filter"))
  }

  // MARK: list_sessions

  @Test func listSessionsMapsUnreadNeedsInputRunningAndPins() async throws {
    let reads = Reads()
    let rows = try await rows(workspace(client(reads), board: board(), viewing: docs), "list_sessions")
    #expect(rows.map { $0["id"] as? String } == [earpiece.id, upload.id, docs.id, math.id])

    let ear = try row(rows, earpiece.id)
    #expect(ear["working"] as? Bool == true)
    #expect(ear["needs_input"] as? Bool == false)
    #expect(ear["unread"] as? Bool == false)
    #expect(ear["pinned"] as? Bool == true)
    #expect(ear["pinned_order"] as? Int == 2)
    #expect(ear["project"] as? String == "opencode-ios")

    let waiting = try row(rows, upload.id)
    #expect(waiting["working"] as? Bool == true)
    #expect(waiting["needs_input"] as? Bool == true)
    #expect(waiting["pinned"] as? Bool == false)
    #expect(waiting["pinned_order"] == nil)

    let unread = try row(rows, docs.id)
    #expect(unread["unread"] as? Bool == true)
    #expect(unread["needs_input"] as? Bool == false)
    #expect(unread["working"] as? Bool == false)
    #expect(unread["on_screen"] as? Bool == true)

    #expect(try row(rows, math.id)["pinned_order"] as? Int == 1)
    // One session list, no location-scoped reads.
    #expect(reads["homeSnapshot"] == 1)
    #expect(reads.locationScoped == 0)
    #expect(reads["getSession"] == 0 && reads["transcript"] == 0 && reads["isSessionActive"] == 0)
  }

  @Test func listSessionsFilters() async throws {
    let reads = Reads()
    let tools = workspace(client(reads), board: board(directories: []))
    let pinned = try await rows(tools, "list_sessions", #"{"filter":"pinned"}"#)
    #expect(pinned.map { $0["id"] as? String } == [math.id, earpiece.id])
    let pinnedOnly = try await rows(tools, "list_sessions", #"{"pinned_only":true}"#)
    #expect(pinnedOnly.map { $0["id"] as? String } == [math.id, earpiece.id])
    let unread = try await rows(tools, "list_sessions", #"{"filter":"unread"}"#)
    #expect(unread.map { $0["id"] as? String } == [docs.id])
    let running = try await rows(tools, "list_sessions", #"{"filter":"running"}"#)
    #expect(running.map { $0["id"] as? String } == [earpiece.id, upload.id])
    // The iOS folder is outside Home's attention set here: the waiting
    // session leads, and the other running one can't be ruled out.
    let waiting = try await rows(tools, "list_sessions", #"{"filter":"needs_input"}"#)
    #expect(waiting.map { $0["id"] as? String } == [upload.id, earpiece.id])
    #expect(waiting.map { "\($0["needs_input"]!)" } == ["1", "unknown"])
    let limited = try await rows(tools, "list_sessions", #"{"limit":2}"#)
    #expect(limited.count == 2)
    let unknownFilter = await tools.run(.init(callID: "c", name: "list_sessions", arguments: #"{"filter":"muted"}"#))
    #expect(unknownFilter.contains("error"))
    #expect(reads.locationScoped == 0)
  }

  @Test func aFailedRequestSnapshotIsUnknownNotNone() async throws {
    let reads = Reads()
    let rows = try await rows(workspace(client(reads), board: board(attentionKnown: false)), "list_sessions")
    // Home still shows the waiting session it already knew about.
    #expect(try row(rows, upload.id)["needs_input"] as? Bool == true)
    // The other running session might be waiting too.
    #expect(try row(rows, earpiece.id)["needs_input"] as? String == "unknown")
    // A session blocked on a request is running, so idle ones have none.
    #expect(try row(rows, docs.id)["needs_input"] as? Bool == false)
    #expect(reads.locationScoped == 0)
  }

  @Test func withoutTheDrawerStatusIsUnknownRatherThanGuessed() async throws {
    let reads = Reads()
    let disconnected = try await rows(workspace(client(reads), board: board(isLive: false)), "list_sessions")
    #expect(try row(disconnected, upload.id)["needs_input"] as? String == "unknown")
    #expect(try row(disconnected, docs.id)["unread"] as? String == "unknown")

    var seen = docs
    seen.idleMilliseconds = 5_000
    seen.viewedMilliseconds = 1_000
    var tools = workspace(client(reads), board: nil, viewing: earpiece, viewingNeedsInput: true, pinnedOrder: [math.id])
    var listed = try await rows(tools, "list_sessions")
    #expect(try row(listed, earpiece.id)["needs_input"] as? Bool == true)
    #expect(try row(listed, upload.id)["needs_input"] as? String == "unknown")
    #expect(try row(listed, docs.id)["needs_input"] as? Bool == false)
    #expect(try row(listed, docs.id)["unread"] as? String == "unknown")
    #expect(try row(listed, math.id)["pinned_order"] as? Int == 1)

    // Outside the drawer's list, the server's own read state answers.
    var snapshotClient = client(reads)
    let seenSession = seen
    snapshotClient.homeSnapshot = { _ in OpenCodeHomeSnapshot(projects: [], sessions: [seenSession], activeSessionIDs: []) }
    tools = workspace(snapshotClient, board: nil)
    listed = try await rows(tools, "list_sessions")
    #expect(try row(listed, docs.id)["unread"] as? Bool == true)
    #expect(reads.locationScoped == 0)
  }

  @Test func pinsMadeDuringTheRequestShowBeforeTheDrawerCatchesUp() async throws {
    let reads = Reads()
    var pinning = client(reads)
    let docs = docs
    pinning.getSession = { _, _ in docs }
    let tools = VoiceDelegatorWorkspace(
      client: pinning,
      start: .init(server: server, viewing: nil, draftDirectory: "/", draftModel: nil, transcriptDelta: [], explained: [], board: { [board = board()] in board }),
      effects: .init(open: { _ in }, setPinned: { _, _ in }, explained: { _ in }, note: { _ in })
    )
    _ = await tools.run(.init(callID: "p", name: "pin_session", arguments: #"{"session_id":"ses_docs"}"#))
    let pinned = try await rows(tools, "list_sessions", #"{"filter":"pinned"}"#)
    #expect(pinned.map { $0["id"] as? String } == [math.id, earpiece.id, docs.id])
    #expect(try row(pinned, docs.id)["pinned_order"] as? Int == 3)
  }

  // MARK: search_sessions

  @Test func searchMatchesSpokenQueries() {
    let search = { (query: String) in VoiceSessionSearch(query) }
    #expect(search("Fix the earpiece routing").score(earpiece) == 100)
    #expect(search("earpiece").score(earpiece) != nil)
    // Word order, filler words, prefixes, and a project name.
    #expect(search("the routing earpiece session").score(earpiece) != nil)
    #expect(search("rout ear").score(earpiece) != nil)
    #expect(search("opencode ios upload").score(upload) != nil)
    // Run-together and misheard words.
    #expect(search("docs refresh").score(docs) == 100)
    #expect(search("docsrefresh").score(docs) != nil)
    #expect(search("uplaod retries").score(upload) != nil)
    #expect(search("Math-bug!").score(math) == 100)
    #expect(search("ÉARPIECE").score(earpiece) != nil)
    // Unrelated words don't match.
    #expect(search("database migration").score(earpiece) == nil)
    #expect(search("the").score(math) == nil)
    // An exact title ranks above a partial one.
    #expect(search("upload retries").score(upload)! > search("upload").score(upload)!)
  }

  @Test func searchSessionsMergesServerAndDrawerMatchesWithStatus() async throws {
    let reads = Reads()
    let older = OpenCodeSession(id: "ses_old", title: "Earpiece audio route (old)", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: Date(timeIntervalSince1970: 1))
    let tools = workspace(client(reads) { query in query == "earpiece" ? [older] : [] }, board: board())
    let rows = try await rows(tools, "search_sessions", #"{"query":"the earpiece session"}"#)
    #expect(rows.map { $0["id"] as? String } == [earpiece.id, older.id])
    let ear = try row(rows, earpiece.id)
    #expect(ear["working"] as? Bool == true)
    #expect(ear["needs_input"] as? Bool == false)
    #expect(ear["pinned_order"] as? Int == 2)
    #expect(ear["unread"] as? Bool == false)
    // Outside the drawer: not running, so not waiting; read state unknown.
    let old = try row(rows, older.id)
    #expect(old["working"] as? Bool == false)
    #expect(old["needs_input"] as? Bool == false)
    #expect(old["unread"] as? String == "unknown")
    // The phrase first, then its most specific word; the drawer's list
    // instead of another snapshot; nothing location-scoped.
    #expect(reads["search:the earpiece session"] == 1)
    #expect(reads["search:earpiece"] == 1)
    #expect(reads["searchSessions"] == 2)
    #expect(reads["homeSnapshot"] == 0)
    #expect(reads.locationScoped == 0)
  }

  @Test func searchFallsBackToRecentSessionsWhenTheServerFails() async throws {
    let reads = Reads()
    let tools = workspace(client(reads) { _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "offline") }, board: nil)
    let rows = try await rows(tools, "search_sessions", #"{"query":"math"}"#)
    #expect(rows.map { $0["id"] as? String } == [math.id])
    #expect(reads["homeSnapshot"] == 1)
    let none = await tools.run(.init(callID: "c", name: "search_sessions", arguments: #"{"query":"kubernetes"}"#))
    #expect(none.contains("Couldn’t search sessions"))
    let missing = await tools.run(.init(callID: "c", name: "search_sessions", arguments: "{}"))
    #expect(missing.contains("Missing query"))
    #expect(reads.locationScoped == 0)
  }

  // MARK: Home's board

  @Test func homePublishesTheDrawerStateOnlyDuringACall() async throws {
    let waiting = OpenCodeSession(id: "ses_wait", title: "Waiting", projectID: "p", directory: "/Users/kit/project", updatedAt: Date(timeIntervalSince1970: 50))
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [waiting, math], activeSessionIDs: [waiting.id])
    )
    home.$pinnedSessionKeys.withLock { $0 = [home.sessionKey(math.id)] }
    defer { home.$pinnedSessionKeys.withLock { $0 = [] } }
    #expect(home.voiceSessionBoard == nil)
    home.sessionDetail = home.makeDetail(for: waiting, cachedItems: [])
    #expect(home.voiceSessionBoard == nil)
    var voice = VoiceFeature.State(server: server, session: waiting)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let board = try #require(home.voiceSessionBoard)
    #expect(board.busyIDs == [waiting.id])
    #expect(board.pinnedIDs == [math.id])
    #expect(board.attentionDirectories.contains(waiting.directory))

    let client = VoiceSessionBoardClient.inMemory()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.voiceSessionBoard = client
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.attentionRefreshed([waiting.id]))
    let published = try #require(client.current(server.persistenceID))
    #expect(published.attentionIDs == [waiting.id])
    #expect(published.needsInput(waiting, running: true) == .yes)
    // Until Home's own attention read succeeds, other running sessions are unknown.
    var other = waiting
    other.id = "ses_other"
    #expect(published.needsInput(other, running: true) == .unknown)
    client.attentionRead(server.persistenceID, true)
    #expect(client.current(server.persistenceID)?.needsInput(other, running: true) == .no)
    client.attentionRead(server.persistenceID, false)
    #expect(client.current(server.persistenceID)?.needsInput(other, running: true) == .unknown)
    #expect(client.current("another server") == nil)
    await store.skipInFlightEffects()
  }

  /// The board is built only when what it's built from changes (it's
  /// built once per publish): the voice agent's caption deltas, 20–30 a
  /// second while it speaks, never rebuild the drawer's status.
  @Test func captionDeltasNeverRebuildTheBoard() async throws {
    let waiting = OpenCodeSession(id: "ses_wait", title: "Waiting", projectID: "p", directory: "/Users/kit/project", updatedAt: Date(timeIntervalSince1970: 50))
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [waiting, math, docs], activeSessionIDs: [waiting.id])
    )
    home.sessionDetail = home.makeDetail(for: waiting, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: waiting)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let published = LockIsolated<[VoiceSessionBoard?]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.voiceSessionBoard.publish = { board in published.withValue { $0.append(board) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    for index in 0..<200 {
      await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.assistantDelta(itemID: "a1", delta: "word\(index) ")))))))
    }
    #expect(published.value.isEmpty, "No delta changed what the board is built from")

    // What it is built from still rebuilds it, once each.
    await store.send(.attentionRefreshed([waiting.id]))
    #expect(published.value.count == 1)
    #expect(published.value.last??.attentionIDs == [waiting.id])
    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.assistantDelta(itemID: "a1", delta: "more")))))))
    #expect(published.value.count == 1)
    await store.send(.attentionRefreshed([]))
    #expect(published.value.count == 2)
    #expect(published.value.last??.attentionIDs == [])
    await store.skipInFlightEffects()
  }

  // MARK: Other servers

  /// A second saved server with its own credentials, whose only session is running.
  private let studio = OpenCodeServer(url: "https://studio.tailnet.ts.net:4096", username: "opencode", password: "studio-secret", name: "Studio")
  private let render = OpenCodeSession(id: "ses_render", title: "Render farm", projectID: "farm", directory: "/srv/farm", updatedAt: Date(timeIntervalSince1970: 500))

  /// Every server a read went to (by URL) and the password it carried.
  private func multiServerClient(_ seen: LockIsolated<[String]>) -> OpenCodeClient {
    var client = OpenCodeClient.testValue
    let (home, studio, local, render) = (server, studio, sessions, render)
    client.homeSnapshot = { requested in
      seen.withValue { $0.append("homeSnapshot \(requested.url) \(requested.password)") }
      return requested.url == studio.url
        ? OpenCodeHomeSnapshot(projects: [OpenCodeProject(id: "farm", name: "farm", directory: "/srv/farm")], sessions: [render], activeSessionIDs: [render.id])
        : OpenCodeHomeSnapshot(projects: [], sessions: local, activeSessionIDs: [])
    }
    client.getSession = { requested, id throws(OpenCodeClientError) in
      seen.withValue { $0.append("getSession \(requested.url) \(id)") }
      guard requested.url == studio.url, id == render.id else { throw OpenCodeClientError(message: "Not found on \(requested.url == home.url ? "home" : "studio")") }
      return render
    }
    client.isSessionActive = { requested, _ in requested.url == studio.url }
    client.transcript = { requested, _, _ in
      seen.withValue { $0.append("transcript \(requested.url)") }
      return []
    }
    return client
  }

  private func multiServerWorkspace(_ client: OpenCodeClient, viewing: OpenCodeSession? = nil) -> VoiceDelegatorWorkspace {
    VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server,
        viewing: viewing,
        draftDirectory: "/Users/kit/opencode-ios",
        draftModel: nil,
        transcriptDelta: [],
        explained: [],
        servers: [studio, server],
        pinnedSessionKeys: ["\(studio.persistenceID)|\(render.id)", "\(server.persistenceID)|\(math.id)"]
      ),
      effects: .init(open: { _ in Issue.record("Reading another server never moves the screen") }, explained: { _ in }, note: { _ in })
    )
  }

  private func object(_ workspace: VoiceDelegatorWorkspace, _ name: String, _ arguments: String) async throws -> [String: Any] {
    let output = await workspace.run(.init(callID: "c", name: name, arguments: arguments))
    return try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
  }

  @Test func listServersNamesEachSavedServerOnceWithoutItsAddressOrCredentials() async throws {
    let workspace = multiServerWorkspace(multiServerClient(LockIsolated([])))
    let output = await workspace.run(.init(callID: "c", name: "list_servers", arguments: "{}"))
    let listed = try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [[String: Any]])
    #expect(listed.map { $0["name"] as? String } == [server.friendlyName, "Studio"])
    #expect(listed.map { $0["current"] as? Bool } == [true, false])
    #expect(Set(listed.compactMap { $0["server_id"] as? String }).count == 2)
    #expect(!output.contains("tailnet") && !output.contains("studio-secret") && !output.contains("localhost"))
  }

  @Test func anotherServersSessionsAreListedWithItsOwnCredentialsAndNamed() async throws {
    let seen = LockIsolated<[String]>([])
    let workspace = multiServerWorkspace(multiServerClient(seen))
    let rows = try await rows(workspace, "list_sessions", #"{"server_id":"Studio","filter":"pinned"}"#)
    let remote = try row(rows, render.id)
    #expect(rows.count == 1)
    #expect(remote["server"] as? String == "Studio")
    #expect(remote["server_id"] as? String == VoiceDelegatorWorkspace.serverID(studio))
    #expect(remote["working"] as? Bool == true)
    #expect(remote["on_screen"] as? Bool == false)
    #expect(seen.value == ["homeSnapshot \(studio.url) studio-secret"])
  }

  @Test func aSessionOnAnotherServerIsReadThereByItsServerID() async throws {
    let seen = LockIsolated<[String]>([])
    let workspace = multiServerWorkspace(multiServerClient(seen), viewing: docs)
    let id = VoiceDelegatorWorkspace.serverID(studio)
    let read = try await object(workspace, "read_session", #"{"server_id":"\#(id)","session_id":"ses_render"}"#)
    #expect(read["title"] as? String == "Render farm")
    #expect(read["working"] as? Bool == true)
    #expect(read["server"] as? String == "Studio")
    #expect(seen.value == ["getSession \(studio.url) ses_render", "transcript \(studio.url)"])
  }

  @Test func withoutAServerIDToolsStayOnThisCallsServer() async throws {
    let seen = LockIsolated<[String]>([])
    let workspace = multiServerWorkspace(multiServerClient(seen))
    let rows = try await rows(workspace, "list_sessions")
    #expect(rows.map { $0["id"] as? String } == sessions.map(\.id))
    #expect(rows.allSatisfy { $0["server"] == nil })
    #expect(seen.value == ["homeSnapshot \(server.url) "])
  }

  @Test func actingOnAnotherServerIsRefusedBeforeAnyRequest() async throws {
    let seen = LockIsolated<[String]>([])
    let workspace = multiServerWorkspace(multiServerClient(seen), viewing: docs)
    let refused = try await object(workspace, "send_message", #"{"server_id":"Studio","session_id":"ses_render","text":"stop"}"#)
    #expect((refused["error"] as? String)?.contains("Studio open in the app") == true)
    #expect(seen.value.isEmpty)
  }

  @Test func anUnknownServerIsRefusedRatherThanGuessed() async throws {
    let seen = LockIsolated<[String]>([])
    let workspace = multiServerWorkspace(multiServerClient(seen))
    let refused = try await object(workspace, "read_session", #"{"server_id":"https://evil.example","session_id":"ses_render"}"#)
    #expect((refused["error"] as? String)?.contains("list_servers") == true)
    #expect(seen.value.isEmpty)
  }

}

/// The delegator's model tools: `list_models` and `switch_model`, for the
/// session on screen, another session, and a draft.
struct VoiceModelToolsTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let fable = OpenCodeSession(
    id: "ses_fable", title: "Fable refactor", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: .distantPast,
    model: OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "high")
  )
  private let docs = OpenCodeSession(id: "ses_docs", title: "Docs refresh", projectID: "web", directory: "/Users/kit/website", updatedAt: .distantPast)

  private let catalog = OpenCodeModelCatalog(models: [
    OpenCodeModel(modelID: "gpt-5.4", providerID: "openai", name: "GPT-5.4", variants: ["low", "high"]),
    OpenCodeModel(modelID: "gpt-5.5", providerID: "openai", name: "GPT-5.5", variants: ["high", "low", "xhigh"]),
    OpenCodeModel(modelID: "claude-opus-4-6", providerID: "anthropic", name: "Claude Opus 4.6", variants: ["max"]),
    OpenCodeModel(modelID: "claude-sonnet-4-6", providerID: "anthropic", name: "Claude Sonnet 4.6"),
  ], defaultModel: nil)

  nonisolated private final class Calls: @unchecked Sendable {
    let switched = LockIsolated<[String]>([])
    let screen = LockIsolated<[String]>([])
    let applied = LockIsolated<[String]>([])
    let notes = LockIsolated<[String]>([])
    let prompts = LockIsolated<[String]>([])
  }

  private func workspace(
    _ calls: Calls,
    viewing: OpenCodeSession?,
    draftModel: OpenCodeModelRef? = nil,
    viewingModel: OpenCodeModelRef? = nil,
    favorites: Set<String> = [],
    defaultModel: OpenCodeModel? = nil,
    levels: [String: String] = [:],
    recents: [String] = [],
    homeSessions: [OpenCodeSession] = []
  ) -> VoiceDelegatorWorkspace {
    var client = OpenCodeClient.testValue
    let catalog = OpenCodeModelCatalog(models: catalog.models, defaultModel: defaultModel)
    let sessions = [fable, docs]
    client.modelCatalog = { _, _ in catalog }
    client.getSession = { _, id throws(OpenCodeClientError) in
      guard let session = sessions.first(where: { $0.id == id }) else { throw OpenCodeClientError(message: "No session \(id)") }
      return session
    }
    client.switchModel = { _, id, ref in
      calls.switched.withValue { $0.append("\(id) \(ref.providerID)/\(ref.id) \(ref.variant ?? "-")") }
    }
    client.createSession = { _, directory, _ in
      OpenCodeSession(id: "ses_new", title: "New", projectID: "p", directory: directory, updatedAt: .distantPast)
    }
    client.moveToBackground = { _, _ in }
    client.setPendingInputDelivery = { _, _, _, _ in }
    // Every steer reads its target's requests first: none here.
    client.familyPendingRequests = { _, _, _ in OpenCodePendingRequests(permissions: [], forms: []) }
    client.sendDeliveredPrompt = { _, id, _, _ in
      calls.prompts.withValue { $0.append(id) }
      calls.switched.withValue { $0.append("prompt \(id)") }
      return "msg_\(calls.prompts.value.count)"
    }
    return VoiceDelegatorWorkspace(
      client: client,
      start: .init(
        server: server,
        // The call names the session on screen without its model.
        viewing: viewing.map { OpenCodeSession(id: $0.id, title: $0.title, projectID: "", directory: $0.directory, updatedAt: .distantPast) },
        draftDirectory: "/Users/kit/opencode-ios",
        draftModel: draftModel,
        viewingModel: viewingModel,
        transcriptDelta: [],
        explained: [],
        board: { [server] in
          homeSessions.isEmpty ? nil : VoiceSessionBoard(
            serverID: server.persistenceID, sessions: homeSessions, busyIDs: [], attentionIDs: [], unreadIDs: [],
            pinnedIDs: [], attentionDirectories: [], isLive: true
          )
        },
        favoriteModelIDs: favorites,
        modelVariants: levels,
        recentModelIDs: recents
      ),
      effects: .init(
        open: { _ in },
        switchedModel: { id, ref in calls.screen.withValue { $0.append("\(id ?? "draft") \(ref.providerID)/\(ref.id) \(ref.variant ?? "-")") } },
        appliedPick: { id, ref in calls.applied.withValue { $0.append("\(id) \(ref.providerID)/\(ref.id) \(ref.variant ?? "-")") } },
        explained: { _ in },
        note: { note in calls.notes.withValue { $0.append(note) } }
      )
    )
  }

  private func object(_ workspace: VoiceDelegatorWorkspace, _ name: String, _ arguments: String = "{}") async throws -> [String: Any] {
    let output = await workspace.run(.init(callID: "c", name: name, arguments: arguments))
    return try #require((try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any], "\(output)")
  }

  @Test func schemasOfferModelTools() throws {
    let tools = VoiceDelegator.tools
    let list = try #require(tools.first { $0["name"] as? String == "list_models" })
    let listParameters = try #require(list["parameters"] as? [String: Any])
    #expect((listParameters["properties"] as? [String: Any])?.keys.sorted() == ["limit", "query", "session_id"])
    let switchModel = try #require(tools.first { $0["name"] as? String == "switch_model" })
    let switchParameters = try #require(switchModel["parameters"] as? [String: Any])
    #expect(switchParameters["required"] as? [String] == ["model"])
    #expect((switchParameters["properties"] as? [String: Any])?.keys.sorted() == ["model", "session_id", "variant"])
    #expect(VoiceDelegator.instructions.contains("list_models"))
    #expect(VoiceDelegator.instructions.contains("switch_model"))
  }

  @Test func spokenQueriesFindTheirModel() {
    let models = catalog.models
    #expect(VoiceDelegatorWorkspace.matching(models, "gpt 5.5").first?.id == "openai/gpt-5.5")
    #expect(VoiceDelegatorWorkspace.matching(models, "GPT-5.5").first?.id == "openai/gpt-5.5")
    #expect(VoiceDelegatorWorkspace.matching(models, "opus").map(\.id) == ["anthropic/claude-opus-4-6"])
    #expect(VoiceDelegatorWorkspace.matching(models, "anthropic sonnet").first?.id == "anthropic/claude-sonnet-4-6")
    #expect(VoiceDelegatorWorkspace.matching(models, "gemini").isEmpty)
    #expect(VoiceDelegatorWorkspace.matching(models, "  ").count == models.count)
  }

  @Test func listModelsMarksTheCurrentModelAndListsFavoritesFirst() async throws {
    let calls = Calls()
    let listed = try await object(workspace(calls, viewing: fable, favorites: ["anthropic/claude-opus-4-6"]), "list_models")
    #expect(listed["session"] as? String == "Fable refactor")
    let models = try #require(listed["models"] as? [[String: Any]])
    #expect(models.map { $0["id"] as? String } == ["anthropic/claude-opus-4-6", "openai/gpt-5.4", "openai/gpt-5.5", "anthropic/claude-sonnet-4-6"])
    #expect(models[0]["favorite"] as? Bool == true)
    // The current model is read from the server, not the call's bare session.
    #expect(models[1]["current"] as? Bool == true)
    #expect(models[1]["current_variant"] as? String == "high")
    #expect(models[2]["current"] as? Bool == false)
    #expect(models[2]["variants"] as? [String] == ["low", "high", "xhigh"])

    let found = try await object(workspace(calls, viewing: fable), "list_models", #"{"query":"opus","limit":5}"#)
    #expect((found["models"] as? [[String: Any]])?.map { $0["id"] as? String } == ["anthropic/claude-opus-4-6"])
    #expect(found["matches"] as? Int == 1)
  }

  @Test func switchModelChangesTheViewedSessionAndKeepsItsVariant() async throws {
    let calls = Calls()
    let tools = workspace(calls, viewing: fable)
    let result = try await object(tools, "switch_model", #"{"model":"openai/gpt-5.5"}"#)
    #expect(result["switched_to"] as? String == "GPT-5.5")
    #expect(result["variant"] as? String == "high")
    #expect(calls.switched.value == ["ses_fable openai/gpt-5.5 high"])
    #expect(calls.screen.value == ["ses_fable openai/gpt-5.5 high"])
    #expect(calls.notes.value == ["Switched “Fable refactor” to GPT-5.5 (High)."])

    // A variant the new model lacks falls back to its default; an asked-for one is checked.
    _ = try await object(tools, "switch_model", #"{"model":"anthropic/claude-opus-4-6"}"#)
    _ = try await object(tools, "switch_model", #"{"model":"anthropic/claude-opus-4-6","variant":"max","session_id":"ses_docs"}"#)
    #expect(calls.switched.value.suffix(2) == ["ses_fable anthropic/claude-opus-4-6 -", "ses_docs anthropic/claude-opus-4-6 max"])
  }

  /// The screen's waiting pick goes with the delegator's next prompt into
  /// that session, as a typed send's would, and only once.
  @Test func aPromptIntoTheViewedSessionAppliesTheScreensPick() async throws {
    let calls = Calls()
    let pick = OpenCodeModelRef(id: "gpt-5.5", providerID: "openai", variant: "xhigh")
    let tools = workspace(calls, viewing: fable, viewingModel: pick)
    let listed = try await object(tools, "list_models", #"{"query":"gpt-5.5"}"#)
    #expect((listed["models"] as? [[String: Any]])?.first?["current_variant"] as? String == "xhigh", "It reports the pick")

    // Another session's prompt leaves it waiting.
    _ = try await object(tools, "send_message", #"{"session_id":"ses_docs","text":"Update the docs"}"#)
    #expect(calls.switched.value == ["prompt ses_docs"])

    _ = try await object(tools, "send_message", #"{"text":"Fix it"}"#)
    _ = try await object(tools, "send_message", #"{"text":"And test it"}"#)
    #expect(calls.switched.value == ["prompt ses_docs", "ses_fable openai/gpt-5.5 xhigh", "prompt ses_fable", "prompt ses_fable"])
    #expect(calls.applied.value == ["ses_fable openai/gpt-5.5 xhigh"])

    // An explicit switch replaces a pick that hasn't gone yet.
    let replaced = Calls()
    let other = workspace(replaced, viewing: fable, viewingModel: pick)
    _ = try await object(other, "switch_model", #"{"model":"anthropic/claude-opus-4-6"}"#)
    _ = try await object(other, "send_message", #"{"text":"Fix it"}"#)
    #expect(replaced.switched.value == ["ses_fable anthropic/claude-opus-4-6 -", "prompt ses_fable"])
    #expect(replaced.applied.value.isEmpty)
  }

  /// A queued message mustn't switch the run it waits behind, as a typed
  /// queued send doesn't: the pick waits for a steer.
  @Test func aQueuedPromptLeavesTheScreensPickWaiting() async throws {
    let calls = Calls()
    let pick = OpenCodeModelRef(id: "gpt-5.5", providerID: "openai", variant: "xhigh")
    let tools = workspace(calls, viewing: fable, viewingModel: pick)
    _ = try await object(tools, "send_message", #"{"text":"After this, update the docs","delivery":"queue"}"#)
    #expect(calls.switched.value == ["prompt ses_fable"])
    #expect(calls.applied.value.isEmpty)
    _ = try await object(tools, "send_message", #"{"text":"Fix it"}"#)
    #expect(calls.switched.value == ["prompt ses_fable", "ses_fable openai/gpt-5.5 xhigh", "prompt ses_fable"])
    #expect(calls.applied.value == ["ses_fable openai/gpt-5.5 xhigh"])

    // Steering the queued message applies the pick first.
    let steered = Calls()
    let other = workspace(steered, viewing: fable, viewingModel: pick)
    _ = try await object(other, "send_message", #"{"text":"After this, update the docs","delivery":"queue"}"#)
    _ = try await object(other, "steer_queued", #"{"message_id":"msg_1"}"#)
    #expect(steered.switched.value == ["prompt ses_fable", "ses_fable openai/gpt-5.5 xhigh"])
    #expect(steered.applied.value == ["ses_fable openai/gpt-5.5 xhigh"])
  }

  @Test func switchModelRefusesUnknownModelsAndVariants() async throws {
    let calls = Calls()
    let tools = workspace(calls, viewing: fable)
    let unknown = try await object(tools, "switch_model", #"{"model":"opus"}"#)
    #expect((unknown["error"] as? String)?.contains("list_models") == true)
    let variant = try await object(tools, "switch_model", #"{"model":"openai/gpt-5.5","variant":"max"}"#)
    #expect(variant["error"] as? String == "GPT-5.5 has no max variant; it offers low, high, xhigh.")
    let none = try await object(tools, "switch_model", #"{"model":"anthropic/claude-sonnet-4-6","variant":"high"}"#)
    #expect(none["error"] as? String == "Claude Sonnet 4.6 has no variants; omit variant.")
    #expect(calls.switched.value.isEmpty)
    #expect(calls.screen.value.isEmpty)
  }

  @Test func onADraftTheModelWaitsForTheSessionItCreates() async throws {
    let calls = Calls()
    let tools = workspace(calls, viewing: nil, draftModel: OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "low"))
    let listed = try await object(tools, "list_models", #"{"query":"gpt"}"#)
    #expect(listed["session"] as? String == "new session draft")
    #expect((listed["models"] as? [[String: Any]])?.first?["current"] as? Bool == true)

    let result = try await object(tools, "switch_model", #"{"model":"openai/gpt-5.5"}"#)
    #expect(result["session"] as? String == "new session draft")
    #expect(calls.switched.value.isEmpty, "A draft has no session to switch yet")
    #expect(calls.screen.value == ["draft openai/gpt-5.5 low"])

    _ = try await object(tools, "create_session", #"{"directory":"/Users/kit/opencode-ios"}"#)
    #expect(calls.switched.value == ["ses_new openai/gpt-5.5 low"])
  }

  @Test func aSessionCreatedFromASessionStartsOnTheServersDefaultModel() async throws {
    // Not the viewed session's model (Fable's GPT-5.4 High): with nothing
    // picked and no Home list to go by, the server's default, at the level
    // last picked for it.
    let calls = Calls()
    let opus = catalog.models[2]
    let create = #"{"directory":"/Users/kit/website"}"#
    _ = try await object(workspace(calls, viewing: docs, defaultModel: opus, levels: [opus.id: "max"]), "create_session", create)
    #expect(calls.switched.value == ["ses_new anthropic/claude-opus-4-6 max"])

    // Nothing remembered for it: the model's own default level.
    _ = try await object(workspace(calls, viewing: docs, defaultModel: opus), "create_session", create)
    #expect(calls.switched.value.last == "ses_new anthropic/claude-opus-4-6 -")

    // A draft model left over from before the call moved to a session is not used.
    let gpt = OpenCodeModelRef(id: "gpt-5.5", providerID: "openai", variant: "xhigh")
    _ = try await object(workspace(calls, viewing: docs, draftModel: gpt, defaultModel: opus), "create_session", create)
    #expect(calls.switched.value.last == "ses_new anthropic/claude-opus-4-6 -")

    // A server that names no default picks the model itself.
    _ = try await object(workspace(calls, viewing: docs), "create_session", create)
    #expect(calls.switched.value.count == 3)

    // Nothing configured: the last model picked beats the server's newest.
    let sonnet = catalog.models[3]
    _ = try await object(workspace(calls, viewing: docs, defaultModel: opus, recents: [sonnet.id]), "create_session", create)
    #expect(calls.switched.value.last == "ses_new anthropic/claude-sonnet-4-6 -")

    // No pick on the phone: the last session's model beats the server's newest.
    let last = OpenCodeSession(
      id: "ses_last", title: "Last", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: .now,
      model: sonnet.ref
    )
    _ = try await object(workspace(calls, viewing: docs, defaultModel: opus, homeSessions: [last]), "create_session", create)
    #expect(calls.switched.value.last == "ses_new anthropic/claude-sonnet-4-6 -")
  }

  @Test func aDraftWhoseModelHasntLoadedStartsOnTheServersDefault() async throws {
    let calls = Calls()
    let opus = catalog.models[2]
    _ = try await object(workspace(calls, viewing: nil, defaultModel: opus, levels: [opus.id: "max"]), "create_session", #"{"directory":"/Users/kit/opencode-ios"}"#)
    #expect(calls.switched.value == ["ses_new anthropic/claude-opus-4-6 max"])
  }

  @Test func theScreenFollowsOnlyItsOwnSessionsSwitch() async {
    @Shared(.recentModelIDs) var recents
    defer { $recents.withLock { $0 = [] } }
    let session = OpenCodeSession(id: "ses_fable", title: "Fable refactor", projectID: "ios", directory: "/Users/kit/opencode-ios", updatedAt: .distantPast)
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    state.voice = voice
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let opus = OpenCodeModelRef(id: "claude-opus-4-6", providerID: "anthropic", variant: "max")
    await store.send(.voice(.presented(.delegatorSwitchedModel(sessionID: "ses_docs", opus))))
    #expect(store.state.currentModel == nil)
    await store.send(.voice(.presented(.delegatorSwitchedModel(sessionID: "ses_fable", opus))))
    await store.receive(\.voice.presented.delegate.modelSwitched)
    #expect(store.state.currentModel == opus)
    #expect(store.state.session?.model == opus, "A visit to a subagent and back keeps it")
    #expect(recents == ["anthropic/claude-opus-4-6"], "A switch asked for aloud is a pick a new session starts on")

    // On a draft, the call's first request creates its session with it.
    let project = OpenCodeProject(id: "p", name: "project", directory: "/project")
    var draft = SessionFeature.State(server: server, draftProject: project, projects: [project])
    var draftVoice = VoiceFeature.State(server: server, draftDirectory: "/project", model: nil)
    draftVoice.phase = .live
    draft.voice = draftVoice
    let draftStore = TestStore(initialState: draft) { SessionFeature() }
    draftStore.exhaustivity = .off(showSkippedAssertions: false)
    await draftStore.send(.voice(.presented(.delegatorSwitchedModel(sessionID: nil, opus))))
    await draftStore.receive(\.voice.presented.delegate.modelSwitched)
    #expect(draftStore.state.currentModel == opus)
    #expect(draftStore.state.voice?.pendingModel == opus)
  }

}
