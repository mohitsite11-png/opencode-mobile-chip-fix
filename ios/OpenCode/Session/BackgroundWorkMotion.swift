import ComposableArchitecture
import SwiftUI

/// Where the background-work glass is. The capsule and the panel are one
/// piece of Liquid Glass: two views in one `GlassEffectContainer` sharing a
/// `glassEffectID`, swapped inside one animation, so the system morphs the
/// capsule's glass into the panel's and back.
enum BackgroundWorkStage: Equatable {
  /// The capsule's glass, at rest.
  case closed
  /// The panel's glass morphing back into the capsule's.
  case capsule
  case panel
}

nonisolated enum BackgroundWorkTunables {
  static let dragCloses = Tunable<CGFloat>("composer.backgroundWork.dragCloses", "Drag closes past (pt)", default: 56, in: 20...200, step: 4)
  static let throwCloses = Tunable<CGFloat>("composer.backgroundWork.throwCloses", "Throw closes at (pt/s)", default: 550, in: 150...2_000, step: 25)
  static let dragScaleSpan = Tunable<CGFloat>("composer.backgroundWork.dragScaleSpan", "Drag scale span (pt)", default: 200, in: 80...500, step: 10)
  static let dragMinScale = Tunable<CGFloat>("composer.backgroundWork.dragMinScale", "Drag min scale", default: 0.90, in: 0.75...1.0, step: 0.01)
  static let upwardRubberBand = Tunable<CGFloat>("composer.backgroundWork.upwardRubberBand", "Upward rubber band (pt)", default: 28, in: 8...80, step: 2)
  /// The capsule's glyph frame from its leading edge, and its count lowered
  /// so the digits' caps sit centred (OC-477).
  static let glyphLeading = Tunable<CGFloat>("composer.backgroundWork.glyphLeading", "Capsule glyph leading (pt)", default: 8.25, in: 2...20, step: 0.5)
  static let countNudge = Tunable<CGFloat>("composer.backgroundWork.countNudge", "Capsule count nudge down (pt)", default: 1.0 / 3.0, in: -2...2, step: 1.0 / 6.0)
  /// The orb's and the shell glyph's disc sits a little high in its frame.
  static let orbGlyphNudgeY = Tunable<CGFloat>("composer.backgroundWork.orbGlyphNudgeY", "Glyph disc nudge down (pt)", default: 1.0 / 3.0, in: -4...4, step: 1.0 / 6.0)
  /// Between the orb and the shell disc when both run.
  static let pairGap = Tunable<CGFloat>("composer.backgroundWork.pairGap", "Orb to shell disc (pt)", default: 4, in: 0...12, step: 0.5)

  static func register(in store: TuningStore = .shared) {
    store.register(dragCloses, throwCloses, dragScaleSpan, dragMinScale, upwardRubberBand, glyphLeading, countNudge)
    store.register(orbGlyphNudgeY, pairGap)
  }
}

enum BackgroundWorkMotion {
  /// The capsule's glass grows into the panel (`panelOpen`) and folds back
  /// (`panelClose`).
  static func morph(opening: Bool, reduceMotion: Bool) -> Animation {
    Motion.panelOpen.animation(opening ? .enter : .exit, reduceMotion: reduceMotion)
  }

  /// Reduce Motion's cross-fade, for the capsule's counts.
  static var fade: Animation { Motion.reduced.animation(reduceMotion: true) }

  /// The fold back into the capsule, carrying a downward throw's speed
  /// (relative to the distance left, at most 4×) into `panelClose`, so it
  /// never bounces.
  static func closeAnimation(releaseVelocity: CGFloat, remainingDistance: CGFloat, reduceMotion: Bool) -> Animation {
    let relative = MotionRelease.relativeVelocity(releaseVelocity, from: 0, to: max(remainingDistance, 40))
    return Motion.panelClose.animation(initialVelocity: Double(min(max(relative, 0), 4)), reduceMotion: reduceMotion)
  }

  /// The capsule following its counts: its glass, words and glyph on one
  /// spring (`layout`), unbouncy so a word leaving is never cut by the glass
  /// coming back.
  static var resize: Animation { Motion.layout.animation(reduceMotion: false) }

