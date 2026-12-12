import ComposableArchitecture
import SwiftUI
import UIKit

/// Catch Up's finish (D-133, Count to Check): the last card gone, Catch Up
/// closes itself and the drawer's Catch Up row rolls its count to 0, draws
/// the 0 into a checkmark, turns its title to All Caught Up and sweeps a
/// shimmer across once (a soft band, then a narrow glint that overtakes it),
/// rests, then folds away like any shortcut. It plays while Catch Up is still
/// closing (the return takes 0.45 s), so the close, the
/// check and the glow read as one motion rather than waiting for the exit.
/// `CatchUpFeature`
/// owns the moment (`justFinished`, the `.success` haptic, the rest);
/// `DrawerShortcutMotion` clocks it and `DrawerCatchUpFinishedLabel` draws it.
nonisolated enum CatchUpFinishTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Finish"]

  /// The session coming back from faint, slightly small and low as Catch Up
  /// closes itself (`SessionDrawerContainer+CatchUp`).
  static let sessionReturn = TunableSpring("catchUp.finish.sessionReturn", "Session returns", duration: 0.48, bounce: 0.08)
  static let closeDelay = Tunable<Double>("catchUp.finish.closeDelay", "Close once emptied elsewhere (s)", default: 0.1, in: 0...0.6, step: 0.01)
  static let landDelay = Tunable<Double>("catchUp.finish.landDelay", "Row starts as Catch Up closes (s)", default: 0.06, in: 0...1, step: 0.01)
  static let roll = Tunable<Double>("catchUp.finish.roll", "Count roll (s)", default: 0.26, in: 0.1...1, step: 0.01)
  static let checkDelay = Tunable<Double>("catchUp.finish.checkDelay", "Check starts after landing (s)", default: 0.22, in: 0.1...1.5, step: 0.01)
  static let zeroFade = Tunable<Double>("catchUp.finish.zeroFade", "0 fade (s)", default: 0.16, in: 0.05...0.6, step: 0.01)
  static let checkDraw = Tunable<Double>("catchUp.finish.checkDraw", "Check draw (s)", default: 0.32, in: 0.1...1, step: 0.01)
  static let titleSwap = Tunable<Double>("catchUp.finish.titleSwap", "Title swap (s)", default: 0.32, in: 0.1...1, step: 0.01)
  static let titleTravel = Tunable<Double>("catchUp.finish.titleTravel", "Title travel (pt)", default: 8, in: 0...20, step: 0.5)
  static let blur = Tunable<Double>("catchUp.finish.blur", "Swap blur (pt)", default: 3, in: 0...10, step: 0.5)
  static let glowDelay = Tunable<Double>("catchUp.finish.glowDelay", "Glow starts after check (s)", default: 0.04, in: 0...1, step: 0.01)
  static let glowDuration = Tunable<Double>("catchUp.finish.glowDuration", "Shimmer sweep (s)", default: 1.25, in: 0.3...2.5, step: 0.05)
  static let glowOpacity = Tunable<Double>("catchUp.finish.glowOpacity", "Glow opacity", default: 0.75, in: 0...1, step: 0.05)
  static let glintOpacity = Tunable<Double>("catchUp.finish.glintOpacity", "Glint opacity", default: 0.55, in: 0...1, step: 0.05)
  static let glowTint = Tunable<Double>("catchUp.finish.glowTint", "Row tint at peak", default: 0.10, in: 0...0.4, step: 0.01)
  static let rest = Tunable<Double>("catchUp.finish.rest", "Stays for (s)", default: 4, in: 1...12, step: 0.5)
  static let reducedLandDelay = Tunable<Double>("catchUp.finish.reducedLandDelay", "Reduce Motion: row starts as Catch Up closes (s)", default: 0.06, in: 0...1, step: 0.01)
  static let reducedCheckDelay = Tunable<Double>("catchUp.finish.reducedCheckDelay", "Reduce Motion: check starts after landing (s)", default: 0.16, in: 0...1, step: 0.01)

  static func register(in store: TuningStore = .shared) {
    store.register(sessionReturn)
    store.register(closeDelay, landDelay, roll, checkDelay, zeroFade, checkDraw, titleSwap, titleTravel, blur)
    store.register(glowDelay, glowDuration, glowOpacity, glintOpacity, glowTint, rest, reducedLandDelay, reducedCheckDelay)
  }
}

