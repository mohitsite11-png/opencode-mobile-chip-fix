import ComposableArchitecture
import Foundation
import UIKit

nonisolated struct OpenCodeClient: Sendable {
  var health: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> Void
  /// Redeems a one-time `opencode pair` link for a token-authenticated server,
  /// including the other addresses the server reports it listens on.
  var redeemPairing: @Sendable (_ link: OpenCodePairingLink) async throws(OpenCodeClientError) -> OpenCodeServer
  var homeSnapshot: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeHomeSnapshot
  /// Resolves `childID → parentID` links for active sessions after the Home
  /// snapshot publishes, bounded and deduplicated across in-flight callers.
  var activeSessionParents: @Sendable (
    _ server: OpenCodeServer,
    _ activeIDs: Set<String>,
    _ roots: [String]
  ) async throws(OpenCodeClientError) -> [String: String] = { _, _, _ in [:] }
  /// Root sessions with a pending request among `directories`. Each
  /// directory costs three location-scoped reads that boot that location on
  /// the server; callers pass a bounded hot set, never the whole history.
  var homeAttention: @Sendable (_ server: OpenCodeServer, _ roots: [OpenCodeSession], _ directories: [String]) async throws(OpenCodeClientError) -> Set<String>
  /// Root sessions whose title contains `query`, newest first
  /// (`GET /api/session?search=`). Not location-scoped.
  var searchSessions: @Sendable (_ server: OpenCodeServer, _ query: String, _ limit: Int) async throws(OpenCodeClientError) -> [OpenCodeSession] = { _, _, _ in [] }
  /// One page of root sessions for the drawer: a search's first page, or the
  /// page after a cursor (`GET /api/session`). Not location-scoped.
  var sessionPage: @Sendable (_ server: OpenCodeServer, _ request: OpenCodeSessionPageRequest, _ limit: Int) async throws(OpenCodeClientError) -> OpenCodeSessionPage = { _, _, _ in
    OpenCodeSessionPage(sessions: [], next: nil)
  }
  /// One page of archived root sessions, newest first, as desktop's Archived
  /// list (`GET /api/session?archived=true`): `.search("")` is the first
  /// page of them all. Not location-scoped.
  var archivedSessionPage: @Sendable (_ server: OpenCodeServer, _ request: OpenCodeSessionPageRequest, _ limit: Int) async throws(OpenCodeClientError) -> OpenCodeSessionPage = { _, _, _ in
    OpenCodeSessionPage(sessions: [], next: nil)
  }
  var transcript: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ limit: Int) async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem]
  /// One authoritative message projection. Durable stream boundaries use
  /// this instead of downloading the complete working transcript window.
  var message: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ messageID: String) async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem]
  /// `text` is what the user typed; `files` are uploaded path references the
  /// client folds into the model-visible text the way desktop does.
  var sendPrompt: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ text: String, _ attachments: [OpenCodeOutgoingAttachment], _ files: [OpenCodeFileReference], _ messageID: String, _ delivery: OpenCodeDelivery) async throws(OpenCodeClientError) -> Void
  var sendDeliveredPrompt: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ text: String, _ delivery: OpenCodeDelivery?) async throws(OpenCodeClientError) -> String
  /// The first completed assistant text after `afterMessageID`, or nil when
  /// the run produced none. Consecutive steers may share one assistant span.
  var assistantReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ afterMessageID: String) async throws(OpenCodeClientError) -> String?
  /// The reply of the run a prompt was steered into: past later voice
  /// delegations that joined it before any text, to the run's own text.
  var runReply: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ afterMessageID: String) async throws(OpenCodeClientError) -> String? = { _, _, _ in nil }
  /// Streams a local file into the server's temporary directory
  /// (`POST /api/experimental/fs/write`) and finishes with its absolute path.
  /// Cancelling the consuming task cancels the transfer.
  var uploadFile: @Sendable (_ server: OpenCodeServer, _ directory: String?, _ file: URL, _ name: String) -> AsyncThrowingStream<OpenCodeUploadEvent, any Error>
  var waitForIdle: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void
  var isSessionActive: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Bool = { _, _ in false }
  /// One page of a session's history as a voice watch reads a run, newest
  /// page first; `cursor` is the previous page's `next`.
  var runMessages: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ cursor: String?) async throws(OpenCodeClientError) -> OpenCodeRunMessagesPage = { _, _, _ in
    OpenCodeRunMessagesPage(messages: [], next: nil)
  }
  /// Stops the session's run and, like the web app and the TUI, resumes its
  /// pending steering messages in the next one (`resume=true`); queued ones
  /// stay parked. True when a run was going; false for the idle no-op.
  var interrupt: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Bool
  /// `id`, when given, names the session: creating it again returns the
  /// same one, so a retry after a lost response can't make a second.
  var createSession: @Sendable (_ server: OpenCodeServer, _ directory: String, _ id: String?) async throws(OpenCodeClientError) -> OpenCodeSession
  var deleteSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void
  var sessionFamily: @Sendable (_ server: OpenCodeServer, _ root: OpenCodeSession) async throws(OpenCodeClientError) -> OpenCodeSessionFamily
  var modelCatalog: @Sendable (_ server: OpenCodeServer, _ directory: String?) async throws(OpenCodeClientError) -> OpenCodeModelCatalog
  /// The folders in one directory on the server (its default folder when
  /// `path` is nil). Never location-scoped: it reads through the server's
  /// default location, so browsing boots no new location.
  var listDirectory: @Sendable (_ server: OpenCodeServer, _ path: String?) async throws(OpenCodeClientError) -> OpenCodeDirectoryListing
  /// The folder the server was started in (`GET /api/location` with no
  /// directory); nil when the read fails.
  var defaultDirectory: @Sendable (_ server: OpenCodeServer) async -> String? = { _ in nil }
  var switchModel: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ model: OpenCodeModelRef) async throws(OpenCodeClientError) -> Void
  var familyPendingRequests: @Sendable (_ server: OpenCodeServer, _ sessionIDs: [String], _ directory: String) async throws(OpenCodeClientError) -> OpenCodePendingRequests
  var pendingInputs: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> [OpenCodePendingInput]
  /// Moves an undelivered message between steering and queued delivery.
  var setPendingInputDelivery: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ inputID: String, _ delivery: OpenCodeDelivery) async throws(OpenCodeClientError) -> Void
  /// Withdraws an undelivered message. Already delivered items are a no-op.
  var cancelPendingInput: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ inputID: String) async throws(OpenCodeClientError) -> Void
  /// `message` tells the agent what to do instead; with one, a denial
  /// lets it continue rather than ending its step.
  var replyPermission: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ requestID: String, _ reply: OpenCodePermissionReply, _ message: String?) async throws(OpenCodeClientError) -> Void
  var replyForm: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ formID: String, _ answer: [String: OpenCodeFormValue]) async throws(OpenCodeClientError) -> Void
  var cancelForm: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ formID: String, _ message: String?) async throws(OpenCodeClientError) -> Void
  var getSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> OpenCodeSession
  /// Whether the server loaded the notify plugin, read from `GET /api/plugin`
  /// at the server's default location (global plugins load in every location).
  var notifyPluginStatus: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeNotifyPluginStatus
  /// Location-scoped: pass only the open session's directory.
  var runningShells: @Sendable (_ server: OpenCodeServer, _ directory: String) async throws(OpenCodeClientError) -> [OpenCodeShell]
  /// One shell's status, including exited ones the server still retains.
  var shell: @Sendable (_ server: OpenCodeServer, _ directory: String, _ shellID: String) async throws(OpenCodeClientError) -> OpenCodeShell
  var shellOutput: @Sendable (_ server: OpenCodeServer, _ directory: String, _ shellID: String, _ cursor: Int, _ limit: Int) async throws(OpenCodeClientError) -> OpenCodeShellOutputPage
  /// Terminates the shell and discards its retained output.
  var stopShell: @Sendable (_ server: OpenCodeServer, _ directory: String, _ shellID: String) async throws(OpenCodeClientError) -> Void
  /// Running background jobs in the session's tree (`descendants`).
  var runningJobs: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> [OpenCodeJob]
  /// Cancels a running job and the work it started (a whole Code Mode script).
  var cancelJob: @Sendable (_ server: OpenCodeServer, _ jobID: String) async throws(OpenCodeClientError) -> Void
  /// Moves the session's blocking shells to the background. A no-op when the session is idle.
  var moveToBackground: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void
  var viewSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ idle: Int64) async throws(OpenCodeClientError) -> Void
  /// Reads the session's newest messages for the context the last reply filled.
  var contextUsage: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> OpenCodeContextReading
  var renameSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ title: String) async throws(OpenCodeClientError) -> Void
  /// Moves the session to another folder on the computer (`POST …/move`),
  /// at once when its own folder is gone.
  var moveSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ directory: String) async throws(OpenCodeClientError) -> Void
  /// Archives the session (`PATCH {archived: true}`), as the desktop Inbox does.
  var archiveSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void = { _, _ in }
  /// Restores an archived session (`PATCH {archived: false}`), as desktop's Unarchive does.
  var unarchiveSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void = { _, _ in }
  /// Turns Always Notify on (with the phone's callback) or off (nil), keeping
  /// the session's other metadata.
  var setAlwaysNotify: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ callbackURL: URL?) async throws(OpenCodeClientError) -> Void
  /// Queues a compaction; it runs after the session's current run.
  var compactSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void
  /// Undoes from a message on (V2's `revert/stage`, as the TUI's `/undo`):
  /// it and what followed are hidden, and their file changes rolled back,
  /// until the next prompt drops them or `clearRevert` brings them back.
  var stageRevert: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ messageID: String) async throws(OpenCodeClientError) -> Void
  /// Redo: brings back what `stageRevert` hid, files included.
  var clearRevert: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Void
  /// Copies the whole session into a new root session.
  var forkSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> OpenCodeSession
  /// The `SessionTransfer` JSON body (`{"data": {"info", "messages"}}`).
  var exportSession: @Sendable (_ server: OpenCodeServer, _ sessionID: String) async throws(OpenCodeClientError) -> Data
  var historyPage: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ cursor: String?) async throws(OpenCodeClientError) -> OpenCodeTranscriptPage
  /// Skills available in `directory` (`GET /api/skill`).
  /// Settings › Developer › Server Details: MCP servers,
  /// skills, and sign-ins for the server's own location.
  var serverCapabilities: @Sendable (_ server: OpenCodeServer) async throws(OpenCodeClientError) -> OpenCodeServerCapabilities = { _ in
    OpenCodeServerCapabilities(location: nil, mcpServers: [], skills: [], accounts: [])
  }
  var setMCPConnected: @Sendable (_ server: OpenCodeServer, _ name: String, _ connected: Bool) async throws(OpenCodeClientError) -> Void = { _, _, _ in }
  var startIntegrationOAuth: @Sendable (_ server: OpenCodeServer, _ integrationID: String) async throws(OpenCodeClientError) -> OpenCodeOAuthAttempt = { _, _ throws(OpenCodeClientError) in
    throw OpenCodeClientError(message: "Sign-in isn’t available.")
  }
  var integrationOAuthStatus: @Sendable (_ server: OpenCodeServer, _ integrationID: String, _ attemptID: String) async throws(OpenCodeClientError) -> OpenCodeOAuthStatus = { _, _, _ in .pending }
  var completeIntegrationOAuth: @Sendable (_ server: OpenCodeServer, _ integrationID: String, _ attemptID: String, _ code: String) async throws(OpenCodeClientError) -> Void = { _, _, _, _ in }
  var cancelIntegrationOAuth: @Sendable (_ server: OpenCodeServer, _ integrationID: String, _ attemptID: String) async throws(OpenCodeClientError) -> Void = { _, _, _ in }
  var skills: @Sendable (_ server: OpenCodeServer, _ directory: String?) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteSkill] = { _, _ in [] }
  /// Agents available in `directory` (`GET /api/agent`).
  var agents: @Sendable (_ server: OpenCodeServer, _ directory: String?) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteAgent] = { _, _ in [] }
  /// Primary agents a person can choose in `directory` (`GET /api/agent`,
  /// `mode` primary or all, not hidden).
  var primaryAgents: @Sendable (_ server: OpenCodeServer, _ directory: String?) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteAgent] = { _, _ in [] }
  /// Switches the agent for the session's next turns (`POST /api/session/{id}/agent`).
  var switchAgent: @Sendable (_ server: OpenCodeServer, _ sessionID: String, _ agent: String) async throws(OpenCodeClientError) -> Void = { _, _, _ in }
  /// Slash commands available in `directory` (`GET /api/command`).
  var commands: @Sendable (_ server: OpenCodeServer, _ directory: String?) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteCommand] = { _, _ in [] }
  /// Files matching `query` in `directory` (`GET /api/fs/find`).
  var findFiles: @Sendable (_ server: OpenCodeServer, _ directory: String, _ query: String, _ limit: Int) async throws(OpenCodeClientError) -> [OpenCodeAutocompleteFile] = { _, _, _, _ in [] }
  /// Root, unarchived sessions to @-mention, newest first (`GET /api/session`).
  var mentionSessions: @Sendable (_ server: OpenCodeServer, _ search: String, _ limit: Int) async throws(OpenCodeClientError) -> [OpenCodeSession] = { _, _, _ in [] }
  /// Runs a slash command in `sessionID` (`POST /api/session/{id}/command`).
  var sendCommand: @Sendable (
    _ server: OpenCodeServer,
    _ sessionID: String,
    _ name: String,
    _ text: String,
    _ mentions: OpenCodeAutocompleteMentions,
    _ delivery: OpenCodeDelivery
  ) async throws(OpenCodeClientError) -> Void = { _, _, _, _, _, _ in }
  /// A previously decoded Markdown image for `cacheKey`, if cached in memory.
  var cachedMarkdownImage: @Sendable (_ cacheKey: String) -> UIImage? = { _ in nil }
  /// Decodes a `data:image/` URL or fetches and caches a Markdown image from `server`.
  var markdownImage: @Sendable (_ server: OpenCodeServer, _ directory: String?, _ source: String, _ fallback: AgentFileReference.Target?) async -> UIImage? = { _, _, _, _ in nil }
  /// Long-lived SSE subscription; the stream throws on disconnect and the
  /// caller owns the reconnect-and-rehydrate loop.
  var events: @Sendable (_ server: OpenCodeServer) -> AsyncThrowingStream<OpenCodeServerEvent, any Error>
}

