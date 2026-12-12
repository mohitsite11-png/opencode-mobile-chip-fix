import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Where the attachment menu is.
enum AttachmentMenuPhase: Hashable {
  case closed
  case menu
  /// The lab's photo-card fixture; the Plus Menu opens the photo sheet from
  /// `.menu` and never stands here.
  case photos
}

/// The + menu's glass grows from + on `Motion.panelOpen` and folds back on
/// `Motion.panelClose`, like every glass surface that grows from its source.
enum AttachmentMenuMotion {
  /// The glass grows up out of + while the + turns into a ×.
  static func open(reduceMotion: Bool) -> Animation {
    ComposerMorph.scaled(Motion.panelOpen.animation(reduceMotion: reduceMotion))
  }

  static func close(reduceMotion: Bool) -> Animation {
    ComposerMorph.scaled(Motion.panelClose.animation(reduceMotion: reduceMotion))
  }
}

enum AttachmentMenuMetrics {
  /// The composer's, so the menu reads as the same glass.
  static let cornerRadius: CGFloat = 28
  /// Between the panel's edge and its rows; the highlight is concentric.
  static let padding: CGFloat = 6
  /// Between the composer's top edge and the menu's bottom edge.
  static let composerGap: CGFloat = 10
  static let minimumWidth: CGFloat = 210
  /// The glass the menu grows out of and shrinks back into, above the +.
  static let seedSize: CGFloat = 34
  /// The menu's foot stays this far above the screen's bottom edge.
  static let overComposerFloor: CGFloat = 12
}

/// The New Plus Menu's menu over the composer (OC-354): values Kit judges
/// on a phone.
nonisolated enum PlusMenuTunables {
  static let menuBlur = Tunable<CGFloat>("composer.plusMenu.blur", "+ menu entrance blur", default: 3.5, in: 0...24, step: 0.5)
  static let menuScale = Tunable<CGFloat>("composer.plusMenu.scale", "+ menu entrance scale", default: 0.96, in: 0.7...1, step: 0.01)
  static let rowSpan = Tunable<CGFloat>("composer.plusMenu.rowSpan", "+ menu row reveal (× open)", default: 0.65, in: 0.25...1, step: 0.05)
  static let holdDuration = Tunable<Double>("composer.plusMenu.holdDuration", "+ hold peek delay (s)", default: 0.18, in: 0.08...0.5, step: 0.01)
  static let peekBlur = Tunable<CGFloat>("composer.plusMenu.peekBlur", "+ hold peek blur", default: 10, in: 0...30, step: 0.5)
  static let peekDim = Tunable<CGFloat>("composer.plusMenu.peekDim", "+ hold peek dim", default: 0, in: 0...0.5, step: 0.01)
  static let peekFeather = Tunable<CGFloat>("composer.plusMenu.peekFeather", "+ hold peek blur feather", default: 56, in: 16...160, step: 2)
  static let allPhotosPadding = Tunable<CGFloat>("composer.plusMenu.allPhotosPadding", "All Photos pill padding", default: 18, in: 10...32, step: 1)
  static let videoBadgeInset = Tunable<CGFloat>("composer.plusMenu.videoBadgeInset", "Video badge inset", default: 6, in: 2...16, step: 0.5)
  static let videoBadgeRadius = Tunable<CGFloat>("composer.plusMenu.videoBadgeRadius", "Video badge corner radius", default: 6, in: 2...14, step: 0.5)
  static let videoBadgeOpacity = Tunable<Double>("composer.plusMenu.videoBadgeOpacity", "Video badge backdrop opacity", default: 0.58, in: 0.2...0.9, step: 0.02)
  /// Liquid Glass rim inset around the photo grid inside the photo sheet.
  static let gridInset = Tunable<CGFloat>("composer.plusMenu.gridInset", "Photo grid glass inset", default: 0, in: 0...20, step: 1)
  static let selectionDim = Tunable<Double>("composer.plusMenu.selectionDim", "Selected photo dim", default: 0.18, in: 0...0.5, step: 0.01)
  /// The unpicked photos' wash once the limit is picked.
  static let limitDim = Tunable<Double>("composer.plusMenu.limitDim", "Photo limit reached wash", default: 0.5, in: 0...0.8, step: 0.02)
  static let selectionBadgeSize = Tunable<CGFloat>("composer.plusMenu.selectionBadgeSize", "Photo selection badge size", default: 24, in: 18...32, step: 1)
  static let selectionBadgeInset = Tunable<CGFloat>("composer.plusMenu.selectionBadgeInset", "Photo selection badge inset", default: 6, in: 2...16, step: 1)
  /// The menu overlaps the composer and keyboard in its own non-key window.
  static let menuDrop = Tunable<CGFloat>("composer.plusMenu.drop", "+ menu foot below the composer", default: 80, in: -40...160, step: 1)
  static let menuWidth = Tunable<CGFloat>("composer.plusMenu.width", "+ menu screen width", default: 0.63, in: 0.5...0.85, step: 0.01)
  static let menuRadius = Tunable<CGFloat>("composer.plusMenu.radius", "+ menu corner radius", default: 28, in: 20...36, step: 1)
  static let menuRowHeight = Tunable<CGFloat>("composer.plusMenu.rowHeight", "+ menu row height", default: 56, in: 48...68, step: 1)
  /// The menu's leading edge in from the composer's.
  static let menuInset = Tunable<CGFloat>("composer.plusMenu.inset", "+ menu inset from the composer", default: 0, in: -10...40, step: 1)
}

