import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// One Picker settling: a cancelled or externally settled drag always comes
/// to rest and stops the display link, a pull-down calls the latest callbacks,
/// and a close lands on the composer wherever it moved (p143).
@MainActor
struct OnePickerSettlingTests {
  /// A drag the system cancels (no `onEnded`) must never pin the display link:
  /// settling it, or a new detent, ends the drag and the springs come to rest.
  @MainActor
  @Test func cancelledDragSettlesAtItsDetentAndStopsTheDisplayLink() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let source = CGRect(x: 20, y: 786, width: 362, height: 56)
    let metrics = OnePickerSimulation.Metrics(viewport: viewport, sourceRect: source, ceiling: 104, compactHeight: 460)

    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen()
    for _ in 0..<240 where !sim.step(dt: 1.0 / 120.0) {}
    sim.beginDrag()
    sim.updateDrag(translationY: 40)
    let settledWhileDragging = sim.step(dt: 1.0 / 120.0)
    #expect(!settledWhileDragging, "A live drag keeps stepping")
    sim.setDetent(.large)
    #expect(!sim.isDragging, "A new detent ends the drag")
    var simSettled = false
    for _ in 0..<480 where !simSettled { simSettled = sim.step(dt: 1.0 / 120.0) }
    #expect(simSettled)
    #expect(abs(sim.drawnFrame().rect.minY - metrics.restingTopY(for: .large)) < 1)

    let controller = OnePickerController()
    defer { controller.reset() }
    controller.open(
      sourceRect: source,
      viewport: viewport,
      ceiling: 104,
      recentModelIDs: [],
      hadKeyboard: false,
      initialDetent: .medium,
      reduceMotion: false,
      onLaunch: {},
      onOpened: {}
    )
    for _ in 0..<240 where controller.stepFrame(dt: 1.0 / 120.0) == .continue {}
    let restingTop = controller.pose.rect.minY
    controller.beginDrag()
    controller.updateDrag(translationY: 60)
    #expect(controller.isDragging)
    let actionWhileDragging = controller.stepFrame(dt: 1.0 / 120.0)
    #expect(actionWhileDragging == .continue)

