import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

/// Serialized: the tests share What’s New’s seen IDs.
@MainActor
@Suite(.serialized)
struct WhatsNewTests {
  func feature(_ id: String, day: String = "2026-10-06") -> WhatsNewEntry {
    .feature(id: id, day: day, title: id, symbol: "sparkles", tint: .blue, summary: "s", details: [], example: "e")
  }

  func smaller(_ id: String, day: String = "2026-10-06") -> WhatsNewEntry {
    .smaller(id: id, day: day, title: id, symbol: "sparkles", summary: "s")
  }

  func home(_ entries: [WhatsNewEntry]) -> HomeFeature.State {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    home.whatsNew = WhatsNewFeature.State(entries: entries)
    return home
  }

  /// Every ID What’s New listed before features and smaller changes, as of
  /// anomaly/main 275b42b3. Seen state is stored by these IDs.
  static let previousIDs: Set<String> = [
    "transcript-keyboard-space", "share-sheet-sends", "run-error-line", "model-list-and-level-meter",
    "new-messages-divider", "answer-from-the-bar", "browser-push-in", "stop-runs-your-steer", "model-switch-rule",
    "new-session-recent-projects", "steer-moves-work-to-background", "ride-out-drops", "drawer-title-dims-offline",
    "paste-as-a-card", "drawer-one-edge", "call-voice", "share-opened-files", "connection-heartbeat", "shell-glyph",
    "server-switcher", "always-notify", "send-never-waits", "hold-stop-to-call", "working-orb", "math-and-diagrams",
    "session-switch-cache", "request-dock", "siri-shortcuts-spotlight", "dictation-keeps-going", "photos-zoom",
    "drawer-peek", "steering-menu", "link-previews", "retry-failed-send", "pair-from-anywhere", "mute-sessions",
    "tool-images-whole", "voice-webrtc-weak-connection", "status-orb-and-arrival-glow", "media-drag-to-dismiss",
    "attachment-menu-hold", "dictation-send", "voice-manages-sessions", "notify-when-done", "voice-messages",
    "catch-up-shortcuts", "voice-gpt-live", "voice-live-activity", "voice-call-captions", "problem-reports",
    "camera-controls", "voice-calls-keep-going", "voice-calls-from-composer", "app-icon-badge", "drawer-keeps-keyboard",
  ]

  @Test
  func onlyUnseenFeaturesShowTheButton() {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = ["a"] }
    let state = WhatsNewFeature.State(entries: [smaller("fix"), feature("b"), feature("a")])
    #expect(state.unseenFeatures.map(\.id) == ["b"])
    #expect(state.showsButton)

