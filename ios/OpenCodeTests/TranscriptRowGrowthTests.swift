import CoreGraphics
import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@Suite
@MainActor
struct TranscriptRowGrowthTests {
  /// Rows arriving together grow faster than arrivals glide: the view rides
  /// them at that speed and no faster, keeps that speed while the growth
  /// still lies ahead (no stall back to rest), and lands on the end.
  @Test func rowsGrowingTogetherRideAtTheGlideSpeedWithoutStalling() async throws {
    let count = 40
    let (controller, configuration, scroll, window) = try makeTranscriptListHarness(id: "growth", count: count, reduceMotion: false)
    defer { window.isHidden = true }
    // Past the opening settle, when arrivals start to glide.
    try await Task.sleep(for: .milliseconds(900))
    let text = String(repeating: "A longer message that arrives with the others and wraps over several lines. ", count: 3)
    let items = (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
      + (0..<4).map { OpenCodeTranscriptItem.userText(id: "new\($0)", text: "\($0) \(text)") }
    var next = configuration
    next.entries = TranscriptEntry.build(from: items)
    let frames = FrameSampler(scroll)
    defer { frames.stop() }
    let before = scroll.contentSize.height
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    // The rows start at no height, so the list is on its end at once; wait
    // out the growth.
    try await Task.sleep(for: .seconds(1.2))
    _ = try await frames.waitUntilSettledOnBottom(timeout: 3)
    let grown = scroll.contentSize.height - before
    let samples = frames.offsets
    #expect(grown > 300, "The rows grew \(grown) pt; too little to need riding")
    let steps = zip(samples.dropFirst(), samples).map { ($0.offset - $1.offset, $0.bottom - $0.offset) }
    let largest = steps.map(\.0).max() ?? 0
    #expect(largest <= 18.5, "A frame moved \(largest) pt")
    // Once at full speed, the view keeps it while the end is still far.
    let stalls = zip(steps.dropFirst(), steps).filter { now, previous in
      previous.0 >= 15 && now.0 < previous.0 / 2 && now.1 > 40
    }
    #expect(stalls.isEmpty, "Slowed from full speed short of the end: \(stalls.map { ($0.1.0, $0.0.0) })")
  }

  @Test func rideCarriesWhatOneFrameLeftOverAtTheSameSpeed() {
    var ride = GrowthRide()
    // Three rows grow 30 pt together at the end in one frame.
    let first = ride.offset(from: 100, endBefore: 100, end: 130, step: 18)
    #expect(first == 118)
    #expect(ride.deficit == 12)
    // The next frame, short of the end only by what the ride left, it rides on.
    let second = ride.offset(from: first, endBefore: 130, end: 135, step: 18)
    #expect(second == 135)
    #expect(ride.deficit == 0)
    // Short of the end for another reason (a follower on its way), it waits.
    let third = ride.offset(from: 100, endBefore: 160, end: 170, step: 18)
    #expect(third == 100)
    // Past the end (settling onto it), growth fills it before the view moves.
    var held = GrowthRide()
    #expect(held.offset(from: 200, endBefore: 180, end: 190, step: 18) == 200)
    #expect(held.offset(from: 200, endBefore: 190, end: 210, step: 18) == 210)
  }

  /// Content that shrinks while its row is still growing (a streamed block
  /// settling shorter) never carries the row past it: it eases back from
  /// where it stands, and a nearer target ahead is reached without passing it.
  @Test func growthNeverPassesItsTarget() {
    func run(_ growth: inout RowGrowth, from time: inout CFTimeInterval, frames: Int) -> [CGFloat] {
      (0..<frames).map { _ in
        time += 1.0 / 60
        growth.advance(by: 1.0 / 60, upTo: time)
        return growth.height
      }
    }
    var time: CFTimeInterval = 0
    var growth = RowGrowth(from: 226, to: 287, at: 0, width: 440)
    let rising = run(&growth, from: &time, frames: 12)
    #expect(rising.last! < 287 && rising.last! > 250, "\(rising)")
    growth.retarget(rising.last! - 2)
    let back = run(&growth, from: &time, frames: 40)
    #expect(back.max()! <= rising.last! + 0.01, "Grew past its content: \(back)")
    #expect(abs(back.last! - (rising.last! - 2)) < 0.01)

    var ahead = RowGrowth(from: 0, to: 200, at: 0, width: 440)
    time = 0
    _ = run(&ahead, from: &time, frames: 8)
    ahead.retarget(ahead.height + 0.5)
    let near = run(&ahead, from: &time, frames: 20)
    #expect(near.max()! <= near.last! + 0.01, "Passed a nearer target: \(near)")
  }

  @Test func anImageRowsSpringNeverPassesItsTarget() {
    var time: CFTimeInterval = 0
    func run(_ growth: inout RowGrowth, frames: Int) -> [CGFloat] {
      (0..<frames).map { _ in
        time += 1.0 / 60
        growth.advance(by: 1.0 / 60, upTo: time)
        return growth.height
      }
    }
    var growth = RowGrowth(from: 100, to: 420, at: 0, width: 440, springDuration: 0.5)
    let opening = run(&growth, frames: 90)
    #expect(zip(opening, opening.dropFirst()).allSatisfy { $0 <= $1 }, "Reversed: \(opening)")
    #expect(opening.last == 420 && growth.isFinished)

    // Retargeted just ahead while moving fast, it lands there and stays.
    var ahead = RowGrowth(from: 0, to: 400, at: 0, width: 440, springDuration: 0.5)
    time = 0
    _ = run(&ahead, frames: 10)
    ahead.retarget(ahead.height + 1)
    let near = run(&ahead, frames: 30)
    #expect(near.max()! <= near.last! + 0.01, "Passed a nearer target: \(near)")
    #expect(zip(near, near.dropFirst()).allSatisfy { $0 <= $1 + 0.01 }, "Reversed: \(near)")
  }

  @Test func growthLandsAtAnotherWidth() {
    let growth = RowGrowth(from: 0, to: 120, at: 0, width: 440)
    #expect(growth.continues(atWidth: 440))
    #expect(!growth.continues(atWidth: 956))
  }

  @Test func streamedReplyGrowsContinuouslyWithoutStallingOrSnapping() throws {
    let count = 20
    let clock = TestMotionClock()
    clock.schedulesDisplayLink = false
    let (controller, configuration, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "stream-growth", count: count, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    _ = frames.waitUntilSettledOnBottom()
    clock.now += 1.0

    let baseItems = (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    let streamChunks = [
      "Each arriving chunk fades in over **200 ms**",
      " while `TopAnchoredRow` holds the text pinned",
      " to its top edge. When a chunk wraps onto a new line,",
    ]
    var text = ""
    var next = configuration
    next.isRunning = true
    let before = scroll.contentOffset.y
    var deltas: [CGFloat] = []
    var updateJumps: [CGFloat] = []
    var previous = scroll.contentOffset.y
    for chunk in streamChunks {
      text += chunk
      next.entries = TranscriptEntry.build(
        from: baseItems + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))]
      )
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
      updateJumps.append(abs(scroll.contentOffset.y - previous))
      previous = scroll.contentOffset.y
      for _ in 0..<12 {
        _ = frames.stepFrame()
        deltas.append(scroll.contentOffset.y - previous)
        previous = scroll.contentOffset.y
      }
    }
    let totalGrown = scroll.contentOffset.y - before
    let movingFrames = deltas.filter { $0 > 0.1 }.count
    let maxStep = deltas.max() ?? 0
    let maxUpdateJump = updateJumps.max() ?? 0
    #expect(totalGrown > 55, "Expected 3-line growth, got \(totalGrown) pt")
    #expect(maxUpdateJump <= 1, "Snapshot apply jumped offset by \(maxUpdateJump) pt: \(updateJumps)")
    #expect(movingFrames >= 15, "Expected continuous multi-frame growth, got \(movingFrames) moving frames: \(deltas)")
    #expect(maxStep <= 18.5, "Expected smooth per-frame steps without snapping, max step was \(maxStep) pt")
  }