// MARK: - Rows

/// The menu's rows. A hidden copy measures where each row rests
/// (`onRowFrame`), so choosing by a slide from + never depends on the glass
/// mid-flight.
struct AttachmentMenuRows: View {
  let items: [AttachmentMenuItem]
  /// Where the + glyph's center sits from the panel's leading edge; the
  /// rows' icons line up under it.
  let buttonCenterX: CGFloat
  var highlighted: AttachmentMenuItem?
  /// Set once the menu's entrance has settled, so the UIKit paste control
  /// never fights the blur or scale of the opening/closing rows.
  var pasteControlReady = true
  var staggeredEntrance = false
  var entranceProgress: CGFloat = 1
  var entranceBlur: CGFloat = 0
  var entranceScale: CGFloat = 1
  var largeMenu = false
  var menuWidth: CGFloat? = nil
  /// Set on the measuring copy, which draws plain labels: each row's frame
  /// in the rows' own space.
  var onRowFrame: ((AttachmentMenuItem, CGRect) -> Void)?
  var onChoose: (AttachmentMenuItem) -> Void = { _ in }
  var onPaste: ([NSItemProvider]) -> Void = { _ in }

  @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 48
  @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 26

  private static let space = "attachment-menu-rows"

  var body: some View {
    let count = items.count
    VStack(spacing: 0) {
      ForEach(Array(items.enumerated()), id: \.element) { index, item in
        if let onRowFrame {
          label(item)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { onRowFrame(item, $0) }
        } else if staggeredEntrance {
          row(item)
            .compositingGroup()
            .modifier(
              MenuRowEntranceReveal(
                progress: entranceProgress,
                bottomIndex: max(count - 1 - index, 0),
                totalCount: count,
                blur: entranceBlur,
                scale: entranceScale
              )
            )
        } else {
          row(item)
        }
      }
    }
    .padding(AttachmentMenuMetrics.padding)
    .frame(minWidth: AttachmentMenuMetrics.minimumWidth)
    .frame(width: menuWidth)
    .fixedSize(horizontal: menuWidth == nil, vertical: true)
    .coordinateSpace(.named(Self.space))
    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
  }

  private var iconInset: CGFloat {
    max(buttonCenterX - AttachmentMenuMetrics.padding - iconWidth / 2, 10)
  }

  private func label(_ item: AttachmentMenuItem) -> AttachmentMenuRowLabel {
    AttachmentMenuRowLabel(item: item, iconWidth: largeMenu ? iconWidth * 1.3 : iconWidth,
                           inset: iconInset, height: largeMenu ? rowHeight * PlusMenuTunables.menuRowHeight.value / 48 : rowHeight,
                           circularIcon: largeMenu)
  }

  @ViewBuilder
  private func row(_ item: AttachmentMenuItem) -> some View {
    if item == .paste {
      AttachmentPasteRow(label: label(item), isReady: pasteControlReady, onPaste: onPaste)
    } else {
      Button { onChoose(item) } label: { label(item) }
        .buttonStyle(AttachmentMenuRowStyle(isHighlighted: highlighted == item))
    }
  }
}

