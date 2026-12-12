import SwiftUI
import UIKit

/// The composer through a docked keyboard's unanimated height change (a menu
/// hiding the predictive bar, and showing it again): the keys snap, and the
/// composer keeps its drawn top in that frame, then glides after them on the
/// line-growth spring, by as much as the keyboard's cover of its window
/// changed (none for a window beside the keyboard). Another change on the way keeps its speed. The list
/// rides the composer's height (`TranscriptListViewController`).
struct ComposerKeyboardStepHold: ViewModifier {
  @State private var step = ComposerKeyboardStep()

  func body(content: Content) -> some View {
    content
      .modifier(Hold(step: step))
      .background { WindowAnchor(step: step) }
      .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
        step.keyboardChanged(note)
      }
      .onDisappear { step.stop() }
  }

  /// Only this node observes the per-frame hold.
  private struct Hold: ViewModifier {
    let step: ComposerKeyboardStep
    func body(content: Content) -> some View {
      content.padding(.bottom, step.hold)
    }
  }

  /// Which window the composer is in, for what the keyboard covers of it.
  private struct WindowAnchor: UIViewRepresentable {
    let step: ComposerKeyboardStep
    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      view.accessibilityElementsHidden = true
      step.anchor = view
      return view
    }
    func updateUIView(_ view: UIView, context: Context) { step.anchor = view }
  }
}

@MainActor @Observable
final class ComposerKeyboardStep {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// Added beneath the composer: what the keyboard's top moved that the
  /// composer hasn't followed yet.
  private(set) var hold: CGFloat = 0
  @ObservationIgnored weak var anchor: UIView?
  @ObservationIgnored private var spring = SpringSolver(.layout)
  @ObservationIgnored private var seeds = ComposerKeyboardStepSeeds()
  @ObservationIgnored private lazy var link = MotionDisplayLink(surface: "composer.keyboardStep") { [weak self] tick in
    self?.advance(tick.dt) ?? .stop
  }

  func keyboardChanged(_ notification: Notification) {
    let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
    let step = DockedKeyboard.unanimatedStep(notification, in: anchor?.window)
    guard let seed = seeds.seed(hold: hold, step: step, end: end) else { return }
    spring = SpringSolver(.layout, value: seed, velocity: link.isRunning ? spring.velocity : 0, target: 0)
    set(spring.value)
    // Starts on the next display frame: the frame the keys snapped in can
    // stall, and the composer holds through it.
    link.start()
  }

  func stop() {
    link.stop()
    spring = SpringSolver(.layout)
    set(0)
  }

  private func advance(_ dt: CGFloat) -> MotionDisplayLink.Action {
    let next = spring.step(dt: dt)
    set(next.value)
    return next.isSettled ? .stop : .continue
  }

  private func set(_ value: CGFloat) {
    guard value != hold else { return }
    withTransaction(Transaction(animation: nil)) { hold = value }
  }
}

/// Which keyboard notifications seed `ComposerKeyboardStep.hold`. UIKit posts
/// its last frame change again whenever its keyboard-tracking window lays out,
/// and the hold lays the composer out again every frame it glides, so seeding
/// each repeat (`hold + step` again, at the keys' new rate) fed itself: the
/// composer drew hundreds of points from its slot, its controls under the keys
/// or off the screen, until the keyboard went down. A notification whose end
/// frame the keys already reached isn't a step; the hold never passes one
/// step's limit (`DockedKeyboard.unanimatedStep`).
nonisolated struct ComposerKeyboardStepSeeds {
  static let limit: CGFloat = 80
  private var lastEnd: CGRect?

  /// The hold to glide back from, or nil to leave the hold alone. Every
  /// notification's end frame is noted, so a step whose end the keys already
  /// reached (a repeat) is ignored.
  mutating func seed(hold: CGFloat, step: CGFloat?, end: CGRect?) -> CGFloat? {
    let repeated = end != nil && end == lastEnd
    if let end { lastEnd = end }
    guard let step, !repeated else { return nil }
    return min(max(hold + step, -Self.limit), Self.limit)
  }
}
