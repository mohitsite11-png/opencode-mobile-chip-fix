import SwiftUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import OpenCode

/// Serialized: the drawer, browser and sheet cases share the app's one scene.
@MainActor
@Suite(.serialized)
struct TouchRecoveryTests {
  @Test func graceBelongsToTheSameOwnerFaultAndResetsOnLegitimateBlocking() {
    let first = UIView(), second = UIView()
    var fault: TouchRecovery.Fault? = .init(.closed, first)
    var releases = 0
    let watch = TouchRecovery(owner: .plusMenu, inspect: { fault }, release: { releases += 1; fault = nil })
    #expect(!watch.sample(now: 0))
    #expect(!watch.sample(now: 1))
    fault = .init(.closed, second)
    #expect(!watch.sample(now: 1.1))
    fault = nil // a newly opened menu legitimately owns touches
    #expect(!watch.sample(now: 2))
    fault = .init(.closed, second)
    #expect(!watch.sample(now: 3))
    #expect(watch.sample(now: 4.01))
    #expect(!watch.sample(now: 10))
    #expect(releases == 1)
    fault = .init(.closed, first)
    #expect(!watch.sample(now: 11))
    watch.reset() // background/foreground starts a fresh grace period
    #expect(!watch.sample(now: 100))
    #expect(!watch.sample(now: 101))
    #expect(watch.sample(now: 101.01))
  }

  @Test func aFaultThatComesStraightBackBacksOffInsteadOfLooping() {
    let holder = UIView()
    var inspected = 0
    var releases = 0
    let watch = TouchRecovery(owner: .drawer, inspect: { inspected += 1; return .init(.disabled, holder) }, release: { releases += 1 })
    #expect(!watch.sample(now: 0))
    #expect(watch.sample(now: 1.01))
    // The first release waits 2 s, untouched, before the grace starts again.
    inspected = 0
    #expect(!watch.sample(now: 2))
    #expect(!watch.sample(now: 3))
    #expect(inspected == 0)
    #expect(!watch.sample(now: 3.02))
    #expect(watch.sample(now: 4.03))
    // The second waits 4 s, the third 8 s, up to a minute.
    #expect(!watch.sample(now: 8.02))
    #expect(inspected == 2)
    #expect(!watch.sample(now: 8.04))
    #expect(watch.sample(now: 9.05))
    #expect(!watch.sample(now: 17.04))
    #expect(!watch.sample(now: 17.06))
    #expect(watch.sample(now: 18.07))
    #expect(releases == 4)
    #expect(TouchRecovery.backoff(after: 10) == 60)
    // Five quiet minutes forgive the streak.
    #expect(!watch.sample(now: 400))
    #expect(watch.sample(now: 401.01))
    #expect(!watch.sample(now: 403.03))
    #expect(watch.sample(now: 404.04))
  }

  @Test func slowMotionCannotStretchTheBackoffOrTheGrace() {
    let holder = UIView()
    var releases = 0
    let watch = TouchRecovery(owner: .drawer, inspect: { .init(.disabled, holder) }, release: { releases += 1 })
    // At 0.1× animation time crawls; the backoff still runs in real seconds.
    #expect(!watch.sample(now: 0, wall: 0))
    #expect(watch.sample(now: 1.01, wall: 1.01))
    #expect(!watch.sample(now: 1.2, wall: 3.02))
    #expect(!watch.sample(now: 1.3, wall: 5))
    // The grace is one animation second, but never more than four real ones.
    #expect(watch.sample(now: 1.45, wall: 7.1))
    #expect(releases == 2)
  }

  @Test func deadDragExpeditesOnlyAFaultStandingBeforeTheTouch() {
    let holder = UIView()
    var releases = 0
    var grace = TouchRecovery.Fault.Grace.animation
    let watch = TouchRecovery(owner: .transcript, inspect: { .init(.disabled, holder, grace: grace) }, release: { releases += 1 })
    #expect(!watch.sample(now: 10, wall: 10))
    #expect(!watch.expedite(touchBegan: 9.9, now: 10.3, wall: 10.3), "The fault came after the finger")
    #expect(watch.expedite(touchBegan: 10.1, now: 10.3, wall: 10.3))
    #expect(releases == 1)
    // Inside its backoff a dead drag changes nothing.
    #expect(!watch.expedite(touchBegan: 10.4, now: 11, wall: 11))
    // A hard deadline holds against a dead drag.
    grace = .wall(3)
    #expect(!watch.sample(now: 20, wall: 20))
    #expect(!watch.expedite(touchBegan: 21, now: 22, wall: 22))
    #expect(watch.expedite(touchBegan: 21, now: 23.1, wall: 23.1))
    #expect(releases == 2)
  }

