import ComposableArchitecture
import Testing
import UIKit
@testable import OpenCode

/// A promoted steering row's morph (`TranscriptListViewController.installMorphs`)
/// lands cleanly however it's cut short: overtaken by the next promotion,
/// its cell reused for another row, or an update arriving mid-spring.
@MainActor
struct PromotionMorphTests {
  private static let morphTag = 0x6D6F7270

  private struct Harness {
    let controller: TranscriptListViewController
    let base: TranscriptListViewController.Configuration
    let list: UICollectionView
    let window: UIWindow
    let history: [OpenCodeTranscriptItem]
  }

  private func steering(_ id: String) -> OpenCodeQueuedInput {
    OpenCodeQueuedInput(input: OpenCodePendingInput(id: id, text: "Steering \(id)", delivery: .steer))
  }

  private func harness(historyCount: Int = 4) throws -> Harness {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "ses_morph", title: "Morph", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let history = (0..<historyCount).flatMap { index -> [OpenCodeTranscriptItem] in
      [
        .userText(id: "u\(index)", text: "Question \(index)"),
        .assistantMarkdown(id: "r\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer \(index), a line or two long.")),
      ]
    }
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: history)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    let base = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: history),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: true, hasPendingRequests: false, isDraft: false,
      queuedInputs: [steering("msg_a"), steering("msg_b"), steering("msg_c")], sentItemID: nil, sendGeneration: 0
    )
    let controller = TranscriptListViewController(
      store: store, configuration: base, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    _ = controller.view.snapshotView(afterScreenUpdates: true)
    return Harness(controller: controller, base: base, list: try #require(controller.view as? UICollectionView), window: window, history: history)
  }

  /// The configuration with `delivered` taken past Working (in order) and
  /// the rest still waiting, plus `extra` items after them.
  private func promoted(
    _ delivered: [String], in h: Harness, extra: [OpenCodeTranscriptItem] = [], textOverride: [String: String] = [:]
  ) -> TranscriptListViewController.Configuration {
    var next = h.base
    let items = h.history + delivered.map { .userText(id: $0, text: textOverride[$0] ?? "Steering \($0)") } + extra
    next.entries = TranscriptEntry.build(from: items)
    next.queuedInputs = h.base.queuedInputs.filter { !delivered.contains($0.id) }
    return next
  }

  private func render(_ h: Harness) {
    h.controller.view.layoutIfNeeded()
    _ = h.controller.view.snapshotView(afterScreenUpdates: true)
  }

  private func wait(_ milliseconds: Int) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
  }

  /// A cell drawn at rest: no morph pieces, no offset or fade on its content,
  /// and none of the morph's springs still running on it.
  private func atRest(_ cell: UICollectionViewCell) -> Bool { restIssues(cell).isEmpty }

  private func restIssues(_ cell: UICollectionViewCell) -> [String] {
    let content = cell.contentView
    let keys = content.layer.animationKeys() ?? []
    var issues: [String] = []
    if cell.subviews.contains(where: { $0.tag == Self.morphTag }) { issues.append("morph subview") }
    if content.mask?.tag == Self.morphTag { issues.append("morph mask") }
    if content.transform != .identity { issues.append("transform \(content.transform.ty)") }
    if content.alpha != 1 { issues.append("alpha \(content.alpha)") }
    if keys.contains("transform") || keys.contains("opacity") { issues.append("animations \(keys)") }
    return issues
  }

  private func issues(_ h: Harness) -> String {
    h.list.visibleCells.map(restIssues).filter { !$0.isEmpty }.description
  }

  @Test func aPromotionOvertakingAMorphLandsItAtRest() async throws {
    let h = try harness()
    h.controller.update(configuration: promoted(["msg_a"], in: h), composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    render(h)
    let first = h.controller.morphingRowsForTesting
    #expect(!first.isEmpty, "The first promotion morphs its row")
    // The next one, mid-spring.
    await wait(60)
    h.controller.update(configuration: promoted(["msg_a", "msg_b"], in: h), composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    render(h)
    // Nothing the first promotion morphs lands early: the message it took
    // runs on (only its place in the run changed), and the one it gave the
    // label morphs again from where it's drawn.
    let second = h.controller.morphingRowsForTesting
    #expect(first.isSubset(of: second), "First \(first), now \(second)")
    let taken = try #require(second.first { $0.contains("msg_b") } ?? first.first { !$0.contains("msg_a") })
    // When the first promotion's animation ends, it lands only its own
    // morphs, never the second's on a cell the two share.
    let completions = h.controller.morphCompletionsForTesting
    for _ in 0..<200 where h.controller.morphCompletionsForTesting == completions { await wait(5) }
    #expect(h.controller.morphCompletionsForTesting == completions + 1, "The first promotion's animation ended first")
    #expect(h.controller.morphingRowsForTesting.contains(taken), "\(taken)'s second morph runs on: \(h.controller.morphingRowsForTesting)")
    await wait(800)
    render(h)
    #expect(h.controller.morphingRowsForTesting.isEmpty)
    #expect(h.list.visibleCells.allSatisfy(atRest), "Every row rests once the springs end: \(issues(h))")
  }

  @Test func aReusedCellShedsAnotherRowsMorph() async throws {
    let h = try harness(historyCount: 30)
    h.controller.update(configuration: promoted(["msg_a"], in: h), composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    render(h)
    #expect(!h.controller.morphingRowsForTesting.isEmpty)
    // The reader leaves the bottom (the status bar's scroll to top): the
    // morphing rows go off screen and their cells show other rows.
    let delegate = try #require(h.list.delegate)
    #expect(delegate.scrollViewShouldScrollToTop?(h.list) == true)
    h.list.setContentOffset(CGPoint(x: 0, y: -h.list.adjustedContentInset.top), animated: false)
    render(h)
    delegate.scrollViewDidScrollToTop?(h.list)
    render(h)
    let last = h.list.numberOfItems(inSection: 0) - 1
    // Cells now showing other rows are at rest. (UIKit keeps the moving
    // rows' cells, off screen, until their animations end.)
    let shown = h.list.visibleCells.filter { cell in
      h.list.indexPath(for: cell).map { $0.item < last - 4 } ?? false
    }
    #expect(!shown.isEmpty)
    #expect(shown.allSatisfy(atRest), "No reused cell keeps another row's morph: \(shown.map(restIssues))")
    // Once the springs end, back at the bottom, every row rests.
    await wait(800)
    h.list.setContentOffset(CGPoint(x: 0, y: h.list.contentSize.height - h.list.bounds.height + h.list.adjustedContentInset.bottom), animated: false)
    render(h)
    #expect(h.controller.morphingRowsForTesting.isEmpty)
    #expect(h.list.visibleCells.allSatisfy(atRest), "\(issues(h))")
  }

  @Test func anInsertMidPromotionKeepsTheWaitingMorph() async throws {
    let h = try harness()
    h.controller.update(configuration: promoted(["msg_a"], in: h), composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    render(h)
    let morphing = h.controller.morphingRowsForTesting
    #expect(!morphing.isEmpty)
    // The reply starts and the delivered message is read back, changed.
    await wait(40)
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "r_new", blocks: OpenCodeMarkdownBlock.blocks(from: "On it."))
    h.controller.update(configuration: promoted(["msg_a"], in: h, extra: [reply], textOverride: ["msg_a": "Steering msg_a, read back"]), composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    render(h)
    #expect(h.controller.morphingRowsForTesting == morphing, "The waiting row's morph runs on")
    let row = try #require(morphing.first { $0.contains("msg_a") } ?? morphing.first)
    #expect(h.controller.deferredRowsForTesting.contains(row), "Its change waits for the morph: \(h.controller.deferredRowsForTesting)")
    let configured = h.controller.configurationsForTesting[row] ?? 0
    await wait(800)
    render(h)
    #expect(h.controller.morphingRowsForTesting.isEmpty)
    #expect(h.controller.deferredRowsForTesting.isEmpty, "The waiting change applied once the morph landed")
    #expect((h.controller.configurationsForTesting[row] ?? 0) > configured, "The row was configured with its new text")
    #expect(h.list.visibleCells.allSatisfy(atRest), "\(issues(h))")
  }
}
