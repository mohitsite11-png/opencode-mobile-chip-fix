import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization
import Testing
@testable import OpenCode

extension ComposerAutocompleteTests {
  // Session mentions (desktop beta `composer/model.ts`, `session-match.ts`, `prompt-parts.ts`)

  @Test
  func sessionTitleMatchingAndServerSearchFollowDesktop() {
    #expect(OpenCodeAutocompleteSession.matches(title: "Drawer polish pass", query: "pol"))
    #expect(OpenCodeAutocompleteSession.matches(title: "Drawer polish pass", query: "DRAWER pol"))
    #expect(OpenCodeAutocompleteSession.matches(title: "Drawer polish pass", query: "drawer "), "A trailing space asks for one more title word")
    #expect(!OpenCodeAutocompleteSession.matches(title: "Drawer", query: "drawer "))
    #expect(!OpenCodeAutocompleteSession.matches(title: "Drawer polish pass", query: "polish drawer"), "Words must be consecutive and in order")
    #expect(!OpenCodeAutocompleteSession.matches(title: "Redrawer", query: "drawer"), "Each query word starts a title word")
    #expect(OpenCodeAutocompleteSession.serverSearch(for: "Drawer pol") == "drawer")
    #expect(OpenCodeAutocompleteSession.serverSearch(for: "") == "")

    #expect(OpenCodeAutocompleteSession.isMentionable(mentionID("DrawerPolish")))
    #expect(!OpenCodeAutocompleteSession.isMentionable("ses_short"))
    #expect(OpenCodeAutocompleteSession(id: "ses_x", title: "  ", project: "", updatedAt: .distantPast).title == "New Session")
    #expect(drawerPolish.sentToken == "@session:\(mentionID("DrawerPolish"))")

    // Only the mention already open keeps single spaces in its query.
    #expect(
      AutocompleteTrigger.detect(in: "@drawer pol", openMentionKey: "at:0")
        == AutocompleteTrigger(mode: .mention, query: "drawer pol", key: "at:0", utf16Start: 0, utf16End: 11)
    )
    #expect(AutocompleteTrigger.detect(in: "@drawer pol") == nil)
    #expect(AutocompleteTrigger.detect(in: "@drawer  pol", openMentionKey: "at:0") == nil, "A double space ends the mention")
    #expect(AutocompleteTrigger.detect(in: "Check @drawer pol", openMentionKey: "at:0") == nil)
    #expect(
      AutocompleteTrigger.detect(in: "Check @drawer pol", openMentionKey: "at:6")?.query == "drawer pol"
    )
  }

  @Test
  func sessionRowsSitBetweenSubagentsAndFilesWithDesktopLimits() {
    let sessions = (0..<10).map { index in
      OpenCodeAutocompleteSession(
        id: mentionID("Drawer\(index)"),
        title: "Drawer \(index)",
        project: "opencode-ios",
        updatedAt: Date(timeIntervalSince1970: Double(2_000 - index))
      )
    }
    var state = ComposerAutocompleteState()
    state.sessions = sessions
    state.activeTrigger = AutocompleteTrigger(mode: .mention, query: "", key: "at:0", utf16Start: 0, utf16End: 1)
    #expect(state.matchingSessions(for: state.activeTrigger!) == Array(sessions.prefix(5)), "5 recent sessions with an empty query")
    state.activeTrigger?.query = "drawer"
    #expect(state.matchingSessions(for: state.activeTrigger!) == Array(sessions.prefix(8)), "Up to 8 title matches")
    state.activeTrigger?.query = "drawer 3"
    #expect(state.matchingSessions(for: state.activeTrigger!) == [sessions[3]])

    let rows = AutocompleteFuzzy.displayRows(
      mode: .mention,
      query: "",
      skills: [sampleSkills[0]],
      agents: [sampleAgents[0]],
      files: sampleFiles,
      commands: [],
      sessions: [drawerPolish]
    )
    #expect(rows.map(\.kind) == [.skill, .agent, .session, .file, .file])
    let sessionRow = rows[2]
    #expect(sessionRow.id == "session:\(drawerPolish.id)")
    #expect(sessionRow.title == "Drawer Polish")
    #expect(sessionRow.label == "opencode-ios", "The project is the row's hint")
    #expect(sessionRow.draftToken == "@Drawer Polish")
    #expect(sessionRow.accessibilityLabel == "Session, Drawer Polish, opencode-ios")

    // Nothing fixed matches: sessions alone. A spaced query: sessions alone.
    let noFixed = AutocompleteFuzzy.displayRows(
      mode: .mention, query: "drawer", skills: sampleSkills, agents: [], files: [], commands: [], sessions: [drawerPolish]
    )
    #expect(noFixed.map(\.id) == ["session:\(drawerPolish.id)"])
    let spaced = AutocompleteFuzzy.displayRows(
      mode: .mention, query: "kit m", skills: sampleSkills, agents: [], files: sampleFiles, commands: [], sessions: []
    )
    #expect(spaced.isEmpty)
    // Commands never list sessions.
    let commands = AutocompleteFuzzy.displayRows(
      mode: .command, query: "", skills: [], agents: [], files: [], commands: sampleCommands, sessions: [drawerPolish]
    )
    #expect(!commands.contains(where: { $0.kind == .session }))
  }

  @Test
  func typingAtListsRecentRootSessionsSearchesAsYouTypeAndPicksAChip() async {
    let clock = TestClock()
    let searches = Mutex<[String]>([])
    let project = OpenCodeProject(id: "proj_1", name: "opencode-ios", directory: session.directory)
    let current = OpenCodeSession(
      id: mentionID("Current"),
      title: "Drawer Current",
      projectID: "proj_1",
      directory: session.directory,
      updatedAt: Date(timeIntervalSince1970: 1_950)
    )
    func payload(_ seed: String, _ title: String, _ projectID: String, _ directory: String, _ updated: Double) -> OpenCodeSession {
      OpenCodeSession(
        id: mentionID(seed), title: title, projectID: projectID, directory: directory,
        updatedAt: Date(timeIntervalSince1970: updated)
      )
    }
    let polish = payload("DrawerPolish", "Drawer Polish", "proj_1", session.directory, 1_900)
    let voice = payload("Voice", "Voice Call Retries", "proj_2", "/Users/kit/code/opencode", 1_800)
    let gestures = payload("Gestures", "Drawer Gestures", "proj_1", session.directory, 1_700)
    let malformed = OpenCodeSession(
      id: "ses_short", title: "Drawer Broken", projectID: "proj_1", directory: session.directory,
      updatedAt: Date(timeIntervalSince1970: 1_990)
    )
    let all = [current, malformed, polish, voice, gestures]

    let store = makeStore(
      state: SessionFeature.State(
        server: server,
        session: current,
        cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
        initialTranscriptRequestIsExternal: true
      ),
      configureState: {
        $0.projects = [project]
        $0.autocomplete.loadedCatalogDirectoryKey = session.directory
        $0.autocomplete.skills = sampleSkills
      },
      configureDependencies: {
        $0.continuousClock = clock
        $0.openCodeClient.findFiles = { _, _, query, _ in query.isEmpty ? sampleFiles : [] }
        $0.openCodeClient.mentionSessions = { _, search, limit in
          #expect(limit == 50)
          searches.withLock { $0.append(search) }
          return search.isEmpty ? all : all.filter { OpenCodeAutocompleteSession.matches(title: $0.title, query: search) }
        }
      }
    )
    let polishRow = OpenCodeAutocompleteSession(polish, projects: [project])
    let voiceRow = OpenCodeAutocompleteSession(voice, projects: [project])
    let gesturesRow = OpenCodeAutocompleteSession(gestures, projects: [project])
    #expect(polishRow.project == "opencode-ios")
    #expect(voiceRow.project == "opencode", "Outside known projects the folder names the project")

    // `@` asks at once for recent root sessions.
    await store.send(\.binding.draft, "@") {
      $0.draft = "@"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "", key: "at:0", utf16Start: 0, utf16End: 1)
      $0.autocomplete.fileSearchGeneration = 1
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = ""
      $0.autocomplete.sessionSearch = ""
      $0.autocomplete.recomputeRows()
    }
    await store.receive(.autocomplete(.sessionsLoaded(search: "", sessions: all))) {
      // This session and incomplete IDs never show.
      $0.autocomplete.sessions = [polishRow, voiceRow, gesturesRow]
      $0.autocomplete.answeredSessionSearch = ""
      $0.autocomplete.recomputeRows()
    }
    await clock.advance(by: .milliseconds(120))
    await store.receive(.autocomplete(.filesLoaded(generation: 1, directory: session.directory, query: "", files: sampleFiles))) {
      $0.autocomplete.isSearchingFiles = false
      $0.autocomplete.files = sampleFiles
      $0.autocomplete.recomputeRows()
    }
    #expect(store.state.autocomplete.rows.map(\.kind) == [.skill, .skill, .skill, .session, .session, .session, .file, .file])
    #expect(store.state.autocomplete.isOpen)

    // Typing narrows by title and searches the first word after 100 ms.
    await store.send(\.binding.draft, "@drawer") {
      $0.draft = "@drawer"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "drawer", key: "at:0", utf16Start: 0, utf16End: 7)
      $0.autocomplete.fileSearchGeneration = 2
      $0.autocomplete.isSearchingFiles = true
      $0.autocomplete.lastFileSearchQuery = "drawer"
      $0.autocomplete.sessionSearch = "drawer"
      $0.autocomplete.recomputeRows()
    }
    #expect(store.state.autocomplete.rows.map(\.id) == ["session:\(polish.id)", "session:\(gestures.id)"])
    await clock.advance(by: .milliseconds(99))
    #expect(searches.withLock { $0 } == [""])
    await clock.advance(by: .milliseconds(1))
    await store.receive(.autocomplete(.sessionsLoaded(search: "drawer", sessions: [current, malformed, polish, gestures]))) {
      $0.autocomplete.answeredSessionSearch = "drawer"
    }
    await clock.advance(by: .milliseconds(20))
    await store.receive(.autocomplete(.filesLoaded(generation: 2, directory: session.directory, query: "drawer", files: []))) {
      $0.autocomplete.isSearchingFiles = false
      $0.autocomplete.files = []
      $0.autocomplete.recomputeRows()
    }

    // A space keeps the mention open for multi-word titles, without a new search.
    await store.send(\.binding.draft, "@drawer p") {
      $0.draft = "@drawer p"
      $0.autocomplete.activeTrigger = AutocompleteTrigger(mode: .mention, query: "drawer p", key: "at:0", utf16Start: 0, utf16End: 9)
      $0.autocomplete.recomputeRows()
    }
    #expect(store.state.autocomplete.rows.map(\.id) == ["session:\(polish.id)"])
    #expect(searches.withLock { $0 } == ["", "drawer"])

    // Picking inserts the `@<title>` chip.
    let expectedChip = chip(0, .session(polishRow))
    await store.send(.autocomplete(.confirmSelection)) {
      $0.draft = "@Drawer Polish "
      $0.autocomplete.chips = [expectedChip]
      $0.autocomplete.chooseGeneration = 1
      $0.autocomplete.lastChosenChip = expectedChip
      $0.autocomplete.lastChosenRowID = "session:\(polish.id)"
      $0.autocomplete.closePopover(dismissed: false)
    }
    #expect(expectedChip.token == "@Drawer Polish")
    #expect(expectedChip.sentToken == "@session:\(polish.id)")
  }

  @Test
  func sendingASessionChipSendsDesktopsTokenAndShiftsLaterMentionSpans() async throws {
    let captured = Mutex<(text: String, mentions: OpenCodeAutocompleteMentions?)?>(nil)
    let sessionChip = chip(1_001, .session(drawerPolish))
    let skillChip = chip(1_002, .skill(sampleSkills[0]))
    let idleGate = AsyncStream<Void>.makeStream()
    let sentText = "Ask @session:\(drawerPolish.id) about @kit-motion"

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.draft = "Ask @Drawer Polish about @kit-motion"
        $0.autocomplete.chips = [sessionChip, skillChip]
      },
      configureDependencies: {
        $0.openCodeClient.waitForIdle = { _, _ in
          for await _ in idleGate.stream { break }
        }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
          captured.withLock { $0 = (text, PromptAutocompleteMentions.current) }
        }
      }
    )

    await store.send(.sendTapped) {
      $0.draft = ""
      $0.autocomplete.chips = []
      $0.sessionLinks[drawerPolish.id] = .session(title: "Drawer Polish", parentID: nil)
    }
    await store.receive(\.promptAdmitted)
    await store.skipInFlightEffects()

    let sent = try #require(captured.withLock { $0 })
    #expect(sent.text == sentText)
    let skillMention = OpenCodeMention(text: "@kit-motion", start: 50, end: 61)
    #expect(sent.mentions?.skills == [OpenCodeSkillMention(id: "kit-motion", mention: skillMention)])
    #expect((sentText as NSString).substring(with: NSRange(location: 50, length: 11)) == "@kit-motion")
    #expect(store.state.items.last == .userText(id: store.state.lastSentItemID ?? "", text: sentText))

    // The wire body is desktop's `buildPromptRequest`: the text carries the
    // token, and no part or metadata names the session.
    let body = OpenCodeClient.promptBody(
      messageID: "msg_test",
      text: sent.text,
      attachments: [],
      files: [],
      delivery: nil,
      mentions: sent.mentions
    )
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? NSDictionary)
    let expected: NSDictionary = [
      "id": "msg_test",
      "text": sentText,
      "skills": [["id": "kit-motion", "mention": ["text": "@kit-motion", "start": 50, "end": 61]]],
    ]
    #expect(json == expected)
  }

  @Test
  func failedSessionMentionRetriesTheSameTextAndEditBringsTheChipBack() async {
    let sentTexts = Mutex<[String]>([])
    let sessionChip = chip(1_101, .session(drawerPolish))
    let skillChip = chip(1_102, .skill(sampleSkills[0]))
    let sentText = "Ask @session:\(drawerPolish.id) about @kit-motion"

    let store = makeStore(
      exhaustive: false,
      configureState: {
        $0.draft = "Ask @Drawer Polish about @kit-motion"
        $0.autocomplete.chips = [sessionChip, skillChip]
      },
      configureDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Missing", statusCode: 404)
        }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ throws(OpenCodeClientError) in
          sentTexts.withLock { $0.append(text) }
          throw OpenCodeClientError(message: "Couldn’t send prompt", statusCode: 400)
        }
      }
    )

    await store.send(.sendTapped)
    await store.receive(\.promptFailed)
    guard let failedID = store.state.failedSends.first?.id else {
      Issue.record("Expected a failed send")
      return
    }
    await store.send(.failedSendRetryTapped(failedID))
    await store.receive(\.promptFailed)
    #expect(sentTexts.withLock { $0 } == [sentText, sentText], "A retry resends the same words")

    guard let retriedID = store.state.failedSends.first?.id else {
      Issue.record("Expected the retry to fail")
      return
    }
    await store.send(.failedSendEditTapped(retriedID))
    #expect(store.state.draft == "Ask @Drawer Polish about @kit-motion", "Edit shows the title again, not the token")
    #expect(store.state.autocomplete.chips == [sessionChip, skillChip])
    #expect(AutocompleteTrigger.resolvedChipRanges(in: store.state.draft, chips: store.state.autocomplete.chips).count == 2)
  }

  @Test
  func sentSessionTokensRenderAsSessionLinks() {
    let id = mentionID("DrawerPolish")
    #expect(SessionLink.marked(plain: "No mentions here") == nil)
    let marked = SessionLink.marked(plain: "Ask @session:\(id) now")
    #expect(marked.map { SessionLink.ids(in: $0) } == [id])
    let presented = marked.flatMap { SessionLinkText.present($0, targets: [id: .session(title: "Drawer Polish", parentID: nil)]) }
    let shown = presented.map { String($0.text.characters) } ?? ""
    #expect(presented?.ids == [id])
    #expect(shown.hasPrefix("Ask ") && shown.hasSuffix(" now"))
    #expect(shown.contains("Drawer\u{00A0}Polish"), "The chip shows the session's title")
    #expect(!shown.contains("@session:"), "The token itself never shows")
    // The token holds `s_`, so Markdown's no-link fast path still takes the full scan.
    #expect(SessionLink.mayRenderID("Ask @session:\(id) now"))
    var markdown = AttributedString("Ask @session:\(id) now")
    SessionLink.mark(&markdown, markdown: "Ask @session:\(id) now")
    #expect(SessionLink.ids(in: markdown) == [id])
  }

  @Test
  func draftTextMapsSentTokensBackToChipTitles() throws {
    let sessionChip = chip(1_201, .session(drawerPolish))
    let skillChip = chip(1_202, .skill(sampleSkills[0]))
    let draft = "Ask @Drawer Polish about @kit-motion"
    guard case let .prompt(augmentation) = ComposerAutocompleteDraftResolution.resolve(draft: draft, chips: [sessionChip, skillChip]) else {
      Issue.record("Expected prompt augmentation")
      return
    }
    let sent = try #require(augmentation.text)
    #expect(sent == "Ask @session:\(drawerPolish.id) about @kit-motion")
    #expect(ComposerAutocompleteDraftResolution.draftText(fromSent: sent, chips: [sessionChip, skillChip]) == draft)

    // Without a session chip the sent text is the draft.
    guard case let .prompt(plain) = ComposerAutocompleteDraftResolution.resolve(draft: "Use @kit-motion", chips: [skillChip]) else {
      Issue.record("Expected prompt augmentation")
      return
    }
    #expect(plain.text == nil)
  }

  /// A complete generated session ID (`ses_` and 26 letters or digits).
  fileprivate func mentionID(_ seed: String) -> String {
    "ses_" + seed + String(repeating: "0", count: 26 - seed.count)
  }

  fileprivate var drawerPolish: OpenCodeAutocompleteSession {
    OpenCodeAutocompleteSession(
      id: mentionID("DrawerPolish"),
      title: "Drawer Polish",
      project: "opencode-ios",
      updatedAt: Date(timeIntervalSince1970: 1_900)
    )
  }
}

