import QuartzCore
import UIKit

/// Frame-level lab instrumentation. It is intentionally launch-argument gated
/// because a display link and per-frame logging do not belong in normal runs.
///
/// Besides the offset it measures what the reader sees: the on-screen
/// movement of the first visible row, per 60 Hz frame. Its display link
/// starts before any motion, so it samples each frame before motion steps. Following, content may only move up; browsing,
/// it may not move at all. Motion the reader starts (dragging, jump to
/// latest), the session opening, the keyboard, and Reduce Motion are exempt.
/// The worst cases are published as the list's accessibility value.
final class TranscriptScrollTrace {
  struct Probe {
    var anchorID: String?
    /// Where a row is now, so a row followed from the previous frame is
    /// measured even after another becomes the first visible one.
    var minY: (String) -> CGFloat?
    var isFollowing: Bool
    var trailingSpace: CGFloat
    var isExempt: Bool
    /// The last row whose top is above the composer, the rows on screen,
    /// and where any row's top is now.
    var tailID: String?
    var visibleIDs: [String] = []
    /// Rows on screen fading at their growing edge.
    var maskedRows = 0
    /// Pieces of streamed text that have faded in so far.
    var textArrivals = 0
    var itemMinY: (String) -> CGFloat?
  }

  private weak var scrollView: UIScrollView?
  var probe: () -> Probe? = { nil }
  private var displayLink: CADisplayLink?
  private var lastOffset: CGFloat
  private var lastSize: CGFloat
  private var lastTimestamp: CFTimeInterval = 0
  private var lastUserDriven: CFTimeInterval = -1
  private var lastAnchor: (id: String, y: CGFloat)?
  private var frame = 0
  private var expectedReason: String?
  private var exemptReason: String?
  private var maxFollowStep: CGFloat = 0
  private var maxBackward: CGFloat = 0
  private var maxBrowseDrift: CGFloat = 0
  private var published = ""
  /// A disclosure's rows on screen, per frame from their presentation
  /// layers: the tapped row first, then the rows below it.
  private var disclosureRows: [(cell: UICollectionViewCell, ys: [CGFloat], times: [CFTimeInterval])] = []
  private var disclosureStart: CFTimeInterval = 0
  private var disclosures = 0
  private var maxDisclosureAnchor: CGFloat = 0
  private var maxDisclosureOvershoot: CGFloat = 0
  private var maxDisclosureStep: CGFloat = 0
  /// The largest share of a row's travel in one frame: a pop is all of it.
  private var maxDisclosureShare: CGFloat = 0
  /// The tapped row's visible height (its growing edge) and, when it holds a
  /// band, the band's drawn top and bottom, in the cell's coordinates.
  private var disclosureEdges: [CGFloat] = []
  private var disclosureBands: [(top: CGFloat, bottom: CGFloat)?] = []
  private var bandDisclosures = 0
  /// How far a band was drawn below the row's visible edge: a band laid out
  /// at full size before the row has grown to hold it.
  private var maxBandOver: CGFloat = 0
  /// How far the row's edge, the next row's top, and the band's bottom
  /// strayed from one critically damped spring fitted to each; and the
  /// largest step against the direction of travel.
  private var maxEdgeResidual: CGFloat = 0
  private var maxNextResidual: CGFloat = 0
  private var maxBandResidual: CGFloat = 0
  private var maxDisclosureBack: CGFloat = 0
  /// Ends of the content a following reader has not reached yet: when each
  /// grew in, and whether the reader was resting on the previous end then
  /// (a discrete arrival) or still on the way (a stream being chased).
  private var pendingEnds: [(time: CFTimeInterval, bottom: CGFloat, fromRest: Bool)] = []
  private var lastFollowLag: CGFloat?
  private var lastBottom: CGFloat?
  /// Milliseconds until each new end was fully on screen.
  private var arrivalLatencies: [Double] = []
  private var chaseLatencies: [Double] = []
  /// How far behind the end the reader rides while something is pending.
  private var lagSamples: [Double] = []
  private var jumpStart: CFTimeInterval?
  private var jumpLatencies: [Double] = []
  /// The farthest jump's start, in screens; the largest step any jump took
  /// back up the transcript; and the frames the last jump moved in.
  private var jumpTravel: CGFloat = 0
  private var jumpBack: CGFloat = 0
  private var jumpFrames = 0
  private var strayFollowSteps = 0
  /// The last visible row while following: where its top was on screen,
  /// and how far it moved in the previous frame. A glide changes that
  /// movement a little each frame; a jump changes it all at once.
  private var lastTailID: String?
  /// The last visible row before the current one took over.
  private var formerTailID: String?
  /// Frames with a growing row's soft edge on screen, the rows with one
  /// now, and frames that came late (a missed refresh) while one showed.
  private var maskedFrames = 0
  private var maskedRows = 0
  private var maskedDrops = 0
  /// Each visible row's top on screen last frame, and how far it moved then.
  private var rowMotion: [String: (y: CGFloat, step: CGFloat?)] = [:]
  private var maxTailJump: CGFloat = 0
  /// Presentation-layer gap between the tracked row and the composer's top
  /// edge across keyboard moves (`kbd` in the trace summary).
  private weak var keyboardTrackedCell: UICollectionViewCell?
  private var keyboardComposerTopView: () -> UIView? = { nil }
  private var keyboardBaselineGap: CGFloat?
  private var maxKeyboardDrift: CGFloat = 0
  private var keyboardFramesSampled = 0
  /// Top-edge pocket presence across frames while content sits under the header.
  private var maxTopEdgeShift: CGFloat = 0
  private var minTopEdgeAlpha: CGFloat = 1
  private var topEdgeDrops = 0
  private var topEdgeSamples = 0
  /// Drops while the keyboard moved, and the first drop's frame and cause.
  private var topEdgeKeyboardDrops = 0
  private var topEdgeFirstDrop: String?
  private var keyboardMoving = false
  /// Bottom chrome moves as one: from a composer or keyboard change until a
  /// second later, the gap between the tracked row's bottom and the
  /// composer's top on each frame, against where it came to rest
  /// (`chrome`: the worst frame; `chromeSeries`: each frame, rounded; `chromeUser`:
  /// frames the reader's hand moved the list).
  private weak var chromeCell: UICollectionViewCell?
  private var chromeComposer: () -> UIView? = { nil }
  private var chromeGaps: [CGFloat] = []
  private var chromeUntil: CFTimeInterval = 0
  private var chromeLabel = ""
  private var chromeUserFrames = 0
  private var chromeResult = "chrome none 0.0; chromeUser 0; chromeSeries none"
  /// What the list last applied (`noteArrival`), and the worst tail jump,
  /// frame count and frames over 2 pt seen within its window.
  private var arrival: (label: String, until: CFTimeInterval)?
  private var arrivalStats: [(label: String, count: Int, jump: CGFloat, over: Int)] = []

