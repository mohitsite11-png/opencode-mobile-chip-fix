import SwiftUI
import Testing
import UIKit

@testable import OpenCode

/// The drawer's time reveal always lets go: however its pan ends, is cut
/// short or stops reporting, the rows get `.ended` and slide home, so the
/// times never stay showing (Aiden, v0.523.2: a second finger mid reveal
/// left every row slid with its time, the drawer opening that way after).
@MainActor
struct DrawerRevealReleaseTests {
  private final class Harness {
    let controller: SessionDrawerViewController<Color, Color, Color, Color>
    let window: UIWindow
    let reveal = DrawerTimeReveal()
    var phases: [DrawerRevealPhase] = []

    init() throws {
      controller = SessionDrawerViewController(
        content: Color.white, drawer: Color.black, chrome: Color.gray,
        preview: { _ in Color.white }, width: 330, reducedMotion: false, isPresented: true
      )
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
      window.rootViewController = controller
      window.makeKeyAndVisible()
      controller.view.layoutIfNeeded()
      controller.onReveal = { [unowned self] phase in
        phases.append(phase)
        reveal.update(phase, reach: 76, reducedMotion: false)
      }
    }

    var card: CGFloat { controller.cardView.transform.tx }

    func close() {
      controller.onReveal = { _ in }
      controller.finishModeTransition()
      controller.setPresented(false, animated: false)
      window.rootViewController = nil
      window.isHidden = true
    }
  }

  /// A pan whose state, translation and kind the test sets.
  private final class ScriptedPan: DirectionalPanGestureRecognizer {
    var scripted: UIGestureRecognizer.State = .possible
    var reveals = true
    var dx: CGFloat = 0
    override var state: UIGestureRecognizer.State {
      get { scripted }
      set { scripted = newValue }
    }
    override var isRevealingTimes: Bool { reveals }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: dx, y: 0) }
  }

  private func reveal(_ harness: Harness, by dx: CGFloat = 120) -> ScriptedPan {
    let pan = ScriptedPan(target: nil, action: nil)
    pan.state = .began
    pan.dx = 10
    harness.controller.handlePan(pan)
    pan.state = .changed
    pan.dx = dx
    harness.controller.handlePan(pan)
    #expect(harness.reveal.offset > 76, "The rows slid past the times' reach")
    return pan
  }

  @Test func aRevealEndsWhenItsPanEnds() throws {
    let harness = try Harness()
    defer { harness.close() }
    let pan = reveal(harness)
    pan.state = .ended
    harness.controller.handlePan(pan)
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0 && harness.reveal.progress == 0)
  }

  /// A second finger resets what the recognizer knew about the drag; the
  /// rest of it still belongs to the reveal, never to the card.
  @Test func aPanThatForgetsItRevealsStillEndsTheRevealAndNeverMovesTheCard() throws {
    let harness = try Harness()
    defer { harness.close() }
    let card = harness.card
    let pan = reveal(harness)
    pan.reveals = false
    pan.dx = 160
    pan.state = .changed
    harness.controller.handlePan(pan)
    #expect(harness.card == card, "The card stays open")
    pan.state = .ended
    harness.controller.handlePan(pan)
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0)
    #expect(harness.card == card)
    #expect(harness.controller.isPresented)
  }

  @Test(arguments: [UIGestureRecognizer.State.cancelled, .failed])
  func aRevealEndsWhenItsPanIsCancelled(_ end: UIGestureRecognizer.State) throws {
    let harness = try Harness()
    defer { harness.close() }
    let pan = reveal(harness)
    pan.state = end
    harness.controller.handlePan(pan)
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0)
  }

  /// Catch Up opening mid drag drops the rest of the pan; the reveal ends
  /// then, not with a pan end that never comes through.
  @Test func catchUpOpeningMidRevealEndsIt() throws {
    let harness = try Harness()
    defer { harness.close() }
    let pan = reveal(harness)
    harness.controller.updateCatchUp(
      CatchUpStage(queue: ["a"], undoDirection: nil, onDismiss: { _ in }, onUndo: {}, onExit: {}),
      animated: false
    )
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0)
    pan.state = .ended
    harness.controller.handlePan(pan)
    #expect(harness.phases.filter { $0 == .ended }.count == 1, "One end")
  }

  /// A pan reset without a word (toggled off and on by touch recovery):
  /// the drawer shutting, or the next pan beginning, ends the old reveal.
  @Test func aSilentlyResetRevealEndsWhenTheDrawerShutsOrTheNextPanBegins() throws {
    let harness = try Harness()
    defer { harness.close() }
    _ = reveal(harness)
    harness.controller.setPresented(false, animated: false)
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0)

    harness.controller.setPresented(true, animated: false)
    _ = reveal(harness)
    let next = ScriptedPan(target: nil, action: nil)
    next.reveals = false
    next.state = .began
    harness.controller.handlePan(next)
    #expect(harness.phases.last == .ended)
    #expect(harness.reveal.offset == 0)
  }
}
