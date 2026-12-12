import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Controls whose touches the drawer's pan never takes, for controls that
/// track a drag of their own: the + menu's press-and-slide and the held
/// mic's slide to cancel. The pan recognizes alongside SwiftUI's gestures, so
/// without this a sideways drag would move the card too.
///
/// A session screen keeps its controls' frames in its own coordinate space,
/// whose origin a zero-size, non-interactive view marks. The pan converts
/// the touch into that view, so the card's translation (the drawer, Catch Up)
/// never leaves the frames stale, and it only asks spaces inside the front
/// card, so the inert Catch Up preview behind it never blocks a swipe.
final class DrawerPanExclusionSpace: UIView {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  /// Excluded controls' frames in the space, keyed per control.
  var frames: [UUID: CGRect] = [:]

  private static let spaces = NSHashTable<DrawerPanExclusionSpace>.weakObjects()

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    Self.spaces.add(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Whether `touch` began on an excluded control of a space inside `card`.
  static func contains(_ touch: UITouch, in card: UIView) -> Bool {
    spaces.allObjects.contains { space in
      guard space.isDescendant(of: card) else { return false }
      let point = touch.location(in: space)
      return space.frames.values.contains { $0.contains(point) }
    }
  }
}

/// Puts a `DrawerPanExclusionSpace` at the origin of the view that declares
/// its coordinate space (`drawerPanExclusionSpace(_:)`).
struct DrawerPanExclusionOrigin: UIViewRepresentable {
  let space: DrawerPanExclusionSpace

  func makeUIView(context: Context) -> DrawerPanExclusionSpace { space }
  func updateUIView(_ view: DrawerPanExclusionSpace, context: Context) {}
}

private struct DrawerPanExclusionFrame: ViewModifier {
  let isEnabled: Bool
  @Environment(\.drawerPanExclusionSpace) private var space
  @State private var id = UUID()
  @State private var frame: CGRect?

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DrawerPanExclusionSpace.coordinateSpace)) } action: {
        frame = $0
        record()
      }
      .onChange(of: isEnabled) { record() }
      .onDisappear { space?.frames[id] = nil }
  }

  private func record() {
    space?.frames[id] = isEnabled ? frame : nil
  }
}

extension DrawerPanExclusionSpace {
  nonisolated static let coordinateSpace = "drawer-pan-exclusion"
}

extension EnvironmentValues {
  @Entry var drawerPanExclusionSpace: DrawerPanExclusionSpace?
}

extension View {
  /// The session drawer's pan never starts on this view while `isEnabled`
  /// (`DrawerPanExclusionSpace`). Pass false while the control is hidden or
  /// doesn't take the touch.
  func excludedFromDrawerPan(isEnabled: Bool = true) -> some View {
    modifier(DrawerPanExclusionFrame(isEnabled: isEnabled))
  }

  /// Declares the space excluded controls inside measure themselves in.
  func drawerPanExclusionSpace(_ space: DrawerPanExclusionSpace) -> some View {
    background(alignment: .topLeading) {
      DrawerPanExclusionOrigin(space: space)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
    .coordinateSpace(.named(DrawerPanExclusionSpace.coordinateSpace))
    .environment(\.drawerPanExclusionSpace, space)
  }
}

extension View {
  /// Moves the content's leading edge past the window controls iPadOS draws
  /// over a window's top-leading corner (close, minimise, resize). Nothing
  /// moves on a phone, or where no controls cover the content.
  func windowControlsClearance() -> some View {
    modifier(WindowControlsClearance())
  }
}

private struct WindowControlsClearance: ViewModifier {
  @State private var clearance: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .padding(.leading, clearance)
      // Measured over the padded frame, which starts where the content did,
      // so moving the content never changes what's measured.
      .background { WindowControlsProbe { clearance = $0 } }
  }
}

private struct WindowControlsProbe: UIViewRepresentable {
  let onChange: (CGFloat) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.isUserInteractionEnabled = false
    return view
  }

  func updateUIView(_ view: ProbeView, context: Context) {
    view.onChange = onChange
  }

  final class ProbeView: UIView {
    var onChange: (CGFloat) -> Void = { _ in }
    private var reported: CGFloat = 0
    /// Pinned to the corner-adapted safe area's leading edge, so the window
    /// resizing or its controls showing or hiding lays this view out again.
    private let marker = UIView()

    override init(frame: CGRect) {
      super.init(frame: frame)
      marker.translatesAutoresizingMaskIntoConstraints = false
      marker.isHidden = true
      addSubview(marker)
      let adapted = layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))
      NSLayoutConstraint.activate([
        marker.leadingAnchor.constraint(equalTo: adapted.leadingAnchor),
        marker.topAnchor.constraint(equalTo: topAnchor),
        marker.widthAnchor.constraint(equalToConstant: 0),
        marker.heightAnchor.constraint(equalToConstant: 0),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
      super.layoutSubviews()
      // A phone drawer's depth is presentation, not a change in clearance
      // (a phone has no window controls). A sliding card still measures.
      var ancestor = superview
      while let current = ancestor {
        guard current.transform.a == 1, current.transform.d == 1 else { return }
        ancestor = current.superview
      }
      // How much further in the safe area adapted to the window's corner
      // starts than the plain safe area. Only iPadOS draws window controls;
      // on a phone or inside a rotated Catch Up card, corner adaptation must
      // never shift the header.
      let clearance = traitCollection.userInterfaceIdiom == .pad && !isInsideLockedCatchUpCard
        ? max(0, (marker.frame.minX - safeAreaInsets.left).rounded())
        : 0
      guard clearance != reported else { return }
      reported = clearance
      let onChange = onChange
      Task { @MainActor in onChange(clearance) }
    }
  }
}