  /// Navigating to a session and then receiving its full REST window, an
  /// earlier-history page, or a tall catch-up must keep a following reader
  /// pinned to the bottom without firing premature Frame-0 history paging or
  /// clamping onto unmeasured row estimates.
  @Test func openingAndDelayedLoadsKeepTheReaderPinnedToTheBottom() throws {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "oc386-open", title: "OC-386", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let tallParagraph = (1...6).map {
      "Line \($0): detailed markdown response that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let initialItems = (18..<30).map { index -> OpenCodeTranscriptItem in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Question \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer \(index)\n\(tallParagraph)"))
    }
    let actions = LockIsolated<[SessionFeature.Action]>([])
    var showsJump = false
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: initialItems)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, action in
        actions.withValue { $0.append(action) }
        return .none
      }
    }
    var configuration = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: initialItems),
      hasEarlierItems: true, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let controller = TranscriptListViewController(
      store: store, configuration: configuration, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { showsJump = $0 }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    let list = try #require(controller.view as? UICollectionView)
    list.layoutIfNeeded()

    // 1. Frame-0 open lands at the bottom and never pages earlier history from offset 0.
    let openBottomDistance = abs(listBottom(list) - list.contentOffset.y)
    #expect(openBottomDistance <= 1, "Frame-0 open distance from bottom: \(openBottomDistance)")
    #expect(!showsJump)
    #expect(
      !actions.value.contains { if case .showEarlierTapped = $0 { true } else { false } },
      "Frame-0 layout at offset 0 must not request earlier history while following"
    )

    // 2. Delayed open REST load prepends 18 tall items above the initial 12-item window.
    let fullWindowItems = (0..<18).map { index -> OpenCodeTranscriptItem in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Earlier question \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Earlier answer \(index)\n\(tallParagraph)"))
    } + initialItems
    configuration.entries = TranscriptEntry.build(from: fullWindowItems)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let afterPrependDistance = abs(listBottom(list) - list.contentOffset.y)
    #expect(
      afterPrependDistance <= 1,
      "Delayed REST prepend moved following reader \(afterPrependDistance) pt away from bottom (offset=\(list.contentOffset.y), target=\(listBottom(list)), height=\(list.contentSize.height))"
    )
    #expect(!showsJump)

    // 2b. Tall pre-tail expansion and pre-tail turn insertion above the newest
    // turn keep the newest turn at the exact same screen position (0 pt jump).
    func tailQuestionScreenY() -> CGFloat? {
      list.indexPathsForVisibleItems.sorted().last.flatMap {
        list.collectionViewLayout.layoutAttributesForItem(at: $0)?.frame.minY
      }.map { $0 - list.contentOffset.y }
    }
    let tailScreenYBeforePreTail = try #require(tailQuestionScreenY())
    var preTailGrownItems = fullWindowItems
    let tallPreTailText = (1...18).map { "Pre-tail paragraph \($0): \(tallParagraph)" }.joined(separator: "\n\n")
    preTailGrownItems[preTailGrownItems.count - 3] = .assistantMarkdown(
      id: "m27",
      blocks: OpenCodeMarkdownBlock.blocks(from: tallPreTailText)
    )
    configuration.entries = TranscriptEntry.build(from: preTailGrownItems)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    let tailScreenYAfterPreTailGrowth = try #require(tailQuestionScreenY())
    #expect(
      abs(tailScreenYAfterPreTailGrowth - tailScreenYBeforePreTail) <= 0.5,
      "Tall pre-tail growth moved the newest row by \(abs(tailScreenYAfterPreTailGrowth - tailScreenYBeforePreTail)) pt"
    )
    #expect(abs(listBottom(list) - list.contentOffset.y) <= 1)

    var preTailInsertedItems = Array(fullWindowItems.dropFirst(2))
    preTailInsertedItems.insert(
      contentsOf: [
        .userText(id: "m27a_u", text: "Inserted question\n\(tallParagraph)"),
        .assistantMarkdown(id: "m27a_a", blocks: OpenCodeMarkdownBlock.blocks(from: tallPreTailText)),
      ],
      at: preTailInsertedItems.count - 2
    )
    configuration.entries = TranscriptEntry.build(from: preTailInsertedItems)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    let tailScreenYAfterPreTailInsert = try #require(tailQuestionScreenY())
    #expect(
      abs(tailScreenYAfterPreTailInsert - tailScreenYBeforePreTail) <= 0.5,
      "Pre-tail catch-up insertion moved the newest row by \(abs(tailScreenYAfterPreTailInsert - tailScreenYBeforePreTail)) pt"
    )
    #expect(abs(listBottom(list) - list.contentOffset.y) <= 1)
    #expect(!showsJump)

    // 3. Cached short tail reply replaced in-place by its full multi-paragraph REST text.
    var grownTailItems = fullWindowItems
    let expandedText = (1...18).map { "Expanded paragraph \($0): \(tallParagraph)" }.joined(separator: "\n\n")
    grownTailItems[grownTailItems.count - 1] = .assistantMarkdown(
      id: "m29",
      blocks: OpenCodeMarkdownBlock.blocks(from: expandedText)
    )
    configuration.entries = TranscriptEntry.build(from: grownTailItems)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let afterTailGrowthDistance = abs(listBottom(list) - list.contentOffset.y)
    #expect(
      afterTailGrowthDistance <= 1,
      "In-place tail growth left following reader \(afterTailGrowthDistance) pt away from bottom"
    )
    #expect(!showsJump)

    // 4. Stale cached window replaced by 36 tall REST items.
    let replacementItems = (30..<66).map { index -> OpenCodeTranscriptItem in
      index.isMultiple(of: 2)
        ? .userText(id: "r\(index)", text: "Turn \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "r\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    let replacementEntries = TranscriptEntry.build(from: replacementItems)
    configuration.entries = replacementEntries
    configuration.newMessages = nil
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let afterReplacementDistance = abs(listBottom(list) - list.contentOffset.y)
    #expect(
      afterReplacementDistance <= 1,
      "Tall catch-up window left following reader \(afterReplacementDistance) pt away from bottom (offset=\(list.contentOffset.y), target=\(listBottom(list)), height=\(list.contentSize.height))"
    )
    #expect(!showsJump)

    // 5. Disjoint window replacement with <= RowEntrance.maximumRows items and no NewMessagesPlacement.
    let compactDisjointItems = (70..<73).map { index -> OpenCodeTranscriptItem in
      .assistantMarkdown(
        id: "d\(index)",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Disjoint reply \(index)\n\(tallParagraph)\n\(tallParagraph)")
      )
    }
    configuration.entries = TranscriptEntry.build(from: compactDisjointItems)
    configuration.newMessages = nil
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let afterDisjointDistance = abs(listBottom(list) - list.contentOffset.y)
    #expect(
      afterDisjointDistance <= 1,
      "Disjoint window replacement left following reader \(afterDisjointDistance) pt away from bottom"
    )
    #expect(!showsJump)
  }

  /// Control: if the reader manually scrolled away from the bottom before the
  /// delayed load arrives, their browsing intent and reading anchor hold.
  @Test func delayedLoadPreservesBrowsingWhenTheReaderScrolledUp() async throws {
    var showsJump = false
    let (controller, configuration, list, window) = try makeTranscriptListHarness(
      id: "oc386-browse",
      count: 24,
      reduceMotion: false,
      jumpButton: { showsJump = $0 }
    )
    defer { window.isHidden = true }

    let bottom = listBottom(list)
    #expect(abs(list.contentOffset.y - bottom) <= 1)
    #expect(!showsJump)

    // Reader drags 300 pt up from the bottom and settles via the deferred drag release.
    let browseOffset = max(0, bottom - 300)
    controller.scrollViewWillBeginDragging(list)
    list.setContentOffset(CGPoint(x: 0, y: browseOffset), animated: false)
    let dragging = DraggingScrollView(frame: list.bounds)
    dragging.contentOffset = list.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(showsJump)

    let visibleBefore = try #require(list.indexPathsForVisibleItems.sorted().first)
    let frameBefore = try #require(list.layoutAttributesForItem(at: visibleBefore)?.frame)
    let screenYBefore = frameBefore.minY - list.contentOffset.y

    // Delayed load prepends 12 older items above and appends 2 new items below.
    let updatedItems = (0..<12).map { OpenCodeTranscriptItem.userText(id: "old\($0)", text: "Older \($0)") }
      + (0..<24).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
      + (0..<2).map {
        OpenCodeTranscriptItem.assistantMarkdown(
          id: "new\($0)",
          blocks: OpenCodeMarkdownBlock.blocks(from: "New reply \($0)")
        )
      }
    var next = configuration
    next.entries = TranscriptEntry.build(from: updatedItems)
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    #expect(showsJump, "Browsing reader must not be pulled back to the bottom on delayed load")
    #expect(listBottom(list) - list.contentOffset.y > 250)
    let shiftedIndex = IndexPath(item: visibleBefore.item + 12, section: 0)
    let frameAfter = try #require(list.layoutAttributesForItem(at: shiftedIndex)?.frame)
    let screenYAfter = frameAfter.minY - list.contentOffset.y
    #expect(abs(screenYAfter - screenYBefore) <= 1, "Reading anchor drifted by \(screenYAfter - screenYBefore) pt")
  }

  /// OC-375: While browsing mid-history, the row the reader is looking at
  /// below the header must hold its screen position through:
  /// (a) delayed initial REST load prepending tall unmeasured rows and expanding a cached row under the header,
  /// (b) streaming growth and new assistant/user messages arriving above (under the header / in a tall row starting above the screen) and below the viewport,
  /// (c) reconnect snapshot rewriting a row above the reading anchor and a row extending below the screen,
  /// (d) older-page insertion prepending tall markdown/code rows above the reading anchor,
  /// (e) self-sizing height settlement of rows above the reading anchor (image preview revision and intrinsic size settlement).
  @Test func browsingAnchorHoldsAcrossDelayedLoadsStreamingReconnectPagingAndSelfSizing() async throws {
    let tallParagraph = (1...6).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()

    func makeBrowsingScenario(id: String, headerPeekItem: Int = 14, peekInset: CGFloat = 20) async throws -> (
      controller: TranscriptListViewController,
      config: TranscriptListViewController.Configuration,
      list: UICollectionView,
      window: UIWindow,
      items: [OpenCodeTranscriptItem],
      headerPeekIndex: IndexPath,
      headerPeekItemID: String,
      anchorEntryID: String,
      anchorYBefore: CGFloat
    ) {
      var showsJump = false
      let (controller, baseConfig, list, window) = try makeTranscriptListHarness(
        id: id,
        count: 24,
        reduceMotion: false,
        jumpButton: { showsJump = $0 }
      )
      let items: [OpenCodeTranscriptItem] = (12..<36).map { index in
        if index == 12 {
          return .userText(id: "m12", text: "Short prompt 12")
        }
        return index.isMultiple(of: 2)
          ? .userText(id: "m\(index)", text: "Prompt \(index): \(tallParagraph)")
          : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
      }
      var config = baseConfig
      config.hasEarlierItems = true
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      _ = controller.view.snapshotView(afterScreenUpdates: true)

      let headerPeekIndex = IndexPath(item: headerPeekItem, section: 0)
      controller.scrollViewWillBeginDragging(list)
      list.scrollToItem(at: headerPeekIndex, at: .top, animated: false)
      list.layoutIfNeeded()
      let settledPeekFrame = try #require(list.layoutAttributesForItem(at: headerPeekIndex)?.frame)
      // Place headerPeekIndex.maxY peekInset pt inside collectionView.bounds (under the top header + 44 pt reading band).
      list.setContentOffset(CGPoint(x: 0, y: settledPeekFrame.maxY - peekInset), animated: false)
      list.layoutIfNeeded()
      let finalPeekFrame = try #require(list.layoutAttributesForItem(at: headerPeekIndex)?.frame)
      list.setContentOffset(CGPoint(x: 0, y: finalPeekFrame.maxY - peekInset), animated: false)
      let dragging = DraggingScrollView(frame: list.bounds)
      dragging.contentOffset = list.contentOffset
      controller.scrollViewDidScroll(dragging)
      controller.scrollViewDidEndDragging(list, willDecelerate: false)
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      list.layoutIfNeeded()
      #expect(showsJump)

      let visibleTop = list.contentOffset.y + list.adjustedContentInset.top
      let anchorIndex = try #require(
        list.indexPathsForVisibleItems.sorted().first { indexPath in
          guard indexPath.item > 0,
                let frame = list.layoutAttributesForItem(at: indexPath)?.frame else { return false }
          return frame.minY >= visibleTop + 8
        }
      )
      let headerPeekItemID = try #require(config.entries[headerPeekIndex.item - 1].itemIDs.first)
      let anchorEntryID = config.entries[anchorIndex.item - 1].id
      let anchorFrame = try #require(list.layoutAttributesForItem(at: anchorIndex)?.frame)
      let anchorYBefore = anchorFrame.minY - list.contentOffset.y
      return (controller, config, list, window, items, headerPeekIndex, headerPeekItemID, anchorEntryID, anchorYBefore)
    }

    func anchorScreenY(
      in list: UICollectionView,
      config: TranscriptListViewController.Configuration,
      entryID: String
    ) throws -> CGFloat {
      let entryIdx = try #require(config.entries.firstIndex { $0.id == entryID })
      let indexPath = IndexPath(item: entryIdx + (config.hasEarlierItems ? 1 : 0), section: 0)
      let frame = try #require(list.layoutAttributesForItem(at: indexPath)?.frame)
      return frame.minY - list.contentOffset.y
    }

    // (a) Delayed initial REST load after cached paint while already scrolled up.
    do {
      var (controller, config, list, window, items, _, headerPeekItemID, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-a")
      defer { window.isHidden = true }
      items = (0..<12).map { index in
        index.isMultiple(of: 2)
          ? .userText(id: "m\(index)", text: "Earlier prompt \(index)\n\(tallParagraph)\n\(tallParagraph)")
          : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Earlier reply \(index)\n\(tallParagraph)\n\(tallParagraph)"))
      } + items.map { item in
        guard item.id == headerPeekItemID else { return item }
        return .assistantMarkdown(
          id: item.id,
          blocks: OpenCodeMarkdownBlock.blocks(from: "Expanded cached reply\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
        )
      } + [
        .userText(id: "m36", text: "New prompt 36\n\(tallParagraph)"),
        .assistantMarkdown(id: "m37", blocks: OpenCodeMarkdownBlock.blocks(from: "New reply 37\n\(tallParagraph)")),
      ]
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      controller.view.setNeedsLayout()
      controller.view.layoutIfNeeded()

      let driftA = try anchorScreenY(in: list, config: config, entryID: anchorEntryID) - anchorYBefore
      #expect(abs(driftA) <= 1, "Case (a) delayed REST load moved browsing anchor by \(driftA) pt")
    }

    // (b) Streaming growth + new assistant/user messages arriving above (under the header) and below the viewport.
    do {
      var (controller, config, list, window, items, _, headerPeekItemID, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-b")
      defer { window.isHidden = true }
      let streamingAboveIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
      items[streamingAboveIdx] = .assistantMarkdown(
        id: headerPeekItemID,
        blocks: OpenCodeMarkdownBlock.blocks(from: "Streamed growth above\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
      )
      items.append(.assistantMarkdown(
        id: "m36",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Streamed reply below\n\(tallParagraph)\n\(tallParagraph)")
      ))
      config.isRunning = true
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      controller.view.setNeedsLayout()
      controller.view.layoutIfNeeded()

      let driftB = try anchorScreenY(in: list, config: config, entryID: anchorEntryID) - anchorYBefore
      #expect(abs(driftB) <= 1, "Case (b) streaming growth / arrivals moved browsing anchor by \(driftB) pt")
    }

    // (c) Reconnect snapshot rewriting rows above and below the reading anchor, plus idle repaint.
    do {
      var (controller, config, list, window, items, _, headerPeekItemID, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-c")
      defer { window.isHidden = true }
      let aboveIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
      let belowIdx = min(items.count - 1, aboveIdx + 2)
      items[aboveIdx] = .assistantMarkdown(
        id: headerPeekItemID,
        blocks: OpenCodeMarkdownBlock.blocks(from: "Reconnect rewrite above\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
      )
      items[belowIdx] = .assistantMarkdown(
        id: items[belowIdx].id,
        blocks: OpenCodeMarkdownBlock.blocks(from: "Reconnect rewrite below\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
      )
      items += [
        .assistantMarkdown(id: "m36", blocks: OpenCodeMarkdownBlock.blocks(from: "Added during outage 1\n\(tallParagraph)")),
        .assistantMarkdown(id: "m37", blocks: OpenCodeMarkdownBlock.blocks(from: "Added during outage 2\n\(tallParagraph)")),
      ]
      config.isRunning = false
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(450))
      list.layoutIfNeeded()

      let driftC = try anchorScreenY(in: list, config: config, entryID: anchorEntryID) - anchorYBefore
      #expect(abs(driftC) <= 1, "Case (c) reconnect snapshot rewrite moved browsing anchor by \(driftC) pt")
    }

    // (d) Older-page insertion prepending tall items above the current window while browsing near the top,
    // followed by new tail arrivals while visibleLimit == items.count (verifying browsingWindowStartID pins the paged window).
    do {
      var (controller, config, list, window, items, _, _, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-d", headerPeekItem: 1, peekInset: 60)
      defer { window.isHidden = true }
      let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
      let session = OpenCodeSession(id: "oc375-d", title: "Session", projectID: "p", directory: "/p", updatedAt: .distantPast)
      var sessionState = SessionFeature.State(server: server, session: session, cachedItems: items)
      sessionState.visibleLimit = items.count
      sessionState.browsingWindowStartID = sessionState.visibleItems.first?.id

      let olderPage: [OpenCodeTranscriptItem] = (0..<15).map { index in
        index.isMultiple(of: 2)
          ? .userText(id: "page\(index)", text: "Paged prompt \(index)\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
          : .assistantMarkdown(id: "page\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Paged reply \(index)\n\(tallParagraph)\n\(tallParagraph)"))
      }
      sessionState.visibleLimit += 15
      sessionState.items = olderPage + sessionState.items
      sessionState.pinBrowsingWindowIfNeeded()
      config.isLoadingEarlier = false
      config.entries = TranscriptEntry.build(from: sessionState.visibleItems)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      controller.view.setNeedsLayout()
      controller.view.layoutIfNeeded()

      // Tail arrivals after paging must not evict the newly paged top rows while browsing.
      let tailItems: [OpenCodeTranscriptItem] = [
        .userText(id: "tail1", text: "Tail prompt\n\(tallParagraph)"),
        .assistantMarkdown(id: "tail2", blocks: OpenCodeMarkdownBlock.blocks(from: "Tail reply\n\(tallParagraph)")),
      ]
      sessionState.items += tailItems
      #expect(sessionState.visibleItems.first?.id == "page0")
      config.entries = TranscriptEntry.build(from: sessionState.visibleItems)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      controller.view.setNeedsLayout()
      controller.view.layoutIfNeeded()

      let driftD = try anchorScreenY(in: list, config: config, entryID: anchorEntryID) - anchorYBefore
      #expect(abs(driftD) <= 1, "Case (d) older-page insertion moved browsing anchor by \(driftD) pt")
    }

    // (e) Self-sizing height settlement of a row above the reading anchor (image preview revision / intrinsic size change).
    do {
      var (controller, config, list, window, items, headerPeekIndex, headerPeekItemID, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-e")
      defer { window.isHidden = true }
      let aboveSettlementIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
      let aboveCell = try #require(list.cellForItem(at: headerPeekIndex))
      items[aboveSettlementIdx] = .assistantMarkdown(
        id: headerPeekItemID,
        blocks: OpenCodeMarkdownBlock.blocks(from: "Settled image/table above\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
      )
      config.entries = TranscriptEntry.build(from: items)
      controller.imageContentRevised(in: aboveCell.contentView)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(350))
      controller.view.setNeedsLayout()
      controller.view.layoutIfNeeded()

      let driftE = try anchorScreenY(in: list, config: config, entryID: anchorEntryID) - anchorYBefore
      #expect(abs(driftE) <= 1, "Case (e) self-sizing height settlement above viewport moved browsing anchor by \(driftE) pt")
    }

    // (f) Per-frame trace of SSE streaming + tall anchor row growing at its bottom while its top is above the header + REST snapshot landing after SSE + rows growing above the anchor.
    do {
      var (controller, config, list, window, items, _, headerPeekItemID, anchorEntryID, _) =
        try await makeBrowsingScenario(id: "oc375-f")
      defer { window.isHidden = true }
      // Make the reading anchor row itself tall enough that when scrolled 120 pt into it,
      // its minY lies above contentOffset.y while its maxY extends well below readingTop.
      let anchorItemIdx = try #require(items.firstIndex { "user-\($0.id)" == anchorEntryID || $0.id == anchorEntryID })
      let anchorItemID = items[anchorItemIdx].id
      anchorEntryID = anchorItemID
      items[anchorItemIdx] = .assistantMarkdown(
        id: anchorItemID,
        blocks: OpenCodeMarkdownBlock.blocks(
          from: (1...14).map { "Code block line \($0): \(tallParagraph)" }.joined(separator: "\n\n")
        )
      )
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()

      // Scroll partway into anchorEntryID so anchorFrame.minY < list.contentOffset.y.
      let anchorIdxBefore = try #require(config.entries.firstIndex { $0.id == anchorEntryID })
      let anchorIndexPathBefore = IndexPath(item: anchorIdxBefore + (config.hasEarlierItems ? 1 : 0), section: 0)
      let initialAnchorFrame = try #require(list.layoutAttributesForItem(at: anchorIndexPathBefore)?.frame)
      controller.scrollViewWillBeginDragging(list)
      list.setContentOffset(CGPoint(x: 0, y: initialAnchorFrame.minY + 120), animated: false)
      list.layoutIfNeeded()
      let dragging = DraggingScrollView(frame: list.bounds)
      dragging.contentOffset = list.contentOffset
      controller.scrollViewDidScroll(dragging)
      controller.scrollViewDidEndDragging(list, willDecelerate: false)
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      list.layoutIfNeeded()

      let baselineY = try anchorScreenY(in: list, config: config, entryID: anchorEntryID)
      #expect(baselineY < 0, "Anchor row starts above contentOffset.y while its body fills the screen")

      var frameOffsets: [CGFloat] = [baselineY]
      func sampleFrames(count: Int) throws {
        var now = CACurrentMediaTime()
        for _ in 0..<count {
          let next = now + (1.0 / 60.0)
          _ = controller.stepMotionFrame(timestamp: now, targetTimestamp: next)
          controller.view.setNeedsLayout()
          controller.view.layoutIfNeeded()
          _ = controller.view.snapshotView(afterScreenUpdates: true)
          frameOffsets.append(try anchorScreenY(in: list, config: config, entryID: anchorEntryID))
          now = next
        }
      }

      let watcher = MotionWatch()
      TranscriptMotionTrace.shared.setPlaygroundWatch(watcher)
      TranscriptMotionTrace.shared.attach(controller)
      TranscriptMotionTrace.shared.beginCapture()
      defer {
        _ = TranscriptMotionTrace.shared.endCapture()
        TranscriptMotionTrace.shared.detach(controller)
        TranscriptMotionTrace.shared.setPlaygroundWatch(nil)
      }

      // Phase 1: SSE deltas grow both the row above the anchor AND the bottom of the tall anchor row itself, plus append new streaming rows below.
      for step in 1...4 {
        let aboveIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
        items[aboveIdx] = .assistantMarkdown(
          id: headerPeekItemID,
          blocks: OpenCodeMarkdownBlock.blocks(
            from: (1...(step + 1)).map { "SSE above delta \($0)\n\(tallParagraph)" }.joined(separator: "\n")
          )
        )
        let currentAnchorIdx = try #require(items.firstIndex { $0.id == anchorItemID })
        items[currentAnchorIdx] = .assistantMarkdown(
          id: anchorItemID,
          blocks: OpenCodeMarkdownBlock.blocks(
            from: (1...(14 + step * 2)).map { "Code block line \($0): \(tallParagraph)" }.joined(separator: "\n\n")
          )
        )
        items.append(.assistantMarkdown(
          id: "sse-tail-\(step)",
          blocks: OpenCodeMarkdownBlock.blocks(from: "SSE tail \(step)\n\(tallParagraph)")
        ))
        config.isRunning = true
        config.entries = TranscriptEntry.build(from: items)
        controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
        frameOffsets.append(try anchorScreenY(in: list, config: config, entryID: anchorEntryID))
        try sampleFrames(count: 4)
      }

      // Phase 2: Authoritative REST snapshot lands after SSE, inserting missed earlier rows above the anchor,
      // expanding a row above the anchor, and settling the tail.
      let restPrepended: [OpenCodeTranscriptItem] = (0..<6).map { index in
        .assistantMarkdown(
          id: "rest-pre-\(index)",
          blocks: OpenCodeMarkdownBlock.blocks(from: "REST authoritative earlier \(index)\n\(tallParagraph)\n\(tallParagraph)")
        )
      }
      let aboveIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
      items[aboveIdx] = .assistantMarkdown(
        id: headerPeekItemID,
        blocks: OpenCodeMarkdownBlock.blocks(
          from: (1...8).map { "REST settled above \($0)\n\(tallParagraph)" }.joined(separator: "\n")
        )
      )
      items.insert(
        .assistantMarkdown(
          id: "rest-inserted-above-anchor",
          blocks: OpenCodeMarkdownBlock.blocks(from: "REST missed part before anchor\n\(tallParagraph)\n\(tallParagraph)")
        ),
        at: aboveIdx + 1
      )
      items = restPrepended + items + [
        .assistantMarkdown(id: "rest-tail-final", blocks: OpenCodeMarkdownBlock.blocks(from: "REST settled tail\n\(tallParagraph)")),
      ]
      config.isRunning = false
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      frameOffsets.append(try anchorScreenY(in: list, config: config, entryID: anchorEntryID))
      try sampleFrames(count: 8)
      try await Task.sleep(for: .milliseconds(450))
      try sampleFrames(count: 4)

      let capturedFrames = TranscriptMotionTrace.shared.endCapture()
      let maxJump = frameOffsets.map { abs($0 - baselineY) }.max() ?? 0
      var maxStepJump: CGFloat = 0
      for index in 1..<frameOffsets.count {
        maxStepJump = max(maxStepJump, abs(frameOffsets[index] - frameOffsets[index - 1]))
      }
      let findings = MotionAuditDetector.findings(in: capturedFrames).filter(\.kind.isError)
      #expect(maxJump <= 0.5, "Per-frame anchor offset jumped by \(maxJump) pt from baseline (offsets: \(frameOffsets))")
      #expect(maxStepJump <= 0.5, "Per-frame anchor step jumped by \(maxStepJump) pt between consecutive frames")
      #expect(findings.isEmpty, "Unexpected motion audit findings while browsing: \(findings)")
    }

    // (g) Reading anchor row (first row with y >= visibleTop + 8) per-frame proof across
    // a tall upper row hanging 80 pt below the header (> 44 pt readingTop) growing by ~110 pt
    // on reconnect, a tall row below the anchor growing at the same time, and the 400 ms
    // scheduleIdleRepaint reload colliding with above-viewport self-sizing and a late REST update.
    do {
      var (controller, config, list, window, items, _, headerPeekItemID, anchorEntryID, anchorYBefore) =
        try await makeBrowsingScenario(id: "oc375-g", headerPeekItem: 14, peekInset: 80)
      defer { window.isHidden = true }

      let watcher = MotionWatch()
      TranscriptMotionTrace.shared.setPlaygroundWatch(watcher)
      TranscriptMotionTrace.shared.attach(controller)
      TranscriptMotionTrace.shared.beginCapture()
      defer {
        _ = TranscriptMotionTrace.shared.endCapture()
        TranscriptMotionTrace.shared.detach(controller)
        TranscriptMotionTrace.shared.setPlaygroundWatch(nil)
      }

      var sampledAnchorYs: [CGFloat] = [anchorYBefore]
      func sampleBrowsingFrames(count: Int) throws {
        var now = CACurrentMediaTime()
        for _ in 0..<count {
          let next = now + (1.0 / 60.0)
          _ = controller.stepMotionFrame(timestamp: now, targetTimestamp: next)
          controller.view.setNeedsLayout()
          controller.view.layoutIfNeeded()
          _ = controller.view.snapshotView(afterScreenUpdates: true)
          sampledAnchorYs.append(try anchorScreenY(in: list, config: config, entryID: anchorEntryID))
          now = next
        }
      }

      try sampleBrowsingFrames(count: 2)

      // 1. Reconnect snapshot rewrites both the tall row starting above the header (whose bottom
      //    hangs 80 pt below the header) and a tall row below the reading anchor, plus appends two replies.
      let aboveIdx = try #require(items.firstIndex { $0.id == headerPeekItemID })
      items[aboveIdx] = .assistantMarkdown(
        id: headerPeekItemID,
        blocks: OpenCodeMarkdownBlock.blocks(
          from: (1...10).map { "Rewritten table row \($0)\n\(tallParagraph)" }.joined(separator: "\n")
        )
      )
      let belowIdx = min(items.count - 1, aboveIdx + 3)
      let belowID = items[belowIdx].id
      items[belowIdx] = .assistantMarkdown(
        id: belowID,
        blocks: OpenCodeMarkdownBlock.blocks(
          from: (1...10).map { "Rewritten below row \($0)\n\(tallParagraph)" }.joined(separator: "\n")
        )
      )
      items.append(.assistantMarkdown(id: "reconnect-append-1", blocks: OpenCodeMarkdownBlock.blocks(from: "Appended 1\n\(tallParagraph)")))
      items.append(.assistantMarkdown(id: "reconnect-append-2", blocks: OpenCodeMarkdownBlock.blocks(from: "Appended 2\n\(tallParagraph)")))
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      sampledAnchorYs.append(try anchorScreenY(in: list, config: config, entryID: anchorEntryID))
      try sampleBrowsingFrames(count: 6)

      // 2. Let the 400 ms scheduleIdleRepaint timer fire its reloadItems pass on both the above-header
      //    and below-anchor rows while sampling frames across the repaint boundary.
      for _ in 0..<10 {
        try await Task.sleep(for: .milliseconds(50))
        try sampleBrowsingFrames(count: 2)
      }

      // 3. Measure the reading anchor row (first row with y >= visibleTop + 8) across every captured
      //    browsing frame with no gesture: max single-frame move and cumulative drift.
      let capturedFrames = TranscriptMotionTrace.shared.endCapture()
      let browsingFrames = capturedFrames.filter { $0.browsing && !$0.gesture }
      #expect(!browsingFrames.isEmpty)
      let firstBrowsing = try #require(browsingFrames.first)
      let trackedRow = try #require(
        firstBrowsing.rows
          .filter { $0.y >= firstBrowsing.visibleTop + 8 }
          .min(by: { $0.y < $1.y })
      )
      var previousY = trackedRow.y
      var maxSingleFrameMove = 0.0
      var maxCumulativeDrift = 0.0
      for frame in browsingFrames {
        guard let row = frame.row(trackedRow.id) else { continue }
        maxSingleFrameMove = max(maxSingleFrameMove, abs(row.y - previousY))
        maxCumulativeDrift = max(maxCumulativeDrift, abs(row.y - trackedRow.y))
        previousY = row.y
      }
      let maxSampledDrift = sampledAnchorYs.map { abs($0 - anchorYBefore) }.max() ?? 0
      var maxSampledStep: CGFloat = 0
      for i in 1..<sampledAnchorYs.count {
        maxSampledStep = max(maxSampledStep, abs(sampledAnchorYs[i] - sampledAnchorYs[i - 1]))
      }
      #expect(maxSingleFrameMove <= 0.5, "Reading anchor (\(trackedRow.id)) max single-frame move was \(maxSingleFrameMove) pt")
      #expect(maxCumulativeDrift <= 0.5, "Reading anchor (\(trackedRow.id)) cumulative drift was \(maxCumulativeDrift) pt")
      #expect(maxSampledStep <= 0.5, "Sampled reading anchor (\(anchorEntryID)) max single-frame move was \(maxSampledStep) pt")
      #expect(maxSampledDrift <= 0.5, "Sampled reading anchor (\(anchorEntryID)) cumulative drift was \(maxSampledDrift) pt")
    }
  }

  /// Tapping ↓ (`jumpToLatestTapped`) when the visible window trims (`80 -> 20`)
  /// clamps the held offset at `bounds.lowerBound`, never triggers `closeTopGap()`
  /// to inflate `contentInset.top`, and glides smoothly to the true bottom with
  /// no step-back over `1.5 pt` (`g2-a`).
  @Test func jumpToLatestWhenWindowTrimsGlidesToBottomWithoutTopGapOrLossOfPosition() async throws {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_g2a", title: "G2A", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let allItems = (0..<80).map { index -> OpenCodeTranscriptItem in
      .userText(id: "m\(index)", text: "Message \(index): line 1\nline 2")
    }
    var sessionState = SessionFeature.State(server: server, session: session, cachedItems: allItems)
    sessionState.hasRenderedFirstContentFrame = true
    sessionState.browsingWindowStartID = "m0"
    #expect(sessionState.visibleItems.count == 80)
    let store = TestStore(initialState: sessionState) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.transcriptBrowsingChanged(false))
    #expect(store.state.browsingWindowStartID == nil)
    #expect(store.state.visibleItems.count == 80)

    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let clock = TestMotionClock()
    let (controller, configuration, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "g2-a", count: 80, reduceMotion: false)
    }
    defer { window.isHidden = true }
    var config80 = configuration
    config80.entries = TranscriptEntry.build(from: allItems)
    config80.hasEarlierItems = false
    controller.update(configuration: config80, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let baseInsetTop = scroll.contentInset.top

    // Scroll far up to m5 so the reader is browsing near the top of the 80-item window.
    let m5Frame = try #require(scroll.layoutAttributesForItem(at: IndexPath(item: 5, section: 0))?.frame)
    controller.scrollViewWillBeginDragging(scroll)
    scroll.setContentOffset(CGPoint(x: 0, y: m5Frame.minY), animated: false)
    let dragging = DraggingScrollView(frame: scroll.bounds)
    dragging.contentOffset = scroll.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }

    // Tap ↓ (`jumpRequest: 1`), then trim the window from 80 -> 20 items (`m60..<m80`) as `.transcriptBrowsingChanged(false)` does when unretained.
    controller.update(configuration: config80, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 1)
    var config20 = config80
    config20.entries = TranscriptEntry.build(from: Array(allItems.suffix(20)))
    config20.hasEarlierItems = true
    controller.update(configuration: config20, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 1)
    let frames = MotionFrameSampler(controller, scroll, clock: clock)

    let lowerBound = -scroll.adjustedContentInset.top
    #expect(scroll.contentOffset.y >= lowerBound - 0.5, "Offset \(scroll.contentOffset.y) dipped below lowerBound \(lowerBound)")
    #expect(abs(scroll.contentInset.top - baseInsetTop) <= 0.5, "closeTopGap inflated contentInset.top to \(scroll.contentInset.top)")

    var minOffsetSeen = scroll.contentOffset.y
    var maxInsetTopSeen = scroll.contentInset.top
    var blankFrames = 0
    for _ in 0..<60 {
      _ = frames.stepFrame()
      minOffsetSeen = min(minOffsetSeen, scroll.contentOffset.y)
      maxInsetTopSeen = max(maxInsetTopSeen, scroll.contentInset.top)
      if scroll.visibleCells.isEmpty { blankFrames += 1 }
      if abs(scroll.contentOffset.y - listBottom(scroll)) < 0.5 { break }
    }

    #expect(blankFrames == 0, "Expected 0 blank frames during trimmed jump glide, got \(blankFrames)")
    #expect(minOffsetSeen >= lowerBound - 0.5, "Offset dipped below lowerBound: \(minOffsetSeen) < \(lowerBound)")
    #expect(abs(maxInsetTopSeen - baseInsetTop) <= 0.5, "contentInset.top inflated to \(maxInsetTopSeen)")
    #expect(frames.largestStepBack <= 1.5, "Per-frame step back was \(frames.largestStepBack) pt (> 1.5 pt)")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 1.0, "Stranded \(listBottom(scroll) - scroll.contentOffset.y) pt short of bottom")
  }

  /// While the reader's finger or deceleration owns the list (`isUserScrolling`),
  /// rows growing, shrinking, or reloading above the reading anchor hold the
  /// reading row's on-screen position within `1.5 pt` per frame (`f3-scroll / d`).
  @Test func rowResizingAboveWhileUserScrollsHoldsReadingAnchorWithinOnePointFivePt() async throws {
    let tallParagraph = (1...3).map {
      "Line \($0): markdown response with code and tables that wraps across multiple lines."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let (controller, baseConfig, list, window) = try makeTranscriptListHarness(
      id: "f3-scroll-d",
      count: 30,
      reduceMotion: false
    )
    defer { window.isHidden = true }

    var items: [OpenCodeTranscriptItem] = (0..<30).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index): \(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    var config = baseConfig
    config.hasEarlierItems = false
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()

    func screenY(of entryID: String, in config: TranscriptListViewController.Configuration) throws -> CGFloat {
      let itemIndex = try #require(config.entries.firstIndex { $0.id == entryID })
      let indexPath = IndexPath(item: itemIndex + (config.hasEarlierItems ? 1 : 0), section: 0)
      let frame = try #require(list.layoutAttributesForItem(at: indexPath)?.frame)
      return frame.minY - list.contentOffset.y
    }

    // Phase 1 (`d`): Start dragging near the bottom while still `.following`, and shrink/grow rows above the reading anchor.
    controller.scrollViewWillBeginDragging(list)
    list.setContentOffset(CGPoint(x: 0, y: listBottom(list) - 40), animated: false)
    list.layoutIfNeeded()

    let visibleTopFollowing = list.contentOffset.y + list.adjustedContentInset.top
    let followingAnchorIndex = try #require(
      list.indexPathsForVisibleItems.sorted().first { indexPath in
        guard indexPath.item < config.entries.count,
              !config.entries[indexPath.item].itemIDs.isEmpty,
              let frame = list.layoutAttributesForItem(at: indexPath)?.frame else { return false }
        return frame.minY >= visibleTopFollowing
      }
    )
    let followingAnchorEntry = config.entries[followingAnchorIndex.item]
    let followingAnchorID = followingAnchorEntry.id
    let followingAnchorItemID = try #require(followingAnchorEntry.itemIDs.first)
    var expectedY = try screenY(of: followingAnchorID, in: config)
    var maxStep: CGFloat = 0

    // Rewrite 4 rows above `followingAnchorItemID` to short single-line rows (shrinking > 500 pt above while `isUserScrolling`).
    let followingItemIndex = try #require(items.firstIndex { $0.id == followingAnchorItemID })
    for idx in max(0, followingItemIndex - 6)..<max(0, followingItemIndex - 2) {
      items[idx] = idx.isMultiple(of: 2)
        ? .userText(id: "m\(idx)", text: "Short \(idx)")
        : .assistantMarkdown(id: "m\(idx)", blocks: OpenCodeMarkdownBlock.blocks(from: "Short reply \(idx)"))
    }
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    let afterShrinkY = try screenY(of: followingAnchorID, in: config)
    maxStep = max(maxStep, abs(afterShrinkY - expectedY))
    expectedY = afterShrinkY

    // Phase 2 (`f3-scroll`): Drag into `.browsing` mid-transcript and keep `isUserScrolling == true` while rows above expand/shrink.
    let browsingAnchorID = try #require(TranscriptEntry.entryID(containing: "m16", in: config.entries))
    let midEntryIndex = try #require(config.entries.firstIndex { $0.id == browsingAnchorID })
    let midIndex = IndexPath(item: midEntryIndex, section: 0)
    list.scrollToItem(at: midIndex, at: .top, animated: false)
    list.layoutIfNeeded()
    let midFrame = try #require(list.layoutAttributesForItem(at: midIndex)?.frame)
    list.setContentOffset(CGPoint(x: 0, y: midFrame.minY - list.adjustedContentInset.top - 24), animated: false)
    list.layoutIfNeeded()

    expectedY = try screenY(of: browsingAnchorID, in: config)

    for step in 0..<6 {
      // User drags 6 pt up on this frame.
      list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y - 6), animated: false)
      list.layoutIfNeeded()
      expectedY = try screenY(of: browsingAnchorID, in: config)

      // A row above (`m15` or `m13`) grows or shrinks by hundreds of points while `isUserScrolling` remains true.
      let targetIdx = step.isMultiple(of: 2) ? 15 : 13
      let repeated = String(repeating: tallParagraph + "\n", count: (step % 3) + 1)
      items[targetIdx] = .assistantMarkdown(
        id: "m\(targetIdx)",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Resized step \(step)\n\(repeated)")
      )
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()

      let actualY = try screenY(of: browsingAnchorID, in: config)
      maxStep = max(maxStep, abs(actualY - expectedY))
      expectedY = actualY
    }

    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    #expect(maxStep <= 1.5, "Reading anchor jumped by \(maxStep) pt (> 1.5 pt) while user was scrolling")
  }

  /// Sending a message while browsing in the evicted prefix (`m0..<m60` trimmed to
  /// `m60..<m81` in the same update as `sendGeneration += 1`) keeps the top of the
  /// surviving window laid out and starts `JumpGlide` instead of teleporting in 1 frame
  /// or flashing an uncovered screen (`g-evicted`).
  @Test func sendingWhileVisibleRowsAreInEvictedPrefixGlidesToBottomWithoutTeleportOrBlankFrame() async throws {
    let allItems: [OpenCodeTranscriptItem] = (0..<80).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\nLine 1\nLine 2\nLine 3\nLine 4"))
    }
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let clock = TestMotionClock()
    let (controller, configuration, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "g-evicted", count: 80, reduceMotion: false)
    }
    defer { window.isHidden = true }

    var config80 = configuration
    config80.entries = TranscriptEntry.build(from: allItems)
    config80.hasEarlierItems = false
    controller.update(configuration: config80, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    controller.view.layoutIfNeeded()

    // Scroll up into `m20` (inside `m0..<m60`, which will be evicted when `browsingWindowStartID` clears on send).
    let m20Frame = try #require(scroll.layoutAttributesForItem(at: IndexPath(item: 20, section: 0))?.frame)
    controller.scrollViewWillBeginDragging(scroll)
    scroll.setContentOffset(CGPoint(x: 0, y: m20Frame.minY), animated: false)
    let dragging = DraggingScrollView(frame: scroll.bounds)
    dragging.contentOffset = scroll.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }

    // Send a new message (`sendGeneration += 1`) while trimming the window to the last 20 items + the sent message.
    clock.schedulesDisplayLink = false
    clock.now = CACurrentMediaTime()
    let sentItems = Array(allItems.suffix(20)) + [.userText(id: "m80", text: "New prompt sent while browsing")]
    var sentConfig = config80
    sentConfig.entries = TranscriptEntry.build(from: sentItems)
    sentConfig.hasEarlierItems = true
    sentConfig.sentItemID = "m80"
    sentConfig.sendGeneration += 1
    controller.update(configuration: sentConfig, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)

    // Frame 0 must not have teleported straight to `listBottom(scroll)` (`JumpGlide` must be in flight) and must have visible cells.
    #expect(!scroll.visibleCells.isEmpty, "Expected visible cells on Frame 0 after evicted-prefix send")
    let distanceOnFrame0 = listBottom(scroll) - scroll.contentOffset.y
    #expect(distanceOnFrame0 > 50, "Expected JumpGlide to start above bottom, not teleport in 1 frame (distanceFromEnd = \(distanceOnFrame0))")

    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    var blankFrames = 0
    for _ in 0..<60 {
      _ = frames.stepFrame()
      if scroll.visibleCells.isEmpty { blankFrames += 1 }
      if abs(scroll.contentOffset.y - listBottom(scroll)) < 0.5 { break }
    }

    #expect(blankFrames == 0, "Expected 0 blank frames during evicted-prefix send glide")
    #expect(frames.movingFrames >= 4, "Expected multi-frame JumpGlide, got \(frames.movingFrames) moving frames")
    #expect(frames.largestStepBack <= 1.5, "Per-frame step back was \(frames.largestStepBack) pt (> 1.5 pt)")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 1.0, "Stranded \(listBottom(scroll) - scroll.contentOffset.y) pt short of bottom")
  }

  /// Prepending an earlier history page while upward deceleration is in flight
  /// (`isUserScrolling == true`) compensates each prepended cell's self-sizing
  /// so the reading row tracks the user's scroll delta within `1.5 pt` per frame (`f2-scroll`).
  @Test func prependingEarlierHistoryDuringDecelerationHoldsAnchorWithinOnePointFivePt() async throws {
    let tallParagraph = (1...5).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let (controller, baseConfig, list, window) = try makeTranscriptListHarness(
      id: "f2-scroll",
      count: 20,
      reduceMotion: false
    )
    defer { window.isHidden = true }

    let initialItems: [OpenCodeTranscriptItem] = (0..<20).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    var config = baseConfig
    config.hasEarlierItems = true
    config.entries = TranscriptEntry.build(from: initialItems)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()

    func screenY(of entryID: String, in config: TranscriptListViewController.Configuration) throws -> CGFloat {
      let itemIndex = try #require(config.entries.firstIndex { $0.id == entryID })
      let indexPath = IndexPath(item: itemIndex + (config.hasEarlierItems ? 1 : 0), section: 0)
      let frame = try #require(list.layoutAttributesForItem(at: indexPath)?.frame)
      return frame.minY - list.contentOffset.y
    }

    // Scroll up to the first item (`m0`) and keep `isUserScrolling == true` (upward deceleration in flight)
    // so prepended cells immediately above `m0` enter the viewport, mount, and self-size during deceleration.
    let anchorEntryID = try #require(TranscriptEntry.entryID(containing: "m0", in: config.entries))
    let m0EntryIdx = try #require(config.entries.firstIndex { $0.id == anchorEntryID })
    let m0IndexPath = IndexPath(item: m0EntryIdx + 1, section: 0)
    controller.scrollViewWillBeginDragging(list)
    list.scrollToItem(at: m0IndexPath, at: .top, animated: false)
    list.layoutIfNeeded()
    let m0Frame = try #require(list.layoutAttributesForItem(at: m0IndexPath)?.frame)
    list.setContentOffset(CGPoint(x: 0, y: m0Frame.minY - list.adjustedContentInset.top), animated: false)
    list.layoutIfNeeded()
    controller.scrollViewDidEndDragging(list, willDecelerate: true)

    var previousScreenY = try screenY(of: anchorEntryID, in: config)
    var maxUncompensatedStep: CGFloat = 0

    // Prepend 15 tall items (`page0..<page15`) while `isUserScrolling` is still true.
    let olderPage: [OpenCodeTranscriptItem] = (0..<15).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "page\(index)", text: "Paged prompt \(index)\n\(tallParagraph)\n\(tallParagraph)")
        : .assistantMarkdown(id: "page\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Paged reply \(index)\n\(tallParagraph)\n\(tallParagraph)"))
    }
    config.entries = TranscriptEntry.build(from: olderPage + initialItems)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let afterPrependY = try screenY(of: anchorEntryID, in: config)
    maxUncompensatedStep = max(maxUncompensatedStep, abs(afterPrependY - previousScreenY))
    previousScreenY = afterPrependY

    // Continue decelerating upward 18 pt per frame across 18 frames as prepended rows enter the viewport and self-size.
    var selfSizedPrependedRows = 0
    for _ in 0..<18 {
      let stepUp: CGFloat = 18
      list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y - stepUp), animated: false)
      controller.view.layoutIfNeeded()

      for pageID in ["page14", "page13"] {
        if let entryID = TranscriptEntry.entryID(containing: pageID, in: config.entries),
           let entryIdx = config.entries.firstIndex(where: { $0.id == entryID }),
           let frame = list.layoutAttributesForItem(at: IndexPath(item: entryIdx + 1, section: 0))?.frame,
           frame.height > 100 {
          selfSizedPrependedRows = max(selfSizedPrependedRows, pageID == "page13" ? 2 : 1)
        }
      }

      let currentScreenY = try screenY(of: anchorEntryID, in: config)
      let expectedScreenY = previousScreenY + stepUp
      maxUncompensatedStep = max(maxUncompensatedStep, abs(currentScreenY - expectedScreenY))
      previousScreenY = currentScreenY
    }

    controller.scrollViewDidEndDecelerating(list)
    #expect(selfSizedPrependedRows >= 1, "Expected prepended cells above m0 to mount and self-size during deceleration")
    #expect(maxUncompensatedStep <= 1.5, "Uncompensated self-sizing step during deceleration prepend was \(maxUncompensatedStep) pt (> 1.5 pt)")
  }

  /// When a tall row starts above the header (`minY < visibleTop`) and hangs more
  /// than `120 pt` (e.g. `220 pt`) into the top of the viewport while another row
  /// starts on screen below it, growing the peeking row expands it upward and holds
  /// the visible row below within `1.5 pt` (`f3-peek`).
  @Test func tallRowPeekingMoreThan120PtUnderHeaderGrowsUpwardWithoutMovingVisibleRowsBelow() async throws {
    let tallParagraph = (1...6).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "f3-peek", count: 24, reduceMotion: false)
    }
    defer { window.isHidden = true }

    var items: [OpenCodeTranscriptItem] = (0..<24).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)\n\(tallParagraph)"))
    }
    var config = baseConfig
    config.hasEarlierItems = false
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()

    // Position `m5` so its `minY` is above `visibleTop` and `220 pt` (`> 120 pt`) of its bottom hangs into the viewport.
    let peekEntryID = try #require(TranscriptEntry.entryID(containing: "m5", in: config.entries))
    let peekEntryIdx = try #require(config.entries.firstIndex { $0.id == peekEntryID })
    let peekIndexPath = IndexPath(item: peekEntryIdx, section: 0)
    controller.scrollViewWillBeginDragging(list)
    list.scrollToItem(at: peekIndexPath, at: .top, animated: false)
    list.layoutIfNeeded()
    let peekFrame = try #require(list.layoutAttributesForItem(at: peekIndexPath)?.frame)
    let visibleTopTarget = peekFrame.maxY - 220
    list.setContentOffset(CGPoint(x: 0, y: visibleTopTarget - list.adjustedContentInset.top), animated: false)
    list.layoutIfNeeded()
    let finalPeekFrame = try #require(list.layoutAttributesForItem(at: peekIndexPath)?.frame)
    list.setContentOffset(CGPoint(x: 0, y: finalPeekFrame.maxY - 220 - list.adjustedContentInset.top), animated: false)
    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    list.layoutIfNeeded()

    let visibleTop = list.contentOffset.y + list.adjustedContentInset.top
    let settledPeekFrame = try #require(list.layoutAttributesForItem(at: peekIndexPath)?.frame)
    #expect(settledPeekFrame.minY < visibleTop - 10)
    #expect(settledPeekFrame.maxY - visibleTop > 150, "Expected > 120 pt of peeking row below visibleTop, got \(settledPeekFrame.maxY - visibleTop)")

    let belowEntryID = try #require(TranscriptEntry.entryID(containing: "m6", in: config.entries))
    let belowEntryIdx = try #require(config.entries.firstIndex { $0.id == belowEntryID })
    let belowIndexPath = IndexPath(item: belowEntryIdx, section: 0)
    let belowFrameBefore = try #require(list.layoutAttributesForItem(at: belowIndexPath)?.frame)
    let belowScreenYBefore = belowFrameBefore.minY - list.contentOffset.y

    // Grow `m5` (the row peeking > 120 pt under the header) by ~300 pt across 4 steps and step motion frames.
    var maxStep: CGFloat = 0
    var previousY = belowScreenYBefore
    for step in 1...4 {
      let extra = String(repeating: tallParagraph + "\n", count: step + 2)
      items[5] = .assistantMarkdown(id: "m5", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply 5 grown \(step)\n\(extra)"))
      config.entries = TranscriptEntry.build(from: items)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
      list.layoutIfNeeded()

      let yAfterApply = try #require(list.layoutAttributesForItem(at: belowIndexPath)?.frame).minY - list.contentOffset.y
      maxStep = max(maxStep, abs(yAfterApply - previousY))
      previousY = yAfterApply

      for _ in 0..<4 {
        let now = clock.now
        let next = now + (1.0 / 60.0)
        clock.now = next
        _ = controller.stepMotionFrame(timestamp: now, targetTimestamp: next)
        let yAfterFrame = try #require(list.layoutAttributesForItem(at: belowIndexPath)?.frame).minY - list.contentOffset.y
        maxStep = max(maxStep, abs(yAfterFrame - previousY))
        previousY = yAfterFrame
      }
    }

    #expect(maxStep <= 1.5, "Visible row below header-peeking row jumped by \(maxStep) pt (> 1.5 pt)")
    #expect(abs(previousY - belowScreenYBefore) <= 1.5, "Cumulative drift of row below header-peeking row was \(abs(previousY - belowScreenYBefore)) pt")
  }

  /// (c1) Opening a short cached session (`items.count < initialFetchLimit`) does not
  /// toggle `hasEarlierItems` `true -> false` when `.refreshRequested(.open)` starts,
  /// and (c2) finishing a pre-warmed loading session (`isLoading: true -> false`) with
  /// new tail messages lands cleanly at the new bottom without stranding at the cached tail (`c`).
  @Test func openingShortCachedSessionAndFinishingPrewarmedLoadingRefreshStayAlignedWithinOnePointFivePt() async throws {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let shortSession = OpenCodeSession(id: "ses_c1", title: "Short", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let shortCached: [OpenCodeTranscriptItem] = [
      .userText(id: "u0", text: "Upload this file"),
      .assistantMarkdown(id: "a0", blocks: OpenCodeMarkdownBlock.blocks(from: "Uploaded cleanly.")),
    ]
    var shortState = SessionFeature.State(server: server, session: shortSession, cachedItems: shortCached)
    #expect(!shortState.hasEarlierItems, "Short cached session (< 20 items) must not claim earlier items on frame 0 before refresh")
    shortState.refresh = .init(id: 1, reason: .open)
    #expect(!shortState.hasEarlierItems, "Starting .open refresh must not toggle hasEarlierItems on a short cached session")

    // (c2) Pre-warmed Catch Up / loading session (`isLoading: true`) with 20 cached rows receives 3 new messages when `isLoading` becomes `false`.
    let tallParagraph = (1...5).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "c2-catchup", count: 20, reduceMotion: false)
    }
    defer { window.isHidden = true }

    let cachedItems: [OpenCodeTranscriptItem] = (0..<20).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    var loadingConfig = baseConfig
    loadingConfig.hasEarlierItems = false
    loadingConfig.isLoading = true
    loadingConfig.entries = TranscriptEntry.build(from: cachedItems)
    controller.update(configuration: loadingConfig, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    #expect(abs(list.contentOffset.y - listBottom(list)) <= 1.0)

    let refreshedItems = cachedItems + [
      .userText(id: "m20", text: "New prompt 20\n\(tallParagraph)"),
      .assistantMarkdown(id: "m21", blocks: OpenCodeMarkdownBlock.blocks(from: "New reply 21\n\(tallParagraph)\n\(tallParagraph)")),
      .assistantMarkdown(id: "m22", blocks: OpenCodeMarkdownBlock.blocks(from: "New reply 22\n\(tallParagraph)\n\(tallParagraph)")),
    ]
    var loadedConfig = loadingConfig
    loadedConfig.isLoading = false
    loadedConfig.entries = TranscriptEntry.build(from: refreshedItems)
    controller.update(configuration: loadedConfig, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    let frames = MotionFrameSampler(controller, list, clock: clock)
    for _ in 0..<15 {
      _ = frames.stepFrame()
    }
    #expect(frames.largestStepBack <= 1.5, "Per-frame step back after loading refresh was \(frames.largestStepBack) pt (> 1.5 pt)")
    #expect(abs(list.contentOffset.y - listBottom(list)) <= 1.5, "Stranded \(listBottom(list) - list.contentOffset.y) pt above new bottom after loading refresh")
  }

  /// A live SSE row arriving mid-`JumpGlide` and continuing to grow via `RowGrowth`
  /// after `JumpGlide` finishes rides smoothly to the new bottom without stalling
  /// `contentOffset.y` or stepping backward more than `1.5 pt` (`b`).
  @Test func liveArrivalGrowingDuringAndAfterJumpGlideNeverStallsFollowVelocity() async throws {
    let tallParagraph = (1...5).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let clock = TestMotionClock()
    let (controller, baseConfig, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "b-jump-growth", count: 60, reduceMotion: false)
    }
    defer { window.isHidden = true }

    var items: [OpenCodeTranscriptItem] = (0..<60).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    var config = baseConfig
    config.hasEarlierItems = false
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    scroll.layoutIfNeeded()

    // Wait past `arrivalsGlideAfter` so live arrivals use `RowGrowth`.
    try await Task.sleep(for: .milliseconds(350))

    // Scroll far up to `m4`, then tap ↓ (`jumpRequest: 1`) to start `JumpGlide`.
    let m4Frame = try #require(scroll.layoutAttributesForItem(at: IndexPath(item: 4, section: 0))?.frame)
    controller.scrollViewWillBeginDragging(scroll)
    scroll.setContentOffset(CGPoint(x: 0, y: m4Frame.minY), animated: false)
    let dragging = DraggingScrollView(frame: scroll.bounds)
    dragging.contentOffset = scroll.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }

    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 1)
    let frames = MotionFrameSampler(controller, scroll, clock: clock)

    // Step 3 frames into `JumpGlide`, then append a tall live SSE reply (`m60`) and grow it again on frame 10.
    for _ in 0..<3 { _ = frames.stepFrame() }
    items.append(.assistantMarkdown(id: "m60", blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply\n\(tallParagraph)")))
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 1)

    for _ in 0..<7 { _ = frames.stepFrame() }
    items[60] = .assistantMarkdown(id: "m60", blocks: OpenCodeMarkdownBlock.blocks(from: "Streaming reply\n\(tallParagraph)\n\(tallParagraph)"))
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 1)

    for _ in 0..<60 {
      if !frames.stepFrame(), abs(scroll.contentOffset.y - listBottom(scroll)) < 0.5 { break }
    }

    #expect(frames.largestStepBack <= 1.5, "Per-frame step back during/after jump + row growth was \(frames.largestStepBack) pt (> 1.5 pt)")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 1.0, "Stranded \(listBottom(scroll) - scroll.contentOffset.y) pt short of bottom")
  }

  /// Landing on the `New` divider (`landOnNewMessages` / `finishReveal`) when new
  /// messages exceed the viewport height captures `prependLayoutAnchor` immediately,
  /// holding the first unread message row stationary within `1.5 pt` when rows above
  /// the divider self-size or expand (`a`).
  @Test func landingOnNewMessagesDividerCapturesBrowsingLayoutAnchorAndHoldsWithinOnePointFivePt() async throws {
    let tallParagraph = (1...6).map {
      "Line \($0): detailed markdown response with code and tables that wraps across multiple lines so its measured cell height far exceeds the 44 pt compositional layout estimate."
    }.joined(separator: "\n")
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    let (controller, baseConfig, list, window) = try makeTranscriptListHarness(
      id: "a-new-divider",
      count: 10,
      reduceMotion: true
    )
    defer { window.isHidden = true }

    var baseItems: [OpenCodeTranscriptItem] = (0..<10).map { index in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Prompt \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(tallParagraph)"))
    }
    var config = baseConfig
    config.hasEarlierItems = false
    config.entries = TranscriptEntry.build(from: baseItems)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()

    let arrived: [OpenCodeTranscriptItem] = (0..<6).map { index in
      .assistantMarkdown(
        id: "new\(index)",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Unread reply \(index)\n\(tallParagraph)\n\(tallParagraph)")
      )
    }
    var allItems = baseItems + arrived
    config.entries = TranscriptEntry.build(from: allItems)
    let mark = NewMessagesMark(itemID: arrived[0].id, lastItemID: arrived.last?.id, generation: 1)
    config.newMessages = NewMessagesPlacement.resolve(mark, items: allItems, entries: config.entries)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    list.layoutIfNeeded()

    #expect(controller.showsNewMessagesDividerRow)

    func unreadFirstScreenY(in config: TranscriptListViewController.Configuration) throws -> CGFloat {
      let unreadEntryID = try #require(TranscriptEntry.entryID(containing: "new0", in: config.entries))
      let entryIdx = try #require(config.entries.firstIndex { $0.id == unreadEntryID })
      // +1 for the `.newDivider` row inserted before `new0`.
      let indexPath = IndexPath(item: entryIdx + 1, section: 0)
      let frame = try #require(list.layoutAttributesForItem(at: indexPath)?.frame)
      return frame.minY - list.contentOffset.y
    }

    var previousY = try unreadFirstScreenY(in: config)
    var maxStep: CGFloat = 0

    // Expand off-screen rows above the `New` divider (`m1`, `m3`, `m5`) and verify the unread row stays anchored within 1.5 pt.
    for targetIdx in [1, 3, 5] {
      baseItems[targetIdx] = .assistantMarkdown(
        id: "m\(targetIdx)",
        blocks: OpenCodeMarkdownBlock.blocks(from: "Expanded above divider \(targetIdx)\n\(tallParagraph)\n\(tallParagraph)\n\(tallParagraph)")
      )
      allItems = baseItems + arrived
      config.entries = TranscriptEntry.build(from: allItems)
      config.newMessages = NewMessagesPlacement.resolve(mark, items: allItems, entries: config.entries)
      controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: true, jumpRequest: 0)
      controller.view.layoutIfNeeded()
      list.layoutIfNeeded()

      let currentY = try unreadFirstScreenY(in: config)
      maxStep = max(maxStep, abs(currentY - previousY))
      previousY = currentY
    }

    #expect(maxStep <= 1.5, "Unread anchor below New divider jumped by \(maxStep) pt (> 1.5 pt)")
  }
}