  static let capsuleInset: CGFloat = 5
  static let panelRadius: CGFloat = 28
}

/// Pure state machine for dragging `BackgroundWorkPanel` down toward its
/// capsule or rubber-banding upward, including scroll-top takeover, threshold
/// haptics, release decision, and mid-return regrab continuity.
nonisolated struct BackgroundWorkDrag: Equatable, Sendable {
  enum ReleaseDecision: Equatable, Sendable {
    /// Spring back to the open panel (`offset = 0`), carrying `velocity` (pt/s).
    case returnToPanel(velocity: CGFloat)
    /// Morph from the current dragged frame into the capsule, carrying `velocity` (pt/s).
    case dismissToCapsule(velocity: CGFloat)
  }

  private static let upwardSlope: CGFloat = 0.35

  /// Current effective vertical offset in points (`> 0` downward, `< 0` upward rubber-banded).
  var offset: CGFloat = 0
  /// Current vertical velocity in `offset`-space (points/second).
  var velocity: CGFloat = 0
  /// True while a finger owns the panel drag.
  var isDragging = false
  /// True while `SpringSolver` is returning a below-threshold drag to `0`.
  var isReturning = false
  /// True once the current drag has crossed `dragCloses` downward.
  var isPastThreshold = false
  /// Where the panel stood (`offset`) when the current drag engaged, so a
  /// regrab mid-return starts with zero jump.
  var grabOffset: CGFloat = 0
  /// The gesture translation at the moment the panel drag engaged (after
  /// `DragGesture`'s `minimumDistance` or after a scrolled list reached its top),
  /// so the first dragged frame steps from `grabOffset` without jumping.
  var translationOrigin: CGFloat? = nil
  /// Previous gesture translation sample for scroll-top direction detection.
  var lastTranslation: CGFloat? = nil

  /// Above the open position the panel rubber-bands (`MotionRubberBand`,
  /// never more than `limit`); down it follows the finger 1:1.
  private static func band(_ limit: CGFloat) -> MotionRubberBand {
    MotionRubberBand(dimension: limit, coefficient: upwardSlope)
  }

  /// Maps raw finger pull (`> 0` downward, `< 0` upward) to vertical offset.
  static func rubberBandedOffset(
    forRawPull rawPull: CGFloat,
    limit: CGFloat = BackgroundWorkTunables.upwardRubberBand.value
  ) -> CGFloat {
    band(limit).band(rawPull, in: 0...CGFloat.greatestFiniteMagnitude)
  }

  /// The exact inverse of `rubberBandedOffset(forRawPull:limit:)`, so a
  /// regrab while rubber-banded upward resumes from the drawn `offset`.
  static func rawPull(
    forOffset offset: CGFloat,
    limit: CGFloat = BackgroundWorkTunables.upwardRubberBand.value
  ) -> CGFloat {
    band(limit).unband(offset, in: 0...CGFloat.greatestFiniteMagnitude)
  }

  /// `d offset / d rawPull`, so an upward release hands the spring the
  /// speed the panel is drawn moving.
  static func rubberBandDerivative(
    forRawPull rawPull: CGFloat,
    limit: CGFloat = BackgroundWorkTunables.upwardRubberBand.value
  ) -> CGFloat {
    rawPull < 0 ? band(limit).slope(at: rawPull) : 1
  }

  /// Prepares to catch the panel at `inFlightOffset` mid-return on the next
  /// drag sample with zero position jump.
  mutating func regrab(atOffset inFlightOffset: CGFloat) {
    offset = inFlightOffset
    grabOffset = inFlightOffset
    translationOrigin = nil
    lastTranslation = nil
    isReturning = false
    isPastThreshold = inFlightOffset > BackgroundWorkTunables.dragCloses.value
  }

  /// Clears active drag or return flags when the panel starts closing,
  /// preserving `offset` so the close morph begins where the panel is.
  mutating func stopForClose() {
    isDragging = false
    isReturning = false
    translationOrigin = nil
    lastTranslation = nil
    isPastThreshold = false
  }

  /// Updates the drag from a gesture sample. Returns `true` when the drag
  /// crosses the dismiss threshold downward and should play `.threshold`.
  @discardableResult
  mutating func beginOrUpdate(
    translation: CGFloat,
    velocity: CGFloat,
    scrollOffset: CGFloat = 0,
    isScrollable: Bool = false
  ) -> Bool {
    let previousTranslation = lastTranslation
    lastTranslation = translation

    if translationOrigin == nil {
      if isReturning {
        grabOffset = offset
        isReturning = false
      } else if !isDragging {
        grabOffset = offset
      }
      if isScrollable {
        let deltaY = translation - (previousTranslation ?? 0)
        // A scrolled list scrolls first and only hands off to the panel at its top.
        guard scrollOffset <= 0.5, deltaY > 0 || grabOffset > 0.5 else {
          return false
        }
      }
      translationOrigin = translation
      isDragging = true
      isPastThreshold = grabOffset > BackgroundWorkTunables.dragCloses.value
    }

    guard let origin = translationOrigin else { return false }
    let limit = BackgroundWorkTunables.upwardRubberBand.value
    var raw = Self.rawPull(forOffset: grabOffset, limit: limit) + (translation - origin)
    if isScrollable, raw < 0 {
      // Pushing back up past the open position on a scrollable list hands
      // upward movement back to the list's scroll view without jumping.
      translationOrigin = translation
      grabOffset = 0
      raw = 0
      if scrollOffset > 0.5 {
        translationOrigin = nil
        isDragging = false
      }
    }

    offset = Self.rubberBandedOffset(forRawPull: raw, limit: limit)
    self.velocity = velocity * Self.rubberBandDerivative(forRawPull: raw, limit: limit)

    let threshold = BackgroundWorkTunables.dragCloses.value
    if offset > threshold, !isPastThreshold {
      isPastThreshold = true
      return true
    } else if offset <= threshold - 2, isPastThreshold {
      isPastThreshold = false
    }
    return false
  }

  /// Decides whether releasing the finger morphs back into the capsule or
  /// springs back to the open panel. Preserves `offset` on dismiss so the
  /// morph starts where the panel is.
  mutating func end(velocity rawVelocity: CGFloat) -> ReleaseDecision {
    let wasDragging = isDragging
    isDragging = false
    translationOrigin = nil
    lastTranslation = nil
    isPastThreshold = false

    guard wasDragging || abs(offset) > 0.01 else {
      isReturning = false
      return .returnToPanel(velocity: 0)
    }

    let limit = BackgroundWorkTunables.upwardRubberBand.value
    let currentRaw = Self.rawPull(forOffset: offset, limit: limit)
    let effectiveVelocity = rawVelocity * Self.rubberBandDerivative(forRawPull: currentRaw, limit: limit)
    self.velocity = effectiveVelocity

    let dragCloses = BackgroundWorkTunables.dragCloses.value
    let throwCloses = BackgroundWorkTunables.throwCloses.value
    let dismissedByDistance = offset > dragCloses && rawVelocity >= -120
    let dismissedByVelocity = offset > 12 && rawVelocity > throwCloses

    if dismissedByDistance || dismissedByVelocity {
      isReturning = false
      return .dismissToCapsule(velocity: max(rawVelocity, 0))
    } else {
      isReturning = abs(offset) > 0.01 || abs(effectiveVelocity) > 1
      return .returnToPanel(velocity: effectiveVelocity)
    }
  }

  /// Advances a below-threshold return by `dt` seconds on `solver`. Returns
  /// `true` once the panel has settled back at `offset == 0`.
  @discardableResult
  mutating func stepReturn(using solver: inout SpringSolver, dt: CGFloat) -> Bool {
    let step = solver.step(dt: dt, snapWhenSettled: true)
    offset = step.value
    velocity = step.velocity
    if step.isSettled {
      offset = 0
      velocity = 0
      isReturning = false
      grabOffset = 0
      return true
    }
    return false
  }

  /// The panel's frame and content scale for the current `offset`.
  /// Dragging down translates the panel and scales it down slightly toward the
  /// capsule's leading/bottom frame; under Reduce Motion it translates 1:1
  /// without scaling.
  func placed(panel: CGRect, pill: CGRect, reduceMotion: Bool) -> (frame: CGRect, scale: CGFloat) {
    guard abs(offset) > 0.001 else { return (panel, 1) }
    guard offset > 0, !reduceMotion else {
      return (panel.offsetBy(dx: 0, dy: offset), 1)
    }
    let span = max(BackgroundWorkTunables.dragScaleSpan.value, 1)
    let minScale = min(max(BackgroundWorkTunables.dragMinScale.value, 0.5), 1)
    let progress = offset / (offset + span)
    let scale = 1 - (1 - minScale) * progress
    let width = max(pill.width, panel.width * scale)
    let height = max(pill.height, panel.height * scale)
    let frame = CGRect(x: panel.minX, y: panel.minY + offset, width: width, height: height)
    return (frame, scale)
  }
}