    $seenIDs.withLock { $0 = ["a", "b"] }
    #expect(state.unseenFeatures.isEmpty)
    #expect(!state.showsButton, "An unseen smaller change never brings the row back")
    #expect(!state.isNew(state.entries[0]), "Smaller changes carry no dot")
  }

  /// The drawer reads `showsButton` on every build: it short-circuits, and
  /// agrees with the unseen list for every mix of seen, smaller and developer entries.
  @Test
  func showsButtonMatchesTheUnseenFeatures() {
    @Shared(.whatsNewSeenIDs) var seenIDs
    @Shared(.whatsNewButtonEnabled) var isButtonEnabled
    let dev = WhatsNewEntry.feature(id: "dev", day: "2026-10-06", audience: .developer, title: "d", symbol: "hammer",
                                    tint: .gray, summary: "s", details: [], example: "e")
    let lists: [[WhatsNewEntry]] = [[], [smaller("fix")], [dev], [feature("b"), feature("a")], [smaller("fix"), dev, feature("a")]]
    let seens: [Set<String>] = [[], ["a"], ["a", "b"], ["fix", "dev", "a", "b"]]
    defer { $isButtonEnabled.withLock { $0 = true } }
    for enabled in [true, false] {
      $isButtonEnabled.withLock { $0 = enabled }
      for seen in seens {
        $seenIDs.withLock { $0 = seen }
        for entries in lists {
          let state = WhatsNewFeature.State(entries: entries)
          #expect(state.showsButton == (enabled && !state.unseenFeatures.isEmpty), "\(entries.map(\.id)) seen \(seen)")
        }
      }
    }
  }

  @Test
  func whatsNewStaysMarkedWhileReadingAndIsSeenOnClosing() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: WhatsNewFeature.State(entries: [smaller("fix"), feature("b"), feature("a")])) {
      WhatsNewFeature()
    }
    await store.send(.buttonTapped) { $0.isPresented = true }
    await store.send(.viewed) { $0.wasViewed = true }
    #expect(store.state.isNew(store.state.features[0]), "The dot stays while the page is open")
    #expect(store.state.showsButton)

    await store.send(.closed) {
      $0.isPresented = false
      $0.wasViewed = false
      $0.$seenIDs.withLock { $0 = ["fix", "a", "b"] }
    }
    #expect(!store.state.showsButton)
  }

  @Test
  func closingWithoutReadingMarksNothing() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: WhatsNewFeature.State(entries: [feature("a")])) { WhatsNewFeature() }
    await store.send(.closed)
    #expect(store.state.showsButton)
  }

  @Test
  func hidingTurnsTheButtonOffUntilSettingsBringsItBack() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: WhatsNewFeature.State(entries: [feature("a")])) {
      WhatsNewFeature()
    }
    await store.send(.hideTapped) {
      $0.$isButtonEnabled.withLock { $0 = false }
    }
    #expect(!store.state.showsButton)
    #expect(store.state.unseenFeatures.map(\.id) == ["a"], "Hiding doesn’t mark anything seen")

    await store.send(.buttonEnabledChanged(true)) {
      $0.$isButtonEnabled.withLock { $0 = true }
    }
    #expect(store.state.showsButton)
  }

  @Test
  func anUpdatesNewFeatureBringsTheButtonBackButASmallerChangeDoesNot() {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = ["a"] }
    let withFix = WhatsNewFeature.State(entries: [smaller("fix", day: "2026-10-20"), feature("a")])
    #expect(!withFix.showsButton)
    let withFeature = WhatsNewFeature.State(entries: [feature("b", day: "2026-10-20"), feature("a")])
    #expect(withFeature.unseenFeatures.map(\.id) == ["b"])
    #expect(withFeature.showsButton)
  }

  /// The entries shipped after the split: every day after it, plus the few
  /// added on the split day itself.
  static var addedSinceSplit: [String] {
    WhatsNewEntry.all
      .filter { addedOnSplitDay.contains($0.id) || WhatsNewDay(day: $0.day, entries: []).id > "2026-10-12" }
      .map(\.id)
  }

  static let addedOnSplitDay: Set<String> = [
    "whats-new-page", "transcript-day-stamps", "catch-up-returns-to-drawer", "rich-link-previews",
  ]

  @Test
  func splitDayAdditionsEachNameAnEntry() {
    let all = Set(WhatsNewEntry.all.map(\.id))
    #expect(addedOnSplitDayMissing(from: all).isEmpty, "No entry with this ID: \(addedOnSplitDayMissing(from: all))")
    #expect(Self.addedOnSplitDay.isDisjoint(with: Self.previousIDs))
  }

  private func addedOnSplitDayMissing(from all: Set<String>) -> [String] {
    Self.addedOnSplitDay.subtracting(all).sorted()
  }

  /// Someone who saw every entry before the split sees nothing new: merged
  /// features kept their newest entry’s ID.
  @Test
  func seenIDsCarryOverFromTheEntriesBeforeTheSplit() {
    @Shared(.whatsNewSeenIDs) var seenIDs
    // Entries shipped after the split: new to everyone, not carried over.
    let added = Set(Self.addedSinceSplit)
    let addedFeatures = WhatsNewEntry.features.filter { added.contains($0.id) }.map(\.id)
    let shipped = Set(WhatsNewEntry.all.map(\.id)).subtracting(added)
    #expect(shipped.isSubset(of: Self.previousIDs), "Every entry keeps an ID people may already have seen")

    $seenIDs.withLock { $0 = Self.previousIDs }
    let state = WhatsNewFeature.State()
    #expect(state.unseenFeatures.map(\.id) == addedFeatures, "Only features shipped since are new")

    // Seen everything but the newest of the merged voice entries: Voice Calls is new.
    $seenIDs.withLock { $0 = Self.previousIDs.union(added).subtracting(["call-voice"]) }
    #expect(WhatsNewFeature.State().unseenFeatures.map(\.id) == ["call-voice"])

    // Seen only that newest one: the whole merged feature counts as seen.
    $seenIDs.withLock { $0 = Self.previousIDs.union(added).subtracting(["voice-gpt-live", "voice-live-activity", "hold-stop-to-call"]) }
    #expect(WhatsNewFeature.State().unseenFeatures.isEmpty)
    #expect(!WhatsNewFeature.State().showsButton)
  }

  @Test
  func homePushesWhatsNewFromTheDrawerAndClosingMarksItSeen() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: home([feature("a")])) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.whatsNew(.buttonTapped))
    #expect(store.state.isSettingsShown, "It pushes like Settings")
    #expect(store.state.whatsNew.isPresented)
    #expect(store.state.whatsNew.showsButton, "The row stays until the page closes")

    await store.send(.whatsNew(.viewed))
    // Back (the binding), as the back swipe and VoiceOver's escape close it.
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false)))
    await store.receive(\.whatsNew.closed)
    #expect(!store.state.isSettingsShown)
    #expect(!store.state.whatsNew.isPresented)
    #expect(!store.state.whatsNew.showsButton)
  }

  @Test
  func readingItInSettingsMarksItSeenWhenSettingsCloses() async {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let store = TestStore(initialState: home([feature("a")])) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.settingsTapped)
    #expect(!store.state.whatsNew.isPresented)
    await store.send(.whatsNew(.viewed))
    #expect(store.state.whatsNew.showsButton)
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false)))
    await store.receive(\.whatsNew.closed)
    #expect(!store.state.isSettingsShown)
    #expect(!store.state.whatsNew.showsButton)
  }

  @Test
  func tryItTypesAPromptInANewSessionWithoutSendingIt() async {
    let store = TestStore(initialState: home([feature("a")])) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.whatsNew(.buttonTapped))

    await store.send(.whatsNew(.tryTapped(.prompt("Draw a flowchart"), from: "a")))
    await store.receive(\.whatsNew.closed)
    #expect(!store.state.isSettingsShown)
    #expect(store.state.drawerCloseRequests == 1, "The drawer closes onto the session")
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draft == "Draw a flowchart")
    #expect(store.state.sessionDetail?.isSubmittingPrompt != true)
  }

  @Test
  func closingSettingsWithoutWhatsNewSendsNothingMore() async {
    let store = TestStore(initialState: home([feature("a")])) { HomeFeature() }
    await store.send(.settingsTapped) {
      $0.isSettingsShown = true
      $0.syncTranscriptCover()
    }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
    }
  }

  /// Every Settings page an entry opens pushes on What’s New’s own stack,
  /// over the entry’s page it was tapped on, and Back pops just that page.
  @Test
  func openPushesItsSettingsPageOverTheEntrysPage() async {
    let pages: [WhatsNewEntry.SettingsDestination] = [
      .themes, .sessions, .voice, .notifications, .servers, .experimental, .experiment("in-app-browser"), .developer,
    ]
    let entryIDs = ["a", "fix"]
    var state = home([feature("a")])
    state.isSettingsShown = true
    state.whatsNew.isPresented = true
    let store = TestStore(initialState: state) { HomeFeature() }
    for page in pages {
      for entryID in entryIDs {
        await store.send(.whatsNew(.tryTapped(.open(page), from: entryID))) {
          $0.whatsNew.settingsPage = .init(destination: page, entryID: entryID)
        }
        await store.send(.whatsNew(.settingsPageClosed)) {
          $0.whatsNew.settingsPage = nil
        }
      }
    }
  }

  /// Closing What’s New over a pushed Settings page drops the page too.
  @Test
  func closingWhatsNewDropsItsSettingsPage() async {
    var state = home([feature("a")])
    state.isSettingsShown = true
    state.whatsNew.isPresented = true
    let store = TestStore(initialState: state) { HomeFeature() }
    await store.send(.whatsNew(.tryTapped(.open(.themes), from: "a"))) {
      $0.whatsNew.settingsPage = .init(destination: .themes, entryID: "a")
    }
    await store.send(.binding(BindingAction<HomeFeature.State>.allCasePaths.isSettingsShown.embed(false))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
      $0.whatsNew.settingsPage = nil
    }
  }

  /// Try It opens a new session on this server, in the most recent
  /// project, with the prompt typed in and nothing sent.
  @Test
  func tryItTypesThePromptInANewSessionOnThisServerWithoutSendingIt() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let projects = [
      OpenCodeProject(id: "p1", name: "web", directory: "/srv/web"),
      OpenCodeProject(id: "p2", name: "api", directory: "/srv/api"),
    ]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    state.whatsNew = WhatsNewFeature.State(entries: [feature("a")])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    let generation = state.detailGeneration
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.createSession = { _, _, _ throws(OpenCodeClientError) in
        Issue.record("Try It must not create a session")
        throw OpenCodeClientError(message: "Unexpected")
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Try It must not send") }
    }

    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 1
      $0.detailGeneration = generation + 1
      var draft = SessionFeature.State(
        server: server, draftProject: projects[0], projects: projects, navigationID: generation + 1
      )
      draft.setTyped("List my sessions")
      $0.sessionDetail = draft
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
    #expect(store.state.sessionDetail?.isDraft == true)
    #expect(store.state.sessionDetail?.draft == "List my sessions")
    #expect(store.state.sessionDetail?.isSubmittingPrompt != true)
  }

  /// There's one new-session draft: Try It over one with words in it keeps
  /// them and types the prompt below, on the same screen.
  @Test
  func tryItKeepsTheOpenDraftsWordsAndTypesThePromptBelowThem() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let projects = [OpenCodeProject(id: "p1", name: "web", directory: "/srv/web")]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, draftProject: projects[0], projects: projects)
    state.sessionDetail?.draft = "Half a thought"
    state.whatsNew = WhatsNewFeature.State(entries: [feature("a")])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.composerPersistence = .inMemory()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Try It must not send") }
    }

    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 1
      $0.sessionDetail?.draft = "Half a thought\n\nList my sessions"
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
  }

  /// Tapping Try It again types its prompt once: the words, their spacing
  /// and the attachment stay as they were.
  @Test
  func tryItAgainLeavesTheDraftAsItIs() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let projects = [OpenCodeProject(id: "p1", name: "web", directory: "/srv/web")]
    let photo = OpenCodeOutgoingAttachment(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000041")!,
      data: Data("photo".utf8), mime: "image/png", name: "photo.png"
    )
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, draftProject: projects[0], projects: projects)
    state.sessionDetail?.draft = "  Half a thought \n"
    state.sessionDetail?.pendingAttachments = [photo]
    state.whatsNew = WhatsNewFeature.State(entries: [feature("a")])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.composerPersistence = .inMemory()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Try It must not send") }
    }

    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 1
      $0.sessionDetail?.draft = "  Half a thought \n\n\nList my sessions"
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
    await store.send(.whatsNew(.buttonTapped)) {
      $0.isSettingsShown = true
      $0.syncTranscriptCover()
      $0.whatsNew.isPresented = true
    }
    await store.send(.whatsNew(.tryTapped(.prompt(" List my sessions\n"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 2
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
    #expect(store.state.sessionDetail?.pendingAttachments == [photo])
  }

  /// A repeat tap after Try It opened a fresh draft doesn't type the prompt twice.
  @Test
  func tryItTwiceFromNoDraftTypesThePromptOnce() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let projects = [OpenCodeProject(id: "p1", name: "web", directory: "/srv/web")]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    state.whatsNew = WhatsNewFeature.State(entries: [feature("a")])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    let generation = state.detailGeneration
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.composerPersistence = .inMemory()
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Try It must not send") }
    }

    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 1
      $0.detailGeneration = generation + 1
      var draft = SessionFeature.State(
        server: server, draftProject: projects[0], projects: projects, navigationID: generation + 1
      )
      draft.draft = "List my sessions"
      $0.sessionDetail = draft
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
    await store.send(.whatsNew(.buttonTapped)) {
      $0.isSettingsShown = true
      $0.syncTranscriptCover()
      $0.whatsNew.isPresented = true
    }
    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 2
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
  }

  /// A saved new-session draft comes back when Try It opens one, with the
  /// prompt below its words.
  @Test
  func tryItKeepsASavedDraftsWordsAndTypesThePromptBelowThem() async {
    let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")
    let projects = [OpenCodeProject(id: "p1", name: "web", directory: "/srv/web")]
    let persistence = ComposerPersistence.inMemory()
    persistence.scheduleDraft(server.persistenceID, nil, nil, .init(text: "Half a thought"))
    var state = HomeFeature.State(server: server, snapshot: .init(projects: projects, sessions: [], activeSessionIDs: []))
    state.sessionDetail = nil
    state.whatsNew = WhatsNewFeature.State(entries: [feature("a")])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    let generation = state.detailGeneration
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.composerPersistence = persistence
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in Issue.record("Try It must not send") }
    }

    await store.send(.whatsNew(.tryTapped(.prompt("List my sessions"), from: "a"))) {
      $0.isSettingsShown = false
      $0.syncTranscriptCover()
      $0.drawerCloseRequests = 1
      $0.detailGeneration = generation + 1
      var draft = SessionFeature.State(
        server: server, draftProject: projects[0], projects: projects, navigationID: generation + 1
      )
      draft.draft = "Half a thought\n\nList my sessions"
      $0.sessionDetail = draft
    }
    await store.receive(\.whatsNew.closed) {
      $0.whatsNew.isPresented = false
    }
  }

  @Test
  func eachDayIsOneSectionHoldingExactlyItsEntries() {
    let entries = [
      feature("c", day: "2026-10-07"), feature("b"), feature("a"),
      feature("z", day: "2026-10-05"), feature("late", day: "2026-10-07"),
    ]
    let days = WhatsNewDay.group(entries)
    #expect(days.map(\.id) == ["2026-10-07", "2026-10-06", "2026-10-05"])
    #expect(days.map { $0.entries.map(\.id) } == [["c", "late"], ["b", "a"], ["z"]])
  }

  @Test
  func shippedFeaturesAndSmallerChangesGroupIntoUniqueDays() {
    for list in [WhatsNewEntry.features, WhatsNewEntry.smallerChanges] {
      let days = WhatsNewDay.group(list)
      #expect(Set(days.map(\.id)).count == days.count)
      #expect(days.flatMap(\.entries) == list, "Every entry appears once, in its day, in order")
    }
  }

  @Test
  func developerFeaturesStayOutOfTheMainListAndUnseenBadge() {
    let dev = WhatsNewEntry.feature(
      id: "dev-tool", day: "2026-10-13", audience: .developer, title: "Dev Tool",
      symbol: "hammer", tint: .orange, summary: "s", details: ["d"], example: "e"
    )
    let state = WhatsNewFeature.State(entries: [dev])
    state.$seenIDs.withLock { $0 = [] }
    state.$isButtonEnabled.withLock { $0 = true }
    #expect(state.features.isEmpty)
    #expect(state.developerFeatures == [dev])
    #expect(state.unseenFeatures.isEmpty)
    #expect(!state.showsButton, "Developer-only entries never bring back the drawer What’s New button")
    #expect(WhatsNewEntry.developerFeatures.map(\.id).contains("mac-motion-playgrounds"))
    #expect(!WhatsNewEntry.features.map(\.id).contains("mac-motion-playgrounds"))
  }

  @Test
  func shippedEntriesAreWellFormed() {
    let entries = WhatsNewEntry.all
    #expect(Set(entries.map(\.id)).count == entries.count, "IDs are unique")
    let dates = entries.compactMap { Calendar.current.date(from: $0.day) }
    #expect(dates.count == entries.count)
    #expect(dates == dates.sorted(by: >), "Newest first")
    #expect(WhatsNewEntry.features.count >= 10)
    #expect(!WhatsNewEntry.developerFeatures.isEmpty)
    #expect(!WhatsNewEntry.smallerChanges.isEmpty)
    #expect(WhatsNewEntry.features.count + WhatsNewEntry.developerFeatures.count + WhatsNewEntry.smallerChanges.count == entries.count)
    #expect(!entries.contains { $0.id == "problem-reports" }, "Report a Problem is gone from the app")
    for entry in entries {
      #expect(!entry.title.isEmpty && !entry.summary.isEmpty)
      let text = ([entry.title, entry.summary, entry.example ?? ""] + entry.details).joined(separator: " ")
      for stale in [
        "Advanced settings", "Settings → Advanced", "Settings › Advanced", "Settings → Diagnostics",
        "Settings → Change", "Phone Reports", "Voice Mode", "Messages theme", "Rendering Theme",
        "Transcript Rhythm",
      ] {
        #expect(!text.contains(stale), "\(entry.id) names \(stale), which no longer exists")
      }
      #expect(text.range(of: "\\bchat\\b", options: [.regularExpression, .caseInsensitive]) == nil,
              "\(entry.id) says “chat”; the app says “session”")
      switch entry.kind {
      case .feature:
        #expect(!entry.details.isEmpty, "\(entry.id) has details for its page")
        #expect(entry.example?.isEmpty == false, "\(entry.id) says what to try")
      case .smaller:
        #expect(entry.audience == .everyone)
        #expect(entry.details.isEmpty && entry.example == nil, "\(entry.id) is one line")
      }
      if case let .open(.experiment(id)) = entry.destination {
        #expect(ExperimentalFeature(rawValue: id) != nil, "\(entry.id) opens an experiment that exists")
        #expect(ExperimentalFeature(rawValue: id)?.group != nil, "\(entry.id) opens a switch that's in the pane")
      }
      if case let .prompt(text) = entry.destination {
        #expect(!text.isEmpty, "\(entry.id) types a prompt")
      }
    }
    #expect(entries.contains { $0.destination == .open(.themes) }, "Themes opens its page")
  }
}

