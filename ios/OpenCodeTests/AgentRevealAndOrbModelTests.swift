import Foundation
import Testing
@testable import OpenCode

struct AgentRevealAndOrbModelTests {
  @MainActor @Test func revisitingAnOrbKeepsItsSimulationAndBoundsRetention() {
    let cache = AgentActivityGlyphModels()
    let first = cache.model(for: "server|session|summary")
    _ = first.advance(to: 10, source: .running, lab: nil, reduceMotion: false)
    _ = cache.model(for: "server|other|summary")
    #expect(cache.model(for: "server|session|summary") === first)
    #expect(cache.model(for: "other-server|session|summary") !== first)
    for index in 0..<65 { _ = cache.model(for: "session-\(index)") }
    #expect(cache.model(for: "server|session|summary") !== first)
  }
  // MARK: Inner glow

  @Test func onlyAgentsMessagesReveal() {
    func message(_ text: String, source: OpenCodePromptSource? = nil) -> TranscriptUserMessage {
      TranscriptUserMessage(id: "msg", text: text, images: [], files: [], pending: nil, source: source)
    }
    let voice = VoiceHandoff.format(instruction: "check the build", transcriptDelta: ["user: check the build"])
    #expect(message(voice).isFromAgent)
    #expect(message("Rerun the tests", source: .session(id: "ses_other")).isFromAgent)
    #expect(message("Audit the spacing", source: .parentAgent).isFromAgent)
    #expect(!message("Typed or dictated on this phone").isFromAgent)

    let entry = TranscriptEntry.userGroup(
      id: "msg_forwarded", items: [.userText(id: "msg_forwarded", text: "Rerun the tests", source: .session(id: "ses_other"))], startsTurn: true
    )
    #expect(TranscriptUserMessage(entry: entry)?.isFromAgent == true)
  }

  @Test func revealRisesDecaysAndEndsOnThePlainBubble() {
    let peak = AgentMessageReveal.frame(at: AgentMessageReveal.rise)
    #expect(peak.light > 0.99)
    #expect(AgentMessageReveal.frame(at: 0).body == 0)
    #expect(AgentMessageReveal.frame(at: 0.4).light < 0.5)
    #expect(abs(AgentMessageReveal.duration - 1.39) < 0.02)
    #expect(AgentMessageReveal.frame(at: AgentMessageReveal.duration) == .rest)
    // The light eases to exactly nothing before the reveal ends.
    #expect(AgentMessageReveal.frame(at: AgentMessageReveal.duration - 0.001).light < 0.001)
  }

  @Test func reduceMotionRevealOnlyFades() {
    for t in stride(from: 0.0, to: AgentMessageReveal.duration, by: 0.05) {
      let frame = AgentMessageReveal.frame(at: t, reduceMotion: true)
      #expect(frame.light == 0)
      #expect(frame.body == AgentMessageReveal.frame(at: t).body)
    }
  }

  @MainActor @Test func arrivalsAreRecordedOnce() {
    let reveal = TranscriptAgentMessageReveal()
    #expect(reveal.arrive("msg", at: 10))
    #expect(!reveal.arrive("msg", at: 20))
    #expect(reveal.arrival(of: "msg") == 10)
    #expect(reveal.arrival(of: "other") == nil)
  }

  // MARK: Status orb

  @Test func finalStatesSettleAndStop() {
    for activity in [AgentActivity.done, .failed] {
      let gyro = ActivityGyro(.thinking)
      gyro.set(activity)
      for _ in 0..<900 where !gyro.isResting { advance(gyro, 1 / 60) }
      #expect(gyro.isResting, "\(activity) flashes, cools and comes to rest")
    }
  }

  /// One frame as the glyph draws it.
  @discardableResult
  private func advance(_ gyro: ActivityGyro, _ dt: Double) -> GyroField {
    gyro.step(dt)
    return gyro.render(GyroCell.seven, dt: dt)
  }

  private func frames(_ gyro: ActivityGyro, seconds: Double) -> [GyroField] {
    (0..<Int((seconds * 60).rounded())).map { _ in advance(gyro, 1 / 60) }
  }

  private func cell(row: Int, column: Int) -> Int {
    GyroCell.seven.firstIndex { $0.row == row && $0.column == column }!
  }

  @Test func startingUpLeavesAnAfterglowThatOutlivesTheHandoff() {
    let gyro = ActivityGyro(.idle)
    gyro.set(.startup)
    frames(gyro, seconds: 1.2)
    #expect(gyro.phosphor.decay == 0.35)
    #expect(gyro.phosphor.amount(of: .condense) > 0.99)

    // Somewhere a dot is still glowing above what the field asks for: the phosphor lags behind.
    let field = gyro.fill(GyroCell.seven)
    let lit = gyro.render(GyroCell.seven, dt: 0)
    #expect(zip(lit.dots, field.dots).contains { $0.light > $1.light + 0.02 })

    gyro.set(.thinking)
    frames(gyro, seconds: 0.1)
    #expect(gyro.phosphor.decay > 0.25, "The afterglow carries into Thinking")
    #expect(gyro.phosphor.amount(of: .condense) > 0.3, "The sparkles fade rather than vanish")
    frames(gyro, seconds: 3)
    #expect(gyro.phosphor.decay == 0, "Thinking has no afterglow of its own")
    #expect(gyro.phosphor.amount(of: .condense) == 0)
  }

  @Test func startingUpCondensesOntoThinkingsBand() {
    let gyro = ActivityGyro(.idle)
    gyro.set(.startup)
    frames(gyro, seconds: 0.1)
    #expect(gyro.strokes[0][.k].value < 0.1, "Starting Up opens on sparkles, not the band")
    frames(gyro, seconds: 1.2)
    #expect(gyro.strokes[0][.k].value > 0.85, "The band has condensed")
    // Already turning at Thinking's speed, so Thinking takes over in motion.
    #expect(abs(gyro.strokes[0][.theta].vel - Gyro.TAU / 1.8) < 0.05)
  }

