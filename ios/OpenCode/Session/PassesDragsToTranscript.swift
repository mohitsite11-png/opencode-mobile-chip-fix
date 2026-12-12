import SwiftUI

extension View {
  /// A vertical drag that starts on this control, floating over the
  /// transcript, scrolls the transcript as one starting beside it does; a
  /// tap stays the control's. Without it the control is a dead spot in
  /// the band above the composer.
  func passesDragsToTranscript(_ bridge: SessionScrollEdgeBridge, isEnabled: Bool = true) -> some View {
    modifier(PassesDragsToTranscript(bridge: bridge, isEnabled: isEnabled))
  }
}

private struct PassesDragsToTranscript: ViewModifier {
  let bridge: SessionScrollEdgeBridge
  let isEnabled: Bool
  @State private var verdict = BorrowedDragVerdict()
  /// From the drag's first report to its end or cancel: a control that
  /// hides under the finger (Jump to latest reaching the end) keeps the
  /// drag to release, so its fling and rubber band still come.
  @GestureState private var isDragging = false

  func body(content: Content) -> some View {
    content.highPriorityGesture(
      DragGesture(minimumDistance: 10, coordinateSpace: .global)
        .updating($isDragging) { _, dragging, _ in dragging = true }
        .onChanged { value in
          guard verdict.isVertical(start: value.startLocation, translation: value.translation) else { return }
          bridge.onBorrowedDrag?(.changed(translation: value.translation.height))
        }
        .onEnded { value in
          guard verdict.end(start: value.startLocation, translation: value.translation) else { return }
          bridge.onBorrowedDrag?(.ended(velocity: value.velocity.height))
        },
      isEnabled: isEnabled || isDragging
    )
  }
}

/// Whether a drag on a control is the transcript's: decided as it first
/// reports, so a sideways drag stays the control's. Keyed on where the
/// drag began: a drag the system takes (a drawer or back swipe) is
/// cancelled with no end, and its verdict must not decide the next one.
struct BorrowedDragVerdict {
  private var drag: (start: CGPoint, isVertical: Bool)?

  mutating func isVertical(start: CGPoint, translation: CGSize) -> Bool {
    if let drag, drag.start == start { return drag.isVertical }
    let vertical = abs(translation.height) > abs(translation.width)
    drag = (start, vertical)
    return vertical
  }

  mutating func end(start: CGPoint, translation: CGSize) -> Bool {
    defer { drag = nil }
    return isVertical(start: start, translation: translation)
  }
}

/// The background-work capsule's drags, when its presentation knows the transcript.
struct CapsuleDragsTranscript: ViewModifier {
  let bridge: SessionScrollEdgeBridge?

  func body(content: Content) -> some View {
    if let bridge {
      content.passesDragsToTranscript(bridge)
    } else {
      content
    }
  }
}
