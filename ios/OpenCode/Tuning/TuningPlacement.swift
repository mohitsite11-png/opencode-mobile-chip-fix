import CoreGraphics
import Foundation

/// Where the tuning panel floats, picture-in-picture style: against one
/// side, at a height, or tucked into a tab at that side. Kept across
/// launches. The height is a share of the free band (the safe area above
/// the keyboard), so it survives rotation and the keyboard coming up.
nonisolated struct TuningPlacement: Codable, Equatable, Sendable {
  enum Side: String, Codable, Sendable { case leading, trailing }

  var side: Side = .trailing
  /// The centre's height as a share of the free band: 0 is the top corner.
  var y: Double = 0.55
  var isTucked = false

  /// Stored as JSON in `@AppStorage`; anything unreadable is the default.
  init(side: Side = .trailing, y: Double = 0.55, isTucked: Bool = false) {
    self.side = side
    self.y = y
    self.isTucked = isTucked
  }

  init(text: String) {
    self = (try? JSONDecoder().decode(Self.self, from: Data(text.utf8))) ?? Self()
  }

  var text: String {
    (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }
}

/// The geometry a placement resolves in.
nonisolated struct TuningPlacementLayout: Equatable, Sendable {
  /// Where the panel may sit: the safe area above the keyboard, inset.
  var bounds: CGRect
  /// The whole screen: thrown past its sides, the panel tucks away.
  var screen: CGRect

  static let margin: CGFloat = 8
  static let tabSize = CGSize(width: 44, height: 72)
  static let tabGlassWidth: CGFloat = 22
  /// How far a throw carries, in seconds of its release velocity.
  static let projection: CGFloat = 0.2
  /// Within this of the band's top or bottom, it settles into the corner.
  static let cornerSnap: CGFloat = 36
  /// How much of the panel past the edge tucks it.
  static let tuckShare: CGFloat = 0.35

  init(safeArea: CGRect, screen: CGRect, keyboardTop: CGFloat? = nil) {
    var bounds = safeArea.insetBy(dx: Self.margin, dy: Self.margin)
    if let keyboardTop, keyboardTop - Self.margin < bounds.maxY {
      bounds.size.height = max(0, keyboardTop - Self.margin - bounds.minY)
    }
    self.bounds = bounds
    self.screen = screen
  }

  /// The centre of something `size` at `placement` (the tab when tucked).
  func center(_ placement: TuningPlacement, size: CGSize) -> CGPoint {
    if placement.isTucked {
      let half = Self.tabSize.width / 2 + 2
      let x = placement.side == .leading ? screen.minX + half : screen.maxX - half
      return CGPoint(x: x, y: y(placement.y, height: Self.tabSize.height))
    }
    let half = size.width / 2
    let x = placement.side == .leading ? bounds.minX + half : bounds.maxX - half
    return CGPoint(x: x, y: y(placement.y, height: size.height))
  }

  /// Where something `size` lands when let go at `center` moving at
  /// `velocity` (points a second): the side its throw carries it toward,
  /// at the height it carries it to (into a corner near the top or
  /// bottom), tucked if the throw carries a good share of it past the edge.
  func placement(releasedAt center: CGPoint, velocity: CGVector, size: CGSize) -> TuningPlacement {
    let projected = CGPoint(x: center.x + velocity.dx * Self.projection, y: center.y + velocity.dy * Self.projection)
    let side: TuningPlacement.Side = projected.x < screen.midX ? .leading : .trailing
    let half = size.width / 2
    let past = side == .leading ? screen.minX - (projected.x - half) : (projected.x + half) - screen.maxX
    let low = bounds.minY + size.height / 2
    let high = max(low, bounds.maxY - size.height / 2)
    var share = 0.5
    if high > low {
      if projected.y - low < Self.cornerSnap {
        share = 0
      } else if high - projected.y < Self.cornerSnap {
        share = 1
      } else {
        share = Double((projected.y - low) / (high - low))
      }
    }
    return TuningPlacement(side: side, y: min(max(share, 0), 1), isTucked: past > size.width * Self.tuckShare)
  }

  /// Whether a drag on the tab pulls the panel back out: a tap, or a pull
  /// (or flick) away from its edge.
  static func pullsOut(translation: CGFloat, velocity: CGFloat, side: TuningPlacement.Side) -> Bool {
    let inward = side == .leading ? 1 : -1 as CGFloat
    return translation * inward > 24 || velocity * inward > 300 || abs(translation) < 4
  }

  private func y(_ share: Double, height: CGFloat) -> CGFloat {
    let low = bounds.minY + height / 2
    let high = max(low, bounds.maxY - height / 2)
    return low + (high - low) * CGFloat(min(max(share, 0), 1))
  }
}