  @Test func doneSweepsItsFlashRoundTheRingThenCools() {
    let gyro = ActivityGyro(.streaming)
    gyro.set(.done)
    let top = cell(row: 0, column: 3), bottom = cell(row: 6, column: 3)
    frames(gyro, seconds: 0.18)
    #expect(gyro.phosphor.heat.allSatisfy { $0 == 0 }, "Nothing flashes before the dots land")
    frames(gyro, seconds: 0.1)
    #expect(gyro.phosphor.heat[top] > 0.1, "The sweep starts at the top")
    #expect(gyro.phosphor.heat[bottom] == 0, "and reaches the bottom later")
    frames(gyro, seconds: 0.2)
    #expect(gyro.phosphor.heat[bottom] > 0.05)

    let peak = frames(gyro, seconds: 0.2).map(\.heat).max() ?? 0
    #expect(peak > 0.5)
    let later = frames(gyro, seconds: 1.5).last!.heat
    #expect(later < peak * 0.4 && later > 0.02, "It cools over about 0.9 s")
    for _ in 0..<600 where !gyro.isResting { advance(gyro, 1 / 60) }
    #expect(gyro.isResting)
    #expect(gyro.render(GyroCell.seven, dt: 1 / 60).heat < 0.005)
  }

  @Test func failedEmberFlashesEveryDotTogetherAndFadesSlowly() {
    let gyro = ActivityGyro(.tool)
    gyro.set(.failed)
    frames(gyro, seconds: 0.25)
    let heated = gyro.phosphor.heat.filter { $0 > 0 }.count
    #expect(heated == GyroCell.seven.count, "All at once")
    frames(gyro, seconds: 0.1)
    let a = gyro.phosphor.heat[cell(row: 3, column: 3)]
    frames(gyro, seconds: 1.2)
    let b = gyro.phosphor.heat[cell(row: 3, column: 3)]
    // One decay length of 1.2 s.
    #expect(abs(b / a - exp(-1)) < 0.03)
  }

  @Test func leavingDoneTheRingKeepsItsGreenAsItDims() {
    let gyro = ActivityGyro(.done)
    let settled = advance(gyro, 1 / 60)
    let ring = settled.dots.indices.filter { settled.dots[$0].accent > 0.9 }
    #expect(!ring.isEmpty)
    gyro.set(.idle)
    frames(gyro, seconds: 0.3)
    let raw = gyro.fill(GyroCell.seven), drawn = gyro.render(GyroCell.seven, dt: 0)
    // The engine's own green has nearly gone; the drawn one cools with Idle's 0.5 s afterglow.
    #expect((raw.weights[.green] ?? 0) < 0.2)
    #expect((drawn.weights[.green] ?? 0) > 0.45)
    for i in ring {
      #expect(drawn.dots[i].light > raw.dots[i].light, "Ring dot \(i) cools slowly")
      #expect(drawn.dots[i].accent > 0.4, "Ring dot \(i) stays green as it dims")
    }
    frames(gyro, seconds: 6)
    #expect((gyro.render(GyroCell.seven, dt: 1 / 60).weights[.green] ?? 0) < 0.005)
  }

  @Test func idleShimmersWithoutABand() {
    let gyro = ActivityGyro(.idle)
    #expect(gyro.design.id == "shimmer")
    #expect(gyro.design.afterglow == GyroAfterglow(attack: 0.15, decay: 0.5))
    #expect(gyro.strokes[0][.k].value == 0, "No band")
    #expect(gyro[.body].value == 0.68 && gyro[.glow].value == 0.14 && gyro[.ring].value == 0)

    let cells = GyroCell.seven
    // Each dot is 0.22 · s¹⁰ of its own sine: it fades in over 0.6 s, crests at 0.22, and few crest at once.
    #expect(cells.allSatisfy { GyroPattern.shimmer.light($0, shape: 0, t: 0) == 0 })
    var peak = 0.0, lit = 0.0, samples = 0.0
    for t in stride(from: 0.6, to: 12, by: 0.05) {
      let values = cells.map { GyroPattern.shimmer.light($0, shape: 0, t: t) }
      peak = max(peak, values.max()!)
      lit += Double(values.filter { $0 > 0.05 }.count) / Double(cells.count)
      samples += 1
    }
    #expect(abs(peak - 0.22) < 0.005)
    #expect(lit / samples < 0.35, "Only the crests show")
    let i = cells.firstIndex { $0.row == 3 && $0.column == 3 }!
    let f = 0.14 + 0.1 * GyroPattern.hash(24 + 17), s = 0.5 + 0.5 * sin(Gyro.TAU * (2 * f + GyroPattern.hash(24)))
    #expect(abs(GyroPattern.shimmer.light(cells[i], shape: 0, t: 2) - 0.22 * pow(s, 10)) < 1e-12)

    // It glitters on: Idle never comes to rest.
    for _ in 0..<300 { advance(gyro, 1 / 60) }
    #expect(!gyro.isResting)
  }

  @Test func reduceMotionHoldsTheShimmerStill() {
    let gyro = ActivityGyro(.idle, reduceMotion: true)
    let first = advance(gyro, 1 / 60)
    frames(gyro, seconds: 2)
    let later = advance(gyro, 1 / 60)
    #expect(gyro.isResting)
    let raw = gyro.fill(GyroCell.seven)
    for (i, cell) in GyroCell.seven.enumerated() {
      #expect(first.dots[i].light == later.dots[i].light, "Still")
      let expected = min(1.2, raw.dots[i].light + 0.95 * GyroPattern.shimmer(cell, 2.4))
      #expect(abs(later.dots[i].light - expected) < 1e-9, "The shimmer's pose at 2.4 s")
    }
  }

  @Test func idleShimmerTurnsIntoStartingUpsSparkles() {
    let gyro = ActivityGyro(.idle)
    frames(gyro, seconds: 2)
    gyro.set(.startup)
    frames(gyro, seconds: 0.1)
    #expect(gyro.phosphor.amount(of: .condense) > 0.75)
    let shimmer = gyro.phosphor.amount(of: .shimmer)
    #expect(shimmer > 0.4 && shimmer < 0.8, "The shimmer fades out over 200 ms as the sparkles come in")
    frames(gyro, seconds: 1.5)
    #expect(gyro.phosphor.amount(of: .shimmer) == 0)
  }

