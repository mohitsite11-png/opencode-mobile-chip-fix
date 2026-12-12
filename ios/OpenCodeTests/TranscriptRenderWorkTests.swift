import ComposableArchitecture
import CoreGraphics
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Counts the rendering work the transcript does, so it can't silently grow
/// back: SwiftUI measurements and layout passes while a row grows.
@Suite(.serialized)
@MainActor
struct TranscriptRenderWorkTests {
  /// A streamed reply's row eases to its new height over many frames between
  /// two flushes. Only the flush changes what the row shows, so SwiftUI
  /// measures it there (and once as the growth lands); every frame in
  /// between moves only the height the row is given and measures nothing.
  @Test func aGrowingRowMeasuresSwiftUIOncePerFlushNotEveryFrame() throws {
    let clock = TestMotionClock()
    clock.schedulesDisplayLink = false
    let (controller, configuration, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "growth-measure", count: 20, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    frames.waitUntilSettledOnBottom()
    clock.now += 1.0

    let base = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var next = configuration
    next.isRunning = true
    func flush(_ text: String) {
      next.entries = TranscriptEntry.build(
        from: base + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))]
      )
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    }
    var text = "The reply starts with a line of its own."
    flush(text)
    frames.waitUntilSettledOnBottom()

    let item = TranscriptListViewController.ItemID.message(controller.entryStableIDs["reply"] ?? "reply")
    let cell = try #require(controller.visibleCell(for: item) as? TranscriptHostingCell)
    let flushStart = cell.swiftUIMeasurementsForTesting
    text += " Then it carries on across a second line, a third, and a fourth, so the row has to grow by several lines before it settles."
    flush(text)
    #expect(controller.growths[item] != nil, "The flush grows the row in")
    let flushMeasurements = cell.swiftUIMeasurementsForTesting - flushStart

    // Six frames (100 ms) between flushes: the growth is still under way.
    // No row on screen measures SwiftUI (each used to, every frame).
    let onScreen = controller.collectionView.visibleCells.compactMap { $0 as? TranscriptHostingCell }
    func measurements() -> Int { onScreen.map(\.swiftUIMeasurementsForTesting).reduce(0, +) }
    let stepStart = measurements()
    for _ in 0..<6 { frames.stepFrame() }
    #expect(controller.growths[item] != nil, "Still growing")
    let stepMeasurements = measurements() - stepStart
    #expect(stepMeasurements == 0, "Frames between flushes measured SwiftUI \(stepMeasurements) times")
    #expect(flushMeasurements <= 3, "The flush measured its row \(flushMeasurements) times")

    // The growth lands on a fresh measurement of its row, once.
    let landStart = cell.swiftUIMeasurementsForTesting
    var steps = 0
    while controller.growths[item] != nil, steps < 120 {
      frames.stepFrame()
      steps += 1
    }
    #expect(controller.growths[item] == nil, "Landed")
    #expect(cell.swiftUIMeasurementsForTesting - landStart <= 1, "Landing measured \(cell.swiftUIMeasurementsForTesting - landStart) times over \(steps) frames")
    #expect(abs(cell.bounds.height - cell.systemLayoutSizeFitting(
      CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
    ).height) < 1, "The row settles at its content's height")
  }

  /// A reply streaming where the reader can't see it (`TranscriptCoverPauseTests`
  /// covers how each screen pauses the gate) moves nothing: the growth under
  /// way lands, the display link stops, and every later flush lands at once
  /// on the end. Uncovered, rows grow in again. Here rather than with the
  /// cover tests: it renders Markdown, which `aTailDeltaRedrawsOnlyTheGrowingBlock`
  /// counts, so it must not run while that test spins the run loop.
  @Test func aCoveredListLandsItsMotionAndStartsNone() throws {
    let clock = TestMotionClock()
    let (controller, configuration, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "covered-stream", count: 20, reduceMotion: false)
    }
    defer {
      clock.schedulesDisplayLink = false
      controller.motionLink?.invalidate()
      controller.motionLink = nil
      window.isHidden = true
    }
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    frames.waitUntilSettledOnBottom()
    clock.now += 1.0

    let base = (0..<20).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    var next = configuration
    next.isRunning = true
    var text = "The reply starts with a line of its own."
    func flush(_ more: String) {
      text += more
      next.entries = TranscriptEntry.build(
        from: base + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: text))]
      )
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    }
    func still(_ label: String) {
      #expect(controller.growths.isEmpty, "\(label): a row grows")
      #expect(controller.bottomSpring == nil, "\(label): the follower springs")
      #expect(controller.motionLink == nil, "\(label): the display link runs")
      #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1, "\(label): off the end")
    }
    flush("")
    frames.waitUntilSettledOnBottom()
    let item = TranscriptListViewController.ItemID.message(controller.entryStableIDs["reply"] ?? "reply")
    let line = " Then it carries on across another line or two, so the row has to grow before it settles."

    // A growth under way on screen, on a real display link.
    clock.schedulesDisplayLink = true
    flush(line)
    #expect(controller.growths[item] != nil, "On screen the flush grows the row in")
    #expect(controller.motionLink != nil)

    // Settings over the list: the growth lands, and ten flushes start nothing.
    controller.traitOverrides.isScreenCovered = true
    controller.updateTraitsIfNeeded()
    #expect(controller.timelineGate.isPaused)
    still("Covered")
    for index in 0..<10 {
      flush(line)
      still("Flush \(index) while covered")
    }

    // Uncovered, the next flush grows in again.
    controller.traitOverrides.remove(ScreenCoveredTrait.self)
    controller.updateTraitsIfNeeded()
    #expect(!controller.timelineGate.isPaused)
    flush(line)
    #expect(controller.growths[item] != nil, "Uncovered, the flush grows the row in")
    #expect(controller.motionLink != nil)

    // The app leaving lands it the same way.
    let scene = try #require(window.windowScene)
    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: scene))
    still("Backgrounded")
    flush(line)
    still("Flush while backgrounded")
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: scene))
    #expect(!controller.timelineGate.isPaused)
  }

  /// A tail delta changes only the reply's last block: the finished blocks
  /// above it skip their bodies (styling, link scans, `ArrivingText`).
  @Test func aTailDeltaRedrawsOnlyTheGrowingBlock() throws {
    // Through the list, so the row's real environment (quote handler, link
    // store, session links, reveal) is what's compared.
    let (controller, configuration, _, window) = try makeTranscriptListHarness(id: "tail-delta", count: 4)
    defer { window.isHidden = true }
    let base = (0..<4).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    let finished = "## Plan\n\nA **first** paragraph with `code` and a link to https://example.com.\n\n- One item\n- Two items\n\n"
    var next = configuration
    next.isRunning = true
    func stream(_ tail: String) {
      next.entries = TranscriptEntry.build(
        from: base + [.assistantMarkdown(id: "reply", blocks: OpenCodeMarkdownBlock.blocks(from: finished + tail, inlineCache: nil))]
      )
      controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
      for _ in 0..<4 {
        controller.view.layoutIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      }
    }
    stream("The tail starts")
    let blocks = OpenCodeMarkdownBlock.blocks(from: finished + "The tail starts", inlineCache: nil)
    let tail = try #require(blocks.last?.id)
    let before = MarkdownBlockView.bodiesForTesting
    for words in [" to grow", " to grow a word", " to grow a word at a time."] {
      stream("The tail starts" + words)
    }
    let after = MarkdownBlockView.bodiesForTesting
    for block in blocks.dropLast() {
      #expect(after[block.id, default: 0] == before[block.id, default: 0], "Finished block \(block.id) redrew")
    }
    #expect(after[tail, default: 0] > before[tail, default: 0], "The tail redraws")
  }

  /// Scrolling up, the reader asks for the earlier page 2.5 screens before
  /// the top, so it lands before they reach it; scrolling down or at rest,
  /// only within a screen of it.
  @Test func scrollingUpAsksForEarlierHistoryFurtherAhead() {
    func viewport(_ offset: CGFloat) -> TranscriptScrollBehavior.Viewport {
      .init(offsetY: offset, contentHeight: 4_000, visibleHeight: 500, trailingSpace: 0, canRequestEarlierHistory: true)
    }
    var up = TranscriptScrollBehavior()
    _ = up.handle(.userLeftBottom)
    #expect(!up.handle(.userScrolled(viewport(1_400))).contains(.requestEarlierHistory), "Nearly three screens down")
    #expect(up.handle(.userScrolled(viewport(1_000))).contains(.requestEarlierHistory), "Two screens down, moving up")

    var down = TranscriptScrollBehavior()
    _ = down.handle(.userLeftBottom)
    #expect(!down.handle(.userScrolled(viewport(900))).contains(.requestEarlierHistory))
    #expect(!down.handle(.userScrolled(viewport(1_000))).contains(.requestEarlierHistory), "Moving down")
    #expect(!down.handle(.userSettled(viewport(1_000), contentArrived: false)).contains(.requestEarlierHistory), "At rest")
    #expect(down.handle(.userScrolled(viewport(400))).contains(.requestEarlierHistory), "Within a screen")
  }

  /// A formula drawn in the text is typeset once: asking whether it typesets
  /// (building the selection's text) reads that render, at any size.
  @Test func aFormulaIsTypesetOnce() {
    let n = Int.random(in: 10_000...99_999)
    let valid = "x_{\(n)} + y^2", invalid = "\\notacommandzz{\(n)}"
    let before = MathRenderer.rendersForTesting
    #expect(MathRenderer.render(valid, fontSize: InlineMath.fontSize(pointSize: 17), display: false) != nil)
    let drawsInvalid = MathRenderer.render(invalid, fontSize: InlineMath.fontSize(pointSize: 17), display: false) != nil
    #expect(MathRenderer.typesets(valid, display: false))
    #expect(MathRenderer.typesets(invalid, display: false) == drawsInvalid)
    #expect(MathRenderer.rendersForTesting - before == 2, "Rendered \(MathRenderer.rendersForTesting - before) times")
  }

  /// Rows that changed while updates streamed are reloaded once things go
  /// idle, to refresh a surface the reconfigure may have left stale. Only
  /// rows near the screen have one: the rest get a fresh cell when they
  /// come back, showing their new content.
  @Test func anIdleRepaintReloadsOnlyRowsNearTheScreen() async throws {
    let count = 80
    let (controller, configuration, scroll, window) = try makeTranscriptListHarness(id: "repaint-near", count: count)
    defer { window.isHidden = true }
    var next = configuration
    next.entries = TranscriptEntry.build(
      from: (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0), edited") }
    )
    controller.update(configuration: next, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let deadline = Date().addingTimeInterval(3)
    while controller.repaintReloadsForTesting.isEmpty, Date() < deadline {
      try await Task.sleep(for: .milliseconds(50))
    }
    let reloaded = try #require(controller.repaintReloadsForTesting.last)
    let near = scroll.bounds.insetBy(dx: 0, dy: -scroll.bounds.height)
    #expect(!reloaded.isEmpty, "The rows on screen repaint")
    #expect(reloaded.count < count / 2, "Reloaded \(reloaded.count) of \(count) rows")
    #expect(reloaded.allSatisfy { controller.layoutFrame(for: $0)?.intersects(near) == true })

    // The first row, far above, is configured with its new text when it's
    // scrolled to.
    let stableID = controller.entryStableIDs["user-m0"] ?? "user-m0"
    #expect(!reloaded.contains(.message(stableID)))
    guard case let .entry(entry, _, _)? = controller.messageRowsByStableID[stableID],
          case let .userGroup(_, items, _) = entry, case let .userText(_, text, _)? = items.first else {
      Issue.record("No row for the first message")
      return
    }
    #expect(text == "Message 0, edited")
    let configured = controller.configurationsForTesting[stableID] ?? 0
    // The reader drags to the top, so the list stops following the end: an
    // offset set on its own is pinned back to the bottom by the next layout
    // whenever the repaint's apply left the end followed.
    controller.scrollViewWillBeginDragging(scroll)
    scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
    let dragging = DraggingScrollView(frame: scroll.bounds)
    dragging.contentOffset = scroll.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    controller.view.layoutIfNeeded()
    #expect(controller.visibleCell(for: .message(stableID)) != nil)
    #expect((controller.configurationsForTesting[stableID] ?? 0) > configured, "A fresh cell shows the new text")
  }
}
