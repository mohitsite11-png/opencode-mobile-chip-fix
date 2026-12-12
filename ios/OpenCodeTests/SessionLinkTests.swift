import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import XCTest
@testable import OpenCode

/// Session IDs in replies link like desktop's (`session-mention.ts`).
@MainActor
struct SessionLinkTests {
  static let id = "ses_ea0cb2871ffeNzq62aRonBKB2l"
  static let other = "ses_e9ff44bffffe07ia9B2fLdhYb2"
  private let server = OpenCodeServer(url: "https://links.example", username: "", password: "")

  private func session(_ id: String, title: String = "Home", parent: String? = nil) -> OpenCodeSession {
    .init(id: id, title: title, projectID: "project", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10), parentID: parent)
  }

  private func linkedIDs(_ markdown: String) -> [String] {
    OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil).flatMap(\.sessionLinkIDs)
  }

  // MARK: Parsing

  @Test func recognizesCompleteIDsInInlineCodeAndText() {
    #expect(linkedIDs("Open `\(Self.id)` now") == [Self.id])
    #expect(linkedIDs("See \(Self.id), then \(Self.other).") == [Self.id, Self.other])
    #expect(linkedIDs("Tagged @session:\(Self.id) here") == [Self.id])
    #expect(linkedIDs("- item `\(Self.id)`") == [Self.id])
    #expect(linkedIDs("| a | b |\n|---|---|\n| `\(Self.id)` | x |") == [Self.id])
  }

  @Test func leavesPartialAndEmbeddedIDsAlone() {
    let partial = String(Self.id.dropLast())
    #expect(linkedIDs("Streaming `\(partial)`").isEmpty, "An unfinished ID isn't a link")
    #expect(linkedIDs("Streaming \(partial)").isEmpty)
    #expect(linkedIDs("path /tmp/\(Self.id)/log").isEmpty, "A path isn't a link")
    #expect(linkedIDs("name x_\(Self.id)").isEmpty, "Nor a longer identifier")
    #expect(linkedIDs("call `open(\(Self.id))`").isEmpty, "Inline code links only when it is the ID")
    #expect(linkedIDs("```\n\(Self.id)\n```").isEmpty, "Never in a fence")
    #expect(linkedIDs("[label](https://example.com/\(Self.id))").isEmpty)
  }

  @Test func aWindowsPathIsNotALink() {
    #expect(linkedIDs("log at C:\\\(Self.id)\\log").isEmpty, "A backslash bounds a path like a slash")
    #expect(linkedIDs("dir \\\(Self.id)").isEmpty)
    #expect(linkedIDs("dir \(Self.id)\\").isEmpty)
  }

  @Test func copiedMarkdownKeepsTheIDAsWritten() {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Open `\(Self.id)` or \(Self.other)", inlineCache: nil)
    guard case let .paragraph(text) = blocks.first?.kind else { Issue.record("Not a paragraph"); return }
    #expect(OpenCodeMarkdownBlock.markdown(inline: text) == "Open `\(Self.id)` or \(Self.other)")
  }

  @Test func linkURLRoundTripsItsIDAndTitle() {
    let url = SessionLink.url(id: Self.id, title: "Fix the build")
    #expect(SessionLink.id(from: url) == Self.id)
    #expect(SessionLink.title(from: url) == "Fix the build")
    #expect(SessionLink.id(from: URL(string: "opencode-session://open?id=nope")!) == nil)
    #expect(SessionLink.shortID(Self.id) == "ses_ea0c…KB2l")
  }

  // MARK: Presentation

  @Test func showsTheTitleOrAShortIDAndMapsArrivals() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "Open `\(Self.id)` now", inlineCache: nil)
    guard case let .paragraph(text) = blocks.first?.kind else { Issue.record("Not a paragraph"); return }

    let resolving = try #require(SessionLinkText.present(text, targets: [:]))
    #expect(String(resolving.text.characters) == "Open \u{00A0}\u{2007}\u{00A0}ses_ea0c…KB2l\u{00A0}\u{202F} now")
    #expect(resolving.ids == [Self.id])
    #expect(resolving.text.runs[SessionChipKey.self].compactMap(\.0) == [SessionChip(id: Self.id, muted: true, isSubagent: false)])

    let titled = try #require(SessionLinkText.present(text, targets: [Self.id: .session(title: "HOME", parentID: nil)]))
    #expect(String(titled.text.characters) == "Open \u{00A0}\u{2007}\u{00A0}HOME\u{00A0}\u{202F} now")
    let link = try #require(titled.text.runs.compactMap(\.link).first)
    #expect(SessionLink.id(from: link) == Self.id)
    #expect(SessionLink.title(from: link) == "HOME")
    #expect(!(titled.text.runs.first { $0.link != nil }?.inlinePresentationIntent?.contains(.code) ?? false), "A title reads as text")
    #expect(titled.text.runs.allSatisfy { $0.foregroundColor != ThemePalette.link && $0.backgroundColor == nil }, "Not blue, no square fill")
    // " now" starts at 35 in the source and after the nine-character chip here.
    #expect(titled.offset(35) == 14)
    #expect(titled.knownLength(40) == nil)

    let glyph = try #require(SessionLinkText.present(
      text, targets: [Self.id: .session(title: "Fix the build", parentID: "ses_parent")]
    ))
    #expect(String(glyph.text.characters) == "Open \u{00A0}\u{2007}\u{00A0}Fix\u{00A0}the\u{00A0}build\u{00A0}\u{202F} now", "A chip never wraps")
    #expect(glyph.text.runs[SessionChipKey.self].compactMap(\.0) == [SessionChip(id: Self.id, muted: false, isSubagent: true)])
    #expect(SessionLinkText.present(AttributedString("plain"), targets: [:]) == nil)
  }

  @Test func longTitlesAreShortened() {
    let title = String(repeating: "a", count: 60)
    #expect(SessionLinkTarget.session(title: title, parentID: nil).label(for: Self.id).count == SessionLinkTarget.maximumTitle)
    #expect(SessionLinkTarget.session(title: " ", parentID: nil).label(for: Self.id) == "New Session")
    #expect(SessionLinkTarget.missing.label(for: Self.id) == "ses_ea0c…KB2l")
  }

  @Test func holdingOffersCopyIDAndVoiceOverOpensBySessionName() {
    let url = SessionLink.url(id: Self.id, title: "HOME")
    #expect(LinkMenuAction.offers(url))
    #expect(LinkMenuAction.actions(for: url, experimental: .testValue) == [.copySessionID])
    #expect(LinkMenuText.accessibilityName(.openSession, url: url, among: [url]) == "Open session HOME")
    #expect(LinkMenuText.accessibilityName(.copySessionID, url: url, among: [url]) == "Copy ID")
    #expect(InlineLinkText.decorate(AttributedString("x"), style: .address, isGrowing: false) == nil)
    var text = AttributedString("HOME")
    text.link = url
    #expect(InlineLinkText.decorate(text, style: .address, isGrowing: false) == nil, "No site icon on a session link")
  }

  // MARK: Session screen

  private func sessionState() -> SessionFeature.State {
    var state = SessionFeature.State(server: server, session: session("ses_rootrootrootrootrootrootro", title: "Root"))
    state.familySessions = [state.session!, session(Self.other, title: "Explore", parent: state.session!.id)]
    return state
  }

  @Test func appearingIDsResolveFromTheFamilyAndAskHomeForTheRest() async {
    let store = TestStore(initialState: sessionState()) { SessionFeature() }
    await store.send(.sessionLinksAppeared([Self.other, Self.id])) {
      $0.sessionLinks = [Self.other: .session(title: "Explore", parentID: "ses_rootrootrootrootrootrootro"), Self.id: .resolving]
    }
    await store.receive(\.delegate.resolveSessionLinks, [Self.id])
    // Asked once: the same IDs again send nothing.
    await store.send(.sessionLinksAppeared([Self.id, Self.other]))
  }

  @Test func aRESTWindowResolvesItsLinksBeforeItsRowsDraw() async {
    var state = sessionState()
    state.isLoading = true
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let blocks = OpenCodeMarkdownBlock.blocks(from: "See `\(Self.id)`", inlineCache: nil)
    await store.send(.transcriptResponse(sessionID: state.session!.id, .success([.assistantMarkdown(id: "a", blocks: blocks)])))
    await store.receive(\.sessionLinksAppeared, [Self.id])
    #expect(store.state.sessionLinks[Self.id] == .resolving)
  }

  @Test func tappingALinkAsksHomeToOpenItAndCopyIDCopies() async {
    let copied = LockIsolated<[String]>([])
    let played = LockIsolated<[Haptic]>([])
    let store = TestStore(initialState: sessionState()) { SessionFeature() } withDependencies: {
      $0.pasteboard.setString = { text in copied.withValue { $0.append(text) } }
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    let url = SessionLink.url(id: Self.id, title: "HOME")
    await store.send(.linkTapped(url))
    await store.receive(\.delegate.openSessionLink, Self.id)
    await store.send(.linkMenu(.openSession, url))
    await store.receive(\.delegate.openSessionLink, Self.id)
    // The session on screen opens nothing.
    await store.send(.linkTapped(SessionLink.url(id: "ses_rootrootrootrootrootrootro")))
    await store.send(.linkMenu(.copySessionID, url))
    await store.finish()
    #expect(copied.value == [Self.id])
    #expect(played.value == [.tap], "Navigation is quiet; the copy taps")
  }

  // MARK: Home

  private func home() -> HomeFeature.State {
    let root = session("ses_rootrootrootrootrootrootro", title: "Root")
    let listed = session(Self.other, title: "HOME")
    var home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [root, listed], activeSessionIDs: []))
    home.transcriptCache = [root.id: [], listed.id: []]
    home.sessionDetail = home.makeDetail(for: root, cachedItems: [])
    return home
  }

  @Test func homeAnswersFromItsListThenFetchesEachUnknownIDOnce() async {
    let fetched = LockIsolated<[String]>([])
    var state = home()
    state.sessionDetail?.sessionLinks = [Self.other: .resolving, Self.id: .resolving]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id in
        fetched.withValue { $0.append(id) }
        return OpenCodeSession(id: id, title: "OPENCODE", projectID: "p", directory: "/p", updatedAt: .now)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks([Self.other, Self.id])))))
    #expect(store.state.sessionDetail?.sessionLinks[Self.other] == .session(title: "HOME", parentID: nil))
    // A second ask while the first is in flight fetches nothing more.
    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks([Self.id])))))
    await store.finish()
    #expect(fetched.value == [Self.id])
    #expect(store.state.sessionDetail?.sessionLinks[Self.id] == .session(title: "OPENCODE", parentID: nil))
    #expect(store.state.linkedSessions[Self.id]?.title == "OPENCODE")
    // Cached: asked again, it answers without a fetch.
    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks([Self.id])))))
    #expect(fetched.value == [Self.id])
  }

  @Test func anIDTheServerDoesNotKnowStaysShort() async {
    var state = home()
    state.sessionDetail?.sessionLinks = [Self.id: .resolving]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Not found", statusCode: 404) }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks([Self.id])))))
    await store.receive(\.linkedSessionFetched)
    #expect(store.state.sessionDetail?.sessionLinks[Self.id] == .missing)
    #expect(store.state.missingLinkedSessionIDs == [Self.id])
  }

  @Test func tappingASubagentLinkPushesItAndARootOpensIt() async {
    let child = session(Self.id, title: "Explore", parent: "ses_elsewhereelsewhereelsewh")
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in child }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.delegate(.openSessionLink(Self.id)))))
    await store.receive(\.linkedSessionOpened)
    #expect(store.state.subagentStack.last?.session?.id == Self.id, "A subagent opens over the screen")
    #expect(store.state.sessionDetail?.session?.id == "ses_rootrootrootrootrootrootro")

    await store.send(.subagentsPopped(toDepth: 0))
    await store.send(.sessionDetail(.presented(.delegate(.openSessionLink(Self.other)))))
    await store.receive(\.sessionTapped, Self.other)
    #expect(store.state.sessionDetail?.session?.id == Self.other, "A listed root opens without a fetch")
    await store.skipInFlightEffects()
  }

  @Test func aLinkThatCannotOpenPlaysAnError() async {
    let played = LockIsolated<[Haptic]>([])
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ throws(OpenCodeClientError) in throw OpenCodeClientError(message: "Not found", statusCode: 404) }
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.sessionDetail(.presented(.delegate(.openSessionLink(Self.id)))))
    await store.receive(\.linkedSessionOpened)
    #expect(played.value == [.error])
    #expect(store.state.sessionDetail?.session?.id == "ses_rootrootrootrootrootrootro")
  }

  nonisolated private static func found(_ id: String) -> OpenCodeSession {
    OpenCodeSession(id: id, title: "T\(id.suffix(1))", projectID: "p", directory: "/p", updatedAt: Date(timeIntervalSince1970: 5))
  }

  @Test func linkLookupsQueueBeyondSixAndAFailureAsksAgain() async {
    let clock = TestClock()
    let ids = (1...7).map { "ses_queue\($0)" }
    let calls = LockIsolated<[String]>([])
    let found = Self.found
    var state = home()
    state.sessionDetail?.sessionLinks = Dictionary(uniqueKeysWithValues: ids.map { ($0, .resolving) })
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id throws(OpenCodeClientError) in
        let attempt = calls.withValue { $0.append(id); return $0.filter { $0 == id }.count }
        // The nth ID answers n seconds after it starts.
        try? await clock.sleep(for: .seconds(ids.firstIndex(of: id)! + 1))
        if id == ids[1], attempt == 1 { throw OpenCodeClientError(message: "Unavailable", statusCode: 503) }
        return found(id)
      }
    }
    await store.send(.sessionDetail(.presented(.delegate(.resolveSessionLinks(ids))))) {
      $0.linkedSessionFetches = Set(ids.prefix(6))
      $0.linkedSessionQueue = [ids[6]]
    }
    #expect(calls.value.count == 6, "Six at a time")

    await clock.advance(by: .seconds(1))
    await store.receive(\.linkedSessionFetched) {
      $0.linkedSessionFetches = Set(ids.dropFirst())
      $0.linkedSessionQueue = []
      $0.linkedSessions[ids[0]] = found(ids[0])
      $0.sessionDetail?.sessionLinks[ids[0]] = .session(title: "T1", parentID: nil)
    }
    await clock.advance(by: .seconds(1))
    await store.receive(\.linkedSessionFetched) {
      $0.linkedSessionFetches.remove(ids[1])
      $0.sessionDetail?.sessionLinks[ids[1]] = nil
    }
    for index in 2...5 {
      await clock.advance(by: .seconds(1))
      await store.receive(\.linkedSessionFetched) {
        $0.linkedSessionFetches.remove(ids[index])
        $0.linkedSessions[ids[index]] = found(ids[index])
        $0.sessionDetail?.sessionLinks[ids[index]] = .session(title: "T\(index + 1)", parentID: nil)
      }
    }
    // The queued ID started when the first finished, at one second.
    await clock.advance(by: .seconds(2))
    await store.receive(\.linkedSessionFetched) {
      $0.linkedSessionFetches = []
      $0.linkedSessions[ids[6]] = found(ids[6])
      $0.sessionDetail?.sessionLinks[ids[6]] = .session(title: "T7", parentID: nil)
    }

    // The failed ID, seen again, asks again.
    await store.send(.sessionDetail(.presented(.sessionLinksAppeared([ids[1]])))) {
      $0.sessionDetail?.sessionLinks[ids[1]] = .resolving
    }
    await store.receive(\.sessionDetail.presented.delegate.resolveSessionLinks) {
      $0.linkedSessionFetches = [ids[1]]
    }
    await clock.advance(by: .seconds(2))
    await store.receive(\.linkedSessionFetched) {
      $0.linkedSessionFetches = []
      $0.linkedSessions[ids[1]] = found(ids[1])
      $0.sessionDetail?.sessionLinks[ids[1]] = .session(title: "T2", parentID: nil)
    }
    #expect(Set(calls.value.prefix(6)) == Set(ids.prefix(6)))
    #expect(calls.value.dropFirst(6) == [ids[6], ids[1]])
  }

  @Test func aLinkLookupThatLandsAfterLeavingItsScreenOpensNothing() async {
    let clock = TestClock()
    let target = session(Self.id, title: "Elsewhere")
    var state = home()
    state.pushSubagent(session("ses_subsubsubsubsubsubsubsubsu", title: "Explore", parent: "ses_rootrootrootrootrootrootro"))
    let subagent = state.subagentStack.ids.last!
    let screen = state.linkScreen
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, _ in
        try? await clock.sleep(for: .seconds(1))
        return target
      }
    }
    await store.send(.subagentStack(.element(id: subagent, action: .delegate(.openSessionLink(Self.id))))) {
      $0.pendingLinkedSessionOpen = PendingLinkedSessionOpen(id: Self.id, screen: screen)
    }
    // Back to the root before the lookup lands.
    await store.withExhaustivity(.off(showSkippedAssertions: false)) {
      await store.send(.subagentsPopped(toDepth: 0))
    }
    await clock.advance(by: .seconds(1))
    await store.receive(\.linkedSessionOpened) {
      $0.linkedSessions[Self.id] = target
      $0.pendingLinkedSessionOpen = nil
    }
    await store.finish()
    #expect(store.state.subagentStack.isEmpty)
    #expect(store.state.sessionDetail?.session?.id == "ses_rootrootrootrootrootrootro")
  }

  @Test func aRowWhoseLookupFailedAsksAgainWhenItNextAppears() async {
    let failures = LockIsolated(1)
    let store = TestStore(initialState: home()) { HomeFeature() } withDependencies: {
      $0.openCodeClient.getSession = { _, id throws(OpenCodeClientError) in
        if failures.withValue({ defer { $0 -= 1 }; return $0 > 0 }) {
          throw OpenCodeClientError(message: "Unavailable", statusCode: 503)
        }
        return OpenCodeSession(id: id, title: "OPENCODE", projectID: "p", directory: "/p", updatedAt: .now)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let sent = LockIsolated<[SessionFeature.Action]>([])
    let rows = TranscriptListViewController(
      configuration: .init(
        sessionID: "ses_rootrootrootrootrootrootro", historyGeneration: 0, entries: [],
        hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
        isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
      ),
      composerHeight: 80, scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in },
      send: { action in sent.withValue { $0.append(action) } }
    )
    // The row's sends reach the screen, and the screen's links reach the rows.
    func appear() async {
      rows.sessionLinksAppeared([Self.id], row: "a")
      for action in sent.withValue({ defer { $0 = [] }; return $0 }) {
        await store.send(.sessionDetail(.presented(action)))
      }
      rows.configuration.sessionLinks = store.state.sessionDetail?.sessionLinks ?? [:]
    }

    await appear()
    await store.receive(\.linkedSessionFetched)
    #expect(store.state.sessionDetail?.sessionLinks[Self.id] == nil, "The failed lookup is forgotten")
    rows.configuration.sessionLinks = store.state.sessionDetail?.sessionLinks ?? [:]

    await appear()
    #expect(store.state.sessionDetail?.sessionLinks[Self.id] == .resolving, "The row asked again")
    await store.receive(\.linkedSessionFetched)
    #expect(store.state.sessionDetail?.sessionLinks[Self.id] == .session(title: "OPENCODE", parentID: nil))
    rows.configuration.sessionLinks = store.state.sessionDetail?.sessionLinks ?? [:]

    // Answered: appearing again asks nothing.
    rows.sessionLinksAppeared([Self.id], row: "a")
    #expect(sent.value.isEmpty)
    await store.finish()
  }

  // MARK: Hot paths (OC-486)

  @Test func aStreamedDeltaLeavesTheRowsLinkContextEqual() {
    let targets: [String: SessionLinkTarget] = [Self.id: .session(title: "HOME", parentID: nil)]
    let first = SessionLinkContext(targets: targets, row: "a") { _ in }
    // Each reconfigure makes a new closure; only targets and the row count.
    #expect(first == SessionLinkContext(targets: targets, row: "a") { _ in })
    #expect(first != SessionLinkContext(targets: targets, row: "b") { _ in })
    #expect(first != SessionLinkContext(targets: [Self.id: .resolving], row: "a") { _ in })
  }

  @Test func reinjectingAnEqualContextDoesNotRedrawItsReaders() throws {
    final class Count { var value = 0 }
    struct Reader: View {
      let count: Count
      @Environment(\.sessionLinks) private var links
      var body: some View {
        count.value += 1
        return Text("\(links.targets.count)")
      }
    }
    // A cell's root: rebuilt on every reconfigure, with a fresh closure.
    struct Row: View {
      let count: Count
      let targets: [String: SessionLinkTarget]
      var body: some View {
        Reader(count: count).environment(\.sessionLinks, SessionLinkContext(targets: targets, row: "a") { _ in })
      }
    }
    let count = Count()
    var targets: [String: SessionLinkTarget] = [Self.id: .resolving]
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let host = UIHostingController(rootView: Row(count: count, targets: targets))
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()
    let drawn = count.value
    for _ in 0..<3 {
      host.rootView = Row(count: count, targets: targets)
      host.view.layoutIfNeeded()
    }
    #expect(count.value == drawn, "A new closure alone redraws nothing (\(drawn) → \(count.value))")
    targets[Self.id] = .session(title: "HOME", parentID: nil)
    host.rootView = Row(count: count, targets: targets)
    host.view.layoutIfNeeded()
    #expect(count.value == drawn + 1, "An answer still redraws (\(drawn) → \(count.value))")
  }

  @Test func markingChecksTheSourceAndStillFindsEscapedIDs() {
    #expect(OpenCodeMarkdownBlock.uncachedInlineEntry("A **plain** reply about uses_ and cases").attributed.runs.allSatisfy { $0.link == nil })
    let escaped = OpenCodeMarkdownBlock.uncachedInlineEntry("See \(Self.id.replacingOccurrences(of: "_", with: "\\_")) now").attributed
    #expect(SessionLink.ids(in: escaped) == [Self.id], "An escaped underscore renders the ID, so it links as before")
    #expect(SessionLink.ids(in: OpenCodeMarkdownBlock.uncachedInlineEntry("See `\(Self.id)`").attributed) == [Self.id])
  }

  @Test func theSourceGuardNeverSkipsALinkTheFullScanFinds() {
    let tail = String(Self.id.dropFirst("ses_".count))
    let rendering = [
      "See ses&#95;\(tail) now", "See ses&lowbar;\(tail)", "See ses&#x5F;\(tail).", "&#115;es_\(tail)",
      "See ses\\_\(tail) now", "`\(Self.id)`", "Open \(Self.id) or `\(Self.other)`",
    ]
    // Foundation keeps inline HTML as text, so a comment joins nothing.
    let other = [
      "se<!--x-->s_\(tail)",
      "A **plain** reply about uses_ and cases", "`ses&#95;\(tail)`", "ses_\(tail.prefix(6))**\(tail.dropFirst(6))**",
      "**ses**_\(tail)", "[\(Self.id)](https://example.com)", "Fish &amp; chips \\* no IDs",
    ]
    func check(_ markdown: String) -> [String] {
      let parsed = (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown)
      var fast = parsed, slow = parsed
      SessionLink.mark(&fast, markdown: markdown)
      SessionLink.markRuns(&slow)
      #expect(fast == slow, "\(markdown)")
      return SessionLink.ids(in: slow)
    }
    for markdown in rendering + other {
      #expect(check(markdown).isEmpty == !rendering.contains(markdown), "\(markdown)")
    }
    // Markup Markdown drops, at each junction of the prefix and around it.
    let dropped = [
      "", "<!--x-->", "<b>", "</b>", "<b></b>", "*", "**", "_", "__", "~~", "`", "``", "[]()", "[](https://x)",
      "![](x)", "[^1]", "<https://x>", "&#95;", "&#115;", "\\", "\\_", "]",
    ]
    for a in dropped {
      for b in dropped {
        let body = "se\(a)s\(b)_\(tail)"
        for wrapped in [body, "*\(body)*", "**\(body)**", "~~\(body)~~", "x \(body) y"] { _ = check(wrapped) }
      }
    }
    #expect(!SessionLink.mayRenderID("Plain reply with `code`, **bold** and [a link](https://example.com)"))
  }

  @Test func onlyTextThatPresentsLinksCarriesChips() {
    for markdown in ["Plain reply with [a link](https://example.com) and `code`", "Open `\(Self.id)` or \(Self.other)"] {
      let blocks = OpenCodeMarkdownBlock.blocks(from: markdown, inlineCache: nil)
      guard case let .paragraph(text) = blocks.first?.kind else { Issue.record("Not a paragraph"); return }
      let shown = PresentedMarkdownText.make(text, sessionLinks: [:], arrivals: [], knownLength: nil) { _ in nil }
      // `ArrivingText.hasSessionChips` trusts this to skip the chip scans.
      #expect(SessionChipText.contains(shown.text) == !shown.sessionIDs.isEmpty)
    }
  }

  @Test func anOlderPageResolvesOnlyTheLinksItAdds() async {
    let linking: (String) -> [OpenCodeMarkdownBlock] = { OpenCodeMarkdownBlock.blocks(from: "See `\($0)`", inlineCache: nil) }
    var state = SessionFeature.State(
      server: server, session: session("ses_rootrootrootrootrootrootro", title: "Root"),
      cachedItems: [.userText(id: "u2", text: "Latest"), .assistantMarkdown(id: "a2", blocks: linking(Self.other))]
    )
    state.earlierHistory = .loading(cursor: "c1", reachedLoadedItems: true)
    let store = TestStore(initialState: state) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let page = OpenCodeTranscriptPage(items: [.userText(id: "u1", text: "Older"), .assistantMarkdown(id: "a1", blocks: linking(Self.id))], next: nil)
    await store.send(.earlierHistoryResponse(sessionID: state.session!.id, generation: 0, cursor: "c1", .success(page)))
    await store.receive(\.sessionLinksAppeared, [Self.id])
    #expect(store.state.items.map(\.id) == ["u1", "a1", "u2", "a2"])
    await store.finish()
  }
}

