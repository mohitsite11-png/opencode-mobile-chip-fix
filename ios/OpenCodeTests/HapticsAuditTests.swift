import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

extension HapticsClient {
  /// Records every haptic by its vocabulary name, and the call's cues as `voice.<cue>`.
  static func recording(_ log: LockIsolated<[String]>) -> Self {
    Self(
      play: { haptic in log.withValue { $0.append(haptic.rawValue) } },
      voice: { haptic in log.withValue { $0.append("voice.\(haptic.rawValue)") } }
    )
  }
}

/// Which interactions play which haptics (`.lab-output/haptics/README.md`).
@MainActor
struct HapticsAuditTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  private let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)

  private func sessionStore(
    _ state: SessionFeature.State? = nil,
    _ log: LockIsolated<[String]>,
    dependencies: (inout DependencyValues) -> Void = { _ in }
  ) -> TestStoreOf<SessionFeature> {
    let store = TestStore(initialState: state ?? SessionFeature.State(server: server, session: session, cachedItems: [])) {
      SessionFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.haptics = .recording(log)
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = { _, _ in }
      $0.openCodeClient.getSession = { _, _ in self.session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      dependencies(&$0)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test(arguments: [SessionFeature.Action.sendTapped, .queueTapped])
  func sendingSteeredOrQueuedIsOneTap(_ action: SessionFeature.Action) async {
    let log = LockIsolated<[String]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.draft = "Ship it"
    let store = sessionStore(state, log)
    await store.send(action)
    #expect(log.value == ["tap"])
    await store.skipInFlightEffects(strict: false)
  }

  /// Add answers the press with one tap; the photos it attached land
  /// silently, not one selection each (Kit: “should only be one on Add”).
  @Test func addingPhotosFromTheSheetIsOneHaptic() async {
    let log = LockIsolated<[String]>([])
    let library = withDependencies {
      $0.haptics = .recording(log)
      $0.photoLibrary.imageData = { _ in nil }
    } operation: { PlusPhotoLibrary() }
    library.toggle("p1")
    library.toggle("p2")
    #expect(log.value == ["selection", "selection"], "One per pick")
    log.setValue([])
    library.addPressed()
    let store = sessionStore(nil, log)
    for byte in [1, 2, 3] as [UInt8] {
      await store.send(.composerAttachments(.attachmentLanded(OpenCodeOutgoingAttachment(data: Data([byte]), mime: "image/jpeg"))))
    }
    #expect(store.state.pendingAttachments.count == 3)
    #expect(log.value == ["tap"])
    // A paste still ticks once as it lands.
    await store.send(.attachmentAdded(OpenCodeOutgoingAttachment(data: Data([4]), mime: "image/jpeg")))
    #expect(log.value == ["tap", "selection"])
  }

  /// Eight photos at most (Kit: “a limit of eight or something”); a tap past
  /// it warns instead of silently doing nothing.
  @Test func pickingPastTheLimitWarns() {
    let log = LockIsolated<[String]>([])
    let library = withDependencies {
      $0.haptics = .recording(log)
      $0.photoLibrary.imageData = { _ in nil }
    } operation: { PlusPhotoLibrary() }
    #expect(AttachmentPickerButton.maxPhotoSelection == 8)
    for index in 1...8 { library.toggle("p\(index)") }
    #expect(library.picks.count == 8)
    log.setValue([])
    library.toggle("p9")
    #expect(library.picks.count == 8)
    #expect(log.value == ["warning"])
    library.toggle("p3")
    library.toggle("p9")
    #expect(library.order(of: "p9") == 8)
  }

  /// Back keeps the picks on show (pill and badges) while the sheet folds.
  @Test func backKeepsThePicksShownWhileTheSheetFolds() {
    let library = withDependencies {
      $0.haptics = .recording(LockIsolated([]))
      $0.photoLibrary.imageData = { _ in nil }
    } operation: { PlusPhotoLibrary() }
    library.toggle("p1")
    library.toggle("p2")
    library.setAsidePicks()
    #expect(library.picks.isEmpty)
    #expect(library.shownPickCount == 2)
    #expect(library.order(of: "p2") == 2)
    library.resetClosingPicks()
    #expect(library.order(of: "p2") == nil)
  }

  @Test func aFailedSendIsAnError() async {
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log)
    await store.send(.promptFailed(
      sessionID: session.id,
      OpenCodeClientError(message: "Offline"),
      .init(messageID: "msg_1", text: "Ship it", attachments: [], requestEpoch: 1)
    ))
    #expect(log.value == ["error"])
  }

  @Test func answeringARequestIsOneSuccessNotATapAndASuccess() async throws {
    let permission = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_1","sessionID":"ses_1","action":"shell","resources":["git status"],
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"}}
    """#.utf8))
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log) {
      $0.openCodeClient.replyPermission = { _, _, _, _, _ in }
    }
    // A request that arrives while the session is open docks with a single attention tap.
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: []))))
    #expect(store.state.activePicker == nil)
    #expect(store.state.dockRequestID == permission.id)
    #expect(log.value == ["attention"])
    await store.send(.permissionReplyTapped(permission.id, .once))
    await store.receive(\.requestResponseFinished)
    #expect(log.value == ["attention", "success"])
  }

  @Test func aCoveredScreenLeavesTheArrivalToTheScreenOnTop() async throws {
    let permission = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_1","sessionID":"ses_1","action":"shell","resources":["git status"],
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"}}
    """#.utf8))
    let log = LockIsolated<[String]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.isCovered = true
    let store = sessionStore(state, log)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: []))))
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [permission], forms: []))))
    #expect(store.state.dockRequestID == permission.id)
    #expect(log.value.isEmpty)
  }

  @Test func anIncompleteFormIsAnError() async throws {
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(#"""
    {"id":"frm_1","sessionID":"ses_1","title":"Deploy","fields":[{"key":"note","type":"string","title":"Note","required":true}]}
    """#.utf8))
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log)
    await store.send(.pendingRequestsResponse(sessionID: session.id, .success(.init(permissions: [], forms: [form]))))
    log.setValue([])
    await store.send(.formSubmitTapped(form.id))
    #expect(store.state.requestErrors[form.id] != nil)
    #expect(log.value == ["error"])
  }

  @Test func dictationStartsWithATapAndLocksWithASelection() async {
    let log = LockIsolated<[String]>([])
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = sessionStore(nil, log) {
      $0.date = .constant(Date(timeIntervalSince1970: 1_000))
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
    }
    await store.send(.micPressBegan)
    await store.receive(\.dictationReady)
    await store.send(.micPressLocked)
    #expect(log.value == ["tap", "selection"])
    feed.finish()
  }

  @Test func armingAHeldMicCrossesAThresholdAndDisarmingTicks() async {
    let log = LockIsolated<[String]>([])
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = sessionStore(nil, log) {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(\.dictationReady)
    log.setValue([])
    await store.send(.micPressArmed(.lock))
    await store.send(.micPressArmed(.lock))
    await store.send(.micPressArmed(nil))
    await store.send(.micPressArmed(.cancel))
    // Arming crosses a threshold and disarming ticks, the same for lock and cancel.
    #expect(log.value == ["threshold", "selection", "threshold"])
    feed.finish()
  }

  @Test func cancellingDictationBacksOut() async {
    let log = LockIsolated<[String]>([])
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = sessionStore(nil, log) {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
      $0.dictation.cancel = { _ in feed.finish() }
    }
    await store.send(.micPressBegan)
    await store.receive(\.dictationReady)
    await store.send(.micPressLocked)
    log.setValue([])
    await store.send(.micPressCancelled)
    #expect(log.value == ["cancel"])
    feed.finish()
  }

  @Test func stopBacksOut() async {
    let log = LockIsolated<[String]>([])
    let state = SessionFeature.State(server: server, session: session, cachedItems: [], isRunning: true)
    let store = sessionStore(state, log) {
      $0.continuousClock = TestClock()
      $0.openCodeClient.interrupt = { _, _ in true }
    }
    await store.send(.interruptTapped)
    #expect(log.value == ["cancel"])
    await store.skipInFlightEffects()
  }

  @Test func pickingAModelIsASelection() async {
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log)
    let model = OpenCodeModel(modelID: "m1", providerID: "p1", name: "Model One")
    await store.send(.modelPicked(model))
    #expect(log.value == ["selection"])
  }

  @Test func aDictatedSendTapsOnceAtThePress() async {
    let log = LockIsolated<[String]>([])
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = sessionStore(nil, log) {
      $0.date = .constant(Date(timeIntervalSince1970: 1_000))
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("Ship it")
        feed.finish()
      }
    }
    await store.send(.micPressBegan)
    await store.receive(\.dictationReady)
    await store.send(.micPressLocked)
    log.setValue([])
    await store.send(.dictationSendTapped)
    await store.receive(\.deferredSendReady)
    #expect(log.value == ["tap"])
  }

  @Test func reChoosingTheCurrentModelOrLevelIsQuiet() async {
    let log = LockIsolated<[String]>([])
    let model = OpenCodeModel(modelID: "m1", providerID: "p1", name: "Model One", variants: ["low", "high"])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.currentModel = model.ref(variant: "high")
    let store = sessionStore(state, log)
    await store.send(.modelPicked(model))
    await store.send(.variantPicked("high"))
    #expect(log.value.isEmpty)
    await store.send(.variantPicked("low"))
    #expect(log.value == ["selection"])
  }

  private let projects = ["opencode-ios", "opencode-slack"].map {
    OpenCodeProject(id: $0, name: $0, directory: "/srv/\($0)")
  }

  private func newSessionStore(_ log: LockIsolated<[String]>, picker: Bool = false) -> TestStoreOf<SessionFeature> {
    var state = SessionFeature.State(server: server, draftProject: projects[0], projects: projects)
    if picker { state.openProjectPicker() }
    return TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
  }

  @Test func pickingAnotherRecentProjectIsASelectionAndTheChosenOneIsQuiet() async {
    let log = LockIsolated<[String]>([])
    let store = newSessionStore(log)
    await store.send(.draftProjectTapped(projects[0]))
    #expect(log.value.isEmpty, "The project already chosen is a no-op")
    await store.send(.draftProjectTapped(projects[1])) {
      $0.draftProject = self.projects[1]
    }
    #expect(log.value == ["selection"])
    await store.send(.draftProjectTapped(projects[1]))
    #expect(log.value == ["selection"])
  }

  @Test func allProjectsOpensQuietlyAndAPickInsideItIsASelection() async {
    let log = LockIsolated<[String]>([])
    let store = newSessionStore(log)
    await store.send(.projectButtonTapped) {
      $0.openProjectPicker()
    }
    #expect(log.value.isEmpty, "Opening the sheet is navigation")
    await store.send(.projectPicked(projects[1])) {
      $0.draftProject = self.projects[1]
      $0.activePicker = nil
    }
    #expect(log.value == ["selection"])
  }

  @Test func pickingTheChosenProjectInTheSheetIsQuiet() async {
    let log = LockIsolated<[String]>([])
    let store = newSessionStore(log, picker: true)
    await store.send(.projectPicked(projects[0])) {
      $0.activePicker = nil
    }
    #expect(log.value.isEmpty)
  }

  @Test func aSystemActionMovingTheDraftIsQuiet() async {
    let log = LockIsolated<[String]>([])
    let store = newSessionStore(log)
    await store.send(.projectPicked(projects[1])) {
      $0.draftProject = self.projects[1]
    }
    #expect(log.value.isEmpty, "A shortcut or the voice agent moving the draft isn't a press")
  }

  @Test func swipingUpOnTheComposerTapsAndRequestsFocusUnlessDictating() async {
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log)
    await store.send(.composerSwipedUp) {
      $0.composerFocusRequest = 1
    }
    #expect(log.value == ["tap"])

    // While dictating, the folded bar owns the composer: swipe-up does nothing.
    var dictatingState = SessionFeature.State(server: server, session: session, cachedItems: [])
    dictatingState.dictationPhase = .recording
    let dictatingStore = sessionStore(dictatingState, log)
    await dictatingStore.send(.composerSwipedUp)
    #expect(dictatingStore.state.composerFocusRequest == 0)
    #expect(log.value == ["tap"])

    // While any composer panel or sheet is shown, or the text view is covered or held by the drawer,
    // swipe-up yields without requesting focus or playing a haptic.
    let liveLog = LockIsolated<[String]>([])
    let liveStore = withDependencies {
      $0.haptics = .recording(liveLog)
    } operation: {
      Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
        SessionFeature()
      }
    }
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.isHidden = false
    let textView = ImagePasteTextView(frame: CGRect(x: 20, y: 760, width: 350, height: 44), textContainer: nil)
    window.addSubview(textView)
    window.layoutIfNeeded()

    let panelYieldCases: [Bool] = [
      SessionView.composerSwipeYields(attachmentMenu: .menu),
      SessionView.composerSwipeYields(photoSheetShown: true),
      SessionView.composerSwipeYields(recentPeekShown: true),
      SessionView.composerSwipeYields(plusCameraExpanded: true),
      SessionView.composerSwipeYields(showsBackgroundWork: true),
    ]
    for yields in panelYieldCases {
      #expect(yields)
      let acted = SessionView.performSwipeUpFocus(
        store: liveStore,
        textView: textView,
        messageFieldFocused: false,
        composerSwipeYields: yields
      )
      #expect(!acted)
    }
    #expect(liveStore.composerFocusRequest == 0)
    #expect(liveLog.value.isEmpty)

    // Unreachable (touches disabled by an open drawer/sheet or faded out): still quiet.
    window.isUserInteractionEnabled = false
    #expect(!SessionView.performSwipeUpFocus(
      store: liveStore,
      textView: textView,
      messageFieldFocused: false,
      composerSwipeYields: SessionView.composerSwipeYields()
    ))
    window.isUserInteractionEnabled = true

    textView.alpha = 0
    #expect(!SessionView.performSwipeUpFocus(
      store: liveStore,
      textView: textView,
      messageFieldFocused: false,
      composerSwipeYields: SessionView.composerSwipeYields()
    ))
    textView.alpha = 1
    #expect(liveStore.composerFocusRequest == 0)
    #expect(liveLog.value.isEmpty)

    // Uncovered, reachable, and with no panel or sheet shown: focuses and plays .tap once.
    #expect(SessionView.performSwipeUpFocus(
      store: liveStore,
      textView: textView,
      messageFieldFocused: false,
      composerSwipeYields: SessionView.composerSwipeYields()
    ))
    #expect(liveStore.composerFocusRequest == 1)
    #expect(liveLog.value == ["tap"])
  }

  @Test func homeHaptics() async {
    let log = LockIsolated<[String]>([])
    let state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.haptics = .recording(log)
      $0.openCodeClient.deleteSession = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.togglePin(session.id))
    await store.send(.togglePin(session.id))
    #expect(log.value == ["selection", "selection"])
    await store.send(.drawerPinZoneCrossed(entered: true))
    #expect(log.value == ["selection", "selection", "threshold"])
    await store.send(.drawerPinSlotChanged)
    #expect(log.value == ["selection", "selection", "threshold", "selection"])
    await store.send(.drawerRowDropReleased(sessionID: session.id, pinnedIndex: 0))
    #expect(log.value == ["selection", "selection", "threshold", "selection", "snap"], "Lifting the finger over a new pin slot plays snap")
    await store.send(.drawerRowDropped(sessionID: session.id, pinnedIndex: 0))
    #expect(log.value.count == 5, "Landing completion mutates pins without playing a second snap")
    await store.send(.drawerRowDropReleased(sessionID: session.id, pinnedIndex: 0))
    #expect(log.value.count == 5, "Releasing in the same pinned slot plays nothing")
    await store.send(.drawerPinZoneCrossed(entered: false))
    await store.send(.drawerRowDropReleased(sessionID: session.id, pinnedIndex: nil))
    await store.send(.drawerRowDropped(sessionID: session.id, pinnedIndex: nil))
    #expect(log.value == ["selection", "selection", "threshold", "selection", "snap", "threshold", "snap"])
    await store.send(.deleteSessionTapped(session.id))
    #expect(log.value.count == 7, "Asking to delete plays nothing; the confirmation dialog is the feedback")
    await store.send(.deleteSessionConfirmed)
    #expect(log.value == ["selection", "selection", "threshold", "selection", "snap", "threshold", "snap", "confirm"])
    await store.skipInFlightEffects()
  }

  @Test func compactingCompletesWithSuccessAndForkingNavigatesQuietly() async {
    let log = LockIsolated<[String]>([])
    let store = TestStore(initialState: SessionSheetFeature.State(server: server, sessionID: session.id)) {
      SessionSheetFeature()
    } withDependencies: {
      $0.haptics = .recording(log)
      $0.openCodeClient.compactSession = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.compactTapped)
    await store.receive(\.compactFinished)
    #expect(log.value == ["success"])
    await store.send(.forkFinished(.success(session)))
    #expect(log.value == ["success"])
    await store.skipReceivedActions()
  }

  @Test func copyingPlaysATapWhileOpeningLocationSettingsStaysQuiet() async {
    let log = LockIsolated<[String]>([])
    let copied = LockIsolated<[String]>([])
    let copiedURLs = LockIsolated<[URL]>([])
    let opened = LockIsolated<[URL]>([])
    var state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.locationError = LocationClientError.denied.localizedDescription
    let store = sessionStore(state, log) {
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.pasteboard.setURL = { url in copiedURLs.withValue { $0.append(url) } }
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return true
      }
    }
    await store.send(.copyTextTapped(""))
    #expect(log.value.isEmpty, "An empty copy is a no-op")
    await store.send(.copyTextTapped("markdown reply"))
    #expect(copied.value == ["markdown reply"])
    #expect(log.value == ["tap"])
    await store.send(.linkMenu(.copy, URL(string: "https://opencode.ai/docs")!))
    #expect(copiedURLs.value.map(\.absoluteString) == ["https://opencode.ai/docs"])
    #expect(log.value == ["tap", "tap"])
    await store.send(.sessionInfoTapped)
    #expect(store.state.activePicker == .session)
    #expect(log.value == ["tap", "tap", "tap"], "Opening the session sheet from the title taps")
    await store.send(.locationSettingsTapped)
    #expect(store.state.locationError == nil)
    #expect(opened.value.count == 1)
    #expect(log.value == ["tap", "tap", "tap"], "Opening location settings is navigation, so quiet")

    let appStore = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.haptics = .recording(log)
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
    }
    await appStore.send(.copyTextTapped("opencode pair --remote"))
    await appStore.finish()
    #expect(copied.value == ["markdown reply", "opencode pair --remote"])
    #expect(log.value == ["tap", "tap", "tap", "tap"])

    let sheetStore = TestStore(initialState: SessionSheetFeature.State(server: server, sessionID: session.id)) {
      SessionSheetFeature()
    } withDependencies: {
      $0.haptics = .recording(log)
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
    }
    await sheetStore.send(.copySessionIDTapped)
    await sheetStore.finish()
    #expect(copied.value == ["markdown reply", "opencode pair --remote", session.id])
    #expect(log.value == ["tap", "tap", "tap", "tap", "tap"])

    var shellState = ShellOutputFeature.State(
      server: server,
      directory: session.directory,
      shell: OpenCodeShell(id: "sh_1", command: "ls", sessionID: session.id, status: .exited)
    )
    shellState.output = "README.md\n"
    let shellStore = TestStore(initialState: shellState) { ShellOutputFeature() } withDependencies: {
      $0.haptics = .recording(log)
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
    }
    await shellStore.send(.copyOutputTapped)
    await shellStore.finish()
    #expect(copied.value.last == "README.md\n")
    #expect(log.value == ["tap", "tap", "tap", "tap", "tap", "tap"])
  }

  @Test func quotingSelectedTextPlaysOneTap() async {
    let log = LockIsolated<[String]>([])
    let store = sessionStore(nil, log)
    await store.send(.quoteTextTapped("Keep the existing parser boundary"))
    #expect(log.value == ["tap"])
    await store.send(.quoteTextTapped("   "))
    #expect(log.value == ["tap"])
  }
}

@MainActor
struct LiveHapticsTests {
  @Test func aRequestArrivingInTheBackgroundPlaysNothing() {
    #expect(!LiveHaptics(isActive: { false }).play(.attention))
    #expect(LiveHaptics(isActive: { true }).play(.attention))
  }

  /// The + menu opening and choosing its rows feel as light as a photo pick,
  /// lighter than `.tap`'s impact (Kit: “too powerful on those two pluses”).
  @Test func thePlusMenusTapsAreAsLightAsAPick() {
    #expect(Haptic.lightTap.feedback == Haptic.selection.feedback)
    #expect(Haptic.lightTap.feedback != Haptic.tap.feedback)
    let log = LockIsolated<[String]>([])
    let press = withDependencies { $0.haptics = .recording(log) } operation: { AttachmentMenuPress() }
    press.menuOpened()
    press.rowTapped()
    let peek = withDependencies { $0.haptics = .recording(log) } operation: { RecentPhotoPeek() }
    peek.show(["p1"], above: CGRect(x: 0, y: 600, width: 400, height: 60))
    #expect(log.value == ["lightTap", "lightTap", "lightTap"])
  }

  /// The drawer's call button plays nothing itself: the call's start
  /// (`callStarted`) is the one haptic, as from the composer's button
  /// (`DrawerCallTests` plays a real start and hears nothing else).
  @Test func theDrawersCallButtonLeavesTheHapticToTheCallsStart() throws {
    let source = try String(contentsOf: resolveRepoRoot().appending(path: "OpenCode/Drawer/HomeFeature+Drawer.swift"), encoding: .utf8)
    let start = try #require(source.range(of: "case .drawerCallTapped:"))
    let rest = source[start.upperBound...]
    let handler = rest[..<(rest.range(of: "\n    case .")?.lowerBound ?? rest.endIndex)]
    #expect(!handler.contains("haptics."))
  }

  /// The call status pill plays nothing itself (the native menu opens on
  /// its own feel): Retry rejoins, so the call's start (`callStarted`,
  /// `.confirm`) is its one haptic, and Dismiss ends through `endPressed`,
  /// which plays `.cancel`.
  @Test func theCallStatusMenuLeavesItsHapticsToTheCall() async throws {
    let root = try resolveRepoRoot()
    let pill = try String(contentsOf: root.appending(path: "OpenCode/Voice/VoiceCallStatusCapsule.swift"), encoding: .utf8)
    #expect(!pill.contains("haptics."))
    #expect(VoiceCallStatusChoice.retry.action == .rejoinTapped)
    #expect(VoiceCallStatusChoice.dismiss.action == .endPressed)
    let feature = try String(contentsOf: root.appending(path: "OpenCode/Voice/VoiceFeature.swift"), encoding: .utf8)
    let start = try #require(feature.range(of: "case .rejoinTapped:"))
    let rest = feature[start.upperBound...]
    let handler = rest[..<(rest.range(of: "\n      case .")?.lowerBound ?? rest.endIndex)]
    #expect(!handler.contains("haptics."))
    #expect(handler.contains(".send(.start)"))

    let log = LockIsolated<[String]>([])
    var lost = VoiceFeature.State(
      server: OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw"),
      session: OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    )
    lost.phase = .dropped
    let store = TestStore(initialState: lost) { VoiceFeature() } withDependencies: {
      $0.haptics = .recording(log)
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(VoiceCallStatusChoice.dismiss.action)
    await store.receive(\.delegate.ended)
    #expect(log.value == ["cancel"])
  }

  /// A call's start, connect and end feel like the rest of the app's confirm,
  /// success and cancel wherever its own patterns can't play.
  @Test func theCallsFallbacksComeFromTheVocabulary() {
    #expect(VoiceCallHaptic.callStarted.fallback == Haptic.confirm.feedback)
    #expect(VoiceCallHaptic.connected.fallback == Haptic.success.feedback)
    #expect(VoiceCallHaptic.ended.fallback == Haptic.cancel.feedback)
  }

  @Test func noDirectFeedbackGeneratorsOrSensoryFeedbackOutsideHapticsClientAndShareExtension() throws {
    let root = try resolveRepoRoot()
    var violations: [String] = []
    let pattern = try NSRegularExpression(
      pattern: #"\bUI(?:Impact|Selection|Notification)?FeedbackGenerator\b|\.sensoryFeedback\s*\("#
    )
    let allowPattern = try NSRegularExpression(
      pattern: #"//\s*correct-allow:\s*haptics\s*(?:--|—|-)\s*\S.*?\(\s*expires\s+\d{4}-\d{2}-\d{2}\s*,\s*approved by\s+[A-Za-z][A-Za-z0-9 _.-]*\s*\)"#
    )
    for target in ["OpenCode", "OpenCodeShare", "OpenCodeWidgets", "OpenCodeNotifications"] {
      let dir = root.appendingPathComponent(target)
      guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
      for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
        let rel = fileURL.path.replacingOccurrences(of: root.path + "/", with: "")
        if rel == "OpenCode/Core/HapticsClient.swift" || rel == "OpenCodeShare/ShareView.swift" { continue }
        let lines = try String(contentsOf: fileURL, encoding: .utf8).components(separatedBy: .newlines)
        for (index, raw) in lines.enumerated() {
          let code = raw.components(separatedBy: "//").first ?? ""
          let range = NSRange(code.startIndex..<code.endIndex, in: code)
          let rawRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
          if pattern.firstMatch(in: code, range: range) != nil,
             allowPattern.firstMatch(in: raw, range: rawRange) == nil {
            violations.append("\(rel):\(index + 1): \(code.trimmingCharacters(in: .whitespaces))")
          }
        }
      }
    }
    #expect(
      violations.isEmpty,
      "Use @Dependency(\\.haptics) or .haptic(_:trigger:condition:) (OpenCode/Core/HapticsClient.swift) instead of raw UIFeedbackGenerator or .sensoryFeedback: \(violations)"
    )
  }
}
