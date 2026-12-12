import ComposableArchitecture
import SwiftUI

/// Renders one self-sizing transcript list entry without depending on its
/// surrounding scroll container.
///
/// Disclosure lives outside the row so a cell reload or reuse never collapses
/// a group the reader opened.
@MainActor @Observable
final class TranscriptDisclosureState {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  var toolGroups: Set<String> = []
  var tools: Set<String> = []
  var compactions: Set<String> = []
  /// Long user messages opened past their fold (`UserBubbleFold`), by message ID.
  var userMessages: Set<String> = []
  /// Reply-end link lists opened past their first few (`LinkPreviewEntries`),
  /// by the reply-end row's identity.
  var linkLists: Set<String> = []
#if DEBUG
  /// `-lab-expand-tools` opens Used N groups by default, for captures.
  static let labExpandsTools = ProcessInfo.processInfo.arguments.contains("-lab-expand-tools")
#endif
  /// The list's: runs a toggle in a row as one motion (see
  /// `TranscriptListViewController.toggleDisclosure`). Without it the
  /// change lands at once.
  @ObservationIgnored var animateToggle: ((_ entryID: String, _ opening: Bool, _ crossFades: Bool, _ toggle: () -> Void) -> Void)?
  /// The last toggle of each id, so a band can draw itself on the same
  /// spring the list moves the row's edge on (see `BandMotion`).
  @ObservationIgnored var motions: [String: BandMotion] = [:]

  /// Opens or closes `id` in the row for `entryID`. With `crossFades`, Reduce
  /// Motion cross-fades the change in place instead of landing it at once.
  func toggle(
    _ set: ReferenceWritableKeyPath<TranscriptDisclosureState, Set<String>>,
    _ id: String,
    in entryID: String,
    crossFades: Bool = false
  ) {
    let opening = !self[keyPath: set].contains(id)
    let now = AnimationTimeScale.shared.now()
    // A tap mid-motion carries on from where the band is.
    let from = motion(id).map { $0.reveal(at: now) } ?? (opening ? 0 : 1)
    motions[id] = BandMotion(requested: now, opening: opening, from: from)
    let toggle = { if self[keyPath: set].remove(id) == nil { self[keyPath: set].insert(id) } }
    if let animateToggle { animateToggle(entryID, opening, crossFades, toggle) } else { toggle() }
    startMotions(at: AnimationTimeScale.shared.now())
  }

  /// The list moves the row's edge with a layer animation from `from` to
  /// `to` points tall; bands waiting to start take their start from where
  /// that edge is on screen (`motion(_:)`), so a frame that renders late
  /// delays both alike.
  func attachEdge(_ layer: CALayer, from: CGFloat, to: CGFloat) {
    let edge = BandMotion.Edge(layer, from: from, to: to)
    for (id, motion) in motions where motion.start == nil && motion.edge == nil { motions[id]?.edge = edge }
  }

  /// Motions with no edge to follow (Reduce Motion, a row off screen) start now.
  func startMotions(at time: CFTimeInterval) {
    for (id, motion) in motions where motion.start == nil && motion.edge == nil { motions[id]?.start = time }
  }

  /// `id`'s motion, its start resolved from where the edge is on screen:
  /// the spring time at which it would have travelled that far.
  func motion(_ id: String) -> BandMotion? {
    guard var motion = motions[id] else { return nil }
    if motion.start == nil {
      let now = AnimationTimeScale.shared.now()
      if let edge = motion.edge, let layer = edge.layer, abs(edge.to - edge.from) > 0.5 {
        // Before the animation is applied, the presentation reports its target.
        let height = layer.presentation()?.bounds.height ?? edge.from
        let progress = (height - edge.from) / (edge.to - edge.from)
        if progress > 0.01, progress < 0.98 {
          motion.start = now - BandMotion.elapsed(toReach: Double(progress), duration: motion.duration)
        } else if now - motion.requested > 0.6 {
          motion.start = motion.requested
        }
      } else if motion.edge != nil || now - motion.requested > 0.6 {
        // An edge that's gone (its cell reused or scrolled away mid-motion)
        // or never moved: the motion counts from the request, so it's
        // settled by now rather than replaying.
        motion.start = motion.requested
      }
      if motion.start != nil { motions[id] = motion }
    }
    return motion
  }
}

/// A band's grow-in or close, timed like the list's disclosure motion: the
/// same critically damped spring, from the same moment, so the band's drawn
/// edge rides just inside the row's growing edge. SwiftUI's own animations
/// don't run for a disclosure's insertion (the row renders inside the list's
/// update), so the band draws from this clock instead.
struct BandMotion {
  final class Edge {
    weak var layer: CALayer?
    let from: CGFloat
    let to: CGFloat
    init(_ layer: CALayer, from: CGFloat, to: CGFloat) {
      self.layer = layer
      self.from = from
      self.to = to
    }
  }