  init(scrollView: UIScrollView) {
    self.scrollView = scrollView
    lastOffset = scrollView.contentOffset.y
    lastSize = scrollView.contentSize.height
  }

  func start() {
    guard displayLink == nil, let scrollView else { return }
    lastOffset = scrollView.contentOffset.y
    lastSize = scrollView.contentSize.height
    displayLink = DisplayLinkTarget.link { [weak self] link in self?.tick(link) }
#if DEBUG
    NSLog("[ScrollTrace] started")
#endif
  }

  func expectOffsetChange(_ reason: String) {
    expectedReason = expectedReason.map { $0.contains(reason) ? $0 : $0 + "+" + reason } ?? reason
    // A promotion settles the view on its own animation, measured by
    // `-lab-promotion-trace` from what's drawn.
    if ["jump", "keyboard", "chrome", "promotion", "reveal"].contains(reason) { exemptReason = reason }
  }

  func stop() {
    guard displayLink != nil else { return }
    displayLink?.invalidate()
    displayLink = nil
#if DEBUG
    NSLog("[ScrollTrace] stopped %@; %@; %@", summary, followSummary, arrivalSummary)
#endif
  }

  /// Jump to latest was tapped: timed from when the glide sets out until the
  /// end is on screen.
  func beginJump(from startOffset: CGFloat) {
    jumpStart = CACurrentMediaTime()
    jumpFrames = 0
    guard let scrollView, scrollView.bounds.height > 0 else { return }
    let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
    jumpTravel = max(jumpTravel, (bottom - startOffset) / scrollView.bounds.height)
    // The jump moves from where it stops the old deceleration (or its cut).
    lastOffset = scrollView.contentOffset.y
  }