    controller.settleInteraction()
    #expect(!controller.isDragging)
    #expect(controller.isOpen)
    var stopped = false
    for _ in 0..<480 where !stopped { stopped = controller.stepFrame(dt: 1.0 / 120.0) == .stop }
    #expect(stopped, "The display link stops once the cancelled drag settles")
    #expect(abs(controller.pose.rect.minY - restingTop) < 1, "It settles back at its medium detent")
    #expect(controller.detent == .medium)
  }

  /// A drag settled from outside (the app going inactive) ignores the rest of
  /// its gesture instead of resuming from the mid-spring top plus the gesture's
  /// whole translation; the next gesture drags normally.
  @MainActor
  @Test func externallySettledDragIgnoresItsGestureUntilRelease() {
    let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    let source = CGRect(x: 20, y: 786, width: 362, height: 56)
    let controller = OnePickerController()
    defer { controller.reset() }
    controller.open(
      sourceRect: source,
      viewport: viewport,
      ceiling: 104,
      recentModelIDs: [],
      hadKeyboard: false,
      initialDetent: .medium,
      reduceMotion: false,
      onLaunch: {},
      onOpened: {}
    )
    for _ in 0..<240 where controller.stepFrame(dt: 1.0 / 120.0) == .continue {}
    let restingTop = controller.pose.rect.minY

    controller.beginDrag()
    controller.updateDrag(translationY: 120)
    controller.settleInteraction()
    #expect(controller.ignoresDragUntilRelease)
    for _ in 0..<6 { _ = controller.stepFrame(dt: 1.0 / 120.0) }
    let midSpringTop = controller.pose.rect.minY
    #expect(midSpringTop > restingTop + 1, "Still springing back")

    controller.updateDrag(translationY: 160)
    #expect(!controller.isDragging, "A stale sample doesn't restart the drag")
    #expect(controller.pose.rect.minY == midSpringTop, "No jump to mid-spring top + 160")

    var dismissed = false
    controller.endDrag(translationY: 400, velocityY: 3000, destinationRect: source) { _ in dismissed = true }
    #expect(!dismissed, "The stale gesture's release doesn't throw the sheet")
    #expect(!controller.ignoresDragUntilRelease)
    #expect(controller.isOpen)

    for _ in 0..<480 where controller.stepFrame(dt: 1.0 / 120.0) == .continue {}
    controller.beginDrag()
    controller.updateDrag(translationY: 30)
    #expect(controller.isDragging, "The next gesture drags")
    #expect(abs(controller.pose.rect.minY - (restingTop + 30)) < 1)
    controller.cancelDrag()
    #expect(!controller.isDragging)
    #expect(!controller.ignoresDragUntilRelease)
  }

  /// A pull-down whose pan is cancelled settles the sheet, and the list calls
  /// the latest callbacks even though `.equatable()` skipped `updateUIView`.
  @MainActor
  @Test func cancelledPullDownSettlesThroughTheLatestCallbacks() {
    final class Log { var entries: [String] = [] }
    let log = Log()
    let actions = OnePickerListActions()
    func refreshed(_ tag: String) -> OnePickerListView {
      OnePickerListView(
        sections: [],
        openGeneration: 1,
        scrollDisabled: false,
        actions: actions.with(
          onPickModel: { _ in },
          onPickLevel: { _, _ in },
          onToggleFavorite: { _ in },
          onToggleShowAllModels: {},
          onBeginSheetDrag: { log.entries.append("\(tag) begin") },
          onUpdateSheetDrag: { dy in log.entries.append("\(tag) update \(Int(dy))") },
          onEndSheetDrag: { dy, vy in log.entries.append("\(tag) end \(Int(dy)) \(Int(vy))") },
          onEdgesChanged: { _ in }
        )
      )
    }
    let first = refreshed("old")
    let coordinator = OnePickerListView.Coordinator(parent: first)
    let second = refreshed("new")
    #expect(first == second, "Only the callbacks changed, so updateUIView is skipped")

    let scroll = PullScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
    scroll.contentSize = CGSize(width: 300, height: 1200)
    scroll.pull.y = 100
    coordinator.scrollViewWillBeginDragging(scroll)
    scroll.pull.y = 110
    scroll.contentOffset.y = -5
    coordinator.scrollViewDidScroll(scroll)
    scroll.pull.fakeState = .cancelled
    coordinator.scrollPanChanged(scroll.pull)
    coordinator.scrollPanChanged(scroll.pull)

    #expect(log.entries == ["new begin", "new update 0", "new end 0 0"])
  }

  // MARK: - Closing onto a Composer That Moved (p143)

  private static let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
  private static let dt: CGFloat = 1.0 / 120.0

  private static func openedSimulation(source: CGRect) -> OnePickerSimulation {
    let metrics = OnePickerSimulation.Metrics(
      viewport: viewport, sourceRect: source, sourceRadius: 28, ceiling: 104, compactHeight: 460,
      sideInset: 8, bottomInset: 8, keyboardGap: 6, keyboardTop: nil
    )
    var sim = OnePickerSimulation(metrics: metrics)
    sim.arm(metrics: metrics, initialDetent: .medium, reduceMotion: false)
    sim.launchOpen(openDuration: 0.35, openBounce: 0.06, widthDuration: 0.25, bottomDuration: 0.267, contentDuration: 0.24)
    for _ in 0..<240 where !sim.step(dt: dt) {}
    return sim
  }

  /// Closing with no keyboard, the controller pins the bottom edge to the live
  /// composer every frame. A composer resting off the destination (the
  /// keyboard came back after the session sheet) used to hold `.closing` and
  /// the 120 Hz display link forever; landing only the bottom left `top` at
  /// the old destination, a tall strip of empty glass that then popped out.
  @Test func closePinnedToComposerRestingOffTargetLandsBothEdgesOnIt() {
    let source = CGRect(x: 20, y: 790, width: 362, height: 56)
    let live = CGRect(x: 20, y: 474, width: 362, height: 56)

    var stuck = Self.openedSimulation(source: source)
    stuck.startClose(to: source, closeDuration: 0.267, contentOutDuration: 0.16)
    for _ in 0..<600 {
      stuck.bottom.value = live.maxY
      stuck.step(dt: Self.dt)
      stuck.bottom.value = live.maxY
    }
    #expect(stuck.phase == .closing, "Value-only pinning spins forever")

    var sim = Self.openedSimulation(source: source)
    sim.startClose(to: source, closeDuration: 0.267, contentOutDuration: 0.16)
    var frames = 0
    var last = sim.drawnFrame().rect
    var lastClosing = last
    var maxStep: CGFloat = 0
    while sim.phase == .closing, frames < 240 {
      sim.pinClosingToComposer(live)
      sim.step(dt: Self.dt)
      if sim.phase == .closing {
        sim.bottom.value = live.maxY
        let rect = sim.drawnFrame().rect
        maxStep = max(maxStep, abs(rect.minY - last.minY))
        last = rect
        lastClosing = rect
      }
      frames += 1
    }
    #expect(sim.phase == .closed, "Close settles once the composer stops (after \(frames) frames)")
    #expect(frames < 120, "Settles within a second at 120 Hz (\(frames) frames)")
    #expect(sim.bottom.value == live.maxY, "Bottom never jumps off the live composer")
    #expect(abs(lastClosing.minY - live.minY) <= 1 && abs(lastClosing.maxY - live.maxY) <= 1,
            "The glass lands on the composer, both edges: \(lastClosing)")
    #expect(maxStep < 30, "Top never jumps as it retargets (largest step \(maxStep) pt)")
  }

  private static func openController(source: CGRect, recents: [String] = [], hadKeyboard: Bool) -> OnePickerController {
    let controller = OnePickerController()
    controller.open(
      sourceRect: source, viewport: viewport, ceiling: 104, recentModelIDs: recents, hadKeyboard: hadKeyboard,
      initialDetent: .medium, reduceMotion: false, onLaunch: {}, onOpened: {}
    )
    for _ in 0..<240 where controller.stepFrame(dt: dt) == .continue {}
    return controller
  }

  /// Closes `controller` while the keyboard changes `framesIn` frames into the
  /// fold, returning the drawn rects of every closing frame.
  private static func closeWhileKeyboardChanges(
    _ controller: OnePickerController,
    to destination: CGRect,
    keyboardEnd: CGRect,
    framesIn: Int = 6
  ) -> [CGRect] {
    controller.close(to: destination, freezeSections: { [] })
    var rects: [CGRect] = []
    var frame = 0
    while controller.simulation.phase == .closing, frame < 480 {
      if frame == framesIn {
        controller.handleKeyboardFrameChange(endScreenFrame: keyboardEnd, duration: 0.25, curveRaw: 7)
      }
      _ = controller.stepFrame(dt: dt)
      if controller.simulation.phase == .closing { rects.append(controller.pose.rect) }
      frame += 1
    }
    return rects
  }

  /// The keyboard leaving mid-close (a second tap outside) or arriving (focus
  /// returning as a sheet leaves) moves the composer; the fold follows it onto
  /// where the composer is headed instead of the edge it left, with no jump.
  @Test func keyboardChangingMidCloseRetargetsTheFoldOntoTheComposer() {
    let keyboardUp = CGRect(x: 20, y: 474, width: 362, height: 56)
    let dropping = Self.openController(source: keyboardUp, hadKeyboard: true)
    defer { dropping.reset() }
    let resting = dropping.restingBottomComposer
    #expect(resting.maxY > keyboardUp.maxY + 200)
    let dropRects = Self.closeWhileKeyboardChanges(
      dropping, to: keyboardUp, keyboardEnd: CGRect(x: 0, y: 874, width: 402, height: 336)
    )
    #expect(dropping.simulation.phase == .closed)
    #expect(dropping.simulation.metrics.sourceRect == resting, "The fold lands on the resting composer")
    if let final = dropRects.last {
      #expect(abs(final.maxY - resting.maxY) <= 1 && abs(final.minY - resting.minY) <= 1, "Last closing frame \(final)")
    }
    let dropSteps = zip(dropRects, dropRects.dropFirst()).map { max(abs($1.minY - $0.minY), abs($1.maxY - $0.maxY)) }
    #expect((dropSteps.max() ?? 0) < 30, "No frame jumps (\(dropSteps.max() ?? 0) pt)")

    let atRest = CGRect(x: 20, y: 790, width: 362, height: 56)
    let rising = Self.openController(source: atRest, hadKeyboard: false)
    defer { rising.reset() }
    let keyboard = CGRect(x: 0, y: 538, width: 402, height: 336)
    _ = Self.closeWhileKeyboardChanges(rising, to: atRest, keyboardEnd: keyboard)
    #expect(rising.simulation.phase == .closed)
    let gap = rising.simulation.metrics.keyboardGap
    #expect(abs(rising.simulation.metrics.sourceRect.maxY - (keyboard.minY - gap)) <= 0.5,
            "The fold lands above the keyboard: \(rising.simulation.metrics.sourceRect)")
  }

  /// Steps a close while a stand-in composer probe follows the keyboard:
  /// `notifyAt` frames in, the keyboard notification lands and the composer
  /// starts toward `composerEnd` two frames later, the way a presentation
  /// layer trails the notification. Returns each closing frame's glass,
  /// composer and close destination.
  private static func closeFollowingComposer(
    _ controller: OnePickerController,
    from start: CGRect,
    to composerEnd: CGRect,
    keyboardEnd: CGRect,
    notifyAt: Int,
    close: () -> Void
  ) -> [(glass: CGRect, composer: CGRect, destination: CGRect)] {
    let composer = ComposerTrack(start)
    controller.composerRectSource = { composer.rect }
    close()
    var frames: [(glass: CGRect, composer: CGRect, destination: CGRect)] = []
    var frame = 0
    while controller.simulation.phase == .closing, frame < 480 {
      if frame == notifyAt {
        controller.handleKeyboardFrameChange(endScreenFrame: keyboardEnd, duration: 0.25, curveRaw: 7)
        composer.move(to: composerEnd, after: 2)
      }
      composer.tick()
      _ = controller.stepFrame(dt: dt)
      if controller.simulation.phase == .closing {
        frames.append((controller.pose.rect, composer.rect, controller.simulation.metrics.sourceRect))
      }
      frame += 1
    }
    return frames
  }

  private static func expectLandsOnComposer(
    _ controller: OnePickerController,
    _ frames: [(glass: CGRect, composer: CGRect, destination: CGRect)],
    composerEnd: CGRect,
    neverReturnsTo stale: CGRect,
    after notifyAt: Int
  ) {
    #expect(controller.simulation.phase == .closed, "Close settles (keyboard at frame \(notifyAt))")
    #expect(abs(controller.simulation.metrics.sourceRect.minY - composerEnd.minY) <= 0.5,
            "Lands on the composer: \(controller.simulation.metrics.sourceRect)")
    for (index, frame) in frames.enumerated() where index >= notifyAt {
      #expect(abs(frame.destination.minY - stale.minY) > 1,
              "Frame \(index) went back to the edge the composer left (keyboard at frame \(notifyAt))")
    }
    for (index, frame) in frames.enumerated() {
      #expect(frame.glass.minY <= frame.composer.minY + 8,
              "Frame \(index): glass top \(frame.glass.minY) detached below the composer at \(frame.composer.minY)")
    }
    let steps = zip(frames, frames.dropFirst()).map { abs($1.glass.minY - $0.glass.minY) }
    #expect((steps.max() ?? 0) < 30, "Top never jumps (\(steps.max() ?? 0) pt)")
  }

  /// With the composer probe attached: the composer has rested on the close's
  /// edge, then the keyboard rises. Rest counted before the retarget, read off
  /// a presentation layer that hasn't moved yet, used to land the fold back
  /// on the edge the composer was leaving.
  @Test func keyboardRisingAfterTheComposerRestedFollowsTheLiveComposer() {
    let atRest = CGRect(x: 20, y: 790, width: 362, height: 56)
    let keyboard = CGRect(x: 0, y: 538, width: 402, height: 336)
    let controller = Self.openController(source: atRest, hadKeyboard: false)
    defer { controller.reset() }
    let maxY = keyboard.minY - controller.simulation.metrics.keyboardGap
    let composerEnd = CGRect(x: atRest.minX, y: maxY - atRest.height, width: atRest.width, height: atRest.height)
    let frames = Self.closeFollowingComposer(
      controller, from: atRest, to: composerEnd, keyboardEnd: keyboard, notifyAt: 6
    ) { controller.close(to: atRest, freezeSections: { [] }) }
    Self.expectLandsOnComposer(controller, frames, composerEnd: composerEnd, neverReturnsTo: atRest, after: 6)
  }

  /// A close handing the keyboard back waits up to 75 ms for it. The composer
  /// sits still meanwhile, which used to count as rest and move the
  /// destination onto it, so a notification 4–8 frames in sent the fold down
  /// to the bottom edge while the composer rose.
  @Test func lateKeyboardDuringTheCloseSyncWaitStillRidesToTheKeyboardComposer() {
    let atRest = CGRect(x: 20, y: 804, width: 362, height: 56)
    let keyboardUp = CGRect(x: 20, y: 474, width: 362, height: 56)
    let keyboard = CGRect(x: 0, y: 536, width: 402, height: 338)
    for notifyAt in 4...8 {
      let controller = Self.openController(source: atRest, hadKeyboard: false)
      defer { controller.reset() }
      let frames = Self.closeFollowingComposer(
        controller, from: atRest, to: keyboardUp, keyboardEnd: keyboard, notifyAt: notifyAt
      ) { controller.close(to: keyboardUp, matchingKeyboardSpring: true, freezeSections: { [] }) }
      Self.expectLandsOnComposer(controller, frames, composerEnd: keyboardUp, neverReturnsTo: atRest, after: 0)
    }
  }

  /// A reopen mid-close starts from what's on screen: the last close's frozen
  /// rows and recents go, and the composer it returns to follows the keyboard
  /// as it is now.
  @Test func reopeningMidCloseDropsTheLastClosesState() {
    let keyboardUp = CGRect(x: 20, y: 474, width: 362, height: 56)
    let atRest = CGRect(x: 20, y: 790, width: 362, height: 56)
    let controller = Self.openController(source: keyboardUp, recents: ["a"], hadKeyboard: true)
    defer { controller.reset() }
    #expect(controller.openedFromComposer == keyboardUp)

    controller.restoresComposerFocus = false
    controller.close(to: atRest, freezeSections: { [] })
    for _ in 0..<4 { _ = controller.stepFrame(dt: Self.dt) }
    #expect(controller.simulation.phase == .closing)
    #expect(controller.frozenSections != nil)

    controller.open(
      sourceRect: atRest, viewport: Self.viewport, ceiling: 104, recentModelIDs: ["b"], hadKeyboard: false,
      initialDetent: .medium, reduceMotion: false, onLaunch: {}, onOpened: {}
    )
    #expect(controller.frozenSections == nil)
    #expect(controller.recentsAtOpen == ["b"])
    #expect(controller.openedFromComposer == atRest, "No keyboard now, so it returns to the resting composer")

    controller.close(to: atRest, freezeSections: { [] })
    for _ in 0..<4 { _ = controller.stepFrame(dt: Self.dt) }
    controller.open(
      sourceRect: atRest, viewport: Self.viewport, ceiling: 104, recentModelIDs: ["b"], hadKeyboard: false,
      restoresFocusTo: keyboardUp, initialDetent: .medium, reduceMotion: false, onLaunch: {}, onOpened: {}
    )
    #expect(controller.openedFromComposer == keyboardUp, "It owes the keyboard back, so it returns above it")
    #expect(controller.restoresComposerFocus)
  }

  /// Focus handed back while the session sheet leaves: UIKit refuses it, so
  /// the field's focus state must not claim it and the sheet's `onDismiss`
  /// tries again.
  @Test func focusRestoreRefusedWhileTheSessionSheetLeavesWaitsForItsDismiss() throws {
    let hosted = try TestWindowHost(Color.clear)
    defer { hosted.close() }
    let gate = FocusGate()
    let field = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
    field.delegate = gate
    hosted.host.view.addSubview(field)
    defer {
      field.resignFirstResponder()
      field.removeFromSuperview()
    }

    gate.accepts = false
    #expect(MessageFieldFocusHandback.attempt(field, sessionSheetDismissing: true) == .deferredToSheetDismiss)
    #expect(MessageFieldFocusHandback.attempt(field, sessionSheetDismissing: false) == .refused)
    #expect(!field.isFirstResponder)

    gate.accepts = true
    #expect(MessageFieldFocusHandback.attempt(field, sessionSheetDismissing: true) == .raised)
    #expect(field.isFirstResponder)
  }
}