/// Run with the transcript CPU benchmarks (`scripts/bench-transcript-cpu.py`).
extension TranscriptCPUBenchmarkTests {
  /// Session links on the hot paths (OC-486): a prose reply streaming into
  /// the 500-item session, with and without linked session IDs, and the
  /// link scan an older-history page merge pays.
  func testSessionLinkCPU() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["TRANSCRIPT_CPU_BENCH"] == "1")
    await TranscriptCPUBenchmarkTests.runSessionLinkBenchmarks()
  }

  static func sessionLinkProse(paragraphs: Int, links: Bool) -> String {
    let ids = ["ses_ea0cb2871ffeNzq62aRonBKB2l", "ses_e9ff44bffffe07ia9B2fLdhYb2"]
    return (0..<paragraphs).map { index in
      let mention = links && index.isMultiple(of: 3) ? " See `\(ids[index % 2])` for the earlier run." : ""
      return "Paragraph \(index): preserve **formatting \(index)**, `value_\(index)` and [reference \(index)](https://example.com/\(index)) as the reply grows.\(mention)\n\n"
    }.joined()
  }

  /// Median of seven runs after a warm-up, in the bench script's METRIC format.
  @MainActor
  private static func sessionLinkMetric(_ name: String, operation: @escaping @MainActor () -> Int) async {
    var samples: [Double] = []
    var checksum = 0
    for run in 0..<8 {
      await Task.yield()
      let start = ContinuousClock.now
      checksum += autoreleasepool { operation() }
      let elapsed = start.duration(to: .now).components
      if run > 0 { samples.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) }
    }
    let sorted = samples.sorted()
    let median = sorted[sorted.count / 2]
    let mad = samples.map { abs($0 - median) }.sorted()[samples.count / 2]
    print("METRIC \(name)=\(median) mad=\(mad) min=\(sorted.first!) max=\(sorted.last!) checksum=\(checksum)")
    XCTAssertGreaterThan(checksum, 0)
  }

  @MainActor
  private static func runSessionLinkBenchmarks() async {
    let section = "## Streaming response\n\nKeep **stable identities** while the reply grows. Read `Sources/Session.swift`."
    let session500Items = makeSession500Items(blocks: OpenCodeMarkdownBlock.blocks(from: section))
    let baseTime = benchBaseTime
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
    let session = OpenCodeSession(id: "ses_bench_500", title: "Bench 500", projectID: "proj_bench", directory: "/Users/kit/code/app", updatedAt: baseTime)
    let streamMessageID = openCodeID(Double(125 * 900 + 30), counter: 3)

    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
    for links in [false, true] {
      let characters = Array(sessionLinkProse(paragraphs: 24, links: links))
      let deltas = (0..<64).map { step in
        String(characters[(characters.count * step / 64)..<(characters.count * (step + 1) / 64)])
      }
      await sessionLinkMetric("session_links_controller_stream_prose_\(links ? "links" : "plain")_64_deltas_ms") {
        OpenCodeMarkdownBlock.InlineCache.shared.clear()
        return withDependencies {
          $0.continuousClock = ImmediateClock()
          $0.date = .constant(baseTime)
        } operation: {
          var state = SessionFeature.State(server: server, session: session, cachedItems: session500Items, isRunning: true)
          state.sessionLinks = [
            "ses_ea0cb2871ffeNzq62aRonBKB2l": .session(title: "Fix the build", parentID: nil),
            "ses_e9ff44bffffe07ia9B2fLdhYb2": .session(title: "Explore the parser", parentID: "ses_bench_500"),
          ]
          let store = Store(initialState: state) { SessionFeature() }
          let bridge = SessionScrollEdgeBridge()
          let projectionCache = SessionTranscriptView.ProjectionCache()
          let transcriptView = SessionTranscriptView(
            store: store, scrollEdgeBridge: bridge, dismissKeyboard: {},
            onPreviewImage: { _ in }, onOpenFile: { _ in }, top: .init()
          )
          let controller = TranscriptListViewController(
            configuration: transcriptView.configuration(using: projectionCache),
            composerHeight: 80, scrollEdgeBridge: bridge, top: .init(), reduceMotion: true,
            setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in },
            send: { store.send($0) }
          )
          let window = UIWindow(windowScene: scene)
          window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
          window.rootViewController = controller
          window.makeKeyAndVisible()
          controller.view.layoutIfNeeded()
          defer { window.isHidden = true }
          var total = 0
          for delta in deltas {
            autoreleasepool {
              store.send(.contentBatch(sessionID: session.id, events: [.textDelta(messageID: streamMessageID, ordinal: 0, delta: delta)]))
              let config = transcriptView.configuration(using: projectionCache)
              controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
              controller.view.layoutIfNeeded()
              total += config.entries.count
            }
          }
          return total
        }
      }
    }

    // What one older page's merge scans for links: the whole merged
    // transcript (1,500 items, 300 replies with links) or the page alone.
    let linked = OpenCodeMarkdownBlock.blocks(from: sessionLinkProse(paragraphs: 6, links: true))
    let history: [OpenCodeTranscriptItem] = (0..<750).flatMap { index in
      [OpenCodeTranscriptItem.userText(id: "u\(index)", text: "Next"), .assistantMarkdown(id: "a\(index)", blocks: linked)]
    }
    for (name, items) in [("whole_1500", history), ("page_100", Array(history.prefix(100)))] {
      await sessionLinkMetric("session_links_history_scan_\(name)_items_ms") {
        items.flatMap(\.sessionLinkIDs).count
      }
    }
  }
}
