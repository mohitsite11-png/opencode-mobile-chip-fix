import Foundation
import Testing
@testable import OpenCode

/// The title's loading breath (D-48): it eases in from full, breathes down to
/// 45% and back, and eases back to full from wherever it is, never jumping.
struct TitleBreathTests {
  /// Without tuning (everyone outside Developer Mode) the title loads with
  /// the breathing that shipped before D-54, at its shipped period and depth.
  @Test func todaysLookUsesTheShippedBreathing() {
    #expect(TitleLoadingTunables.style.defaultValue == .breathing)
    #expect(TitleLoadingTunables.usesShippedLook)
    #expect(TitleBreath.period == 1.7 && abs(TitleBreath.depth - 0.55) < 1e-9)
    #expect(TitleLoadingTunables.options.presets.first?.values.isEmpty == true)
  }

  private let frame = 1.0 / 60

  /// Samples `breath` every frame from `from` for `duration` seconds.
  private func samples(_ breath: TitleBreath, from: TimeInterval, for duration: TimeInterval) -> [Double] {
    stride(from: from, through: from + duration, by: frame).map { breath.opacity(at: $0) }
  }

  /// The largest change between consecutive frames.
  private func largestStep(_ values: [Double]) -> Double {
    zip(values, values.dropFirst()).map { abs($1 - $0) }.max() ?? 0
  }

  @Test func breathingStartsAtFullAndStill() {
    let breath = TitleBreath.rest.retargeted(active: true, reduceMotion: false, at: 10)
    let start = breath.value(at: 10)
    #expect(abs(start.opacity - 1) < 1e-9)
    #expect(abs(start.velocity) < 1e-9)
    #expect(breath.opacity(at: 10 + frame) > 0.999)
  }

  @Test func aBreathDimsToFortyFivePercentAndReturns() {
    let breath = TitleBreath.rest.retargeted(active: true, reduceMotion: false, at: 0)
    let half = TitleBreath.period / 2
    #expect(abs(breath.opacity(at: half) - 0.45) < 0.001)
    #expect(abs(breath.opacity(at: TitleBreath.period) - 1) < 0.001)
    let values = samples(breath, from: 0, for: TitleBreath.period * 2)
    #expect(values.min()! >= 0.45 - 0.001)
    #expect(largestStep(values) < 0.02)
    #expect(!breath.isSettled(at: 100))
  }

  @Test(arguments: [0.2, 0.5, 0.85, 1.3])
  func endingMidBreathEasesBackToFullWithoutAJump(endsAt: TimeInterval) {
    let breathing = TitleBreath.rest.retargeted(active: true, reduceMotion: false, at: 0)
    let before = breathing.value(at: endsAt)
    let easing = breathing.retargeted(active: false, reduceMotion: false, at: endsAt)
    let after = easing.value(at: endsAt)
    #expect(abs(after.opacity - before.opacity) < 1e-9)
    #expect(abs(after.velocity - before.velocity) < 1e-6)
    let values = samples(easing, from: endsAt, for: TitleBreath.settleSeconds)
    #expect(largestStep(values) < 0.08)
    #expect(abs(easing.opacity(at: endsAt + TitleBreath.settleSeconds) - 1) < 0.005)
    #expect(easing.isSettled(at: endsAt + TitleBreath.settleSeconds))
    #expect(easing.opacity(at: endsAt + 5) == 1)
  }

  /// A read starting while the title is still easing back picks the breath
  /// up where the title is, on its way down, rather than from full.
  @Test func resumingWhileEasingBackCarriesOn() {
    let breathing = TitleBreath.rest.retargeted(active: true, reduceMotion: false, at: 0)
    let easing = breathing.retargeted(active: false, reduceMotion: false, at: 0.85)
    let resumeAt = 0.95
    let shown = easing.opacity(at: resumeAt)
    #expect(shown < 0.9)
    let resumed = easing.retargeted(active: true, reduceMotion: false, at: resumeAt)
    #expect(abs(resumed.opacity(at: resumeAt) - shown) < 1e-9)
    #expect(abs(resumed.target(at: resumeAt).opacity - shown) < 1e-6)
    #expect(largestStep(samples(resumed, from: resumeAt, for: 2)) < 0.08)
  }