private struct AttachmentMenuRowLabel: View {
  let item: AttachmentMenuItem
  let iconWidth: CGFloat
  let inset: CGFloat
  let height: CGFloat
  var circularIcon = false

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: item.systemImage)
        .font(.body)
        .frame(width: iconWidth)
        .frame(height: circularIcon ? iconWidth : nil)
        .background(circularIcon ? Color(.tertiarySystemFill) : .clear, in: .circle)
        .accessibilityHidden(true)
      Text(item.title)
        .font(.body)
        .lineLimit(1)
      Spacer(minLength: 24)
    }
    .foregroundStyle(.primary)
    .padding(.leading, inset)
    .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
    .contentShape(.rect(cornerRadius: Self.highlightRadius))
  }

  static let highlightRadius = AttachmentMenuMetrics.cornerRadius - AttachmentMenuMetrics.padding
}

/// The system menus' highlight: a quiet fill concentric with the panel, for
/// a press or a finger sliding over the row from +.
private struct AttachmentMenuRowStyle: ButtonStyle {
  let isHighlighted: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .modifier(AttachmentMenuRowHighlight(isLit: configuration.isPressed || isHighlighted))
  }
}

private struct AttachmentMenuRowHighlight: ViewModifier {
  let isLit: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .background(
        Color(.tertiarySystemFill).opacity(isLit ? 1 : 0),
        in: .rect(cornerRadius: AttachmentMenuRowLabel.highlightRadius, style: .continuous)
      )
      // The shared press: lit at once under the finger, let go on its exit.
      .animation(Motion.press.animation(isLit ? .enter : .exit, reduceMotion: reduceMotion), value: isLit)
  }
}

/// The system paste control reads the pasteboard without the paste alert,
/// but only while the system trusts it: at full opacity, unmasked and
/// unclipped, with no filter, the size of what's touched, in legible colors,
/// and with its target's paste configuration set before the target is;
/// otherwise it dims and falls back to the alert. It always draws an opaque
/// background (a clear one turns black) and centers its title, but what's
/// drawn over it doesn't matter. So the row is the control, covered with
/// the panel's glass color, under the same icon, title, and press highlight
/// as the other rows.
private struct AttachmentPasteRow: View {
  let label: AttachmentMenuRowLabel
  var isReady = true
  let onPaste: ([NSItemProvider]) -> Void

  @State private var isPressed = false

  var body: some View {
    if isReady {
      SystemPasteControl(onPress: { isPressed = $0 }, onPaste: onPaste)
        .frame(maxWidth: .infinity, minHeight: label.height)
        .overlay {
          label
            .modifier(AttachmentMenuRowHighlight(isLit: isPressed))
            .background(
              Color(SystemPasteControl.glass),
              in: .rect(cornerRadius: AttachmentMenuRowLabel.highlightRadius, style: .continuous)
            )
            .allowsHitTesting(false)
            // The control below is the row's one element.
            .accessibilityHidden(true)
        }
    } else {
      label
        .modifier(AttachmentMenuRowHighlight(isLit: false))
        .frame(maxWidth: .infinity, minHeight: label.height)
    }
  }
}

private struct SystemPasteControl: UIViewRepresentable {
  let onPress: (Bool) -> Void
  let onPaste: ([NSItemProvider]) -> Void

  /// About the menu's glass over the session, opaque as the control
  /// requires. Simulators under-render glass: judge the match on a phone.
  static let glass = UIColor { traits in
    UIColor(white: traits.userInterfaceStyle == .dark ? 0.063 : 0.98, alpha: 1)
  }

