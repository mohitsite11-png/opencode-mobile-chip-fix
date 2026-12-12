import SwiftUI

nonisolated enum RequestPanelFit {
  /// Short of room, a stack lays out its higher priorities first: the
  /// panel's fixed parts (0), then its page, then a question, then its
  /// choices or a command, which so give up room first.
  enum Priority {
    static let page: Double = -1
    static let question: Double = -1
    static let command: Double = -2
    static let choices: Double = -2
  }

  /// The heights the cap is made from: the room between the top safe area
  /// and the keyboard, the composer area, and its capsule with and without
  /// the panel's room.
  struct Inputs: Equatable {
    var room: CGFloat = 0
    var composer: CGFloat = 0
    var capsule: CGFloat = 0
    var bar: CGFloat = 0
  }

  /// The latest `Inputs`, kept without being observed.
  final class Measures {
    nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
    var inputs = Inputs()
  }

  /// The panel's maximum: the room between the top safe area and the
  /// keyboard, less the header and the composer's chrome outside the panel.
  /// Nil before the room is measured.
  static func panelCap(room: CGFloat, header: CGFloat, chrome: CGFloat) -> CGFloat? {
    guard room > 0, chrome > 0 else { return nil }
    return max(0, room - header - chrome)
  }

  /// The room the session keeps for the panel: what it measured, never more
  /// than the cap it's laid out under now (a measurement lags the layout by a
  /// pass, so as the cap shrinks the room shrinks with the panel at once).
  static func room(measured: CGFloat, cap: CGFloat?) -> CGFloat {
    cap.map { min(measured, max($0, 0)) } ?? measured
  }

  /// Whether the glass eases to a new height: only for changes of the
  /// panel's own content (arriving, pages, choices), never for one the cap
  /// made, which the room has already followed.
  ///
  /// The keyboard changes the panel two ways: its cap follows the room, and
  /// its scrolling parts take shorter caps while the bar has the keyboard
  /// (300 → 180 for a command, never reaching the room's cap). Either way
  /// the room follows in the same pass; only the panel's own content eases.
  struct Easing: Equatable {
    var wasCapped = false
    var keyboardUp: Bool?
    var cap: CGFloat?

    /// Whether the glass eases to `height`, laid out under `cap` with the
    /// keyboard up or down; records them for the next change.
    mutating func eases(to height: CGFloat, cap: CGFloat?, keyboardUp: Bool) -> Bool {
      let keyboardMoved = self.keyboardUp.map { $0 != keyboardUp } ?? false
      let capMoved = self.keyboardUp != nil && !Self.same(self.cap, cap)
      let capped = RequestPanelFit.isCapped(height, cap: cap)
      let eases = !keyboardMoved && !capMoved && !wasCapped && !capped
      wasCapped = capped
      self.keyboardUp = keyboardUp
      self.cap = cap
      return eases
    }

    private static func same(_ a: CGFloat?, _ b: CGFloat?) -> Bool {
      switch (a, b) {
      case (nil, nil): true
      case let (a?, b?): abs(a - b) < 0.5
      default: false
      }
    }
  }

  /// The panel stands at its cap: the cap, not its content, set its height.
  static func isCapped(_ height: CGFloat, cap: CGFloat?) -> Bool {
    cap.map { height >= $0 - 0.5 } ?? false
  }

  /// The composer's chrome outside the panel: the composer area less the
  /// panel's room (its capsule with the room less without), all laid out in
  /// the same frame, so it holds still while the room animates.
  static func chrome(composer: CGFloat, capsule: CGFloat, bar: CGFloat) -> CGFloat {
    guard composer > 0, bar > 0 else { return 0 }
    return (composer - max(0, capsule - bar)).rounded()
  }
}

extension View {
  /// A request panel part that scrolls: its natural height when there's
  /// room, less (down to `floor`) when its stack is proposed less. Its ideal
  /// is its floor, so a panel's ideal height is what it needs at the floors
  /// (`RequestPanelFallback` picks by it); proposed more, it grows back to
  /// its natural height.
  func requestPanelPart(natural: CGFloat, floor: CGFloat, priority: Double) -> some View {
    let least = min(natural, floor)
    return frame(minHeight: least, idealHeight: least, maxHeight: natural)
      .layoutPriority(priority)
  }
}

extension EnvironmentValues {
  /// The panel is its scrolling fallback: its parts show whole.
  @Entry var requestPanelScrolls = false
}

/// Where a request panel's footer is drawn (`RequestPanelFitTests` checks it
/// stays on screen).
struct RequestPanelFooterBounds: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

/// A request panel that fits its room: its parts squeezed down to their
/// floors (`requestPanelPart`) or, when even that's too tall, one scroll view
/// over the rest with the footer (Allow and Always Allow) pinned below it,
/// so the actions are always on screen.
struct RequestPanelFallback<Column: View, Footer: View>: View {
  @ViewBuilder var column: Column
  @ViewBuilder var footer: Footer

  var body: some View {
    ViewThatFits(in: .vertical) {
      VStack(alignment: .leading, spacing: 0) {
        column
        footer.anchorPreference(key: RequestPanelFooterBounds.self, value: .bounds) { $0 }
      }
      VStack(alignment: .leading, spacing: 0) {
        ScrollView {
          column
            .environment(\.requestPanelScrolls, true)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("request-panel-scroll")
        // It takes what the footer leaves.
        .layoutPriority(-1)
        footer.anchorPreference(key: RequestPanelFooterBounds.self, value: .bounds) { $0 }
      }
    }
  }
}

/// Proposes the request panel `cap` (or unbounded room without one), so its
/// scrolling parts take their natural heights where they fit and give up the
/// difference in priority order where they don't (`requestPanelPart`), and
/// past their floors it scrolls (`RequestPanelFallback`). All in layout:
/// nothing is measured and fed back.
struct RequestPanelCap: Layout {
  var cap: CGFloat?
  /// Where the session's glass reads the height laid out (`laidOut`).
  var gesture: RequestPanelGesture?

  private var proposed: CGFloat { cap.map { max($0, 0) } ?? .infinity }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let child = subviews.first else { return .zero }
    let size = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: proposed))
    return CGSize(width: size.width, height: cap.map { min(size.height, max($0, 0)) } ?? size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard let child = subviews.first else { return }
    gesture?.laidOut = bounds.height
    child.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: proposed))
  }
}
