import ComposableArchitecture
import CoreGraphics
import Observation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct ComposerBottomSpacingTests {
  /// Snug ships (p551): the composer 20 pt off a home-indicator phone's edge
  /// and its pills 6 pt above, never past the edge without a home indicator.
  @Test func bottomSpacingShipsSnugAndStopsAtTheScreenEdge() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    ComposerTunables.register(in: store)
    #expect(ComposerTunables.bottomGap.read(store) == -14)
    #expect(ComposerTunables.pillGap.read(store) == 6)
    #expect(ComposerTunables.keyboardGap.read(store) == 8)
    #expect(ComposerTunables.bottomSpacing.matching(store.overrides) == 0)

    store.applyPreset("composer.bottomSpacing", at: 1)
    #expect(ComposerTunables.bottomGap.read(store) == 0 && ComposerTunables.pillGap.read(store) == 10)
    store.applyPreset("composer.bottomSpacing", at: 2)
    #expect(ComposerTunables.bottomGap.read(store) == -18 && ComposerTunables.pillGap.read(store) == 4)
    store.applyPreset("composer.bottomSpacing", at: 0)
    #expect(store.overrides.isEmpty)

    // 34 pt safe area: 20 pt off the edge. None: on the edge, not past it.
    #expect(ComposerTunables.restingBottomGap(-14, windowBottom: 34) == -14)
    #expect(ComposerTunables.restingBottomGap(-14, windowBottom: 0) == 0)
    #expect(ComposerTunables.restingBottomGap(-14, windowBottom: 8) == -8)
    #expect(ComposerTunables.restingBottomGap(12, windowBottom: 0) == 12)
    #expect(ComposerTunables.restingBottomGap(-14, windowBottom: nil) == -14)
  }
}

/// Catch Up's card ignores the window's bottom safe area and keeps its own
/// 12 pt clearance under the composer: Snug's −14 mustn't reach past it
/// (p551). Opening the card into its session lands the composer where the
/// session's rests, 20 pt off the screen's edge.
struct ComposerCatchUpClearanceTests {
  @Test func theCardKeepsItsClearanceAndTheLandingMatchesTheSession() {
    // A session on a 34 pt home-indicator safe area: 20 pt off the edge.
    #expect(ComposerTunables.bottomPadding(keyboard: 0, safeBottom: 34) == -14)
    // In the card (no safe area of its own): on its 12 pt clearance, unclipped.
    let inCard = ComposerTunables.bottomPadding(keyboard: 0, safeBottom: 0)
    #expect(inCard == 0)
    #expect(CatchUpMetrics.composerClearance.bottom + inCard == 12)
    // The keys up: the keyboard gap either way.
    #expect(ComposerTunables.bottomPadding(keyboard: 1, safeBottom: 34) == 8)
    #expect(ComposerTunables.bottomPadding(keyboard: 1, safeBottom: 0) == 8)
    #expect(ComposerTunables.bottomPadding(keyboard: 0.5, safeBottom: 34) == -3)

    // The 68 pt strip is the composer's 56 pt bar over the card's 12 pt clearance.
    let top = CatchUpMetrics.composerLandingTop(screenHeight: 956, safeBottom: 34, stripHeight: 68)
    let landedGlassBottom = top + 68 - CatchUpMetrics.composerClearance.bottom
    #expect(956 - landedGlassBottom == 20)
    // No home indicator: on the screen's edge, as the session's composer rests.
    let flat = CatchUpMetrics.composerLandingTop(screenHeight: 667, safeBottom: 0, stripHeight: 68)
    #expect(667 - (flat + 68 - CatchUpMetrics.composerClearance.bottom) == 0)
  }
}

@MainActor @Observable
private final class PillJump {
  var shown = false
}