struct WhatsNewDotSymbolTests {
  /// A feature's symbol lights its own shape on the grid, not its bounds.
  @Test
  func aSymbolLightsItsShapeOnTheGrid() {
    let field = DotField(symbol: "plus", size: CGSize(width: 350, height: 220), pitch: 3.5)
    #expect(field.columns == 100 && field.rows == 62)
    let lit = Set(field.lit.map { $0.row * field.columns + $0.column })
    #expect(lit.contains(31 * 100 + 50), "The plus's centre is lit")
    let rows = field.lit.map(\.row), columns = field.lit.map(\.column)
    let top = rows.min()!, bottom = rows.max()!, left = columns.min()!, right = columns.max()!
    #expect(!lit.contains(top * 100 + left) && !lit.contains(bottom * 100 + right), "Its bounding box's corners stay dark")
    #expect(Double(field.lit.count) < Double((bottom - top + 1) * (right - left + 1)) * 0.6)
  }

  /// The sweep redraws the lit dots on the ambient clock; the thousands of
  /// unlit ones never change, so they're drawn once, not 30 times a second.
  @Test @MainActor
  func theSweepRedrawsOnlyTheLitDots() async throws {
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    WhatsNewDotSymbol.labDraws = (0, 0)
    // A test window's scene isn't foreground-active; the ambient clock only runs in one.
    let host = UIHostingController(rootView: WhatsNewDotSymbol(symbol: "plus", tint: .blue)
      .frame(width: 350, height: 220).environment(\.scenePhase, .active))
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    #expect(await eventually { WhatsNewDotSymbol.labDraws.unlit > 0 && WhatsNewDotSymbol.labDraws.lit > 0 })
    let start = WhatsNewDotSymbol.labDraws
    try await Task.sleep(for: .seconds(1))
    let end = WhatsNewDotSymbol.labDraws
    print("PERF_WHATS_NEW_DOTS lit=\(end.lit - start.lit) unlit=\(end.unlit - start.unlit)")
    #expect(end.lit - start.lit >= 10, "The sweep keeps moving")
    #expect(end.unlit == start.unlit, "The unlit grid isn't redrawn per tick")
  }
}