nonisolated extension OpenCodeClient: DependencyKey, TestDependencyKey {

  static let liveValue = Self(
    health: requestHealth,
    redeemPairing: requestRedeemPairing,
    homeSnapshot: requestHomeSnapshotSharingWindows,
    activeSessionParents: requestActiveSessionParents,
    homeAttention: requestHomeAttentionSharingWindows,
    searchSessions: requestSearchSessions,
    sessionPage: requestSessionPage,
    archivedSessionPage: requestArchivedSessionPage,
    transcript: requestTranscript,
    message: requestMessage,
    sendPrompt: requestSendPrompt,
    sendDeliveredPrompt: requestSendDeliveredPrompt,
    assistantReply: requestAssistantReply,
    runReply: requestRunReply,
    uploadFile: uploadFile,
    waitForIdle: { server, sessionID throws(OpenCodeClientError) in
      @Dependency(\.continuousClock) var clock
      try await requestWaitForIdle(server, sessionID: sessionID, clock: clock)
    },
    isSessionActive: requestIsSessionActive,
    runMessages: requestRunMessages,
    interrupt: requestInterrupt,
    createSession: requestCreateSession,
    deleteSession: requestDeleteSession,
    sessionFamily: requestSessionFamily,
    modelCatalog: requestModelCatalog,
    listDirectory: requestListDirectory,
    defaultDirectory: requestDefaultDirectory,
    switchModel: requestSwitchModel,
    familyPendingRequests: requestFamilyPendingRequests,
    pendingInputs: requestPendingInputs,
    setPendingInputDelivery: requestSetPendingInputDelivery,
    cancelPendingInput: requestCancelPendingInput,
    replyPermission: requestReplyPermission,
    replyForm: requestReplyForm,
    cancelForm: requestCancelForm,
    getSession: requestGetSession,
    notifyPluginStatus: requestNotifyPluginStatus,
    runningShells: requestRunningShells,
    shell: requestShell,
    shellOutput: requestShellOutput,
    stopShell: requestStopShell,
    runningJobs: requestRunningJobs,
    cancelJob: requestCancelJob,
    moveToBackground: requestMoveToBackground,
    viewSession: requestViewSession,
    contextUsage: requestContextUsage,
    renameSession: requestRenameSession,
    moveSession: requestMoveSession,
    archiveSession: requestArchiveSession,
    unarchiveSession: requestUnarchiveSession,
    setAlwaysNotify: requestSetAlwaysNotify,
    compactSession: requestCompactSession,
    stageRevert: requestStageRevert,
    clearRevert: requestClearRevert,
    forkSession: requestForkSession,
    exportSession: requestExportSession,
    historyPage: requestHistoryPage,
    serverCapabilities: requestServerCapabilities,
    setMCPConnected: requestSetMCPConnected,
    startIntegrationOAuth: requestStartIntegrationOAuth,
    integrationOAuthStatus: requestIntegrationOAuthStatus,
    completeIntegrationOAuth: requestCompleteIntegrationOAuth,
    cancelIntegrationOAuth: requestCancelIntegrationOAuth,
    skills: requestSkills,
    agents: requestAgents,
    primaryAgents: requestPrimaryAgents,
    switchAgent: requestSwitchAgent,
    commands: requestCommands,
    findFiles: requestFindFiles,
    mentionSessions: requestMentionSessions,
    sendCommand: requestSendCommand,
    cachedMarkdownImage: {
      @Dependency(\.transcriptImageCache) var cache
      return cache.image(forKey: "markdown:" + $0)
    },
    markdownImage: requestMarkdownImage,
    events: subscribeEventsSharingWindows
  )

  /// Tests override only the endpoints they exercise. Keeping the concrete
  /// client as the base preserves that long-standing pattern without an
  /// unimplemented-dependency report when a new coalesced refresh starts.
  /// Context reads ride along with page refreshes; tests opt in to them.
  static var testValue: Self {
    let testImages = DecodedImageCache()
    var client = liveValue
    client.activeSessionParents = { _, _, _ in [:] }
    client.contextUsage = { _, _ in .inconclusive }
    client.moveToBackground = { _, _ in }
    client.runningJobs = { _, _ in [] }
    client.cancelJob = { _, _ in }
    client.defaultDirectory = { _ in nil }
    client.moveSession = { _, _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Unstubbed") }
    client.serverCapabilities = { _ in OpenCodeServerCapabilities(location: nil, mcpServers: [], skills: [], accounts: []) }
    client.setMCPConnected = { _, _, _ in }
    client.startIntegrationOAuth = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Unstubbed") }
    client.integrationOAuthStatus = { _, _, _ in .pending }
    client.completeIntegrationOAuth = { _, _, _, _ in }
    client.cancelIntegrationOAuth = { _, _, _ in }
    client.skills = { _, _ in [] }
    client.agents = { _, _ in [] }
    client.primaryAgents = { _, _ in [] }
    client.switchAgent = { _, _, _ in }
    client.commands = { _, _ in [] }
    client.findFiles = { _, _, _, _ in [] }
    client.mentionSessions = { _, _, _ in [] }
    client.sendCommand = { _, _, _, _, _, _ in }
    client.cachedMarkdownImage = { testImages.image(forKey: "markdown:" + $0) }
    client.markdownImage = { server, directory, source, fallback in
      await requestMarkdownImage(server, directory: directory, source: source, fallback: fallback, cache: testImages)
    }
    return client
  }
}

nonisolated extension DependencyValues {
  var openCodeClient: OpenCodeClient {
    get { self[OpenCodeClient.self] }
    set { self[OpenCodeClient.self] = newValue }
  }
}