  /// The list applied rows (`+` inserted, `~` changed, `-` removed, by kind):
  /// tail jumps in the next 0.6 s are counted against it. A repeat of the
  /// same change (streamed text) extends its window.
  func noteArrival(_ label: String) {
    let now = CACurrentMediaTime()
    if let arrival, arrival.label == label, now < arrival.until {
      self.arrival = (label, now + 0.6)
      return
    }
    arrival = (label, now + 0.6)
    if let index = arrivalStats.firstIndex(where: { $0.label == label }) {
      arrivalStats[index].count += 1
    } else {
      arrivalStats.append((label, 1, 0, 0))
    }
  }

  private func recordTailJump(_ jump: CGFloat, at time: CFTimeInterval) {
    maxTailJump = max(maxTailJump, jump)
    let label = arrival.flatMap { time < $0.until ? $0.label : nil } ?? "none"
    if label == "none", jump <= 0.5 { return }
    let index = arrivalStats.firstIndex(where: { $0.label == label }) ?? {
      arrivalStats.append((label, 0, 0, 0))
      return arrivalStats.count - 1
    }()
    arrivalStats[index].jump = max(arrivalStats[index].jump, jump)
    if jump > 2 { arrivalStats[index].over += 1 }
  }

  private var arrivalSummary: String {
    "arrivals " + arrivalStats.map { String(format: "%@ %.1f/%d/%d", $0.label, $0.jump, $0.count, $0.over) }.joined(separator: ", ")
  }

