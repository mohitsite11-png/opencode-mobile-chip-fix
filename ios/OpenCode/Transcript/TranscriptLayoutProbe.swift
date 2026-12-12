import UIKit

/// Content-free breadcrumbs for the hosted-cell boundary. Internal builds
/// report only abnormal pressure, including the row kind in the phone journal.
/// The lab can stop well before a recursive layout exhausts the main stack.
final class TranscriptLayoutProbe {
  var rowKind = "list"
  var sessionID: String?
  private var epoch: UInt = 0
  private(set) var depth = 0
  private(set) var passes = 0
  private(set) var maximumDepth = 0

  private static var turn: UInt = 1
  private static let observer: CFRunLoopObserver = {
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
      MainActor.assumeIsolated { turn &+= 1 }
    }!
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    return observer
  }()

  func enter(_ phase: String) {
    guard InternalBuild.isEnabled else { return }
    _ = Self.observer
    if epoch != Self.turn {
      epoch = Self.turn
      passes = 0
    }
    depth += 1
    passes += 1
    maximumDepth = max(maximumDepth, depth)
    if depth == 4 || depth == 8 || passes == 128 || passes == 512 {
      LabMarks.mark("transcript_layout_pressure(\(phase),\(rowKind),depth=\(depth),passes=\(passes))", sessionID: sessionID)
    }
#if DEBUG
    if ProcessInfo.processInfo.arguments.contains("-lab-layout-trap") {
      precondition(depth < 16 && passes < 1024, "Transcript layout did not settle: \(phase), \(rowKind)")
    }
#endif
  }

  func leave() {
    guard InternalBuild.isEnabled else { return }
    depth -= 1
  }
}

final class TranscriptHostingCell: UICollectionViewCell {
  let layoutProbe = TranscriptLayoutProbe()
  /// What this cell's loading row shows, while it hosts one: pausing its pulse
  /// re-hosts these inputs even after the row has left the snapshot.
  var emptyRow: TranscriptEmptyRow?
  /// The height the list gives the row for its measured height and current
  /// frame: shorter while it grows in. Its content stays laid out at full
  /// height, pinned to the top, and the cell clips it behind a soft edge.
  var fittedHeight: ((_ measured: CGFloat, _ frame: CGRect) -> CGFloat)?
  /// The row's full height, laid out and clipped while it grows.
  private var measuredHeight: CGFloat = 0
  /// The size SwiftUI measured the hosted row at, and the width it was
  /// offered. Nil once the row's content may have changed: the list
  /// configuring it (`prepareCell`), reuse, a text-size change, or content
  /// that changed size by itself (`invalidateMeasurement`). Read only while
  /// `reusesMeasurement`; every other sizing measures and refreshes it.
  private var measurement: (width: CGFloat, size: CGSize)?
  /// Set by the list around a growth's frame (`RowGrowth`), which changes
  /// only the height the row is given, never its content: the cell answers
  /// from its last measurement instead of measuring SwiftUI again.
  var reusesMeasurement = false
#if DEBUG
  /// Hosted SwiftUI measurements this cell ran, for tests.
  private(set) var swiftUIMeasurementsForTesting = 0
#endif

