import ComposableArchitecture
import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// One Shape (D-138 option 2): which stage the floating call settles on, its
/// haptics, and the shape at every stage between.
@MainActor
struct FloatingCallStageTests {
  private func store(_ state: FloatingCallStageFeature.State = .init(), log: LockIsolated<[String]>) -> TestStoreOf<FloatingCallStageFeature> {
    TestStore(initialState: state) {
      FloatingCallStageFeature()
    } withDependencies: {
      $0.haptics = .recording(log)
    }
  }

  @Test func tappingTheOrbGrowsItIntoTheCard() async {
    let log = LockIsolated<[String]>([])
    let store = store(log: log)
    await store.send(.orbTapped) { $0.stage = .card }
    // Only the orb takes the tap.
    await store.send(.orbTapped)
    #expect(log.value == ["tap"])
  }

  @Test func aDragTicksAtEachStageItCrossesAndSnapsWhereItLands() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .card), log: log)
    await store.send(.dragBegan) { $0.dragTarget = .card }
    // Still within the card's reach: nothing to feel.
    await store.send(.dragCrossed(.card))
    await store.send(.dragCrossed(.full)) { $0.dragTarget = .full }
    await store.send(.dragCrossed(.full))
    await store.send(.dragEnded(.full)) {
      $0.dragTarget = nil
      $0.stage = .full
    }
    #expect(log.value == ["threshold", "snap"])
  }

  @Test func aDragLetGoWhereItStartedSettlesQuietly() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .card), log: log)
    await store.send(.dragBegan) { $0.dragTarget = .card }
    await store.send(.dragCrossed(.orb)) { $0.dragTarget = .orb }
    await store.send(.dragCrossed(.card)) { $0.dragTarget = .card }
    await store.send(.dragEnded(.card)) { $0.dragTarget = nil }
    #expect(log.value == ["threshold", "threshold"])
  }

  @Test func aFlickDownFromTheSheetStepsBackToTheCard() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .full), log: log)
    await store.send(.dragBegan) { $0.dragTarget = .full }
    await store.send(.dragEnded(.card)) {
      $0.dragTarget = nil
      $0.stage = .card
    }
    #expect(log.value == ["snap"])
  }

  @Test func aTapMidDragIsIgnored() async {
    let log = LockIsolated<[String]>([])
    let store = store(log: log)
    await store.send(.dragBegan) { $0.dragTarget = .orb }
    await store.send(.orbTapped)
    #expect(log.value.isEmpty)
  }

  @Test func theChevronAndEscapeStepBackQuietly() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .full), log: log)
    await store.send(.stepBack) { $0.stage = .card }
    await store.send(.stepBack) { $0.stage = .orb }
    await store.send(.stepBack)
    await store.send(.requested(.full)) { $0.stage = .full }
    await store.send(.minimizeTapped) { $0.stage = .orb }
    #expect(log.value.isEmpty)
  }

  /// A pending request docks in the composer, which the card and the sheet
  /// cover: the call shrinks back to the orb. The orb already leaves it
  /// showing, and a drag in progress is the user's.
  @Test func aRequestDockingShrinksTheCallToTheOrb() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .full), log: log)
    await store.send(.requestDocked) { $0.stage = .orb }
    await store.send(.requestDocked)
    await store.send(.requested(.card)) { $0.stage = .card }
    await store.send(.requestDocked) { $0.stage = .orb }
    await store.send(.requested(.full)) { $0.stage = .full }
    await store.send(.dragBegan) { $0.dragTarget = .full }
    await store.send(.requestDocked)
    #expect(log.value.isEmpty)
  }

  /// A keyboard rising (a field the card doesn't cover, a sheet's search)
  /// would bury Mute and End at the screen's foot: the call shrinks to the
  /// orb, quietly, but never under a finger mid-drag.
  @Test func aKeyboardRisingShrinksTheCallToTheOrb() async {
    let log = LockIsolated<[String]>([])
    let store = store(.init(stage: .card), log: log)
    await store.send(.keyboardRose) { $0.stage = .orb }
    await store.send(.keyboardRose)
    await store.send(.requested(.full)) { $0.stage = .full }
    await store.send(.keyboardRose) { $0.stage = .orb }
    await store.send(.requested(.card)) { $0.stage = .card }
    await store.send(.dragBegan) { $0.dragTarget = .card }
    await store.send(.keyboardRose)
    #expect(log.value.isEmpty)
  }

  /// The sheet always covers the composer; the card only where it stands
  /// over the composer's span, so on a wide screen the composer beside it
  /// stays. Unmeasured, it's taken to cover.
  @Test func theCardCoversTheComposerOnlyWhereItOverlapsIt() {
    let phone = CGRect(x: 12, y: 860, width: 416, height: 60)
    let card = CGRect(x: 12, y: 384, width: 416, height: 560)
    #expect(!FloatingCallStage.orb.covers(composer: phone, card: card))
    #expect(FloatingCallStage.card.covers(composer: phone, card: card))
    #expect(FloatingCallStage.full.covers(composer: phone, card: card))
    // iPad landscape: a centred column, the card at the trailing edge past it.
    let column = CGRect(x: 300, y: 950, width: 560, height: 60)
    let trailing = CGRect(x: 1366 - 12 - 416, y: 500, width: 416, height: 560)
    #expect(!FloatingCallStage.card.covers(composer: column, card: trailing))
    #expect(FloatingCallStage.full.covers(composer: column, card: trailing))
    let leading = CGRect(x: 12, y: 500, width: 416, height: 560)
    #expect(FloatingCallStage.card.covers(composer: column, card: leading))
    #expect(FloatingCallStage.card.covers(composer: nil, card: trailing))
    #expect(FloatingCallStage.card.covers(composer: column, card: nil))
  }

  /// Beside an iPad's sidebar the composer's column sits off the screen's
  /// centre: the overlap check still gets it (the orb's rest keeps only a
  /// centred composer), so a card at the far edge leaves it showing.
  @Test func anOffCentreComposerColumnStillCountsForTheCover() {
    let center = FloatingCallCenter()
    center.screenWidth = 1180
    let column = CGRect(x: 200, y: 760, width: 520, height: 60)
    center.noteComposer(column)
    center.noteComposerColumn(column)
    #expect(center.composer == nil)
    #expect(center.composerColumn == column)
    let trailing = CGRect(x: 1180 - 12 - 416, y: 240, width: 416, height: 560)
    #expect(!FloatingCallStage.card.covers(composer: center.composerColumn, card: trailing))
    let leading = CGRect(x: 12, y: 240, width: 416, height: 560)
    #expect(FloatingCallStage.card.covers(composer: center.composerColumn, card: leading))
    center.noteComposerColumn(.zero)
    #expect(center.composerColumn == column)
  }

  /// A docked request shrinks the call whenever another one docks (a switch
  /// between two waiting sessions, a subagent popped back, a queued request
  /// replacing the answered one), but only on the screen that's showing.
  @Test func eachRequestDockingOnTheShowingScreenShrinksTheCall() {
    let first = SessionFeature.State.TaskIdentity(serverID: "s", visit: 1, sessionID: "ses_1")
    let dock = RequestDockCall(identity: first, requestID: "req_1", isCovered: false, docksRequest: true)
    #expect(dock.shrinksCall)
    var other = dock
    other.identity.sessionID = "ses_2"
    #expect(other != dock && other.shrinksCall)
    var replaced = dock
    replaced.requestID = "req_2"
    #expect(replaced != dock && replaced.shrinksCall)
    var covered = dock
    covered.isCovered = true
    #expect(!covered.shrinksCall)
    var answered = dock
    answered.docksRequest = false
    #expect(!answered.shrinksCall)
  }

  @Test func theCallKeepsItsStage() async {
    let log = LockIsolated<[String]>([])
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.haptics = .recording(log)
    }
    await store.send(.floatingStage(.orbTapped)) { $0.floatingStage.stage = .card }
    await store.send(.floatingStage(.dragBegan)) { $0.floatingStage.dragTarget = .card }
    await store.send(.floatingStage(.dragEnded(.full))) {
      $0.floatingStage.dragTarget = nil
      $0.floatingStage.stage = .full
    }
    #expect(log.value == ["tap", "snap"])
  }

  // MARK: Geometry

  private let geometry = FloatingCallStageGeometry(
    screen: CGSize(width: 440, height: 956),
    rest: CGRect(x: 440 - 18 - 64, y: 800 - 64, width: 64, height: 64),
    low: 800,
    card: CGSize(width: 416, height: 440),
    fullTop: 70
  )

  @Test func theShapeIsTheOrbTheCardAndTheSheet() {
    #expect(geometry.frame(at: 0) == geometry.rest)
    #expect(geometry.frame(at: 1) == CGRect(x: 12, y: 360, width: 416, height: 440))
    // Its foot runs past the screen's bottom edge, out of sight.
    #expect(geometry.frame(at: 2) == CGRect(x: 0, y: 70, width: 440, height: 956 + 48 - 70))
    #expect(geometry.visible(geometry.frame(at: 2)) == CGRect(x: 0, y: 70, width: 440, height: 956 - 70))
    #expect(geometry.tops == [736, 360, 70])
  }

  @Test func growingFromTheOrbTheWidthLeads() {
    let half = geometry.frame(at: 0.5)
    // Three quarters of the way across, half of the way up.
    #expect(abs(half.width - (64 + (416 - 64) * 0.75)) < 0.001)
    #expect(abs(half.height - (64 + (440 - 64) * 0.5)) < 0.001)
    #expect(half.maxY == 800)
    #expect(abs(half.maxX - (422 + (428 - 422) * 0.75)) < 0.001)
  }

  @Test func theFingerHoldsTheTopEdgeAndPastTheTopItRubberBands() {
    for progress in stride(from: 0.0, through: 2.0, by: 0.25) {
      let lift = geometry.lift(at: progress)
      #expect(abs(geometry.progress(atLift: lift) - progress) < 0.0001)
      // With the orb resting below the card, the travel is the top edge's.
      #expect(abs(geometry.frame(at: progress).minY - (736 - lift)) < 0.0001)
    }
    let over = geometry.progress(atLift: 736 - 70 + 200)
    #expect(over > 2)
    // 200 pt past the top moves the sheet only about 52 pt.
    #expect(abs(70 - geometry.frame(at: over).minY - 52.4) < 0.5)
    // A finger catching it there holds it where it's drawn.
    #expect(abs(geometry.lift(at: over) - (736 - 70 + 200)) < 0.01)
    #expect(abs(geometry.progress(atLift: geometry.lift(at: over)) - over) < 0.0001)
    #expect(geometry.progress(atLift: -100) == 0)
  }

  @Test func anOrbCarriedAboveTheCardsTopStillFollowsTheFinger() {
    // Dragged up to rest above where the card's top would be.
    var high = geometry
    high.rest = CGRect(x: 358, y: 200, width: 64, height: 64)
    #expect(high.tops[0] < high.tops[1])
    // Every point of travel up moves the shape on, never back, never a jump.
    var last: CGFloat = 0
    for lift in stride(from: CGFloat(0), through: 600, by: 2) {
      let progress = high.progress(atLift: lift)
      #expect(progress >= last)
      #expect(progress - last < 0.05)
      last = progress
    }
    #expect(high.progress(atLift: 1) < 0.02)
    // Let go a little way up: back to the orb, not on to the sheet.
    #expect(high.settle(progress: high.progress(atLift: 30), velocity: 0).stage == .orb)
    #expect(high.settle(progress: high.progress(atLift: 100), velocity: 0).stage == .card)
  }

  @Test func cornersRoundAsTheOrbThenSquareAtTheSheetsFoot() {
    let orb = geometry.radii(of: geometry.frame(at: 0))
    #expect(orb.top == 32 && orb.bottom == 32)
    let card = geometry.radii(of: geometry.frame(at: 1))
    #expect(card.top == 36 && card.bottom == 36)
    let sheet = geometry.radii(of: geometry.frame(at: 2))
    #expect(sheet.top == 38 && sheet.bottom == 0)
  }

  @Test func theBloomFillsTheOrbThenSettlesAtTheTop() {
    let orb = geometry.bloom(in: geometry.frame(at: 0))
    #expect(orb.center == CGPoint(x: geometry.rest.midX, y: geometry.rest.midY))
    #expect(orb.radius == 32)
    let card = geometry.bloom(in: geometry.frame(at: 1))
    #expect(card.center.y == 360 + 166 && card.radius == 96)
    let sheet = geometry.bloom(in: geometry.frame(at: 2))
    #expect(sheet.center.y == 70 + 150 && sheet.radius == 76)
  }

  @Test func aReleaseSettlesOnTheNearestStageAndAFlickSkipsAhead() {
    // Let go just past halfway to the card, still: the card.
    #expect(geometry.settle(progress: 0.55, velocity: 0).stage == .card)
    #expect(geometry.settle(progress: 0.3, velocity: 0).stage == .orb)
    // A flick up from just above the orb carries on to the card.
    #expect(geometry.settle(progress: 0.1, velocity: -600).stage == .card)
    // A flick down from just below the sheet steps back to the card, not the orb.
    #expect(geometry.settle(progress: 1.9, velocity: 600).stage == .card)
    // A hard fling from the card reaches the orb.
    #expect(geometry.settle(progress: 1, velocity: 4000).stage == .orb)
    // The finger's speed carries into the spring, in stages a second.
    let carried = geometry.settle(progress: 0.5, velocity: -376)
    #expect(abs(carried.velocity - 1) < 0.001)
  }

  @Test func theCardStaysOnTheScreenAndOnTheOrbsSide() {
    var narrow = geometry
    narrow.screen = CGSize(width: 375, height: 667)
    narrow.low = 560
    narrow.rest = CGRect(x: 18, y: 496, width: 64, height: 64)
    narrow.trailing = false
    let card = narrow.cardFrame
    #expect(card.minX == 12 && card.width == 375 - 24)
    #expect(card.minY >= narrow.fullTop + 40)
    #expect(card.maxY == 560)
  }

  /// A docked request is part of the composer's frame, so the card stands
  /// above it, shorter if it must.
  @Test func theCardStandsAboveADockedRequest() {
    var docked = geometry
    docked.low -= 300
    let card = docked.cardFrame
    #expect(card.maxY == docked.low)
    #expect(card.minY >= docked.fullTop + 40)
  }
}

