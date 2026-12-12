import SwiftUI
import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct TranscriptLayoutTests {
  @Test func keyboardLandingGlidesOverLateAttachmentHeight() throws {
    let clock = TestMotionClock()
    let (controller, _, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "keyboard-late-attachment", reduceMotion: false)
    }
    defer { window.isHidden = true }
    controller.stopBottomSpring()
    controller.hasLaidOutContent = true
    controller.moveOffset(to: controller.contentOffsetBounds.upperBound)
    let before = list.contentOffset.y
    // This height never joined the keyboard animation; landing must not snap.
    controller.targetComposerHeight = controller.composerHeight + 60
    controller.keyboardMove = KeyboardMove(
      from: controller.bottomObstruction, to: controller.bottomObstruction,
      curve: KeyboardCurve(probe: controller.keyboardProbe, duration: 0.25, curve: 0),
      generation: 1, landsOnArrival: true, writes: controller.bottomObstruction,
      shift: 0, shiftFrom: 0, follows: true
    )
    controller.landKeyboardMove(at: nil)
    #expect(abs(list.contentOffset.y - before) < 1)
    #expect(controller.bottomSpring != nil)
    let frames = MotionFrameSampler(controller, list, clock: clock)
    _ = frames.waitUntilSettledOnBottom()
    #expect(abs(list.contentOffset.y - controller.contentOffsetBounds.upperBound) < 1)
  }

  /// A layout callback delivered synchronously during an offset write must
  /// not issue another offset write. Bound the injected changes so a
  /// regression fails instead of exhausting the test runner's stack.
  @Test func layoutDuringScrollCommandDoesNotRecursivelyScroll() throws {
    let (controller, configuration, list, window) = try makeTranscriptListHarness(id: "layout", snapshot: false)
    defer { window.isHidden = true }
    list.contentOffset.y = -list.adjustedContentInset.top
    var depth = 0
    var maximumDepth = 0
    var changingViewport = false
    let observation = list.observe(\.contentOffset, options: [.old, .new]) { list, change in
      MainActor.assumeIsolated {
        guard !changingViewport, change.oldValue != change.newValue else { return }
        depth += 1
        defer { depth -= 1 }
        maximumDepth = max(maximumDepth, depth)
        guard depth < 20 else { return }
        // Model the hosting boundary changing the viewport during a layout
        // (for example a composer safe-area measurement settling).
        changingViewport = true
        list.bounds.size.height -= 1
        changingViewport = false
        (list.next as? UIViewController)?.viewDidLayoutSubviews()
      }
    }
    defer { observation.invalidate() }
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 1)
    #expect(maximumDepth > 0, "The probe must observe a real scroll command")
    #expect(maximumDepth == 1, "Layout recursively scrolled \(maximumDepth) levels deep")
  }

  @Test func reconfiguredTableSettlesAtFractionalOffsets() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    let layout = UICollectionViewCompositionalLayout.list(using: .init(appearance: .plain))
    let list = UICollectionView(frame: scene.screen.bounds, collectionViewLayout: layout)
    controller.view = list
    var count = 1
    let registration = UICollectionView.CellRegistration<TranscriptHostingCell, Int> { cell, _, _ in
      cell.layoutProbe.rowKind = "table"
      cell.contentConfiguration = UIHostingConfiguration {
        MarkdownTable(header: ["Agent", "Status", "Next action"], rows: (0..<count).map { i in
          [AttributedString("Agent \(i)"), AttributedString("A long wrapped status with several words that fills the capped column"), AttributedString("Continue")]
        })
        .padding(.horizontal, 20)
      }.margins(.all, 0)
    }
    let source = UICollectionViewDiffableDataSource<Int, Int>(collectionView: list) { list, path, id in
      list.dequeueConfiguredReusableCell(using: registration, for: path, item: id)
    }
    var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
    snapshot.appendSections([0])
    snapshot.appendItems([0])
    source.apply(snapshot, animatingDifferences: false, completion: nil)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for iteration in 0..<300 {
      count = 1 + iteration % 30
      var update = source.snapshot()
      if iteration % 17 == 0 { update.reloadItems([0]) } else { update.reconfigureItems([0]) }
      source.apply(update, animatingDifferences: false, completion: nil)
      list.layoutIfNeeded()
      list.contentOffset.y = CGFloat(iteration % 200) + 0.13
      try await Task.sleep(for: .milliseconds(5))
    }
    list.layoutIfNeeded()
    let height = list.contentSize.height
    let cell = try #require(list.cellForItem(at: IndexPath(item: 0, section: 0)) as? TranscriptHostingCell)
    try await Task.sleep(for: .milliseconds(500))
    #expect(list.contentSize.height == height)
    #expect(height.isFinite && height > 1000)
    #expect(cell.layoutProbe.maximumDepth < 4)
  }

  /// A row growing by a line (streamed text wrapping) fades in only what
  /// the growth brings: the soft edge never reaches above the height the
  /// row already showed, which dimmed the line above for a few frames.
  @Test func growthSoftEdgeNeverDimsWhatTheRowAlreadyShowed() throws {
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 28))
    cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: 45) }.margins(.all, 0)
    var shown: CGFloat = 28
    cell.fittedHeight = { measured, _ in min(measured, shown) }
    func grow(to height: CGFloat) -> CAGradientLayer? {
      shown = height
      let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
      attributes.frame = CGRect(x: 0, y: 0, width: 400, height: height)
      cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      return cell.contentView.layer.mask as? CAGradientLayer
    }
    // The growth starts where the row stood: nothing new yet, a hard edge.
    #expect(grow(to: 28) == nil)
    for height: CGFloat in [30, 34, 38, 42] {
      let mask = try #require(grow(to: height))
      let opaque = CGFloat(truncating: try #require(mask.locations?[1])) * height
      #expect(opaque >= 28 - 0.01, "the line already shown keeps full strength at \(height) pt")
    }
    // Grown to its full height: no mask.
    #expect(grow(to: 45) == nil)
  }

  /// On screen, a new line arriving mid-growth never widens the soft edge
  /// faster than the row grows, and a growth that lands with its edge still
  /// soft eases it away rather than dropping it in one frame.
  @Test func growthSoftEdgeWidensWithTheRowAndEasesAway() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    window.isHidden = false
    defer { window.isHidden = true }
    let cell = TranscriptHostingCell(frame: CGRect(x: 0, y: 0, width: 400, height: 28))
    window.addSubview(cell)
    func content(_ height: CGFloat) {
      cell.contentConfiguration = UIHostingConfiguration { Color.white.frame(height: height) }.margins(.all, 0)
    }
    content(34)
    var shown: CGFloat = 28
    cell.fittedHeight = { measured, _ in min(measured, shown) }
    func grow(to height: CGFloat) -> CGFloat {
      shown = height
      let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
      attributes.frame = CGRect(x: 0, y: 0, width: 400, height: height)
      cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      return cell.drawnGrowthFade
    }
    #expect(grow(to: 28) == 0)
    #expect(abs(grow(to: 31) - 3) < 0.01)
    // Nearly there, the edge narrows to what is left.
    #expect(abs(grow(to: 33) - 1) < 0.01)
    // A new line arrives: a point of growth widens the edge by a point, not
    // to everything since the growth began (which would dim what was shown).
    content(200)
    #expect(abs(grow(to: 34) - 2) < 0.01)
    // Landed (the row reached its content) with the edge still soft: it stays, easing away.
    cell.fittedHeight = { measured, _ in measured }
    let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
    attributes.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
    cell.frame = cell.preferredLayoutAttributesFitting(attributes).frame
    cell.layoutIfNeeded()
    let mask = try #require(cell.contentView.layer.mask as? CAGradientLayer)
    #expect(mask.animation(forKey: "transcript.growth.leave") != nil)
  }

  /// Motion suite (`height-snap msg_lab_reply_7-text-0 code +190 pt`): a
  /// browsing reader's on-screen row whose Markdown is revised grows to its
  /// new height instead of snapping, the reading row holding still; rows
  /// revised above it and below the screen just take their height.
  @Test func aBrowsingReadersRevisedRowGrowsWhileTheReadingRowHolds() async throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "browsing-revise", count: 1, reduceMotion: false)
    }
    defer { window.isHidden = true }
    let paragraph = (1...4).map { "Line \($0) of a reply long enough to wrap across the row more than once." }
      .joined(separator: "\n")
    func reply(_ index: Int, code: Bool = false) -> OpenCodeTranscriptItem {
      let extra = code ? "\n\n```swift\n" + (1...10).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n```" : ""
      return .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply \(index)\n\(paragraph)\(extra)"))
    }
    var items = (0..<30).flatMap { [OpenCodeTranscriptItem.userText(id: "u\($0)", text: "Prompt \($0)"), reply($0)] }
    func isReply(_ index: Int) -> Bool { items[index].id.hasPrefix("m") }
    func revised(_ index: Int) -> OpenCodeTranscriptItem { reply(Int(items[index].id.dropFirst())!, code: true) }
    var config = baseConfig
    config.entries = TranscriptEntry.build(from: items)
    let top = SessionHeaderStyle.Resolved.TranscriptTop()
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    _ = controller.view.snapshotView(afterScreenUpdates: true)

    // Browse to the middle by hand.
    controller.scrollViewWillBeginDragging(list)
    list.scrollToItem(at: IndexPath(item: 12, section: 0), at: .top, animated: false)
    list.layoutIfNeeded()
    let dragging = DraggingListScrollView(frame: list.bounds)
    dragging.contentOffset = list.contentOffset
    controller.scrollViewDidScroll(dragging)
    controller.scrollViewDidEndDragging(list, willDecelerate: false)
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    list.layoutIfNeeded()
    #expect(controller.behavior.mode == .browsing)
    controller.arrivalsGlideAfter = 0
    controller.catchUpLandsUntil = 0

    let anchorID = try #require(controller.readingStableID())
    func screenY(_ id: String) throws -> CGFloat {
      try #require(controller.layoutFrame(for: .message(id))).minY - list.contentOffset.y
    }
    let anchorY = try screenY(anchorID)
    let anchorIndex = try #require(items.firstIndex { $0.id == anchorID })
    let visibleBottom = list.contentOffset.y + list.bounds.height - list.adjustedContentInset.bottom
    let below = try #require(items.indices.first { index in
      guard index > anchorIndex, isReply(index), let frame = controller.layoutFrame(for: .message(items[index].id)) else { return false }
      return frame.minY < visibleBottom - 40
    })
    let above = try #require((0..<anchorIndex).last(where: isReply))
    let offScreen = try #require(items.indices.last)
    let belowItem = TranscriptListViewController.ItemID.message(items[below].id)
    let heightBefore = try #require(controller.layoutFrame(for: belowItem)).height

    for index in [above, below, offScreen] { items[index] = revised(index) }
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: top, reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()

    #expect(abs(try screenY(anchorID) - anchorY) <= 1, "the reading row holds")
    #expect(controller.growths[belowItem] != nil, "the on-screen row grows")
    #expect(controller.growths[.message(items[above].id)] == nil, "a row above lands")
    #expect(controller.growths[.message(items[offScreen].id)] == nil, "a row below the screen lands")
    var height = try #require(controller.layoutFrame(for: belowItem)).height
    #expect(height - heightBefore < 10, "no snap on the revision's frame")

    let frames = MotionFrameSampler(controller, list, clock: clock)
    var largestStep: CGFloat = 0
    for _ in 0..<90 where controller.growths[belowItem] != nil {
      frames.stepFrame()
      let next = try #require(controller.layoutFrame(for: belowItem)).height
      largestStep = max(largestStep, abs(next - height))
      height = next
      #expect(abs(try screenY(anchorID) - anchorY) <= 1, "the reading row holds while the row grows")
    }
    #expect(controller.growths[belowItem] == nil, "the growth finishes")
    #expect(height - heightBefore > 100, "the row reaches its new height")
    #expect(largestStep < 20, "grows over frames: \(largestStep) pt in one")
  }

  @Test func hairlineSnapsWithoutMovingItsMeasurement() {
    for scale: CGFloat in [2, 3] {
      for y in stride(from: CGFloat(-100), through: 100, by: 0.13) {
        let offset = HairlineRule.pixelOffset(y: y, scale: scale)
        #expect(abs(offset) <= 0.5 / scale + 0.000001)
        #expect(abs((y + offset) * scale - ((y + offset) * scale).rounded()) < 0.000001)
      }
    }
  }
}

struct JustifiedImageRowsTests {
  private let width: CGFloat = 402

  @Test func aLoneImageFillsTheWidthAtItsOwnShape() {
    let rows = JustifiedImageRows(aspects: [16.0 / 9], width: width)
    #expect(rows.frames.count == 1)
    #expect(abs(rows.frames[0].width - width) < 0.01)
    #expect(abs(rows.frames[0].height - width * 9 / 16) < 0.01)
  }

  @Test func aLoneTallScreenshotStopsAtTheCapWithoutCropping() {
    let aspect: CGFloat = 1179.0 / 2556
    let rows = JustifiedImageRows(aspects: [aspect], width: width)
    let frame = rows.frames[0]
    #expect(frame.height == JustifiedImageRows.singleMaxHeight)
    #expect(abs(frame.width / frame.height - aspect) < 0.001, "same shape, just smaller")
    #expect(frame.minX == 0)
  }

  @Test func everyImageKeepsItsShapeAndFullRowsFillTheWidth() {
    let aspects: [CGFloat] = [1, 1179.0 / 2556, 4.0 / 3, 4, 1, 0.75, 16.0 / 9]
    let rows = JustifiedImageRows(aspects: aspects, width: width)
    #expect(rows.frames.count == aspects.count, "nothing hidden")
    for (frame, aspect) in zip(rows.frames, aspects) {
      #expect(abs(frame.width / frame.height - aspect) < 0.001)
      #expect(frame.maxX <= width + 0.01)
    }
    // Rows: frames sharing a y. Each fills the width, unless capped.
    let byRow = Dictionary(grouping: rows.frames, by: { ($0.minY * 100).rounded() })
    for row in byRow.values {
      let right = row.map(\.maxX).max() ?? 0
      let height = row[0].height
      #expect(row.allSatisfy { abs($0.height - height) < 0.01 }, "a row shares one height")
      #expect(abs(right - width) < 0.01 || height >= width * 0.9 - 0.01)
    }
    #expect(abs(rows.height - ((rows.frames.map(\.maxY).max() ?? 0))) < 0.01)
  }

  @Test func aPanoramaTakesARowToItself() {
    // The four images one step read in the image test session.
    let rows = JustifiedImageRows(aspects: [4.0 / 3, 4, 1, 0.75], width: width)
    let panorama = rows.frames[1]
    #expect(abs(panorama.width - width) < 0.01)
    #expect(rows.frames[2].minY == rows.frames[3].minY, "icon and portrait share a row")
  }

  @Test func aMediaTileWithoutDimensionsTakesItsShapeOnceLoaded() {
    let hash = String(repeating: "a1", count: 32)
    let images = [
      OpenCodeImageAttachment(id: "inline"),
      OpenCodeImageAttachment(id: "sized", mediaHash: hash, pixelWidth: 400, pixelHeight: 300),
      OpenCodeImageAttachment(id: "unsized", mediaHash: hash),
    ]
    let decoded: [CGSize?] = [CGSize(width: 1179, height: 2556), nil, nil]
    let phone: CGFloat = 1179.0 / 2556
    let sized: CGFloat = 4.0 / 3
    let wide: CGFloat = 16.0 / 9
    let before = ToolImageMosaic.aspects(images, decoded: decoded, loaded: [:])
    #expect(before == [phone, sized, 1])
    let after = ToolImageMosaic.aspects(images, decoded: decoded, loaded: ["unsized": wide, "inline": 3])
    #expect(after == [phone, sized, wide])
  }

  @Test func aTilesNewShapeRevisesItsRowOnlyWhenTheLayoutChanges() {
    let size = CGSize(width: 1600, height: 900)
    let wide: CGFloat = 16.0 / 9
    // Loaded cold, laid out square: remember it and revise the row.
    let cold = ToolImageMosaic.change(for: size, known: nil, laidOutAt: 1)
    #expect(cold.record == wide)
    #expect(cold.revisesRow)
    // Shown warm at its shape: remember it for after a purge, nothing moves.
    let warm = ToolImageMosaic.change(for: size, known: nil, laidOutAt: wide)
    #expect(warm.record == wide)
    #expect(!warm.revisesRow)
    // Reloaded after a purge, laid out at the remembered shape: nothing at all.
    let reloaded = ToolImageMosaic.change(for: size, known: wide, laidOutAt: wide)
    #expect(reloaded.record == nil)
    #expect(!reloaded.revisesRow)
    // Reported again before the mosaic re-laid out: already known, nothing moves.
    let again = ToolImageMosaic.change(for: size, known: wide, laidOutAt: 1)
    #expect(again.record == nil)
    #expect(!again.revisesRow)
    #expect(ToolImageMosaic.change(for: .zero, known: nil, laidOutAt: 1).record == nil)
  }

  @Test func markdownImageAndMermaidDiagramReviseRowsOnAsyncHeightChanges() {
    // Cached Markdown images laid out on Frame 0 do not revise the row when `.task` runs.
    #expect(!MarkdownImage.revisesRow(hadImage: true, wasFailed: false, nextImage: true, nextFailed: false))
    // Cold placeholder (120 pt) -> loaded image or failed card (44 pt) revises the row.
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: false, nextImage: true, nextFailed: false))
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: false, nextImage: false, nextFailed: true))
    // Retrying from failed card -> loading placeholder revises the row.
    #expect(MarkdownImage.revisesRow(hadImage: false, wasFailed: true, nextImage: false, nextFailed: false))

    // Mermaid cards with synchronous JSC sizing do not revise when WKWebView confirms the same size.
    let preloaded = CGSize(width: 320, height: 180)
    #expect(!MermaidDiagramCard.revisesRow(laidOutSize: preloaded, renderedSize: preloaded))
    // Uncached placeholder or changed diagram dimensions revise the row.
    #expect(MermaidDiagramCard.revisesRow(laidOutSize: nil, renderedSize: preloaded))
    #expect(MermaidDiagramCard.revisesRow(laidOutSize: preloaded, renderedSize: CGSize(width: 320, height: 240)))
  }
}

private final class DraggingListScrollView: UIScrollView {
  override var isDragging: Bool { true }
}
