import ComposableArchitecture
import CoreGraphics
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

@Suite(.serialized)
@MainActor
struct ComposerAutocompleteTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "opencode", password: "pw")
  let session = OpenCodeSession(
    id: "ses_autocomplete",
    title: "Composer Autocomplete",
    projectID: "proj_1",
    directory: "/Users/kit/code/opencode-ios",
    updatedAt: Date(timeIntervalSince1970: 1_000)
  )

  let sampleSkills: [OpenCodeAutocompleteSkill] = [
    OpenCodeAutocompleteSkill(id: "kit-motion", name: "kit-motion", description: "Continuity, spring palette & tunables"),
    OpenCodeAutocompleteSkill(id: "puckett", name: "puckett", description: "Interface Craft alignment & edges"),
    OpenCodeAutocompleteSkill(id: "effect", name: "effect", description: "Effect v4 services, layers & schemas"),
  ]

  let sampleAgents: [OpenCodeAutocompleteAgent] = [
    OpenCodeAutocompleteAgent(id: "explore", name: "explore", description: "Fast codebase exploration", mode: "subagent", hidden: false),
    OpenCodeAutocompleteAgent(id: "general", name: "general", description: "Multi-step subagent work", mode: "subagent", hidden: false),
    OpenCodeAutocompleteAgent(id: "compaction", name: "compaction", description: "Internal compaction", mode: "subagent", hidden: true),
  ]

  let sampleCommands: [OpenCodeAutocompleteCommand] = [
    OpenCodeAutocompleteCommand(name: "review", description: "Review uncommitted or branch changes"),
    OpenCodeAutocompleteCommand(name: "compact", description: "Summarize earlier turns in this session"),
    OpenCodeAutocompleteCommand(name: "clear", description: "Start a fresh session in this folder"),
  ]

  let sampleFiles: [OpenCodeAutocompleteFile] = [
    OpenCodeAutocompleteFile(
      relativePath: "OpenCode/SessionView.swift",
      absolutePath: "/Users/kit/code/opencode-ios/OpenCode/SessionView.swift",
      directory: "/Users/kit/code/opencode-ios"
    ),
    OpenCodeAutocompleteFile(
      relativePath: "OpenCode/SessionFeature.swift",
      absolutePath: "/Users/kit/code/opencode-ios/OpenCode/SessionFeature.swift",
      directory: "/Users/kit/code/opencode-ios"
    ),
  ]

  func chip(_ suffix: Int, _ item: AutocompleteItem) -> ComposerAutocompleteChip {
    ComposerAutocompleteChip(
      id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!,
      item: item
    )
  }

  func makeStore(
    state: SessionFeature.State? = nil,
    exhaustive: Bool = true,
    configureState: (inout SessionFeature.State) -> Void = { _ in },
    configureDependencies: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let defaultSession = session
    var initialState = state ?? SessionFeature.State(
      server: server,
      session: defaultSession,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    configureState(&initialState)
    let store = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.date = .constant(Date(timeIntervalSince1970: 2_000))
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.promptOutbox = PromptOutbox()
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.getSession = { _, _ in defaultSession }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.contextUsage = { _, _ in .empty }
      configureDependencies(&$0)
    }
    if !exhaustive {
      store.exhaustivity = .off(showSkippedAssertions: false)
    }
    return store
  }

  private func syncMention(
    _ simulation: inout AutocompleteSimulation,
    query: String = "",
    items: [AutocompleteItem],
    width: CGFloat
  ) {
    simulation.sync(
      isOpen: true,
      mode: .mention,
      query: query,
      key: "at:0",
      items: items,
      selectedRowID: items.first?.id,
      userMoved: false,
      composerWidth: width
    )
  }

  @Test
  func triggerDetectionMatchesWordStartForAtAndMessageStartForSlash() {
    #expect(
      AutocompleteTrigger.detect(in: "@kit")
        == AutocompleteTrigger(mode: .mention, query: "kit", key: "at:0", utf16Start: 0, utf16End: 4)
    )
    #expect(
      AutocompleteTrigger.detect(in: "Check @Ses")
        == AutocompleteTrigger(mode: .mention, query: "Ses", key: "at:6", utf16Start: 6, utf16End: 10)
    )
    #expect(AutocompleteTrigger.detect(in: "email@example.com") == nil, "Mid-word @ is not a mention trigger")
    #expect(
      AutocompleteTrigger.detect(in: "/rev")
        == AutocompleteTrigger(mode: .command, query: "rev", key: "slash:0", utf16Start: 0, utf16End: 4)
    )
    #expect(AutocompleteTrigger.detect(in: "Check /rev") == nil, "Slash after words is not a command trigger")
    #expect(AutocompleteTrigger.detect(in: "@zzzznotamatch ") == nil, "Space after a token with no matches dismisses trigger detection")
  }

  @Test
  func typingAtLoadsCatalogFiltersAndCancelsStaleFileSearches() async {
    let clock = TestClock()
    let findQueries = Mutex<[String]>([])
    let sessionSearches = Mutex<[String]>([])
    let staleGate = AsyncStream<Void>.makeStream()
    let sessionsGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      configureState: {
        $0.models = [OpenCodeModel(modelID: "claude", providerID: "anthropic", name: "Claude")]
      },
      configureDependencies: {
        $0.continuousClock = clock
        $0.openCodeClient.mentionSessions = { _, search, limit in
          #expect(limit == 50)
          sessionSearches.withLock { $0.append(search) }
          for await _ in sessionsGate.stream { break }
          return []
        }
        $0.openCodeClient.skills = { _, _ in sampleSkills }
        $0.openCodeClient.agents = { _, _ in sampleAgents }
        $0.openCodeClient.commands = { _, _ in sampleCommands }
        $0.openCodeClient.findFiles = { _, _, query, _ in
          findQueries.withLock { $0.append(query) }
          if query == "k" {
            for await _ in staleGate.stream { break }
            if Task.isCancelled { return [] }
          }
          return sampleFiles
        }
      }
    )

    let triggerAt = AutocompleteTrigger(mode: .mention, query: "", key: "at:0", utf16Start: 0, utf16End: 1)
    await store.send(\.binding.draft, "@") {
      $0.draft = "@"
      $0.autocomplete.activeTrigger = triggerAt
      $0.autocomplete.isLoadingCatalog = true
      $0.autocomplete.loadingCatalogDirectoryKey = session.directory
      $0.autocomplete.fileSearchGeneration = 1
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = ""
      $0.autocomplete.sessionSearch = ""
    }

    let visibleAgents = sampleAgents.filter { !$0.hidden && $0.mode != "primary" }
    await store.receive(.autocomplete(.catalogLoaded(directoryKey: session.directory, skills: sampleSkills, agents: sampleAgents))) {
      $0.autocomplete.isLoadingCatalog = false
      $0.autocomplete.loadingCatalogDirectoryKey = nil
      $0.autocomplete.loadedCatalogDirectoryKey = session.directory
      $0.autocomplete.skills = sampleSkills
      $0.autocomplete.agents = visibleAgents
      $0.autocomplete.recomputeRows()
    }
    sessionsGate.continuation.finish()
    await store.receive(.autocomplete(.sessionsLoaded(search: "", sessions: []))) {
      $0.autocomplete.answeredSessionSearch = ""
    }

    await clock.advance(by: .milliseconds(120))
    await store.receive(.autocomplete(.filesLoaded(generation: 1, directory: session.directory, query: "", files: sampleFiles))) {
      $0.autocomplete.isSearchingFiles = false
      $0.autocomplete.files = sampleFiles
      $0.autocomplete.recomputeRows()
    }

    #expect(store.state.autocomplete.isOpen)
    #expect(!store.state.autocomplete.rows.contains(where: { $0.id == "agent:compaction" }))

    // Type "@k", let the debounce fire so findFiles("k") is in flight, then type "@kit" before "k" completes.
    let triggerK = AutocompleteTrigger(mode: .mention, query: "k", key: "at:0", utf16Start: 0, utf16End: 2)
    await store.send(\.binding.draft, "@k") {
      $0.draft = "@k"
      $0.autocomplete.activeTrigger = triggerK
      $0.autocomplete.fileSearchGeneration = 2
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = "k"
      $0.autocomplete.sessionSearch = "k"
      $0.autocomplete.recomputeRows()
    }
    await clock.advance(by: .milliseconds(100))
    await store.receive(.autocomplete(.sessionsLoaded(search: "k", sessions: []))) {
      $0.autocomplete.answeredSessionSearch = "k"
    }
    await clock.advance(by: .milliseconds(20))

    let triggerKit = AutocompleteTrigger(mode: .mention, query: "kit", key: "at:0", utf16Start: 0, utf16End: 4)
    await store.send(\.binding.draft, "@kit") {
      $0.draft = "@kit"
      $0.autocomplete.activeTrigger = triggerKit
      $0.autocomplete.fileSearchGeneration = 3
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = "kit"
      $0.autocomplete.sessionSearch = "kit"
      $0.autocomplete.recomputeRows()
    }
    staleGate.continuation.finish()
    await clock.advance(by: .milliseconds(100))
    await store.receive(.autocomplete(.sessionsLoaded(search: "kit", sessions: []))) {
      $0.autocomplete.answeredSessionSearch = "kit"
    }
    await clock.advance(by: .milliseconds(20))
    await store.receive(.autocomplete(.filesLoaded(generation: 3, directory: session.directory, query: "kit", files: sampleFiles))) {
      $0.autocomplete.isSearchingFiles = false
      $0.autocomplete.files = sampleFiles
      $0.autocomplete.recomputeRows()
    }

    #expect(findQueries.withLock { $0 } == ["", "k", "kit"])
    #expect(sessionSearches.withLock { $0 } == ["", "k", "kit"])
    #expect(store.state.autocomplete.rows.first?.id == "skill:kit-motion")

    // A non-matching token and a space wait for the session search, then close as prose.
    await store.send(\.binding.draft, "@zzzznotamatch ") {
      $0.draft = "@zzzznotamatch "
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "zzzznotamatch ", key: "at:0", utf16Start: 0, utf16End: 15)
      $0.autocomplete.sessionSearch = "zzzznotamatch"
      $0.autocomplete.recomputeRows()
    }
    #expect(!store.state.autocomplete.isOpen)
    await clock.advance(by: .milliseconds(100))
    await store.receive(.autocomplete(.sessionsLoaded(search: "zzzznotamatch", sessions: []))) {
      $0.autocomplete.answeredSessionSearch = "zzzznotamatch"
      $0.autocomplete.closePopover(dismissed: false)
    }
  }

  @Test
  func hardwareKeyboardNavigationChoosingRowAndDismissalWorkCleanly() async {
    let clock = TestClock()
    let store = makeStore(
      configureState: {
        $0.autocomplete.loadedCommandsDirectoryKey = session.directory
        $0.autocomplete.commands = sampleCommands
      },
      configureDependencies: { $0.continuousClock = clock }
    )

    let trigger = AutocompleteTrigger(mode: .command, query: "", key: "slash:0", utf16Start: 0, utf16End: 1)
    await store.send(\.binding.draft, "/") {
      $0.draft = "/"
      $0.autocomplete.activeTrigger = trigger
      $0.autocomplete.recomputeRows()
    }

    #expect(store.state.autocomplete.selectedRowID == "command:review")
    // In bottom order, ↑ (-1) steps to index 1 ("command:compact"), and ↓ (+1) steps back to index 0 ("command:review").
    await store.send(.autocomplete(.moveHighlight(-1))) {
      $0.autocomplete.userMovedSelection = true
      $0.autocomplete.selectedRowID = "command:compact"
    }
    await store.send(.autocomplete(.moveHighlight(1))) {
      $0.autocomplete.userMovedSelection = true
      $0.autocomplete.selectedRowID = "command:review"
    }

    // Dismiss via Escape / outside tap.
    await store.send(.autocomplete(.dismissed)) {
      $0.autocomplete.closePopover(dismissed: true)
    }
    #expect(!store.state.autocomplete.isOpen)
    #expect(store.state.autocomplete.dismissedKey == "slash:0")

    // Backspacing past the trigger clears dismissedKey.
    await store.send(\.binding.draft, "") {
      $0.draft = ""
      $0.autocomplete.dismissedKey = nil
    }

    // Re-open "/" and confirm selection (Return/Tab) to insert a chip.
    await store.send(\.binding.draft, "/rev") {
      $0.draft = "/rev"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .command, query: "rev", key: "slash:0", utf16Start: 0, utf16End: 4)
      $0.autocomplete.recomputeRows()
    }
    let expectedChip = chip(0, .command(sampleCommands[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "/review "
      $0.autocomplete.chips = [expectedChip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = expectedChip
      $0.autocomplete.lastChosenRowID = "command:review"
      $0.autocomplete.closePopover(dismissed: false)
    }
    #expect(!store.state.autocomplete.isOpen)
    #expect(store.state.autocomplete.chips.count == 1)
  }

  @Test
  func fileMentionOnAWindowsServerUsesADriveLetterURI() {
    let url = ComposerAutocompleteDraftResolution.fileURL(serverPath: #"C:\Users\kit\my code/src\main.ts"#)
    #expect(url.absoluteString == "file:///C:/Users/kit/my%20code/src/main.ts")
  }

  @Test
  func choosingChipsMapsSkillFileAndAgentMentionsIntoPromptResolution() {
    let skillChip = chip(101, .skill(sampleSkills[0]))
    let fileChip = chip(102, .file(sampleFiles[0]))
    let agentChip = chip(103, .agent(sampleAgents[0]))

    let draft = "Use @kit-motion on @SessionView.swift with @explore"
    let resolution = ComposerAutocompleteDraftResolution.resolve(
      draft: draft,
      chips: [skillChip, fileChip, agentChip]
    )

    guard case let .prompt(augmentation) = resolution else {
      Issue.record("Expected prompt augmentation")
      return
    }
    #expect(
      augmentation.mentions.skills == [
        OpenCodeSkillMention(id: "kit-motion", mention: OpenCodeMention(text: "@kit-motion", start: 4, end: 15)),
      ]
    )
    #expect(
      augmentation.mentions.agents == [
        OpenCodeAgentMention(name: "explore", mention: OpenCodeMention(text: "@explore", start: 43, end: 51)),
      ]
    )
    #expect(
      augmentation.mentions.files == [
        OpenCodeFileMention(
          uri: "file:///Users/kit/code/opencode-ios/OpenCode/SessionView.swift",
          name: "SessionView.swift",
          description: "OpenCode/SessionView.swift",
          mention: OpenCodeMention(text: "@SessionView.swift", start: 19, end: 37)
        ),
      ]
    )
    // Out-of-range spans are dropped cleanly.
    let truncated = ComposerAutocompleteDraftResolution.resolve(
      draft: draft,
      sentPromptText: "Use @kit-motion",
      chips: [skillChip, fileChip, agentChip]
    )
    if case let .prompt(truncatedAugmentation) = truncated {
      #expect(truncatedAugmentation.mentions.skills.count == 1)
      #expect(truncatedAugmentation.mentions.files.isEmpty)
      #expect(truncatedAugmentation.mentions.agents.isEmpty)
    } else {
      Issue.record("Expected prompt augmentation")
    }
  }

  @Test
  func choosingCommandChipResolvesSlashCommandPayload() {
    let commandChip = chip(201, .command(sampleCommands[0]))
    let resolution = ComposerAutocompleteDraftResolution.resolve(
      draft: "/review check main",
      chips: [commandChip]
    )
    guard case let .command(command) = resolution else {
      Issue.record("Expected slash command execution")
      return
    }
    #expect(command.name == "review")
    #expect(command.argumentsText == "check main")
  }

  @Test
  func sendingComposerWithChipsForwardsMentionsWithoutDuplicateFileAttachment() async {
    let capturedMentions = Mutex<OpenCodeAutocompleteMentions?>(nil)
    let capturedFiles = Mutex<[OpenCodeFileReference]>([])
    let skillChip = chip(301, .skill(sampleSkills[0]))
    let fileChip = chip(302, .file(sampleFiles[0]))
    let idleGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.draft = "Apply @kit-motion to @SessionView.swift"
        $0.autocomplete.chips = [skillChip, fileChip]
      },
      configureDependencies: {
        $0.openCodeClient.waitForIdle = { _, _ in
          for await _ in idleGate.stream { break }
        }
        $0.openCodeClient.sendPrompt = { _, _, text, _, files, _, _ in
          capturedMentions.withLock { $0 = PromptAutocompleteMentions.current }
          capturedFiles.withLock { $0 = files }
          #expect(text == "Apply @kit-motion to @SessionView.swift")
        }
      }
    )

    await store.send(.sendTapped) {
      $0.draft = ""
      $0.autocomplete.chips = []
    }
    await store.receive(\.promptAdmitted)
    await store.skipInFlightEffects()

    let mentions = capturedMentions.withLock { $0 }
    let files = capturedFiles.withLock { $0 }
    #expect(
      mentions?.skills == [
        OpenCodeSkillMention(id: "kit-motion", mention: OpenCodeMention(text: "@kit-motion", start: 6, end: 17)),
      ]
    )
    #expect(
      mentions?.files == [
        OpenCodeFileMention(
          uri: "file:///Users/kit/code/opencode-ios/OpenCode/SessionView.swift",
          name: "SessionView.swift",
          description: "OpenCode/SessionView.swift",
          mention: OpenCodeMention(text: "@SessionView.swift", start: 21, end: 39)
        ),
      ]
    )
    #expect(files.isEmpty, "@file chips travel only in mentions.files, not duplicated into pendingFiles/files")
    let body = OpenCodeClient.promptBody(
      messageID: "msg_test",
      text: "Apply @kit-motion to @SessionView.swift",
      attachments: [],
      files: files,
      delivery: .steer,
      mentions: mentions
    )
    #expect(body.files?.count == 1)
    #expect(body.files?.first?.uri == "file:///Users/kit/code/opencode-ios/OpenCode/SessionView.swift")
    #expect(body.metadata == nil)
  }

  @Test
  func sendingSlashCommandChipCallsSendCommandEndpoint() async {
    let capturedCommand = Mutex<(name: String, text: String, mentions: OpenCodeAutocompleteMentions)?>(nil)
    let commandChip = chip(401, .command(sampleCommands[0]))
    let skillChip = chip(402, .skill(sampleSkills[0]))
    let idleGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.draft = "  /review   check @kit-motion changes  "
        $0.autocomplete.chips = [commandChip, skillChip]
      },
      configureDependencies: {
        $0.openCodeClient.sendCommand = { _, _, name, text, mentions, _ in
          capturedCommand.withLock { $0 = (name: name, text: text, mentions: mentions) }
        }
        $0.openCodeClient.waitForIdle = { _, _ in
          for await _ in idleGate.stream { break }
        }
      }
    )

    await store.send(.sendTapped) {
      $0.draft = ""
      $0.autocomplete.chips = []
    }
    await store.receive(\.autocomplete.commandFinished)
    await store.skipInFlightEffects()

    let sent = capturedCommand.withLock { $0 }
    #expect(sent?.name == "review")
    #expect(sent?.text == "check @kit-motion changes")
    #expect(
      sent?.mentions.skills == [
        OpenCodeSkillMention(id: "kit-motion", mention: OpenCodeMention(text: "@kit-motion", start: 6, end: 17)),
      ]
    )
  }

  @Test
  func mentionSpansMatchTrimmedLocationPrefixedSentText() async {
    let capturedText = Mutex<String?>(nil)
    let capturedMentions = Mutex<OpenCodeAutocompleteMentions?>(nil)
    let skillChip = chip(501, .skill(sampleSkills[0]))
    let fileChip = chip(502, .file(sampleFiles[0]))
    let location = SharedLocation(
      latitude: 37.7749,
      longitude: -122.4194,
      accuracy: 10,
      place: "San Francisco",
      address: "Market St",
      capturedAt: Date(timeIntervalSince1970: 1_500)
    )
    let idleGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.draft = "   Use @kit-motion on @SessionView.swift   "
        $0.pendingLocation = location
        $0.autocomplete.chips = [skillChip, fileChip]
      },
      configureDependencies: {
        $0.openCodeClient.waitForIdle = { _, _ in
          for await _ in idleGate.stream { break }
        }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
          capturedText.withLock { $0 = text }
          capturedMentions.withLock { $0 = PromptAutocompleteMentions.current }
        }
      }
    )

    await store.send(.sendTapped) {
      $0.draft = ""
      $0.pendingLocation = nil
      $0.autocomplete.chips = []
    }
    await store.receive(\.promptAdmitted)
    await store.skipInFlightEffects()

    guard let sentText = capturedText.withLock({ $0 }),
          let mentions = capturedMentions.withLock({ $0 }),
          let skillSpan = mentions.skills.first?.mention,
          let fileSpan = mentions.files.first?.mention
    else {
      Issue.record("Expected sent text and mentions")
      return
    }
    let ns = sentText as NSString
    #expect(ns.substring(with: NSRange(location: skillSpan.start, length: skillSpan.end - skillSpan.start)) == "@kit-motion")
    #expect(ns.substring(with: NSRange(location: fileSpan.start, length: fileSpan.end - fileSpan.start)) == "@SessionView.swift")
  }

  @Test
  func commandFailureRestoresDraftChipsAndAttachmentsAndUsesClientSessionID() async {
    let createdSessionID = Mutex<String?>(nil)
    let commandChip = chip(601, .command(sampleCommands[0]))
    let skillChip = chip(602, .skill(sampleSkills[0]))
    let attachment = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000603")!,
      data: Data([0x89, 0x50]),
      mime: "image/png",
      name: "shot.png"
    )
    let project = OpenCodeProject(id: "proj_1", name: "opencode-ios", directory: session.directory)

    let store = makeStore(
      state: SessionFeature.State(server: server, draftProject: project, projects: [project]),
      exhaustive: false,
      configureState: {
        $0.draft = "/review check @kit-motion"
        $0.pendingAttachments = [attachment]
        $0.autocomplete.chips = [commandChip, skillChip]
      },
      configureDependencies: {
        $0.openCodeClient.createSession = { _, directory, id in
          createdSessionID.withLock { $0 = id }
          return OpenCodeSession(
            id: id ?? "ses_fallback",
            title: "New Session",
            projectID: "proj_1",
            directory: directory ?? "",
            updatedAt: Date(timeIntervalSince1970: 2_000)
          )
        }
        $0.openCodeClient.sendCommand = { _, _, _, _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Couldn’t run command", statusCode: 400)
        }
      }
    )

    await store.send(.sendTapped) {
      $0.draft = ""
      $0.pendingAttachments = []
      $0.autocomplete.chips = []
      $0.isAwaitingReply = true
    }
    await store.receive(\.sessionCreated)
    await store.receive(\.autocomplete.commandFinished) {
      $0.isAwaitingReply = false
      $0.draft = "/review check @kit-motion"
      $0.pendingAttachments = [attachment]
      $0.autocomplete.chips = [commandChip, skillChip]
      $0.dictationError = "Couldn’t run command"
    }
    await store.skipInFlightEffects()

    let clientID = createdSessionID.withLock { $0 }
    #expect(clientID?.hasPrefix("ses_") == true, "createSession uses a non-nil client session ID")
  }

  @Test
  func catalogAndCommandLoadsUseSeparateCancelIDsWithoutWedgingLoadingFlags() async {
    let clock = TestClock()
    let catalogGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      configureDependencies: {
        $0.continuousClock = clock
        $0.openCodeClient.skills = { _, _ in
          for await _ in catalogGate.stream { break }
          return sampleSkills
        }
        $0.openCodeClient.agents = { _, _ in
          for await _ in catalogGate.stream { break }
          return sampleAgents
        }
        $0.openCodeClient.commands = { _, _ in sampleCommands }
        $0.openCodeClient.findFiles = { _, _, _, _ in [] }
        $0.openCodeClient.mentionSessions = { _, _, _ in try? await Task.sleep(for: .seconds(3_600)); return [] }
      }
    )

    // Start `@` catalog load.
    await store.send(\.binding.draft, "@") {
      $0.draft = "@"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "", key: "at:0", utf16Start: 0, utf16End: 1)
      $0.autocomplete.isLoadingCatalog = true
      $0.autocomplete.loadingCatalogDirectoryKey = session.directory
      $0.autocomplete.fileSearchGeneration = 1
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = ""
      $0.autocomplete.sessionSearch = ""
    }

    // Switch to `/` while catalog is still in flight; command load must not cancel catalog or wedge `isLoadingCatalog`; it calls off the session search.
    await store.send(\.binding.draft, "/") {
      $0.draft = "/"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .command, query: "", key: "slash:0", utf16Start: 0, utf16End: 1)
      $0.autocomplete.isSearchingFiles = false
      $0.autocomplete.lastFileSearchQuery = nil
      $0.autocomplete.sessionSearch = nil
      $0.autocomplete.isLoadingCommands = true
      $0.autocomplete.loadingCommandsDirectoryKey = session.directory
    }

    await store.receive(.autocomplete(.commandsLoaded(directoryKey: session.directory, commands: sampleCommands))) {
      $0.autocomplete.isLoadingCommands = false
      $0.autocomplete.loadingCommandsDirectoryKey = nil
      $0.autocomplete.loadedCommandsDirectoryKey = session.directory
      $0.autocomplete.commands = sampleCommands
      $0.autocomplete.recomputeRows()
    }

    catalogGate.continuation.finish()
    let visibleAgents = sampleAgents.filter { !$0.hidden && $0.mode != "primary" }
    await store.receive(.autocomplete(.catalogLoaded(directoryKey: session.directory, skills: sampleSkills, agents: sampleAgents))) {
      $0.autocomplete.isLoadingCatalog = false
      $0.autocomplete.loadingCatalogDirectoryKey = nil
      $0.autocomplete.loadedCatalogDirectoryKey = session.directory
      $0.autocomplete.skills = sampleSkills
      $0.autocomplete.agents = visibleAgents
      $0.autocomplete.recomputeRows()
    }

    #expect(!store.state.autocomplete.isLoadingCatalog)
    #expect(!store.state.autocomplete.isLoadingCommands)
  }

  @Test
  func sessionSwitchRoundTripsChipsAndFailedSendRetryKeepsMentions() async {
    let persistence = ComposerPersistence.inMemory()
    let childSession = OpenCodeSession(
      id: "ses_child",
      title: "Child Subagent",
      projectID: session.projectID,
      directory: session.directory,
      updatedAt: Date(timeIntervalSince1970: 1_100),
      parentID: session.id
    )
    let skillChip = chip(701, .skill(sampleSkills[0]))
    let attempts = Mutex(0)
    let retryMentions = Mutex<OpenCodeAutocompleteMentions?>(nil)
    let idleGate = AsyncStream<Void>.makeStream()

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.familySessions = [session, childSession]
        $0.familyTranscriptCache[childSession.id] = [.userText(id: "msg_child", text: "Child")]
        $0.draft = "Use @kit-motion "
        $0.autocomplete.chips = [skillChip]
        $0.autocomplete.loadedCatalogDirectoryKey = session.directory
        $0.autocomplete.skills = sampleSkills
      },
      configureDependencies: {
        $0.composerPersistence = persistence
        $0.continuousClock = ImmediateClock()
        $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Missing", statusCode: 404)
        }
        $0.openCodeClient.getSession = { _, id in id == childSession.id ? childSession : session }
        $0.openCodeClient.waitForIdle = { _, _ in
          for await _ in idleGate.stream { break }
        }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ throws(OpenCodeClientError) in
          let attempt = attempts.withLock { value -> Int in
            value += 1
            return value
          }
          if attempt == 1 {
            throw OpenCodeClientError(message: "Couldn’t send prompt", statusCode: 400)
          }
          retryMentions.withLock { $0 = PromptAutocompleteMentions.current }
        }
      }
    )

    // Switch to child session: autocomplete resets and draft clears.
    await store.send(.familyPicked(childSession.id)) {
      $0.session = childSession
      $0.draft = ""
      $0.autocomplete = ComposerAutocompleteState()
    }

    // Switch back to parent session: draft and chips round-trip from persistence.
    await store.send(.familyPicked(session.id)) {
      $0.session = session
      $0.draft = "Use @kit-motion "
      $0.autocomplete = ComposerAutocompleteState(chips: [skillChip])
    }

    // Send and fail on attempt 1, then retry and verify `mentions` is preserved on retry.
    await store.send(.sendTapped) {
      $0.draft = ""
      $0.autocomplete.chips = []
    }
    await store.receive(\.promptFailed)
    guard let failedID = store.state.failedSends.first?.id else {
      Issue.record("Expected failed send entry")
      return
    }
    await store.send(.failedSendRetryTapped(failedID))
    await store.receive(\.promptAdmitted)
    await store.skipInFlightEffects()

    let capturedRetryMentions = retryMentions.withLock { $0 }
    #expect(
      capturedRetryMentions?.skills == [
        OpenCodeSkillMention(id: "kit-motion", mention: OpenCodeMention(text: "@kit-motion", start: 4, end: 15)),
      ]
    )
  }

  @Test
  func caretAwareTriggerDetectionAndAutoRunCancellationWorkCleanly() async {
    let wasEnabled = TuningStore.shared.isEnabled
    TuningStore.shared.setEnabled(true)
    _ = ComposerAutocompleteTunables.commandAction.value
    TuningStore.shared.set(
      ComposerAutocompleteTunables.commandAction.key,
      to: .choice(AutocompleteCommandAction.run.rawValue)
    )
    defer {
      TuningStore.shared.set(ComposerAutocompleteTunables.commandAction.key, to: nil)
      TuningStore.shared.setEnabled(wasEnabled)
    }

    let clock = TestClock()
    let store = makeStore(
      configureState: {
        $0.autocomplete.loadedCatalogDirectoryKey = session.directory
        $0.autocomplete.skills = sampleSkills
        $0.autocomplete.loadedCommandsDirectoryKey = session.directory
        $0.autocomplete.commands = sampleCommands
      },
      configureDependencies: {
        $0.continuousClock = clock
        $0.openCodeClient.findFiles = { _, _, _, _ in [] }
      }
    )

    // 1. Caret in the middle of "hello @kit world" (at offset 10) detects "@kit" and replaces only [6, 10).
    await store.send(\.binding.draft, "hello @kit world") {
      $0.draft = "hello @kit world"
    }
    await store.send(.autocomplete(.caretChanged(10))) {
      $0.autocomplete.caretUTF16Offset = 10
      $0.autocomplete.caretDraftUTF16Length = 16
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "kit", key: "at:6", utf16Start: 6, utf16End: 10)
      $0.autocomplete.fileSearchGeneration = 1
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = "kit"
      $0.autocomplete.sessionSearch = "kit"
      $0.autocomplete.recomputeRows()
    }
    let expectedSkillChip = chip(0, .skill(sampleSkills[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "hello @kit-motion  world"
      $0.autocomplete.caretUTF16Offset = 18
      $0.autocomplete.caretDraftUTF16Length = 24
      $0.autocomplete.chips = [expectedSkillChip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = expectedSkillChip
      $0.autocomplete.lastChosenRowID = "skill:kit-motion"
      $0.autocomplete.closePopover(dismissed: false)
    }

    // 2. Auto-run command schedules a delayed `.sendTapped` that is cancelled when the draft changes or is dismissed.
    await store.send(.autocomplete(.caretChanged(nil))) {
      $0.autocomplete.caretUTF16Offset = nil
      $0.autocomplete.caretDraftUTF16Length = nil
    }
    await store.send(\.binding.draft, "/rev") {
      $0.draft = "/rev"
      $0.autocomplete.chips = []
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .command, query: "rev", key: "slash:0", utf16Start: 0, utf16End: 4)
      $0.autocomplete.recomputeRows()
    }
    let expectedCommandChip = chip(1, .command(sampleCommands[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "/review "
      $0.autocomplete.chips = [expectedCommandChip]
      $0.autocomplete.chooseGeneration = 2
      $0.autocomplete.lastChosenChip = expectedCommandChip
      $0.autocomplete.lastChosenRowID = "command:review"
      $0.autocomplete.closePopover(dismissed: false)
    }

    // Edit draft before `runDelay` (0.35 s) expires; advancing the clock must not emit `.sendTapped`.
    await store.send(\.binding.draft, "/review wait") {
      $0.draft = "/review wait"
    }
    await clock.advance(by: .seconds(1))
    #expect(store.state.draft == "/review wait", "Cancelled auto-run did not send the draft")
  }

  @Test
  func keyboardBridgeOnlyInterceptsReturnWhenSelectableAndSingleBackspaceInChip() {
    let textView = ImagePasteTextView()
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    bridge.isOpen = true
    bridge.hasSelectableRow = false

    var confirmCount = 0
    var deletedChipIDs: [UUID] = []
    bridge.onConfirmSelection = { confirmCount += 1 }
    bridge.onDeleteChip = { deletedChipIDs.append($0) }

    // Showing only "No matches" (`hasSelectableRow == false`): Return and Tab are not intercepted.
    #expect(bridge.shouldChangeText(in: textView, range: NSRange(location: 0, length: 0), replacementText: "\n"))
    #expect(bridge.shouldChangeText(in: textView, range: NSRange(location: 0, length: 0), replacementText: "\t"))
    #expect(confirmCount == 0)
    #expect(bridge.keyCommands.count == 3)

    // With a selectable row (`hasSelectableRow == true`): Return and Tab confirm selection.
    bridge.hasSelectableRow = true
    #expect(!bridge.shouldChangeText(in: textView, range: NSRange(location: 0, length: 0), replacementText: "\n"))
    #expect(confirmCount == 1)
    #expect(bridge.keyCommands.count == 5)

    // Single backspace inside a chip removes the chip; multi-character selection across a chip deletes normally.
    let targetChip = chip(901, .skill(sampleSkills[0]))
    textView.text = "Use @kit-motion now"
    bridge.chips = [targetChip]
    bridge.sync(in: textView)

    // Multi-char range [0, 10) intersecting "@kit-motion" [4, 15) is allowed to delete normally.
    #expect(bridge.shouldChangeText(in: textView, range: NSRange(location: 0, length: 10), replacementText: ""))
    #expect(deletedChipIDs.isEmpty)

    // Single-character backspace at the end of "@kit-motion" (index 14, length 1) deletes the chip.
    #expect(!bridge.shouldChangeText(in: textView, range: NSRange(location: 14, length: 1), replacementText: ""))
    #expect(deletedChipIDs == [targetChip.id])
  }

  @Test
  func experimentalFlagOffProducesByteIdenticalPromptBodyToMain() {
    let attachment = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000801")!,
      data: Data([0x41, 0x42]),
      mime: "image/png",
      name: "img.png"
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bodyWithoutMentions = OpenCodeClient.promptBody(
      messageID: "msg_plain",
      text: "Check @kit-motion",
      attachments: [attachment],
      files: [],
      delivery: .steer,
      mentions: nil
    )
    let data = try! encoder.encode(bodyWithoutMentions)
    let json = String(data: data, encoding: .utf8)!
    #expect(!json.contains("\"agents\""))
    #expect(!json.contains("\"skills\""))
    #expect(!json.contains("\"mention\""))
    #expect(!json.contains("\"description\""))
  }

  @Test
  func simulationGrowsGlassSmoothlyCollapsesSlotsWithoutOverlapAndRespectsEdgeFades() {
    var simulation = AutocompleteSimulation(params: AutocompleteParameters())
    let items: [AutocompleteItem] = [
      .skill(sampleSkills[0]), .skill(sampleSkills[1]), .skill(sampleSkills[2]),
      .file(sampleFiles[0]), .file(sampleFiles[1]), .agent(sampleAgents[0]),
    ]

    let width: CGFloat = 360
    syncMention(&simulation, items: items, width: width)

    let dt: CGFloat = 1.0 / 120.0
    var previousLift = simulation.frame(composerWidth: width).glassLift
    #expect(previousLift == 0, "Glass starts from rest with no initial jump")
    var maxSyncJump: Double = 0
    var maxPostPeakRise: Double = 0
    var previousStep: Double = 0
    var passedOpeningPeak = false
    for stepIndex in 0..<100 {
      simulation.step(dt: dt, composerWidth: width)
      let currentFrame = simulation.frame(composerWidth: width)
      let signedStep = Double(currentFrame.glassLift - previousLift)
      if stepIndex < 24 {
        if signedStep < previousStep - 0.05 {
          passedOpeningPeak = true
        } else if passedOpeningPeak, signedStep > previousStep {
          maxPostPeakRise = max(maxPostPeakRise, signedStep - previousStep)
        }
        previousStep = signedStep
      }
      previousLift = currentFrame.glassLift

      // Narrow the filter mid-flight and verify leaving rows collapse in their own slot without overlap or a glass jump.
      if stepIndex == 24 {
        let liftBeforeSync = simulation.frame(composerWidth: width).glassLift
        syncMention(&simulation, query: "kit", items: [items[0], items[3]], width: width)
        let liftAfterSync = simulation.frame(composerWidth: width).glassLift
        maxSyncJump = max(maxSyncJump, Double(abs(liftAfterSync - liftBeforeSync)))
      }

      let sortedRows = currentFrame.rows.sorted { $0.rect.minY < $1.rect.minY }
      for idx in 1..<sortedRows.count {
        #expect(
          sortedRows[idx].rect.minY >= sortedRows[idx - 1].rect.maxY - 0.5,
          "Rows never overlap vertically during slot collapse"
        )
      }
    }

    #expect(maxSyncJump < 1.5, "Glass lift never jumps on state sync: \(maxSyncJump)")
    #expect(maxPostPeakRise < 1.5, "Glass lift grows smoothly with no jump above 1.5 pt: \(maxPostPeakRise)")
    let settledTwoRowFrame = simulation.frame(composerWidth: width)
    // 2 rows * 40 pt + 12 pt padding = 92 pt restingLift.
    #expect(abs(settledTwoRowFrame.glassLift - 92) < 1.5)
    #expect(settledTwoRowFrame.edgeFade.topHidden == 0)
    #expect(settledTwoRowFrame.edgeFade.bottomHidden == 0)
    #expect(settledTwoRowFrame.highlight?.cornerRadius == 16)

    // With 6 rows and maxRows = 4.5, overflow enables the top edge fade in bottom order.
    var overflowSim = AutocompleteSimulation(params: AutocompleteParameters())
    syncMention(&overflowSim, items: items, width: width)
    for _ in 0..<90 {
      overflowSim.step(dt: dt, composerWidth: width)
    }
    let overflowFrame = overflowSim.frame(composerWidth: width)
    #expect(overflowFrame.edgeFade.topHidden > 0, "Top edge fade activates when rows extend past the top of the 4.5-row viewport")
  }

  @Test
  func midDraftChipInsertAndChipDeletePreserveCaretOffset() async {
    let clock = TestClock()
    let store = makeStore(
      configureState: {
        $0.autocomplete.loadedCatalogDirectoryKey = session.directory
        $0.autocomplete.skills = sampleSkills
      },
      configureDependencies: {
        $0.continuousClock = clock
        $0.openCodeClient.findFiles = { _, _, _, _ in [] }
      }
    )

    let view = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
    let bridge = ComposerAutocompleteTextBridge()
    bridge.isEnabled = true
    var emittedCaretChanges: [Int?] = []
    bridge.onCaretChanged = { emittedCaretChanges.append($0) }

    var isFocused = true
    func makeInput(text: String, bridge: ComposerAutocompleteTextBridge?) -> ComposerTextInput {
      var boundText = text
      return ComposerTextInput(
        text: .init(get: { boundText }, set: { boundText = $0 }),
        isFocused: .init(get: { isFocused }, set: { isFocused = $0 }),
        expanded: false,
        onImagePaste: { _ in },
        autocompleteBridge: bridge
      )
    }

    let initialInput = makeInput(text: "hello @kit world", bridge: bridge)
    let coordinator = initialInput.makeCoordinator()
    view.delegate = coordinator

    // 1. Type mid-draft at offset 10 ("hello @kit| world") and confirm "@kit-motion".
    await store.send(\.binding.draft, "hello @kit world") {
      $0.draft = "hello @kit world"
    }
    await store.send(.autocomplete(.caretChanged(10))) {
      $0.autocomplete.caretUTF16Offset = 10
      $0.autocomplete.caretDraftUTF16Length = 16
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "kit", key: "at:6", utf16Start: 6, utf16End: 10)
      $0.autocomplete.fileSearchGeneration = 1
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = "kit"
      $0.autocomplete.sessionSearch = "kit"
      $0.autocomplete.recomputeRows()
    }

    bridge.caretUTF16Offset = store.state.autocomplete.caretUTF16Offset
    bridge.activeTrigger = store.state.autocomplete.activeTrigger
    bridge.isOpen = store.state.autocomplete.isOpen
    initialInput.syncMeasuredState(of: view)
    initialInput.configure(view, coordinator: coordinator)
    #expect(view.selectedRange == NSRange(location: 10, length: 0))
    #expect(!view.pinsToEnd)

    let expectedSkillChip = chip(0, .skill(sampleSkills[0]))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "hello @kit-motion  world"
      $0.autocomplete.caretUTF16Offset = 18
      $0.autocomplete.caretDraftUTF16Length = 24
      $0.autocomplete.chips = [expectedSkillChip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = expectedSkillChip
      $0.autocomplete.lastChosenRowID = "skill:kit-motion"
      $0.autocomplete.closePopover(dismissed: false)
    }

    bridge.caretUTF16Offset = store.state.autocomplete.caretUTF16Offset
    bridge.chips = store.state.autocomplete.chips
    bridge.activeTrigger = store.state.autocomplete.activeTrigger
    bridge.isOpen = store.state.autocomplete.isOpen
    let afterInsertInput = makeInput(text: store.state.draft, bridge: bridge)
    afterInsertInput.syncMeasuredState(of: view)
    afterInsertInput.configure(view, coordinator: coordinator)
    bridge.selectionDidChange(in: view, committedText: store.state.draft)
    #expect(view.text == "hello @kit-motion  world")
    #expect(view.selectedRange == NSRange(location: 18, length: 0))
    #expect(!view.pinsToEnd)
    #expect(emittedCaretChanges.isEmpty, "Syncing mid-draft chip insert must not emit caretChanged(nil)")

    // 2. Delete the mid-draft chip and verify the caret lands at removeRange.location (offset 6).
    await store.send(.autocomplete(.chipDeleted(expectedSkillChip.id))) {
      $0.draft = "hello  world"
      $0.autocomplete.caretUTF16Offset = 6
      $0.autocomplete.caretDraftUTF16Length = 12
      $0.autocomplete.chips = []
    }

    bridge.caretUTF16Offset = store.state.autocomplete.caretUTF16Offset
    bridge.chips = store.state.autocomplete.chips
    let afterDeleteInput = makeInput(text: store.state.draft, bridge: bridge)
    afterDeleteInput.syncMeasuredState(of: view)
    afterDeleteInput.configure(view, coordinator: coordinator)
    bridge.selectionDidChange(in: view, committedText: store.state.draft)
    #expect(view.text == "hello  world")
    #expect(view.selectedRange == NSRange(location: 6, length: 0))
    #expect(!view.pinsToEnd)
    #expect(emittedCaretChanges.isEmpty, "Syncing mid-draft chip delete must not emit caretChanged(nil)")

    // 3. With the flag off (`autocompleteBridge == nil`), programmatic updates pin to the end like main.
    let flagOffInput = makeInput(text: "updated with flag off", bridge: nil)
    flagOffInput.configure(view, coordinator: coordinator)
    #expect(view.text == "updated with flag off")
    #expect(view.selectedRange == NSRange(location: ("updated with flag off" as NSString).length, length: 0))
    #expect(view.pinsToEnd)
  }

  @Test
  func growAndCollapseAnimationSnapsBothEdgesKeepingAnchoredEdgesPixelStable() {
    let items: [AutocompleteItem] = [
      .skill(sampleSkills[0]), .skill(sampleSkills[1]), .skill(sampleSkills[2]), .file(sampleFiles[0]),
    ]
    let dt: CGFloat = 1.0 / 120.0
    let width: CGFloat = 359.3333333

    for scale: CGFloat in [2.0, 3.0] {
      for composerHeight: CGFloat in [52.0, 52.1666667, 52.5, 53.25] {
        var simulation = AutocompleteSimulation(params: AutocompleteParameters())
        syncMention(&simulation, items: items, width: width)

        let expectedGlassBottom = AutocompleteSimulation.snapEdge(composerHeight, scale: scale)
        let expectedRow0Height = AutocompleteSimulation.snapEdge(simulation.params.rowHeight, scale: scale)
        let eps: CGFloat = 1e-5

        for stepIndex in 0..<180 {
          simulation.step(dt: dt, composerWidth: width)

          // Narrow at frame 30 (while still mid-open) and widen again at frame 75, then close at frame 120.
          if stepIndex == 30 {
            syncMention(&simulation, query: "kit", items: [items[0]], width: width)
          } else if stepIndex == 75 {
            syncMention(&simulation, items: [items[0], items[1], items[2]], width: width)
          } else if stepIndex == 120 {
            simulation.sync(
              isOpen: false, mode: nil, query: "", key: nil,
              items: [], selectedRowID: nil, userMoved: false, composerWidth: width
            )
          }

          let frame = simulation.frame(composerWidth: width, composerHeight: composerHeight, displayScale: scale)

          // 1. Composer glass: both top (`minY`) and height (`bottom - top`) lie on the pixel grid,
          //    and the anchored bottom edge (`minY + height`) never moves from `expectedGlassBottom`.
          let snappedGlassTop = AutocompleteSimulation.snapEdge(frame.glassRect.minY, scale: scale)
          let snappedGlassHeight = AutocompleteSimulation.snapEdge(frame.glassRect.height, scale: scale)
          #expect(abs(frame.glassRect.minY - snappedGlassTop) < eps)
          #expect(abs(frame.glassRect.height - snappedGlassHeight) < eps)
          #expect(
            abs((snappedGlassTop + snappedGlassHeight) - expectedGlassBottom) < eps,
            "Glass anchored bottom edge must never flicker at scale \(scale), composerHeight \(composerHeight), step \(stepIndex)"
          )
          #expect(abs(frame.glassRect.maxY - expectedGlassBottom) < eps)

          // 2. List window: anchored at the composer bar's top (`y = 0`), growing upward to `-listHeight`.
          let snappedListTop = AutocompleteSimulation.snapEdge(-frame.listHeight, scale: scale)
          let snappedListHeight = AutocompleteSimulation.snapEdge(frame.listHeight, scale: scale)
          #expect(abs(snappedListTop + snappedListHeight) < eps)

          // 3. Suggestion rows: in bottom order, row 0 sits on the anchored bottom of the list window
          //    (`maxY == listHeight`, or `0` in composer-top coordinates), and each row above it has its
          //    bottom edge anchored to the top edge of the row below it with zero pixel gap/overlap.
          guard !frame.rows.isEmpty else { continue }
          for row in frame.rows {
            let rTop = AutocompleteSimulation.snapEdge(row.rect.minY, scale: scale)
            let rHeight = AutocompleteSimulation.snapEdge(row.rect.height, scale: scale)
            let rBottom = AutocompleteSimulation.snapEdge(row.rect.maxY, scale: scale)
            #expect(abs(row.rect.minY - rTop) < eps)
            #expect(abs(row.rect.height - rHeight) < eps)
            #expect(abs((rTop + rHeight) - rBottom) < eps)
          }

          if let row0 = frame.rows.first(where: { $0.id == items[0].id }) {
            let row0TopInComposer = AutocompleteSimulation.snapEdge(row0.rect.minY - frame.listHeight, scale: scale)
            let row0Height = AutocompleteSimulation.snapEdge(row0.rect.height, scale: scale)
            #expect(
              abs(row0TopInComposer + row0Height) < eps,
              "Bottom-anchored row 0 bottom edge in composer space must never flicker at scale \(scale), step \(stepIndex)"
            )
          }

          if let row1 = frame.rows.first(where: { $0.id == items[1].id }), row1.rect.height > 0 {
            let row1TopInComposer = AutocompleteSimulation.snapEdge(row1.rect.minY - frame.listHeight, scale: scale)
            let row1Height = AutocompleteSimulation.snapEdge(row1.rect.height, scale: scale)
            let expectedRow1BottomInComposer = -expectedRow0Height
            #expect(
              abs((row1TopInComposer + row1Height) - expectedRow1BottomInComposer) < eps,
              "Row 1 bottom edge anchored on top of settled row 0 must never flicker while its slot grows/collapses at scale \(scale), step \(stepIndex)"
            )
          }

          let sortedRows = frame.rows.filter { $0.rect.height > 0 }.sorted { $0.rect.minY < $1.rect.minY }
          for idx in 1..<sortedRows.count {
            #expect(
              abs(sortedRows[idx].rect.minY - sortedRows[idx - 1].rect.maxY) < eps,
              "Adjacent rows share the exact pixel-snapped edge with no 1px gap or overlap"
            )
          }
        }
      }
    }
  }
}
