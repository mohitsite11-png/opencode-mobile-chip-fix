import ComposableArchitecture
import SwiftUI
import UIKit

/// Pinned or Recents, as a header row or a gap or hairline between
/// sections. Carries `DrawerSectionHeaderTag`'s marker so `DrawerPinDrag`
/// moves it with the rows.
final class DrawerListHeaderCell: UICollectionViewCell {
  private let label = UILabel()
  private let hairline = UIView()
  private let marker = DrawerSectionHeaderTag.MarkerView()
  private var style = DrawerListStyle()
  private var asHeader = true
  private var isHairline = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    marker.isUserInteractionEnabled = false
    marker.accessibilityElementsHidden = true
    contentView.addSubview(marker)
    label.numberOfLines = 1
    contentView.addSubview(label)
    contentView.addSubview(hairline)
    isAccessibilityElement = true
    accessibilityTraits = .header
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (cell: Self, _) in
      cell.applyFont()
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  private var title = ""

  func configure(kind: DrawerSectionHeaderKind, style: DrawerListStyle) {
    self.style = style
    marker.kind = kind
    title = kind == .pinned ? String(localized: "Pinned") : String(localized: "Recents")
    asHeader = style.sectionBreak == .header
    isHairline = style.sectionBreak == .hairline
    label.isHidden = !asHeader
    hairline.isHidden = asHeader || !isHairline
    hairline.backgroundColor = ThemePalette.uiBorder
    label.textColor = style.sectionTone.uiColor
    accessibilityLabel = title
    accessibilityIdentifier = kind == .pinned ? "drawer-section-pinned" : "drawer-section-recents"
    applyFont()
  }

  private func applyFont() {
    var font = DrawerListFonts.heading(style.sectionFont, weight: style.headerWeight, traits: traitCollection)
    if style.headerCase == .smallCaps {
      let settings: [[UIFontDescriptor.FeatureKey: Int]] = [[.type: kLowerCaseType, .selector: kLowerCaseSmallCapsSelector]]
      font = UIFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: settings]), size: font.pointSize)
    }
    let text = style.headerCase == .uppercase ? title.uppercased() : title
    var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: style.sectionTone.uiColor]
    if style.headerTracking > 0 { attributes[.kern] = style.headerTracking }
    label.attributedText = NSAttributedString(string: text, attributes: attributes)
    setNeedsLayout()
  }

  static func height(style: DrawerListStyle, traits: UITraitCollection) -> CGFloat {
    switch style.sectionBreak {
    case .header:
      let font = DrawerListFonts.heading(style.sectionFont, weight: style.headerWeight, traits: traits)
      return style.sectionAbove + max(max(20, style.sectionHeight), ceil(font.lineHeight)) + style.sectionBelow
    case .gap, .hairline:
      return max(style.sectionGap, 1)
    }
  }

  override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
    fitted.size.height = Self.height(style: style, traits: traitCollection)
    return fitted
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let bounds = contentView.bounds
    marker.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    let leading = style.rowEdge + style.textInset
    let width = max(0, bounds.width - leading - style.rowEdge)
    let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
    let x = rtl ? style.rowEdge : leading
    if asHeader {
      let size = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
      label.frame = CGRect(x: x, y: bounds.height - style.sectionBelow - ceil(size.height), width: width, height: ceil(size.height))
      label.textAlignment = rtl ? .right : .left
    } else {
      let scale = max(traitCollection.displayScale, 1)
      let y = ((bounds.height - 1 / scale) / 2 * scale).rounded() / scale
      hairline.frame = CGRect(x: x, y: y, width: width, height: 1 / scale)
    }
  }
}

/// Catch Up or What’s New above the sections, collapsing on the drawer's
/// shortcut spring (`DrawerShortcutMotion`): height, insets, scale and blur. Hosted SwiftUI (`RollingNumber`,
/// the hold menus); the row reads the motion itself, so the spring never
/// reaches the collection view as anything but a size change.
struct DrawerListShortcutRow: View {
  enum Kind { case catchUp, whatsNew }
  let kind: Kind
  let motion: DrawerShortcutMotion
  let shortcuts: DrawerListShortcuts
  let style: DrawerListStyle
  let reducedMotion: Bool
  let showsCatchUp: Bool
  let showsWhatsNew: Bool
  let openCatchUp: () -> Void
  let markAllRead: () -> Void
  let openWhatsNew: () -> Void
  let hideWhatsNew: () -> Void

  var body: some View {
    let catchUpProgress = motion.catchUpProgress(fallback: showsCatchUp)
    let whatsNewProgress = motion.whatsNewProgress(fallback: showsWhatsNew)
    switch kind {
    case .catchUp:
      let count = shortcuts.catchUpCount > 0 ? shortcuts.catchUpCount : max(motion.displayedCatchUpCount, 1)
      let canMarkAllRead = shortcuts.catchUpCount > 0 ? shortcuts.canMarkAllRead : motion.displayedCanMarkAllRead
      // Finished, it stays All Caught Up while it rests and folds away.
      let finished = shortcuts.catchUpFinished || (shortcuts.catchUpCount == 0 && motion.finishStart != nil)
      collapse(
        progress: catchUpProgress,
        wantsOpen: motion.catchUpWantsOpen(fallback: showsCatchUp),
        top: style.shortcutsTop * catchUpProgress,
        bottom: style.shortcutsBelow * (1 - whatsNewProgress) * catchUpProgress
      ) {
        if finished {
          DrawerCatchUpFinishedLabel(
            start: motion.finishStart,
            fromCount: count,
            reducedMotion: reducedMotion,
            cornerRadius: style.cornerRadius
          )
        } else {
          catchUpButton(count: count, canMarkAllRead: canMarkAllRead)
        }
      }
    case .whatsNew:
      collapse(
        progress: whatsNewProgress,
        wantsOpen: motion.whatsNewWantsOpen(fallback: showsWhatsNew),
        top: (style.shortcutsGap * catchUpProgress + style.shortcutsTop * (1 - catchUpProgress)) * whatsNewProgress,
        bottom: style.shortcutsBelow * whatsNewProgress
      ) {
        WhatsNewButton(action: openWhatsNew, onHide: hideWhatsNew)
      }
    }
  }

