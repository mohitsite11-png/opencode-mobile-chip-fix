import CoreGraphics
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct MotionSystemTests {
  @Test @MainActor
  func motionRolesRegisterInFourSectionsWithTheApprovedStartingValues() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    Motion.register(in: store)

    let rows = store.descriptors.filter { $0.group == "motion" }
    #expect(TuningPanel.sections(rows).map(\.title) == Motion.sectionTitles)
    #expect(rows.allSatisfy { $0.key.split(separator: ".").count >= 3 }, "every key is motion.<section>.<name>")
    #expect(Set(rows.map(\.key)).isSuperset(of: [
      "motion.springs.microIn.duration", "motion.springs.panelOpen.bounce", "motion.springs.releaseOmega",
      "motion.springs.keyboard", "motion.fades.press", "motion.fades.reduced", "motion.fades.staggerCap",
      "motion.geometry.pressScale", "motion.geometry.widthLead", "motion.geometry.flickVelocity",
      "motion.ambient.breathPeriod", "motion.ambient.sweepPeriod",
    ]))

    #expect(Motion.press.curve() == .easeOut(duration: 0.10))
    #expect(Motion.press.curve(.exit) == .spring(duration: 0.26, bounce: 0.15), "press lets go on microIn")
    #expect(Motion.microIn.curve() == .spring(duration: 0.26, bounce: 0.15))
    #expect(Motion.microIn.curve(.exit) == .spring(duration: 0.18, bounce: 0))
    #expect(Motion.microOut.curve() == .spring(duration: 0.18, bounce: 0))
    #expect(Motion.swap.curve() == .easeOut(duration: 0.22))
    #expect(Motion.swap.curve(.exit) == .easeOut(duration: 0.14))
    #expect(Motion.layout.curve() == .spring(duration: 0.34, bounce: 0))
    #expect(Motion.layout.curve(.exit) == .spring(duration: 0.26, bounce: 0))
    #expect(Motion.collapse.curve() == .spring(duration: 0.26, bounce: 0))
    #expect(Motion.panelOpen.curve() == .spring(duration: 0.40, bounce: 0.10))
    #expect(Motion.panelOpen.curve(.exit) == .spring(duration: 0.30, bounce: 0))
    #expect(Motion.panelClose.curve() == .spring(duration: 0.30, bounce: 0))
    #expect(Motion.surface.curve() == .spring(duration: 0.44, bounce: 0))
    #expect(abs(Motion.release.curve().duration - 2 * .pi / 28.5) < 1e-9)
    #expect(Motion.release.curve().bounce == 0)
    #expect(Motion.flight.curve() == .spring(duration: 0.38, bounce: 0))
    #expect(Motion.keyboard.curve() == .spring(duration: 0.267, bounce: 0))
    #expect(Motion.dim.curve() == .easeOut(duration: 0.32))
    #expect(Motion.reduced.curve() == .easeInOut(duration: 0.20))

    // Bounce only when something summoned arrives, never on an exit.
    for role in MotionRole.allCases {
      #expect(role.curve(.exit).bounce == 0 || role == .press, "\(role) exits without bounce")
    }
    #expect(Motion.pressScale.defaultValue == 0.97)
    #expect(Motion.microInScale.defaultValue == 0.85)
    #expect(Motion.swapScale.defaultValue == 0.96)
    #expect(Motion.blurSubtle.defaultValue == 3)
    #expect(Motion.rollDistance.defaultValue == 5)
    #expect(Motion.flickVelocity.defaultValue == 250)
    #expect(Motion.widthLead.defaultValue == 1.65)
    #expect(Motion.breathPeriod.defaultValue == 1.70)
    #expect(Motion.sweepPeriod.defaultValue == 1.60)

    #expect(MotionRole.staggerDelay(index: 0) == 0)
    #expect(abs(MotionRole.staggerDelay(index: 3) - 0.06) < 1e-9)
    #expect(MotionRole.staggerDelay(index: 12) == 0.10, "a group arrives within the cap")
  }

  @Test
  func deprecatedAliasesKeepTodaysValuesSoNothingVisibleChanges() {
    #expect(Motion.legacyPanelOpen == MotionSpring(duration: 0.34, bounce: 0.12))
    #expect(Motion.legacyPanelOpen.animation(reduceMotion: false) == .spring(duration: 0.34, bounce: 0.12))
    #expect(Motion.legacyPanelOpen.animation(reduceMotion: true) == .easeInOut(duration: 0.20))
    #expect(Motion.fadeStandard.value == 0.22)
    #expect(Motion.fadeFast.value == 0.14)
    #expect(Motion.fadeSlow.value == 0.32)
    #expect(Motion.reducedFade.value == 0.20)
    #expect(Motion.reducedFadeAnimation == .easeInOut(duration: 0.20))
    #expect(Motion.fadeStandard.easeOut(delay: Motion.contentDelay) == Animation.easeOut(duration: 0.22).delay(0.05))
    #expect(Motion.fadeFast.easeOut(reduceMotion: true) == .easeInOut(duration: 0.20))
    #expect(Motion.contentDelay.value == 0.05)
    #expect(Motion.staggerStep.value == 0.02)
    #expect(Motion.blurPanel.value == 8)
    #expect(Motion.blurSheet.value == 14)
    #expect(Motion.blurBackdrop.value == 18)
    #expect(Motion.entranceRise.value == 6)
    #expect(Motion.panelRise.value == 10)
    #expect(TuningContext.session.groups.contains("motion"))

    // Overrides left on the retired component-named keys are dropped.
    #expect(Motion.isRetiredKey("motion.morphOpen.duration"))
    #expect(Motion.isRetiredKey("motion.reducedFade"))
    #expect(!Motion.isRetiredKey("motion.springs.panelOpen.duration"))
    #expect(!Motion.isRetiredKey("motion.screenshotFlash.duration"))
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.set("motion.panelOpen.duration", to: .number(0.5))
    store.set("motion.screenshotFlash.duration", to: .number(0.5))
    Motion.register(in: store)
    #expect(store.overrides["motion.panelOpen.duration"] == nil)
    #expect(store.overrides["motion.screenshotFlash.duration"] == .number(0.5))
  }

  @Test @MainActor
  func everyRoleBecomesTheOneReduceMotionCrossFadeInEveryStack() throws {
    let fade = MotionCurve.easeInOut(duration: 0.20)
    for role in MotionRole.allCases {
      for phase in [MotionPhase.enter, .exit] {
        #expect(role.curve(phase, reduceMotion: true) == fade, "\(role) \(phase)")
        // SwiftUI: no delay, no velocity.
        #expect(role.animation(phase, reduceMotion: true, delay: 0.3) == .easeInOut(duration: 0.20))
        #expect(role.animation(phase, initialVelocity: 4, reduceMotion: true) == .easeInOut(duration: 0.20))
        #expect(role.staggered(index: 4, phase, reduceMotion: true) == .easeInOut(duration: 0.20))
        // UIKit.
        let timing = try #require(role.timingParameters(phase, reduceMotion: true, initialVelocity: CGVector(dx: 3, dy: 0)) as? UICubicTimingParameters)
        #expect(timing.animationCurve == .easeInOut)
        #expect(abs(role.propertyAnimator(phase, reduceMotion: true).duration - 0.20) < 1e-9)
        // Core Animation: an eased fade, never a spring, never linear.
        let animation = role.caFade(from: 0, to: 1, phase, reduceMotion: true)
        #expect(!(animation is CASpringAnimation))
        #expect(abs(animation.duration - 0.20) < 1e-9)
        #expect(Self.controlPoints(animation.timingFunction) == Self.controlPoints(CAMediaTimingFunction(name: .easeInEaseOut)))
        #expect(animation.keyPath == "opacity")
        // SpringSolver: critically damped over 0.20 s, no velocity.
        let solver = SpringSolver(role, phase, value: 0, velocity: 900, target: 1, reduceMotion: true)
        #expect(abs(solver.omega - 2 * .pi / 0.20) < 1e-6)
        #expect(solver.zeta == 1)
        #expect(solver.velocity == 0)
      }
    }
    // Poses keep only opacity; the helpers drop travel, scale, rotation and blur.
    #expect(MotionPose.microIn.reduced(true) == MotionPose(opacity: 0))
    #expect(MotionPose.roll(5).reduced(true) == MotionPose(opacity: 0))
    #expect(MotionPose.microIn.reduced(false) == MotionPose(opacity: 0, scale: 0.85, blur: 3))
    #expect(MotionPose.roll(-5) == MotionPose(opacity: 0, scale: 0.96, blur: 3, offset: CGSize(width: 0, height: -5)))
    #expect(MotionReduce.offset(12, reduceMotion: true) == 0 && MotionReduce.offset(12, reduceMotion: false) == 12)
    #expect(MotionReduce.scale(0.9, reduceMotion: true) == 1 && MotionReduce.scale(0.9, reduceMotion: false) == 0.9)
    #expect(MotionReduce.blur(3, reduceMotion: true) == 0)
    #expect(MotionReduce.rotation(.degrees(90), reduceMotion: true) == .zero)
  }

  @Test @MainActor
  func everyRoleDrivesSwiftUIUIKitCoreAnimationAndTheSolverWithTheSameNumbers() throws {
    for role in MotionRole.allCases {
      for phase in [MotionPhase.enter, .exit] {
        let curve = role.curve(phase)
        #expect(role.animation(phase, reduceMotion: false) == curve.animation)
        switch curve {
        case let .spring(duration, bounce):
          #expect(curve.animation == .spring(duration: duration, bounce: bounce))
          #expect(role.animation(phase, initialVelocity: 2, reduceMotion: false)
            == .interpolatingSpring(Spring(duration: duration, bounce: bounce), initialVelocity: 2))
          let timing = try #require(role.timingParameters(phase, reduceMotion: false) as? UISpringTimingParameters, "\(role)")
          #expect(timing.initialVelocity == .zero)
          let spring = try #require(role.caAnimation(keyPath: "position.x", from: 0, to: 10, phase, reduceMotion: false) as? CASpringAnimation)
          #expect(abs(spring.perceptualDuration - duration) < 1e-6, "\(role)")
          #expect(abs(Double(spring.bounce) - bounce) < 1e-6, "\(role)")
          #expect(spring.duration == spring.settlingDuration && spring.duration > 0)
          let solver = SpringSolver(role, phase, value: 0, target: 1)
          let expected = SpringSolver.parameters(duration: duration, bounce: bounce)
          #expect(abs(solver.omega - expected.omega) < 1e-6 && abs(solver.zeta - expected.zeta) < 1e-6)
        case let .easeOut(duration), let .easeInOut(duration):
          #expect(role.timingParameters(phase, reduceMotion: false) is UICubicTimingParameters)
          let animation = role.caAnimation(keyPath: "opacity", from: 0, to: 1, phase, reduceMotion: false)
          #expect(!(animation is CASpringAnimation))
          #expect(abs(animation.duration - duration) < 1e-9)
          #expect(Self.controlPoints(animation.timingFunction) == Self.controlPoints(curve.mediaTimingFunction))
          #expect(animation.timingFunction != nil, "never Core Animation's linear default")
        }
      }
    }
    // Release is critically damped at ω.
    let release = SpringSolver(.release, value: 0, velocity: 300, target: 100)
    #expect(abs(release.omega - 28.5) < 1e-6)
    #expect(release.zeta == 1)
    #expect(release.velocity == 300)
    // Delays and staggers carry through when motion is on.
    #expect(Motion.layout.animation(reduceMotion: false, delay: 0.05) == Animation.spring(duration: 0.34, bounce: 0).delay(0.05))
    #expect(Motion.microIn.staggered(index: 2, reduceMotion: false) == Animation.spring(duration: 0.26, bounce: 0.15).delay(0.04))
  }

  @Test
  func solverRetargetsOntoARoleKeepingPositionAndVelocity() {
    var solver = SpringSolver(.panelOpen, value: 0, target: 100)
    for _ in 0..<8 { solver.step(dt: 1.0 / 120.0, snapWhenSettled: false) }
    let position = solver.value
    let velocity = solver.velocity
    solver.retarget(to: 0, role: .panelClose)
    #expect(solver.value == position && solver.velocity == velocity)
    let close = SpringSolver.parameters(duration: 0.30, bounce: 0)
    #expect(abs(solver.omega - close.omega) < 1e-6 && solver.zeta == close.zeta)
    solver.retarget(to: 50, role: .release, preservingVelocity: -400)
    #expect(solver.velocity == -400 && abs(solver.omega - 28.5) < 1e-6)
    solver.retarget(to: 0, role: .release, reduceMotion: true)
    #expect(solver.velocity == 0, "Reduce Motion settles without the throw")
  }

  @Test
  func releaseCommitsOnOneFlickRuleWithAReverseFlickVeto() {
    #expect(MotionRelease.shouldCommit(progress: 0.6, velocity: 0))
    #expect(!MotionRelease.shouldCommit(progress: 0.4, velocity: 0))
    #expect(MotionRelease.shouldCommit(progress: 0.5, velocity: 0), "halfway commits")
    #expect(MotionRelease.shouldCommit(progress: 0.1, velocity: 250), "a flick commits from anywhere")
    #expect(!MotionRelease.shouldCommit(progress: 0.1, velocity: 249))
    #expect(!MotionRelease.shouldCommit(progress: 0.9, velocity: -250), "a flick back vetoes however far it got")
    #expect(MotionRelease.shouldCommit(progress: 0.9, velocity: -200))
    #expect(MotionRelease.shouldCommit(translation: 160, velocity: 0, distance: 300))
    #expect(!MotionRelease.shouldCommit(translation: 10, velocity: 0, distance: 0))
    #expect(MotionRelease.relativeVelocity(600, from: 100, to: 400) == 2)
    #expect(MotionRelease.relativeVelocity(600, from: 400, to: 400) == 0, "no distance left, no velocity")
  }

  @Test
  func rubberBandHasAnExactInverseAndAContinuousSlope() {
    let band = MotionRubberBand(dimension: 320)
    for excess in stride(from: -900.0, through: 900.0, by: 37.5) {
      let stretch = band.stretch(CGFloat(excess))
      #expect(abs(stretch) < 320, "never past its dimension")
      #expect(abs(band.excess(forStretch: stretch) - CGFloat(excess)) < 1e-6, "inverse at \(excess)")
      // Slope matches the numeric derivative.
      let h: CGFloat = 1e-3
      let numeric = (band.stretch(CGFloat(excess) + h) - band.stretch(CGFloat(excess) - h)) / (2 * h)
      if abs(excess) > 1 { #expect(abs(numeric - band.slope(at: CGFloat(excess))) < 1e-4) }
    }
    #expect(band.stretch(0) == 0)
    #expect(abs(band.slope(at: 0) - 0.55) < 1e-9, "follows at the coefficient right past the end")
    // Banding a dragged value and unbanding the drawn one round-trips, so a
    // catch mid-return picks the surface up where it's drawn.
    let bounds: ClosedRange<CGFloat> = 0...240
    for raw in stride(from: -400.0, through: 640.0, by: 20) {
      let drawn = band.band(CGFloat(raw), in: bounds)
      #expect(abs(band.unband(drawn, in: bounds) - CGFloat(raw)) < 1e-6)
    }
    // Continuous at the ends.
    #expect(abs(band.band(-1e-6, in: bounds) - 0) < 1e-5)
    #expect(abs(band.band(240 + 1e-6, in: bounds) - 240) < 1e-5)
  }

  @Test
  func flightWidthLeadsHeightAndLandsExactly() {
    let from = CGRect(x: 20, y: 30, width: 56, height: 56)
    let to = CGRect(x: 200, y: 10, width: 144, height: 88)
    #expect(MotionFlightGeometry.rect(from: from, to: to, progress: 0) == from)
    let landed = MotionFlightGeometry.rect(from: from, to: to, progress: 1)
    #expect(abs(landed.minX - to.minX) < 1e-9 && abs(landed.width - to.width) < 1e-9 && abs(landed.height - to.height) < 1e-9)
    let mid = MotionFlightGeometry.rect(from: from, to: to, progress: 0.3, lead: 1.65)
    let widthProgress = (mid.width - from.width) / (to.width - from.width)
    let heightProgress = (mid.height - from.height) / (to.height - from.height)
    #expect(widthProgress > heightProgress + 0.05, "width leads")
    #expect(abs(heightProgress - 0.3) < 1e-9)
    #expect(abs(mid.midX - (from.midX + (to.midX - from.midX) * 0.3)) < 1e-9, "the centre travels on the spring")
    var previous: CGFloat = -1
    for step in 0...100 {
      let p = CGFloat(step) / 100
      let lead = MotionFlightGeometry.leading(p, by: 1.65)
      #expect(lead >= previous && lead >= p - 1e-9)
      previous = lead
    }
    #expect(MotionFlightGeometry.leading(0.5, by: 1) == 0.5, "no lead is linear")
  }

  @Test @MainActor
  func ambientLoopsLockToOneClock() throws {
    let period = Motion.breathPeriod.defaultValue
    #expect(AmbientClock.breath(at: 0) == 0)
    #expect(abs(AmbientClock.breath(at: period / 2) - 1) < 1e-9)
    #expect(abs(AmbientClock.breath(at: 1000 * period + 0.3) - AmbientClock.breath(at: 0.3)) < 1e-6, "same phase every period")
    #expect(abs(AmbientClock.sweep(at: Motion.sweepPeriod.defaultValue * 2.25) - 0.25) < 1e-6)
    #expect(abs(AmbientClock.sweep(at: 0.4, fraction: 0.5) - 0.5) < 1e-6)
    #expect(AmbientClock.phase(at: -0.25, period: 1) == 0.75)
    #expect(AmbientClock.Sample.settled == AmbientClock.Sample(breath: 0.5, sweep: 0, isSettled: true))
    #expect(AmbientRate.foreground.minimumInterval == 1.0 / 60.0)
    #expect(AmbientRate.background.minimumInterval == 1.0 / 30.0)

    // Render-server loops land at the same phase the clock reports.
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
    let view = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 10))
    window.addSubview(view)
    window.isHidden = false
    defer { window.isHidden = true }
    let breath = RenderServerLoop.breath(layer: view.layer, key: "breath", keyPath: "opacity", rest: 1, trough: 0.4)
    let sweep = RenderServerLoop.sweep(layer: view.layer, key: "sweep", keyPath: "transform.translation.x", from: 0, to: 100)
    breath.isEnabled = true
    sweep.isEnabled = true
    breath.windowChanged(window)
    sweep.windowChanged(window)
    let breathing = try #require(view.layer.animation(forKey: "breath") as? CABasicAnimation)
    #expect(abs(breathing.duration - period / 2) < 1e-9 && breathing.autoreverses)
    #expect(breathing.timingFunction != nil)
    let now = view.layer.convertTime(CACurrentMediaTime(), from: nil)
    let breathOffset = breathing.timeOffset / period
    #expect(abs(breathOffset - AmbientClock.phase(at: now, period: period)) < 0.02 || abs(breathOffset - AmbientClock.phase(at: now, period: period)) > 0.98)
    let sweeping = try #require(view.layer.animation(forKey: "sweep") as? CABasicAnimation)
    #expect(abs(sweeping.duration - Motion.sweepPeriod.defaultValue) < 1e-9)
    #expect(!sweeping.autoreverses)
    breath.isEnabled = false
    #expect(view.layer.animation(forKey: "breath") == nil, "settled under Reduce Motion")
    sweep.isEnabled = false
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func uiKitPresenceGateCompletesOnlyTheLatestTransition() async {
    let gate = UIKitPresenceGate()
    let view = UIView()
    var completed: [Bool] = []
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      gate.transition(to: true, role: .microIn, reduceMotion: false) {
        view.alpha = 1
      } completion: { open in
        completed.append(open)
      }
      gate.transition(to: false, role: .microIn, reduceMotion: false) {
        view.alpha = 0
      } completion: { open in
        completed.append(open)
        continuation.resume()
      }
    }
    #expect(completed == [false], "a show caught by a hide never reports")
    #expect(!gate.isOpen && gate.generation == 2)
  }

  private static func controlPoints(_ function: CAMediaTimingFunction?) -> [Float] {
    guard let function else { return [] }
    var points: [Float] = []
    for index in 0..<4 {
      var point: [Float] = [0, 0]
      function.getControlPoint(at: index, values: &point)
      points += point
    }
    return points
  }

  @Test
  func springSolverIsFrameRateInvariant() {
    for bounce in [0.0, 0.18, -0.15] {
      let duration = 0.42
      var solver60 = SpringSolver(value: 0, velocity: 0, target: 240, duration: duration, bounce: bounce)
      var solver120 = SpringSolver(value: 0, velocity: 0, target: 240, duration: duration, bounce: bounce)

      for _ in 0..<18 {
        solver60.step(dt: 1.0 / 60.0, snapWhenSettled: false)
        solver120.step(dt: 1.0 / 120.0, snapWhenSettled: false)
        solver120.step(dt: 1.0 / 120.0, snapWhenSettled: false)

        #expect(abs(solver60.value - solver120.value) < 1e-4)
        #expect(abs(solver60.velocity - solver120.velocity) < 1e-3)
      }
    }
  }

  @Test
  func springSolverRetargetPreservesPositionAndVelocityOnMidFlightReversal() {
    var solver = SpringSolver(Motion.panelOpenSpring, value: 0, target: 100)
    for _ in 0..<8 {
      solver.step(dt: 1.0 / 120.0, snapWhenSettled: false)
    }
    let posBeforeReverse = solver.value
    let velBeforeReverse = solver.velocity
    #expect(posBeforeReverse > 10 && posBeforeReverse < 90)
    #expect(velBeforeReverse > 100)

    solver.retarget(to: 0, spring: Motion.panelCloseSpring)
    #expect(solver.value == posBeforeReverse)
    #expect(solver.velocity == velBeforeReverse)

    // First 120 Hz step after reversing must continue smoothly with positive inertial momentum
    // before decelerating back toward 0, rather than snapping velocity to 0.
    let firstAfter = solver.step(dt: 1.0 / 120.0, snapWhenSettled: false)
    #expect(firstAfter.value > posBeforeReverse)
    #expect(firstAfter.velocity > 0 && firstAfter.velocity < velBeforeReverse)
  }

  @Test
  func presenceGateAndMotionBlurRevealRespectGenerationAndBounds() {
    var gate = PresenceGate(isOpen: false)
    #expect(!gate.isMounted && !gate.isPresented)

    // Requesting open while unmounted mounts first and returns nil so onAppear starts the animation.
    #expect(gate.request(true) == nil)
    #expect(gate.isMounted && !gate.isPresented)

    // Cancelling before onAppear ever started an intro unmounts immediately.
    #expect(gate.request(false) == nil)
    #expect(!gate.isMounted && !gate.isPresented)

    // Mount and start intro (gen 1).
    #expect(gate.request(true) == nil)
    let openGen = gate.beginAnimation(to: true)
    #expect(openGen == 1)
    #expect(gate.isMounted && gate.isPresented)

    // Start closing (gen 2); repeated request(false) during outro must be idempotent
    // and keep the view mounted until complete(generation: 2) runs.
    let closeGen = gate.request(false)
    #expect(closeGen == 2)
    #expect(gate.isMounted && !gate.isPresented)
    #expect(gate.request(false) == nil)
    #expect(gate.isMounted && !gate.isPresented && gate.generation == 2)

    // Reopen (gen 3) before gen 2 completes.
    let reopenGen = gate.request(true)
    #expect(reopenGen == 3)

    // Stale close completion must not unmount the reopened surface.
    #expect(gate.complete(generation: 2) == false)
    #expect(gate.isMounted && gate.isPresented)

    // Final close completion unmounts cleanly.
    let finalCloseGen = gate.request(false)
    #expect(finalCloseGen == 4)
    #expect(gate.request(false) == nil)
    #expect(gate.isMounted)
    #expect(gate.complete(generation: 4) == true)
    #expect(!gate.isMounted && !gate.isPresented)

    // MotionBlurReveal gates blur to 0 at >= 0.98 (resting open) and under Reduce Motion,
    // while keeping blur through 0 so the filter group never tears down mid-collapse.
    #expect(MotionBlurReveal.blurRadius(progress: 0, maxBlur: 14, reduceMotion: false) == 14)
    #expect(abs(MotionBlurReveal.blurRadius(progress: 0.01, maxBlur: 14, reduceMotion: false) - 13.86) < 1e-5)
    #expect(MotionBlurReveal.blurRadius(progress: 0.99, maxBlur: 14, reduceMotion: false) == 0)
    #expect(MotionBlurReveal.blurRadius(progress: 1, maxBlur: 14, reduceMotion: false) == 0)
    #expect(abs(MotionBlurReveal.blurRadius(progress: 0.5, maxBlur: 14, reduceMotion: false) - 7) < 1e-5)
    #expect(MotionBlurReveal.blurRadius(progress: 0.5, maxBlur: 14, reduceMotion: true) == 0)
  }

  @Test @MainActor
  func composerKeyboardPoseExpandsWithTheKeyboardOrWhatHoldsItOpen() {
    let resting = ComposerKeyboardPose()
    #expect(resting.expansion(keyboard: 0) == 0)
    #expect(resting.expansion(keyboard: 0.4) == 0.4)
    // A draft holding the row open while the keys leave keeps it open.
    #expect(ComposerKeyboardPose(pinned: 1).expansion(keyboard: 0.3) == 1)
    #expect(ComposerKeyboardPose(pinned: 0.6).expansion(keyboard: 0.2) == 0.6)
    // Reduce Motion switches with the layout, never part-way with the keys.
    let reduced = ComposerKeyboardPose(expanded: true, layoutExpanded: false, pinned: 1, reducedMotion: true)
    #expect(reduced.expansion(keyboard: 0.5) == 0)
    #expect(ComposerKeyboardPose(layoutExpanded: true, reducedMotion: true).expansion(keyboard: 0) == 1)
  }

  @Test @MainActor
  func motionDisplayLinkTicksAtProMotionRangeAndStopsOnRequest() async {
    #expect(MotionDisplayLink.proMotionRange.minimum == 80)
    #expect(MotionDisplayLink.proMotionRange.maximum == 120)
    #expect(MotionDisplayLink.proMotionRange.preferred == 120)
    var ticks: [MotionDisplayLink.Tick] = []
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      var link: MotionDisplayLink?
      link = MotionDisplayLink(surface: "test-motion-link") { tick in
        ticks.append(tick)
        if ticks.count >= 4 {
          continuation.resume()
          _ = link
          return .stop
        }
        return .continue
      }
      link?.start()
      #expect(link?.isRunning == true)
    }
    #expect(ticks.count == 4)
    #expect(ticks.allSatisfy { $0.dt > 0 && $0.rawFrameDuration >= 1.0 / 240.0 })
  }

  @Test
  func emptyStateMotionBreathesContinuouslyAndRevealsWithoutJumping() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    EmptyStateTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    #expect(keys.contains("transcript.empty.breathMinOpacity"))
    #expect(keys.contains("transcript.empty.breathMinScale"))
    // Its timing is the roles': the breath on `Motion.breathPeriod`, the reveal on `Motion.layout`.
    #expect(!keys.contains("transcript.empty.breathPeriod"))
    #expect(!keys.contains("transcript.empty.reveal.duration"))

    var motion = EmptyStateMotion(isLoading: true, showsEmptyState: false, reduceMotion: false, now: 100)
    #expect(!motion.isSettled(at: 100))
    let startSample = motion.sample(at: 100)
    #expect(abs(startSample.glyphOpacity - 1.0) < 1e-6)
    #expect(abs(startSample.glyphScale - 1.0) < 1e-6)
    #expect(startSample.titleProgress == 0)
    #expect(startSample.subtitleProgress == 0)

    let halfPeriod = Motion.breathPeriod.defaultValue / 2
    let troughSample = motion.sample(at: 100 + halfPeriod)
    #expect(abs(troughSample.glyphOpacity - EmptyStateTunables.breathMinOpacity.defaultValue) < 1e-4)
    #expect(abs(troughSample.glyphScale - EmptyStateTunables.breathMinScale.defaultValue) < 1e-4)
    #expect(troughSample.titleProgress == 0)
    #expect(troughSample.subtitleProgress == 0)

    // Settle mid-breath: glyph opacity and scale must remain continuous at the instant of retargeting.
    let settleTime = 100 + halfPeriod * 0.65
    let beforeSettle = motion.sample(at: settleTime)
    motion.retarget(isLoading: false, showsEmptyState: true, reduceMotion: false, at: settleTime)
    let atSettle = motion.sample(at: settleTime)
    #expect(abs(atSettle.glyphOpacity - beforeSettle.glyphOpacity) < 1e-6)
    #expect(abs(atSettle.glyphScale - beforeSettle.glyphScale) < 1e-6)
    #expect(atSettle.titleProgress == 0)

    let midReveal = motion.sample(at: settleTime + 0.16)
    #expect(midReveal.titleProgress > 0.2 && midReveal.titleProgress < 0.99)
    #expect(midReveal.subtitleProgress > 0.1 && midReveal.subtitleProgress < midReveal.titleProgress)

    let settled = motion.sample(at: settleTime + 1.0)
    #expect(abs(settled.glyphOpacity - 1.0) < 1e-3)
    #expect(abs(settled.glyphScale - 1.0) < 1e-3)
    #expect(abs(settled.titleProgress - 1.0) < 1e-3)
    #expect(abs(settled.subtitleProgress - 1.0) < 1e-3)
    #expect(motion.isSettled(at: settleTime + 1.0))

    // Reduce Motion: steady dim while loading (no breathing or scale pulse), then fades to 1.
    var reduced = EmptyStateMotion(isLoading: true, showsEmptyState: false, reduceMotion: true, now: 200)
    #expect(reduced.isSettled(at: 200))
    let reducedLoading = reduced.sample(at: 200 + halfPeriod)
    #expect(abs(reducedLoading.glyphOpacity - EmptyStateTunables.reducedLoadingOpacity.defaultValue) < 1e-6)
    #expect(reducedLoading.glyphScale == 1.0)
    reduced.retarget(isLoading: false, showsEmptyState: true, reduceMotion: true, at: 201)
    #expect(abs(reduced.sample(at: 201).glyphOpacity - EmptyStateTunables.reducedLoadingOpacity.defaultValue) < 1e-6)
    #expect(reduced.sample(at: 201).glyphScale == 1.0)
    #expect(reduced.isSettled(at: 201.6))
    #expect(abs(reduced.sample(at: 201.6).glyphOpacity - 1.0) < 1e-3)
    #expect(abs(reduced.sample(at: 201.6).titleProgress - 1.0) < 1e-3)
  }

  @Test
  func drawerShortcutSlotCollapsesMonotonicallyAndPreservesVelocityOnMidExitReversal() {
    var slot = DrawerShortcutSlot(isOpen: true)
    #expect(slot.isMounted)
    #expect(slot.wantsOpen)
    #expect(slot.progress == 1)
    #expect(slot.isSettled)

    // Exit: stays mounted while collapsing monotonically from 1 -> 0, then unmounts on settle.
    slot.retarget(to: false, reducedMotion: false)
    #expect(slot.isMounted)
    #expect(!slot.wantsOpen)
    #expect(!slot.isSettled)

    let dt: CGFloat = 1.0 / 120.0
    var previous = slot.progress
    var steps = 0
    while !slot.isSettled, steps < 240 {
      _ = slot.step(dt: dt)
      #expect(slot.progress <= previous + 1e-6, "progress must decrease monotonically on exit")
      if !slot.isSettled {
        #expect(slot.isMounted, "row stays mounted until the exit spring settles")
      }
      previous = slot.progress
      steps += 1
    }
    #expect(slot.isSettled)
    #expect(!slot.isMounted)
    #expect(slot.progress == 0)
    #expect(steps > 10)

    // Re-enter from unmounted (0 -> 1): mounts immediately and expands monotonically to 1.
    slot.retarget(to: true, reducedMotion: false)
    #expect(slot.isMounted)
    #expect(slot.wantsOpen)
    #expect(!slot.isSettled)
    var enterPrevious = slot.progress
    var enterSteps = 0
    while !slot.isSettled, enterSteps < 240 {
      _ = slot.step(dt: dt)
      #expect(slot.progress >= enterPrevious - 1e-6, "progress must increase monotonically on enter")
      enterPrevious = slot.progress
      enterSteps += 1
    }
    #expect(slot.isSettled)
    #expect(slot.isMounted)
    #expect(slot.progress == 1)

    // Mid-exit reversal (1 -> 0 -> 1): preserves position and negative velocity, then recovers to 1.
    slot.retarget(to: false, reducedMotion: false)
    for _ in 0..<12 { _ = slot.step(dt: dt) }
    let midProgress = slot.progress
    let midVelocity = slot.solver.velocity
    #expect(midProgress > 0.1 && midProgress < 0.9)
    #expect(midVelocity < 0)

    slot.retarget(to: true, reducedMotion: false)
    #expect(slot.isMounted)
    #expect(slot.wantsOpen)
    #expect(abs(slot.progress - midProgress) < 1e-6)
    #expect(abs(slot.solver.velocity - midVelocity) < 1e-6)

    var recoverySteps = 0
    while !slot.isSettled, recoverySteps < 240 {
      _ = slot.step(dt: dt)
      recoverySteps += 1
    }
    #expect(slot.isSettled)
    #expect(slot.isMounted)
    #expect(slot.progress == 1)
  }

  @Test @MainActor
  func drawerShortcutMotionDisplayLinkStopsOnDrawerCloseCatchUpOpenAndBackground() {
    let motion = DrawerShortcutMotion()
    defer { motion.drawerDidHide() }

    let base = DrawerShortcutInputs(
      showsCatchUp: true,
      catchUpCount: 2,
      canMarkAllRead: true,
      showsWhatsNew: true,
      searchIsEmpty: true,
      serverID: "srv_1",
      isSettingsShown: false,
      isDrawerVisible: true,
      reducedMotion: false
    )
    motion.sync(base)
    #expect(!motion.isRunning)
    #expect(motion.catchUp.isMounted)

    // 1. Drawer close stops the display link.
    var closing = base
    closing.showsCatchUp = false
    closing.catchUpCount = 0
    motion.sync(closing)
    #expect(motion.isRunning)
    motion.drawerDidHide()
    #expect(!motion.isRunning)
    #expect(!motion.catchUp.isMounted)

    // 2. Catch Up opening (isDrawerVisible becomes false) stops the display link.
    motion.sync(base)
    motion.sync(closing)
    #expect(motion.isRunning)
    var catchUpOpen = closing
    catchUpOpen.isDrawerVisible = false
    motion.sync(catchUpOpen)
    motion.drawerDidHide()
    #expect(!motion.isRunning)

    // 3. Entering background (isDrawerVisible becomes false) stops the display link.
    motion.sync(base)
    motion.sync(closing)
    #expect(motion.isRunning)
    var backgrounded = closing
    backgrounded.isDrawerVisible = false
    motion.sync(backgrounded)
    motion.drawerDidHide()
    #expect(!motion.isRunning)
  }

  @Test @MainActor
  func drawerCatchUpFinishPlaysOncePerFinishThroughSearchHidingAndUnread() throws {
    let motion = DrawerShortcutMotion()
    defer { motion.drawerDidHide() }

    let finished = DrawerShortcutInputs(
      showsCatchUp: true,
      catchUpCount: 0,
      catchUpFinish: 1,
      canMarkAllRead: false,
      showsWhatsNew: false,
      searchIsEmpty: true,
      serverID: "srv_1",
      isSettingsShown: false,
      isDrawerVisible: true,
      reducedMotion: false
    )
    var hidden = finished
    hidden.isDrawerVisible = false
    motion.sync(hidden)
    #expect(motion.finishStart == nil, "waits for the drawer")
    motion.sync(finished)
    let start = try #require(motion.finishStart)
    #expect(motion.catchUp.isMounted)

    // Search folds the row away and brings it back: same clock.
    var searching = finished
    searching.searchIsEmpty = false
    motion.sync(searching)
    #expect(!motion.catchUp.isMounted)
    motion.sync(finished)
    #expect(motion.finishStart == start)

    // The drawer hides and shows again: same clock.
    motion.sync(hidden)
    motion.drawerDidHide()
    motion.sync(finished)
    #expect(motion.finishStart == start)

    // Unread puts the count back; clearing it never replays this finish.
    var unread = finished
    unread.catchUpFinish = nil
    unread.catchUpCount = 1
    motion.sync(unread)
    #expect(motion.finishStart == nil)
    motion.sync(finished)
    #expect(motion.finishStart == nil, "a finish already played never starts again")

    // The next real finish plays.
    var next = finished
    next.catchUpFinish = 2
    motion.sync(next)
    #expect(motion.finishStart != nil)
  }

  @Test @MainActor
  func drawerShortcutCloseDelaySurvivesUnrelatedInputChangeAndUnmountsCleanly() {
    let motion = DrawerShortcutMotion()
    defer { motion.drawerDidHide() }

    let inWhatsNew = DrawerShortcutInputs(
      showsCatchUp: true,
      catchUpCount: 2,
      canMarkAllRead: true,
      showsWhatsNew: true,
      searchIsEmpty: true,
      serverID: "srv_1",
      isSettingsShown: true,
      isDrawerVisible: true,
      reducedMotion: false
    )
    motion.sync(inWhatsNew)
    #expect(motion.whatsNew.isMounted)

    // Returning from What's New starts the close delay.
    var returned = inWhatsNew
    returned.isSettingsShown = false
    returned.showsWhatsNew = false
    motion.sync(returned)
    let initialDelay = DrawerTunables.shortcutCloseDelay.value
    #expect(abs(motion.whatsNew.delayRemaining - initialDelay) < 1e-5)

    // Step partway through the delay, then send an unrelated input change.
    _ = motion.whatsNew.step(dt: 0.05)
    let remainingBefore = motion.whatsNew.delayRemaining
    #expect(abs(remainingBefore - (initialDelay - 0.05)) < 1e-5)
    #expect(motion.whatsNew.progress == 1)

    var unrelated = returned
    unrelated.catchUpCount = 3
    motion.sync(unrelated)
    #expect(abs(motion.whatsNew.delayRemaining - remainingBefore) < 1e-5, "unrelated input must not reset the close delay")

    // Even if generation is nil on a closing slot, settling still unmounts it.
    motion.whatsNew.generation = nil
    var steps = 0
    while !motion.whatsNew.isSettled, steps < 240 {
      _ = motion.whatsNew.step(dt: 1.0 / 120.0)
      steps += 1
    }
    #expect(motion.whatsNew.isSettled)
    #expect(!motion.whatsNew.isMounted)
    #expect(motion.whatsNew.progress == 0)
  }

  @Test @MainActor
  func returnToDrawerDoesNotMoveLongReturnSession() throws {
    final class HostedTranscriptProbeView: UIView {
      let scrollView = UIScrollView()
      var configuredHeight: CGFloat = 200
      var configuredOffsetY: CGFloat = -52
      private var lastConfiguredHeight: CGFloat = 0

      override init(frame: CGRect) {
        super.init(frame: frame)
        scrollView.accessibilityIdentifier = "transcript-list"
        scrollView.contentInsetAdjustmentBehavior = .always
        scrollView.contentInset = UIEdgeInsets(top: 52, left: 0, bottom: 80, right: 0)
        addSubview(scrollView)
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        if lastConfiguredHeight != configuredHeight {
          lastConfiguredHeight = configuredHeight
          scrollView.contentSize = CGSize(width: bounds.width, height: configuredHeight)
          scrollView.contentOffset = CGPoint(x: 0, y: configuredOffsetY)
        }
      }
    }

    struct TranscriptProbeRepresentable: UIViewRepresentable {
      let probe: HostedTranscriptProbeView
      let contentHeight: CGFloat
      let offsetY: CGFloat

      func makeUIView(context: Context) -> HostedTranscriptProbeView {
        probe.configuredHeight = contentHeight
        probe.configuredOffsetY = offsetY
        return probe
      }

      func updateUIView(_ uiView: HostedTranscriptProbeView, context: Context) {
        if uiView.configuredHeight != contentHeight {
          uiView.configuredHeight = contentHeight
          uiView.configuredOffsetY = offsetY
          uiView.setNeedsLayout()
        }
      }
    }

    let probe = HostedTranscriptProbeView()
    let controller = SessionDrawerViewController(
      content: TranscriptProbeRepresentable(probe: probe, contentHeight: 200, offsetY: -52),
      drawer: Color.black,
      chrome: Color.gray,
      preview: { _ in Color.white },
      width: 330,
      reducedMotion: false,
      isPresented: false
    )
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer {
      controller.finishModeTransition()
      window.rootViewController = nil
      window.isHidden = true
    }

    let stage = CatchUpStage(
      queue: ["ses_short", "ses_2"],
      undoDirection: nil,
      onDismiss: { _ in },
      onUndo: {},
      onExit: {}
    )
    controller.updateCatchUp(stage, animated: false)
    controller.view.layoutIfNeeded()
    probe.layoutIfNeeded()
    #expect(abs(probe.scrollView.contentOffset.y - (-probe.scrollView.adjustedContentInset.top)) < 1)

    // Returning to the drawer switches contentHost to a long session scrolled to the bottom (1480).
    let longBottomOffset: CGFloat = 1480
    controller.update(
      content: TranscriptProbeRepresentable(probe: probe, contentHeight: 2600, offsetY: longBottomOffset),
      drawer: Color.black,
      chrome: Color.gray,
      isCatchingUp: false,
      preview: { _ in Color.white },
      width: 330,
      reducedMotion: false
    )
    controller.updateCatchUp(nil, returnsToDrawer: true, animated: true)
    #expect(abs(probe.scrollView.contentOffset.y - longBottomOffset) < 1, "returnToDrawer must not yank a long return session to the top")
    controller.finishModeTransition()

    // Also verify a short top-resting transcript restores cleanly under !animated (Reduce Motion).
    controller.update(
      content: TranscriptProbeRepresentable(probe: probe, contentHeight: 180, offsetY: -52),
      drawer: Color.black,
      chrome: Color.gray,
      isCatchingUp: true,
      preview: { _ in Color.white },
      width: 330,
      reducedMotion: true
    )
    controller.updateCatchUp(stage, animated: false)
    controller.view.layoutIfNeeded()
    probe.layoutIfNeeded()
    probe.scrollView.contentOffset.y = -probe.scrollView.adjustedContentInset.top

    controller.update(
      content: TranscriptProbeRepresentable(probe: probe, contentHeight: 180, offsetY: -52),
      drawer: Color.black,
      chrome: Color.gray,
      isCatchingUp: false,
      preview: { _ in Color.white },
      width: 330,
      reducedMotion: true
    )
    controller.updateCatchUp(nil, returnsToDrawer: false, animated: false)
    #expect(abs(probe.scrollView.contentOffset.y - (-probe.scrollView.adjustedContentInset.top)) < 1, "Reduce Motion exit restores short top-resting transcript offset")
  }
}
