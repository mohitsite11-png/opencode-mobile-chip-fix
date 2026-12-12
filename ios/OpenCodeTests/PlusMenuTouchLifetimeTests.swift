import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Serialized: every case adds windows to the app's one scene.
@MainActor
@Suite(.serialized)
struct PlusMenuTouchLifetimeTests {
  @Test(arguments: [false, true])
  func closingReleasesTouchesWithoutUsableGeometry(detached: Bool) throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    let point = CGPoint(x: 200, y: 250)
    #expect(overlay.hitTest(point, with: nil) != nil)

    fixture.coordinator.latest = Self.menu(open: false)
    if detached {
      fixture.anchor.removeFromSuperview()
    } else {
      fixture.anchor.bounds.size.width = 0
    }
    fixture.coordinator.update(from: fixture.anchor)
    #expect(overlay.isHidden || !overlay.isUserInteractionEnabled,
      "A closed menu must not intercept transcript swipes, even when its anchor cannot be laid out")
    #expect(overlay.hitTest(point, with: nil) == nil)
  }

  @Test func aDockedKeyboardFrameLeftByAnotherSuiteChangesNothing() throws {
    DockedKeyboard.observe()
    Self.postKeyboardFrame(CGRect(x: 0, y: 500, width: 440, height: 400))
    defer { Self.postKeyboardFrame(.zero) }
    try #require(DockedKeyboard.frameInScreen?.isEmpty == false)
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    let point = CGPoint(x: 200, y: 250)
    #expect(overlay.hitTest(point, with: nil) != nil)
    fixture.coordinator.latest = Self.menu(open: false)
    fixture.coordinator.update(from: fixture.anchor)
    #expect(overlay.hitTest(point, with: nil) == nil)
  }

  private static func postKeyboardFrame(_ frame: CGRect) {
    NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
      UIResponder.keyboardFrameEndUserInfoKey: frame,
      UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
    ])
  }

  @Test func openMenuKeepsTouchesThroughTransientZeroWidthAndCanReopenAfterClose() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    fixture.anchor.bounds.size.width = 0
    fixture.coordinator.update(from: fixture.anchor)
    #expect(!overlay.isHidden)
    #expect(overlay.isUserInteractionEnabled)

    fixture.anchor.bounds.size.width = 440
    fixture.coordinator.latest = Self.menu(open: false)
    fixture.coordinator.update(from: fixture.anchor)
    #expect(!overlay.isUserInteractionEnabled)
    fixture.coordinator.latest = Self.menu(open: true)
    fixture.coordinator.update(from: fixture.anchor)
    #expect(try #require(fixture.overlay).isUserInteractionEnabled)
  }

  @Test func detachedOpenMenuRetiresRatherThanCoveringAnotherSession() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    fixture.anchor.removeFromSuperview()
    fixture.coordinator.update(from: fixture.anchor)
    #expect(overlay.isHidden)
    #expect(overlay.rootViewController == nil)
  }

  @Test func photoHandoffRetiresTheWindowEvenAfterAnchorDetaches() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    fixture.coordinator.latest = Self.menu(open: true, handsOff: true)
    fixture.anchor.removeFromSuperview()
    fixture.coordinator.update(from: fixture.anchor)
    #expect(overlay.isHidden)
    #expect(overlay.rootViewController == nil)
  }

  @Test func keyboardMigrationReturnsToTheSourceSceneAndReleasesTheOldHost() throws {
    let fixture = try Fixture(onKeyboard: true)
    defer { fixture.close() }
    let host = try #require(fixture.keys.subviews.first)
    #expect(host.isUserInteractionEnabled)
    // The keyboard's host has no app scene. Migration must use the anchor's
    // scene, not the unrelated remote-keyboard scene (or lack of one).
    fixture.coordinator.leaveKeyboard()
    let overlay = try #require(fixture.overlay)
    #expect(overlay.windowScene === fixture.scene)
    #expect(host.window === overlay)
    #expect(fixture.keys.subviews.isEmpty)
    fixture.coordinator.latest = Self.menu(open: false)
    fixture.coordinator.update(from: fixture.anchor)
    #expect(overlay.hitTest(CGPoint(x: 200, y: 250), with: nil) == nil)
  }

  @Test(arguments: [false, true])
  func sceneDisconnectRetiresWindowAndKeyboardHosts(onKeyboard: Bool) throws {
    let fixture = try Fixture(onKeyboard: onKeyboard)
    defer { fixture.close() }
    let overlay = fixture.overlay
    fixture.center.post(name: UIScene.didDisconnectNotification, object: NSObject())
    #expect(onKeyboard ? !fixture.keys.subviews.isEmpty : overlay?.isHidden == false)
    fixture.center.post(name: UIScene.didDisconnectNotification, object: fixture.scene)
    #expect(fixture.keys.subviews.isEmpty)
    #expect(overlay == nil || overlay?.isHidden == true)
    #expect(overlay?.rootViewController == nil)
  }

  @Test func watchdogReleasesClosedHostWithoutAnotherSwiftUIUpdate() throws {
    let fixture = try Fixture()
    defer { fixture.close() }
    let overlay = try #require(fixture.overlay)
    fixture.coordinator.latest = Self.menu(open: false)
    #expect(!fixture.coordinator.touchRecovery.sample(now: 0))
    #expect(!fixture.coordinator.touchRecovery.sample(now: 1))
    #expect(overlay.isUserInteractionEnabled)
    #expect(fixture.coordinator.touchRecovery.sample(now: 1.01))
    #expect(overlay.hitTest(CGPoint(x: 200, y: 250), with: nil) == nil)
  }

  @Test func keyboardBandFollowsTheKeysToANewKeyboardWindow() throws {
    let fixture = try BandFixture()
    defer { fixture.close() }
    #expect(fixture.first.subviews.count == 1)
    fixture.current = fixture.second
    fixture.coordinator.update(from: fixture.anchor)
    #expect(fixture.first.subviews.isEmpty, "The old keyboard window keeps no host over its keys")
    #expect(fixture.second.subviews.count == 1)
    #expect(fixture.second.subviews.first?.isUserInteractionEnabled == true)
  }

  @Test func keyboardBandWatchdogReleasesAHostLeftOnAnOldKeyboardWindow() throws {
    let fixture = try BandFixture()
    defer { fixture.close() }
    let host = try #require(fixture.first.subviews.first)
    let watch = fixture.coordinator.touchRecovery
    #expect(!watch.sample(now: 0), "A host on the current keys is healthy")
    fixture.current = fixture.second
    #expect(!watch.sample(now: 1))
    #expect(!watch.sample(now: 2))
    #expect(watch.sample(now: 2.01))
    #expect(fixture.first.subviews.isEmpty)
    #expect(!host.isUserInteractionEnabled)
  }

  /// p282: drawn whole, the keys' host covers the screen, and a hosting view
  /// takes every touch in its bounds even where its content takes none.
  /// Folding, the sheet in it takes no touch (its scrim, rows and foot follow
  /// `isOpen`), so neither may the host, or the transcript stops scrolling.
  @Test(arguments: [false, true])
  func keyboardBandHostTakesTouchesOnlyWhileItsSheetIsOpen(open: Bool) throws {
    let fixture = try BandFixture(
      takesTouches: open,
      content: AnyView(Color.clear.contentShape(.rect).onTapGesture {}.allowsHitTesting(open))
    )
    defer { fixture.close() }
    let host = try #require(fixture.first.subviews.first)
    host.layoutIfNeeded()
    // The sheet lays out over the anchor's area (y 600–900); the transcript is above.
    for point in [CGPoint(x: 200, y: 750), CGPoint(x: 200, y: 250)] {
      let hit = fixture.first.hitTest(point, with: nil)
      #expect((hit === host) == open)
    }
    #expect(!fixture.coordinator.touchRecovery.sample(now: 0), "Folding over the keys is healthy, not stranded")
  }

  @Test func keyboardBandWatchdogReleasesAHostStillTakingTouchesAfterItsSheetCloses() throws {
    let fixture = try BandFixture()
    defer { fixture.close() }
    let host = try #require(fixture.first.subviews.first)
    #expect(host.isUserInteractionEnabled)
    // The sheet folded, but no update reached the host.
    fixture.coordinator.latest = KeyboardBandBridge(
      isActive: true, drawsWhole: true, takesTouches: false, origin: .zero, content: AnyView(Color.clear),
      colorScheme: .dark, dynamicTypeSize: .large, lifetime: fixture.lifetime
    )
    let watch = fixture.coordinator.touchRecovery
    #expect(!watch.sample(now: 0))
    #expect(!watch.sample(now: 1))
    #expect(watch.sample(now: 1.01))
    #expect(!host.isUserInteractionEnabled)
  }

  @Test func keyboardBandRetiresWhenItsOwnSceneDisconnects() throws {
    let fixture = try BandFixture()
    defer { fixture.close() }
    fixture.center.post(name: UIScene.didDisconnectNotification, object: NSObject())
    #expect(fixture.first.subviews.count == 1, "Another scene disconnecting leaves it be")
    fixture.center.post(name: UIScene.didDisconnectNotification, object: fixture.scene)
    #expect(fixture.first.subviews.isEmpty)
  }

  @MainActor private final class BandFixture {
    let scene: UIWindowScene
    let window: UIWindow
    let anchor = KeyboardBandBridge.Anchor(frame: CGRect(x: 0, y: 600, width: 440, height: 300))
    let center = NotificationCenter()
    let lifetime: KeyboardBandLifetime
    let coordinator = KeyboardBandBridge.Coordinator()
    let first = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 900))
    let second = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 900))
    var current: UIWindow

    init(takesTouches: Bool = true, content: AnyView = AnyView(Color.clear)) throws {
      scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      window.rootViewController = UIViewController()
      window.isHidden = false
      window.rootViewController!.view.addSubview(anchor)
      first.isHidden = false
      second.isHidden = false
      current = first
      lifetime = KeyboardBandLifetime(center: center)
      lifetime.retire = { [weak coordinator = self.coordinator] in coordinator?.retire() }
      coordinator.keyboardWindow = { [unowned self] _ in self.current }
      coordinator.keyboardFrame = { CGRect(x: 0, y: 600, width: 440, height: 300) }
      coordinator.latest = KeyboardBandBridge(
        isActive: true, drawsWhole: true, takesTouches: takesTouches, origin: .zero, content: content,
        colorScheme: .dark, dynamicTypeSize: .large, lifetime: lifetime
      )
      coordinator.update(from: anchor)
    }

    func close() {
      coordinator.retire()
      first.isHidden = true
      second.isHidden = true
      window.isHidden = true
      window.rootViewController = nil
    }
  }

  private static func menu(open: Bool, handsOff: Bool = false) -> PlusMenuWindowBridge {
    .init(
      menu: CGRect(x: 20, y: 500, width: 240, height: 200),
      seed: CGRect(x: 20, y: 800, width: 44, height: 44),
      isOpen: open, handsOff: handsOff, items: [.camera, .photos, .files],
      buttonCenterX: 42, highlighted: nil, reduceMotion: true,
      colorScheme: .dark, dynamicTypeSize: .large,
      onChoose: { _ in }, onPaste: { _ in }, onDismiss: {}
    )
  }

  private struct Fixture {
    let scene: UIWindowScene
    let window: UIWindow
    let anchor: PlusMenuWindowBridge.Anchor
    let center = NotificationCenter()
    let coordinator: PlusMenuWindowBridge.Coordinator
    let keys = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 900))
    let originalWindows: Set<ObjectIdentifier>

    var overlay: PlusMenuWindowBridge.Window? {
      scene.windows.compactMap { $0 as? PlusMenuWindowBridge.Window }
        .first { !originalWindows.contains(ObjectIdentifier($0)) }
    }

    init(onKeyboard: Bool = false) throws {
      coordinator = PlusMenuWindowBridge.Coordinator(center: center)
      scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      originalWindows = Set(scene.windows.map(ObjectIdentifier.init))
      window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 440, height: 900)
      window.rootViewController = UIViewController()
      window.isHidden = false
      anchor = PlusMenuWindowBridge.Anchor(frame: window.bounds)
      window.rootViewController!.view.addSubview(anchor)
      coordinator.latest = PlusMenuTouchLifetimeTests.menu(open: true)
      // The keyboard is injected either way, so a frame or keyboard window
      // another suite left behind never moves the menu.
      if onKeyboard {
        let keys = keys
        keys.isHidden = false
        coordinator.keyboardWindow = { _ in keys }
        coordinator.keyboardFrame = { CGRect(x: 0, y: 600, width: 440, height: 300) }
      } else {
        coordinator.keyboardWindow = { _ in nil }
        coordinator.keyboardFrame = { nil }
      }
      coordinator.update(from: anchor)
      overlay?.layoutIfNeeded()
    }

    func close() {
      coordinator.retire()
      keys.isHidden = true
      window.isHidden = true
      window.rootViewController = nil
    }
  }
}