  @Test func firstSightOfAFinalStateNeverFlashes() {
    for activity in [AgentActivity.done, .failed] {
      let gyro = ActivityGyro(activity)
      let peak = frames(gyro, seconds: 1).map(\.heat).max() ?? 0
      #expect(peak == 0, "\(activity) shown settled")
    }
  }

  @Test func reduceMotionHasNoAfterglowOrFlash() {
    for (from, to) in [(AgentActivity.streaming, AgentActivity.done), (.tool, .failed), (.idle, .startup)] {
      let gyro = ActivityGyro(from, reduceMotion: true)
      gyro.set(to)
      for field in frames(gyro, seconds: 2) {
        #expect(field.heat == 0)
      }
      let raw = gyro.fill(GyroCell.seven), drawn = gyro.render(GyroCell.seven, dt: 1 / 60)
      if to != .startup {
        for (d, r) in zip(drawn.dots, raw.dots) { #expect(abs(d.light - r.light) < 1e-9, "\(to): no afterglow") }
      }
      #expect(gyro.phosphor.attack == 0 || to == .startup)
    }
  }

  @MainActor @Test func settledColoursAreDeepGreenAndWarmRedCoolingFromHot() {
    typealias RGB = AgentActivityOrb.RGB
    #expect(AgentActivityOrb.dark.accents[.green]!.0 == RGB(0.20, 0.80, 0.42))
    #expect(AgentActivityOrb.dark.accents[.red]!.0 == RGB(1.0, 0.32, 0.24))
    #expect(AgentActivityOrb.light.accents[.green]!.0 == RGB(0.06, 0.55, 0.26))
    #expect(AgentActivityOrb.light.accents[.red]!.0 == RGB(0.85, 0.17, 0.12))
    #expect(AgentActivityOrb.dark.hot(for: [.green: 1])!.0 == RGB(0.86, 1.0, 0.90))
    #expect(AgentActivityOrb.light.hot(for: [.red: 1])!.0 == RGB(1.0, 0.46, 0.36))
    #expect(AgentActivityOrb.dark.hot(for: [.orange: 1]) == nil, "Only Done and Failed flash")

    // Settled, every lit dot of the ring is the accent, and nothing is hot.
    let gyro = ActivityGyro(.streaming)
    gyro.set(.done)
    for _ in 0..<900 where !gyro.isResting { advance(gyro, 1 / 60) }
    let field = gyro.render(GyroCell.seven, dt: 1 / 60)
    #expect(field.heat < 0.005)
    #expect(field.dots.contains { $0.accent > 0.95 })
    #expect((field.weights[.green] ?? 0) > 0.99)
  }

  @Test func movingStatesKeepMovingAndReduceMotionHoldsStill() {
    for activity in AgentActivity.allCases where !activity.isFinal {
      let moving = ActivityGyro(activity)
      for _ in 0..<240 { advance(moving, 1 / 60) }
      #expect(!moving.isResting, "\(activity) keeps moving")

      let still = ActivityGyro(.idle, reduceMotion: true)
      still.set(activity)
      for _ in 0..<240 where !still.isResting { advance(still, 1 / 60) }
      #expect(still.isResting, "\(activity) holds a still pose under Reduce Motion")
    }
  }

  @Test func turningBandNeverDoublesBack() {
    // Thinking's band spins; entering Waiting, the chase must keep turning the same way.
    let gyro = ActivityGyro(.thinking)
    for _ in 0..<60 { gyro.step(1 / 60) }
    let direction = gyro.strokes[0][.theta].vel.sign
    gyro.set(.waiting)
    var last = gyro.strokes[0][.theta].value
    for _ in 0..<120 {
      gyro.step(1 / 60)
      let value = gyro.strokes[0][.theta].value
      if direction == .plus { #expect(value >= last - 1e-6) } else { #expect(value <= last + 1e-6) }
      last = value
    }
  }

  @Test func eachStateDrawsItsAccent() {
    let colored: [AgentActivity: ActivityAccent] = [.waiting: .orange, .failed: .red, .done: .green, .handoff: .blue]
    for activity in AgentActivity.allCases {
      let gyro = ActivityGyro(activity)
      let field = gyro.fill(GyroCell.seven)
      #expect(field.dots.count == GyroCell.seven.count)
      for accent in ActivityAccent.allCases {
        let weight = field.weights[accent] ?? 0
        #expect(abs(weight - (colored[activity] == accent ? 1 : 0)) < 0.01, "\(activity) \(accent)")
      }
    }
  }

  @Test func subagentStatesComeFromAppStateAndTheLedger() {
    let now = Date.timeIntervalSinceReferenceDate
    #expect(SubagentActivity(sessionID: "s", phase: .failed).activity(at: now) == .failed)
    #expect(SubagentActivity(sessionID: "s", phase: .done).activity(at: now) == .done)
    #expect(SubagentActivity(sessionID: nil, phase: .spawning).activity(at: now) == .handoff)
    #expect(SubagentActivity(sessionID: "s", phase: .running, needsInput: true).activity(at: now) == .waiting)

    let ledger = AgentActivityLedger.shared
    let id = "ses_orb_\(UUID().uuidString)"
    let subagent = SubagentActivity(sessionID: id, phase: .running)
    ledger.record(.executionStarted(sessionID: id), at: now)
    #expect(subagent.activity(at: now + 0.5) == .startup)
    #expect(subagent.activity(at: now + 2) == .thinking)
    ledger.record(.contentBatch(sessionID: id, events: [.toolCalled(messageID: "m", toolID: "t", input: .null)]), at: now + 3)
    #expect(subagent.activity(at: now + 3.5) == .tool)
    #expect(subagent.counts.tool == 1)
    ledger.record(.contentBatch(sessionID: id, events: [.textDelta(messageID: "m", ordinal: 0, delta: "hi")]), at: now + 6)
    #expect(subagent.activity(at: now + 6.2) == .streaming)
    #expect(subagent.activity(at: now + 15) == .longWork)
  }

  /// D-25 A: a 0.55 s Done or Failed flash, then 0.34 s into the copy button.
  @Test func workingFinaleIsShortThenHandsOffToTheCopyButton() {
    #expect(abs(WorkingRun.Finale(id: 1, kind: .done).duration - 0.89) < 1e-9)
    #expect(WorkingRun.Finale(id: 1, kind: .pending).duration == WorkingRun.settle)
    #expect(abs(WorkingActivity.finaleRate - 1.2 / 0.55) < 1e-9)

    let start = 1000.0
    let done = WorkingActivity(phase: .done, finaleStartedAt: start, handsOffToCopy: true)
    #expect(done.handoff(at: start + 0.3) == 0, "The flash plays out whole")
    #expect(done.handoff(at: start + 0.55) == 0)
    #expect(abs(done.handoff(at: start + 0.55 + 0.17) - 0.5) < 1e-9)
    #expect(done.handoff(at: start + 2) == 1)
    #expect(WorkingActivity(phase: .running).handoff(at: start) == 0)
  }

  @Test func workingHandoffBlursIntoTheCopyGlyphWithoutAJump() {
    let first = WorkingHandoffPose(progress: 0, handsOffToCopy: true, reduceMotion: false)
    #expect(first.indicatorOpacity == 1 && first.indicatorBlur == 0 && first.indicatorScale == 1 && first.copyOpacity == 0)
    let last = WorkingHandoffPose(progress: 1, handsOffToCopy: true, reduceMotion: false)
    #expect(last.indicatorOpacity == 0 && last.copyOpacity == 1 && last.copyBlur == 0 && last.copyScale == 1)
    #expect(abs(last.indicatorScale - 0.5) < 1e-9, "It shrinks toward the copy glyph")
    // The two overlap: the glyph sharpens in while the indicator leaves.
    let middle = WorkingHandoffPose(progress: 0.5, handsOffToCopy: true, reduceMotion: false)
    #expect(middle.indicatorOpacity > 0.05 && middle.copyOpacity > 0.3)

    // Continuous: at 240 Hz no value steps far, so no frame jumps.
    var previous = first
    for i in 1...240 {
      let pose = WorkingHandoffPose(progress: Double(i) / 240, handsOffToCopy: true, reduceMotion: false)
      #expect(abs(pose.indicatorBlur - previous.indicatorBlur) < 0.05)
      #expect(abs(pose.copyBlur - previous.copyBlur) < 0.05)
      #expect(abs(pose.indicatorOpacity - previous.indicatorOpacity) < 0.02)
      #expect(abs(pose.copyOpacity - previous.copyOpacity) < 0.02)
      previous = pose
    }

    // No reply text: the line only leaves.
    #expect(WorkingHandoffPose(progress: 1, handsOffToCopy: false, reduceMotion: false).copyOpacity == 0)
    // Reduce Motion: a cross-fade, nothing blurs or scales.
    for i in 0...10 {
      let pose = WorkingHandoffPose(progress: Double(i) / 10, handsOffToCopy: true, reduceMotion: true)
      #expect(pose.indicatorBlur == 0 && pose.copyBlur == 0 && pose.indicatorScale == 1 && pose.copyScale == 1)
    }
    #expect(WorkingHandoffPose(progress: 1, handsOffToCopy: true, reduceMotion: true).copyOpacity == 1)
  }

  @MainActor @Test func workingOrbStartsUpThinksWaitsAndFinishes() {
    let now = Date.timeIntervalSinceReferenceDate
    let running = WorkingActivity(phase: .running, startedAt: now)
    #expect(running.activity(at: now + 0.5) == .startup)
    #expect(running.activity(at: now + 2) == .thinking)
    // Opening onto a run already going: no entrance.
    #expect(WorkingActivity(phase: .running, startedAt: nil).activity(at: now) == .thinking)
    #expect(WorkingActivity(phase: .running, startedAt: now, needsInput: true).activity(at: now + 0.5) == .waiting)
    #expect(WorkingActivity(phase: .done, startedAt: now).activity(at: now + 9) == .done)
    #expect(WorkingActivity(phase: .failed, startedAt: now).activity(at: now + 9) == .failed)
    #expect(AgentActivitySource.session(running).activity(at: now + 2, lab: AgentActivityOverride(mode: .state(.tool), start: now)) == .thinking)
  }

  @Test func workingRunOutcomeComesFromTheLastTurnTheServerAnswered() {
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "m2-text-0", blocks: [])
    #expect(WorkingRun.outcome(of: []) == nil)
    #expect(WorkingRun.outcome(of: [.userText(id: "m1", text: "Hi"), reply]) == .done)
    #expect(WorkingRun.outcome(of: [.userText(id: "m1", text: "Hi"), reply, .info(id: "m2-error", text: "Run failed: ProviderError — overloaded")]) == .failed)
    #expect(WorkingRun.outcome(of: [.userText(id: "m1", text: "Hi"), .info(id: "m2-error", text: "Run failed: aborted")]) == .interrupted)
    // An earlier turn's error doesn't fail this one.
    #expect(WorkingRun.outcome(of: [.info(id: "m0-error", text: "Run failed: ProviderError"), .userText(id: "m1", text: "Again"), reply]) == .done)
    // Timeline motion audit (compaction-error f986): a later run in the same
    // turn answered after the error. Read as Failed, its finale hid the
    // earlier error row for 0.9 s and flashed Failed over a good reply.
    let error = OpenCodeTranscriptItem.runError(id: "m2-error", error: OpenCodeRunError(type: "unknown", message: "Overloaded"))
    let later = OpenCodeTranscriptItem.assistantMarkdown(id: "m3-text-0", blocks: [])
    #expect(WorkingRun.outcome(of: [.userText(id: "m1", text: "Hi"), reply, error, later]) == .done)
    #expect(WorkingRun.outcome(of: [.userText(id: "m1", text: "Hi"), reply, error]) == .failed)
    // A send the server never answered: nothing to flash for.
    #expect(WorkingRun.outcome(of: [.userText(id: "m0", text: "Hi"), reply, .userText(id: "m1", text: "Again")]) == nil)
  }

  /// A stopped run ends on “Interrupted”: a neutral end, never Failed's flash,
  /// even when the run's end reached the screen before Stop's own state did.
  @Test func aStoppedRunIsANeutralEndNotAFailure() {
    let user = OpenCodeTranscriptItem.userText(id: "m1", text: "Hi")
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "m2-text-0", blocks: [])
    let stopped = OpenCodeTranscriptItem.info(id: "m2-error", text: OpenCodeClient.stoppedRunText)
    #expect(WorkingRun.outcome(of: [user, reply, stopped]) == .interrupted)
    #expect(WorkingRun.outcome(of: [user, stopped]) == .interrupted)

    // Stopped from another client: the run ends without this screen's Stop.
    var run = WorkingRun()
    let signal = { (running: Bool, items: [OpenCodeTranscriptItem]) in
      WorkingRun.Signal(sessionID: "s", isRunning: running, isInterrupting: false, items: items)
    }
    run.update(from: signal(false, []), to: signal(true, [user]), items: [user], failedSends: [])
    run.update(from: signal(true, [user]), to: signal(false, [user, reply, stopped]), items: [user, reply, stopped], failedSends: [])
    #expect(run.finale == nil, "No Failed flash for a stop")
  }