  private func catchUpButton(count: Int, canMarkAllRead: Bool) -> some View {
    Button(action: openCatchUp) {
      DrawerShortcutLabel(title: "Catch Up", systemImage: "rectangle.stack") {
        RollingNumber(
          count,
          font: .textStyle(DrawerTunables.countFont.value.uiTextStyle, monospacedDigits: true),
          alignment: .trailing
        )
        .foregroundStyle(.secondary)
      }
      .background(Color(.systemBackground), in: .rect(cornerRadius: style.cornerRadius))
      .contentShape(.contextMenuPreview, .rect(cornerRadius: style.cornerRadius))
    }
    .buttonStyle(.plain)
    .modifier(RecentRowMenu(enabled: canMarkAllRead) {
      Button("Mark All as Read", systemImage: "envelope.open", action: markAllRead)
    })
    .accessibilityLabel("Catch Up")
    .accessibilityActions {
      if canMarkAllRead { Button("Mark All as Read", action: markAllRead) }
    }
    .accessibilityValue(count == 1 ? "1 session" : "\(count) sessions")
    .accessibilityHint("Swipe through unread and waiting sessions")
    .accessibilityIdentifier("drawer-catch-up")
  }

  private func collapse<Content: View>(
    progress: CGFloat,
    wantsOpen: Bool,
    top: CGFloat,
    bottom: CGFloat,
    @ViewBuilder content: () -> Content
  ) -> some View {
    let clamped = min(max(progress, 0), 1)
    let minScale = DrawerTunables.shortcutScale.value
    let scale = reducedMotion ? 1 : (minScale + (1 - minScale) * clamped)
    let blur = reducedMotion ? 0 : DrawerTunables.shortcutBlur.value
    return content()
      .scaleEffect(scale, anchor: .top)
      .modifier(MotionBlurReveal(progress: clamped, maxBlur: blur, rise: 0))
      .frame(height: clamped >= 0.999 ? nil : max(0, style.rowHeight * clamped), alignment: .top)
      .allowsHitTesting(wantsOpen)
      .padding(.top, top)
      .padding(.bottom, bottom)
      .padding(.horizontal, style.rowEdge)
  }
}

/// No sessions, or no results for a search, on the text edge.
struct DrawerListEmptyRow: View {
  let search: String
  let style: DrawerListStyle

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if search.isEmpty {
        Text("No Sessions")
          .font(.headline)
        Text("Start one with New Session.")
          .foregroundStyle(.secondary)
      } else {
        Text("No Results for “\(search)”")
          .font(.headline)
        Text("Check the spelling or try a new search.")
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 12)
    .accessibilityElement(children: .combine)
    .padding(.leading, style.rowEdge + style.textInset)
    .padding(.trailing, style.rowEdge)
    .accessibilityIdentifier("drawer-empty")
  }
}

/// Under the last row: a spinner while the next page is read, or the read
/// that failed with Try Again.
struct DrawerListFooterRow: View {
  let footer: DrawerListFooter
  let style: DrawerListStyle
  let retry: () -> Void

  var body: some View {
    Group {
      switch footer {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity)
          .accessibilityLabel("Loading more sessions")
          .accessibilityIdentifier("drawer-load-more")
      case .failed:
        HStack(spacing: 8) {
          Text("Couldn’t load more sessions")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
          Button("Try Again", action: retry)
            .font(.footnote.weight(.semibold))
            .frame(minHeight: 44)
            .accessibilityIdentifier("drawer-load-more-retry")
        }
        .padding(.leading, style.rowEdge + style.textInset)
        .padding(.trailing, style.rowEdge + style.textInset)
      }
    }
    .frame(minHeight: style.rowHeight)
  }
}

/// A deletion that failed, above the sections.
struct DrawerListDeletionErrorRow: View {
  let message: String
  let style: DrawerListStyle

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
        .accessibilityHidden(true)
      Text(message)
    }
    .padding(.leading, style.textInset)
    .font(.footnote)
    .foregroundStyle(.red)
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .padding(.horizontal, style.rowEdge)
    .accessibilityIdentifier("drawer-deletion-error")
  }
}

/// After the last row: the Archived page, where archived sessions are
/// searched, opened and brought back.
struct DrawerListArchivedRow: View {
  let style: DrawerListStyle
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      DrawerShortcutLabel(title: "Archived", systemImage: "archivebox") {
        Image(systemName: "chevron.forward")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .foregroundStyle(.secondary)
    }
    .buttonStyle(.plain)
    .padding(.horizontal, style.rowEdge)
    .padding(.vertical, 8)
    .accessibilityLabel("Archived")
    .accessibilityHint("Shows archived sessions")
    .accessibilityIdentifier("drawer-archived")
  }
}