  /// A sampler with a hand-driven clock and timer.
  private final class SamplerRig {
    var wall: TimeInterval = 0
    var starts = 0, stops = 0
    var tick: (@MainActor @Sendable () -> Void)?
    lazy var sampler = TouchRecoverySampler(clock: { [unowned self] in (self.wall, self.wall) }, schedule: { [unowned self] tick in
      self.starts += 1
      self.tick = tick
      return { [unowned self] in self.stops += 1; self.tick = nil }
    })

    /// Runs the timer until it stops or `until`, as the run loop would.
    func run(until end: TimeInterval) {
      while let tick, wall < end {
        wall += TouchRecoverySampler.interval
        tick()
      }
    }
  }

  /// Leaving the app (its last touch, the keyboard hiding) arms nothing in
  /// the background; coming back arms it again.
  @Test func samplerNeverTicksInTheBackground() {
    let rig = SamplerRig()
    let watch = TouchRecovery(owner: .drawer, inspect: { nil }, release: {})
    rig.sampler.add(watch)
    rig.sampler.touched()
    #expect(rig.sampler.isRunning)
    rig.sampler.enteredBackground()
    #expect(!rig.sampler.isRunning)
    let ticks = rig.sampler.ticks
    rig.sampler.arm()
    rig.sampler.touched()
    rig.sampler.expedite(touchBegan: 0)
    rig.run(until: 60)
    #expect(!rig.sampler.isRunning)
    #expect(rig.sampler.ticks == ticks)
    #expect((rig.starts, rig.stops) == (1, 1))
    rig.sampler.enteringForeground()
    rig.sampler.arm()
    #expect(rig.sampler.isRunning)
    #expect(rig.starts == 2)
  }

  @Test func samplerSleepsOnceItsWindowPassesQuietly() {
    let rig = SamplerRig()
    var inspected = 0
    let watch = TouchRecovery(owner: .drawer, inspect: { inspected += 1; return nil }, release: {})
    rig.sampler.add(watch)
    #expect(rig.sampler.isRunning)
    rig.run(until: 60)
    #expect(!rig.sampler.isRunning, "At rest the sampler stops: 0 Hz")
    #expect(rig.wall <= TouchRecoverySampler.window + TouchRecoverySampler.interval)
    #expect(rig.sampler.ticks == Int((TouchRecoverySampler.window / TouchRecoverySampler.interval).rounded()))
    #expect((rig.starts, rig.stops) == (1, 1))
    // A minute at rest costs nothing.
    let quiet = rig.sampler.ticks
    rig.wall += 60
    #expect(rig.sampler.ticks == quiet && inspected == quiet)
    // A transition arms a fresh window, and arming again only extends it.
    rig.sampler.arm()
    rig.sampler.arm()
    #expect(rig.starts == 2)
    rig.run(until: rig.wall + 60)
    #expect(!rig.sampler.isRunning)
    #expect(rig.stops == 2)
  }

  @Test func samplerStaysAwakeUntilAStandingFaultIsReleasedAndItsBackoffEnds() {
    let rig = SamplerRig()
    let holder = UIView()
    var fault: TouchRecovery.Fault?
    var releases = 0
    let watch = TouchRecovery(owner: .drawer, inspect: { fault }, release: { releases += 1; fault = nil })
    rig.sampler.add(watch)
    rig.run(until: 3)
    // A fault born late in the window keeps it open past the window's end.
    fault = .init(.disabled, holder)
    rig.run(until: 4.9)
    #expect(releases == 1, "Released a second after it was first seen")
    #expect(rig.sampler.isRunning)
    rig.run(until: 6)
    #expect(rig.sampler.isRunning, "Past its window but backing off: a fault that comes straight back is still watched")
    rig.run(until: 60)
    #expect(!rig.sampler.isRunning)
    #expect(rig.wall <= 4.5 + TouchRecovery.backoff(after: 1) + TouchRecoverySampler.interval)
  }