  func makeUIView(context: Context) -> PasteTarget {
    let configuration = UIPasteControl.Configuration()
    configuration.displayMode = .labelOnly
    // Concentric with the panel, like the cover, so no corner shows past the glass.
    configuration.cornerStyle = .fixed
    configuration.cornerRadius = AttachmentMenuRowLabel.highlightRadius
    configuration.baseBackgroundColor = Self.glass
    configuration.baseForegroundColor = .label
    let target = PasteTarget()
    target.onPaste = onPaste
    target.onPress = onPress
    // Before the control takes the target, or it won't accept images.
    target.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.image.identifier])
    let control = UIPasteControl(configuration: configuration)
    control.target = target
    control.addAction(UIAction { [weak target] _ in target?.onPress(true) }, for: [.touchDown, .touchDragEnter])
    control.addAction(
      UIAction { [weak target] _ in target?.onPress(false) },
      for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel]
    )
    control.translatesAutoresizingMaskIntoConstraints = false
    target.addSubview(control)
    NSLayoutConstraint.activate([
      control.leadingAnchor.constraint(equalTo: target.leadingAnchor),
      control.topAnchor.constraint(equalTo: target.topAnchor),
      control.bottomAnchor.constraint(equalTo: target.bottomAnchor),
      control.trailingAnchor.constraint(equalTo: target.trailingAnchor),
    ])
    return target
  }

  func updateUIView(_ target: PasteTarget, context: Context) {
    target.onPaste = onPaste
    target.onPress = onPress
  }

  final class PasteTarget: UIView {
    var onPaste: ([NSItemProvider]) -> Void = { _ in }
    var onPress: (Bool) -> Void = { _ in }

    override func paste(itemProviders: [NSItemProvider]) {
      onPaste(itemProviders)
    }
  }
}

// MARK: - Menu

/// Measures where the + menu stands: the seed the glass grows from and the
/// menu's frame, and where each row rests, so choosing by a slide from +
/// never depends on the glass mid-flight. Draws nothing: the menu itself is
/// `PlusMenuGlassSurface`'s, hosted above the keyboard.
struct AttachmentMenuMeasure: View {
  let anchors: AttachmentMenuAnchors
  let items: [AttachmentMenuItem]

  @ScaledMetric(relativeTo: .body) private var measuredRowHeight: CGFloat = 48
  /// Each row's frame within the rows, from the measuring copy.
  @State private var rowFrames: [AttachmentMenuItem: CGRect] = [:]

  private struct Frames: Equatable {
    /// The measure's origin in `AttachmentMenuAnchors.space`.
    var origin: CGPoint
    var button: CGRect
    var seed: CGRect
    var menu: CGRect
  }

