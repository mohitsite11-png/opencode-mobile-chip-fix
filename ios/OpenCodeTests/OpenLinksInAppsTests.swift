import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
struct LinkMenuTests {
  @Test func holdingALinkOffersSafariCopyAndShare() async {
    let opened = LockIsolated<[URL]>([])
    let copied = LockIsolated<[URL]>([])
    let played = LockIsolated<[Haptic]>([])
    let url = URL(string: "https://example.com/post")!
    let store = TestStore(initialState: SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
      session: OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
    )) { SessionFeature() } withDependencies: {
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return true
      }
      $0.pasteboard.setURL = { url in copied.withValue { $0.append(url) } }
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    #expect(LinkMenuAction.allCases == [.openInAppBrowser, .openInSafari, .openInApp, .copy, .share, .openSession, .copySessionID])
    #expect(LinkMenuAction.actions(for: url, experimental: .testValue) == [.openInSafari, .openInApp, .copy, .share], "Public links offer Open in Safari, Open in App, Copy Link, and Share")
    await store.send(.linkMenu(.openInSafari, url))
    await store.send(.linkMenu(.copy, url))
    await store.send(.linkMenu(.share, url))
    await store.finish()
    #expect(opened.value == [url])
    #expect(copied.value == [url])
    #expect(played.value == [.selection, .tap, .selection])

    // Pairing URLs never offer Safari or the in-app browser, and copy/share the custom-scheme deep link.
    let pairingURL = URL(string: "https://mini-trial.taila8e7c7.ts.net:4196/auth/connect/Ab3_x-9Q")!
    let expectedShareURL = URL(string: "opencode-ios://pair?code=Ab3_x-9Q&url=https://mini-trial.taila8e7c7.ts.net:4196")!
    let browserOn = ExperimentalFeatures.enabling([.inAppBrowser])
    #expect(LinkMenuAction.offers(pairingURL))
    #expect(LinkMenuAction.offers(expectedShareURL))
    #expect(LinkMenuAction.actions(for: pairingURL, experimental: browserOn) == [.copy, .share])
    #expect(LinkMenuAction.actions(for: expectedShareURL, experimental: browserOn) == [.copy, .share])
    #expect(OpenCodePairingLink.shareableURL(for: pairingURL) == expectedShareURL)

    let malformedPairingURL = URL(string: "https://mini-trial.taila8e7c7.ts.net:4196/auth/connect/Ab3_x-9Q?extra=1")!
    #expect(!LinkMenuAction.offers(malformedPairingURL))
    #expect(LinkMenuAction.actions(for: malformedPairingURL, experimental: browserOn).isEmpty)

    await store.send(.linkMenu(.openInSafari, pairingURL))
    await store.send(.linkMenu(.copy, pairingURL))
    await store.send(.browser(.linkMenu(.copy, expectedShareURL)))
    await store.finish()
    #expect(opened.value == [url], "Open in Safari must not open a single-use pairing URL")
    #expect(
      copied.value == [url, expectedShareURL, expectedShareURL],
      "Copy Link in transcript or in-app browser copies the non-fetching opencode-ios://pair link"
    )

    // In-app browser contextMenuConfigurationForElement:
    // - Ordinary links return nil so WebKit builds its default menu and webpage preview as before.
    let ordinaryConfig = LinkMenuConfiguration.pairing(for: url) { _, _ in }
    #expect(ordinaryConfig == nil)

    // - Valid pairing endpoints suppress WebKit's live web preview and offer only Copy/Share on the opencode-ios://pair URL.
    var browserMenuEvents: [(LinkMenuAction, URL)] = []
    let pairingConfig = LinkMenuConfiguration.pairing(for: pairingURL) { action, target in
      browserMenuEvents.append((action, target))
    }
    #expect(pairingConfig != nil)
    #expect(pairingConfig?.identifier as? URL == expectedShareURL)
    #expect(browserMenuEvents.isEmpty)

    // - Malformed pairing endpoints also return a non-nil configuration (static non-fetching preview, empty menu)
    //   so WebKit never falls back to its Data Detectors live web preview on the redeem route.
    let malformedConfig = LinkMenuConfiguration.pairing(for: malformedPairingURL) { _, _ in }
    #expect(malformedConfig != nil)
    #expect(malformedConfig?.identifier as? URL == malformedPairingURL)
  }

  @Test func onlyWebLinksGetTheMenu() {
    #expect(LinkMenuAction.offers(URL(string: "https://example.com")!))
    #expect(!LinkMenuAction.offers(URL(string: "opencode-file:///project/a.swift")!))
    var text = AttributedString("Read the docs and the post and the docs again.")
    let docs = URL(string: "https://example.com/docs")!
    text[text.range(of: "docs")!].link = docs
    text[text.range(of: "post")!].link = URL(string: "https://x.com/post")!
    #expect(LinkMenuText.webLinks(in: text) == [docs, URL(string: "https://x.com/post")!])
    #expect(LinkMenuText.accessibilityName(.copy, url: docs, among: [docs]) == "Copy Link")
    #expect(LinkMenuText.accessibilityName(.share, url: docs, among: [docs, URL(string: "https://x.com/post")!]) == "Share Link to example.com")
  }
}

