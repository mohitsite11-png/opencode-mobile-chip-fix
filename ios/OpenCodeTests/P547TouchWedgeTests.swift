import ComposableArchitecture
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import OpenCode

/// p547: after a subagent, the parent's transcript stops scrolling until the
/// session changes. Every scroll pan on the card waits for the back pan and
/// the drawer's pan to fail, so either one left mid-gesture blocks them all.
@MainActor
@Suite(.serialized) struct P547TouchWedgeTests {
  /// A view in a real window, for recognizers to live on.
  private final class Stage {
    let window: UIWindow
    let view = UIView()

    init() throws {
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      let root = UIViewController()
      window.rootViewController = root
      window.isHidden = false
      view.frame = window.bounds
      root.view.addSubview(view)
    }

    func close() {
      window.isHidden = true
      window.rootViewController = nil
    }
  }

  /// The audit behind p547 held that UIKit ignores `.failed` from `.began`
  /// or `.changed`, wedging a pan that fails after a second finger reset
  /// it. It doesn't: the pan fails, so the next touch starts clean.
  @Test func failingAGestureThatAlreadyBeganFailsIt() throws {
    let stage = try Stage()
    defer { stage.close() }
    let pan = BackPanGestureRecognizer(target: nil, action: nil)
    stage.view.addGestureRecognizer(pan)
    pan.state = .began
    pan.state = .changed
    pan.state = .failed
    #expect(pan.state == .failed, "state \(pan.state.rawValue)")
  }

  /// Were the back pan ever left mid-gesture with nothing to go back from,
  /// the next touch ends it rather than leave every scroll pan waiting.
  @Test func wedgedBackPanEndsOnTheNextTouch() throws {
    let stage = try Stage()
    defer { stage.close() }
    let pan = BackPanGestureRecognizer(target: nil, action: nil)
    stage.view.addGestureRecognizer(pan)
    pan.isActive = { false }
    pan.state = .began
    pan.state = .changed
    pan.touchesBegan([], with: UIEvent())
    #expect(pan.state != .began && pan.state != .changed)
  }

  /// The same for the drawer's pan, under a pushed subagent.
  @Test func wedgedDrawerPanEndsOnTheNextTouch() throws {
    let stage = try Stage()
    defer { stage.close() }
    let pan = DirectionalPanGestureRecognizer(target: nil, action: nil)
    stage.view.addGestureRecognizer(pan)
    pan.isContentPushed = { true }
    pan.state = .began
    pan.state = .changed
    pan.touchesBegan([], with: UIEvent())
    #expect(pan.state != .began && pan.state != .changed)
  }

  /// A recognizer on the settled page's own view, left mid-gesture with no
  /// touches, is released like one between the page and the list.
  @Test func recognizerStrandedOnThePageItselfIsReset() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let stuck = StrandedRecognizer()
    page.page.addGestureRecognizer(stuck)
    stuck.strand()
    let watches = TranscriptTouchSafety.recoveries(for: page.controller)
    for second in 0...3 { watches.forEach { $0.sample(now: Double(second)) } }
    #expect(stuck.state != .began && stuck.state != .changed)
  }

  /// A recognizer already mid-gesture when the finger came down didn't take
  /// this drag: the drag is still followed, ends dead, and expedites.
  @Test func recognizerStuckBeforeTheTouchDoesNotHideADeadDrag() throws {
    let page = try TranscriptPage()
    defer { page.close() }
    let point = CGPoint(x: 200, y: 400)
    let expedited = LockIsolated(0)
    let safety = withDependencies {
      $0.touchRecovery.expedite = { _ in expedited.withValue { $0 += 1 } }
    } operation: { TranscriptTouchSafety() }
    safety.register(page.controller)
    let catcher = UIView(frame: page.page.bounds)
    page.page.addSubview(catcher)
    let stuck = StrandedRecognizer()
    page.page.addGestureRecognizer(stuck)
    stuck.strand()
    #expect(safety.began(at: point, hit: catcher, in: page.window, time: 1, recognizers: [stuck]))
    #expect(safety.moved(to: CGPoint(x: point.x, y: point.y - 60), in: page.window, recognizers: [stuck]))
    safety.ended(at: CGPoint(x: point.x, y: point.y - 100), in: page.window, cancelled: false, time: 1)
    #expect(expedited.value == 1)
  }
}
