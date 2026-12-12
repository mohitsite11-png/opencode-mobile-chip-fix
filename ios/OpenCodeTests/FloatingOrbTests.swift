import ComposableArchitecture
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Living Orb's floating orb: its looks, what a touch on it was, how it
/// drifts and rests, and its surface's bounds and lifetime.
@MainActor
@Suite(.serialized)
struct FloatingOrbTests {
  @Test func stylePresetsSwitchBetweenTheOrbAndTheCapsule() {
    let presets = FloatingCallTunables.styles
    #expect(presets.key == "call.float.style")
    #expect(presets.group == "call")
    #expect(presets.presets.map(\.name) == ["Orb", "Capsule with End"])
    // The first is what ships: the orb, at its default.
    #expect(presets.changes(applying: 0)["call.float.kind"] == .some(nil))
    #expect(presets.changes(applying: 1)["call.float.kind"] == .some(.choice("capsule")))
    #expect(FloatingCallTunables.style.defaultValue == .orb)
  }

  /// Floaty (D-147): only a tap expands. Anything that moved past the slop,
  /// or was held past the tap's time, is a drag however it went, and a tap
  /// on a drifting orb only catches it.
  @Test func onlyATapExpandsTheOrb() {
    #expect(FloatingCallTouch(travel: 3, duration: 0.1, wasMoving: false, slop: 10, time: 0.3) == .tap)
    #expect(FloatingCallTouch(travel: 3, duration: 0.1, wasMoving: true, slop: 10, time: 0.3) == .caught)
    // An upward drag (what grew the card before) is a drag, short or long.
    for travel: CGFloat in [10, 24, 60, 300] {
      for duration: TimeInterval in [0.05, 0.2, 0.8] {
        #expect(FloatingCallTouch(travel: travel, duration: duration, wasMoving: false, slop: 10, time: 0.3) == .drag)
      }
    }
    // Pressed and held still: it moved nowhere, and doesn't expand.
    #expect(FloatingCallTouch(travel: 2, duration: 0.6, wasMoving: false, slop: 10, time: 0.3) == .drag)
  }