extension ComposerPersistenceTests {
  @Test
  func sessionMentionRidesTheOutboxAcrossRelaunchAsItsToken() async throws {
    let tempDir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let mentioned = OpenCodeAutocompleteSession(
      id: "ses_DrawerPolish00000000000000",
      title: "Drawer Polish",
      project: "OpenCode",
      updatedAt: Date(timeIntervalSince1970: 900)
    )
    let sessionChip = ComposerAutocompleteChip(id: UUID(uuidString: "00000000-0000-0000-0000-000000000901")!, item: .session(mentioned))
    let sentText = "Ask @session:\(mentioned.id) first"
    let firstGate = Gate()
    let firstPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))

    var initialState = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
      initialTranscriptRequestIsExternal: true
    )
    initialState.draft = "Ask @Drawer Polish first"
    initialState.autocomplete.chips = [sessionChip]

    let firstStore = TestStore(initialState: initialState) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = firstPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in await firstGate.wait() }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }
    firstStore.exhaustivity = .off(showSkippedAssertions: false)

    await firstStore.send(.task)
    await firstStore.send(.sendTapped)
    await firstStore.send(.sceneEnteredBackground)

    let stateFileURL = tempDir.appending(component: "composer-state.json")
    let frozenSnapshotData = try Data(contentsOf: stateFileURL)
    let outbox = firstPersistence.loadOutbox(server.persistenceID, session.id)
    #expect(outbox.map(\.pending.text) == [sentText], "The outbox keeps desktop's token, not the title")
    #expect(outbox.map(\.pending.chips) == [[sessionChip]], "and the chip, so Edit can show the title again")

    firstGate.open()
    await firstStore.receive(\.promptAdmitted)
    await firstStore.finish()
    try frozenSnapshotData.write(to: stateFileURL, options: .atomic)

    // Relaunch: the resumed send carries the same token.
    let secondPersistence = ComposerPersistence.make(storage: .live(tempDir), debounce: .seconds(60))
    let relaunchedTexts = LockIsolated<[String]>([])
    let secondStore = TestStore(
      initialState: SessionFeature.State(
        server: server,
        session: session,
        cachedItems: [.userText(id: "msg_existing", text: "Earlier")],
        initialTranscriptRequestIsExternal: true
      )
    ) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.composerPersistence = secondPersistence
      $0.promptOutbox = PromptOutbox()
      $0.undeliveredPrompts = UndeliveredPrompts()
      $0.sessionNotifications.callbackURL = { _ in nil }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in
        relaunchedTexts.withValue { $0.append(text) }
      }
      $0.openCodeClient.waitForIdle = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Idle wait not under test")
      }
    }
    secondStore.exhaustivity = .off(showSkippedAssertions: false)

    await secondStore.send(.task)
    await secondStore.receive(\.promptAdmitted)
    await secondStore.finish()

    #expect(relaunchedTexts.value == [sentText])
    #expect(secondStore.state.items.contains(.userText(id: firstID, text: sentText)))
  }
}