/// Each scene's floating window keeps its own touches and call: another
/// scene closing leaves them alone.
@MainActor
struct FloatingCallWindowTests {
  @Test func aSceneClosingLeavesAnotherScenesCall() {
    let center = FloatingCallCenter()
    let calling = NSObject(), other = NSObject()
    center.noteCall(true, in: ObjectIdentifier(calling))
    // Another scene opening without a call, then closing.
    center.noteCall(false, in: ObjectIdentifier(other))
    #expect(center.hasCall)
    center.noteCall(false, in: ObjectIdentifier(calling))
    #expect(!center.hasCall)
  }

  @Test func eachWindowTakesTouchesOnlyOnItsOwnOrb() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let surviving = FloatingCallWindowContent(), closing = FloatingCallWindowContent()
    let windows = [surviving, closing].map { content in
      let window = FloatingCallWindow(windowScene: scene, content: content)
      window.rootViewController = UIViewController()
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
      window.isHidden = false
      return window
    }
    defer { windows.forEach { $0.isHidden = true } }
    let orb = CGRect(x: 358, y: 736, width: 64, height: 64)
    surviving.touchArea = .frame(orb)
    closing.touchArea = .frame(orb)
    // The other scene's orb goes away.
    closing.touchArea = .none
    #expect(windows[0].hitTest(CGPoint(x: orb.midX, y: orb.midY), with: nil) != nil)
    #expect(windows[0].hitTest(CGPoint(x: 20, y: 400), with: nil) == nil)
    #expect(windows[1].hitTest(CGPoint(x: orb.midX, y: orb.midY), with: nil) == nil)
  }
}