  var body: some View {
    GeometryReader { proxy in
      let frames = frames(in: proxy)
      ZStack(alignment: .topLeading) {
        measuringRows(frames)
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
      .onChange(of: restingRows(frames), initial: true) { _, rows in
        anchors.rows = rows
      }
      .onChange(of: frames.seed.offsetBy(dx: frames.origin.x, dy: frames.origin.y), initial: true) { _, seed in
        anchors.seed = seed
      }
      .onChange(of: frames.menu.offsetBy(dx: frames.origin.x, dy: frames.origin.y), initial: true) { _, menu in
        anchors.menu = menu
      }
      .onChange(of: frames.button.midX - frames.menu.minX, initial: true) { _, centerX in
        if centerX > 0, abs(anchors.buttonCenterXInMenu - centerX) > 0.5 {
          anchors.buttonCenterXInMenu = centerX
        }
      }
    }
    .ignoresSafeArea(.keyboard)
    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
  }

  // MARK: Layout

  private func frames(in proxy: GeometryProxy) -> Frames {
    // Row membership can change while the measuring copy is hidden (Location).
    // Its old measured height must never reserve a blank row on the next open.
    let rowsSize = CGSize(
      width: proxy.size.width * PlusMenuTunables.menuWidth.value,
      height: measuredRowHeight * PlusMenuTunables.menuRowHeight.value / 48 * CGFloat(items.count) + AttachmentMenuMetrics.padding * 2
    )
    let origin = proxy.frame(in: .named(AttachmentMenuAnchors.space)).origin
    let local = { (rect: CGRect) in rect.offsetBy(dx: -origin.x, dy: -origin.y) }
    let button = local(anchors.button)
    let composer = local(anchors.composer)
    let seedSize = AttachmentMenuMetrics.seedSize
    // Its foot below the composer's, short of the screen's bottom edge.
    let global = proxy.frame(in: .global)
    let keyboardTop = DockedKeyboard.frameInScreen.flatMap { keyboard in
      keyboard.height > 0 && keyboard.minY < global.maxY ? keyboard.minY - global.minY : nil
    }
    let foot = PlusMenuPlacement.foot(
      composer: composer, screenBottom: proxy.size.height + proxy.safeAreaInsets.bottom,
      keyboardTop: keyboardTop, drop: PlusMenuTunables.menuDrop.value
    )
    let seed = CGRect(x: button.midX - seedSize / 2, y: button.midY - seedSize / 2, width: seedSize, height: seedSize)
    let menu = CGRect(
      x: composer.minX + PlusMenuTunables.menuInset.value, y: foot - rowsSize.height,
      width: min(rowsSize.width, composer.width), height: rowsSize.height
    )
    return Frames(origin: origin, button: button, seed: seed, menu: menu)
  }

  /// Where each row rests while the menu is open, in the anchors' space.
  private func restingRows(_ frames: Frames) -> [AttachmentMenuItem: CGRect] {
    let origin = CGPoint(x: frames.origin.x + frames.menu.minX, y: frames.origin.y + frames.menu.minY)
    return rowFrames
      .filter { items.contains($0.key) }
      .mapValues { $0.offsetBy(dx: origin.x, dy: origin.y) }
  }

  /// Measures the rows where nothing can see or reach them.
  private func measuringRows(_ frames: Frames) -> some View {
    AttachmentMenuRows(
      items: items,
      buttonCenterX: frames.button.midX - frames.menu.minX,
      largeMenu: true, menuWidth: frames.menu.width,
      onRowFrame: { item, frame in rowFrames[item] = frame }
    )
    .hidden()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

}

/// Smoothstep from `from` to `to` at `x`: an eased 0–1 ramp.
nonisolated func attachmentMenuSmoothstep(_ from: CGFloat, _ to: CGFloat, _ x: CGFloat) -> CGFloat {
  let t = min(max((x - from) / (to - from), 0), 1)
  return t * t * (3 - 2 * t)
}

/// Staggers the + menu's rows bottom-up out of the + seed (and back into it on
/// close), each row unblurring, scaling from `.bottomLeading`, and lifting into
/// its slot as one composited layer.
private struct MenuRowEntranceReveal: ViewModifier, Animatable {
  var progress: CGFloat
  let bottomIndex: Int
  let totalCount: Int
  let blur: CGFloat
  let scale: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func body(content: Content) -> some View {
    let clamped = min(max(progress, 0), 1)
    // `Motion.staggerStep` apart (the group within `staggerCap`), as shares
    // of the one open spring that carries every row.
    let open = max(Motion.panelOpen.curve().duration, 0.01)
    let stagger: CGFloat = totalCount > 1 ? CGFloat(Motion.staggerStep.value / open) : 0
    let delay = CGFloat(MotionRole.staggerDelay(index: bottomIndex) / open)
    let span = max(PlusMenuTunables.rowSpan.value - CGFloat(max(totalCount - 1, 0)) * stagger, 0.25)
    let eased = attachmentMenuSmoothstep(delay, delay + span, clamped)
    let currentScale = scale + (1 - scale) * eased
    let lift = (1 - eased) * (5 + CGFloat(bottomIndex) * 3)
    content
      .scaleEffect(currentScale, anchor: .bottomLeading)
      .offset(y: blur > 0 ? lift : 0)
      .blur(radius: (1 - eased) * blur)
      .opacity(Double(eased))
  }
}

/// What the composer's dismiss area closes. It reaches over the whole
/// transcript, so it's mounted only for something on screen.
nonisolated enum ComposerDismissTarget: Equatable {
  case attachmentMenu
  case autocomplete

  static func current(attachmentMenuOpen: Bool, autocompleteOpen: Bool, autocompleteDrawn: Bool) -> Self? {
    if attachmentMenuOpen { return .attachmentMenu }
    // A request panel or a call's rows hold the glass: its rows aren't there.
    if autocompleteOpen, autocompleteDrawn { return .autocomplete }
    return nil
  }
}

/// Dismisses the menu on a tap or a downward drag.
struct AttachmentMenuDismissArea: View {
  let onDismiss: () -> Void
  var extent: CGFloat?

  var body: some View {
    Color.clear
      .contentShape(.rect)
      .frame(width: extent, height: extent)
      .onTapGesture(perform: onDismiss)
      .gesture(
        DragGesture(minimumDistance: 12).onEnded { value in
          if value.translation.height > 30 || value.predictedEndTranslation.height > 120 { onDismiss() }
        }
      )
      .accessibilityHidden(true)
  }
}