  /// Follow latency (ms) and lag (pt), as `p50/p90/max`.
  private var followSummary: String {
    func stats(_ values: [Double]) -> String {
      guard !values.isEmpty else { return "n 0" }
      let sorted = values.sorted()
      func percentile(_ p: Double) -> Double { sorted[max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1)] }
      return String(format: "n %d %.0f/%.0f/%.0f", sorted.count, percentile(0.5), percentile(0.9), sorted.last ?? 0)
    }
    return "arrive \(stats(arrivalLatencies)); chase \(stats(chaseLatencies)); lag \(stats(lagSamples)); jump \(stats(jumpLatencies)); stray n \(strayFollowSteps)"
      + String(format: "; jumpTravel %.1f; jumpBack %.1f; jumpFrames %d", jumpTravel, jumpBack, jumpFrames)
  }

  private func measureFollow(at time: CFTimeInterval, offset: CGFloat, measured: Bool) {
    guard let scrollView else { return }
    let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
    defer { lastBottom = bottom }
    if let start = jumpStart {
      if bottom - offset <= 0.5 {
        jumpLatencies.append((time - start) * 1000)
#if DEBUG
        NSLog("[FollowTrace] jump %.0f ms", (time - start) * 1000)
#endif
        jumpStart = nil
      } else if time - start > 3 {
        jumpStart = nil
      }
    }
    guard measured, jumpStart == nil else {
      pendingEnds = []
      lastFollowLag = nil
      return
    }
    if let lastBottom, bottom > lastBottom + 0.5 {
      pendingEnds.append((time, bottom, (lastFollowLag ?? .infinity) <= 0.5))
    }
    // An end that shrank away is settled onto, not reached.
    pendingEnds.removeAll { $0.bottom > bottom + 0.5 }
    let lag = bottom - offset
    if !pendingEnds.isEmpty { lagSamples.append(Double(max(0, lag))) }
    pendingEnds.removeAll { end in
      guard offset >= end.bottom - 0.5 else { return false }
      let ms = (time - end.time) * 1000
      if end.fromRest { arrivalLatencies.append(ms) } else { chaseLatencies.append(ms) }
#if DEBUG
      NSLog("[FollowTrace] %@ %.0f ms", end.fromRest ? "arrive" : "chase", ms)
#endif
      return true
    }
    lastFollowLag = lag
  }

  private var summary: String {
    String(
      format: "follow %.1f; back %.1f; drift %.1f; tail %.1f; kbd %.1f; topEdgeShift %.1f; topEdgeAlpha %.2f; topEdgeDrops %d; topEdgeKbdDrops %d; topEdgeFrames %d; topEdgeFirstDrop %@",
      maxFollowStep, maxBackward, maxBrowseDrift, maxTailJump, maxKeyboardDrift,
      maxTopEdgeShift, minTopEdgeAlpha, topEdgeDrops, topEdgeKeyboardDrops, topEdgeSamples, topEdgeFirstDrop ?? "none"
    )
      + "; " + chromeResult
      + (disclosures == 0 ? "" : String(
        format: "; disclosures %d; anchor %.1f; overshoot %.1f; step %.1f; share %.0f",
        disclosures, maxDisclosureAnchor, max(0, maxDisclosureOvershoot) + 0, maxDisclosureStep, maxDisclosureShare * 100
      ))
      + (bandDisclosures == 0 ? "" : String(
        format: "; bands %d; bandover %.1f; edgefit %.1f; nextfit %.1f; bandfit %.1f; reverse %.1f",
        bandDisclosures, maxBandOver, maxEdgeResidual, maxNextResidual, maxBandResidual, maxDisclosureBack
      ))
  }

  /// The largest distance from a critically damped spring of `duration`
  /// between the first and last values, with its start fitted.
  static func springResidual(_ values: [CGFloat], times: [CFTimeInterval], duration: Double) -> CGFloat {
    guard values.count > 2, let first = values.first, let last = values.last, abs(last - first) > 0.5 else { return 0 }
    let omega = 2 * Double.pi / duration
    var best = CGFloat.infinity
    // A stalled main thread starts the animation late: fit its start.
    for lead in stride(from: -60, through: 900, by: 1) {
      let start = times[0] + Double(lead) / 1000
      var worst: CGFloat = 0
      // The first tenth of the travel is left out: while a long row renders,
      // when its animation is committed (and so where the presentation layers
      // start) isn't known to the frame, for the edge and the rows below alike.
      for (value, time) in zip(values, times) where abs(value - first) >= abs(last - first) * 0.1 {
        let t = max(0, time - start)
        let progress = 1 - (1 + omega * t) * exp(-omega * t)
        worst = max(worst, abs(value - (first + (last - first) * CGFloat(progress))))
      }
      best = min(best, worst)
    }
    return best
  }

  /// The largest step against the overall direction of travel.
  static func reverseStep(_ values: [CGFloat]) -> CGFloat {
    guard let first = values.first, let last = values.last, abs(last - first) > 0.5 else { return 0 }
    let direction: CGFloat = last > first ? 1 : -1
    return zip(values, values.dropFirst()).map { -direction * ($1 - $0) }.max().map { max(0, $0) } ?? 0
  }

  /// Called before the toggle lands, so the first sample is the rest pose.
  func beginDisclosure(cell: UICollectionViewCell, below: [UICollectionViewCell]) {
    finishDisclosure()
    disclosureStart = CACurrentMediaTime()
    disclosureRows = ([cell] + below.sorted { $0.frame.minY < $1.frame.minY }).map { ($0, [], []) }
    disclosureEdges = []
    disclosureBands = []
    sampleDisclosure(at: disclosureStart)
  }

  /// Rows the disclosure brings into view (closing). Their animation is not
  /// committed yet, so their first sample is the next frame's.
  func addDisclosureRows(_ cells: [UICollectionViewCell]) {
    let known = Set(disclosureRows.map { ObjectIdentifier($0.cell) })
    for cell in cells.sorted(by: { $0.frame.minY < $1.frame.minY }) where !known.contains(ObjectIdentifier(cell)) {
      disclosureRows.append((cell, [], []))
    }
  }

  private func onScreenY(_ cell: UICollectionViewCell) -> CGFloat? {
    // A cell not yet on screen has no presentation; its model is where it ends.
    guard let scrollView, let presentation = cell.layer.presentation() else { return nil }
    return presentation.frame.minY - (scrollView.layer.presentation() ?? scrollView.layer).bounds.minY
  }

  private func sampleDisclosure(at time: CFTimeInterval) {
    if let cell = disclosureRows.first?.cell, cell.layer.presentation() != nil {
      // A mask whose animation isn't committed yet reports its target.
      let pending = cell.mask != nil && disclosureEdges.count == 1
      disclosureEdges.append(pending ? .nan : cell.mask.map { ($0.layer.presentation() ?? $0.layer).frame.maxY } ?? cell.bounds.height)
      func shown(_ view: UIView) -> Bool {
        var view: UIView? = view
        while let current = view, current !== cell {
          if current.isHidden || current.alpha < 0.01 { return false }
          view = current.superview
        }
        return true
      }
      let bands = BandTraceProbe.views.allObjects.filter { $0.window != nil && $0.isDescendant(of: cell) && shown($0) }
        .map { $0.convert($0.bounds, to: cell) }
      disclosureBands.append(bands.isEmpty ? nil : (bands.map(\.minY).min() ?? 0, bands.map(\.maxY).max() ?? 0))
    }
    for index in disclosureRows.indices {
      guard let y = onScreenY(disclosureRows[index].cell) else { continue }
      disclosureRows[index].ys.append(y)
      disclosureRows[index].times.append(time)
    }
  }

  private func finishDisclosure() {
    guard let tapped = disclosureRows.first, let rest = tapped.ys.first else { return }
    disclosures += 1
    if disclosureBands.contains(where: { $0 != nil }), disclosureEdges.count == tapped.times.count {
      bandDisclosures += 1
      let opening = (disclosureEdges.last ?? 0) > (disclosureEdges.first ?? 0)
      let duration = DisclosureMotion.duration(opening: opening)
      for (edge, band) in zip(disclosureEdges, disclosureBands) where !edge.isNaN {
        if let band { maxBandOver = max(maxBandOver, band.bottom - edge) }
      }
      let edges = zip(disclosureEdges, tapped.times).filter { !$0.0.isNaN }
      maxEdgeResidual = max(maxEdgeResidual, Self.springResidual(edges.map(\.0), times: edges.map(\.1), duration: duration))
      maxDisclosureBack = max(maxDisclosureBack, Self.reverseStep(edges.map(\.0)))
      if let next = disclosureRows.dropFirst().first, next.ys.count > 2 {
        maxNextResidual = max(maxNextResidual, Self.springResidual(next.ys, times: next.times, duration: duration))
        maxDisclosureBack = max(maxDisclosureBack, Self.reverseStep(next.ys))
      }
      // While the band is drawn, its bottom follows the same curve.
      let drawn = zip(disclosureBands, tapped.times).compactMap { band, time in band.map { ($0.bottom - $0.top, time) } }
      if drawn.count > 2 {
        maxBandResidual = max(maxBandResidual, Self.springResidual(drawn.map(\.0), times: drawn.map(\.1), duration: duration))
        maxDisclosureBack = max(maxDisclosureBack, Self.reverseStep(drawn.map(\.0)))
      }
#if DEBUG
      NSLog("[BandTrace] toggle=%d edge=%@ band=%@", disclosures,
            disclosureEdges.map { String(format: "%.1f", $0) }.joined(separator: ","),
            disclosureBands.map { $0.map { String(format: "%.1f-%.1f", $0.top, $0.bottom) } ?? "-" }.joined(separator: ","))
#endif
    }
    maxDisclosureAnchor = max(maxDisclosureAnchor, tapped.ys.map { abs($0 - rest) }.max() ?? 0)
    for row in disclosureRows.dropFirst() {
      guard let start = row.ys.first, let final = row.ys.last else { continue }
      let travel = final - start
      if abs(travel) > 0.5 {
        let direction: CGFloat = travel > 0 ? 1 : -1
        maxDisclosureOvershoot = max(maxDisclosureOvershoot, row.ys.map { direction * ($0 - final) }.max() ?? 0)
      }
      for i in row.ys.indices.dropFirst() {
        let frames = max(1, (row.times[i] - row.times[i - 1]) * 60)
        let step = abs(row.ys[i] - row.ys[i - 1]) / frames
        maxDisclosureStep = max(maxDisclosureStep, step)
        if abs(travel) > 20 { maxDisclosureShare = max(maxDisclosureShare, step / abs(travel)) }
      }
    }
#if DEBUG
    for (index, row) in disclosureRows.enumerated() {
      NSLog("[DisclosureTrace] toggle=%d row=%d ys=%@ ms=%@", disclosures, index,
            row.ys.map { String(format: "%.2f", $0) }.joined(separator: ","),
            row.times.map { String(format: "%.0f", ($0 - disclosureStart) * 1000) }.joined(separator: ","))
    }
    NSLog("[DisclosureTrace] %@", summary)
#endif
    disclosureRows = []
  }

  /// Called before a non-drag keyboard move starts, so the resting gap between
  /// `cell`'s bottom and `composerTopView`'s top is the baseline.
  @MainActor
  func beginKeyboardMove(cell: UICollectionViewCell?, composerTopView: @escaping () -> UIView?) {
    keyboardTrackedCell = cell
    keyboardComposerTopView = composerTopView
    keyboardMoving = true
    keyboardBaselineGap = currentKeyboardGap()?.gap
  }

  /// A composer height or keyboard change begins: watches the tracked row
  /// against the composer's top for a second. A change within the window
  /// extends it.
  @MainActor
  func watchChrome(_ label: String, cell: UICollectionViewCell?, composerTopView: @escaping () -> UIView?) {
    let now = CACurrentMediaTime()
    if chromeCell == nil || now > chromeUntil {
      chromeGaps = []
      chromeUserFrames = 0
      chromeLabel = label
      chromeCell = cell
      chromeComposer = composerTopView
    } else if !chromeLabel.hasSuffix(label) {
      chromeLabel += "+" + label
    }
    chromeUntil = now + 1
  }

  @MainActor
  private func sampleChrome(userDriven: Bool) {
    guard let cell = chromeCell, let scrollView, let window = scrollView.window else { return }
    if userDriven { chromeUserFrames += 1 }
    if let composer = chromeComposer(), composer.window != nil, cell.window != nil,
       let cellTop = TranscriptMotionTrace.screen(cell.layer, in: window.layer)?.y,
       let composerTop = TranscriptMotionTrace.screen(composer.layer, in: window.layer)?.y {
      let cellBottom = cellTop + (cell.layer.presentation() ?? cell.layer).bounds.height
      chromeGaps.append(composerTop - cellBottom)
    }
    guard CACurrentMediaTime() > chromeUntil else { return }
    let rest = chromeGaps.last ?? 0
    let series = chromeGaps.map { String(Int(($0 - rest).rounded())) }
    let worst = chromeGaps.map { abs($0 - rest) }.max() ?? 0
    chromeResult = String(format: "chrome %@ %.1f; chromeUser %d; chromeSeries %@", chromeLabel, worst, chromeUserFrames, series.isEmpty ? "none" : series.joined(separator: ","))
    chromeCell = nil
#if DEBUG
    NSLog("[ChromeTrace] %@", chromeResult)
#endif
  }

  @MainActor
  func endKeyboardMove() {
    keyboardMoving = false
    keyboardTrackedCell = nil
    keyboardBaselineGap = nil
  }

  @MainActor
  private func currentKeyboardGap() -> (composerTop: CGFloat, cellBottom: CGFloat, gap: CGFloat)? {
    guard let scrollView, let window = scrollView.window,
          let cell = keyboardTrackedCell, cell.window != nil,
          let composerView = keyboardComposerTopView(), composerView.window != nil,
          let cellTop = TranscriptMotionTrace.screen(cell.layer, in: window.layer)?.y,
          let composerTop = TranscriptMotionTrace.screen(composerView.layer, in: window.layer)?.y else { return nil }
    let cellHeight = (cell.layer.presentation() ?? cell.layer).bounds.height
    let cellBottom = cellTop + cellHeight
    return (composerTop, cellBottom, composerTop - cellBottom)
  }

  @MainActor
  private func sampleKeyboardMove() {
    guard keyboardTrackedCell != nil else { return }
    guard let sample = currentKeyboardGap() else { return }
    if keyboardBaselineGap == nil {
      keyboardBaselineGap = sample.gap
      return
    }
    guard let baseline = keyboardBaselineGap else { return }
    let drift = abs(sample.gap - baseline)
    keyboardFramesSampled += 1
    maxKeyboardDrift = max(maxKeyboardDrift, drift)
#if DEBUG
    NSLog(
      "[KeyboardTrace] frame=%d composerTop=%.2f cellBottom=%.2f gap=%.2f drift=%+.2f max=%.2f",
      frame, sample.composerTop, sample.cellBottom, sample.gap, sample.gap - baseline, maxKeyboardDrift
    )
#endif
  }

  private func noteTopEdgeDrop(_ cause: String, counts: Bool = true) {
    if counts { topEdgeDrops += 1 }
    if keyboardMoving { topEdgeKeyboardDrops += 1 }
    if topEdgeFirstDrop == nil { topEdgeFirstDrop = "f\(frame)\(keyboardMoving ? "-kbd" : "")-\(cause)" }
  }

  @MainActor
  private func sampleTopEdge() {
    guard let scrollView, let window = scrollView.window else { return }
    let drawnBoundsY = (scrollView.layer.presentation() ?? scrollView.layer).bounds.origin.y
    if scrollView.topEdgeEffect.isHidden {
#if DEBUG
      // iOS 26 draws the header's blur itself (`SessionHeaderAppBlur`): it
      // must stay whole while content sits well under the header.
      // Not while the session opens: the blur's reveal reports a frame after
      // the list's first layout.
      guard frame > 60, drawnBoundsY > -scrollView.adjustedContentInset.top + 120,
            let blur = HeaderBlurProbe.appBlurCoverage(), blur.full > 0 else { return }
      let strength = blur.draws ? blur.radius / blur.full : 0
      topEdgeSamples += 1
      maxTopEdgeShift = max(maxTopEdgeShift, abs(blur.y.isNaN ? 999 : blur.y))
      minTopEdgeAlpha = min(minTopEdgeAlpha, strength)
      if !blur.draws || blur.y.isNaN || abs(blur.y) > 1 || blur.height < 20 || strength < 0.9 {
        noteTopEdgeDrop(String(format: "app(draws=%d,y=%.0f,h=%.0f,r=%.1f/%.1f)", blur.draws ? 1 : 0, blur.y.isNaN ? -1 : blur.y, blur.height, blur.radius, blur.full))
        NSLog("[TopEdgeTrace] frame=%d DROP app blur draws=%d y=%.2f h=%.1f r=%.2f/%.2f drawnBoundsY=%.2f",
              frame, blur.draws ? 1 : 0, blur.y, blur.height, blur.radius, blur.full, drawnBoundsY)
      }
#endif
      return
    }
    guard drawnBoundsY > -scrollView.safeAreaInsets.top + 16 else { return }
    let containers = scrollView.subviews.filter { subview in
      !(subview is UICollectionReusableView)
        && abs(subview.bounds.width - scrollView.bounds.width) < 1
        && abs(subview.bounds.height - scrollView.bounds.height) < 1
        && !subview.subviews.isEmpty
    }
    guard !containers.isEmpty else { return }
    var sampled = false
    var dropped = false
    for container in containers {
      let containerLayer = container.layer.presentation() ?? container.layer
      for child in container.subviews where child.bounds.height > 0 {
        guard let screenY = TranscriptMotionTrace.screen(child.layer, in: window.layer)?.y else { continue }
        let childLayer = child.layer.presentation() ?? child.layer
        let alpha = CGFloat(containerLayer.opacity * childLayer.opacity)
        // Under a finger UIKit repositions its own pocket, a frame behind
        // the scroll at times; only its presence counts then.
        let shift = scrollView.isTracking || scrollView.isDecelerating ? 0 : abs(screenY)
        sampled = true
        maxTopEdgeShift = max(maxTopEdgeShift, shift)
        minTopEdgeAlpha = min(minTopEdgeAlpha, alpha)
        if container.isHidden || child.isHidden || shift > 1.0 || alpha < 0.95 {
          if !dropped { noteTopEdgeDrop(String(format: "pocket(y=%.0f,a=%.2f)", screenY, alpha), counts: false) }
          dropped = true
#if DEBUG
          NSLog(
            "[TopEdgeTrace] frame=%d DROP view=%@ screenY=%.2f alpha=%.2f hidden=%d drawnBoundsY=%.2f",
            frame, String(describing: type(of: child)), screenY, alpha, (container.isHidden || child.isHidden) ? 1 : 0, drawnBoundsY
          )
#endif
        }
      }
    }
    if sampled {
      topEdgeSamples += 1
      if dropped { topEdgeDrops += 1 }
    }
  }

  @objc private func tick(_ displayLink: CADisplayLink) {
    guard let scrollView else { return }
    frame += 1
    MainActor.assumeIsolated { sampleTopEdge() }
    if !disclosureRows.isEmpty {
      // Presentation values are evaluated now, not at the frame's timestamp.
      sampleDisclosure(at: CACurrentMediaTime())
      if displayLink.timestamp - disclosureStart > 1.1 { finishDisclosure() }
    }
    let offset = scrollView.contentOffset.y
    let size = scrollView.contentSize.height
    let offsetDelta = offset - lastOffset
    let sizeDelta = size - lastSize
    // A bounce settles a frame after deceleration reports it has ended.
    if scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking { lastUserDriven = displayLink.timestamp }
    let userDriven = displayLink.timestamp - lastUserDriven < 0.1
    if !userDriven { MainActor.assumeIsolated { sampleKeyboardMove() } } else { MainActor.assumeIsolated { endKeyboardMove() } }
    MainActor.assumeIsolated { sampleChrome(userDriven: userDriven) }
    let reason = expectedReason ?? (userDriven ? "user" : "none")
    let frames = lastTimestamp > 0 ? max(1, (displayLink.timestamp - lastTimestamp) * 60) : 1
    lastTimestamp = displayLink.timestamp
    if maskedRows > 0 {
      maskedFrames += 1
      if frames > 1.5 { maskedDrops += 1 }
    }
    var visual: CGFloat = 0
    var anchorMeasured = false
    let probe = probe()
    if let probe, let id = probe.anchorID, let minY = probe.minY(id) {
      if let lastAnchor, let lastMinY = probe.minY(lastAnchor.id) {
        visual = lastMinY - offset - lastAnchor.y
        anchorMeasured = true
        let exempt = userDriven || probe.isExempt || exemptReason != nil
        if !exempt {
          if probe.isFollowing {
            maxFollowStep = max(maxFollowStep, abs(visual) / frames)
            if visual > 0.5, !reason.contains("settle") { maxBackward = max(maxBackward, visual) }
          } else {
            maxBrowseDrift = max(maxBrowseDrift, abs(visual))
          }
        }
      }
      lastAnchor = (id, minY - offset)
    } else {
      lastAnchor = nil
    }
    if abs(offsetDelta) > 0.01 || abs(sizeDelta) > 0.01 || abs(visual) > 0.01 {
#if DEBUG
      NSLog(
        "[ScrollTrace] frame=%d offset=%.3f dOffset=%.3f size=%.3f dSize=%.3f reason=%@ visual=%.3f mode=%@ exempt=%@",
        frame, offset, offsetDelta, size, sizeDelta, reason, visual,
        probe?.isFollowing == false ? "browsing" : "following",
        exemptReason ?? (probe?.isExempt == true ? "yes" : (userDriven ? "user" : "no"))
      )
#endif
    }
    if jumpStart != nil, abs(offsetDelta) > 0.01 {
      jumpFrames += 1
      // Rows changing above the reader (a trimmed window, a held end) move
      // the offset to keep what's on screen in place: measure that frame's
      // step back on screen, by the row it kept.
      let compensated = reason.contains("hold") || reason.contains("prepend")
      jumpBack = max(jumpBack, compensated ? (anchorMeasured ? visual : 0) : -offsetDelta)
    }
    let measured = probe?.isFollowing == true && probe?.isExempt == false && !userDriven && exemptReason == nil
    measureFollow(at: displayLink.timestamp, offset: offset, measured: measured)
    // The row that was last visible, wherever it is now: a row inserted
    // above it shows up as its top stepping down. Per callback, not per
    // elapsed frame: motion advances at most a frame per callback, so a
    // dropped refresh isn't a jump. A row that just became the last visible
    // one is measured from its own previous frame, or else as moving with
    // the row it took over from.
    if measured, let probe {
      var motion: [String: (y: CGFloat, step: CGFloat?)] = [:]
      for id in Set(probe.visibleIDs + [lastTailID, probe.tailID].compactMap { $0 }) {
        guard let minY = probe.itemMinY(id) else { continue }
        let y = minY - offset
        motion[id] = (y, rowMotion[id].map { y - $0.y })
      }
      for id in Set([lastTailID, probe.tailID].compactMap { $0 }) {
        guard let step = motion[id]?.step,
              let previous = rowMotion[id]?.step ?? (lastTailID == id ? formerTailID : lastTailID).flatMap({ rowMotion[$0]?.step })
        else { continue }
        let jump = abs(step - previous)
        recordTailJump(jump, at: displayLink.timestamp)
        if jump > 1 {
#if DEBUG
          NSLog("[TailTrace] frame=%d id=%@ step=%.2f jump=%.2f arrival=%@", frame, id, step, jump, arrival?.label ?? "-")
#endif
        }
      }
      rowMotion = motion
      if probe.tailID != lastTailID { formerTailID = lastTailID }
      lastTailID = probe.tailID
    } else {
      rowMotion = [:]
      lastTailID = nil
      formerTailID = nil
    }
    // A glide that stopped short of the end leaves a pixel for a later pin to
    // snap: a lone sub-point step outside any motion.
    if measured, reason == "follow", abs(offsetDelta) > 0.01, abs(offsetDelta) <= 1 { strayFollowSteps += 1 }
    let held = probe?.trailingSpace ?? 0
    let composerInset = Int((scrollView.contentInset.bottom - held).rounded())
    maskedRows = probe?.maskedRows ?? 0
    let value = "Trailing space: \(Int(held.rounded())) pt; composer inset \(composerInset) pt; \(summary); \(followSummary); masked n \(maskedFrames) now \(maskedRows) drops \(maskedDrops); words n \(probe?.textArrivals ?? 0); \(arrivalSummary)"
    if value != published {
      published = value
      scrollView.accessibilityValue = value
    }
    // A reason covers the frame it was set in; an exempt motion lasts until
    // the offset stops moving.
    if abs(offsetDelta) < 0.01 { exemptReason = nil }
    expectedReason = nil
    lastOffset = offset
    lastSize = size
  }
}