/// Lift and Spin Up (D-144): out of the call button into the orb, and the
/// hang-up back into it, frame by frame.
@MainActor
struct FloatingCallConnectTests {
  private let geometry = FloatingCallStageGeometry(
    screen: CGSize(width: 440, height: 956),
    rest: CGRect(x: 440 - 18 - 64, y: 800 - 64, width: 64, height: 64),
    low: 800,
    card: CGSize(width: 416, height: 440),
    fullTop: 70
  )

  /// The call button on a 440 × 956 screen, and the orb's rest above it.
  private let callButton = CGRect(x: 440 - 40 - 17, y: 956 - 68 - 17, width: 34, height: 34)
  private let orbRest = CGRect(x: 440 - 18 - 64, y: 956 - 94 - 12 - 64, width: 64, height: 64)

  /// One drawn frame: the shape, how much of it shows, and the spin's speed.
  private struct Drawn { var time: Double, frame: CGRect, alpha: CGFloat, spin: Double }

  /// Fails on any frame where nothing is drawn, or where the shape's
  /// position or size or the spin's speed jumps: faster than `speed`
  /// points a second, or the spin's speed changing faster than `spinning`
  /// radians a second per second.
  private func expectContinuous(_ frames: [Drawn], speed: CGFloat = 3000, spinning: Double = 400, _ what: String) {
    for frame in frames {
      #expect(frame.alpha > 0.99 && frame.frame.width >= 1 && frame.frame.height >= 1, "\(what): drawn at \(frame.time)")
    }
    for (a, b) in zip(frames, frames.dropFirst()) {
      let dt = CGFloat(max(1e-6, b.time - a.time))
      let moved = max(hypot(b.frame.midX - a.frame.midX, b.frame.midY - a.frame.midY), abs(b.frame.width - a.frame.width), abs(b.frame.height - a.frame.height))
      #expect(moved / dt < speed, "\(what): no jump at \(b.time) (\(moved) pt)")
      #expect(abs(b.spin - a.spin) / Double(dt) < spinning, "\(what): the spin's speed carries on at \(b.time)")
    }
  }