  /// A hard fling into a corner drifts on, slows, and rests inside the
  /// keep-outs: past the edge only briefly and never off screen, eased back
  /// by the soft spring rather than stopped dead at it.
  @Test func aFlingRestsInBounds() {
    let bounds = CGRect(x: 60, y: 168, width: 282, height: 520)
    // The orb's centre on a 402 pt wide screen, 44 pt in from each edge.
    let reach = CGRect(x: 44, y: 128, width: 314, height: 600)
    for velocity in [CGVector(dx: -6000, dy: -6000), CGVector(dx: 4000, dy: 900), CGVector(dx: 0, dy: 5000), CGVector(dx: 300, dy: -200)] {
      var drift = FloatingCallDrift(position: CGPoint(x: 300, y: 600), velocity: velocity, friction: 3.2, edgeDuration: 0.4, edgeBounce: 0)
      var rested = false
      var farthest: CGFloat = 0
      var steps = 0
      while !rested, steps < 120 * 6 {
        rested = drift.step(1 / 120, in: bounds, reach: reach)
        #expect(reach.insetBy(dx: -0.5, dy: -0.5).contains(drift.position), "\(velocity) stays on screen")
        let outX = max(bounds.minX - drift.position.x, drift.position.x - bounds.maxX, 0)
        let outY = max(bounds.minY - drift.position.y, drift.position.y - bounds.maxY, 0)
        farthest = max(farthest, outX, outY)
        steps += 1
      }
      #expect(rested, "\(velocity) came to rest")
      #expect(bounds.insetBy(dx: -0.01, dy: -0.01).contains(drift.position), "\(velocity) rests inside the keep-outs")
      if velocity.dx == -6000 { #expect(farthest > 4, "a hard fling runs a little past the edge and eases back, not a hard stop") }
    }
    // A gentle push glides on with friction, well past where it was let go.
    var gentle = FloatingCallDrift(position: CGPoint(x: 200, y: 400), velocity: CGVector(dx: 0, dy: -300), friction: 3.2, edgeDuration: 0.4, edgeBounce: 0)
    while !gentle.step(1 / 120, in: bounds) {}
    #expect(abs(gentle.position.y - (400 - 300 / 3.2)) < 2, "it coasts speed ÷ friction")
  }

  /// Let go outside the keep-outs (a keyboard raised the composer under it),
  /// it eases back in without passing the edge.
  @Test func theSoftEdgeEasesItBackIn() {
    let bounds = CGRect(x: 60, y: 168, width: 282, height: 300)
    var drift = FloatingCallDrift(position: CGPoint(x: 342, y: 560), friction: 3.2, edgeDuration: 0.4, edgeBounce: 0)
    var last = drift.position.y
    while !drift.step(1 / 120, in: bounds) {
      #expect(drift.position.y <= last + 0.001, "it only moves back in")
      #expect(drift.position.y >= bounds.maxY - 0.5, "it never overshoots into the space")
      last = drift.position.y
    }
    #expect(abs(drift.position.y - bounds.maxY) < 0.06)
  }

  /// Grabbed mid-drift, it stops dead under the finger: no more drift, and
  /// it doesn't rest anywhere until it's let go again.
  @Test func aFingerCatchesItMidDrift() {
    let motion = FloatingCallFloatMotion()
    let bounds = CGRect(x: 60, y: 168, width: 282, height: 520)
    var rested: [CGPoint] = []
    motion.hold(at: CGPoint(x: 300, y: 600))
    motion.release(velocity: CGVector(dx: -2000, dy: -1500), bounds: { (bounds, bounds.insetBy(dx: -40, dy: -40)) }, reduceMotion: false) { rested.append($0) }
    for _ in 0..<12 { _ = motion.step(1 / 120) }
    let flying = motion.position
    #expect(flying != nil && flying!.x < 300, "it drifts with the throw")
    #expect(hypot(motion.velocity.dx, motion.velocity.dy) > 120, "still fast enough that a tap only catches it")

    motion.hold(at: flying!)
    #expect(motion.isHeld)
    #expect(motion.velocity == .zero)
    #expect(motion.step(1 / 120) == .stop)
    #expect(motion.position == flying, "held, it stays under the finger")
    motion.move(to: CGPoint(x: 120, y: 300))
    #expect(motion.position == CGPoint(x: 120, y: 300))
    #expect(rested.isEmpty, "caught, it never rested where the throw was heading")

    motion.release(velocity: .zero, bounds: { (bounds, bounds) }, reduceMotion: false) { rested.append($0) }
    #expect(motion.step(1 / 120) == .stop)
    #expect(rested == [CGPoint(x: 120, y: 300)], "let go inside, it rests where it was put")
    #expect(motion.position == nil)
    motion.stop()
  }

  @Test func theOrbRestsAboveTheComposerOnlyWhileTheCardIsAtRest() {
    let center = FloatingCallCenter()
    center.screenWidth = 440
    let resting = CGRect(x: 20, y: 860, width: 400, height: 56)
    center.noteComposer(resting)
    #expect(center.composer == resting)
    // The card sliding with the drawer moves the composer: the orb stays put.
    center.noteComposer(resting.offsetBy(dx: 180, dy: 0))
    #expect(center.composer == resting)
    // The keyboard raising it is a new rest.
    let raised = resting.offsetBy(dx: 0, dy: -340)
    center.noteComposer(raised)
    #expect(center.composer == raised)
    // Beside an iPad's sidebar the composer stands off-centre and stays.
    let column = CGRect(x: 400, y: 1100, width: 600, height: 56)
    center.screenWidth = 1180
    center.noteComposer(column)
    #expect(center.composer == raised)
    center.noteComposer(column, besideSidebar: true)
    #expect(center.composer == column)
  }

  /// The transcript ends above wherever the orb actually rests over the
  /// composer's column, and makes no room beside it or well above it.
  @Test func theTranscriptMakesRoomForTheOrbWhereItRests() {
    let composer = CGRect(x: 0, y: 800, width: 440, height: 60)
    let gap: CGFloat = 12
    let size: CGFloat = 56
    let rest = CGRect(x: 360, y: 800 - gap - size, width: size, height: size)
    #expect(FloatingCallRestArea.clearance(orb: rest, composer: composer, gap: gap) == size + gap, "At rest: its size and the gap")
    let nudged = rest.offsetBy(dx: 0, dy: -30)
    #expect(FloatingCallRestArea.clearance(orb: nudged, composer: composer, gap: gap) == size + gap + 30, "Nudged up: all of it")
    let keyboard = composer.offsetBy(dx: 0, dy: -300)
    #expect(FloatingCallRestArea.clearance(orb: rest.offsetBy(dx: 0, dy: -300), composer: keyboard, gap: gap) == size + gap, "Over a keyboard")
    #expect(FloatingCallRestArea.clearance(orb: rest.offsetBy(dx: 0, dy: -400), composer: composer, gap: gap) == 0, "Dragged up over the transcript")
    let wide = CGRect(x: 300, y: 800, width: 600, height: 60)
    #expect(FloatingCallRestArea.clearance(orb: rest.offsetBy(dx: 600, dy: 0), composer: wide, gap: gap) == 0, "Beside the column")
    #expect(FloatingCallRestArea.clearance(orb: .zero, composer: composer, gap: gap) == 0)
  }

  /// The session works the orb's rest out from its own composer in the
  /// same pass, so the room holds as the keyboard rises or falls and the
  /// composer grows, rather than reading a rest the window hasn't moved yet
  /// (it swung 68 → 0 → 68).
  @Test func theRoomHoldsAsTheComposerMoves() {
    let center = FloatingCallCenter()
    let gap = FloatingCallTunables.composerGap.value
    let size: CGFloat = 56
    center.orbLayout = FloatingCallOrbLayout(
      screen: CGSize(width: 440, height: 956),
      safeArea: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0),
      size: CGSize(width: size, height: size)
    )
    func room(composerTop: CGFloat, height: CGFloat = 60) -> CGFloat {
      let composer = CGRect(x: 0, y: composerTop, width: 440, height: height)
      guard let orb = center.restingOrb(composerTop: composerTop) else { return -1 }
      return FloatingCallRestArea.clearance(orb: orb, composer: composer, gap: gap)
    }
    // At rest, the keyboard rising, the composer growing, the keyboard falling.
    for (top, height) in [(862, 60), (520, 60), (440, 140), (862, 60)] as [(CGFloat, CGFloat)] {
      #expect(room(composerTop: top, height: height) == size + gap, "Composer top \(top)")
    }
    // Dragged just above the composer, it holds there as the composer rises
    // into it, and the room follows the orb.
    center.place = FloatingCallPlace(x: 380, y: 862 - gap - size / 2 - 10)
    #expect(room(composerTop: 862) == size + gap + 10)
    #expect(room(composerTop: 520) == size + gap, "Pushed up by the keyboard: it rests on the composer")
    // No call window: no room.
    center.orbLayout = nil
    #expect(center.restingOrb(composerTop: 862) == nil)
  }
}

