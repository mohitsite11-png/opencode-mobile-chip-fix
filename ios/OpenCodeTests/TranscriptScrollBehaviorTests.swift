import CoreGraphics
import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
func makeTranscriptListHarness(
  id: String = "test",
  count: Int = 60,
  reduceMotion: Bool = true,
  snapshot: Bool = true,
  jumpButton: @escaping (Bool) -> Void = { _ in }
) throws -> (
  controller: TranscriptListViewController,
  configuration: TranscriptListViewController.Configuration,
  list: UICollectionView,
  window: UIWindow
) {
  let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  let session = OpenCodeSession(id: id, title: id, projectID: "p", directory: "/p", updatedAt: .distantPast)
  let items = (0..<count).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
  let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: items)) {
    Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
  }
  let configuration = TranscriptListViewController.Configuration(
    sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
    hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
    isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
  )
  let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
  UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
  if let leaked = DockedKeyboard.frameInScreen, leaked.minY < scene.screen.coordinateSpace.bounds.height {
    let bounds = scene.screen.coordinateSpace.bounds
    let hidden = CGRect(x: 0, y: bounds.height, width: bounds.width, height: leaked.height)
    NotificationCenter.default.post(
      name: UIResponder.keyboardWillChangeFrameNotification,
      object: nil,
      userInfo: [
        UIResponder.keyboardFrameEndUserInfoKey: hidden,
        UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
        UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
      ]
    )
  }
  let controller = TranscriptListViewController(
    store: store, configuration: configuration, composerHeight: 80,
    scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: reduceMotion,
    setShowsJumpButton: jumpButton, dismissKeyboard: {}, onPreviewImage: { _ in }
  )
  let window = UIWindow(windowScene: scene)
  window.rootViewController = controller
  window.makeKeyAndVisible()
  controller.view.layoutIfNeeded()
  if snapshot { _ = controller.view.snapshotView(afterScreenUpdates: true) }
  return (controller, configuration, try #require(controller.view as? UICollectionView), window)
}

