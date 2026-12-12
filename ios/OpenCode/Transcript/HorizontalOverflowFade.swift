import SwiftUI

extension View {
  /// Fades a horizontal scroll view's edges where more content lies past
  /// them: the trailing edge until the end, the leading edge once scrolled.
  func horizontalOverflowFade(width: CGFloat = 40) -> some View {
    modifier(HorizontalOverflowFade(width: width))
  }
}

private struct HorizontalOverflowFade: ViewModifier {
  let width: CGFloat
  @State private var overflow = Overflow()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  struct Overflow: Equatable {
    var leading = false
    var trailing = false
  }

  func body(content: Content) -> some View {
    content
      .onScrollGeometryChange(for: Overflow.self) { geometry in
        let offset = geometry.contentOffset.x + geometry.contentInsets.leading
        let hidden = geometry.contentSize.width - geometry.containerSize.width
        return Overflow(leading: offset > 1, trailing: hidden - offset > 1)
      } action: { _, new in
        overflow = new
      }
      .mask {
        HStack(spacing: 0) {
          LinearGradient(colors: [.black.opacity(overflow.leading ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
            .frame(width: width)
          Color.black
          LinearGradient(colors: [.black, .black.opacity(overflow.trailing ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
            .frame(width: width)
        }
        .animation(Motion.swap.animation(reduceMotion: reduceMotion), value: overflow)
      }
  }
}
