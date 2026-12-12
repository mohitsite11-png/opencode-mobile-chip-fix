import CoreGraphics
import Foundation
import UIKit

/// Metrics for inline solid chips, matching `CHIP` in `model.js`.
nonisolated enum AutocompleteChipMetrics {
  static let height: CGFloat = 22
  static let leadingPad: CGFloat = 6
  static let iconSize: CGFloat = 14
  static let gap: CGFloat = 5
  static let trailingPad: CGFloat = 8
  static let cornerRadius: CGFloat = 7
  static let fontSize: CGFloat = 15
  /// Solid opaque dark tone `rgb(56, 56, 59)` and highlight start tone `rgb(48, 48, 51)`.
  static let highlightToneDark: CGFloat = 48
  static let chipToneDark: CGFloat = 56
  static let highlightToneLight: CGFloat = 232
  static let chipToneLight: CGFloat = 224

  static func scaledFont(for traitCollection: UITraitCollection? = nil) -> UIFont {
    let base = UIFont.systemFont(ofSize: fontSize, weight: .medium)
    return UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: base, compatibleWith: traitCollection)
  }

  static func scaledHeight(for traitCollection: UITraitCollection? = nil) -> CGFloat {
    max(height, ceil(scaledFont(for: traitCollection).lineHeight + 4))
  }

  static func width(
    for title: String,
    maxWidth: CGFloat = .greatestFiniteMagnitude,
    traitCollection: UITraitCollection? = nil
  ) -> CGFloat {
    let font = scaledFont(for: traitCollection)
    let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 3
    let full = leadingPad + iconSize + gap + textWidth + trailingPad
    return min(full, max(44, maxWidth))
  }
}