/// Open Links in Apps: a tap offers a public link to the app that claims it
/// as a universal link first, and falls back to the in-app browser or Safari.
@MainActor
struct OpenLinksInAppsTests {
  private let link = URL(string: "https://github.com/anomalyco/opencode/pull/1")!

  private func store(
    experiments: Set<ExperimentalFeature>,
    probed: LockIsolated<[URL]>,
    opened: LockIsolated<[URL]>,
    appClaims: Bool
  ) -> TestStoreOf<SessionFeature> {
    store(experiments: experiments, opened: opened) { url in
      probed.withValue { $0.append(url) }
      return appClaims
    }
  }

  private func store(
    experiments: Set<ExperimentalFeature>,
    opened: LockIsolated<[URL]>,
    waiting: LinkProbe? = nil,
    covered: Bool = false,
    probe: @escaping @Sendable (URL) async -> Bool
  ) -> TestStoreOf<SessionFeature> {
    var state = SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
      session: OpenCodeSession(id: "ses_1", title: "Chat", projectID: "p", directory: "/project", updatedAt: .now)
    )
    state.linkProbe = waiting
    state.isCovered = covered
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.experimentalFeatures = .enabling(experiments)
      $0.universalLinks.open = probe
      $0.openURL = OpenURLEffect { url in
        opened.withValue { $0.append(url) }
        return true
      }
      $0.haptics.play = { haptic in Issue.record("Opening a link is navigation, so quiet: \(haptic)") }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  @Test func anAppThatClaimsTheLinkOpensItAndNothingElseDoes() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], probed: probed, opened: opened, appClaims: true)
    await store.send(.linkTapped(link))
    await store.receive(\.universalLinkResponse)
    await store.finish()
    #expect(probed.value == [link])
    #expect(opened.value.isEmpty)
    #expect(!store.state.browser.isOpen)
  }

  @Test func withNoAppTheInAppBrowserOpensIt() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], probed: probed, opened: opened, appClaims: false)
    await store.send(.linkTapped(link))
    await store.receive(\.universalLinkResponse)
    await store.receive(\.browser.open) {
      $0.browser.pageID = UUID(1)
      $0.browser.openedURL = self.link
      $0.browser.url = self.link
      $0.browser.isLoading = true
    }
    #expect(probed.value == [link])
    #expect(opened.value.isEmpty)
  }

  @Test func withNoAppAndTheBrowserOffItOpensInTheSystemAsToday() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [], probed: probed, opened: opened, appClaims: false)
    await store.send(.linkTapped(link))
    await store.receive(\.universalLinkResponse)
    await store.finish()
    #expect(probed.value == [link])
    #expect(opened.value == [link])
    #expect(!store.state.browser.isOpen)
  }

  @Test func excludedLinksAreNeverProbed() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], probed: probed, opened: opened, appClaims: true)
    let excluded = [
      "http://localhost:4096/", "http://192.168.1.20/admin", "https://box.taila8e7c7.ts.net/",
      "https://user:secret@example.com/", "https://bucket.s3.amazonaws.com/file?X-Amz-Signature=abc",
      "https://example.com/download?token=abc", "mailto:kit@example.com",
    ].map { URL(string: $0)! }
    for url in excluded { await store.send(.linkTapped(url)) }
    await store.finish()
    #expect(probed.value.isEmpty)
    #expect(opened.value == excluded, "They open as they always have")
    #expect(!store.state.browser.isOpen)
  }

  @Test func storeAndInstallLinksNeverOpen() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], probed: probed, opened: opened, appClaims: true)
    let install = URL(string: "itms-services://?action=download-manifest&url=https://x.example/a.plist")!
    await store.send(.linkTapped(install))
    await store.send(.linkMenu(.openInSafari, install))
    await store.finish()
    #expect(probed.value.isEmpty)
    #expect(opened.value.isEmpty)
  }

  @Test func openInAppBrowserSkipsTheApp() async {
    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], probed: probed, opened: opened, appClaims: true)
    await store.send(.linkMenu(.openInAppBrowser, link))
    await store.receive(\.browser.open) {
      $0.browser.pageID = UUID(0)
      $0.browser.openedURL = self.link
      $0.browser.url = self.link
      $0.browser.isLoading = true
    }
    #expect(probed.value.isEmpty)
    #expect(opened.value.isEmpty)
    // A private link never opens in the browser, from the menu either.
    await store.send(.linkMenu(.openInAppBrowser, URL(string: "http://192.168.1.20/")!))
  }

  // MARK: Answers that arrive late

  private let other = URL(string: "https://youtube.com/watch?v=abc")!

  @Test func openInAppBrowserForAnotherLinkCancelsAWaitingTap() async {
    let gate = LinkProbeGate(), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], opened: opened) { await gate.open($0) }
    await store.send(.linkTapped(link))
    await gate.expect(.asked(link, 1))
    await store.send(.linkMenu(.openInAppBrowser, other))
    await gate.expect(.cancelled(link, 1))
    await store.receive(\.browser.open)
    #expect(store.state.linkProbe == nil)

    // Even an answer that got through would be stale.
    await store.send(.universalLinkResponse(id: UUID(0), openedInApp: false))
    await store.finish()
    #expect(store.state.browser.url == other, "The page the reader chose stays")
    #expect(opened.value.isEmpty)
  }

  @Test func aLaterTapSupersedesAWaitingOne() async {
    let gate = LinkProbeGate(), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [.inAppBrowser], opened: opened) { await gate.open($0) }
    await store.send(.linkTapped(link))
    await gate.expect(.asked(link, 1))
    await store.send(.linkTapped(other))
    await gate.expect(.cancelled(link, 1))
    await gate.expect(.asked(other, 1))
    await store.send(.universalLinkResponse(id: UUID(0), openedInApp: false))
    #expect(!store.state.browser.isOpen, "The first tap's answer opens nothing")

    await gate.answer(other, 1, openedInApp: false)
    await store.receive(\.universalLinkResponse)
    await store.receive(\.browser.open)
    await store.finish()
    #expect(store.state.browser.url == other)
    #expect(opened.value.isEmpty)
  }

  @Test func anAnswerForAnotherSessionOpensNothing() async {
    let opened = LockIsolated<[URL]>([])
    // A tap from another session, answered on this one.
    let waiting = LinkProbe(id: UUID(9), url: link, sessionID: "ses_elsewhere")
    let store = store(experiments: [.inAppBrowser], opened: opened, waiting: waiting) { _ in false }
    await store.send(.universalLinkResponse(id: UUID(9), openedInApp: false))
    await store.finish()
    #expect(!store.state.browser.isOpen)
    #expect(opened.value.isEmpty)
  }

  @Test func aCoveredScreenRejectsItsAnswer() async {
    let opened = LockIsolated<[URL]>([])
    let waiting = LinkProbe(id: UUID(9), url: link, sessionID: "ses_1")
    let store = store(experiments: [.inAppBrowser], opened: opened, waiting: waiting, covered: true) { _ in false }
    await store.send(.universalLinkResponse(id: UUID(9), openedInApp: false))
    await store.finish()
    #expect(!store.state.browser.isOpen, "Never a hidden page under the subagent")
    #expect(opened.value.isEmpty, "Nor Safari over it")
  }

  private struct HomeLinkLab {
    static let first = OpenCodeSession(id: "ses_first", title: "First", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_000))
    static let second = OpenCodeSession(id: "ses_second", title: "Second", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000))
    static let child = OpenCodeSession(id: "ses_child", title: "Explore", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_500), parentID: "ses_first")
    static let grandchild = OpenCodeSession(id: "ses_grandchild", title: "Check", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_600), parentID: "ses_child")
    let gate: LinkProbeGate
    let opened: LockIsolated<[URL]>
    let feed: AsyncThrowingStream<String, Error>.Continuation
    let store: TestStoreOf<HomeFeature>

    @MainActor init(catchUp: Bool = false) {
      let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
      let first = Self.first
      let sessions = [first, Self.second, Self.child, Self.grandchild]
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: sessions, activeSessionIDs: []))
      for session in sessions { state.transcriptCache[session.id] = [] }
      state.sessionDetail = state.makeDetail(for: first, cachedItems: [])
      state.sessionDetail?.familySessions = [first, Self.child]
      if catchUp { state.catchUp = HomeFeature.CatchUp(queue: [first.id]) }
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let gate = LinkProbeGate(), opened = LockIsolated<[URL]>([])
      let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.date.now = Date(timeIntervalSince1970: 3_000)
        $0.uuid = .incrementing
        $0.experimentalFeatures = .enabling([.inAppBrowser])
        $0.universalLinks.open = { await gate.open($0) }
        $0.openURL = OpenURLEffect { url in
          opened.withValue { $0.append(url) }
          return true
        }
        $0.openCodeClient.homeAttention = { _, _, _ in [] }
        $0.openCodeClient.getSession = { _, id in sessions.first { $0.id == id } ?? first }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
        $0.openCodeClient.runningShells = { _, _ in [] }
        $0.openCodeClient.modelCatalog = { _, _ in .init(models: [], defaultModel: nil) }
        $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in feed.finish() }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      self.gate = gate
      self.opened = opened
      self.feed = feed
      self.store = store
    }

    var parent: SessionFeature.State? { store.state.sessionDetail }
    var top: SessionFeature.State? { store.state.topDetail }

    /// Nothing opened anywhere: no page on any screen, and not Safari.
    func expectNothingOpened(sourceLocation: SourceLocation = #_sourceLocation) {
      #expect(store.state.sessionDetail?.browser.isOpen == false, sourceLocation: sourceLocation)
      #expect(store.state.subagentStack.allSatisfy { !$0.browser.isOpen }, sourceLocation: sourceLocation)
      #expect(opened.value.isEmpty, "Nor in Safari", sourceLocation: sourceLocation)
    }

    /// A tap on the screen on top whose answer is that no app claims it opens the in-app browser there.
    func tapAgainAndOpen(_ link: URL, request: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
      await store.send(topAction(.linkTapped(link)))
      await gate.expect(.asked(link, request), sourceLocation: sourceLocation)
      await gate.answer(link, request, openedInApp: false, sourceLocation: sourceLocation)
      await store.receive(\.sessionDetail.presented.universalLinkResponse)
      await store.receive(\.sessionDetail.presented.browser.open)
      #expect(store.state.sessionDetail?.browser.url == link, "A fresh tap opens as usual", sourceLocation: sourceLocation)
    }

    func topAction(_ action: SessionFeature.Action) -> HomeFeature.Action {
      if let id = store.state.subagentStack.ids.last { return .subagentStack(.element(id: id, action: action)) }
      return .sessionDetail(.presented(action))
    }
  }

  /// Leaving the session before the system answers: the tap belonged to the
  /// session left, so nothing opens, not over the new one and not in Safari.
  @Test func aSwitchBeforeTheAnswerCancelsTheTap() async {
    let lab = HomeLinkLab(), store = lab.store
    await store.send(.sessionDetail(.presented(.linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.sessionTapped(HomeLinkLab.second.id))
    #expect(lab.parent?.session == HomeLinkLab.second)
    // The session left ends its effects: the check is cancelled, so no answer can arrive.
    await lab.gate.expect(.cancelled(link, 1))
    await store.finish()
    #expect(lab.parent?.linkProbe == nil)
    lab.expectNothingOpened()
  }

  /// A recording keeps the screen's identity, and its effects, across the
  /// switch: the answer arrives, on a fresh state that drops it.
  @Test func aSwitchKeepingTheScreenDropsTheAnswer() async {
    let lab = HomeLinkLab(), store = lab.store
    await store.send(.sessionDetail(.presented(.micPressBegan)))
    await store.receive(\.sessionDetail.presented.dictationReady)
    let navigationID = lab.parent?.navigationID
    await store.send(.sessionDetail(.presented(.linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    guard let probeID = lab.parent?.linkProbe?.id else {
      Issue.record("The tap is waiting on the system")
      return
    }
    await store.send(.sessionTapped(HomeLinkLab.second.id))
    #expect(lab.parent?.session == HomeLinkLab.second)
    #expect(lab.parent?.navigationID == navigationID, "The effect lives on")

    await lab.gate.answer(link, 1, openedInApp: false)
    await store.receive(.sessionDetail(.presented(.universalLinkResponse(id: probeID, openedInApp: false))))
    // The recording isn't under test: stop it, then let every effect finish.
    await store.send(.sessionDetail(.presented(.dictationStopRequested)))
    await store.finish()
    lab.expectNothingOpened()
  }

  /// Pushing a subagent covers the session: its waiting tap is cancelled,
  /// so nothing opens in Safari or in the hidden parent's browser.
  @Test func pushingASubagentCancelsTheParentsTap() async {
    let lab = HomeLinkLab(), store = lab.store
    await store.send(.sessionDetail(.presented(.linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.sessionTapped(HomeLinkLab.child.id))
    #expect(lab.top?.session == HomeLinkLab.child)
    #expect(lab.parent?.isCovered == true)
    await store.receive(\.sessionDetail.presented.visibleScreenChanged)
    await lab.gate.expect(.cancelled(link, 1))
    #expect(lab.parent?.linkProbe == nil)

    // Back on the parent, the old tap stays gone, and a fresh one works.
    await store.send(.subagentsPopped(toDepth: 0))
    await lab.tapAgainAndOpen(link, request: 2)
    await store.finish()
    #expect(lab.opened.value.isEmpty)
  }

  /// A subagent pushed over a subagent: the tap on the middle one is cancelled.
  @Test func aNestedPushCancelsTheTapBeneath() async {
    let lab = HomeLinkLab(), store = lab.store
    await store.send(.sessionTapped(HomeLinkLab.child.id))
    guard let childID = store.state.subagentStack.ids.last else {
      Issue.record("The subagent is pushed")
      return
    }
    await store.send(.subagentStack(.element(id: childID, action: .linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.sessionTapped(HomeLinkLab.grandchild.id))
    #expect(store.state.subagentStack.count == 2)
    #expect(lab.top?.session == HomeLinkLab.grandchild)
    await store.receive(\.subagentStack[id: childID].visibleScreenChanged)
    await lab.gate.expect(.cancelled(link, 1))
    #expect(store.state.subagentStack[id: childID]?.linkProbe == nil)
    await store.finish()
    lab.expectNothingOpened()
  }

  /// A tap on a subagent, then back to its parent before the answer: the
  /// subagent's screen leaves and takes its check with it.
  @Test func popBeforeTheAnswerCancelsTheTap() async {
    let lab = HomeLinkLab(), store = lab.store
    await store.send(.sessionTapped(HomeLinkLab.child.id))
    guard let childID = store.state.subagentStack.ids.last else {
      Issue.record("The subagent is pushed")
      return
    }
    await store.send(.subagentStack(.element(id: childID, action: .linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.subagentsPopped(toDepth: 0))
    await lab.gate.expect(.cancelled(link, 1))
    lab.expectNothingOpened()
    await lab.tapAgainAndOpen(link, request: 2)
    await store.finish()
    #expect(lab.opened.value.isEmpty)
  }

  /// Catch Up shows a subagent in place (a family switch, no push). Parent →
  /// subagent → parent before the answer: the tap is cancelled on the way
  /// out, so the parent's session coming back can't revive it.
  @Test func aFamilyRoundTripInCatchUpCancelsTheTap() async {
    let lab = HomeLinkLab(catchUp: true), store = lab.store
    await store.send(.sessionDetail(.presented(.linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.sessionDetail(.presented(.delegate(.openSubagent(HomeLinkLab.child)))))
    await store.receive(\.sessionDetail.presented.familyPicked)
    #expect(store.state.subagentStack.isEmpty, "Swapped in place, not pushed")
    #expect(lab.parent?.session?.id == HomeLinkLab.child.id)
    await store.receive(\.sessionDetail.presented.visibleScreenChanged)
    await lab.gate.expect(.cancelled(link, 1))

    await store.send(.sessionDetail(.presented(.familyPicked(HomeLinkLab.first.id))))
    #expect(lab.parent?.session?.id == HomeLinkLab.first.id)
    #expect(lab.parent?.linkProbe == nil)
    lab.expectNothingOpened()
    await lab.tapAgainAndOpen(link, request: 2)
    await store.finish()
    #expect(lab.opened.value.isEmpty)
  }

  /// Dismissing Catch Up's last card leaves its screen in place, but it is
  /// no longer the card on screen: its waiting tap is cancelled.
  @Test func dismissingTheLastCatchUpCardCancelsItsTap() async {
    let lab = HomeLinkLab(catchUp: true), store = lab.store
    await store.send(.sessionDetail(.presented(.linkTapped(link))))
    await lab.gate.expect(.asked(link, 1))
    await store.send(.catchUpCardDismissed(sessionID: HomeLinkLab.first.id, .keepUnread))
    #expect(store.state.catchUp?.queue.isEmpty == true)
    await store.receive(\.sessionDetail.presented.visibleScreenChanged)
    await lab.gate.expect(.cancelled(link, 1))
    await store.finish()
    #expect(lab.parent?.linkProbe == nil)
    lab.expectNothingOpened()
  }

  @Test func theMenuOffersTheAppBrowserOnlyWhenATapMightSkipIt() async {
    let browserOn = ExperimentalFeatures.enabling([.inAppBrowser])
    #expect(LinkMenuAction.actions(for: link, experimental: browserOn) == [.openInAppBrowser, .openInSafari, .openInApp, .copy, .share])
    #expect(LinkMenuAction.actions(for: link, experimental: .enabling([])) == [.openInSafari, .openInApp, .copy, .share])
    #expect(LinkMenuAction.actions(for: URL(string: "http://192.168.1.20/")!, experimental: browserOn) == [.openInSafari, .copy, .share])
    #expect(LinkMenuText.accessibilityName(.openInAppBrowser, url: link, among: [link]) == "Open in App Browser")
    #expect(LinkMenuText.accessibilityName(.openInApp, url: link, among: [link]) == "Open in App")
    #expect(LinkMenuText.accessibilityName(.openInApp, url: link, among: [link, other]) == "Open github.com in App")

    let probed = LockIsolated<[URL]>([]), opened = LockIsolated<[URL]>([])
    let store = store(experiments: [], probed: probed, opened: opened, appClaims: true)
    await store.send(.linkMenu(.openInApp, link)) {
      $0.linkProbe = LinkProbe(id: UUID(0), url: self.link, sessionID: "ses_1")
    }
    await store.receive(\.universalLinkResponse) {
      $0.linkProbe = nil
    }
    await store.finish()
    #expect(probed.value == [link])
    #expect(opened.value.isEmpty)
  }
}

/// A universal-link check the test answers when it chooses. Each check is
/// its own request, numbered per link from 1, and says when it was asked or
/// cancelled; waiting for either fails after 5 s.
private actor LinkProbeGate {
  enum Event: Hashable, Sendable, CustomStringConvertible {
    case asked(URL, Int)
    case cancelled(URL, Int)

    var description: String {
      switch self {
      case let .asked(url, n): "check \(n) of \(url) asked"
      case let .cancelled(url, n): "check \(n) of \(url) cancelled"
      }
    }
  }

  private struct Request: Hashable { var url: URL; var number: Int }

  private var counts: [URL: Int] = [:]
  private var answers: [Request: CheckedContinuation<Bool, Never>] = [:]
  private var happened: Set<Event> = []
  private var waiters: [Event: [UUID: CheckedContinuation<Bool, Never>]] = [:]

  func open(_ url: URL) async -> Bool {
    let number = (counts[url] ?? 0) + 1
    counts[url] = number
    let request = Request(url: url, number: number)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if happened.contains(.cancelled(url, number)) { return continuation.resume(returning: false) }
        answers[request] = continuation
        note(.asked(url, number))
      }
    } onCancel: {
      Task { await self.cancel(request) }
    }
  }

  private func cancel(_ request: Request) {
    note(.cancelled(request.url, request.number))
    answers.removeValue(forKey: request)?.resume(returning: false)
  }

  func answer(_ url: URL, _ number: Int, openedInApp: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let continuation = answers.removeValue(forKey: Request(url: url, number: number)) else {
      Issue.record("Check \(number) of \(url) isn't waiting", sourceLocation: sourceLocation)
      return
    }
    continuation.resume(returning: openedInApp)
  }

  private func note(_ event: Event) {
    happened.insert(event)
    for continuation in (waiters.removeValue(forKey: event) ?? [:]).values { continuation.resume(returning: true) }
  }

  private func wait(for event: Event) async -> Bool {
    if happened.contains(event) { return true }
    let token = UUID()
    return await withCheckedContinuation { continuation in
      waiters[event, default: [:]][token] = continuation
      Task {
        try? await Task.sleep(for: .seconds(5))
        await self.timeOut(event, token)
      }
    }
  }

  private func timeOut(_ event: Event, _ token: UUID) {
    waiters[event]?.removeValue(forKey: token)?.resume(returning: false)
  }

  nonisolated func expect(_ event: Event, sourceLocation: SourceLocation = #_sourceLocation) async {
    let happened = await wait(for: event)
    #expect(happened, "Timed out waiting for \(event)", sourceLocation: sourceLocation)
  }
}
