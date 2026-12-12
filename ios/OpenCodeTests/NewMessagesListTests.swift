import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

/// The list's side of the New divider: whether what arrived fits is decided
/// from real row heights, and without the experiment no divider shows.
@MainActor
struct NewMessagesListTests {
  private struct Harness {
    let controller: TranscriptListViewController
    let configuration: TranscriptListViewController.Configuration
    let list: UICollectionView
    let window: UIWindow
    let actions: LockIsolated<[SessionFeature.Action]>
    let base: [OpenCodeTranscriptItem]
  }

  /// A list on screen showing six messages; `arriving` with its mark
  /// already in the first configuration, and `attached: false` leaves the
  /// list out of the window, its view loaded.
  private func harness(id: String, arriving: [OpenCodeTranscriptItem] = [], attached: Bool = true, tall: Bool = false) throws -> Harness {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: id, title: id, projectID: "p", directory: "/p", updatedAt: .distantPast)
    let base = (tall ? [tallReply("b0")] : []) + (0..<6).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    let actions = LockIsolated<[SessionFeature.Action]>([])
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: base)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, action in
        actions.withValue { $0.append(action) }
        return .none
      }
    }
    var configuration = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: base + arriving),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    if let first = arriving.first {
      let mark = NewMessagesMark(itemID: first.id, lastItemID: arriving.last?.id, generation: 1)
      configuration.newMessages = NewMessagesPlacement.resolve(mark, items: base + arriving, entries: configuration.entries)
    }
    let controller = TranscriptListViewController(
      store: store, configuration: configuration, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: true,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    if attached {
      window.rootViewController = controller
      window.makeKeyAndVisible()
      controller.view.layoutIfNeeded()
      _ = controller.view.snapshotView(afterScreenUpdates: true)
    } else {
      controller.loadViewIfNeeded()
    }
    return Harness(
      controller: controller, configuration: configuration, list: try #require(controller.view as? UICollectionView),
      window: window, actions: actions, base: base
    )
  }

  /// One reply far taller than the screen, laid out at an estimated height
  /// that would fit.
  private func tallReply(_ id: String) -> OpenCodeTranscriptItem {
    let text = (1...40).map { "Paragraph \($0): the upload queue waited behind the extension's session until the app left." }
      .joined(separator: "\n\n")
    return .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: text))
  }

  /// Rows of a few lines each: at the list's 44 pt estimate a dozen fit on
  /// screen, at their real height they don't.
  private func mediumReplies(_ count: Int) -> [OpenCodeTranscriptItem] {
    (0..<count).map { index in
      .assistantMarkdown(id: "r\(index)", blocks: OpenCodeMarkdownBlock.blocks(from:
        "Step \(index): the app's uploads waited behind the extension's background session, so they all finished at once when the app left."))
    }
  }

  private func shortReply(_ id: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: id, blocks: OpenCodeMarkdownBlock.blocks(from: "Fixed."))
  }

  /// What arrived, with its mark, applied as a read would bring it.
  @discardableResult
  private func arrive(
    _ arrived: [OpenCodeTranscriptItem], in h: Harness, reduceMotion: Bool = true,
    generation: Int = 1, composerHeight: CGFloat = 80, isRunning: Bool = false
  ) throws -> TranscriptListViewController.Configuration {
    var next = h.configuration
    let items = h.base + arrived
    next.entries = TranscriptEntry.build(from: items)
    next.isRunning = isRunning
    let mark = NewMessagesMark(itemID: arrived[0].id, lastItemID: arrived.last?.id, generation: generation)
    next.newMessages = NewMessagesPlacement.resolve(mark, items: items, entries: next.entries)
    #expect(next.newMessages != nil)
    h.controller.update(configuration: next, composerHeight: composerHeight, top: .init(), reduceMotion: reduceMotion, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    return next
  }

  /// Takes the list off screen (another session in front, as when the
  /// drawer switches away) and puts it back.
  private func detach(_ h: Harness) {
    h.window.rootViewController = UIViewController()
    h.window.layoutIfNeeded()
    #expect(h.controller.view.window == nil)
  }

  private func attach(_ h: Harness) async {
    h.window.rootViewController = h.controller
    h.window.layoutIfNeeded()
    #expect(h.controller.view.window != nil)
    h.controller.view.setNeedsLayout()
    h.controller.view.layoutIfNeeded()
    await settle()
    h.controller.view.layoutIfNeeded()
  }

  private func bottom(_ list: UIScrollView) -> CGFloat {
    max(-list.adjustedContentInset.top, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
  }

  private func settle() async {
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
  }

  private func reportedFit(_ h: Harness) -> Bool {
    h.actions.value.contains { if case .newMessagesFit = $0 { true } else { false } }
  }

  @Test func aTallArrivalAtAnEstimatedHeightIsntJudgedToFit() async throws {
    let h = try harness(id: "tall")
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow, "A reply taller than the screen keeps its divider")
    #expect(!reportedFit(h))
    #expect(bottom(h.list) - h.list.contentOffset.y > 100, "The reader lands at the divider, not the end")
  }

  /// Rows whose estimates fit but whose real heights don't keep the
  /// divider, on screen and when they land while the list is away.
  @Test(arguments: [true, false])
  func rowsThatOnlyFitAtTheirEstimateKeepTheDivider(_ onScreen: Bool) async throws {
    let h = try harness(id: "estimate-\(onScreen)")
    defer { h.window.isHidden = true }
    if !onScreen { h.window.isHidden = true }
    try arrive(mediumReplies(12), in: h)
    if !onScreen {
      h.window.isHidden = false
      h.controller.view.layoutIfNeeded()
    }
    await settle()
    #expect(h.list.contentSize.height > h.list.bounds.height, "Taller than the screen at real heights")
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!reportedFit(h))
  }

  /// A long arrival is measured only until it's proven not to fit, a
  /// screen or so past the divider, never the whole tail.
  @Test func aLongArrivalMeasuresOnlyTheRowsThatProveItDoesntFit() async throws {
    let h = try harness(id: "long")
    defer { h.window.isHidden = true }
    let configuredBefore = Set(h.controller.configurationsForTesting.keys)
    try arrive(mediumReplies(200), in: h)
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!reportedFit(h))
    #expect(bottom(h.list) - h.list.contentOffset.y > h.list.bounds.height, "The reader lands at the divider")
    let measured = Set(h.controller.configurationsForTesting.keys).subtracting(configuredBefore)
    #expect(!measured.isEmpty && measured.count <= 40, "Measured \(measured.count) of 200 arriving rows")
  }

  @Test func aShortArrivalFitsAndShowsAtTheEndWithoutTheDivider() async throws {
    let h = try harness(id: "short")
    defer { h.window.isHidden = true }
    try arrive([shortReply("r1"), shortReply("r2")], in: h)
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(reportedFit(h))
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
  }

  /// A late read the reader watches slides up: a tall arrival stops at the
  /// divider, a short one at the end with no divider.
  @Test(arguments: [true, false])
  func aWatchedReadSlidesToTheDividerOnlyWhenItDoesntFit(_ tall: Bool) async throws {
    let h = try harness(id: "slide-\(tall)")
    defer { h.window.isHidden = true }
    try arrive(tall ? [tallReply("r1")] : [shortReply("r1")], in: h, reduceMotion: false)
    try await Task.sleep(for: .seconds(1.2))
    h.controller.view.layoutIfNeeded()
    #expect(h.controller.showsNewMessagesDividerRow == tall)
    #expect(reportedFit(h) == !tall)
    if tall {
      #expect(bottom(h.list) - h.list.contentOffset.y > 100)
    } else {
      #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
    }
  }

  /// Many one-word replies: each measures below the list's 44 pt estimate,
  /// so the end moves up as they self-size.
  private func tinyReplies(_ count: Int) -> [OpenCodeTranscriptItem] {
    (0..<count).map { .assistantMarkdown(id: "t\($0)", blocks: OpenCodeMarkdownBlock.blocks(from: "Ok.")) }
  }

  /// Rows shrinking to their real height while the list measures them must
  /// not hand the reader back to the follower: the opening landing ends at
  /// the divider, browsing, with no follower started.
  @Test func rowsShrinkingBelowTheirEstimateDontRestartTheFollowerOnLanding() async throws {
    let h = try harness(id: "shrink-land")
    defer { h.window.isHidden = true }
    try arrive(tinyReplies(60), in: h)
    await settle()
    h.controller.view.layoutIfNeeded()
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!h.controller.isFollowingForTesting, "Landed at the divider, the reader browses")
    #expect(!h.controller.isFollowerRunningForTesting)
    let target = try #require(h.controller.newMessagesDividerOffsetForTesting)
    #expect(abs(h.list.contentOffset.y - target) < 1, "At the divider: \(h.list.contentOffset.y) vs \(target)")
  }

  /// The same during a slide the reader watches: it stays the slide's own
  /// motion (browsing, no follower) and ends exactly at the divider.
  @Test func rowsShrinkingBelowTheirEstimateDontRestartTheFollowerDuringASlide() async throws {
    let h = try harness(id: "shrink-slide")
    defer { h.window.isHidden = true }
    try arrive(tinyReplies(60), in: h, reduceMotion: false)
    var sawReveal = false
    let deadline = CACurrentMediaTime() + 1.5
    while CACurrentMediaTime() < deadline {
      if h.controller.isRevealingForTesting {
        sawReveal = true
        #expect(!h.controller.isFollowingForTesting, "The slide browses")
        #expect(!h.controller.isFollowerRunningForTesting, "No second motion beside the slide")
      }
      try await Task.sleep(for: .milliseconds(8))
    }
    #expect(sawReveal)
    h.controller.view.layoutIfNeeded()
    #expect(!h.controller.isFollowerRunningForTesting)
    let target = try #require(h.controller.newMessagesDividerOffsetForTesting)
    #expect(abs(h.list.contentOffset.y - target) < 1, "At the divider: \(h.list.contentOffset.y) vs \(target)")
  }

  /// Shrinking rows that fit end the slide exactly at the end.
  @Test func shrinkingRowsThatFitEndTheSlideAtTheEnd() async throws {
    let h = try harness(id: "shrink-fit")
    defer { h.window.isHidden = true }
    try arrive(tinyReplies(5), in: h, reduceMotion: false)
    try await Task.sleep(for: .seconds(1.2))
    h.controller.view.layoutIfNeeded()
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
  }

  /// Kit's case: his message, then one tool call under Working. All of it
  /// fits under the divider, so no divider.
  @Test func oneToolCallUnderWorkingFitsWithoutTheDivider() async throws {
    let h = try harness(id: "kit")
    defer { h.window.isHidden = true }
    try arrive([shortReply("r1")], in: h, isRunning: true)
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(reportedFit(h))
  }

  /// What landed while the list was away is decided once the reader is in
  /// front of it, on the screen they read it on, not while away.
  @Test func whatLandedAwayIsDecidedOnceTheReaderIsBack() async throws {
    let h = try harness(id: "away-fits")
    defer { h.window.isHidden = true }
    detach(h)
    try arrive(mediumReplies(3), in: h)
    await settle()
    #expect(!reportedFit(h), "Nothing is decided away from the reader")
    #expect(h.controller.showsNewMessagesDividerRow)
    await attach(h)
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(reportedFit(h))
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
  }

  /// Too tall to fit, decided on return: the divider shows and the reader
  /// lands on it.
  @Test func whatLandedAwayAndDoesntFitShowsTheDividerOnReturn() async throws {
    let h = try harness(id: "away-tall")
    defer { h.window.isHidden = true }
    detach(h)
    try arrive([tallReply("r1")], in: h)
    await attach(h)
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!reportedFit(h))
    #expect(bottom(h.list) - h.list.contentOffset.y > 100, "At the divider, not the end")
  }

  /// The configuration a session screen builds from its state.
  private func configuration(_ state: SessionFeature.State, in h: Harness) -> TranscriptListViewController.Configuration {
    var next = h.configuration
    next.entries = TranscriptEntry.build(from: state.items, isRunning: state.isRunning)
    next.isRunning = state.isRunning
    next.newMessages = NewMessagesPlacement.resolve(state.newMessages, items: state.items, entries: next.entries)
    return next
  }

  /// What fit as the reader arrived is read: a tall reply that streams in
  /// under it, and the read that follows, bring no divider. Run through the
  /// real reducer, which takes the list's answer.
  @Test func aDividerThatFitDoesntComeBackWhileStreaming() async throws {
    let h = try harness(id: "fit-stream")
    defer { h.window.isHidden = true }
    let session = OpenCodeSession(id: "fit-stream", title: "fit-stream", projectID: "p", directory: "/p", updatedAt: .distantPast)
    var state = SessionFeature.State(
      server: OpenCodeServer(url: "http://localhost:4096", username: "", password: ""), session: session,
      cachedItems: h.base + [shortReply("r1")]
    )
    state.isVisible = true
    state.hasRenderedFirstContentFrame = true
    state.nextRefreshID = 1
    state.refresh = .init(id: 1, reason: .open)
    func reduce(_ body: () -> Void) {
      withDependencies {
        $0.continuousClock = ImmediateClock()
        $0.date.now = Date(timeIntervalSince1970: 100)
        $0.uuid = .incrementing
      } operation: { body() }
    }
    reduce { state.noteOpening(seen: Set(h.base.map(\.id))) }
    #expect(state.newMessages?.itemID == "r1")
    h.controller.update(configuration: configuration(state, in: h), composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
    for action in h.actions.value {
      guard case .newMessagesFit = action else { continue }
      reduce { _ = SessionFeature().reduce(into: &state, action: action) }
    }
    #expect(state.newMessages == nil, "the store took the answer")

    // A tall reply streams in front of them, then the open read lands.
    let text = (1...40).map { "Paragraph \($0): the upload queue waited behind the extension's session." }.joined(separator: "\n\n")
    reduce {
      _ = SessionFeature().reduce(into: &state, action: .contentBatch(sessionID: session.id, events: [
        .textDelta(messageID: "msg_live", ordinal: 0, delta: text),
      ]))
    }
    h.controller.update(configuration: configuration(state, in: h), composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
    let read = state.items
    reduce {
      _ = SessionFeature().reduce(into: &state, action: .refreshResponse(
        sessionID: session.id, requestID: 1, .success(.init(observed: session, items: read, scope: .page))
      ))
    }
    #expect(state.newMessages == nil)
    h.controller.update(configuration: configuration(state, in: h), composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
  }

  /// A divider that showed as the reader arrived stays through the keyboard,
  /// and goes once they rest at the end with everything under it on screen
  /// (its rows turned short, so it never scrolls up past the header).
  @Test func dividerWithShortContentBelowClearsWhenReaderScrollsToEnd() async throws {
    let h = try harness(id: "shown-clears")
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow)
    // The keyboard comes and goes.
    let next = h.controller.configuration
    h.controller.update(configuration: next, composerHeight: 400, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    #expect(h.controller.showsNewMessagesDividerRow)
    // The tall reply turns short (a fold closing), and a read places the
    // mark again with one more row under it.
    try arrive([shortReply("r1"), shortReply("r2")], in: h, generation: 2)
    await settle()
    #expect(!reportedFit(h))
    h.controller.scrollViewWillBeginDragging(h.list)
    h.list.setContentOffset(CGPoint(x: 0, y: bottom(h.list)), animated: false)
    h.controller.scrollViewDidScroll(h.list)
    h.controller.scrollViewDidEndDragging(h.list, willDecelerate: false)
    await settle()
    await settle()
    #expect(h.actions.value.contains { if case .newMessagesPassed(2) = $0 { true } else { false } })
  }

  /// A divider on the last screen with the reader at rest at the end, motion
  /// on: it fades. Returns once the reader reaches the end.
  private func restAtTheEndWithTheDividerOnScreen(_ h: Harness) async throws {
    try arrive([tallReply("r1")], in: h)
    await settle()
    try arrive([shortReply("r1"), shortReply("r2")], in: h, generation: 2)
    h.controller.update(configuration: h.controller.configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow)
    h.controller.scrollViewWillBeginDragging(h.list)
    h.list.setContentOffset(CGPoint(x: 0, y: bottom(h.list)), animated: false)
    h.controller.scrollViewDidScroll(h.list)
    h.controller.scrollViewDidEndDragging(h.list, willDecelerate: false)
  }

  private func passed(_ h: Harness) -> Bool {
    h.actions.value.contains { if case .newMessagesPassed(2) = $0 { true } else { false } }
  }

  private func waitForPassed(_ h: Harness) async throws {
    for _ in 0..<40 where !passed(h) { try await Task.sleep(for: .milliseconds(50)) }
  }

  /// Where the last row sits on screen.
  private func lastRowOnScreen(_ h: Harness) -> CGFloat {
    let last = h.list.indexPathsForVisibleItems.compactMap { h.list.layoutAttributesForItem(at: $0)?.frame.maxY }.max() ?? 0
    return last - h.list.contentOffset.y
  }

  /// The divider fades at rest at the end, and its row closes with what's
  /// under it holding still: no slide up and spring back.
  @Test func aFadedDividerClosesWithoutMovingTheRowsUnderIt() async throws {
    let h = try harness(id: "fade-holds", tall: true)
    defer { h.window.isHidden = true }
    try await restAtTheEndWithTheDividerOnScreen(h)
    await settle()
    let before = lastRowOnScreen(h)
    try await waitForPassed(h)
    #expect(passed(h))
    // The store takes the answer: the mark goes.
    var next = h.controller.configuration
    next.newMessages = nil
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(abs(lastRowOnScreen(h) - before) < 1, "The last row moved \(lastRowOnScreen(h) - before) pt")
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1, "The reader stays at the end")
    try await Task.sleep(for: .milliseconds(300))
    h.controller.view.layoutIfNeeded()
    #expect(abs(lastRowOnScreen(h) - before) < 1, "The last row moved \(lastRowOnScreen(h) - before) pt")
  }

  /// The store clears a mark whose divider is on screen (Mark as Read, the
  /// desktop viewing the session) with the reader at the end: it fades and
  /// closes on a spring, its row held until then; the end holds and the rows
  /// above slide down into its place.
  @Test func aClearedDividerOnScreenClosesWithTheEndHeld() async throws {
    let h = try harness(id: "clear-closes", tall: true)
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    try arrive([shortReply("r1"), shortReply("r2")], in: h, generation: 2)
    h.controller.update(configuration: h.controller.configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(h.controller.dividerIsInView)
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
    let before = lastRowOnScreen(h)
    var next = h.controller.configuration
    next.newMessages = nil
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    #expect(h.controller.dividerMotion?.direction == .leaving)
    #expect(h.controller.dataSource.snapshot().indexOfItem(.newDivider) != nil, "Its row stays while it closes")
    #expect(!h.controller.showsNewMessagesDividerRow)
    var heights: [CGFloat] = []
    for _ in 0..<20 {
      try await Task.sleep(for: .milliseconds(50))
      h.controller.view.layoutIfNeeded()
      #expect(abs(lastRowOnScreen(h) - before) < 1, "The last row moved \(lastRowOnScreen(h) - before) pt")
      if let frame = h.controller.layoutFrame(for: .newDivider) { heights.append(frame.height) }
    }
    #expect(heights.count >= 2 && zip(heights, heights.dropFirst()).allSatisfy { $0 >= $1 }, "It closes over frames: \(heights)")
    #expect(h.controller.dividerMotion == nil)
    #expect(h.controller.dataSource.snapshot().indexOfItem(.newDivider) == nil)
  }

  /// A divider on screen at the end, reader following, motion on.
  private func showDividerAtTheEnd(_ h: Harness) async throws {
    try arrive([tallReply("r1")], in: h)
    await settle()
    try arrive([shortReply("r1"), shortReply("r2")], in: h, generation: 2)
    h.controller.update(configuration: h.controller.configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(h.controller.dividerIsInView)
  }

  private func setMark(_ mark: NewMessagesPlacement?, _ h: Harness) {
    var next = h.controller.configuration
    next.newMessages = mark
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
  }

  /// Leaving the session mid-collapse lands it: back, no half-closed,
  /// faded divider is left, and nothing moves on the way back.
  @Test func leavingMidCollapseLandsTheDividerClosed() async throws {
    let h = try harness(id: "leave-mid-collapse", tall: true)
    defer { h.window.isHidden = true }
    try await showDividerAtTheEnd(h)
    let before = lastRowOnScreen(h)
    setMark(nil, h)
    try await Task.sleep(for: .milliseconds(120))
    h.controller.view.layoutIfNeeded()
    let mid = try #require(h.controller.layoutFrame(for: .newDivider)?.height)
    #expect(h.controller.dividerMotion != nil && mid > 2 && mid < 44, "Mid-collapse: \(mid) pt")
    h.controller.viewWillDisappear(false)
    h.controller.viewDidDisappear(false)
    #expect(h.controller.dividerMotion == nil)
    #expect(h.controller.dataSource.snapshot().indexOfItem(.newDivider) == nil)
    h.controller.viewWillAppear(false)
    h.controller.viewDidAppear(false)
    h.controller.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(300))
    h.controller.view.layoutIfNeeded()
    #expect(h.controller.dividerMotion == nil)
    #expect(h.controller.dataSource.snapshot().indexOfItem(.newDivider) == nil)
    #expect(abs(lastRowOnScreen(h) - before) < 1, "The last row moved \(lastRowOnScreen(h) - before) pt")
  }

  /// Leaving while a divider turns back (the reader took the list as it
  /// left on being read) lands it open: full height, fully drawn.
  @Test func leavingMidTurnBackLandsTheDividerOpen() async throws {
    let h = try harness(id: "leave-mid-return", tall: true)
    defer { h.window.isHidden = true }
    try await showDividerAtTheEnd(h)
    let full = try #require(h.controller.layoutFrame(for: .newDivider)?.height)
    h.controller.scrollViewWillBeginDragging(h.list)
    h.list.setContentOffset(CGPoint(x: 0, y: bottom(h.list)), animated: false)
    h.controller.scrollViewDidScroll(h.list)
    h.controller.scrollViewDidEndDragging(h.list, willDecelerate: false)
    await settle()
    #expect(h.controller.dividerMotion?.direction == .leaving)
    try await Task.sleep(for: .milliseconds(120))
    h.controller.scrollViewWillBeginDragging(h.list)
    #expect(h.controller.dividerMotion?.direction == .entering)
    try await Task.sleep(for: .milliseconds(30))
    h.controller.view.layoutIfNeeded()
    let mid = try #require(h.controller.layoutFrame(for: .newDivider)?.height)
    #expect(mid < full - 2, "Mid-return: \(mid) of \(full) pt")
    h.controller.viewWillDisappear(false)
    h.controller.viewDidDisappear(false)
    #expect(h.controller.dividerMotion == nil)
    h.controller.viewWillAppear(false)
    h.controller.viewDidAppear(false)
    h.controller.view.layoutIfNeeded()
    let frame = try #require(h.controller.layoutFrame(for: .newDivider))
    #expect(abs(frame.height - full) < 0.5, "Back at \(frame.height) of \(full) pt")
    let alpha = try #require(h.controller.visibleCell(for: .newDivider)?.contentView.alpha)
    #expect(alpha == 1)
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!passed(h))
  }

  /// The reader takes the list while the divider fades: it stays.
  @Test func scrollingDuringTheFadeKeepsTheDivider() async throws {
    let h = try harness(id: "fade-cancel", tall: true)
    defer { h.window.isHidden = true }
    try await restAtTheEndWithTheDividerOnScreen(h)
    await settle()
    h.controller.scrollViewWillBeginDragging(h.list)
    try await Task.sleep(for: .milliseconds(700))
    #expect(!passed(h))
    #expect(h.controller.showsNewMessagesDividerRow)
  }

  /// Browsing far up at an earlier divider, the mark moves to a short reply
  /// at the end, screens below them: it keeps its divider, which shows them
  /// where what's new starts once they scroll down.
  @Test func browsingFarUpKeepsTheDividerOnAShortReplyScreensBelow() async throws {
    let h = try harness(id: "browse-far")
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    #expect(!h.controller.isFollowingForTesting, "Landed at the divider, the reader browses")
    var next = h.controller.configuration
    let items = h.base + [tallReply("r1"), .userText(id: "u2", text: "Thanks"), shortReply("r2")]
    next.entries = TranscriptEntry.build(from: items)
    next.newMessages = NewMessagesPlacement.resolve(
      NewMessagesMark(itemID: "r2", lastItemID: "r2", generation: 2), items: items, entries: next.entries
    )
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow, "The reply is screens below the reader")
    #expect(!reportedFit(h))
  }

  /// Browsing at an earlier divider, the mark moves to a short reply at the
  /// end (their prompt from the desktop, answered) that's on their screen:
  /// it's measured where the reader is, and a reply that fits gets no divider.
  @Test func browsingFromPreviousMarkReevaluatesFitWhenMarkMovesToShortReplyAtEnd() async throws {
    let h = try harness(id: "browse-moves")
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow)
    #expect(!h.controller.isFollowingForTesting, "Landed at the divider, the reader browses")
    var next = h.controller.configuration
    // The tall reply folded short, so the answer is on their screen.
    let items = h.base + [shortReply("r1"), .userText(id: "u2", text: "Thanks"), shortReply("r2")]
    next.entries = TranscriptEntry.build(from: items)
    next.newMessages = NewMessagesPlacement.resolve(
      NewMessagesMark(itemID: "r2", lastItemID: "r2", generation: 2), items: items, entries: next.entries
    )
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow, "A short reply at the end fits")
  }

  /// A list that took its first snapshot before it was ever laid out, off
  /// screen, still decides once the reader sees it: a short reply gets no
  /// divider.
  @Test func initialOffscreenSnapshotBeforeFirstLayoutStillDecidesFitWhenShown() async throws {
    let h = try harness(id: "first-layout", arriving: [shortReply("r1")], attached: false)
    defer { h.window.isHidden = true }
    h.window.rootViewController = h.controller
    h.window.makeKeyAndVisible()
    var next = h.configuration
    next.isRunning = true
    h.controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    // Decided by the update that showed it, not left to a later layout.
    #expect(!h.controller.showsNewMessagesDividerRow)
    h.controller.view.layoutIfNeeded()
    await settle()
    #expect(!h.controller.showsNewMessagesDividerRow)
    #expect(reportedFit(h))
    #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1)
  }

  /// Without the divider, a reply up to a little taller than the screen
  /// reads from the end: the divider shows only when what's under it runs
  /// more than `TranscriptTunables.newOverflow` (120 pt) past the screen,
  /// and what fits ends at the bottom, never a few points short of it.
  @Test func replyThatFitsWithoutDividerHeightDoesNotShowDividerOrStopShortOfBottom() async throws {
    var sawFit = false, sawDivider = false
    for count in 1...16 {
      let h = try harness(id: "overflow-\(count)")
      try arrive(mediumReplies(count), in: h)
      await settle()
      h.controller.view.layoutIfNeeded()
      if h.controller.showsNewMessagesDividerRow {
        sawDivider = true
        let divider = try #require(h.controller.newMessagesDividerOffsetForTesting)
        #expect(bottom(h.list) - divider > 120, "\(count) rows: only \(bottom(h.list) - divider) pt past the screen")
      } else {
        sawFit = true
        #expect(abs(h.list.contentOffset.y - bottom(h.list)) < 1, "\(count) rows: at the end")
      }
      h.window.isHidden = true
    }
    #expect(sawFit && sawDivider)
  }

  @Test func whatsNewFitsWithTheDividerGoneAndALittleOverflow() {
    typealias List = TranscriptListViewController
    // The reply is 20 pt shorter than the screen; the divider made it 14 pt taller.
    #expect(List.newMessagesFit(dividerOffset: 1000, end: 1014, dividerHeight: 34, overflow: 0))
    #expect(!List.newMessagesFit(dividerOffset: 1000, end: 1040, dividerHeight: 34, overflow: 0))
    #expect(List.newMessagesFit(dividerOffset: 1000, end: 1140, dividerHeight: 34, overflow: 120))
    #expect(!List.newMessagesFit(dividerOffset: 1000, end: 1160, dividerHeight: 34, overflow: 120))
  }

  /// At the end with the divider below the header: everything under it is
  /// in front of the reader.
  @Test func theDividerIsOnTheLastScreenAtTheEndBelowTheHeader() {
    #expect(NewMessagesPlacement.isOnLastScreen(dividerMaxY: 534, offsetY: 300, topInset: 100, end: 300))
    #expect(!NewMessagesPlacement.isOnLastScreen(dividerMaxY: 534, offsetY: 200, topInset: 100, end: 300), "Not at the end")
    #expect(!NewMessagesPlacement.isOnLastScreen(dividerMaxY: 384, offsetY: 300, topInset: 100, end: 300), "Under the header")
    #expect(NewMessagesPlacement.isOnLastScreen(dividerMaxY: 414, offsetY: 300, topInset: 100, end: 300), "Straddling the header's edge")
  }

  /// Read down to the end, the divider (above, under the header) goes.
  @Test func reachingTheEndPastTheDividerClearsIt() async throws {
    let h = try harness(id: "passed")
    defer { h.window.isHidden = true }
    try arrive([tallReply("r1")], in: h)
    await settle()
    #expect(h.controller.showsNewMessagesDividerRow)
    h.controller.scrollViewWillBeginDragging(h.list)
    h.list.setContentOffset(CGPoint(x: 0, y: bottom(h.list)), animated: false)
    h.controller.scrollViewDidScroll(h.list)
    h.controller.scrollViewDidEndDragging(h.list, willDecelerate: false)
    await settle()
    #expect(h.actions.value.contains { if case .newMessagesPassed(1) = $0 { true } else { false } })
  }

  /// The visible top is under the header: a divider still behind the header
  /// counts as read, one below it doesn't.
  @Test func theDividerIsPassedOnceItsAboveTheHeadersEdge() {
    #expect(NewMessagesPlacement.isPassed(dividerMaxY: 130, offsetY: 40, topInset: 100))
    #expect(!NewMessagesPlacement.isPassed(dividerMaxY: 150, offsetY: 40, topInset: 100))
  }
}