  /// Stop is on its way: the line reads Stopping… and the orb holds a calm pose.
  @Test func stoppingReadsStoppingAndHoldsTheOrb() {
    let now = Date.timeIntervalSinceReferenceDate
    let stopping = WorkingActivity(phase: .stopping, startedAt: now)
    #expect(stopping.title == "Stopping…")
    #expect(stopping.activity(at: now) == .idle, "Not Starting Up, even within its first moments")
    #expect(WorkingActivity(phase: .stopping, needsInput: true).title == "Stopping…")
    #expect(WorkingActivity(phase: .running).title == "Working")
    #expect(WorkingActivity(phase: .running, needsInput: true).title == "Needs your input")
  }

  @Test func workingRunStartsEndsAndElapses() {
    let user = OpenCodeTranscriptItem.userText(id: "m1", text: "Hi")
    let reply = OpenCodeTranscriptItem.assistantMarkdown(id: "m2-text-0", blocks: [])
    func signal(_ running: Bool, _ items: [OpenCodeTranscriptItem], session: String? = "s", interrupting: Bool = false) -> WorkingRun.Signal {
      WorkingRun.Signal(sessionID: session, isRunning: running, isInterrupting: interrupting, items: items)
    }
    var run = WorkingRun()
    run.update(from: signal(false, []), to: signal(true, [user]), items: [user], failedSends: [])
    #expect(run.startID == 1 && run.key == "s" && run.finale == nil)
    run.elapsed(1)
    #expect(run.startID == nil)
    run.update(from: signal(true, [user]), to: signal(false, [user, reply]), items: [user, reply], failedSends: [])
    #expect(run.finale == WorkingRun.Finale(id: 2, kind: .done, turn: "m1"))
    run.elapsed(2)
    #expect(run.finale == nil)

    // Stopped: no flash.
    let more: [OpenCodeTranscriptItem] = [user, reply, .userText(id: "m3", text: "More"), .assistantMarkdown(id: "m4-text-0", blocks: [])]
    run.update(from: signal(false, [user, reply]), to: signal(true, more), items: more, failedSends: [])
    run.update(from: signal(true, more, interrupting: true), to: signal(false, more), items: more, failedSends: [])
    #expect(run.finale == nil)

    // Another session swapped in: nothing this screen saw.
    run.update(from: signal(false, more), to: signal(true, more), items: more, failedSends: [])
    run.update(from: signal(true, more), to: signal(false, [user, reply], session: "other"), items: [user, reply], failedSends: [])
    #expect(run.finale == nil && run.startID == nil && run.key == nil)
    #expect(run.counter == 4, "Numbers carry on")

    // A draft's run keys its orb by the run, so two drafts never share one.
    var draft = WorkingRun(counter: 7)
    draft.update(from: signal(false, [], session: nil), to: signal(true, [user], session: nil), items: [user], failedSends: [])
    #expect(draft.key == "draft-8")
  }