extension CatchUpFinishTunables {
  /// The session's return as a UIKit animator, on `sessionReturn`.
  @MainActor
  static func sessionReturnAnimator() -> UIViewPropertyAnimator {
    // motion-allow: raw-spring -- Catch Up's finish is a signature moment with its own spring
    UIViewPropertyAnimator(duration: sessionReturn.duration.value, dampingRatio: 1 - sessionReturn.bounce.value)
  }
}

/// When each part of the finish happens and how the row looks at a moment,
/// in seconds from the row's landing (`landDelay` after Catch Up starts closing).
nonisolated struct CatchUpFinishTimeline: Equatable, Sendable {
  var landDelay: Double
  var roll: Double
  var checkDelay: Double
  var zeroFade: Double
  var checkDraw: Double
  var titleSwap: Double
  var titleTravel: Double
  var blur: Double
  var glowDelay: Double
  var glowDuration: Double
  var glowOpacity: Double
  var glintOpacity: Double
  var glowTint: Double
  var rest: Double
  var fade: Double
  var reducedMotion: Bool

  @MainActor
  static func current(reducedMotion: Bool) -> Self {
    typealias T = CatchUpFinishTunables
    return Self(
      landDelay: reducedMotion ? T.reducedLandDelay.value : T.landDelay.value,
      roll: T.roll.value,
      checkDelay: reducedMotion ? T.reducedCheckDelay.value : T.checkDelay.value,
      zeroFade: T.zeroFade.value,
      checkDraw: T.checkDraw.value,
      titleSwap: T.titleSwap.value,
      titleTravel: T.titleTravel.value,
      blur: T.blur.value,
      glowDelay: T.glowDelay.value,
      glowDuration: T.glowDuration.value,
      glowOpacity: T.glowOpacity.value,
      glintOpacity: T.glintOpacity.value,
      glowTint: T.glowTint.value,
      rest: T.rest.value,
      fade: Motion.reduced.curve().duration,
      reducedMotion: reducedMotion
    )
  }

  /// Seconds after Catch Up starts closing that the check starts and `.success` plays.
  var checkTime: Double { landDelay + checkDelay }
  /// Seconds after Catch Up starts closing that the row folds away.
  var restEnd: Double { max(landDelay + rest, settlesAt) }
  /// Seconds after Catch Up starts closing that the row stops moving.
  var settlesAt: Double {
    reducedMotion
      ? checkTime + fade
      : checkTime + max(glowDelay + glowDuration + 0.15, checkDraw * 2, titleSwap * 2)
  }

  struct Frame: Equatable {
    var showsZero: Bool
    var countOpacity: Double
    var countBlur: Double
    var countScale: Double
    var checkTrim: Double
    var checkOpacity: Double
    var oldTitleOpacity: Double
    var oldTitleOffset: Double
    var oldTitleBlur: Double
    var newTitleOpacity: Double
    var newTitleOffset: Double
    var newTitleBlur: Double
    /// 0 (off the leading edge) to 1 (off the trailing edge).
    var sweepPosition: Double
    var sweepOpacity: Double
    /// A narrow glint that sets off after the sweep and overtakes it.
    var glintPosition: Double
    var glintOpacity: Double
    var tint: Double
  }

  /// The row `u` seconds after it lands; before landing it still reads Catch Up.
  func frame(at u: Double) -> Frame {
    let t2 = checkDelay
    if reducedMotion {
      // Calm fallback: the count fades out as the check fades in, and the
      // title cross-fades, without travel, blur or sweep.
      let s = Self.easeOut(Self.segment(u, from: t2, over: fade))
      return Frame(
        showsZero: false, countOpacity: 1 - s, countBlur: 0, countScale: 1,
        checkTrim: 1, checkOpacity: s,
        oldTitleOpacity: 1 - s, oldTitleOffset: 0, oldTitleBlur: 0,
        newTitleOpacity: s, newTitleOffset: 0, newTitleBlur: 0,
        sweepPosition: 0, sweepOpacity: 0, glintPosition: 0, glintOpacity: 0, tint: 0
      )
    }
    let z = Self.easeOut(Self.segment(u, from: t2 - 0.04, over: zeroFade))
    let trim = Self.spring(u - t2, duration: checkDraw)
    let s = Self.spring(u - t2, duration: titleSwap)
    let sweepStart = t2 + glowDelay
    let k = Self.segment(u, from: sweepStart, over: glowDuration)
    let glint = Self.segment(u, from: sweepStart + glowDuration * 0.2, over: glowDuration * 0.5)
    let tintK = Self.segment(u, from: sweepStart - 0.1, over: glowDuration + 0.25)
    return Frame(
      showsZero: u >= 0,
      countOpacity: 1 - z,
      countBlur: blur * z,
      countScale: 1 - 0.14 * z,
      checkTrim: trim,
      checkOpacity: 1,
      oldTitleOpacity: 1 - Self.clamp(s * 1.3),
      oldTitleOffset: -titleTravel * s,
      oldTitleBlur: blur * Self.clamp(s),
      newTitleOpacity: Self.clamp(s * 1.15),
      newTitleOffset: titleTravel * (1 - s),
      newTitleBlur: blur * (1 - Self.clamp(s)),
      sweepPosition: Self.easeInOut(k),
      sweepOpacity: sin(.pi * k) * glowOpacity,
      glintPosition: Self.easeInOut(glint),
      glintOpacity: sin(.pi * glint) * glintOpacity,
      tint: glowTint * sin(.pi * tintK)
    )
  }

  /// Virtual seconds since `start` at `date`, on `AnimationTimeScale`'s clock.
  @MainActor
  static func elapsed(since start: TimeInterval, at date: Date = .now) -> Double {
    AnimationTimeScale.shared.referenceNow(at: date.timeIntervalSinceReferenceDate) - start
  }

  static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
  static func segment(_ t: Double, from start: Double, over duration: Double) -> Double {
    clamp((t - start) / max(duration, 0.0001))
  }
  static func easeOut(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
  static func easeInOut(_ x: Double) -> Double {
    let u = clamp(x)
    return u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
  }

  /// A critically damped spring's 0→1 step response (`ω = 2π / duration`).
  static func spring(_ t: Double, duration: Double) -> Double {
    guard t > 0 else { return 0 }
    let omega = 2 * .pi / max(duration, 0.0001)
    return 1 - (1 + omega * t) * exp(-omega * t)
  }
}

extension CatchUpFeature {
  /// The finish's own actions: `.finished` starts the timeline, which plays
  /// `.success` at the check and rests; a tap or arriving work ends it early.
  func reduceFinish(_ state: inout State, _ action: Action) -> Effect<Action> {
    switch action {
    case let .finished(reducedMotion):
      guard let exiting = state.stack, exiting.queue.isEmpty else { return .none }
      state.stack = nil
      state.exitingStack = exiting
      state.justFinished = true
      state.finishes += 1
      let timeline = CatchUpFinishTimeline.current(reducedMotion: reducedMotion)
      let check = timeline.checkTime
      let rest = timeline.restEnd
      return .run { [clock] send in
        try await clock.sleep(for: .seconds(check))
        await send(.finishChecked)
        try await clock.sleep(for: .seconds(rest - check))
        await send(.finishRested)
      }
      .cancellable(id: CancelID.finish, cancelInFlight: true)

    case .finishChecked:
      // Ended early (a tap or new work) means no `.success`.
      guard state.justFinished else { return .none }
      haptics.play(.success)
      @Dependency(\.experimentalFeatures) var experimentalFeatures
      @Dependency(\.soundEffects) var soundEffects
      if experimentalFeatures(.soundEffects) { soundEffects.play(.catchUpDone) }
      return .none

    case .finishRested:
      state.justFinished = false
      return .none

    case .tapped, .workArrived:
      guard state.justFinished else { return .none }
      state.justFinished = false
      return .cancel(id: CancelID.finish)

    default:
      return .none
    }
  }
}

/// The Catch Up row once Catch Up is finished. `start` is the virtual
/// reference time the drawer first showed it (`DrawerShortcutMotion`); nil
/// holds it at Catch Up with its count.
struct DrawerCatchUpFinishedLabel: View {
  let start: TimeInterval?
  let fromCount: Int
  let reducedMotion: Bool
  let cornerRadius: CGFloat
  @State private var isSettled = false

  var body: some View {
    let timeline = CatchUpFinishTimeline.current(reducedMotion: reducedMotion)
    TimelineView(.animation(paused: start == nil || isSettled)) { context in
      let elapsed = start.map { CatchUpFinishTimeline.elapsed(since: $0, at: context.date) } ?? 0
      label(timeline.frame(at: elapsed - timeline.landDelay), timeline: timeline)
    }
    .task(id: start) {
      isSettled = false
      guard let start else { return }
      let remaining = timeline.settlesAt - CatchUpFinishTimeline.elapsed(since: start)
      if remaining > 0 {
        // motion-allow: sleep-visual-timer -- only pauses the row's clock once its timeline has settled; nothing on screen waits on it
        try? await Task.sleep(for: .seconds(ComposerMorph.wallSeconds(remaining)))
      }
      guard !Task.isCancelled else { return }
      isSettled = true
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("All Caught Up")
    .accessibilityIdentifier("drawer-catch-up")
  }

  private func label(_ frame: CatchUpFinishTimeline.Frame, timeline: CatchUpFinishTimeline) -> some View {
    let tone = Color(uiColor: CatchUpMetrics.readColor)
    var rollStyle = RollingNumberTunables.style()
    rollStyle.duration = timeline.roll
    rollStyle.bounce = 0
    return DrawerShortcutLabel(systemImage: "rectangle.stack") {
      ZStack(alignment: .leading) {
        Text("Catch Up")
          .opacity(frame.oldTitleOpacity)
          .offset(y: frame.oldTitleOffset)
          .blur(radius: frame.oldTitleBlur)
        Text("All Caught Up")
          .opacity(frame.newTitleOpacity)
          .offset(y: frame.newTitleOffset)
          .blur(radius: frame.newTitleBlur)
      }
    } accessory: {
      ZStack(alignment: .trailing) {
        RollingNumber(
          frame.showsZero ? 0 : fromCount,
          font: .textStyle(DrawerTunables.countFont.value.uiTextStyle, monospacedDigits: true),
          style: rollStyle,
          alignment: .trailing
        )
        .foregroundStyle(.secondary)
        .scaleEffect(frame.countScale, anchor: .trailing)
        .blur(radius: frame.countBlur)
        .opacity(frame.countOpacity)
        CatchUpFinishCheckShape()
          .trim(from: 0, to: frame.checkTrim)
          .stroke(tone, style: StrokeStyle(lineWidth: 1.95, lineCap: .round, lineJoin: .round))
          .frame(width: 18, height: 18)
          .opacity(frame.checkOpacity)
      }
    }
    .background {
      ZStack {
        Color(.systemBackground)
        tone.opacity(frame.tint)
        if frame.sweepOpacity > 0.001 || frame.glintOpacity > 0.001 {
          GeometryReader { proxy in
            if frame.sweepOpacity > 0.001 {
              LinearGradient(
                stops: [
                  .init(color: tone.opacity(0), location: 0),
                  .init(color: tone.opacity(0.30), location: 0.38),
                  .init(color: .white.opacity(0.16), location: 0.5),
                  .init(color: tone.opacity(0.30), location: 0.62),
                  .init(color: tone.opacity(0), location: 1),
                ],
                startPoint: UnitPoint(x: 0, y: 0.41),
                endPoint: UnitPoint(x: 1, y: 0.59)
              )
              .frame(width: 150)
              .offset(x: -160 + (proxy.size.width + 170) * frame.sweepPosition)
              .opacity(frame.sweepOpacity)
            }
            if frame.glintOpacity > 0.001 {
              LinearGradient(
                colors: [.white.opacity(0), .white.opacity(0.7), .white.opacity(0)],
                startPoint: .leading,
                endPoint: .trailing
              )
              .frame(width: 30, height: proxy.size.height * 2)
              .rotationEffect(.degrees(18))
              .offset(x: -40 + (proxy.size.width + 50) * frame.glintPosition, y: -proxy.size.height / 2)
              .opacity(frame.glintOpacity)
              .blendMode(.plusLighter)
            }
          }
        }
      }
      .clipShape(.rect(cornerRadius: cornerRadius))
    }
  }
}

/// The trailing checkmark the 0 becomes, drawn by trimming.
nonisolated private struct CatchUpFinishCheckShape: Shape {
  func path(in rect: CGRect) -> Path {
    // The prototype's `M5.2 12.6 l4.3 4.3 9.3-10` in a 24-point box.
    let sx = rect.width / 24, sy = rect.height / 24
    var path = Path()
    path.move(to: CGPoint(x: rect.minX + 5.2 * sx, y: rect.minY + 12.6 * sy))
    path.addLine(to: CGPoint(x: rect.minX + 9.5 * sx, y: rect.minY + 16.9 * sy))
    path.addLine(to: CGPoint(x: rect.minX + 18.8 * sx, y: rect.minY + 6.9 * sy))
    return path
  }
}
