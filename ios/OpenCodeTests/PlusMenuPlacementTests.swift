import CoreGraphics
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor struct PlusMenuPlacementTests {
  @Test func menuFootTracksComposerAcrossTheKeyboardBoundary() {
    let composer = CGRect(x: 10, y: 480, width: 380, height: 100)
    for drop: CGFloat in [-40, 0, 160] {
      let foot = PlusMenuPlacement.foot(composer: composer, screenBottom: 900, keyboardTop: 590, drop: drop)
      #expect(foot == composer.maxY + drop)
      #expect(foot == PlusMenuPlacement.foot(composer: composer, screenBottom: 900, keyboardTop: nil, drop: drop))
    }
  }

  @Test func screenFloorStillBoundsTheMenu() {
    let composer = CGRect(x: 10, y: 800, width: 380, height: 70)
    #expect(PlusMenuPlacement.foot(composer: composer, screenBottom: 900, keyboardTop: 590, drop: 80) == 888)
    #expect(PlusMenuPlacement.foot(composer: composer, screenBottom: 900, keyboardTop: nil, drop: 0) == 870)
  }

  @Test func unavailableKeyboardSurfaceKeepsEveryActionReachable() {
    let menu = CGRect(x: 20, y: 450, width: 260, height: 240)
    #expect(PlusMenuPlacement.visibleMenu(menu, keyboardTop: 600, coversKeyboard: true) == menu)
    #expect(PlusMenuPlacement.visibleMenu(menu, keyboardTop: nil, coversKeyboard: false) == menu)
    let fallback = PlusMenuPlacement.visibleMenu(menu, keyboardTop: 600, coversKeyboard: false)
    #expect(fallback.maxY == 590)
    #expect(fallback.size == menu.size)
  }

  /// Sol's review: frozen for the whole time the sheet was open, a rotation
  /// left Add and Back folding toward the composer's old place.
  @Test func restingAnchorsRefreshOnAViewportChangeButHoldThroughTheFold() async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.windows.first(where: \.isKeyWindow)
    let anchors = AttachmentMenuAnchors()
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    let host = UIHostingController(rootView: AnchorProbe(anchors: anchors, hold: .follows, top: 100))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func show(_ hold: AttachmentMenuAnchorHold, top: CGFloat, width: CGFloat, height: CGFloat = 800) async throws {
      host.rootView = AnchorProbe(anchors: anchors, hold: hold, top: top)
      window.frame.size = CGSize(width: width, height: height)
      window.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(60))
    }
    try await show(.follows, top: 100, width: 400)
    // The named space sits under the window's safe area: measure from here.
    let rest = anchors.composer.minY
    #expect(anchors.composer.height == 40)
    try await show(.resting, top: 100, width: 400)
    try await show(.resting, top: 300, width: 400)
    #expect(anchors.composer.minY == rest, "Sinking under the sheet moves nothing")
    try await show(.resting, top: 300, width: 600)
    #expect(anchors.composer.minY == rest + 200, "A rotation takes the composer's new place")
    #expect(anchors.composer.midX == 300)
    try await show(.resting, top: 250, width: 600)
    #expect(anchors.composer.minY == rest + 200, "Sinking again moves nothing")
    try await show(.resting, top: 250, width: 600, height: 700)
    #expect(anchors.composer.minY == rest + 150, "A window resized only in height takes the new place")
    try await show(.folding, top: 200, width: 500)
    #expect(anchors.composer.minY == rest + 150, "The fold holds them still")
    try await show(.follows, top: 200, width: 500)
    #expect(anchors.composer.minY == rest + 100)
  }

  @Test func anchorSamplesWriteOnlyWhatTheHoldAllows() {
    func sample(_ hold: AttachmentMenuAnchorHold, width: CGFloat = 400, height: CGFloat = 800, keys: CGFloat = 300, y: CGFloat = 0) -> AttachmentMenuAnchorSample {
      AttachmentMenuAnchorSample(
        hold: hold, viewportWidth: width, viewportHeight: height, keyboardHeight: keys, frame: CGRect(x: 0, y: y, width: 10, height: 10)
      )
    }
    #expect(sample(.resting, y: 0) == sample(.resting, y: 40))
    #expect(sample(.resting) != sample(.resting, keys: 200))
    #expect(AttachmentMenuAnchorSample.writes(from: sample(.resting), to: sample(.resting, height: 700)))
    #expect(!AttachmentMenuAnchorSample.writes(from: sample(.follows), to: sample(.resting)))
    #expect(AttachmentMenuAnchorSample.writes(from: sample(.resting), to: sample(.resting, width: 900)))
    #expect(AttachmentMenuAnchorSample.writes(from: sample(.resting), to: sample(.resting, keys: 200)))
    #expect(!AttachmentMenuAnchorSample.writes(from: sample(.resting), to: sample(.folding, width: 900)))
    #expect(!AttachmentMenuAnchorSample.writes(from: sample(.folding), to: sample(.folding, width: 900)))
    #expect(AttachmentMenuAnchorSample.writes(from: sample(.folding), to: sample(.follows)))
  }

  /// Sol's review: nothing took the keys' host down when the scene went to the
  /// background or its surface went away without a keyboard notification.
  @Test func keyboardBandHostComesDownOnBackgroundAndDisappearance() {
    let center = NotificationCenter()
    let lifetime = KeyboardBandLifetime(center: center)
    var retired = 0
    center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
    #expect(retired == 0, "Nothing to take down before a host")
    lifetime.retire = { retired += 1 }
    center.post(name: UIScene.willDeactivateNotification, object: nil)
    #expect(retired == 0, "Control Center or a banner leaves it be")
    center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
    #expect(retired == 1)
    lifetime.end()
    #expect(retired == 2, "Disappearing takes it down")
    let scene = UIApplication.shared.connectedScenes.first
    lifetime.scene = scene
    center.post(name: UIScene.didEnterBackgroundNotification, object: NSObject())
    #expect(retired == (scene == nil ? 3 : 2), "Another scene's background leaves it be")
  }
}

private struct AnchorProbe: View {
  let anchors: AttachmentMenuAnchors
  let hold: AttachmentMenuAnchorHold
  let top: CGFloat

  var body: some View {
    Color.clear
      .frame(width: 100, height: 40)
      .attachmentMenuAnchor(\.composer, in: anchors)
      .environment(\.attachmentMenuAnchorHold, hold)
      .padding(.top, top)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .ignoresSafeArea()
      .coordinateSpace(.named(AttachmentMenuAnchors.space))
  }
}