  @Test func flappingNeverJumps() {
    // Reads toggling the cue on and off, sampled every frame on one clock.
    var switches: [(at: TimeInterval, active: Bool)] = []
    var time = 0.0
    for (active, length) in [(true, 0.22), (false, 0.1), (true, 0.48), (false, 0.08), (true, 0.9), (false, 0.6)] {
      switches.append((time, active))
      time += length
    }
    var breath = TitleBreath.rest
    var values: [Double] = []
    for step in 0..<Int(time / frame) {
      let now = Double(step) * frame
      if let next = switches.first, next.at <= now {
        switches.removeFirst()
        breath = breath.retargeted(active: next.active, reduceMotion: false, at: now)
      }
      values.append(breath.opacity(at: now))
    }
    #expect(largestStep(values) < 0.08)
    #expect(abs(values.last! - 1) < 0.01)
  }

  @Test func reduceMotionFadesToASteadyDimAndBack() {
    let dimming = TitleBreath.rest.retargeted(active: true, reduceMotion: true, at: 0)
    #expect(dimming.opacity(at: 0) == 1)
    #expect(abs(dimming.opacity(at: TitleBreath.settleSeconds) - TitleBreath.reducedOpacity) < 0.005)
    #expect(dimming.isSettled(at: TitleBreath.settleSeconds))
    #expect(dimming.restingOpacity == TitleBreath.reducedOpacity)
    let values = samples(dimming, from: 0, for: 3)
    #expect(values.allSatisfy { $0 >= TitleBreath.reducedOpacity - 0.005 })
    #expect(largestStep(values) < 0.08)
    let restoring = dimming.retargeted(active: false, reduceMotion: true, at: 3)
    #expect(abs(restoring.opacity(at: 3) - TitleBreath.reducedOpacity) < 0.005)
    #expect(abs(restoring.opacity(at: 3 + TitleBreath.settleSeconds) - 1) < 0.005)
    #expect(restoring.restingOpacity == 1)
  }

  @Test func renderServerPlanPreservesContinuityAcrossStartStopResumeAndReduceMotion() {
    let start = TitleBreath.rest.retargeted(active: true, reduceMotion: false, at: 10)
    let startPlan = start.renderServerPlan(at: 10)
    #expect(abs(startPlan.initialOpacity - 1) < 1e-9)
    #expect(startPlan.leadInToTroughDuration == nil)
    #expect(startPlan.repeatingHalfPeriod == TitleBreath.period / 2)
    #expect(abs(startPlan.targetOpacity - 0.45) < 1e-9)
    #expect(startPlan.springResponse == nil)

    let stopped = start.retargeted(active: false, reduceMotion: false, at: 10.6)
    let stopPlan = stopped.renderServerPlan(at: 10.6)
    #expect(abs(stopPlan.initialOpacity - start.opacity(at: 10.6)) < 1e-9)
    #expect(stopPlan.repeatingHalfPeriod == nil)
    #expect(stopPlan.targetOpacity == 1.0)
    #expect(stopPlan.springResponse == TitleBreath.response)

    let resumed = stopped.retargeted(active: true, reduceMotion: false, at: 10.72)
    let resumePlan = resumed.renderServerPlan(at: 10.72)
    #expect(abs(resumePlan.initialOpacity - stopped.opacity(at: 10.72)) < 1e-9)
    #expect(resumePlan.leadInToTroughDuration != nil)
    if let leadIn = resumePlan.leadInToTroughDuration {
      #expect(leadIn > 0.05 && leadIn < TitleBreath.period / 2)
    }
    #expect(resumePlan.repeatingHalfPeriod == TitleBreath.period / 2)
    #expect(resumePlan.targetOpacity == 1.0)

    let reduced = resumed.retargeted(active: true, reduceMotion: true, at: 11.0)
    let reducedPlan = reduced.renderServerPlan(at: 11.0)
    #expect(abs(reducedPlan.initialOpacity - resumed.opacity(at: 11.0)) < 1e-9)
    #expect(reducedPlan.targetOpacity == TitleBreath.reducedOpacity)
    #expect(reducedPlan.springResponse == TitleBreath.response)
  }