  override init(frame: CGRect) {
    super.init(frame: frame)
    // Text size or weight changing re-lays out the hosted row by itself.
    registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) { (cell: TranscriptHostingCell, _) in
      cell.invalidateMeasurement()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// The hosted content is about to change size by itself (an image's shape
  /// arriving, `imageContentRevised`): the next sizing measures it.
  func invalidateMeasurement() {
    measurement = nil
  }
  /// While the row grows, its bottom fades out over this distance instead of
  /// a hard clip. The fade narrows with what is left to show, so the settled
  /// row has none.
  static var growthFade: CGFloat { TranscriptTunables.growthSoftEdge.value }
  private var growthMask: CAGradientLayer?
  /// How tall the row stood when this growth began: what was already shown
  /// there stays at full strength, so only what the growth brings fades in
  /// (a streamed line wrapping onto a new one never dims the line above).
  private var growthStart: CGFloat?
  /// The fade drawn last frame, and the height it was drawn at. The fade
  /// widens no faster than the row grows, so no pixel ever dims: a new line
  /// arriving mid-growth would otherwise widen it at once and darken the
  /// line still easing in.
  private var growthFadeWidth: CGFloat = 0
  private var growthFadeHeight: CGFloat = 0
  /// The growth ended with its edge still soft: the edge eases away rather
  /// than the faded line brightening at once.
  private var growthMaskLeaving = false
  private static let growthMaskLeaveKey = "transcript.growth.leave"
  var hasGrowthMask: Bool { growthMask != nil }

  /// Where a growing row's soft edge stands, so a row reloaded into another
  /// cell mid-growth carries on with it rather than starting at a hard edge.
  struct GrowthEdge: Equatable {
    var start: CGFloat
    var width: CGFloat
    var height: CGFloat
  }

  var growthEdge: GrowthEdge? {
    guard let growthStart, !growthMaskLeaving else { return nil }
    return GrowthEdge(start: growthStart, width: growthFadeWidth, height: growthFadeHeight)
  }

  /// Picks up a growth another cell showed for this row (`growthEdge`).
  func adoptGrowthEdge(_ edge: GrowthEdge) {
    guard growthStart == nil else { return }
    growthStart = edge.start
    growthFadeWidth = edge.width
    growthFadeHeight = edge.height
  }

  /// The soft edge as drawn now (pt), leaving included.
  var drawnGrowthFade: CGFloat {
    guard let mask = growthMask else { return 0 }
    let shown = mask.presentation() ?? mask
    guard let locations = shown.locations, locations.count == 3 else { return 0 }
    return max(0, CGFloat(1 - locations[1].doubleValue) * shown.bounds.height)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    // A row's entrance belongs to that row, not the next one in this cell.
    contentView.layer.removeAnimation(forKey: "transcript.entrance")
    fittedHeight = nil
    measuredHeight = 0
    measurement = nil
    reusesMeasurement = false
    growthStart = nil
    clipsToBounds = false
    emptyRow = nil
    traceMaskDrop("reuse")
    removeGrowthMask()
  }

  override func layoutSubviews() {
    layoutProbe.enter("cell-layout")
    defer { layoutProbe.leave() }
    super.layoutSubviews()
    updateGrowthMask()
  }

  override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    layoutProbe.enter("cell-sizing")
    defer { layoutProbe.leave() }
    guard let fittedHeight else { return measure(attributes) }
    let fitted: UICollectionViewLayoutAttributes
    if reusesMeasurement, let measurement, abs(measurement.width - attributes.frame.width) < 0.5,
       let copy = attributes.copy() as? UICollectionViewLayoutAttributes {
      copy.frame.size = measurement.size
      fitted = copy
    } else {
      fitted = measure(attributes)
      measurement = (attributes.frame.width, fitted.frame.size)
    }
    let measured = fitted.frame.height
    let height = fittedHeight(measured, attributes.frame)
    measuredHeight = measured
    clipsToBounds = height < measured - 0.5
    fitted.frame.size.height = height
    return fitted
  }

  /// UIKit's own sizing: the hosted SwiftUI row measured at the offered width.
  private func measure(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
#if DEBUG
    swiftUIMeasurementsForTesting += 1
#endif
    return super.preferredLayoutAttributesFitting(attributes)
  }

