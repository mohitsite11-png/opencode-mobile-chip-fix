import SwiftUI
import UIKit

/// The All Photos / Add N Photos pill and its knobs.
nonisolated enum PhotoPillTunables {
  /// Off: an accent layer over the glass fades in. On: the glass's own tint
  /// changes, which may rebuild the glass.
  static let systemTint = Tunable<Bool>("composer.photoPill.systemTint", "Photo pill (UIKit) tints the glass itself", default: false)
  static let tintOpacity = Tunable<Double>("composer.photoPill.tintOpacity", "Photo pill (UIKit) tint opacity", default: 1, in: 0...1, step: 0.05)
  static let countRoll = Tunable<CGFloat>("composer.photoPill.countRoll", "Photo pill (UIKit) count roll (pt)", default: 6, in: 0...16, step: 0.5)

  static func register(in store: TuningStore = .shared) {
    store.register(systemTint)
    store.register(tintOpacity)
    store.register(countRoll)
  }
}

/// The pill in UIKit: its frame is fixed at the widest the pill gets,
/// and the glass capsule inside is what animates, trailing-anchored, so the
/// rendered glass follows one UIKit spring (`Motion.layout`, the foot row's
/// own) instead of SwiftUI's frame.
///
/// The tap is SwiftUI's, on the capsule's resting rect: the photo sheet's
/// backdrop dismisses on a SwiftUI tap, and a UIKit-only tap under it let both
/// fire, the dismissal first, so Add found no picks (phone, Oct 21).
struct PlusPhotoPillControl: View {
  let count: Int
  let isLimited: Bool
  let onAllPhotos: () -> Void
  let onSelectMore: () -> Void
  let onAdd: () -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let metrics = PhotoPillMetrics(category: UIContentSizeCategory(dynamicTypeSize))
    let padding = PlusMenuTunables.allPhotosPadding.value
    let action = { count > 0 ? onAdd() : onAllPhotos() }
    PlusPhotoPillUIKit(count: count, isLimited: isLimited, onAllPhotos: onAllPhotos,
                       onSelectMore: onSelectMore, onTap: action)
      .contentShape(PhotoPillHitRect(width: metrics.pillWidth(for: count, padding: padding, scale: displayScale),
                                     height: PlusPhotoSheetFoot.height))
      .onTapGesture(perform: action)
  }
}

/// The capsule's resting rect at the trailing edge of the reserved frame.
nonisolated private struct PhotoPillHitRect: Shape {
  var width: CGFloat
  var height: CGFloat

  func path(in rect: CGRect) -> Path {
    Path(CGRect(x: rect.maxX - width, y: rect.midY - height / 2, width: width, height: height))
  }
}

/// Text widths for the pill at a text size, shared by the UIKit view and the
/// SwiftUI hit rect.
struct PhotoPillMetrics {
  var font: UIFont
  var digitFont: UIFont
  var all: CGFloat
  var add: CGFloat
  var space: CGFloat
  var digit: CGFloat
  var word: CGFloat
  var suffix: CGFloat
  var lineHeight: CGFloat

  init(category: UIContentSizeCategory) {
    let capped: UIContentSizeCategory = category > .accessibilityMedium ? .accessibilityMedium : category
    let size = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: capped)).pointSize
    font = .systemFont(ofSize: size, weight: .semibold)
    digitFont = .monospacedDigitSystemFont(ofSize: size, weight: .semibold)
    func width(_ text: String, _ font: UIFont) -> CGFloat {
      (text as NSString).size(withAttributes: [.font: font]).width
    }
    all = width("All", font)
    add = width("Add", font)
    space = width(" ", font)
    digit = width("0", digitFont)
    word = width("Photo", font)
    suffix = width("s", font)
    lineHeight = ceil(font.lineHeight)
  }

  func prefixWidth(for count: Int) -> CGFloat {
    count == 0 ? all + space : addWidth(for: count)
  }

  func addWidth(for count: Int) -> CGFloat {
    add + space + CGFloat(String(max(1, count)).count) * digit + space
  }

  func suffixFraction(for count: Int) -> CGFloat { count == 1 ? 0 : 1 }

  func pillWidth(for count: Int, padding: CGFloat, scale: CGFloat) -> CGFloat {
    let label = prefixWidth(for: count) + word + suffix * suffixFraction(for: count)
    let scale = scale > 0 ? scale : 3
    return ceil((label + 2 * padding) * scale) / scale
  }
}