/// The surface's motion reads the screen as it is each frame, and lets go
/// of the surface when the call is over.
@MainActor
@Suite(.serialized)
struct FloatingOrbSurfaceTests {
  private let orb = CGSize(width: 64, height: 64)
  private let portrait = (screen: CGSize(width: 440, height: 956), safeArea: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0))
  private let landscape = (screen: CGSize(width: 956, height: 440), safeArea: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62))

  private func area(_ layout: FloatingCallLayout) -> FloatingCallRestArea {
    FloatingCallRestArea(screen: layout.screen, safeArea: layout.safeArea, composerTop: layout.screen.height - 100, size: orb)
  }

  /// A keyboard the composer doesn't ride (the drawer's search) would hide
  /// the orb resting above the composer: it rests above the keyboard, and
  /// back down once the keyboard has gone. The composer's own keyboard,
  /// which raises the composer above it, changes nothing.
  @Test func theOrbRestsAboveAKeyboardTheComposerDoesntRide() {
    let gap = FloatingCallTunables.composerGap.value
    var area = FloatingCallRestArea(screen: portrait.screen, safeArea: portrait.safeArea, composerTop: 850, size: orb)
    let rested = area.frame(at: FloatingCallPlace())
    #expect(rested.maxY == 850 - gap)
    area.keyboardTop = 620
    let raised = area.frame(at: FloatingCallPlace())
    #expect(raised.maxY == 620 - gap)
    #expect(raised.midX == rested.midX)
    // Dragged low, it still clears the keyboard.
    #expect(area.frame(at: FloatingCallPlace(x: 100, y: 900)).maxY <= 620 - gap)
    // Raised by its keyboard, the composer already sits above it.
    area.composerTop = 560
    #expect(area.frame(at: FloatingCallPlace()).maxY == 560 - gap)
    area.composerTop = 850
    area.keyboardTop = nil
    #expect(area.frame(at: FloatingCallPlace()) == rested)
  }

  /// Turned to landscape mid-throw, the orb carries on inside the new
  /// screen, not from where it was on the old one, and rests in its keep-outs.
  @Test func aRotationMidDriftKeepsTheOrbOnTheNewScreen() {
    let layout = FloatingCallLayout(screen: portrait.screen, safeArea: portrait.safeArea)
    let motion = FloatingCallFloatMotion()
    var rested: [CGPoint] = []
    motion.hold(at: CGPoint(x: 360, y: 700))
    motion.release(velocity: CGVector(dx: -600, dy: 500), bounds: {
      let now = area(layout)
      return (now.bounds, now.reach)
    }, reduceMotion: false) { rested.append($0) }
    for _ in 0..<6 { _ = motion.step(1 / 120) }
    #expect(motion.position.map { $0.y > 600 } == true, "Still drifting low on the tall screen")

    layout.screen = landscape.screen
    layout.safeArea = landscape.safeArea
    let turned = area(layout)
    motion.clamp(into: turned.reach.union(turned.bounds))
    var steps = 0
    while let position = motion.position, steps < 120 * 6 {
      #expect(turned.reach.insetBy(dx: -0.5, dy: -0.5).contains(position), "On the turned screen at step \(steps)")
      _ = motion.step(1 / 120)
      steps += 1
    }
    #expect(rested.count == 1 && turned.bounds.insetBy(dx: -0.01, dy: -0.01).contains(rested[0]), "It rests inside the turned screen's keep-outs")
  }

  /// Turned mid-lift, the shape lifts into the new screen's rest.
  @Test func aRotationMidLiftLandsOnTheNewRest() {
    let layout = FloatingCallLayout(screen: portrait.screen, safeArea: portrait.safeArea)
    let motion = FloatingCallConnectMotion()
    motion.start(from: CGRect(x: 383, y: 871, width: 34, height: 34), rest: { area(layout).frame(at: FloatingCallPlace()) }, at: 0, runs: false)
    var t = 0.0
    while t < 0.2 { t += 1 / 120; _ = motion.step(to: t) }
    layout.screen = landscape.screen
    layout.safeArea = landscape.safeArea
    var last = motion.frame
    while motion.frame != nil, t < 3 {
      last = motion.frame
      t += 1 / 120
      _ = motion.step(to: t)
    }
    let rest = area(layout).frame(at: FloatingCallPlace())
    #expect(motion.frame == nil, "It settled")
    #expect(CGRect(origin: .zero, size: landscape.screen).contains(rest), "The new rest is on the turned screen")
    #expect(last.map { hypot($0.midX - rest.midX, $0.midY - rest.midY) < 0.5 } == true, "It settled on the new rest")
  }

  @Test func stoppingTheLiftLetsGoOfItsRest() {
    final class Owner {}
    weak var released: Owner?
    let motion = FloatingCallConnectMotion()
    do {
      let owner = Owner()
      released = owner
      motion.start(from: CGRect(x: 0, y: 0, width: 34, height: 34), rest: { _ = owner; return CGRect(x: 100, y: 100, width: 64, height: 64) }, at: 0, runs: false)
    }
    #expect(released != nil)
    motion.stop()
    #expect(released == nil, "Its rest held what made it")
  }

  /// A call's surface, lifted out of the call button or not, and then
  /// gone with its window, lets go of the call. It waits by suspending, not
  /// spinning the run loop: its cancelled tasks finish on the main actor.
  @Test(arguments: [false, true]) func aFinishedCallsSurfaceDeallocates(lifts: Bool) async throws {
    let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
    let session = OpenCodeSession(id: "ses_1", title: "Chat", projectID: "proj_1", directory: "/tmp/demo", updatedAt: .now)
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let center = FloatingCallCenter()
    if lifts {
      center.isDrawerOpen = true
      center.drawerCallButton = CGRect(x: 383, y: 871, width: 34, height: 34)
    }
    weak var released: StoreOf<VoiceFeature>?
    do {
      let store = Store(initialState: VoiceFeature.State(server: server, session: session)) { VoiceFeature() }
      released = store
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
      let host = UIHostingController(rootView: FloatingCallOverlay(store: store).environment(\.floatingCallCenter, center))
      window.addSubview(host.view)
      host.view.frame = window.bounds
      window.isHidden = false
      for _ in 0..<10 {
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(center.screenWidth == 430, "It appeared")
      host.view.removeFromSuperview()
      window.isHidden = true
    }
    for _ in 0..<100 where released != nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(released == nil, "The surface's motion kept the call")
  }
}