  /// When the toggle happened.
  var requested: CFTimeInterval
  /// When the row's edge started moving; nil until its animation commits.
  var start: CFTimeInterval?
  var opening: Bool
  /// Where the band was when this motion began: 0 closed, 1 open.
  var from: Double
  /// Captured when the toggle begins so the band and the row's edge share
  /// one spring duration for the whole disclosure.
  let duration: TimeInterval
  /// The layer whose animation moves the row's edge.
  var edge: Edge?

  init(requested: CFTimeInterval, opening: Bool, from: Double, duration: TimeInterval? = nil) {
    self.requested = requested
    self.opening = opening
    self.from = from
    self.duration = duration ?? DisclosureMotion.duration(opening: opening)
  }

  /// The spring has settled to well under a pixel.
  func isSettled(at time: CFTimeInterval) -> Bool {
    // An edge that never reports starts by `requested + 0.6` at the latest.
    start.map { time - $0 >= duration * 2 } ?? (time - requested >= 0.6 + duration * 2)
  }

  func reveal(at time: CFTimeInterval) -> Double {
    guard let start else { return from }
    let target: Double = opening ? 1 : 0
    return from + (target - from) * Self.progress(time - start, duration: duration)
  }

  /// What a band draws for the frame being rendered: a frame behind the
  /// row's edge while it grows and two ahead while it closes (a dropped
  /// frame leaves the last one showing), so the band's edge never passes
  /// the row's, which the render server moves.
  func drawnReveal(at time: CFTimeInterval) -> Double {
    // Until the edge is seen moving, an opening band waits and a closing
    // one sets out as if the edge started now: never behind it.
    guard start != nil else { return opening ? from : from * (1 - Self.progress(2.0 / 60, duration: duration)) }
    return reveal(at: time + (opening ? -1 : 2) / 60)
  }

  /// Under Reduce Motion: a cross-fade on `Motion.reduced`.
  func fade(at time: CFTimeInterval) -> Double {
    guard let start else { return from }
    let target: Double = opening ? 1 : 0
    let t = min(max((time - start) / max(Motion.reducedDuration.value, 0.01), 0), 1)
    return from + (target - from) * (t * t * (3 - 2 * t))
  }

  /// The time the spring takes to cover `progress` of its travel.
  static func elapsed(toReach progress: Double, duration: TimeInterval) -> TimeInterval {
    var low = 0.0, high = duration * 3
    for _ in 0..<40 {
      let mid = (low + high) / 2
      if Self.progress(mid, duration: duration) < progress { low = mid } else { high = mid }
    }
    return (low + high) / 2
  }

  /// UIKit's and SwiftUI's `spring(duration:bounce: 0)`.
  static func progress(_ elapsed: TimeInterval, duration: TimeInterval) -> Double {
    guard elapsed > 0 else { return 0 }
    let omega = 2 * Double.pi / duration
    return 1 - (1 + omega * elapsed) * exp(-omega * elapsed)
  }
}

/// Draws a `TranscriptBand` at its motion's reveal each frame until it
/// settles: whole once an opening settles (or with no motion), nothing once
/// a closing does. It reads the motion live, since the list starts it after
/// this view was built.
struct BandClock<Content: View>: View {
  let disclosure: TranscriptDisclosureState
  let id: String
  /// An open band follows only an opening motion, a closing one only a close.
  let opening: Bool
  @ViewBuilder var content: () -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Purely visual: ends the per-frame timeline once the motion settles.
  @State private var settled: CFTimeInterval?

  private var motion: BandMotion? {
    disclosure.motion(id).flatMap { $0.opening == opening ? $0 : nil }
  }

  var body: some View {
    let motion = motion
    Group {
      if let motion, motion.start == nil || (motion.start != settled && !motion.isSettled(at: AnimationTimeScale.shared.now())) {
        TimelineView(.animation) { _ in
          let now = AnimationTimeScale.shared.now()
          let live = self.motion ?? motion
          content().environment(\.bandReveal, reduceMotion ? live.fade(at: now) : live.drawnReveal(at: now))
        }
      } else {
        // Settled: whole when open; a closed band leaves the tree.
        if opening { content().environment(\.bandReveal, 1) }
      }
    }
    .task(id: motion.map { "\($0.start ?? -1)\($0.from)" }) {
      // Wait for the list to start the motion, then recheck against the live
      // virtual clock until it settles (so slowing mid-flight never finishes early).
      while !Task.isCancelled {
        guard let current = self.motion else { return }
        if let start = current.start {
          let remaining = start + current.duration * 2 - AnimationTimeScale.shared.now()
          if remaining <= 0 {
            settled = start
            return
          }
          let waitSec = min(0.1, max(0.016, AnimationTimeScale.shared.wallSeconds(forVirtual: remaining)))
          // motion-allow: sleep-visual-timer -- rechecks the live disclosure spring on the virtual clock; ends nothing early
          try? await Task.sleep(for: .seconds(waitSec))
          continue
        }
        // motion-allow: sleep-visual-timer -- waits for the list to start the disclosure's edge animation
        try? await Task.sleep(for: .milliseconds(16))
      }
    }
  }
}