struct PlusPhotoPillUIKit: UIViewRepresentable {
  let count: Int
  let isLimited: Bool
  let onAllPhotos: () -> Void
  let onSelectMore: () -> Void
  let onTap: () -> Void

  func makeUIView(context: Context) -> PhotoPillView {
    let view = PhotoPillView()
    view.setCount(count, animated: false)
    return view
  }

  func updateUIView(_ view: PhotoPillView, context: Context) {
    view.onTap = onTap
    view.menuItems = { [count, isLimited, onAllPhotos, onSelectMore] in
      var items: [UIMenuElement] = []
      if count > 0 {
        items.append(UIAction(title: "All Photos", image: UIImage(systemName: "photo.on.rectangle")) { _ in onAllPhotos() })
      }
      if isLimited {
        items.append(UIAction(title: "Select More Photos…", image: UIImage(systemName: "photo.badge.plus")) { _ in onSelectMore() })
      }
      return items
    }
    view.padding = PlusMenuTunables.allPhotosPadding.value
    view.setCount(count, animated: view.window != nil)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: PhotoPillView, context: Context) -> CGSize? {
    CGSize(width: uiView.reservedWidth(for: count), height: PlusPhotoSheetFoot.height)
  }
}

final class PhotoPillView: UIView, UIContextMenuInteractionDelegate {
  var onTap: () -> Void = {}
  var menuItems: () -> [UIMenuElement] = { [] }
  var padding: CGFloat = 18 {
    didSet { if padding != oldValue { setNeedsLayout() } }
  }

  private let glass = PhotoPillGlassView(effect: nil)
  private let tintView = UIView()
  private let allLabel = UILabel()
  private let addGroup = UIView()
  private let addLabel = UILabel()
  private var countLabel = UILabel()
  private let wordLabel = UILabel()
  /// White copies of Photo and s over the tint: they crossfade with it, so
  /// no colour change needs a transition (a CATransition popped All in).
  private let wordTintLabel = UILabel()
  private let suffixClip = UIView()
  private let suffixLabel = UILabel()
  private let suffixTintLabel = UILabel()

  private(set) var count = -1
  private var systemTint = false
  private var laidOutBounds: CGRect = .null

  private var metrics = PhotoPillMetrics(category: .large)

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    glass.cornerConfiguration = .capsule()
    glass.effect = Self.glassEffect(tint: nil)
    addSubview(glass)

    tintView.isUserInteractionEnabled = false
    tintView.backgroundColor = .tintColor
    tintView.cornerConfiguration = .capsule()
    tintView.alpha = 0
    glass.contentView.addSubview(tintView)

    allLabel.text = "All"
    addLabel.text = "Add"
    wordLabel.text = "Photo"
    wordTintLabel.text = "Photo"
    suffixLabel.text = "s"
    suffixTintLabel.text = "s"
    for label in [allLabel, wordLabel, suffixLabel] { label.textColor = .label }
    for label in [addLabel, countLabel, wordTintLabel, suffixTintLabel] { label.textColor = .white }
    suffixClip.clipsToBounds = true
    suffixClip.addSubview(suffixLabel)
    suffixClip.addSubview(suffixTintLabel)
    addGroup.addSubview(addLabel)
    addGroup.addSubview(countLabel)
    for view in [allLabel, addGroup, wordLabel, wordTintLabel, suffixClip] as [UIView] {
      view.isUserInteractionEnabled = false
      glass.contentView.addSubview(view)
    }

