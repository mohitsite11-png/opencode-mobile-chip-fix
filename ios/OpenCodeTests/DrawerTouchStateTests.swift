import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// The drawer's card never keeps a pose or touch state nothing will undo
/// (p282: a transcript that won't scroll until another session opens).
/// Serialized: every case shares the app's one scene.
@MainActor
@Suite(.serialized)
struct DrawerTouchStateTests {
  @Test func leavingCatchUpForTheSessionGivesEveryPageItsTouchesBack() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    let stack = drawer.pageStack!
    stack.reducedMotion = true
    stack.update([.init(id: 1, view: AnyView(Color.blue))])
    stack.finishTransition()
    // Catch Up opens from the open drawer, which took the card's touches.
    drawer.setPresented(true, animated: false)
    #expect(!stack.topView.isUserInteractionEnabled)
    drawer.updateCatchUp(Self.stage(), animated: false)
    drawer.updateCatchUp(nil, animated: false)
    #expect(drawer.cardView.transform.tx == 0)
    #expect(stack.topView.isUserInteractionEnabled, "the page on top takes touches as soon as the session shows")
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(!drawer.drawerTouchRecovery.sample(now: 1.01), "nothing is left for the net to release")
  }

  @Test func aDrawerOpenedBeforeItHadAWidthLandsOpenOnceItHasOne() throws {
    let fixture = try Fixture(width: 0, isPresented: true)
    defer { fixture.close() }
    let drawer = fixture.drawer
    drawer.update(content: .clear, drawer: .clear, chrome: .clear, preview: { _ in .clear }, width: 300, reducedMotion: true)
    #expect(drawer.isPresented)
    #expect(drawer.cardView.transform.tx == 300, "the card is drawn where the model says it rests")
    #expect(drawer.dimmingView.isUserInteractionEnabled)
    drawer.setPresented(false, animated: false)
    #expect(drawer.pageStack.topView.isUserInteractionEnabled)
  }

  @Test func aShutCardLeftAjarWithNothingMovingItSettlesShut() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    // A settle or drag that never landed: shut in the model, drawn ajar.
    drawer.setContentTouches(false)
    drawer.apply(offset: 12)
    #expect(drawer.dimmingView.isUserInteractionEnabled, "the scrim takes the card's touches")
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(drawer.drawerTouchRecovery.sample(now: 1.01))
    #expect(drawer.cardView.transform.tx == 0)
    #expect(!drawer.dimmingView.isUserInteractionEnabled)
    #expect(drawer.pageStack.topView.isUserInteractionEnabled)
  }

  @Test func openInTheModelButDrawnShutAndStillIsReleasedShut() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    var presentations: [Bool] = []
    drawer.onPresentationChanged = { presentations.append($0) }
    drawer.setPresented(true, animated: false)
    drawer.apply(offset: 0)
    #expect(!drawer.pageStack.topView.isUserInteractionEnabled)
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(drawer.drawerTouchRecovery.sample(now: 1.01))
    #expect(!drawer.isPresented)
    #expect(presentations == [false], "Home hears the drawer is shut, as the reader sees it")
    #expect(drawer.pageStack.topView.isUserInteractionEnabled)
  }

  @Test func anOpenDrawerDrawnOpenStaysTheReaders() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let drawer = fixture.drawer
    drawer.setPresented(true, animated: false)
    #expect(!drawer.drawerTouchRecovery.sample(now: 0))
    #expect(!drawer.drawerTouchRecovery.sample(now: 20))
    #expect(drawer.isPresented)
    #expect(drawer.cardView.transform.tx == 300)
  }

  @Test func aBackDragCaughtMidPopLetsThePopLand() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let stack = fixture.drawer.pageStack!
    stack.reducedMotion = true
    stack.update([.init(id: 1, view: AnyView(Color.blue))])
    stack.finishTransition()
    var popped: [Int] = []
    stack.onPopped = { popped.append($0) }
    #expect(stack.popTop())
    // A finger already down as the pop began is recognized only now.
    stack.backPan(.began, translation: 0)
    stack.backPan(.ended, translation: 0)
    stack.finishTransition()
    #expect(stack.depth == 0, "the pop lands; the page never stays on top")
    #expect(popped == [0])
    #expect(stack.topView === fixture.drawer.contentHost.view)
    stack.update([.init(id: 2, view: AnyView(Color.blue))])
    stack.finishTransition()
    #expect(stack.popTop(), "the next back works")
    stack.finishTransition()
    #expect(stack.depth == 0)
  }

  private static func stage() -> CatchUpStage {
    CatchUpStage(queue: ["a", "b"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {})
  }

  private struct Fixture {
    let drawer: SessionDrawerViewController<Color, Color, Color, Color>
    let window: UIWindow
    init(width: CGFloat = 300, isPresented: Bool = false) throws {
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      drawer = SessionDrawerViewController(content: .clear, drawer: .clear, chrome: .clear, preview: { _ in .clear }, width: width, reducedMotion: true, isPresented: isPresented)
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