  /// A gradient on the content's layer: opaque down to the fade, clear at
  /// the cell's edge. One small mask on a row for the length of its growth.
  private func updateGrowthMask() {
    let height = bounds.height
    let layer = contentView.layer
    guard clipsToBounds, measuredHeight - height > 0.5 else {
      growthStart = nil
      growthFadeWidth = 0
      leaveGrowthMask(height: height)
      return
    }
    if growthMaskLeaving, let mask = growthMask {
      // Growing again while the last edge clears: carry on from it.
      let shown = drawnGrowthFade
      mask.removeAnimation(forKey: Self.growthMaskLeaveKey)
      growthMaskLeaving = false
      growthStart = max(0, height - shown)
      growthFadeWidth = shown
      growthFadeHeight = height
    }
    let start = min(growthStart ?? height, height)
    if growthStart == nil { growthFadeHeight = height }
    growthStart = start
    let room = max(0, height - growthFadeHeight)
    let fade = min(Self.growthFade, measuredHeight - height, height - start, growthFadeWidth + room)
    growthFadeWidth = max(0, fade)
    growthFadeHeight = height
    guard fade > 0.5 else {
      // Nothing new on show yet: a hard edge at what was already there. An
      // edge still showing (a promotion took the growth over) eases out.
      leaveGrowthMask(height: height)
      return
    }
    let mask = growthMask ?? CAGradientLayer()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if growthMask == nil {
      mask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
      mask.startPoint = CGPoint(x: 0.5, y: 0)
      mask.endPoint = CGPoint(x: 0.5, y: 1)
      growthMask = mask
    }
    // A new content configuration can bring a new content view.
    if layer.mask !== mask { layer.mask = mask }
    mask.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: height)
    mask.locations = [0, NSNumber(value: Double((height - fade) / height)), 1]
    CATransaction.commit()
  }

  /// The growth is over: a soft edge still showing eases to nothing, so the
  /// line it faded brightens over a moment instead of in one frame (at once
  /// under Reduce Motion, where the height landed at once too).
  private func leaveGrowthMask(height: CGFloat) {
    guard let mask = growthMask else { return }
    // Off screen nothing is seen, and nothing would finish the ease.
    guard contentView.layer.mask === mask, height > 0.5, window != nil else {
      traceMaskDrop(contentView.layer.mask === mask ? "offscreen" : "content-view")
      removeGrowthMask()
      return
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    mask.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: height)
    CATransaction.commit()
    guard !growthMaskLeaving else { return }
    let from = (mask.presentation() ?? mask).locations
    // Reduce Motion: the height landed at once, so its edge goes with it.
    guard drawnGrowthFade > 1, let from, !MotionReduce.isEnabled else {
      removeGrowthMask()
      return
    }
    growthMaskLeaving = true
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self, weak mask] in
      guard let self, let mask, self.growthMask === mask, self.growthMaskLeaving else { return }
      self.removeGrowthMask()
    }
    // The faded line brightens as `Motion.swap` brings a change in.
    let leave = Motion.swap.caAnimation(keyPath: "locations", from: from, to: [0, 1, 1], reduceMotion: false)
    mask.locations = [0, 1, 1]
    mask.add(leave, forKey: Self.growthMaskLeaveKey)
    CATransaction.commit()
  }

  /// A soft edge that disappears in one frame, and why (motion audit).
  private func traceMaskDrop(_ reason: String) {
    guard TranscriptMotionTrace.isActive, window != nil, drawnGrowthFade > 1 else { return }
    TranscriptMotionTrace.shared.note("land", ["id": String(format: "mask %.1f pt %@", drawnGrowthFade, reason)])
  }

  private func removeGrowthMask() {
    growthMaskLeaving = false
    guard let mask = growthMask else { return }
    mask.removeAllAnimations()
    if contentView.layer.mask === mask { contentView.layer.mask = nil }
    growthMask = nil
  }
}

extension TranscriptEntry {
  /// Deliberately excludes text, paths, commands, model names and row IDs.
  var layoutKind: String {
    switch self {
    case .userGroup: return "user"
    case .toolGroup: return "tools"
    case .replyEnd: return "reply-end"
    case let .single(.assistantMarkdown(_, blocks, _)):
      if blocks.contains(where: { if case .table = $0.kind { true } else { false } }) { return "table" }
      if blocks.contains(where: { if case .code = $0.kind { true } else { false } }) { return "code" }
      return "markdown"
    case .single(.compaction): return "compaction"
    case .single(.modelSwitch): return "model-switch"
    case .single: return "other"
    }
  }
}