    glass.addInteraction(UIContextMenuInteraction(delegate: self))
    glass.isAccessibilityElement = true
    glass.accessibilityTraits = .button
    glass.onActivate = { [weak self] in self?.onTap() }
    glass.showsLargeContentViewer = true
    glass.addInteraction(UILargeContentViewerInteraction())
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: PhotoPillView, _) in
      self.measure()
      self.layoutPill()
    }
    measure()
    #if DEBUG || MOTION_PROBE
    MotionProbe.register("photoPill.uikit", view: self) { view in
      guard let pill = view as? PhotoPillView, let window = pill.window else { return [] }
      return pill.probeSamples(in: window)
    }
    #endif
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// The widest the pill gets for counts up to `count`'s digits (two at least),
  /// so SwiftUI's frame stays put while the glass inside animates.
  func reservedWidth(for count: Int) -> CGFloat {
    max(pillWidth(for: 0), pillWidth(for: max(count, 10)))
  }

  private func pillWidth(for count: Int) -> CGFloat {
    metrics.pillWidth(for: count, padding: padding, scale: traitCollection.displayScale)
  }

  func setCount(_ newValue: Int, animated: Bool) {
    let tint = PhotoPillTunables.systemTint.value
    guard newValue != count || tint != systemTint else { return }
    let old = count
    count = newValue
    systemTint = tint
    let title = newValue == 0 ? "All Photos" : newValue == 1 ? "Add 1 Photo" : "Add \(newValue) Photos"
    glass.accessibilityLabel = title
    glass.largeContentTitle = title
    glass.accessibilityIdentifier = newValue > 0 ? "plus-photo-add" : "plus-photo-all-photos"
    guard animated, old >= 0, window != nil else {
      for view in [allLabel, addGroup] {
        view.layer.removeAnimation(forKey: "photoPill.prefix")
        view.layer.removeAnimation(forKey: "transform")
        view.transform = .identity
      }
      UIView.performWithoutAnimation {
        setCountText(max(1, newValue))
        layoutPill()
        applyPrefixAlpha()
      }
      return
    }
    #if DEBUG || MOTION_PROBE
    MotionProbe.burst("photoPill.uikit", event: "\(old)->\(newValue)")
    #endif
    let reduceMotion = MotionReduce.isEnabled
    rollCount(from: max(1, old), to: max(1, newValue), reduceMotion: reduceMotion)
    if reduceMotion {
      Motion.layout.animate(reduceMotion: true) {
        self.layoutPill()
        self.applyPrefixAlpha()
      }
      return
    }
    Motion.layout.animate(reduceMotion: false) {
      self.layoutPill()
    }
    if (old == 0) != (newValue == 0) {
      // They cross on the same frame: the new prefix never waits for the old
      // one to leave (Kit: “these are staggered”, “Photo” alone mid-swap).
      let outgoing: UIView = newValue > 0 ? allLabel : addGroup
      let incoming: UIView = newValue > 0 ? addGroup : allLabel
      let scale = Motion.swapScale.value
      let small = CGAffineTransform(scaleX: scale, y: scale)
      if (incoming.layer.presentation() ?? incoming.layer).opacity < 0.01 {
        UIView.performWithoutAnimation { incoming.transform = small }
      }
      Self.fade(outgoing, to: 0, .exit)
      Self.fade(incoming, to: 1, .enter)
      Motion.swap.animate(.exit, reduceMotion: false) {
        outgoing.transform = small
      }
      Motion.swap.animate(.enter, reduceMotion: false) {
        incoming.transform = .identity
      }
    }
  }

  /// An opacity fade on `Motion.swap` from what's drawn now, so a swap
  /// reversed mid-flight starts where the eye is.
  private static func fade(_ view: UIView, to target: CGFloat, _ phase: MotionPhase) {
    let layer = view.layer
    let from = (layer.presentation() ?? layer).opacity
    layer.removeAnimation(forKey: "photoPill.prefix")
    view.alpha = target
    layer.add(Motion.swap.caFade(from: from, to: Float(target), phase, reduceMotion: false), forKey: "photoPill.prefix")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds != laidOutBounds else { return }
    laidOutBounds = bounds
    layoutPill()
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    glass.frame.contains(point)
  }

  // MARK: Layout

  /// Frames for `count`: the capsule trailing-anchored, the label inside it
  /// laid out from its leading edge, and both prefixes ending where Photo starts.
  private func layoutPill() {
    let height = PlusPhotoSheetFoot.height
    let width = pillWidth(for: max(count, 0))
    glass.frame = CGRect(x: bounds.maxX - width, y: (bounds.height - height) / 2, width: width, height: height)
    tintView.frame = CGRect(x: 0, y: 0, width: width, height: height)
    tintView.alpha = systemTint || count <= 0 ? 0 : PhotoPillTunables.tintOpacity.value
    if systemTint { glass.effect = Self.glassEffect(tint: count > 0 ? .tintColor : nil) }
    else if (glass.effect as? UIGlassEffect)?.tintColor != nil { glass.effect = Self.glassEffect(tint: nil) }

    let line = metrics.lineHeight
    let y = (height - line) / 2
    let prefixEnd = padding + metrics.prefixWidth(for: max(count, 0))
    let allWidth = metrics.all + metrics.space
    let addWidth = metrics.addWidth(for: max(count, 1))
    // Bounds and centre, not frame: the prefixes carry a scale while they swap.
    Self.place(allLabel, CGRect(x: prefixEnd - allWidth, y: y, width: allWidth, height: line))
    Self.place(addGroup, CGRect(x: prefixEnd - addWidth, y: y, width: addWidth, height: line))
    addLabel.frame = CGRect(x: 0, y: 0, width: metrics.add + metrics.space, height: line)
    let countWidth = addWidth - metrics.add - 2 * metrics.space
    countLabel.frame = CGRect(x: metrics.add + metrics.space, y: 0, width: countWidth, height: line)
    let onTint: CGFloat = count > 0 ? 1 : 0
    wordLabel.frame = CGRect(x: prefixEnd, y: y, width: metrics.word, height: line)
    wordTintLabel.frame = wordLabel.frame
    wordLabel.alpha = 1 - onTint
    wordTintLabel.alpha = onTint
    let fraction = metrics.suffixFraction(for: max(count, 0))
    suffixClip.frame = CGRect(x: prefixEnd + metrics.word, y: y, width: metrics.suffix * fraction, height: line)
    suffixLabel.frame = CGRect(x: 0, y: 0, width: metrics.suffix, height: line)
    suffixTintLabel.frame = suffixLabel.frame
    suffixLabel.alpha = fraction * (1 - onTint)
    suffixTintLabel.alpha = fraction * onTint
  }

  private static func place(_ view: UIView, _ rect: CGRect) {
    view.bounds = CGRect(origin: .zero, size: rect.size)
    view.center = CGPoint(x: rect.midX, y: rect.midY)
  }

  private func applyPrefixAlpha() {
    allLabel.alpha = count == 0 ? 1 : 0
    addGroup.alpha = count > 0 ? 1 : 0
  }

  private func measure() {
    metrics = PhotoPillMetrics(category: traitCollection.preferredContentSizeCategory)
    for label in [allLabel, addLabel, wordLabel, wordTintLabel, suffixLabel, suffixTintLabel] { label.font = metrics.font }
    for case let label as UILabel in addGroup.subviews where label !== addLabel { label.font = metrics.digitFont }
  }

  // MARK: Count, colour

  private func setCountText(_ value: Int) {
    countLabel.text = String(value)
    countLabel.textAlignment = .center
  }

  /// The old number slides out and fades as the new one slides in, up when it
  /// grows, on the pill's own `Motion.layout`; under Reduce Motion it only fades.
  private func rollCount(from old: Int, to new: Int, reduceMotion: Bool) {
    guard old != new else { return }
    let outgoing = countLabel
    let incoming = UILabel()
    incoming.font = metrics.digitFont
    incoming.textColor = .white
    incoming.isUserInteractionEnabled = false
    countLabel = incoming
    setCountText(new)
    addGroup.addSubview(incoming)
    let roll = MotionReduce.offset(PhotoPillTunables.countRoll.value * (new > old ? 1 : -1), reduceMotion: reduceMotion)
    UIView.performWithoutAnimation {
      incoming.frame = outgoing.frame
      incoming.transform = CGAffineTransform(translationX: 0, y: roll)
      incoming.alpha = 0
    }
    Motion.layout.animate(reduceMotion: reduceMotion) {
      incoming.transform = .identity
      incoming.alpha = 1
      outgoing.transform = CGAffineTransform(translationX: 0, y: -roll)
      outgoing.alpha = 0
    } completion: { _ in
      outgoing.removeFromSuperview()
    }
  }

  private static func glassEffect(tint: UIColor?) -> UIGlassEffect {
    let effect = UIGlassEffect(style: .regular)
    effect.isInteractive = true
    effect.tintColor = tint
    return effect
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
    let items = menuItems()
    guard !items.isEmpty else { return nil }
    return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: items) })
  }

  #if DEBUG || MOTION_PROBE
  /// The capsule and the label, as drawn, plus every layer inside the glass
  /// (its backdrop and shape layers are what the eye sees).
  private func probeSamples(in window: UIWindow) -> [MotionProbe.Sample] {
    func label(_ name: String, _ label: UILabel, alphaOf: [UIView] = []) -> MotionProbe.Sample {
      var sample = MotionProbe.sample(name, layer: label.layer, in: window)
      // Drawn opacity: the label's times its containers'.
      sample.opacity *= alphaOf.reduce(1) { $0 * ($1.layer.presentation() ?? $1.layer).opacity }
      sample.text = label.text
      sample.color = MotionProbe.hex(label.textColor, traits: traitCollection)
      sample.fontSize = label.font.pointSize
      return sample
    }
    var glassSample = MotionProbe.sample("glass", layer: glass.layer, in: window)
    glassSample.color = MotionProbe.hex(.secondarySystemFill, traits: traitCollection)
    var tintSample = MotionProbe.sample("tint", layer: tintView.layer, in: window)
    tintSample.color = MotionProbe.hex(tintView.backgroundColor ?? .tintColor, traits: traitCollection)
    var samples = [
      glassSample,
      tintSample,
      label("label.prefixAll", allLabel),
      label("label.prefixAdd", addLabel, alphaOf: [addGroup]),
      label("label.word", wordLabel),
      label("label.wordTint", wordTintLabel),
      label("label.suffix", suffixLabel, alphaOf: [suffixClip]),
      label("label.suffixTint", suffixTintLabel, alphaOf: [suffixClip]),
    ]
    // The s is wiped by its clip: its visible box is the clip's.
    samples[6].frame = MotionProbe.windowFrame(of: suffixClip.layer, in: window)
    samples[7].frame = samples[6].frame
    for case let (index, count as UILabel) in addGroup.subviews.enumerated() where count !== addLabel {
      samples.append(label("label.count" + (count === countLabel ? "" : ".out\(index)"), count, alphaOf: [addGroup]))
    }
    var stack = glass.layer.sublayers ?? []
    var visited = 0
    while let layer = stack.popLast(), visited < 40 {
      visited += 1
      if layer === glass.contentView.layer { continue }
      let id = String(UInt(bitPattern: ObjectIdentifier(layer).hashValue) & 0xFFFFFF, radix: 16)
      samples.append(MotionProbe.sample("glass.sub:" + id, layer: layer, in: window))
      stack.append(contentsOf: (layer.sublayers ?? []).reversed())
    }
    return samples
  }
  #endif
}

/// The capsule: one accessibility element, activated like a tap.
final class PhotoPillGlassView: UIVisualEffectView {
  var onActivate: () -> Void = {}

  override func accessibilityActivate() -> Bool {
    onActivate()
    return true
  }
}
