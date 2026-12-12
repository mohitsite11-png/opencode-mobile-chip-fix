import CoreGraphics
import Foundation

nonisolated extension AutocompleteSimulation {
  struct FrozenRow: Equatable, Sendable {
    var rect: CGRect
    var fullSize: CGSize
    var offsetFromAnchor: CGPoint
  }

  struct RowState: Equatable, Sendable, Identifiable {
    var id: String
    var item: AutocompleteItem
    var isEntering: Bool = true
    var taken: Bool = false
    var p: AutocompleteSpring
    var slot: AutocompleteSpring
    var dx: AutocompleteSpring = AutocompleteSpring(0)
    var dy: AutocompleteSpring = AutocompleteSpring(0)
    var w: AutocompleteSpring
    var h: AutocompleteSpring
    var frozen: FrozenRow?
    var fresh: Bool = true
  }

  struct DrawnRow: Equatable, Sendable, Identifiable {
    var id: String
    var item: AutocompleteItem
    /// Slot rect in list-local coordinates (0, 0 is top-left of the list window).
    var rect: CGRect
    var fullSize: CGSize
    var isLeaving: Bool
    var alpha: CGFloat
    var blur: CGFloat
    var scale: CGFloat
    var isHighlighted: Bool
    var cornerRadius: CGFloat
  }

  struct DrawnHighlight: Equatable, Sendable {
    /// Highlight rect in list-local coordinates.
    var rect: CGRect
    var alpha: CGFloat
    var cornerRadius: CGFloat
  }

  struct EdgeFadeMask: Equatable, Sendable {
    var topHidden: CGFloat
    var bottomHidden: CGFloat
    var fadeLength: CGFloat
    /// Opacity at the very top edge (`1` when nothing is hidden above; `0` when >= `fadeLength` is hidden).
    var topEdgeAlpha: CGFloat
    /// Opacity at the very bottom edge (`1` when nothing is hidden below; `0` when >= `fadeLength` is hidden).
    var bottomEdgeAlpha: CGFloat
  }

  struct ChipFlight: Equatable, Sendable, Identifiable {
    var id: UUID
    var chipID: UUID
    var item: AutocompleteItem
    var fromRadius: CGFloat
    var targetRect: CGRect
    var x: AutocompleteSpring
    var y: AutocompleteSpring
    var w: AutocompleteSpring
    var h: AutocompleteSpring
    var progress: CGFloat = 0
    var initialDistance: CGFloat?

    var currentRect: CGRect {
      CGRect(x: x.x, y: y.x, width: max(0, w.x), height: max(0, h.x))
    }

    func rect(scale: CGFloat) -> CGRect {
      AutocompleteSimulation.snapRectEdges(currentRect, scale: scale)
    }

    var currentRadius: CGFloat {
      fromRadius + (AutocompleteChipMetrics.cornerRadius - fromRadius) * progress
    }

    var smoothProgress: CGFloat {
      AutocompleteSimulation.smooth(0, 1, progress)
    }

    var kindAlpha: CGFloat {
      1 - AutocompleteSimulation.smooth(0, 0.35, progress)
    }
  }

  struct Frame: Equatable, Sendable {
    var isOpen: Bool
    var isShown: Bool
    /// Composer glass rect in composer-local coordinates (`0..<composerWidth` ×
    /// `0..<composerHeight`), with top and bottom edges snapped to the display
    /// pixel grid (`minY = -glassLift`, `maxY = snapEdge(composerHeight)`,
    /// `height = maxY - minY`).
    var glassRect: CGRect
    /// How far the composer glass extends above the composer's top edge (points),
    /// derived from the pixel-snapped top and anchored bar-top edges.
    var glassLift: CGFloat
    /// Resting lift for the current rows (used for Reduce Motion layout),
    /// derived from the pixel-snapped resting top and anchored bar-top edges.
    var restingLift: CGFloat
    /// Height of the list window (`L`), derived from its pixel-snapped top and
    /// anchored bottom edges.
    var listHeight: CGFloat
    var listWidth: CGFloat
    var padding: CGFloat
    var displayScale: CGFloat
    var contentAlpha: CGFloat
    var contentBlur: CGFloat
    var contentScale: CGFloat
    var rows: [DrawnRow]
    var highlight: DrawnHighlight?
    var edgeFade: EdgeFadeMask
    var flights: [ChipFlight]
  }
}
