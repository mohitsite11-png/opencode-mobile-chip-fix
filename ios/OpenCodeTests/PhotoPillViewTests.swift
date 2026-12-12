import Testing
import UIKit
@testable import OpenCode

/// The UIKit photo pill's resting states: the capsule trailing-anchored at
/// the measured width, the tint and the white copies only over picks.
@MainActor
struct PhotoPillViewTests {
  private func glass(of view: PhotoPillView) throws -> UIVisualEffectView {
    try #require(view.subviews.compactMap { $0 as? UIVisualEffectView }.first)
  }

  private func labels(in glass: UIVisualEffectView, _ text: String) -> [UILabel] {
    func walk(_ view: UIView) -> [UILabel] {
      ((view as? UILabel).map { [$0] } ?? []) + view.subviews.flatMap(walk)
    }
    return walk(glass.contentView).filter { $0.text == text }
  }

  /// Opacity as drawn: the view's alpha times its ancestors' up to the glass.
  private func drawnAlpha(_ view: UIView, in glass: UIVisualEffectView) -> CGFloat {
    var alpha = view.alpha
    var parent = view.superview
    while let p = parent, p !== glass.contentView {
      alpha *= p.alpha
      parent = p.superview
    }
    return alpha
  }

  @Test func restingStatesTintOnlyOverPicks() throws {
    let view = PhotoPillView(frame: CGRect(x: 0, y: 0, width: 220, height: 44))
    view.setCount(0, animated: false)
    view.layoutIfNeeded()
    let glass = try glass(of: view)
    let tint = try #require(glass.contentView.subviews.first)
    #expect(tint.alpha == 0)
    #expect(tint.layer.opacity == 0)
    #expect(glass.frame.maxX == view.bounds.maxX)
    #expect(drawnAlpha(try #require(labels(in: glass, "All").first), in: glass) == 1)
    #expect(drawnAlpha(try #require(labels(in: glass, "Add").first), in: glass) == 0)
    let photo = labels(in: glass, "Photo")
    #expect(photo.map { drawnAlpha($0, in: glass) }.sorted() == [0, 1])
    #expect(photo.first { $0.alpha == 1 }?.textColor == .label)

    view.setCount(2, animated: false)
    view.layoutIfNeeded()
    #expect(tint.alpha == CGFloat(PhotoPillTunables.tintOpacity.value))
    #expect(drawnAlpha(try #require(labels(in: glass, "All").first), in: glass) == 0)
    #expect(drawnAlpha(try #require(labels(in: glass, "Add").first), in: glass) == 1)
    #expect(photo.first { $0.alpha == 1 }?.textColor == .white)
    #expect(glass.frame.maxX == view.bounds.maxX)
  }

  @Test func widthMatchesTheSharedMetricsAndOnlyTheCapsuleTakesTouches() throws {
    let view = PhotoPillView(frame: CGRect(x: 0, y: 0, width: 220, height: 44))
    view.setCount(3, animated: false)
    view.layoutIfNeeded()
    let glass = try glass(of: view)
    let metrics = PhotoPillMetrics(category: view.traitCollection.preferredContentSizeCategory)
    #expect(abs(glass.frame.width - metrics.pillWidth(for: 3, padding: view.padding, scale: view.traitCollection.displayScale)) < 0.01)
    #expect(metrics.pillWidth(for: 1, padding: 18, scale: 3) < metrics.pillWidth(for: 2, padding: 18, scale: 3))
    #expect(view.point(inside: CGPoint(x: glass.frame.midX, y: 22), with: nil))
    #expect(!view.point(inside: CGPoint(x: glass.frame.minX - 4, y: 22), with: nil))
  }
}
