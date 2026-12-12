import SwiftUI
import UIKit

/// Server Flow: a row's place while the server picked answers, a bar of a
/// title's length with a slow sweep once per `Motion.sweepPeriod`, in step
/// with every other sweep (held under Reduce Motion).
final class DrawerListGhostCell: UICollectionViewCell {
  private let bar = UIView()
  private let sweep = CAGradientLayer()
  private var fraction: CGFloat = 0.6
  private var style = DrawerListStyle()
  private var reducedMotion = false
  private var sweptWidth: CGFloat = 0
  private lazy var sweeping = RenderServerLoop(layer: sweep, key: "sweep") { [weak bar] in
    guard let width = bar?.bounds.width, width > 0 else { return nil }
    let animation = CABasicAnimation(keyPath: "transform.translation.x")
    animation.fromValue = width
    animation.toValue = -width
    animation.duration = AmbientClock.sweepPeriod
    animation.timingFunction = CAMediaTimingFunction(name: .linear)
    return animation
  }

  /// The bars' lengths, as fractions of the row, in turn.
  static let lengths: [CGFloat] = [0.72, 0.54, 0.8, 0.46, 0.64]

  override init(frame: CGRect) {
    super.init(frame: frame)
    bar.layer.cornerRadius = 6
    bar.layer.cornerCurve = .continuous
    bar.clipsToBounds = true
    bar.layer.addSublayer(sweep)
    sweep.startPoint = CGPoint(x: 0, y: 0.5)
    sweep.endPoint = CGPoint(x: 1, y: 0.5)
    contentView.addSubview(bar)
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: Self, _) in
      cell.applyColors()
    }
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  func configure(index: Int, style: DrawerListStyle, reducedMotion: Bool) {
    fraction = Self.lengths[index % Self.lengths.count]
    self.style = style
    self.reducedMotion = reducedMotion
    applyColors()
    setNeedsLayout()
  }

  override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
    fitted.size.height = style.rowHeight + style.row.rowGap
    return fitted
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let leading = style.rowEdge + style.textInset
    let available = max(contentView.bounds.width - leading - style.trailingInset - style.rowEdge, 0)
    bar.frame = CGRect(x: leading, y: (contentView.bounds.height - style.row.rowGap - 12) / 2, width: available * fraction, height: 12)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    sweep.frame = CGRect(x: -bar.bounds.width, y: 0, width: bar.bounds.width * 3, height: bar.bounds.height)
    CATransaction.commit()
    animateSweep()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    sweeping.windowChanged(window)
  }

  private func applyColors() {
    let base = UIColor.tertiarySystemFill.resolvedColor(with: traitCollection)
    let shine = UIColor.quaternarySystemFill.resolvedColor(with: traitCollection)
    bar.backgroundColor = base
    sweep.colors = [UIColor.clear.cgColor, shine.cgColor, UIColor.clear.cgColor]
    sweep.locations = [0.3, 0.5, 0.7]
  }

  /// Every bar sweeps in step (`RenderServerLoop` phase-locks it).
  private func animateSweep() {
    let width = bar.bounds.width
    sweeping.isEnabled = !reducedMotion && width > 0
    guard width != sweptWidth else { return }
    sweptWidth = width
    sweeping.restart()
  }
}

/// Server Flow: the note left after a switch went back on its own, with the
/// way to try again (or pair again, for a sign-in it refused).
struct DrawerServerNoteRow: View {
  let note: ServerSwitchNote
  let style: DrawerListStyle
  let onAction: () -> Void

  private var tint: Color {
    switch note.reason {
    case .timedOut: .secondary
    case .unreachable: .red
    case .signInFailed: .orange
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Label {
        Text(note.title)
          .font(.subheadline.weight(.semibold))
      } icon: {
        Image(systemName: note.systemImage)
          .foregroundStyle(tint)
          .accessibilityHidden(true)
      }
      Text(note.detail)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.leading, 28)
      Button(note.action, action: onAction)
        .buttonStyle(.glassProminent)
        .padding(.leading, 28)
        .padding(.top, 10)
        .accessibilityIdentifier("drawer-server-note-action")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 22, style: .continuous))
    .padding(.horizontal, style.rowEdge)
    .padding(.top, 4)
    .padding(.bottom, 8)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("drawer-server-note")
  }
}