  @Test func shaderEnvelopeEasesSmoothlyWithoutJumpingOnMidFlightRetarget() {
    let active = TitleBreath.rest.retargeted(active: true, reduceMotion: true, at: 0)
    #expect(abs(active.envelope(at: 0)) < 1e-6)
    #expect(abs(active.envelope(at: TitleBreath.settleSeconds) - 1) < 0.01)

    let mid = 0.14
    let midEnv = active.envelope(at: mid)
    #expect(midEnv > 0.2 && midEnv < 0.9)
    let stopped = active.retargeted(active: false, reduceMotion: true, at: mid)
    #expect(abs(stopped.envelope(at: mid) - midEnv) < 1e-6)
    #expect(abs(stopped.envelope(at: mid + TitleBreath.settleSeconds)) < 0.01)
  }
}

/// Which title shows while titles change under a breath (`TitleHold`).
struct TitleHoldTests {
  private let settle = TitleBreath.settleSeconds

  /// Switching sessions in place mid-breath shows the new session's title
  /// at once, even before the hold has seen the switch.
  @Test func switchingMidBreathShowsTheNewTitleAtOnce() {
    var hold = TitleHold(identity: "ses_a", title: "Fix the upload test", isBreathing: true)
    #expect(hold.title(for: "ses_b", latest: "Release notes") == "Release notes")
    hold.update(identity: "ses_b", title: "Release notes", isBreathing: false, now: 10)
    #expect(hold.shown == "Release notes")
    #expect(hold.wakeAt == nil)
  }

  /// Within the ease back after a breath, another session still shows its
  /// own title straight away.
  @Test func switchingWhileTheBreathEasesBackShowsTheNewTitle() {
    var hold = TitleHold(identity: "ses_a", title: "Fix the upload test", isBreathing: true)
    hold.update(identity: "ses_a", title: "Fix the upload test", isBreathing: false, now: 10)
    hold.update(identity: "ses_b", title: "Release notes", isBreathing: false, now: 10 + settle / 3)
    #expect(hold.shown == "Release notes")
    #expect(hold.wakeAt == nil)
  }

  /// A new session that starts breathing right after the switch breathes
  /// its own title, never the last session's.
  @Test func aSessionBreathingRightAfterTheSwitchShowsItsOwnTitle() {
    var hold = TitleHold(identity: "ses_a", title: "Fix the upload test", isBreathing: true)
    hold.update(identity: "ses_a", title: "Fix the upload test", isBreathing: false, now: 10)
    #expect(hold.title(for: "ses_b", latest: "Release notes") == "Release notes")
    hold.update(identity: "ses_b", title: "Release notes", isBreathing: true, now: 10.05)
    #expect(hold.shown == "Release notes")
    hold.update(identity: "ses_b", title: "Release notes", isBreathing: false, now: 11.5)
    hold.settle(now: 11.5 + settle)
    #expect(hold.shown == "Release notes")
  }

  /// Auto Rename's title arrives in the same update its breath ends: it
  /// waits for the ease back, then shows.
  @Test func aTitleArrivingAsTheBreathEndsWaitsForTheEaseBack() {
    var hold = TitleHold(identity: "ses_a", title: "Fix the upload test", isBreathing: true)
    hold.update(identity: "ses_a", title: "Upload test races its callback", isBreathing: false, now: 10)
    #expect(hold.shown == "Fix the upload test")
    #expect(hold.wakeAt == 10 + settle)
    hold.settle(now: 10 + settle / 2)
    #expect(hold.shown == "Fix the upload test")
    hold.settle(now: 10 + settle)
    #expect(hold.shown == "Upload test races its callback")
    #expect(hold.wakeAt == nil)
  }

  /// A title changing while it breathes waits until the breath ends.
  @Test func aTitleChangingMidBreathWaitsForItsEnd() {
    var hold = TitleHold(identity: "ses_a", title: "Old", isBreathing: true)
    hold.update(identity: "ses_a", title: "New", isBreathing: true, now: 10)
    #expect(hold.shown == "Old")
    #expect(hold.wakeAt == nil)
    hold.update(identity: "ses_a", title: "New", isBreathing: false, now: 11)
    #expect(hold.shown == "Old")
    hold.settle(now: 11 + settle)
    #expect(hold.shown == "New")
  }

  /// With nothing breathing, a new title shows at once, and a draft keeps
  /// its identity as it becomes its session.
  @Test func aTitleWithoutABreathShowsAtOnce() {
    var hold = TitleHold(identity: "draft-3", title: "New Session", isBreathing: false)
    hold.update(identity: "draft-3", title: "Fix the upload test", isBreathing: false, now: 10)
    #expect(hold.shown == "Fix the upload test")
    #expect(hold.wakeAt == nil)
  }
}