  /// The lift from the press, at `hz`, until `until` seconds or it rests.
  private func lift(hz: Double = 120, until: Double = 2, connectAt: Double? = nil) -> (motion: FloatingCallConnectMotion, frames: [Drawn]) {
    let motion = FloatingCallConnectMotion()
    let rest = orbRest
    motion.start(from: callButton, rest: { rest }, at: 0, runs: false)
    var frames = [Drawn(time: 0, frame: motion.frame!, alpha: 1, spin: motion.spin!.sample(at: 0).rate)]
    var t = 0.0
    while t < until {
      t += 1 / hz
      if let connectAt, t - 1 / hz < connectAt, t >= connectAt { motion.connected(at: t, reduceMotion: false, runs: false) }
      _ = motion.step(to: t)
      frames.append(Drawn(time: t, frame: motion.frame ?? rest, alpha: 1, spin: motion.spin!.sample(at: t).rate))
    }
    return (motion, frames)
  }

  @Test func theOrbStartsAsTheCallButtonAndLiftsPastItsRestIntoIt() {
    let (motion, frames) = lift()
    #expect(frames[0].frame == callButton, "It starts exactly as the call button")
    #expect(frames.contains { $0.frame.midY < orbRest.midY - 1 }, "It lifts a little past its rest")
    expectContinuous(frames, "Lifting")
    #expect(motion.frame == nil && frames.last!.frame == orbRest, "It settles exactly on its rest and hands over")
    #expect(motion.button == 0, "The white button has given way to the spinner")
  }

