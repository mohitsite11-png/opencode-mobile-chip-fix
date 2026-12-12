import ComposableArchitecture
import ObjectiveC
import Testing
import UIKit
@testable import OpenCode

/// A finger resting on the list: `isTracking` reads true until it lifts.
/// UIKit sets it only from real touches, so the list's class is swapped for
/// a subclass that reports it (the controller reads it through Objective-C).
@MainActor
private func pressFinger(on list: UIScrollView) -> () -> Void {
  let original: AnyClass = object_getClass(list)!
  let name = "FingerDown_" + NSStringFromClass(original).replacingOccurrences(of: ".", with: "_")
  let pressed: AnyClass
  if let existing = NSClassFromString(name) {
    pressed = existing
  } else {
    let made: AnyClass = objc_allocateClassPair(original, name, 0)!
    let selector = #selector(getter: UIScrollView.isTracking)
    let method = class_getInstanceMethod(original, selector)!
    let tracking: @convention(block) (AnyObject) -> Bool = { _ in true }
    class_addMethod(made, selector, imp_implementationWithBlock(tracking), method_getTypeEncoding(method))
    objc_registerClassPair(made)
    pressed = made
  }
  object_setClass(list, pressed)
  return { object_setClass(list, original) }
}

/// The reader's hold on the list (`isUserGestureActive`) always lets go once
/// nothing holds it: a stranded hold stops following, keyboard riding and New
/// landing until the next full drag.
@MainActor
struct TranscriptGestureReleaseTests {
  /// The list left the screen mid-drag (a sheet, the app switcher) and the
  /// drag never reported its end: back on screen, nothing holds it.
  @Test func aDragTheScreenTookIsLetGoWhenTheListReturns() throws {
    let (controller, _, list, window) = try makeTranscriptListHarness(id: "gesture-away", count: 40)
    defer { window.isHidden = true }
    controller.scrollViewWillBeginDragging(list)
    let lift = pressFinger(on: list)
    controller.viewDidDisappear(false)
    #expect(controller.isUserScrolling, "A finger still on the list keeps it")
    lift()
    controller.viewWillAppear(false)
    #expect(!controller.isUserScrolling)
    #expect(!controller.isUserGestureActive)
  }