/// Drives interactive dragging, 120 Hz `SpringSolver` return-to-open, threshold
/// haptics, and mid-return regrab on `BackgroundWorkPresentation`.
@MainActor
@Observable
final class BackgroundWorkDragController {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var drag = BackgroundWorkDrag()
  @ObservationIgnored private var returnSolver = SpringSolver(.release, positionEpsilon: 0.15, velocityEpsilon: 2.0)
  @ObservationIgnored private var returnLink: MotionDisplayLink?
  @ObservationIgnored private let haptics: HapticsClient

  init(haptics: HapticsClient? = nil) {
    if let haptics {
      self.haptics = haptics
    } else {
      @Dependency(\.haptics) var resolved
      self.haptics = resolved
    }
  }

  /// Updates the drag for a gesture sample.
  func update(
    translation: CGFloat,
    velocity: CGFloat,
    scrollOffset: CGFloat = 0,
    isScrollable: Bool = false
  ) {
    if drag.translationOrigin == nil {
      if returnLink?.isRunning == true {
        returnLink?.stop()
        drag.regrab(atOffset: drag.offset)
      }
      haptics.prepare(.threshold)
    }
    if drag.beginOrUpdate(
      translation: translation,
      velocity: velocity,
      scrollOffset: scrollOffset,
      isScrollable: isScrollable
    ) {
      haptics.play(.threshold)
    }
  }