/// A composer probe's presentation rect: still until `move`, then a 30-frame
/// smoothstep that starts `after` frames late.
private final class ComposerTrack {
  private(set) var rect: CGRect
  private var from = CGRect.zero
  private var to = CGRect.zero
  private var frame = 0
  private var delay = Int.max

  init(_ rect: CGRect) { self.rect = rect }

  func move(to end: CGRect, after frames: Int) {
    from = rect
    to = end
    frame = 0
    delay = frames
  }

  func tick() {
    frame += 1
    guard frame > delay else { return }
    let t = min(1, CGFloat(frame - delay) / 30)
    let eased = t * t * (3 - 2 * t)
    rect = CGRect(x: from.minX, y: from.minY + (to.minY - from.minY) * eased, width: from.width, height: from.height)
  }
}

private final class FocusGate: NSObject, UITextViewDelegate {
  var accepts = false
  func textViewShouldBeginEditing(_: UITextView) -> Bool { accepts }
}


private final class PullPan: UIPanGestureRecognizer {
  var y: CGFloat = 0
  var fakeState: UIGestureRecognizer.State = .changed
  override var state: UIGestureRecognizer.State {
    get { fakeState }
    set { fakeState = newValue }
  }
  override func location(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: y) }
  override func velocity(in view: UIView?) -> CGPoint { .zero }
}

private final class PullScrollView: UIScrollView {
  let pull = PullPan()
  override var isTracking: Bool { true }
  override var panGestureRecognizer: UIPanGestureRecognizer { pull }
}