  @Test func subagentRunningBeforeTheStreamConnectedStillReachesLongWork() {
    let now = Date.timeIntervalSinceReferenceDate
    let id = "ses_orb_\(UUID().uuidString)"
    let subagent = SubagentActivity(sessionID: id, phase: .running)
    // Its execution started before the stream connected: only content arrives.
    AgentActivityLedger.shared.record(.contentBatch(sessionID: id, events: [.reasoningDelta(messageID: "m", ordinal: 0)]), at: now)
    #expect(subagent.activity(at: now + 1) == .thinking)
    #expect(subagent.activity(at: now + 9) == .longWork)
  }

  // MARK: GPU shader parity

  @Test func metalOrbAndShellShaderMatchesReferenceAcrossAllStatesAppearancesAndSizes() {
    let scale: CGFloat = 3.0
    let sizes: [CGFloat] = [16, 18, 22, 24, 120]

    // 1. All 10 AgentActivity states (including mid-flash done & failed).
    var orbSnapshots: [(name: String, cells: [GyroCell], field: GyroField)] = []
    for activity in AgentActivity.allCases {
      let gyro = ActivityGyro(activity == .done ? .streaming : activity == .failed ? .tool : .idle, seed: 0.7)
      gyro.set(activity)
      if activity == .tool { gyro.event(.tool) }
      if activity == .streaming { gyro.event(.output) }
      let steps = activity.isFinal ? 20 : 45
      var field = gyro.render(GyroCell.seven, dt: 1.0 / 60)
      for _ in 0..<steps { field = advance(gyro, 1.0 / 60) }
      orbSnapshots.append((activity.rawValue, GyroCell.seven, field))
      if activity.isFinal {
        for _ in 0..<900 where !gyro.isResting { field = advance(gyro, 1.0 / 60) }
        orbSnapshots.append(("\(activity.rawValue)-settled", GyroCell.seven, field))
      }
    }

    // 2. ShellPromptGlyph idle, steady (800 B/s), and burst (30 KB/s) on the orb's disc.
    for (label, state, bps) in [("shell-idle", ShellPromptGlyph.State.idle, 0.0), ("shell-steady", .output, 800.0), ("shell-burst", .output, 30_000.0)] {
      let shell = ShellPromptGlyph(state)
      var feed = ShellOutputFeed(seed: 19)
      let rate = ShellOutputFeed.chunkRate(bytesPerSecond: bps)
      for _ in 0..<90 {
        for w in feed.chunks(rate: rate, dt: 1.0 / 120) { shell.event(w) }
        shell.step(1.0 / 120)
      }
      let field = shell.fill(GyroCell.seven, dt: 1.0 / 60)
      orbSnapshots.append((label, GyroCell.seven, field))
    }

    for dark in [false, true] {
      for size in sizes {
        let side = size + 2 * AgentActivityOrb.margin(size)
        let area = CGSize(width: side, height: side)
        let step: CGFloat = size >= 60 ? 2.0 : (1.0 / scale)
        for snapshot in orbSnapshots {
          let packed = AgentActivityOrb.pack(
            snapshot.field,
            cells: snapshot.cells,
            area: area,
            layout: size,
            dark: dark,
            scale: scale
          )
          #expect(packed.count == 23 + 49 * 5)

          var sumDiff = 0.0
          var maxDiff = 0.0
          var count = 0
          var y: CGFloat = 0.5 / scale
          while y < side {
            var x: CGFloat = 0.5 / scale
            while x < side {
              let pt = CGPoint(x: x, y: y)
              let gpu = Self.sampleOrbShader(at: pt, packed: packed)
              let cpu = Self.referenceCPUOrbPixel(
                at: pt,
                field: snapshot.field,
                cells: snapshot.cells,
                area: area,
                size: size,
                dark: dark,
                scale: scale
              )
              let d = max(
                abs(gpu.x - cpu.x),
                abs(gpu.y - cpu.y),
                abs(gpu.z - cpu.z),
                abs(gpu.w - cpu.w)
              )
              sumDiff += d
              maxDiff = max(maxDiff, d)
              count += 1
              x += step
            }
            y += step
          }
          let meanDiff = sumDiff / Double(max(1, count))
          #expect(
            meanDiff < 0.004 && maxDiff < 0.025,
            "\(snapshot.name) dark=\(dark) size=\(size): meanDiff=\(meanDiff) maxDiff=\(maxDiff)"
          )
        }
      }
    }
  }

  @Test func analyticalInnerGlowShaderMatchesExponentialFalloffAndCorners() {
    let size = CGSize(width: 240, height: 44)
    for dark in [false, true] {
      let rim = Self.sampleGlowShader(at: CGPoint(x: 120, y: 0.5), size: size, light: 1.0, dark: dark)
      let at7pt = Self.sampleGlowShader(at: CGPoint(x: 120, y: 7.0), size: size, light: 1.0, dark: dark)
      let center = Self.sampleGlowShader(at: CGPoint(x: 120, y: 22.0), size: size, light: 1.0, dark: dark)
      let outsideCorner = Self.sampleGlowShader(at: CGPoint(x: 1.0, y: 1.0), size: size, light: 1.0, dark: dark)
      let rest = Self.sampleGlowShader(at: CGPoint(x: 120, y: 2.0), size: size, light: 0.0, dark: dark)

      #expect(rim.w > 0.5, "Brightest at the bubble's rim")
      #expect(at7pt.w < rim.w * 0.65 && at7pt.w > center.w * 1.4, "Decays exponentially inward over 7 pt")
      #expect(outsideCorner == .zero, "Clipped outside the 18 pt rounded corner")
      #expect(rest == .zero, "Rest draws nothing")

      // Tight 6 pt trailing corner in a grouped run reaches closer to the corner than the 18 pt leading corner.
      let tightRadii = SIMD4<Double>(18, 18, 6, 18)
      let leadingCorner = Self.sampleGlowShader(
        at: CGPoint(x: 2.0, y: 2.0), size: size, radii: tightRadii, light: 1.0, dark: dark
      )
      let trailingCorner = Self.sampleGlowShader(
        at: CGPoint(x: size.width - 2.0, y: 2.0), size: size, radii: tightRadii, light: 1.0, dark: dark
      )
      #expect(leadingCorner == .zero)
      #expect(trailingCorner.w > 0.35)
    }
  }

  private static func sampleOrbShader(at position: CGPoint, packed: [Float]) -> SIMD4<Double> {
    typealias RGB = AgentActivityOrb.RGB
    guard packed.count >= 23 + 49 * 5 else { return .zero }
    let origin = SIMD2<Double>(Double(packed[0]), Double(packed[1]))
    let pitch = Double(packed[2])
    let scale = max(1.0, Double(packed[3]))
    let glowAmount = Double(packed[4])
    let glowPeak = Double(packed[5])
    let isDark = packed[6] > 0.5
    let a0 = Double(packed[7])
    let glowRGB = RGB(Double(packed[8]), Double(packed[9]), Double(packed[10]))
    let neutral = RGB(Double(packed[11]), Double(packed[12]), Double(packed[13]))
    let neutralCore = RGB(Double(packed[14]), Double(packed[15]), Double(packed[16]))
    let accent = RGB(Double(packed[17]), Double(packed[18]), Double(packed[19]))
    let accentCore = RGB(Double(packed[20]), Double(packed[21]), Double(packed[22]))
    func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB { a + (b - a) * t }

    let gridSide = 7.0 * pitch
    let centre = origin + SIMD2<Double>(repeating: gridSide * 0.5)
    let pos = SIMD2<Double>(position.x, position.y)

    var premul = RGB.zero
    var alphaAcc = 0.0

    if glowAmount > 1e-3 {
      let sigma = AgentActivityOrb.sigma
      let reach = 3.6 * sigma
      let delta = pos - centre
      let distCells = (delta.x * delta.x + delta.y * delta.y).squareRoot() / pitch
      if distCells < reach {
        let g = min(1.0, glowAmount * exp(-distCells * distCells / (2.0 * sigma * sigma))) * glowPeak
        premul = glowRGB * g
        alphaAcc = g
      }
    }

    let rel = (pos - origin) / pitch
    if rel.x < -0.6 || rel.y < -0.6 || rel.x > 7.6 || rel.y > 7.6 {
      return SIMD4(premul.x, premul.y, premul.z, alphaAcc)
    }
    let colCenter = min(6, max(0, Int(floor(rel.x))))
    let rowCenter = min(6, max(0, Int(floor(rel.y))))
    let halfPx = 0.5 / scale
    let top = isDark ? 0.96 : 1.0

    for dr in -1...1 {
      let r = rowCenter + dr
      guard (0...6).contains(r) else { continue }
      for dc in -1...1 {
        let c = colCenter + dc
        guard (0...6).contains(c) else { continue }
        let base = 23 + (r * 7 + c) * 5
        guard packed[base + 4] >= 0.5 else { continue }

        let dotCenter = origin + SIMD2<Double>((Double(c) + 0.5) * pitch, (Double(r) + 0.5) * pitch)
        let delta = pos - dotCenter
        let dist = (delta.x * delta.x + delta.y * delta.y).squareRoot()
        if dist > pitch + halfPx { continue }

        let P = Gyro.clamp(Double(packed[base]), 0, 1)
        let haloPeak = 0.22 * P * P
        if haloPeak <= 0.008 && dist > 0.48 * pitch + halfPx { continue }

        let fresh = Gyro.clamp(Double(packed[base + 1]), 0, 1)
        let dotAccent = Gyro.clamp(Double(packed[base + 2]), 0, 1)
        let dotSize = Double(packed[base + 3])

        let shrink = 1.0 + ((0.82 + 0.18 * fresh) - 1.0) * Gyro.sstep(0.03, 0.2, P)
        let radius = (0.25 + 0.17 * pow(max(P, 1e-5), 0.6)) * shrink * pitch * dotSize
        let outer = radius + 0.5 * pitch
        if dist > (haloPeak > 0.008 ? outer : radius) + halfPx { continue }

        let expPow = (isDark ? 0.9 : 0.75) * (1.4 + (1.0 - 1.4) * fresh)
        let dotAlpha = a0 + (top - a0) * pow(max(P, 1e-5), expPow)
        let core = Gyro.clamp(P * P * 1.1, 0, 0.9) * (0.3 + 0.7 * fresh)
        let rgb = mix(mix(neutral, neutralCore, core), mix(accent, accentCore, core), dotAccent)

        if haloPeak > 0.008 {
          let inner = max(0.0, radius - 0.01 * outer)
          if dist >= inner && dist <= outer + halfPx {
            let innerRamp = dist < radius ? Gyro.clamp((dist - inner) / max(1e-4, radius - inner), 0, 1) : 1.0
            let d = max(0.0, dist - radius)
            let outerCov = Gyro.clamp((outer - dist) * scale + 0.5, 0, 1)
            let hAlpha = haloPeak * exp(-d / (0.12 * pitch)) * innerRamp * outerCov
            premul = premul * (1.0 - hAlpha) + rgb * hAlpha
            alphaAcc = alphaAcc * (1.0 - hAlpha) + hAlpha
          }
        }

        if dist <= radius + halfPx {
          let cov = Gyro.clamp((radius - dist) * scale + 0.5, 0, 1)
          let a = dotAlpha * cov
          premul = premul * (1.0 - a) + rgb * a
          alphaAcc = alphaAcc * (1.0 - a) + a
        }
      }
    }

    return SIMD4(premul.x, premul.y, premul.z, alphaAcc)
  }

  private static func sampleGlowShader(
    at position: CGPoint,
    size: CGSize,
    radii: SIMD4<Double> = SIMD4(repeating: 18),
    light: Double,
    dark: Bool
  ) -> SIMD4<Double> {
    guard light > 1e-4, size.width > 0, size.height > 0 else { return .zero }
    let halfSize = SIMD2<Double>(size.width * 0.5, size.height * 0.5)
    let p = SIMD2<Double>(position.x - halfSize.x, position.y - halfSize.y)
    var r = p.x > 0 ? (p.y > 0 ? radii.w : radii.z) : (p.y > 0 ? radii.y : radii.x)
    r = min(r, min(halfSize.x, halfSize.y))
    let q = SIMD2<Double>(abs(p.x) - halfSize.x + r, abs(p.y) - halfSize.y + r)
    let qPos = SIMD2<Double>(max(q.x, 0), max(q.y, 0))
    let cornerDist = r > 1e-3
      ? pow(pow(qPos.x / r, 2.4) + pow(qPos.y / r, 2.4), 1.0 / 2.4) * r
      : (qPos.x * qPos.x + qPos.y * qPos.y).squareRoot()
    let sd = min(max(q.x, q.y), 0) + cornerDist - r
    guard sd < 0.5 else { return .zero }
    let edgeMask = min(1.0, max(0.0, 0.5 - sd))
    let depth = max(0.0, -sd)

    let pair = AgentMessageReveal.rgb(dark: dark)
    let aLift = min(1.0, max(0.0, AgentMessageReveal.fillLift * light))
    var premul = pair.lift * aLift
    var alpha = aLift

    let shoulder = 1.0 - 0.24 * exp(-depth * depth / 5.5)
    let aGlow = min(1.0, max(0.0, AgentMessageReveal.innerGlow * light * shoulder * exp(-depth / 7.0)))
    premul = premul * (1.0 - aGlow) + pair.glow * aGlow
    alpha = alpha * (1.0 - aGlow) + aGlow

    return SIMD4(premul.x * edgeMask, premul.y * edgeMask, premul.z * edgeMask, alpha * edgeMask)
  }

  /// Reference CPU stop-interpolated pixel evaluation matching the former `Canvas` implementation.
  private static func referenceCPUOrbPixel(
    at position: CGPoint,
    field: GyroField,
    cells: [GyroCell],
    area: CGSize,
    size: CGFloat,
    dark: Bool,
    scale: CGFloat
  ) -> SIMD4<Double> {
    typealias RGB = AgentActivityOrb.RGB
    let palette = dark ? AgentActivityOrb.dark : AgentActivityOrb.light
    var sum = 0.0, accent = RGB.zero, accentCore = RGB.zero
    for (key, weight) in field.weights where weight > 1e-3 {
      guard let pair = palette.accents[key] else { continue }
      sum += weight; accent += pair.0 * weight; accentCore += pair.1 * weight
    }
    let tint = min(1, sum)
    if sum >= 1e-3 { accent /= sum; accentCore /= sum } else { accent = palette.base; accentCore = palette.core }
    func saturate(_ c: RGB, _ k: Double) -> RGB {
      let l = c.x * 0.299 + c.y * 0.587 + c.z * 0.114
      return RGB(repeating: l) + (c - RGB(repeating: l)) * k
    }
    func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB { a + (b - a) * t }
    func glowColor(_ a: RGB, _ b: RGB) -> RGB {
      let c = dark ? saturate(mix(a, b, 0.5), 1.5) : mix(saturate(a, 1.95), RGB(1, 1, 1), 0.15)
      return c.clamped(lowerBound: .zero, upperBound: RGB(1, 1, 1))
    }
    var glowRGB = mix(glowColor(palette.base, palette.core), glowColor(accent, accentCore), sum >= 1e-3 ? tint : 0)
    var neutral = palette.base, neutralCore = palette.core
    let heat = Gyro.clamp(field.heat, 0, 1)
    if heat > 1e-3, let hot = palette.hot(for: field.weights) {
      neutral = mix(neutral, hot.0, heat); neutralCore = mix(neutralCore, hot.1, heat)
      glowRGB = mix(glowRGB, glowColor(hot.0, hot.1), heat)
    }

    let n = 7.0
    let pitchPixels = max(2, (AgentActivityOrb.diameter(size) * scale / n).rounded())
    let pitch = pitchPixels / scale
    let gridSide = n * pitch
    let origin = CGPoint(
      x: ((area.width * scale - gridSide * scale) / 2).rounded(.down) / scale,
      y: ((area.height * scale - gridSide * scale) / 2).rounded(.down) / scale
    )
    let centre = CGPoint(x: origin.x + gridSide / 2, y: origin.y + gridSide / 2)

    var premul = RGB.zero
    var alphaAcc = 0.0

    // 10-stop piecewise radial glow gradient from the original Canvas implementation.
    let peak = (dark ? 0.3 : 0.19) * AgentActivityOrb.shaderGlow * AgentActivityOrb.glowStrength * (dark ? 1 : AgentActivityOrb.lightGlow)
    if field.glow > 1e-3 {
      let sigma = AgentActivityOrb.sigma
      let reach = 3.6 * sigma
      let radius = reach * pitch
      let dist = hypot(position.x - centre.x, position.y - centre.y)
      if dist < radius {
        let u = (dist / radius) * 9.0
        let i = min(8, max(0, Int(floor(u))))
        let f = u - Double(i)
        let x0 = reach * Double(i) / 9.0
        let x1 = reach * Double(i + 1) / 9.0
        let a0Stop = min(1, field.glow * exp(-x0 * x0 / (2 * sigma * sigma))) * peak
        let a1Stop = min(1, field.glow * exp(-x1 * x1 / (2 * sigma * sigma))) * peak
        let g = a0Stop + (a1Stop - a0Stop) * f
        premul = glowRGB * g
        alphaAcc = g
      }
    }

    let a0 = (dark ? 0.06 : 0.075) * AgentActivityOrb.unlit
    let top = dark ? 0.96 : 1.0
    let halfPx = 0.5 / scale
    for (cell, dot) in zip(cells, field.dots) {
      let c = CGPoint(x: origin.x + (Double(cell.column) + 0.5) * pitch, y: origin.y + (Double(cell.row) + 0.5) * pitch)
      let dist = hypot(position.x - c.x, position.y - c.y)
      if dist > pitch + halfPx { continue }
      let P = Gyro.clamp(dot.light, 0, 1), fresh = Gyro.clamp(dot.fresh, 0, 1)
      let alpha = a0 + (top - a0) * pow(max(P, 1e-5), (dark ? 0.9 : 0.75) * (1.4 + (1.0 - 1.4) * fresh))
      let shrink = 1 + ((0.82 + 0.18 * fresh) - 1) * Gyro.sstep(0.03, 0.2, P)
      let radius = (0.25 + 0.17 * pow(max(P, 1e-5), 0.6)) * shrink * pitch * AgentActivityOrb.dotScale * dot.size
      let core = Gyro.clamp(P * P * 1.1, 0, 0.9) * (0.3 + 0.7 * fresh)
      let rgb = mix(mix(neutral, neutralCore, core), mix(accent, accentCore, core), Gyro.clamp(dot.accent, 0, 1))

      // 6-stop piecewise radial halo gradient from the original Canvas implementation.
      let halo = 0.22 * P * P
      if halo > 0.008 {
        let outer = radius + 0.5 * pitch
        let inner = max(0, radius - 0.01 * outer)
        if dist >= inner && dist <= outer + halfPx {
          let outerCov = Gyro.clamp((outer - dist) * scale + 0.5, 0, 1)
          let hAlpha: Double
          if dist < radius {
            hAlpha = halo * Gyro.clamp((dist - inner) / max(1e-4, radius - inner), 0, 1) * outerCov
          } else {
            let u = min(5.0, max(0.0, ((dist - radius) / (0.5 * pitch)) * 5.0))
            let i = min(4, Int(floor(u)))
            let f = u - Double(i)
            let d0 = 0.5 * pitch * Double(i) / 5.0
            let d1 = 0.5 * pitch * Double(i + 1) / 5.0
            let s0 = halo * exp(-d0 / (0.12 * pitch))
            let s1 = halo * exp(-d1 / (0.12 * pitch))
            hAlpha = (s0 + (s1 - s0) * f) * outerCov
          }
          premul = premul * (1 - hAlpha) + rgb * hAlpha
          alphaAcc = alphaAcc * (1 - hAlpha) + hAlpha
        }
      }

      if dist <= radius + halfPx {
        let cov = Gyro.clamp((radius - dist) * scale + 0.5, 0, 1)
        let a = alpha * cov
        premul = premul * (1 - a) + rgb * a
        alphaAcc = alphaAcc * (1 - a) + a
      }
    }
    return SIMD4(premul.x, premul.y, premul.z, alphaAcc)
  }
}