/// The pill rows keep the queued pill's whole label, never let Jump to
/// latest cover a pill, and keep their height as it comes and goes (p551).
/// The reported case: 1 shell and 1 queued in a 320 pt phone at the largest
/// accessibility size, where the queued pill and the jump slot don't fit
/// one stacked row.
@MainActor
@Suite(.serialized)
struct ComposerPillRowsFitTests {
  @Test(arguments: [
    (320, DynamicTypeSize.accessibility5, true as Bool?),
    (402, DynamicTypeSize.accessibility5, nil),
    (402, DynamicTypeSize.large, false),
  ] as [(CGFloat, DynamicTypeSize, Bool?)])
  func theQueuedLabelStaysWholeAndTheJumpButtonClearsThePills(screen: CGFloat, size: DynamicTypeSize, stacks: Bool?) async throws {
    let frames = LockIsolated<[String: CGRect]>([:])
    let jump = PillJump()
    func record(_ key: String) -> some ViewModifier {
      GeometryRecord(key: key, frames: frames)
    }
    let queuedLabel = { ComposerPillLabel(title: "1 queued", rolls: true) { Image(systemName: "text.bubble") } }
    let root = VStack(spacing: 0) {
      Spacer(minLength: 0)
      ComposerPillRows(
        hasActivity: true,
        hasQueued: true,
        activity: { BackgroundWorkCapsuleSpace(agents: 0, shells: 1).modifier(record("activity")) },
        activityProbe: { BackgroundWorkCapsuleSpace(agents: 0, shells: 1) },
        call: { EmptyView() },
        queued: { queuedLabel().modifier(record("queued")) },
        queuedProbe: { queuedLabel().environment(\.isRollingNumberSizingOnly, true) },
        rowJump: { JumpToLatestPill(isShown: jump.shown, collapsesSlot: $0) {}.modifier(record("rowJump")) },
        floatingJump: {
          JumpToLatestPill(isShown: jump.shown) {}
            .modifier(record("floatingJump"))
            .offset(y: -(44 + ComposerTunables.pillGap.value))
        }
      )
      .modifier(record("rows"))
      .padding(.horizontal, ComposerTunables.horizontalMargin.value)
      .overlay(alignment: .topLeading) {
        queuedLabel().environment(\.isRollingNumberSizingOnly, true).fixedSize().hidden().modifier(record("ideal"))
      }
    }
    .environment(\.dynamicTypeSize, size)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: screen, height: 500)
    let host = UIHostingController(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    func settle() async throws {
      for _ in 0..<12 {
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
      }
    }
    try await settle()
    let hidden = frames.value
    jump.shown = true
    try await settle()
    let shown = frames.value
    let label = "\(screen) pt, \(size): \(shown)"

    let rows = try #require(shown["rows"]), queued = try #require(shown["queued"]), activity = try #require(shown["activity"])
    let ideal = try #require(shown["ideal"])
    #expect(abs(rows.height - (hidden["rows"]?.height ?? 0)) < 0.5, "Rows keep their height as Jump to latest shows: \(label)")
    #expect(queued.width >= ideal.width - 0.5, "The queued label stays whole: \(label)")
    #expect((hidden["queued"]?.width ?? 0) >= ideal.width - 0.5, "The queued label stays whole: \(label)")
    // The 44 pt target: the jump slot's trailing end in a row, the button floating.
    let target: CGRect
    if let row = shown["rowJump"], row.width > 1 {
      target = CGRect(x: row.maxX - 44, y: row.minY, width: 44, height: 44)
    } else {
      target = try #require(shown["floatingJump"], "Jump to latest shows: \(label)")
    }
    #expect(target.width == 44 && target.height == 44, "\(label)")
    #expect(!target.insetBy(dx: 0.5, dy: 0.5).intersects(queued), "Jump to latest clears the queued pill: \(label)")
    #expect(!target.insetBy(dx: 0.5, dy: 0.5).intersects(activity), "Jump to latest clears background work: \(label)")
    #expect(target.minX >= rows.minX - 0.5 && target.maxX <= rows.maxX + 0.5, "Within the rows: \(label)")
    if let stacks {
      #expect((activity.maxY <= queued.minY) == stacks, "Stacked: \(stacks): \(label)")
    }
  }
}

/// A call's status pill keeps the trailing side (Kit, Nov 26): its edge is
/// the rows' (the composer glass's), beside background work when both fit
/// and under it when they don't, and Jump to latest's closed slot leaves no
/// gap after it.
@MainActor
@Suite(.serialized)
struct ComposerCallPillRowTests {
  @Test(arguments: [
    (402, DynamicTypeSize.large, false),
    (320, DynamicTypeSize.accessibility3, true),
  ] as [(CGFloat, DynamicTypeSize, Bool)])
  func theCallPillKeepsTheTrailingEdge(screen: CGFloat, size: DynamicTypeSize, stacks: Bool) async throws {
    let frames = LockIsolated<[String: CGRect]>([:])
    func record(_ key: String) -> some ViewModifier { GeometryRecord(key: key, frames: frames) }
    let root = VStack(spacing: 0) {
      Spacer(minLength: 0)
      ComposerPillRows(
        hasActivity: true,
        hasCall: true,
        hasQueued: false,
        activity: { BackgroundWorkCapsuleSpace(agents: 1, shells: 2).modifier(record("activity")) },
        activityProbe: { BackgroundWorkCapsuleSpace(agents: 1, shells: 2) },
        call: { VoiceCallStatusCapsule(status: .failed) { _ in }.modifier(record("call")) },
        queued: { EmptyView() },
        queuedProbe: { EmptyView() },
        rowJump: { JumpToLatestPill(isShown: false, collapsesSlot: $0) {} },
        floatingJump: { JumpToLatestPill(isShown: false) {} }
      )
      .modifier(record("rows"))
      .padding(.horizontal, ComposerTunables.horizontalMargin.value)
    }
    .environment(\.dynamicTypeSize, size)

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: screen, height: 500)
    let host = UIHostingController(rootView: root)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for _ in 0..<12 {
      host.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(60))
    }
    let shown = frames.value
    let label = "\(screen) pt, \(size): \(shown)"
    let rows = try #require(shown["rows"]), call = try #require(shown["call"]), activity = try #require(shown["activity"])
    #expect(abs(call.maxX - rows.maxX) < 0.5, "The call pill ends where the rows do: \(label)")
    #expect(abs(activity.minX - rows.minX) < 0.5, "Background work keeps the leading edge: \(label)")
    #expect((activity.maxY <= call.minY) == stacks, "Stacked: \(stacks): \(label)")
  }
}

private struct GeometryRecord: ViewModifier {
  let key: String
  let frames: LockIsolated<[String: CGRect]>
  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
      frames.withValue { $0[key] = frame }
    }
  }
}