  @Test func theGlyphStartsTheSpinThatSpeedsUpAndCarriesOnIntoTheSwirl() {
    let (motion, frames) = lift(until: 3, connectAt: 1.4)
    #expect(frames[0].spin == 0 && frames[1].spin > 0, "The glyph starts turning on the press")
    let peak = frames.first { $0.time >= 1.4 }!.spin
    #expect(peak > frames.first { $0.time >= 0.1 }!.spin * 2, "It speeds up while connecting")
    expectContinuous(frames, "Spinning")
    #expect(frames.allSatisfy { $0.spin >= 0 }, "It never turns back")
    #expect(frames.last!.spin < peak * 0.01, "Its speed has gone into the live orb's swirl")
    _ = motion
  }

  @Test func connectingAtRestSwellsAndSettlesBackExactly() {
    let motion = FloatingCallConnectMotion()
    let rest = orbRest
    motion.start(from: callButton, rest: { rest }, at: 0, runs: false)
    var t = 0.0
    while motion.frame != nil { t += 1 / 120; _ = motion.step(to: t) }
    motion.connected(at: t, reduceMotion: false, runs: false)
    var widest: CGFloat = 0
    var frames: [Drawn] = []
    while motion.frame != nil {
      t += 1 / 120
      _ = motion.step(to: t)
      widest = max(widest, motion.frame?.width ?? 0)
      frames.append(Drawn(time: t, frame: motion.frame ?? rest, alpha: 1, spin: 0))
    }
    #expect(widest > rest.width * 1.03, "It swells on connect")
    #expect(frames.last!.frame == rest)
    expectContinuous(frames, "Swelling")
  }

  /// Lands from `from` (moving at `velocity`) into a button `target(t)` says
  /// is where it is, frame by frame, until it has landed.
  private func land(from: CGRect, velocity: [CGFloat]?, target: @escaping (Double) -> CGRect) -> [Drawn] {
    let motion = FloatingCallStageMotion()
    var t = 0.0
    motion.land(in: target(0), from: from, velocity: velocity, fades: false, target: { target(t) }, geometry: geometry, reduceMotion: false, runs: false)
    var frames = [Drawn(time: 0, frame: motion.frame(in: geometry), alpha: motion.opacity, spin: 0)]
    while !motion.hasLanded, t < 3 {
      t += 1 / 120
      _ = motion.step(1 / 120)
      frames.append(Drawn(time: t, frame: motion.frame(in: geometry), alpha: motion.opacity, spin: 0))
    }
    #expect(motion.hasLanded)
    return frames
  }