  /// The app left mid-drag and the drag never reported its end: back in
  /// front, nothing holds the list.
  @Test func aDragTheAppTookIsLetGoWhenItReturns() throws {
    let (controller, _, list, window) = try makeTranscriptListHarness(id: "gesture-background", count: 40)
    defer { window.isHidden = true }
    let scene = try #require(window.windowScene)
    controller.scrollViewWillBeginDragging(list)
    let lift = pressFinger(on: list)
    controller.sceneEnteredBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: scene))
    #expect(controller.isUserScrolling, "A finger still on the list keeps it")
    lift()
    controller.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: scene))
    #expect(!controller.isUserScrolling)
  }

  /// A selection let go under the finger still holding its drag (a send, the
  /// reply replaced) hands the list back when that finger lifts, though the
  /// selection's own drag never reports its end.
  @Test func aSelectionDragLetGoUnderTheFingerHandsTheListBack() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(from: "First paragraph here.\n\nLast words.", inlineCache: nil)
    let history = (0..<6).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") }
    let (controller, baseConfig, list, window) = try makeTranscriptListHarness(id: "gesture-select", count: 6)
    defer { window.isHidden = true }
    var config = baseConfig
    config.entries = TranscriptEntry.build(from: history + [.assistantMarkdown(id: "a1", blocks: blocks)])
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    // A finger on the reply: its leaves report their layout.
    controller.armReplySelection(containing: "a1")
    for _ in 0..<12 {
      controller.view.layoutIfNeeded()
      CATransaction.flush()
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    let listView = try #require(list as? TranscriptCollectionView)
    let selection = controller.replySelection
    let document = try #require(TranscriptSelectionDocument.make(
      rows: TranscriptSelectionDocument.replyRows(containing: "a1", in: config.entries), context: TranscriptSelectionContext()
    ) as TranscriptSelectionDocument?)
    selection.setDocument(document)
    let anchor = try #require(listView.selectionRegistry.anchor(for: TranscriptSelectionLeafKey(itemID: "a1", blockID: blocks[0].id), in: listView))
    let point = anchor.convert(CGPoint(x: 8, y: anchor.bounds.midY), to: selection)
    let windowPoint = anchor.convert(CGPoint(x: 8, y: anchor.bounds.midY), to: nil)
    // A hold sweeping from the word under it: the finger holds the list.
    #expect(selection.beginSweep(at: point, windowPoint: windowPoint))
    let lift = pressFinger(on: list)
    selection.moveDrag(to: CGPoint(x: windowPoint.x + 30, y: windowPoint.y))
    #expect(controller.isUserGestureActive)
    // A send lets the selection go while the finger is still down.
    controller.clearReplySelection()
    lift()
    selection.endDrag()
    #expect(!selection.hasSelection)
    #expect(!controller.isUserScrolling)
    #expect(!controller.isUserGestureActive)
  }

  /// A scroll to the top cut short (a finger catching it) never reports it
  /// arrived: the reader settling at the end afterwards follows again.
  @Test func aScrollToTopCutShortStillLetsTheEndBeFollowed() throws {
    let (controller, baseConfig, list, window) = try makeTranscriptListHarness(id: "gesture-top", count: 40)
    defer { window.isHidden = true }
    #expect(controller.scrollViewShouldScrollToTop(list))
    // A finger catches the scroll to the top and carries the list back down.
    controller.scrollViewWillBeginDragging(list)
    list.contentOffset.y = listBottom(list)
    controller.scrollViewDidScroll(list)
    controller.settleUserScroll(contentArrived: false)
    #expect(controller.behavior.mode == .following)
    #expect(!controller.isScrollingToTop)

    var config = baseConfig
    config.entries = TranscriptEntry.build(from: (0..<44).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") })
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    list.layoutIfNeeded()
    #expect(abs(list.contentOffset.y - listBottom(list)) < 1, "Followed onto the new end: \(list.contentOffset.y) vs \(listBottom(list))")
  }

  /// The list switching sessions forgets a scroll to the top still on its way.
  @Test func aSessionChangeForgetsAScrollToTop() throws {
    let (controller, baseConfig, _, window) = try makeTranscriptListHarness(id: "gesture-top-switch", count: 40)
    defer { window.isHidden = true }
    #expect(controller.scrollViewShouldScrollToTop(controller.collectionView))
    var other = baseConfig
    other.sessionID = "gesture-top-other"
    controller.update(configuration: other, composerHeight: 80, top: .init(), reduceMotion: true, jumpRequest: 0)
    #expect(!controller.isScrollingToTop)
  }

  /// A row growing in at the end while the reader's finger holds the list
  /// past it (rubber-banding) doesn't move the list under the finger when it
  /// finishes: the settle waits for the finger to let go.
  @Test func aGrowthFinishingUnderTheFingerLeavesTheListToIt() throws {
    let clock = TestMotionClock()
    let (controller, baseConfig, list, window) = try withDependencies {
      $0.transcriptMotionClock = clock.client
    } operation: {
      try makeTranscriptListHarness(id: "gesture-shrink", count: 40, reduceMotion: false)
    }
    defer { window.isHidden = true }
    controller.arrivalsGlideAfter = 0
    controller.catchUpLandsUntil = 0
    _ = MotionFrameSampler(controller, list, clock: clock).waitUntilSettledOnBottom()
    controller.view.layoutIfNeeded()
    #expect(controller.behavior.mode == .following)

    // A row arrives and starts growing in; the reader takes the list.
    var config = baseConfig
    config.entries = TranscriptEntry.build(from: (0..<41).map { OpenCodeTranscriptItem.userText(id: "m\($0)", text: "Message \($0)") })
    let frames = MotionFrameSampler(controller, list, clock: clock)
    controller.update(configuration: config, composerHeight: 80, top: .init(), reduceMotion: false, jumpRequest: 0)
    list.layoutIfNeeded()
    #expect(!controller.growths.isEmpty, "The new row grows in")
    controller.scrollViewWillBeginDragging(list)
    let lift = pressFinger(on: list)
    defer { lift() }
    let held = listBottom(list) + 160
    list.contentOffset.y = held
    controller.scrollViewDidScroll(list)
    #expect(controller.behavior.mode == .following, "Pulling past the end doesn't leave it")
    frames.step(duration: 0.8)
    #expect(controller.growths.isEmpty, "The growth finished")
    #expect(!controller.springActive, "No spring pulls against the finger")
    #expect(abs(list.contentOffset.y - held) < 0.5, "Moved under the finger from \(held) to \(list.contentOffset.y)")
  }
}