  /// Finishes the current drag, either starting the 120 Hz return spring to
  /// `offset = 0` or invoking `onDismiss` with `drag.offset` held at its release
  /// position for the capsule morph.
  @discardableResult
  func end(
    velocity: CGFloat,
    onDismiss: (CGFloat) -> Void = { _ in }
  ) -> BackgroundWorkDrag.ReleaseDecision {
    let decision = drag.end(velocity: velocity)
    switch decision {
    case let .returnToPanel(returnVelocity):
      guard drag.isReturning else {
        drag.offset = 0
        drag.grabOffset = 0
        return decision
      }
      // Back open on the release spring, carrying the finger's speed.
      returnSolver = SpringSolver(
        .release,
        value: drag.offset,
        velocity: returnVelocity,
        target: 0,
        reduceMotion: MotionReduce.isEnabled,
        positionEpsilon: 0.15,
        velocityEpsilon: 2.0
      )
      ensureReturnLink()
      returnLink?.start()
    case let .dismissToCapsule(releaseVelocity):
      returnLink?.stop()
      onDismiss(releaseVelocity)
    }
    return decision
  }

  /// Steps the return spring manually (used by deterministic tests and the display link).
  @discardableResult
  func stepReturn(dt: CGFloat) -> Bool {
    let settled = drag.stepReturn(using: &returnSolver, dt: dt)
    if settled {
      returnLink?.stop()
    }
    return settled
  }

  /// Stops any in-flight return spring or active drag before the panel morphs
  /// back into the capsule, preserving `drag.offset` as the close morph's start.
  func stopReturn() {
    returnLink?.stop()
    drag.stopForClose()
  }

  func reset() {
    returnLink?.stop()
    drag = BackgroundWorkDrag()
  }

  private func ensureReturnLink() {
    guard returnLink == nil else { return }
    returnLink = MotionDisplayLink(surface: "backgroundWork.dragReturn") { [weak self] tick in
      guard let self else { return .stop }
      return self.stepReturn(dt: tick.dt) ? .stop : .continue
    }
  }
}
