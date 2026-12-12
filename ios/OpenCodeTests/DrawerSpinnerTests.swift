import Testing
import UIKit
@testable import OpenCode

/// The drawer's Working ring and Server Flow's placeholder sweep keep moving
/// (`RenderServerLoop`): back in a window, through cell reuse (UIKit strips
/// the loop and the busy flag doesn't change), after the app was suspended
/// (Core Animation can drop a loop or leave it attached but still), and
/// never under Reduce Motion.
@MainActor
struct DrawerSpinnerTests {
  private let actions = DrawerListRowActions(
    select: {}, pressed: {}, menu: { UIMenu(children: []) }, beginDrag: { _, _ in }, lifted: { _ in },
    togglePin: {}, toggleRead: {}, toggleMute: {}, toggleHidden: {}, archive: {}, delete: {}, movePinUp: {}, movePinDown: {}
  )

  private func row(_ indicator: HomeFeature.State.Indicator, reducedMotion: Bool = false) -> DrawerListRow {
    DrawerListRow(
      session: OpenCodeSession(id: "ses_spinner", title: "Spinner", projectID: "project", directory: "/work", updatedAt: .now),
      isPinnedSection: false, selected: false, indicator: indicator, muted: false, unread: false, isLifted: false,
      time: "Now", project: nil,
      server: OpenCodeServer(url: "https://fixture.invalid", username: "", password: ""),
      reducedMotion: reducedMotion, increasedContrast: false, style: DrawerListStyle()
    )
  }

  private func withWindow(_ body: (UIView) throws -> Void) throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    try body(root.view)
  }

  private func resumeScene() {
    let scene = UIApplication.shared.connectedScenes.first
    NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
  }

  private func spin(_ ring: DrawerListActivityRing) -> CAAnimation? {
    ring.layer.animation(forKey: "spin")
  }

  private func findRing(in cell: DrawerListSessionCell) throws -> DrawerListActivityRing {
    var stack: [UIView] = [cell]
    while let view = stack.popLast() {
      if let ring = view as? DrawerListActivityRing { return ring }
      stack += view.subviews
    }
    throw RingMissing()
  }

  private struct RingMissing: Error {}

  @Test func theRingTurnsOnlyInAWindow() throws {
    try withWindow { host in
      let ring = DrawerListActivityRing(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
      ring.isSpinning = true
      #expect(spin(ring) == nil, "Nothing turns off screen")
      host.addSubview(ring)
      let turn = try #require(spin(ring) as? CABasicAnimation)
      #expect(turn.repeatCount == .infinity)
      #expect(turn.isRemovedOnCompletion == false)
      ring.removeFromSuperview()
      #expect(spin(ring) == nil)
      host.addSubview(ring)
      #expect(spin(ring) != nil, "Back in a window, it turns again")
      ring.isSpinning = false
      #expect(spin(ring) == nil)
    }
  }

  /// A suspension can drop the loop, or leave it on the layer without
  /// moving: coming back to the foreground puts a fresh copy on either way.
  @Test func theRingTurnsAgainAfterTheAppComesBack() throws {
    try withWindow { host in
      let ring = DrawerListActivityRing(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
      host.addSubview(ring)
      ring.isSpinning = true
      let stalled = try #require(spin(ring))
      resumeScene()
      let fresh = try #require(spin(ring))
      #expect(fresh !== stalled, "An attached loop isn't trusted to be moving")

      ring.layer.removeAllAnimations()
      resumeScene()
      #expect(spin(ring) != nil, "A dropped loop comes back")

      ring.isSpinning = false
      resumeScene()
      #expect(spin(ring) == nil, "A ring that shouldn't turn stays still")
    }
  }

  /// Fresh copies are phase-locked to the layer's clock, so putting one on
  /// never jumps the ring, and every ring turns in step.
  @Test func aFreshCopyLandsWhereTheOldOneWas() throws {
    try withWindow { host in
      let ring = DrawerListActivityRing(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
      host.addSubview(ring)
      ring.isSpinning = true
      let turn = try #require(spin(ring))
      let now = ring.layer.convertTime(CACurrentMediaTime(), from: nil)
      let expected = now.truncatingRemainder(dividingBy: turn.duration)
      let drift = abs(turn.timeOffset - expected)
      #expect(min(drift, turn.duration - drift) < 0.05, "Phase \(turn.timeOffset) vs clock \(expected)")
    }
  }

  @Test func aReusedRowKeepsItsRingTurning() throws {
    try withWindow { host in
      let style = DrawerListStyle()
      let cell = DrawerListSessionCell(frame: CGRect(x: 0, y: 0, width: 300, height: style.rowHeight + style.row.rowGap))
      cell.configure(row(.running), actions: actions, pinDrag: nil, iconClient: ProjectIconClient())
      host.addSubview(cell)
      let ring = try findRing(in: cell)
      #expect(spin(ring) != nil)

      // UIKit's reuse takes the loop off; the row it's reused for is busy
      // too, so the ring's flag is set to what it already was.
      cell.prepareForReuse()
      #expect(spin(ring) == nil, "UIKit's prepareForReuse strips layer animations")
      cell.configure(row(.running), actions: actions, pinDrag: nil, iconClient: ProjectIconClient())
      #expect(spin(ring) != nil, "Reused for another busy row, it turns again")

      cell.configure(row(.unread), actions: actions, pinDrag: nil, iconClient: ProjectIconClient())
      #expect(spin(ring) == nil)
      cell.configure(row(.running), actions: actions, pinDrag: nil, iconClient: ProjectIconClient())
      #expect(spin(ring) != nil, "Busy again")

      cell.configure(row(.running, reducedMotion: true), actions: actions, pinDrag: nil, iconClient: ProjectIconClient())
      #expect(spin(ring) == nil, "Still under Reduce Motion")
      resumeScene()
      #expect(spin(ring) == nil, "Coming back doesn't start it under Reduce Motion")
    }
  }

  @Test func theServerFlowSweepComesBackToo() throws {
    try withWindow { host in
      let style = DrawerListStyle()
      let cell = DrawerListGhostCell(frame: CGRect(x: 0, y: 0, width: 300, height: style.rowHeight + style.row.rowGap))
      cell.configure(index: 0, style: style, reducedMotion: false)
      host.addSubview(cell)
      cell.layoutIfNeeded()
      let sweep = try #require(cell.contentView.subviews.first?.layer.sublayers?.first)
      let stalled = try #require(sweep.animation(forKey: "sweep") as? CABasicAnimation)
      #expect(stalled.isRemovedOnCompletion == false, "Suspension doesn't take it off")
      resumeScene()
      #expect(sweep.animation(forKey: "sweep") !== stalled)

      cell.prepareForReuse()
      cell.configure(index: 1, style: style, reducedMotion: false)
      cell.layoutIfNeeded()
      #expect(sweep.animation(forKey: "sweep") != nil, "A reused placeholder sweeps again")

      cell.configure(index: 0, style: style, reducedMotion: true)
      cell.layoutIfNeeded()
      #expect(sweep.animation(forKey: "sweep") == nil, "Held under Reduce Motion")
    }
  }
}