  /// No axis of the shape passes the button's.
  private func expectNeverPasses(_ frames: [Drawn], _ button: (Double) -> CGRect, _ what: String) {
    let axes: [(CGRect) -> CGFloat] = [{ $0.midX }, { $0.midY }, { $0.width }, { $0.height }]
    for axis in axes {
      var side: Bool?
      for frame in frames {
        let away = axis(frame.frame) - axis(button(frame.time))
        guard abs(away) > 0.001 else { continue }
        if let side { #expect(side == (away > 0), "\(what): never past the button at \(frame.time)") }
        side = away > 0
      }
    }
  }

  @Test func hangingUpMidLiftLandsExactlyInTheButtonWithTheSpeedItHas() {
    let motion = FloatingCallConnectMotion()
    let rest = orbRest
    motion.start(from: callButton, rest: { rest }, at: 0, runs: false)
    var t = 0.0
    var before: CGRect?
    while t < 0.25 { t += 1 / 120; before = motion.frame; _ = motion.step(to: t) }
    let flight = motion.hangUp(at: t, reduceMotion: false, runs: false)!
    #expect(motion.frame == nil, "The landing takes the shape")
    let button = callButton
    let frames = land(from: flight.frame, velocity: flight.velocity) { _ in button }
    #expect(frames[0].frame == flight.frame, "It lands from where it is")
    expectContinuous([Drawn(time: -1 / 120, frame: before!, alpha: 1, spin: 0)] + frames, "Hanging up mid-lift")
    #expect(frames[1].frame.midY < frames[0].frame.midY, "It keeps its upward speed for a moment")
    expectNeverPasses(Array(frames.dropFirst(12)), { _ in button }, "Landing")
    #expect(frames.last!.frame == button, "It lands exactly in the button")
  }

  @Test func aHangUpFromTheCardNeverPassesTheButton() {
    let button = callButton
    // Shrinking fast toward the button, faster than a spring could stop in time.
    let frames = land(from: geometry.frame(at: 1), velocity: [400, 6000, -8000, -8000]) { _ in button }
    expectContinuous(frames, speed: 9000, "From the card")
    expectNeverPasses(frames, { _ in button }, "From the card")
    #expect(frames.last!.frame == button)
  }

  @Test func aLandingFollowsTheButtonAsTheKeyboardMovesIt() {
    // The keyboard drops away mid-flight: the button slides 300 pt down.
    let high = callButton.offsetBy(dx: 0, dy: -300), low = callButton
    let button: (Double) -> CGRect = { t in
      let k = min(1, max(0, (t - 0.1) / 0.25))
      return high.offsetBy(dx: 0, dy: 300 * k * k * (3 - 2 * k))
    }
    let frames = land(from: orbRest.offsetBy(dx: 0, dy: -300), velocity: nil, target: button)
    expectContinuous(frames, "Following the button")
    #expect(frames.last!.frame == low, "It lands exactly where the button ends up")
  }

  @Test func hangingUpWindsTheSpinDownOntoAnUprightGlyph() {
    let motion = FloatingCallConnectMotion()
    let rest = orbRest
    motion.start(from: callButton, rest: { rest }, at: 0, runs: false)
    var t = 0.0
    while t < 0.8 { t += 1 / 120; _ = motion.step(to: t) }
    let speed = motion.spin!.sample(at: t).rate
    _ = motion.hangUp(at: t, reduceMotion: false, runs: false)
    var rates = [speed]
    var angle = motion.glyphAngle
    while motion.step(to: t + 1 / 120) == .continue, t < 3 {
      t += 1 / 120
      #expect(motion.glyphAngle >= angle, "It never turns back")
      angle = motion.glyphAngle
      rates.append(motion.spin!.sample(at: t).rate)
    }
    for (a, b) in zip(rates, rates.dropFirst()) { #expect(abs(b - a) * 120 < 700, "No jump in its speed") }
    let turns = motion.glyphAngle / (2 * .pi)
    #expect(abs(turns - turns.rounded()) < 1e-9, "Upright at a whole turn")
    #expect(t < 2, "Settled soon after it lands")
  }
}