  @Test func aTouchOnAnIdleSamplerSeesAStandingFaultAtOnce() {
    let rig = SamplerRig()
    let holder = UIView()
    var fault: TouchRecovery.Fault?
    var releases = 0
    let watch = TouchRecovery(owner: .transcript, inspect: { fault }, release: { releases += 1; fault = nil })
    rig.sampler.add(watch)
    rig.run(until: 60)
    #expect(!rig.sampler.isRunning)
    // Stranded while nothing was sampling; the finger finds it.
    fault = .init(.disabled, holder)
    rig.wall = 100
    rig.sampler.touched()
    #expect(rig.sampler.isRunning)
    rig.wall = 100.3
    rig.sampler.expedite(touchBegan: 100)
    #expect(releases == 1, "Seen when the finger came down, so a dead drag releases it")
  }

  @Test func closedDrawerRecoversAncestorAndScrimButOpenDrawerKeepsOwnership() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    drawer.setContentTouches(false)
    drawer.dimmingView.isUserInteractionEnabled = true
    drawer.isCardMoving = true // lost settle completion at the closed pose
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(drawer.drawerTouchRecovery.sample(now: 1.01))
    #expect(drawer.pageStack.topView.isUserInteractionEnabled)
    #expect(!drawer.dimmingView.isUserInteractionEnabled)
    #expect(!drawer.isCardMoving)
    drawer.setPresented(true, animated: false)
    #expect(!drawer.drawerTouchRecovery.sample(now: 2))
    #expect(!drawer.drawerTouchRecovery.sample(now: 20))
    #expect(drawer.dimmingView.isUserInteractionEnabled)
  }

  @Test func catchUpLeftoverChromeAndCardGateRecoverAfterExit() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    drawer.cardView.isUserInteractionEnabled = false
    drawer.chromeHost.view.isHidden = false
    drawer.chromeHost.view.alpha = 0
    #expect(!drawer.catchUpTouchRecovery.sample(now: 0))
    #expect(drawer.catchUpTouchRecovery.sample(now: 1.01))
    #expect(drawer.cardView.isUserInteractionEnabled)
    #expect(drawer.chromeHost.view.isHidden)
  }

  @Test func pushedPageTouchesBelongToTheDrawerNotTheBrowserStack() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    let stack = drawer.pageStack!
    stack.reducedMotion = true
    stack.update([.init(id: 1, view: AnyView(Color.blue))])
    stack.finishTransition()
    let top = stack.topView
    top.isUserInteractionEnabled = false
    #expect(!stack.touchRecovery.sample(now: 0))
    #expect(!stack.touchRecovery.sample(now: 5), "One owner per fault, so the log names it")
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(drawer.drawerTouchRecovery.sample(now: 1.01))
    #expect(top.isUserInteractionEnabled)
    #expect(stack.depth == 1, "An open browser is not dismissed to expose the transcript")
    stack.update([])
    stack.finishTransition()
  }

  @Test func browserStackLandsAPopWhosePageHasAlreadyLeft() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let stack = fixture.drawer.pageStack!
    stack.reducedMotion = true
    stack.update([.init(id: 1, view: AnyView(Color.blue))])
    stack.finishTransition()
    #expect(!stack.touchRecovery.sample(now: 0), "A page at rest is the reader's")
    #expect(stack.popTop())
    // The fade's completion never arrives: the page is gone but still on top.
    stack.topView.isHidden = true
    #expect(stack.depth == 1)
    #expect(!stack.touchRecovery.sample(now: 1))
    #expect(!stack.touchRecovery.sample(now: 2))
    #expect(stack.touchRecovery.sample(now: 2.01))
    #expect(stack.depth == 0)
    #expect(stack.topView === fixture.drawer.contentHost.view)
  }

  @Test func browserPopStillOnScreenKeepsItsTransition() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let stack = fixture.drawer.pageStack!
    stack.reducedMotion = true
    stack.update([.init(id: 1, view: AnyView(Color.blue))])
    stack.finishTransition()
    stack.reducedMotion = false
    #expect(stack.popTop())
    #expect(!stack.touchRecovery.sample(now: 0))
    #expect(!stack.touchRecovery.sample(now: 5))
    #expect(stack.depth == 1)
  }

  /// Scroll views wait for the card's back pan and the drawer's pan to fail;
  /// one left mid-gesture with no finger down stops every transcript on the
  /// card scrolling, and the transcript's own watch leaves both to their owners.
  @Test func p547StrandedBackPanAndDrawerPanAreCancelled() throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    let back = drawer.pageStack.pan
    let pan = try #require(drawer.panRecognizer)
    #expect(!drawer.pageStack.backPanRecovery.sample(now: 0), "A pan at rest is healthy")
    #expect(!drawer.drawerPanTouchRecovery.sample(now: 0))
    back.state = .began
    pan.state = .began
    #expect(back.numberOfTouches == 0 && pan.numberOfTouches == 0)
    #expect(!drawer.pageStack.backPanRecovery.sample(now: 1))
    #expect(!drawer.drawerPanTouchRecovery.sample(now: 1))
    #expect(drawer.pageStack.backPanRecovery.sample(now: 2.01))
    #expect(drawer.drawerPanTouchRecovery.sample(now: 2.01))
    #expect(back.state != .began && back.state != .changed && back.isEnabled)
    #expect(pan.state != .began && pan.state != .changed && pan.isEnabled)
  }

  @Test func sheetRecoveryRecognizesOnlyAnInvisibleUncoveredPresentation() async throws {
    let fixture = try DrawerFixture()
    defer { fixture.close() }
    let sheet = UIViewController()
    sheet.view.backgroundColor = .white
    fixture.drawer.present(sheet, animated: false)
    defer { sheet.dismiss(animated: false) }
    #expect(await eventually { sheet.transitionCoordinator == nil && sheet.view.window != nil })
    #expect(!TranscriptTouchSafety.isInvisiblePresentation(sheet))
    sheet.view.alpha = 0
    // Judged on what's drawn, so only once the change has committed.
    #expect(await eventually { TranscriptTouchSafety.isInvisiblePresentation(sheet) })
    #expect(TranscriptTouchSafety.topPresentation(from: fixture.drawer) === sheet)
  }

  @Test func recoveredSwiftUISheetClearsItsBindingAndOpensAgain() async throws {
    let fixture = try SheetFixture()
    defer { fixture.close() }
    fixture.model.isPresented = true
    let sheet = try #require(await fixture.presented())
    sheet.view.alpha = 0
    #expect(await eventually { TranscriptTouchSafety.isInvisiblePresentation(sheet) })
    TranscriptTouchSafety.dismiss(sheet)
    #expect(await eventually { fixture.host.presentedViewController == nil })
    #expect(await eventually { !fixture.model.isPresented })
    #expect(await eventually { fixture.model.dismissals == 1 })
    fixture.model.isPresented = true
    #expect(await fixture.presented() != nil)
    #expect(fixture.model.dismissals == 1)
  }

  @Observable final class SheetModel {
    var isPresented = false
    var dismissals = 0
  }

  private struct SheetHost: View {
    @Bindable var model: SheetModel
    var body: some View {
      Color.clear.sheet(isPresented: $model.isPresented, onDismiss: { model.dismissals += 1 }) { Color.white }
    }
  }

  private struct SheetFixture {
    let model = SheetModel()
    let host: UIHostingController<SheetHost>
    let window: UIWindow
    init() throws {
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      host = UIHostingController(rootView: SheetHost(model: model))
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      window.rootViewController = host
      window.isHidden = false
      host.view.layoutIfNeeded()
    }
    func presented() async -> UIViewController? {
      guard await eventually(wallClock: true, { host.presentedViewController?.transitionCoordinator == nil && host.presentedViewController?.view.window != nil }) else { return nil }
      return host.presentedViewController
    }
    func close() {
      host.presentedViewController?.dismiss(animated: false)
      window.isHidden = true
      window.rootViewController = nil
    }
  }

  private struct DrawerFixture {
    let drawer: SessionDrawerViewController<Color, Color, Color, Color>
    let window: UIWindow
    init() throws {
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      drawer = SessionDrawerViewController(content: .clear, drawer: .clear, chrome: .clear, preview: { _ in .clear }, width: 300, reducedMotion: true, isPresented: false)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      window.rootViewController = drawer
      window.isHidden = false
      drawer.view.layoutIfNeeded()
    }
    func close() {
      drawer.finishModeTransition()
      drawer.pageStack.finishTransition()
      drawer.setPresented(false, animated: false)
      window.isHidden = true
      window.rootViewController = nil
    }
  }
}