@MainActor
struct TranscriptJumpTests {
  private func makeHarness(
    id: String,
    count: Int,
    jumpButton: @escaping (Bool) -> Void = { _ in }
  ) throws -> (
    controller: TranscriptListViewController,
    configuration: TranscriptListViewController.Configuration,
    list: UICollectionView,
    window: UIWindow,
    clock: TestMotionClock
  ) {
    let clock = TestMotionClock()
    let (controller, configuration, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: id, count: count, reduceMotion: false, jumpButton: jumpButton)
    }
    return (controller, configuration, list, window, clock)
  }

  /// A far jump glides: it is not on the end at once, reaches the measured
  /// tail within the glide, and carries on through an interruption that
  /// sends no didEndScrollingAnimation.
  @Test func jumpReachesTheMeasuredTailWithinTheGlideAndSurvivesScrollCancellation() async throws {
    let count = 100
    let (controller, configuration, scroll, window, clock) = try makeHarness(id: "jump", count: count)
    defer { window.isHidden = true }
    scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
    controller.scrollViewDidScroll(DraggingScrollView())
    #expect(listBottom(scroll) - scroll.contentOffset.y > 1_000)
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 1)
    let tapped = frames.clock
    #expect(listBottom(scroll) - scroll.contentOffset.y > 1, "A jump glides; it doesn't land at once")
    // Layout/snapshot interruptions do not send didEndScrollingAnimation.
    frames.step(duration: 0.04)
    scroll.setContentOffset(scroll.contentOffset, animated: false)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    let landed = frames.waitUntilSettledOnBottom()
    #expect(landed - tapped < JumpGlideBudget.seconds, "Landed after \(landed - tapped) s")
    controller.view.setNeedsLayout()
    controller.view.layoutIfNeeded()
    _ = controller.view.snapshotView(afterScreenUpdates: true)
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1)
    #expect(scroll.indexPathsForVisibleItems.contains { $0.item == count - 1 })
  }

  /// Rows that arrived while the reader was at the top were never on
  /// screen. The jump sizes them before it sets out, so the end it heads
  /// for stays put on the way, it only moves down, and it lands on it.
  @Test(arguments: [JumpDistance.far, .near])
  func jumpOverRowsNeverShownKeepsItsEndAndOnlyMovesDown(_ distance: JumpDistance) async throws {
    let (controller, configuration, scroll, window, clock) = try makeHarness(
      id: "jump-unsized-\(distance)", count: 40
    )
    defer { window.isHidden = true }
    if distance == .far {
      scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
      controller.scrollViewDidScroll(DraggingScrollView())
    } else {
      // VoiceOver's scroll: a little way up, browsing.
      controller.isAssistiveScrolling = { true }
      scroll.contentOffset.y -= 300
      controller.isAssistiveScrolling = { false }
    }
    let paragraph = "A long message that wraps across several lines, so its row is far taller than the estimate the list lays it out with before it is shown."
    let appended = (0..<(distance == .far ? 40 : 2)).map {
      OpenCodeTranscriptItem.userText(id: "late\($0)", text: Array(repeating: paragraph, count: 3).joined(separator: " "))
    }
    var grown = configuration
    let base = (0..<40).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    grown.entries = TranscriptEntry.build(from: base + appended)
    controller.update(configuration: grown, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let start = scroll.contentOffset.y
    #expect(!scroll.indexPathsForVisibleItems.contains { $0.item == grown.entries.count - 1 }, "The tail was never on screen")
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    controller.update(configuration: grown, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 1)
    let tapped = frames.clock
    let end = listBottom(scroll)
    if distance == .near {
      #expect(abs(scroll.contentOffset.y - start) < 1, "A near jump glides from where the reader was")
    }
    let landed = frames.waitUntilSettledOnBottom()
    #expect(landed - tapped < JumpGlideBudget.seconds, "Landed after \(landed - tapped) s")
    #expect(abs(listBottom(scroll) - end) < 2, "The end moved from \(end) to \(listBottom(scroll)) on the way")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1)
    #expect(frames.largestStepBack < 0.5, "Stepped back \(frames.largestStepBack) pt")
    #expect(frames.movingFrames >= 5, "Glided over \(frames.movingFrames) frames")
    #expect(scroll.indexPathsForVisibleItems.contains { $0.item == grown.entries.count - 1 })
  }

  /// Rows leaving the end under a following reader mid-turn hold no space:
  /// the reader glides down onto the new end instead of a one-frame clamp.
  @Test func rowsLeavingTheEndMidTurnSettleAFollowingReaderOntoIt() async throws {
    let (controller, configuration, scroll, window, clock) = try makeHarness(id: "end-shrinks", count: 60)
    defer { window.isHidden = true }
    var running = configuration
    running.isRunning = true
    controller.update(configuration: running, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    _ = MotionFrameSampler(controller, scroll, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1, "Following at the end")
    let before = scroll.contentOffset.y
    // The obstruction: the composer, and any keyboard the host has docked
    // (the bottom inset includes it). Nothing more is held once it settles.
    let obstruction = scroll.contentInset.bottom
    let items = (0..<57).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    running.entries = TranscriptEntry.build(from: items)
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    controller.update(configuration: running, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    #expect(before - scroll.contentOffset.y < 30, "Not clamped in one frame")
    _ = frames.waitUntilSettledOnBottom()
    #expect(frames.largestStep < 30, "A frame moved \(frames.largestStep) pt")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1)
    #expect(abs(scroll.contentInset.bottom - obstruction) < 0.5, "No space is held below the end")
  }

  /// A composer shrinking under a browsing reader near the end leaves them
  /// past it: no space is held there, and they glide down onto the end and
  /// follow again, rather than UIKit clamping them in one frame.
  @Test func aComposerShrinkingUnderABrowsingReaderNearTheEndSettlesThemOntoIt() async throws {
    var shown: [Bool] = []
    let (controller, configuration, scroll, window, clock) = try makeHarness(
      id: "composer-shrink", count: 60, jumpButton: { shown.append($0) }
    )
    defer { window.isHidden = true }
    controller.update(configuration: configuration, composerHeight: 400, top: .init(), reduceMotion: false, jumpRequest: 0)
    try await Task.sleep(for: .milliseconds(800))
    _ = MotionFrameSampler(controller, scroll, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()
    // VoiceOver's scroll: a little way up, browsing.
    controller.isAssistiveScrolling = { true }
    scroll.contentOffset.y -= 150
    controller.isAssistiveScrolling = { false }
    #expect(shown.last == true)
    let before = scroll.contentOffset.y
    let insetBefore = scroll.contentInset.bottom
    let frames = MotionFrameSampler(controller, scroll, clock: clock)
    controller.update(configuration: configuration, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(abs(scroll.contentOffset.y - before) < 60, "Not clamped in one frame")
    #expect(scroll.contentInset.bottom < insetBefore - 300, "No space is held")
    _ = frames.waitUntilSettledOnBottom()
    #expect(frames.movingFrames >= 5, "Glided over \(frames.movingFrames) frames")
    #expect(frames.largestStep < 60, "A frame moved \(frames.largestStep) pt")
    #expect(frames.largestStepBack > 0, "Down onto the end")
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) < 1)
    #expect(shown.last == false, "At the end, following again")
  }
}

enum JumpDistance: String, CustomTestStringConvertible, Sendable {
  case far, near
  var testDescription: String { rawValue }
}

/// The glide (0.5 s, up to 0.2 s longer for an end that grows) and a margin.
private enum JumpGlideBudget {
  static let seconds: CFTimeInterval = 1.0
}

@MainActor
func listBottom(_ scroll: UIScrollView) -> CGFloat {
  max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
}

nonisolated final class TestMotionClock: @unchecked Sendable {
  var now: CFTimeInterval = CACurrentMediaTime()
  var schedulesDisplayLink = false

  var client: TranscriptMotionClock {
    TranscriptMotionClock(
      now: { self.now },
      schedulesDisplayLink: { self.schedulesDisplayLink }
    )
  }
}

/// Steps the list's motion frame by frame and records its offset after each frame.
@MainActor
final class MotionFrameSampler {
  private(set) var offsets: [(time: CFTimeInterval, offset: CGFloat, bottom: CGFloat)] = []
  private let controller: TranscriptListViewController
  private let scroll: UIScrollView
  private let clockSource: TestMotionClock
  private let dt: CFTimeInterval
  var clock: CFTimeInterval { clockSource.now }

  init(
    _ controller: TranscriptListViewController,
    _ scroll: UIScrollView,
    clock: TestMotionClock,
    dt: CFTimeInterval = 1.0 / 60.0
  ) {
    self.controller = controller
    self.scroll = scroll
    self.clockSource = clock
    self.dt = dt
    clock.schedulesDisplayLink = false
    clock.now = max(clock.now, CACurrentMediaTime())
    offsets.append((clock.now, scroll.contentOffset.y, listBottom(scroll)))
  }

  @discardableResult
  func stepFrame() -> Bool {
    let previous = clockSource.now
    let next = previous + dt
    clockSource.now = next
    let active = controller.stepMotionFrame(timestamp: previous, targetTimestamp: next)
    offsets.append((next, scroll.contentOffset.y, listBottom(scroll)))
    return active
  }

  func step(duration: CFTimeInterval) {
    let count = max(1, Int((duration / dt).rounded()))
    for _ in 0..<count {
      _ = stepFrame()
    }
  }

  private var steps: [CGFloat] { zip(offsets.dropFirst(), offsets).map { $0.offset - $1.offset } }
  var largestStepBack: CGFloat { steps.map { -$0 }.max() ?? 0 }
  var largestStep: CGFloat { steps.map(abs).max() ?? 0 }
  var movingFrames: Int { steps.filter { abs($0) > 0.01 }.count }

  /// When the list first rested on its bottom for good.
  @discardableResult
  func waitUntilSettledOnBottom(timeout: CFTimeInterval = 2) -> CFTimeInterval {
    let deadline = clock + timeout
    while clock < deadline {
      let active = stepFrame()
      guard !active, let last = offsets.last, abs(last.offset - last.bottom) < 1,
            clock - (offsets.last { abs($0.offset - last.offset) > 0.01 }?.time ?? 0) > 0.25
      else { continue }
      return offsets.last { abs($0.offset - $0.bottom) >= 1 }.map { record in
        offsets.first { $0.time > record.time }?.time ?? record.time
      } ?? offsets[0].time
    }
    Issue.record("Never settled on the bottom: \(scroll.contentOffset.y) of \(listBottom(scroll))")
    return .infinity
  }
}

/// The list's offset on every display frame.
@MainActor
final class FrameSampler: NSObject {
  private(set) var offsets: [(time: CFTimeInterval, offset: CGFloat, bottom: CGFloat)] = []
  private var link: CADisplayLink?
  private let scroll: UIScrollView

  init(_ scroll: UIScrollView) {
    self.scroll = scroll
    super.init()
    offsets.append((CACurrentMediaTime(), scroll.contentOffset.y, listBottom(scroll)))
    let link = CADisplayLink(target: self, selector: #selector(tick))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick() {
    offsets.append((CACurrentMediaTime(), scroll.contentOffset.y, listBottom(scroll)))
  }

  func stop() { link?.invalidate() }

  private var steps: [CGFloat] { zip(offsets.dropFirst(), offsets).map { $0.offset - $1.offset } }
  var largestStepBack: CGFloat { steps.map { -$0 }.max() ?? 0 }
  var largestStep: CGFloat { steps.map(abs).max() ?? 0 }
  var movingFrames: Int { steps.filter { abs($0) > 0.01 }.count }

  /// When the list first rested on its bottom for good.
  func waitUntilSettledOnBottom(timeout: CFTimeInterval = 2) async throws -> CFTimeInterval {
    let deadline = CACurrentMediaTime() + timeout
    while CACurrentMediaTime() < deadline {
      try await Task.sleep(for: .milliseconds(50))
      guard let last = offsets.last, abs(last.offset - last.bottom) < 1,
            CACurrentMediaTime() - (offsets.last { abs($0.offset - last.offset) > 0.01 }?.time ?? 0) > 0.25
      else { continue }
      return offsets.last { abs($0.offset - $0.bottom) >= 1 }.map { record in
        offsets.first { $0.time > record.time }?.time ?? record.time
      } ?? offsets[0].time
    }
    Issue.record("Never settled on the bottom: \(scroll.contentOffset.y) of \(listBottom(scroll))")
    return .infinity
  }
}

@MainActor
struct TranscriptAssistiveScrollTests {
  private func makeController(jumpButton: @escaping (Bool) -> Void) throws -> (TranscriptListViewController, UICollectionView, UIWindow) {
    let (controller, _, list, window) = try makeTranscriptListHarness(id: "assistive", jumpButton: jumpButton)
    return (controller, list, window)
  }

  /// VoiceOver's three-finger scroll moves the list without a drag; the
  /// reader is browsing from then on, so arrivals no longer pull them back.
  @Test func assistiveScrollUpLeavesTheBottom() throws {
    var shown: [Bool] = []
    let (controller, scroll, window) = try makeController { shown.append($0) }
    defer { window.isHidden = true }
    controller.isAssistiveScrolling = { true }
    let bottom = scroll.contentOffset.y
    scroll.contentOffset.y = bottom - 400
    #expect(shown.last == true)
    // Not pulled back by a later layout pass.
    controller.view.setNeedsLayout()
    controller.view.layoutIfNeeded()
    #expect(scroll.contentOffset.y < bottom - 390, "Pulled back to \(scroll.contentOffset.y) from \(bottom - 400)")
  }

  @Test func listOwnMotionIsNotAnAssistiveScroll() throws {
    var shown: [Bool] = []
    let (controller, scroll, window) = try makeController { shown.append($0) }
    defer { window.isHidden = true }
    controller.isAssistiveScrolling = { false }
    scroll.contentOffset.y -= 400
    #expect(!shown.contains(true))
  }

  @Test func statusBarScrollToTopLeavesTheBottom() throws {
    var shown: [Bool] = []
    let (controller, scroll, window) = try makeController { shown.append($0) }
    defer { window.isHidden = true }
    #expect(controller.scrollViewShouldScrollToTop(scroll))
    #expect(shown.last == true)
  }

  @Test func projectionCacheIsolatesEntryBuildingAndRowPropsReconfigureOnlyAffectedCells() throws {
    let cache = SessionTranscriptView.ProjectionCache()
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "m0", text: "Hello"),
      .tool(
        id: "t0",
        call: OpenCodeToolCall(
          callID: "call_0",
          messageID: "a0",
          name: "subagent",
          status: .completed,
          input: .object(["description": .string("Explore repo")]),
          output: [],
          error: nil,
          metadata: ["sessionID": .string("ses_child")]
        )
      ),
      .tool(
        id: "t1",
        call: OpenCodeToolCall(
          callID: "call_1",
          messageID: "a0",
          name: "subagent",
          status: .completed,
          input: .object(["description": .string("Continue exploration")]),
          output: [],
          error: nil,
          metadata: ["sessionID": .string("ses_child")]
        )
      ),
    ]
    var computeCount = 0
    let firstVisible = cache.resolveVisibleItems(
      items: items,
      visibleLimit: 20,
      browsingWindowStartID: nil,
      revertMessageID: nil,
      compute: {
        computeCount += 1
        return items
      }
    )
    let secondVisible = cache.resolveVisibleItems(
      items: items,
      visibleLimit: 20,
      browsingWindowStartID: nil,
      revertMessageID: nil,
      compute: {
        computeCount += 1
        return items
      }
    )
    #expect(computeCount == 1)
    #expect(firstVisible == secondVisible)

    var utcCalendar = Calendar(identifier: .gregorian)
    utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let enUS = Locale(identifier: "en_US_POSIX")
    let day1 = Date(timeIntervalSince1970: 1_700_049_600)
    let day2 = day1.addingTimeInterval(24 * 60 * 60)
    let idValue = (UInt64(day1.timeIntervalSince1970 * 1_000) &* 0x1000 &+ 1) & 0xFFFF_FFFF_FFFF
    let timedID = "msg_" + String(format: "%012llx", idValue) + "StampsFixture1"
    let timedItems: [OpenCodeTranscriptItem] = [.userText(id: timedID, text: "Dated")]
    let day1Entries = cache.resolveEntries(
      visibleItems: timedItems,
      allItems: timedItems,
      showsWorking: false,
      failedFinale: false,
      models: [],
      sentNow: false,
      mark: nil,
      now: day1.addingTimeInterval(60),
      calendar: utcCalendar,
      locale: enUS
    ).entries
    let day2Entries = cache.resolveEntries(
      visibleItems: timedItems,
      allItems: timedItems,
      showsWorking: false,
      failedFinale: false,
      models: [],
      sentNow: false,
      mark: nil,
      now: day2.addingTimeInterval(60),
      calendar: utcCalendar,
      locale: enUS
    ).entries
    #expect(day1Entries != day2Entries)

    let (controller, baseConfig, _, window) = try makeTranscriptListHarness(id: "row-props", count: 2)
    defer { window.isHidden = true }
    var config = baseConfig
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    let userRowBefore = controller.configurationsForTesting["user-m0"] ?? 0
    let toolRowBefore = controller.configurationsForTesting["group-t0"] ?? 0
    #expect(userRowBefore >= 1)
    #expect(toolRowBefore >= 1)

    config.subagents = [
      "ses_child": TranscriptSubagent(title: "Explore", agent: "explore", isKnown: true, isRunning: true, needsInput: false)
    ]
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    controller.view.layoutIfNeeded()
    #expect(controller.configurationsForTesting["user-m0"] == userRowBefore)
    #expect((controller.configurationsForTesting["group-t0"] ?? 0) > toolRowBefore)
  }
}

final class DraggingScrollView: UIScrollView {
  override var isDragging: Bool { true }
}

@Suite struct TranscriptScrollBehaviorTests {
  @Test func followingAppendsAndKeyboardLayoutStayAtBottom() {
    var behavior = TranscriptScrollBehavior()
    let viewport = viewport(offset: 700, height: 1_200, visible: 500)

    #expect(behavior.handle(.contentChanged(anchorDelta: 0, appended: true, viewport: viewport, layoutReady: true)) == [
      .scrollToBottom(animated: false)
    ])
    #expect(behavior.handle(.layoutChanged(viewport)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func bottomHysteresisTransitionsBetweenFollowingAndBrowsing() {
    var behavior = TranscriptScrollBehavior()

    #expect(behavior.handle(.userScrolled(viewport(offset: 900, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .following)
    // A deliberate scroll of more than a few lines leaves the bottom.
    #expect(behavior.handle(.userScrolled(viewport(offset: 870, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [
      .showJumpButton(true)
    ])
    #expect(behavior.mode == .browsing)
    // Reaching the bottom mid-drag is not a return, but Jump to latest leaves
    // at once; coming to rest there is the return.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [
      .showJumpButton(false)
    ])
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.userSettled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false), contentArrived: false)) == [
      .scrollToBottom(animated: false)
    ])
    #expect(behavior.mode == .following)
  }

  @Test func jumpToLatestLeavesTheMomentAnOverscrollingDragReachesTheEnd() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    #expect(behavior.showsJumpButton)
    _ = behavior.handle(.dragBegan(viewport(offset: 600, height: 1_500, visible: 500, canRequestEarlierHistory: false)))
    #expect(behavior.handle(.userScrolled(viewport(offset: 900, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty, "Still 100 pt short")
    #expect(behavior.handle(.userScrolled(viewport(offset: 999.5, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [
      .showJumpButton(false)
    ], "Within the 1 pt of the end")
    // Rubber-banding past the end and springing back changes nothing more.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_080, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_020, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .browsing, "Resting decides following")
    #expect(behavior.handle(.userSettled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false), contentArrived: false)) == [
      .scrollToBottom(animated: false)
    ])
    #expect(behavior.mode == .following)
    #expect(!behavior.showsJumpButton)
  }

  @Test func aDecelerationThatPassesTheEndHidesJumpToLatestInFlight() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    _ = behavior.handle(.dragBegan(viewport(offset: 200, height: 1_500, visible: 500)))
    _ = behavior.handle(.userScrolled(viewport(offset: 400, height: 1_500, visible: 500)))
    // Flung: one frame 40 pt short, the next already past the end.
    #expect(behavior.handle(.userScrolled(viewport(offset: 960, height: 1_500, visible: 500))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_030, height: 1_500, visible: 500))) == [.showJumpButton(false)])
  }

  @Test func jumpToLatestReturnsOnlyWellClearOfTheEnd() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    _ = behavior.handle(.dragBegan(viewport(offset: 600, height: 1_500, visible: 500, canRequestEarlierHistory: false)))
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [.showJumpButton(false)])
    // Hovering near the edge never flickers it.
    #expect(behavior.handle(.userScrolled(viewport(offset: 990, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 940, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 880, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty, "Exactly 120 pt away")
    #expect(behavior.handle(.userScrolled(viewport(offset: 870, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [.showJumpButton(true)])
    // Coming back down, it stays until the end itself.
    #expect(behavior.handle(.userScrolled(viewport(offset: 990, height: 1_500, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500, canRequestEarlierHistory: false))) == [.showJumpButton(false)])
  }

  @Test func heldSpaceIsNotTheEndForJumpToLatestUntilItDrains() {
    var behavior = TranscriptScrollBehavior()
    // The drag dismisses the keyboard (280 pt held) and carries the reader
    // 140 pt up: they leave, still inside the held space.
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    _ = behavior.handle(.layoutChanged(grown))
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_040, height: 1_500, visible: 600, trailing: 280, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(140), .showJumpButton(true),
    ])
    // A pause or a wiggle back down there keeps it.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_041, height: 1_500, visible: 600, trailing: 140, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_041, height: 1_500, visible: 600, trailing: 140, canRequestEarlierHistory: false))).isEmpty)
    // Drained and above the content's end, then back down onto it: it
    // leaves mid-drag, and resting there follows again.
    #expect(behavior.handle(.userScrolled(viewport(offset: 800, height: 1_500, visible: 600, trailing: 140, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(0)
    ])
    #expect(behavior.handle(.userScrolled(viewport(offset: 900, height: 1_500, visible: 600, canRequestEarlierHistory: false))) == [
      .showJumpButton(false)
    ])
    #expect(behavior.handle(.userSettled(viewport(offset: 900, height: 1_500, visible: 600, canRequestEarlierHistory: false), contentArrived: false)) == [
      .scrollToBottom(animated: false)
    ])
    #expect(behavior.mode == .following)
  }

  @Test func leavingThroughHeldSpacePastTheContentsEndKeepsJumpToLatest() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    _ = behavior.handle(.layoutChanged(grown))
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_040, height: 1_500, visible: 600, trailing: 280, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(140), .showJumpButton(true),
    ])
    // The held space runs out exactly at the content's end on the way up.
    #expect(behavior.handle(.userScrolled(viewport(offset: 900, height: 1_500, visible: 600, trailing: 140, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(0)
    ])
    #expect(behavior.handle(.userScrolled(viewport(offset: 700, height: 1_500, visible: 600, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.showsJumpButton)
  }

  @Test func aSlowCreepOntoTheEndStillHidesJumpToLatest() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    _ = behavior.handle(.dragBegan(viewport(offset: 990, height: 1_500, visible: 500)))
    #expect(behavior.handle(.userScrolled(viewport(offset: 998.8, height: 1_500, visible: 500))).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 999.2, height: 1_500, visible: 500))) == [.showJumpButton(false)])
  }

  @Test func touchingTheEndMidDragThenRestingAboveItBrowsesWithJumpToLatest() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    _ = behavior.handle(.dragBegan(viewport(offset: 600, height: 1_500, visible: 500)))
    _ = behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 500)))
    #expect(!behavior.showsJumpButton)
    _ = behavior.handle(.userScrolled(viewport(offset: 950, height: 1_500, visible: 500)))
    #expect(behavior.handle(.userSettled(viewport(offset: 950, height: 1_500, visible: 500), contentArrived: false)) == [
      .showJumpButton(true)
    ])
    #expect(behavior.mode == .browsing)
  }

  @Test func readerMayRestJustAboveTheBottom() {
    var behavior = TranscriptScrollBehavior()
    let resting = viewport(offset: 1_400, height: 2_000, visible: 500, canRequestEarlierHistory: false)
    _ = behavior.handle(.dragBegan(viewport(offset: 1_500, height: 2_000, visible: 500)))
    #expect(behavior.handle(.userScrolled(resting)).isEmpty, "Within the band mid-drag")
    // 100 pt up at rest: not pulled back, and arrivals no longer follow.
    #expect(behavior.handle(.userSettled(resting, contentArrived: false)) == [.showJumpButton(true)])
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0, appended: true, viewport: viewport(offset: 1_400, height: 2_200, visible: 500), layoutReady: true
    )).isEmpty)
  }

  @Test func contentArrivingDuringAShortDragKeepsFollowing() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_500, height: 2_000, visible: 500)))
    let resting = viewport(offset: 1_440, height: 2_100, visible: 500, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: true)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func keyboardLeavingUnderAFollowingDragHoldsAndTheDragDrainsIt() {
    var behavior = TranscriptScrollBehavior()
    // Following at the bottom with the keyboard up (a 320 pt viewport).
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    // The drag dismisses the keyboard: the viewport grows by 280 pt under the
    // finger. The space is held, not pinned (and not rubber-banded back).
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(grown)) == [.setTrailingSpace(280)])
    #expect(behavior.mode == .following)
    // The drag drains the held space as it goes, and 120 pt of it leaves the
    // bottom even though the held space keeps the distance to it at zero.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_100, height: 1_500, visible: 600, trailing: 280, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(200),
    ])
    #expect(behavior.mode == .following)
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_040, height: 1_500, visible: 600, trailing: 200, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(140), .showJumpButton(true),
    ])
    #expect(behavior.mode == .browsing)
  }

  /// The keyboard's space draining under the finger moves the reader with
  /// the viewport: that isn't their travel, so it doesn't leave the bottom.
  @Test func theViewportRidingDownUnderAFingerIsNotTheReadersTravel() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(grown)) == [.setTrailingSpace(280)])
    // The space drains as the keyboard goes, the view riding down with it.
    #expect(behavior.handle(.viewportRode(by: -280)).isEmpty)
    #expect(behavior.handle(.userScrolled(viewport(offset: 900, height: 1_500, visible: 600, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .following)
    // The finger's own 130 pt still leaves.
    #expect(behavior.handle(.userScrolled(viewport(offset: 770, height: 1_500, visible: 600, canRequestEarlierHistory: false))) == [
      .showJumpButton(true)
    ])
  }

  /// Held space drains on the keyboard's spring: gone in about the keyboard's
  /// time, only ever shrinking, never past nothing.
  @Test func heldSpaceDrainsOnTheKeyboardsSpring() {
    var drain = HeldSpaceDrain()
    var held: CGFloat = 300
    var elapsed: CFTimeInterval = 0
    while held > 0, elapsed < 2 {
      let next = drain.step(held, dt: 1.0 / 60, pixel: 1.0 / 3)
      #expect(next <= held && next >= 0)
      held = next
      elapsed += 1.0 / 60
    }
    #expect(held == 0)
    #expect(elapsed > 0.25 && elapsed < 0.6, "Drained in \(elapsed) s")
  }

  /// The list lets go of held space before the drag settles: 20 pt up,
  /// still inside it, the reader rests past the content's end, so they are
  /// at the bottom and settle onto it. No gap is left below the end.
  @Test func aDragThatRestsInsideHeldSpaceSettlesOntoTheEnd() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    _ = behavior.handle(.layoutChanged(grown))
    _ = behavior.handle(.userScrolled(viewport(offset: 1_160, height: 1_500, visible: 600, trailing: 280, canRequestEarlierHistory: false)))
    let resting = viewport(offset: 1_160, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: false)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func aDragTowardTheEndKeepsFollowing() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    let resting = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: false)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  /// A drag that left (140 pt up) but came to rest inside the held space,
  /// with a reply growing meanwhile: once the space lets go they stand past
  /// the end, at the bottom, and follow again.
  @Test func aDragThatLeftButRestsInsideHeldSpaceFollowsAgain() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_180, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    _ = behavior.handle(.layoutChanged(grown))
    _ = behavior.handle(.userScrolled(viewport(offset: 1_040, height: 1_500, visible: 600, trailing: 280, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    let resting = viewport(offset: 1_040, height: 1_560, visible: 600, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: true)) == [
      .showJumpButton(false), .scrollToBottom(animated: false),
    ])
    #expect(behavior.mode == .following)
  }

  @Test func rowsArrivingUnderAFollowingFingerDoNotLeaveTheBottom() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    // More than the leave distance arrives below while the finger barely
    // moves: the reader stays following, and no jump button flashes.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_170, height: 1_640, visible: 320))).isEmpty)
    #expect(behavior.mode == .following)
    let resting = viewport(offset: 1_150, height: 1_640, visible: 600, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: true)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func aFollowerFarBehindAStreamIsNotLeftByALandingFinger() {
    var behavior = TranscriptScrollBehavior()
    // The finger lands while the end is 300 pt ahead of the follower.
    _ = behavior.handle(.dragBegan(viewport(offset: 1_200, height: 2_000, visible: 500, canRequestEarlierHistory: false)))
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_195, height: 2_000, visible: 500, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .following)
    // Carried 150 pt up by the finger itself, it leaves.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_050, height: 2_000, visible: 500, canRequestEarlierHistory: false))) == [.showJumpButton(true)])
  }

  @Test func aDragDuringTheFollowersGlideKeepsFollowing() {
    var behavior = TranscriptScrollBehavior()
    // The follower trails a streaming end by 30 pt when the finger lands.
    _ = behavior.handle(.dragBegan(viewport(offset: 1_470, height: 2_000, visible: 500)))
    let resting = viewport(offset: 1_472, height: 2_000, visible: 500, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: false)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func aPillRowGrowingUnderAFingerAtTheEndKeepsFollowing() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 1_500, height: 2_000, visible: 500)))
    // The capsule's row joins the composer while the finger holds the list:
    // the end now lies 54 pt below, but the reader went nowhere.
    var shrunk = viewport(offset: 1_500, height: 2_000, visible: 446, canRequestEarlierHistory: false)
    shrunk.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(shrunk)).isEmpty)
    shrunk.isUserScrolling = false
    #expect(behavior.handle(.userSettled(shrunk, contentArrived: false)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func scrollToTopLeavesTheBottom() {
    var behavior = TranscriptScrollBehavior()
    #expect(behavior.handle(.userLeftBottom) == [.showJumpButton(true)])
    #expect(behavior.mode == .browsing)
  }

  @Test func earlierHistoryRequestsOncePerTopApproach() {
    var behavior = TranscriptScrollBehavior()
    let top = viewport(offset: 300, height: 2_000, visible: 500)

    #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
    #expect(!behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
    #expect(behavior.handle(.contentChanged(anchorDelta: 800, appended: false, viewport: top, layoutReady: true)) == [
      .adjustOffset(by: 800)
    ])
    #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
  }

  @Test func rowsArrivingBelowABrowsingReaderNeitherMoveThemNorRearmPaging() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userLeftBottom)
    let top = viewport(offset: 300, height: 2_000, visible: 500)
    #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
    // A catch-up lands below; the reader's row did not move (the list
    // passes only the anchor's own delta, not UIKit's offset shift).
    let grown = viewport(offset: 300, height: 4_000, visible: 500)
    #expect(behavior.handle(.contentChanged(anchorDelta: 0, appended: true, viewport: grown, layoutReady: true)).isEmpty)
    #expect(!behavior.handle(.userScrolled(grown)).contains(.requestEarlierHistory), "One request per approach")
  }

  @Test func anAssistiveScrollJustAboveTheBottomLeavesIt() {
    var behavior = TranscriptScrollBehavior()
    // VoiceOver scrolls 80 pt up: no drag, so no drag start.
    let up = viewport(offset: 1_420, height: 2_000, visible: 500, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userScrolled(up)).isEmpty)
    #expect(behavior.handle(.userSettled(up, contentArrived: false)) == [.showJumpButton(true)])
    #expect(behavior.mode == .browsing)
  }

  @Test func aFollowingReaderResolvesHeldKeyboardSpaceMidRun() {
    var behavior = TranscriptScrollBehavior()
    // The drag that dismisses the keyboard holds 280 pt under the reader; it
    // rests at the end of that space, still following. The list lets the
    // space go first (running or not), and the end comes back up.
    _ = behavior.handle(.dragBegan(viewport(offset: 1_180, height: 1_500, visible: 320)))
    var grown = viewport(offset: 1_182, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(grown)) == [.setTrailingSpace(282)])
    let resting = viewport(offset: 1_182, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    #expect(behavior.handle(.userSettled(resting, contentArrived: false)) == [.scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func completedOverlappingHistoryPageRearmsWithoutChainingFromStaleGeometry() {
    var behavior = TranscriptScrollBehavior()
    let top = viewport(offset: 300, height: 2_000, visible: 500)

    #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0,
      appended: false,
      viewport: top,
      layoutReady: true
    )).isEmpty)
    #expect(behavior.handle(.earlierHistoryRequestCompleted).isEmpty)
    #expect(behavior.handle(.userScrolled(top)) == [.requestEarlierHistory])
  }

  @Test func ineligibleViewportDoesNotConsumeRequestLatch() {
    var behavior = TranscriptScrollBehavior()
    let ineligible = viewport(offset: 300, height: 2_000, visible: 500, canRequestEarlierHistory: false)
    let eligible = viewport(offset: 300, height: 2_000, visible: 500)

    #expect(!behavior.handle(.userScrolled(ineligible)).contains(.requestEarlierHistory))
    #expect(behavior.handle(.userScrolled(eligible)) == [.requestEarlierHistory])
  }

  @Test func completionDuringPrependDoesNotStartNextPageBeforeCompensation() {
    var behavior = TranscriptScrollBehavior()
    let top = viewport(offset: 300, height: 2_000, visible: 500)

    #expect(behavior.handle(.userScrolled(top)) == [
      .showJumpButton(true), .requestEarlierHistory,
    ])
    #expect(behavior.handle(.earlierHistoryRequestCompleted).isEmpty)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 800,
      appended: false,
      viewport: top,
      layoutReady: true
    )) == [.adjustOffset(by: 800)])

    let compensated = viewport(offset: 1_100, height: 2_800, visible: 500)
    #expect(behavior.handle(.layoutChanged(compensated)).isEmpty)
    #expect(behavior.handle(.userScrolled(top)) == [.requestEarlierHistory])
  }

  @Test func prependAlwaysPreservesReadingPositionWithoutFollowingBottom() {
    var behavior = TranscriptScrollBehavior()
    let commands = behavior.handle(.contentChanged(
      anchorDelta: 640,
      appended: true,
      viewport: viewport(offset: 900, height: 2_000, visible: 500),
      layoutReady: true
    ))

    #expect(commands == [.adjustOffset(by: 640)])
  }

  @Test func browsingAnchorSurvivesGrowthAndShrinkAboveIt() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 500, height: 1_600, visible: 500)))

    #expect(behavior.handle(.contentChanged(
      anchorDelta: 37,
      appended: true,
      viewport: viewport(offset: 500, height: 1_637, visible: 500),
      layoutReady: true
    )) == [.adjustOffset(by: 37)])
    #expect(behavior.handle(.contentChanged(
      anchorDelta: -19,
      appended: false,
      viewport: viewport(offset: 537, height: 1_618, visible: 500),
      layoutReady: true
    )) == [.adjustOffset(by: -19)])
    #expect(behavior.mode == .browsing)
  }

  @Test func browsingWindowKeepsItsLeadingBoundaryAcrossTailAppends() {
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(
      id: "ses_window", title: "Window", projectID: "project", directory: "/project",
      updatedAt: .distantPast
    )
    var state = SessionFeature.State(
      server: server,
      session: session,
      cachedItems: (0..<30).map { .userText(id: "message-\($0)", text: "Message \($0)") }
    )
    state.browsingWindowStartID = state.visibleItems.first?.id
    let leadingID = state.visibleItems.first?.id

    state.items += (30..<35).map { .assistantMarkdown(id: "message-\($0)", blocks: []) }
    #expect(state.visibleItems.first?.id == leadingID)
    #expect(state.visibleItems.count == 25)

    state.browsingWindowStartID = nil
    #expect(state.visibleItems.first?.id == "message-15")
    #expect(state.visibleItems.count == 20)
  }

  @Test func browsingReaderIsNeverMovedByArrivals() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 400, height: 1_500, visible: 600, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    // A delegation, a reply, or another client's message joins the end below
    // the reader. (The reader's own send returns them to the end: `messageSent`.)
    for height in stride(from: CGFloat(1_600), through: 2_400, by: 200) {
      let commands = behavior.handle(.contentChanged(
        anchorDelta: 0, appended: true,
        viewport: viewport(offset: 400, height: height, visible: 600),
        layoutReady: true
      ))
      #expect(commands.isEmpty)
    }
    #expect(behavior.mode == .browsing)
  }

  @Test func sendingReturnsABrowsingReaderToTheEnd() {
    var behavior = TranscriptScrollBehavior()
    #expect(behavior.handle(.messageSent).isEmpty, "A following reader's send arrives like any other row")
    _ = behavior.handle(.userScrolled(viewport(offset: 400, height: 1_500, visible: 600, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.messageSent) == [.showJumpButton(false), .scrollToBottom(animated: true)])
    #expect(behavior.mode == .following)
  }

  /// The end shrinking under a following reader holds nothing: running or
  /// idle, the follower settles them onto the new end.
  @Test func aFollowingReaderWhoseEndShrankSettlesOntoIt() {
    var behavior = TranscriptScrollBehavior()
    // At the bottom: offset + visible == content. The tail shrinks by 40 pt.
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0, appended: true,
      viewport: viewport(offset: 900, height: 1_460, visible: 600),
      layoutReady: true
    )) == [.scrollToBottom(animated: false)])
    #expect(behavior.handle(.layoutChanged(viewport(offset: 900, height: 1_460, visible: 600))) == [
      .scrollToBottom(animated: false)
    ])
    #expect(behavior.mode == .following)
  }

  /// Rows shrinking under a following finger are held like the viewport
  /// changing under it; rows arriving fill that space first.
  @Test func rowsShrinkingUnderAFollowingFingerAreHeld() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.dragBegan(viewport(offset: 900, height: 1_500, visible: 600)))
    var shrunk = viewport(offset: 900, height: 1_460, visible: 600, canRequestEarlierHistory: false)
    shrunk.isUserScrolling = true
    #expect(behavior.handle(.contentChanged(anchorDelta: 0, appended: false, viewport: shrunk, layoutReady: true)) == [
      .setTrailingSpace(40)
    ])
    var refilled = viewport(offset: 900, height: 1_485, visible: 600, trailing: 40, canRequestEarlierHistory: false)
    refilled.isUserScrolling = true
    #expect(behavior.handle(.contentChanged(anchorDelta: 0, appended: true, viewport: refilled, layoutReady: true)) == [
      .setTrailingSpace(15)
    ])
    #expect(behavior.mode == .following)
  }

  /// A row above a browsing reader near the end shrinking in the same update
  /// as rows below: the anchor moves them, and past the end they follow.
  @Test func anAnchorMoveThatLeavesABrowsingReaderPastTheEndFollows() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 1_370, height: 1_900, visible: 500, canRequestEarlierHistory: false)))
    _ = behavior.handle(.userLeftBottom)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: -10, appended: false, viewport: viewport(offset: 1_370, height: 1_820, visible: 500), layoutReady: true
    )) == [.adjustOffset(by: -10), .showJumpButton(false), .scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  /// Rows below a browsing reader shrinking or leaving bring the end up to
  /// them: past it, they're at the bottom and follow again. Farther up,
  /// nothing changes.
  @Test func theEndComingUpToABrowsingReaderFollowsAgain() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 200, height: 2_000, visible: 500, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0, appended: true, viewport: viewport(offset: 200, height: 1_900, visible: 500), layoutReady: true
    )).isEmpty)
    _ = behavior.handle(.userScrolled(viewport(offset: 1_370, height: 1_900, visible: 500, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0, appended: true, viewport: viewport(offset: 1_370, height: 1_820, visible: 500), layoutReady: true
    )) == [.showJumpButton(false), .scrollToBottom(animated: false)])
    #expect(behavior.mode == .following)
  }

  @Test func pagingThreeTimesThenJumpLandsAtBottom() {
    var behavior = TranscriptScrollBehavior()
    for page in 0..<3 {
      let top = viewport(offset: 100, height: CGFloat(1_700 + page * 700), visible: 500)
      #expect(behavior.handle(.userScrolled(top)).contains(.requestEarlierHistory))
      #expect(behavior.handle(.contentChanged(
        anchorDelta: 700,
        appended: false,
        viewport: top,
        layoutReady: true
      )) == [.adjustOffset(by: 700)])
    }

    #expect(behavior.handle(.jumpToLatestTapped) == [
      .showJumpButton(false), .scrollToBottom(animated: true),
    ])
    #expect(behavior.mode == .following)
  }

  @Test func twoWindowsBeforeFirstLayoutDeferScrollingUntilLayoutIsReady() {
    var behavior = TranscriptScrollBehavior()
    let unlaidOut = viewport(offset: 2_000, height: 0, visible: 0)

    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0,
      appended: true,
      viewport: unlaidOut,
      layoutReady: false
    )).isEmpty)
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0,
      appended: true,
      viewport: unlaidOut,
      layoutReady: false
    )).isEmpty)

    let laidOut = viewport(offset: 0, height: 1_200, visible: 500)
    #expect(behavior.handle(.layoutChanged(laidOut)) == [
      .scrollToBottom(animated: false),
    ])
  }

  @Test func jumpRequestsMotionAndSessionChangeResetsState() {
    var behavior = TranscriptScrollBehavior()
    #expect(behavior.handle(.jumpToLatestTapped).last == .scrollToBottom(animated: true))
    _ = behavior.handle(.userScrolled(viewport(offset: 0, height: 2_000, visible: 500)))
    #expect(behavior.handle(.sessionChanged) == [.setTrailingSpace(0), .showJumpButton(false)])
    #expect(behavior.mode == .following)
    #expect(behavior.handle(.userScrolled(viewport(offset: 0, height: 2_000, visible: 500))).contains(.requestEarlierHistory))
  }

  @Test func keyboardDismissingUnderABrowsingFingerHoldsSpace() {
    var behavior = TranscriptScrollBehavior()
    // Browsing within reach of the bottom, the keyboard up (320 pt viewport).
    _ = behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 320, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    // The drag dismisses the keyboard: the viewport grows by 280 pt under the
    // finger. The range must grow too, or UIKit clamps the view down by 280.
    var grown = viewport(offset: 1_000, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(grown)) == [.setTrailingSpace(100)])
    // At the end of that space the reader is still browsing, not following.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 600, trailing: 100, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .browsing)
  }

  /// Without a finger on the list nothing is held: a browsing reader the
  /// viewport grew past is at the bottom and follows again.
  @Test func aViewportGrowingPastABrowsingReaderAtRestFollowsAgain() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 320, canRequestEarlierHistory: false)))
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.layoutChanged(viewport(offset: 1_000, height: 1_500, visible: 600, canRequestEarlierHistory: false))) == [
      .showJumpButton(false), .scrollToBottom(animated: false),
    ])
    #expect(behavior.mode == .following)
  }

  @Test func positionSpaceDrainsAsTheReaderScrollsUp() {
    var behavior = TranscriptScrollBehavior()
    // Browsing just above the bottom, then the keyboard dismisses under the reader.
    _ = behavior.handle(.userScrolled(viewport(offset: 500, height: 1_500, visible: 320, canRequestEarlierHistory: false)))
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_080, height: 1_500, visible: 320, canRequestEarlierHistory: false))).isEmpty)
    #expect(behavior.mode == .browsing)
    var grown = viewport(offset: 1_080, height: 1_500, visible: 600, canRequestEarlierHistory: false)
    grown.isUserScrolling = true
    #expect(behavior.handle(.layoutChanged(grown)) == [.setTrailingSpace(180)])
    // Scrolling up leaves the reserved space behind; it shrinks as the reader leaves it.
    #expect(behavior.handle(.userScrolled(viewport(offset: 1_000, height: 1_500, visible: 600, trailing: 180, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(100),
    ])
    #expect(behavior.handle(.userScrolled(viewport(offset: 500, height: 1_500, visible: 600, trailing: 100, canRequestEarlierHistory: false))) == [
      .setTrailingSpace(0)
    ])
    // So coming back to rest at the bottom resumes following instead of browsing forever.
    #expect(behavior.handle(.userSettled(viewport(offset: 900, height: 1_500, visible: 600, canRequestEarlierHistory: false), contentArrived: false)) == [
      .showJumpButton(false), .scrollToBottom(animated: false),
    ])
    #expect(behavior.mode == .following)
  }

  @Test func openingADisclosureAtTheBottomLeavesItAndClosingItReturns() {
    var behavior = TranscriptScrollBehavior()
    // The tapped row holds its place: the new end lies 360 pt below.
    #expect(behavior.handle(.disclosureToggled(viewport(offset: 1_000, height: 1_860, visible: 500))) == [
      .showJumpButton(true)
    ])
    #expect(behavior.mode == .browsing)
    // Arrivals no longer chase a reader who opened something to read it.
    #expect(behavior.handle(.contentChanged(
      anchorDelta: 0, appended: true, viewport: viewport(offset: 1_000, height: 1_900, visible: 500), layoutReady: true
    )).isEmpty)
    #expect(behavior.handle(.disclosureToggled(viewport(offset: 1_000, height: 1_500, visible: 500))) == [
      .showJumpButton(false)
    ])
    #expect(behavior.mode == .following)
  }

  @Test func aDisclosureThatLeavesTheEndInViewKeepsFollowing() {
    var behavior = TranscriptScrollBehavior()
    #expect(behavior.handle(.disclosureToggled(viewport(offset: 1_000, height: 1_500, visible: 500))).isEmpty)
    #expect(behavior.handle(.disclosureToggled(viewport(offset: 0, height: 300, visible: 500))).isEmpty)
    #expect(behavior.mode == .following)
    // A browsing reader opening something mid-history keeps browsing.
    _ = behavior.handle(.userScrolled(viewport(offset: 200, height: 2_000, visible: 500)))
    #expect(behavior.handle(.disclosureToggled(viewport(offset: 200, height: 2_400, visible: 500))).isEmpty)
    #expect(behavior.mode == .browsing)
  }

  @Test func browsingAboveTheBottomNeedsNoPositionSpace() {
    var behavior = TranscriptScrollBehavior()
    _ = behavior.handle(.userScrolled(viewport(offset: 200, height: 2_000, visible: 500)))
    #expect(behavior.mode == .browsing)
    #expect(behavior.handle(.layoutChanged(viewport(offset: 200, height: 2_000, visible: 800))).isEmpty)
  }

  /// While `prefersTailAnchor` holds the tail (`!tailGrew`), a visible pre-tail
  /// row whose height grows after the opening settle lands at once as above
  /// the anchor instead of entering `RowGrowth` and shoving the tail down.
  @MainActor
  @Test func visiblePreTailRowResizingAfterOpeningSettleDoesNotGrowOrMoveHeldTailRow() throws {
    let clock = TestMotionClock()
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "pre-tail-settled-growth", title: "Growth", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let tallParagraph = (1...6).map {
      "Line \($0): detailed markdown response that wraps across multiple lines so its measured cell height exceeds the estimate."
    }.joined(separator: "\n")
    var items = (0..<20).map { index -> OpenCodeTranscriptItem in
      index.isMultiple(of: 2)
        ? .userText(id: "m\(index)", text: "Question \(index)\n\(tallParagraph)")
        : .assistantMarkdown(id: "m\(index)", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer \(index)\n\(tallParagraph)"))
    }
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: items)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    var config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
      hasEarlierItems: false, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let controller = withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      TranscriptListViewController(
        store: store, configuration: config, composerHeight: 80,
        scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
        setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
      )
    }
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    let scroll = try #require(controller.view as? UICollectionView)
    scroll.layoutIfNeeded()

    // Ending the opening settle via a same-height tail update enables `growsRows`.
    items[items.count - 1] = .assistantMarkdown(
      id: "m19",
      blocks: OpenCodeMarkdownBlock.blocks(from: "Answer 19!\n\(tallParagraph)")
    )
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    scroll.layoutIfNeeded()
    let sampler = MotionFrameSampler(controller, scroll, clock: clock)

    func tailScreenY() -> CGFloat? {
      scroll.indexPathsForVisibleItems.sorted().last.flatMap {
        scroll.collectionViewLayout.layoutAttributesForItem(at: $0)?.frame.minY
      }.map { $0 - scroll.contentOffset.y }
    }
    let tailScreenYBefore = try #require(tailScreenY())

    // Expand the visible pre-tail row (`m17`) in place by less than one viewport height.
    items[items.count - 3] = .assistantMarkdown(
      id: "m17",
      blocks: OpenCodeMarkdownBlock.blocks(from: "Answer 17\n\(tallParagraph)\n\n\(tallParagraph)")
    )
    config.entries = TranscriptEntry.build(from: items)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    scroll.layoutIfNeeded()

    let tailScreenYAfterApply = try #require(tailScreenY())
    #expect(abs(tailScreenYAfterApply - tailScreenYBefore) <= 0.5)
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 1)

    for _ in 0..<15 {
      #expect(!sampler.stepFrame())
      let currentTailScreenY = try #require(tailScreenY())
      #expect(abs(currentTailScreenY - tailScreenYBefore) <= 0.5)
      #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 1)
    }
  }

  /// On a short transcript whose content still fits inside the viewport,
  /// holding the tail anchor across a pre-tail insertion must clamp to
  /// `max(offsetBefore, upperBound)` instead of overscrolling the bottom.
  @MainActor
  @Test func shortTranscriptHoldingTailAnchorAcrossPreTailInsertDoesNotOverscrollBottom() throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, scroll, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "short-tail-clamp", count: 2, reduceMotion: false)
    }
    defer { window.isHidden = true }

    var config = baseConfig
    config.isRunning = true
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    _ = MotionFrameSampler(controller, scroll, clock: clock).waitUntilSettledOnBottom()
    scroll.layoutIfNeeded()
    #expect(abs(scroll.contentOffset.y - listBottom(scroll)) <= 0.5)

    // Prepend a row above the tail while the transcript remains shorter than the viewport.
    let updatedItems: [OpenCodeTranscriptItem] = [
      .assistantMarkdown(id: "m_pre", blocks: OpenCodeMarkdownBlock.blocks(from: "Inserted earlier reply\nSecond line")),
      .userText(id: "m0", text: "Message 0"),
      .userText(id: "m1", text: "Message 1"),
    ]
    config.entries = TranscriptEntry.build(from: updatedItems)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)

    #expect(
      abs(scroll.contentOffset.y - listBottom(scroll)) <= 0.5,
      "Short transcript overscrolled to \(scroll.contentOffset.y) vs bottom \(listBottom(scroll))"
    )
    #expect(!controller.isFollowerRunningForTesting)
  }

  /// When `.history` leaves above a short transcript while following, holding
  /// the offset below `lowerBound` lets `closeTopGap()` hold the room on frame 0
  /// and glide it closed over several frames on the disclosure spring instead of
  /// snapping up in one frame.
  @MainActor
  @Test func shortTranscriptHistoryRowLeavingGlidesTopGapClosedOverSeveralFrames() async throws {
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "m0", text: "Message 0"),
      .assistantMarkdown(id: "m1", blocks: OpenCodeMarkdownBlock.blocks(from: "Message 1")),
    ]
    let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
    let session = OpenCodeSession(id: "short-top-gap", title: "Top Gap", projectID: "p", directory: "/p", updatedAt: .distantPast)
    let store = Store(initialState: SessionFeature.State(server: server, session: session, cachedItems: items)) {
      Reduce<SessionFeature.State, SessionFeature.Action> { _, _ in .none }
    }
    var config = TranscriptListViewController.Configuration(
      sessionID: session.id, historyGeneration: 0, entries: TranscriptEntry.build(from: items),
      hasEarlierItems: true, isLoadingEarlier: false, earlierHistoryError: nil, isLoading: false,
      isRunning: false, hasPendingRequests: false, isDraft: false, queuedInputs: [], sentItemID: nil, sendGeneration: 0
    )
    let controller = TranscriptListViewController(
      store: store, configuration: config, composerHeight: 80,
      scrollEdgeBridge: SessionScrollEdgeBridge(), top: .init(), reduceMotion: false,
      setShowsJumpButton: { _ in }, dismissKeyboard: {}, onPreviewImage: { _ in }
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    let scroll = try #require(controller.view as? UICollectionView)
    scroll.layoutIfNeeded()
    _ = controller.view.snapshotView(afterScreenUpdates: true)

    let baseTopInset = scroll.contentInset.top
    let initialFirstMessageMinY = try #require(
      scroll.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))?.frame.minY
    )
    let screenYBefore = initialFirstMessageMinY - scroll.contentOffset.y
    #expect(initialFirstMessageMinY > 20)

    // Remove `.history` while the transcript fits inside the viewport.
    config.hasEarlierItems = false
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)

    let postApplyMinY = try #require(
      scroll.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.minY
    )
    let heldGap = scroll.contentInset.top - baseTopInset
    let screenYFrame0 = postApplyMinY - scroll.contentOffset.y
    #expect(heldGap > 20, "Expected closeTopGap() to hold the removed history height (\(heldGap) pt)")
    #expect(abs(screenYFrame0 - screenYBefore) <= 0.5, "Frame 0 snapped from \(screenYBefore) to \(screenYFrame0)")

    let finalScreenY = postApplyMinY - (-scroll.safeAreaInsets.top - baseTopInset)
    var intermediateSamples: [CGFloat] = []
    for _ in 0..<25 {
      try await Task.sleep(for: .milliseconds(20))
      _ = controller.view.snapshotView(afterScreenUpdates: true)
      let presentedBoundsMinY = (scroll.layer.presentation() ?? scroll.layer).bounds.minY
      let presentedScreenY = postApplyMinY - presentedBoundsMinY
      if presentedScreenY > finalScreenY + 1, presentedScreenY < screenYBefore - 1 {
        intermediateSamples.append(presentedScreenY)
      }
    }
    #expect(
      intermediateSamples.count >= 3,
      "Expected top gap to glide closed over several frames, got intermediate samples: \(intermediateSamples)"
    )
    #expect(abs(scroll.contentInset.top - baseTopInset) <= 0.5)
    let settledBoundsMinY = (scroll.layer.presentation() ?? scroll.layer).bounds.minY
    #expect(abs((postApplyMinY - settledBoundsMinY) - finalScreenY) <= 1.0)
  }

  private func viewport(
    offset: CGFloat,
    height: CGFloat,
    visible: CGFloat,
    trailing: CGFloat = 0,
    canRequestEarlierHistory: Bool = true
  ) -> TranscriptScrollBehavior.Viewport {
    .init(
      offsetY: offset,
      contentHeight: height,
      visibleHeight: visible,
      trailingSpace: trailing,
      canRequestEarlierHistory: canRequestEarlierHistory
    )
  }
}