/// Try It lands through the paths the drawer, Catch Up and the call button
/// use, and keeps the page for what can't go now. Serialized: What's New's
/// seen IDs and the Voice settings are shared.
@MainActor
@Suite(.serialized)
struct WhatsNewTryItTests {
  let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  func session(_ id: String, updated: TimeInterval, parent: String? = nil, idle: Int64 = 2_000, viewed: Int64 = 1_000) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: "/project",
      updatedAt: Date(timeIntervalSince1970: updated), idleMilliseconds: idle, viewedMilliseconds: viewed, parentID: parent
    )
  }

  /// "read" open, "newer" and "older" unread, What's New pushed over the drawer.
  func home() -> HomeFeature.State {
    let sessions = [
      session("older", updated: 10),
      session("read", updated: 40, idle: 1_000, viewed: 1_000),
      session("newer", updated: 20),
    ]
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
    state.attentionSessionIDs = []
    state.sessionDetail = state.makeDetail(for: sessions[1])
    state.whatsNew.isPresented = true
    state.isSettingsShown = true
    return state
  }

  func store(_ state: HomeFeature.State) -> TestStoreOf<HomeFeature> {
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Offline in tests") }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test
  func modelListFromCatchUpOpensTheCardAsTheSession() async {
    var state = home()
    state.catchUp = .init(queue: ["newer", "older"], returnSessionID: "read")
    state.openCatchUpCard()
    let store = store(state)

    await store.send(.whatsNew(.tryTapped(.modelList, from: "a")))
    #expect(store.state.catchUp == nil)
    #expect(!store.state.isSettingsShown)
    #expect(store.state.sessionDetail?.session?.id == "newer")
    #expect(store.state.sessionDetail?.readsOnView == true, "The card reads as any open session")
    #expect(!store.state.isUnread(store.state.sessions.first { $0.id == "newer" }!))
    await store.receive(\.sessionDetail.presented.modelButtonTapped)
    #expect(store.state.sessionDetail?.activePicker == .model)
  }

  @Test
  func modelListAfterAllCaughtUpReturnsWhereCatchUpWouldHave() async {
    var state = home()
    state.catchUp = .init(queue: ["newer"], returnSessionID: "read")
    state.openCatchUpCard()
    // The last card was dismissed, before Catch Up closes itself.
    state.catchUp?.queue = []
    let store = store(state)

    await store.send(.whatsNew(.tryTapped(.modelList, from: "a")))
    #expect(store.state.catchUp == nil)
    #expect(store.state.sessionDetail?.session?.id == "read", "Back to the session Catch Up started from")
    #expect(store.state.sessionDetail?.readsOnView == true)
    #expect(!store.state.isDrawerOpen, "Try It shows the session, not the drawer Back would return to")
  }

  @Test
  func modelListGoesToThePushedSubagentAndClosesItsPage() async {
    var state = home()
    let child = session("child", updated: 30, parent: "read")
    let root = state.sessionDetail!.session!
    state.sessionDetail?.familySessions = [root, child]
    state.pushSubagent(child)
    let top = state.subagentStack.last!.id
    state.subagentStack[id: top]?.browser.pageID = UUID()
    state.subagentStack[id: top]?.browser.url = URL(string: "https://example.com")
    let store = store(state)

    await store.send(.whatsNew(.tryTapped(.modelList, from: "a")))
    await store.receive(\.subagentStack[id: top].browser.closeTapped)
    await store.receive(\.subagentStack[id: top].modelButtonTapped)
    #expect(store.state.subagentStack.last?.activePicker == .model, "The screen on top gets the list")
    #expect(store.state.subagentStack.last?.browser.isOpen == false)
    #expect(store.state.sessionDetail?.activePicker != .model, "Not the covered root")
  }

  @Test
  func modelListWithNothingOpenStartsADraft() async {
    var state = home()
    state.sessionDetail = nil
    let store = store(state)
    await store.send(.whatsNew(.tryTapped(.modelList, from: "a")))
    #expect(store.state.sessionDetail?.isDraft == true)
    await store.receive(\.sessionDetail.presented.modelButtonTapped)
  }

  @Test
  func aNewSessionWhileOfflineKeepsThePage() async {
    var state = home()
    state.connectionStatus = .disconnected
    let store = store(state)
    for destination in [WhatsNewEntry.Destination.newSession, .prompt("Draw a flowchart")] {
      await store.send(.whatsNew(.tryTapped(destination, from: "a")))
      #expect(store.state.isSettingsShown, "What’s New stays up")
      #expect(store.state.whatsNew.isPresented)
      #expect(store.state.drawerCloseRequests == 0, "The drawer stays open")
      #expect(store.state.sessionDetail?.session?.id == "read")
    }
  }

  @Test
  func aCallBeforeVoiceIsSetUpPushesVoiceSettingsOnThePage() async {
    @Shared(.voiceModeEnabled) var voiceModeEnabled = false
    @Shared(.openAIAPIKey) var openAIAPIKey: String?
    $voiceModeEnabled.withLock { $0 = false }
    $openAIAPIKey.withLock { $0 = nil }
    let store = store(home())
    await store.send(.whatsNew(.tryTapped(.call, from: "call-voice")))
    #expect(store.state.isSettingsShown)
    #expect(store.state.whatsNew.isPresented, "The page stays What’s New, never a latched Settings")
    #expect(store.state.whatsNew.settingsPage == .init(destination: .voice, entryID: "call-voice"))
    #expect(store.state.drawerCloseRequests == 0)
    #expect(store.state.sessionDetail?.voice == nil)

    await store.send(.whatsNew(.settingsPageClosed))
    #expect(store.state.whatsNew.settingsPage == nil)
  }

  @Test
  func settingsAskedForOverWhatsNewShowsSettings() async {
    let store = store(home())
    await store.send(.settingsTapped)
    #expect(store.state.isSettingsShown)
    #expect(!store.state.whatsNew.isPresented, "The push shows Settings' root")
  }

  /// A Home replacement (a server switched from the server page) keeps the
  /// page when the push stays up, and otherwise marks what was read seen.
  @Test
  func whatsNewSurvivesAHomeReplacement() {
    @Shared(.whatsNewSeenIDs) var seenIDs
    $seenIDs.withLock { $0 = [] }
    let other = OpenCodeServer(url: "http://localhost:10", username: "", password: "")
    func replacing(keepsSettings: Bool) -> AppFeature.State {
      var state = AppFeature.State()
      state.home = home()
      state.home?.whatsNew.wasViewed = true
      let reducer = WhatsNewAcrossHomes(base: Reduce<AppFeature.State, AppFeature.Action> { state, _ in
        state.home = HomeFeature.State(server: other, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
        state.home?.isSettingsShown = keepsSettings
        return .none
      })
      _ = reducer.reduce(into: &state, action: .task)
      return state
    }

    let kept = replacing(keepsSettings: true)
    #expect(kept.home?.whatsNew.isPresented == true)
    #expect(kept.home?.whatsNew.wasViewed == true)
    #expect(seenIDs.isEmpty, "Still being read")

    let left = replacing(keepsSettings: false)
    #expect(left.home?.whatsNew.isPresented == false)
    #expect(seenIDs.isSuperset(of: WhatsNewEntry.all.map(\.id)), "Read, then taken away: seen")
  }
}