extension View {
  /// While `id` closes a band that has already left the layout, draws it
  /// below this view, outside the layout, so the row's edge closes over it.
  /// Reduce Motion lands the height at once, so the band just goes.
  func closingBand(_ disclosure: TranscriptDisclosureState, id: String, isOpen: Bool, @ViewBuilder band: () -> some View) -> some View {
    let band = band()
    return overlay(alignment: .bottomLeading) {
      if !isOpen, let motion = disclosure.motion(id), !motion.opening, !motion.isSettled(at: AnimationTimeScale.shared.now()) {
        // Shown whole from the first frame: a default fade-in would hide it
        // while it closes. `ClosingBand` owns a settling task that unmounts
        // the view and stops `BandClock`'s timeline as soon as virtual time
        // reaches completion. It is only a picture of what closed: VoiceOver
        // never reaches it.
        ClosingBand(disclosure: disclosure, id: id, band: band)
          .accessibilityElement(children: .ignore)
          .accessibilityHidden(true)
          .transition(.identity)
      }
    }
  }
}

private struct ClosingBand<Band: View>: View {
  let disclosure: TranscriptDisclosureState
  let id: String
  var band: Band
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var settled = false

  var body: some View {
    if !reduceMotion, !settled,
       disclosure.motion(id).map({ !$0.opening && !$0.isSettled(at: AnimationTimeScale.shared.now()) }) == true {
      BelowLayout(spacing: TranscriptMetrics.clustered) {
        BandClock(disclosure: disclosure, id: id, opening: false) { band }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .task(id: disclosure.motion(id).map { "\($0.requested)" }) {
        while !Task.isCancelled {
          guard let motion = disclosure.motion(id), !motion.opening else {
            settled = true
            return
          }
          if motion.isSettled(at: AnimationTimeScale.shared.now()) {
            settled = true
            return
          }
          let end = (motion.start ?? motion.requested + 0.6) + motion.duration * 2
          let remaining = end - AnimationTimeScale.shared.now()
          let waitSec = min(0.1, max(0.016, AnimationTimeScale.shared.wallSeconds(forVirtual: max(0.016, remaining))))
          // motion-allow: sleep-visual-timer -- rechecks the live disclosure spring on the virtual clock; ends nothing early
          try? await Task.sleep(for: .seconds(waitSec))
        }
      }
    }
  }
}

/// Takes its container's size and places its one child below it, at the
/// child's own height, where the row's layout no longer reaches.
private struct BelowLayout: Layout {
  var spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions()
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(
      at: CGPoint(x: bounds.minX, y: bounds.maxY + spacing),
      anchor: .topLeading,
      proposal: .init(width: bounds.width, height: nil)
    )
  }
}

/// A disclosure's own transaction: the list animates the row's height, and
/// SwiftUI only fades what the toggle adds or removes.
private struct DisclosureTransactionKey: TransactionKey {
  static let defaultValue = false
}

/// Streamed text fading in as it arrives (see `TranscriptTextReveal`).
private struct ArrivalTransactionKey: TransactionKey {
  static let defaultValue = false
}

extension Transaction {
  var isDisclosure: Bool {
    get { self[DisclosureTransactionKey.self] }
    set { self[DisclosureTransactionKey.self] = newValue }
  }

  var isArrival: Bool {
    get { self[ArrivalTransactionKey.self] }
    set { self[ArrivalTransactionKey.self] = newValue }
  }
}

/// What a disclosure reveals fades in on `Motion.swap` as the row grows
/// over it, and out on its quicker exit as the row closes over it
/// (`Motion.reduced` under Reduce Motion).
extension AnyTransition {
  static func disclosed(reduceMotion: Bool) -> AnyTransition {
    .asymmetric(
      insertion: .opacity.animation(Motion.swap.animation(reduceMotion: reduceMotion)),
      removal: .opacity.animation(Motion.swap.animation(.exit, reduceMotion: reduceMotion))
    )
  }
}

private struct DisclosedTransition: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.transition(.disclosed(reduceMotion: reduceMotion))
  }
}

extension View {
  /// Comes and goes with a disclosure (`AnyTransition.disclosed`).
  func disclosedTransition() -> some View {
    modifier(DisclosedTransition())
  }
}
