import MetalKit
import SwiftUI
import Testing
@testable import OpenCode

/// The onboarding's full-screen dot field stops its display link once every
/// spring has settled (its shader has no clock: a settled frame never
/// changes) and draws again as soon as the scene moves.
@MainActor
struct SignalFieldTests {
  private func scene(_ phase: OnboardingPlaygroundFeature.Phase, heartbeats: Int = 0) -> SignalFieldScene {
    SignalFieldScene(
      phase: phase, variant: .signalSweep, heartbeats: heartbeats,
      aperture: CGRect(x: 95, y: 300, width: 200, height: 200), traceY: 420
    )
  }

  private func findScope(_ view: UIView) -> DotScopeMTKView? {
    if let scope = view as? DotScopeMTKView { return scope }
    return view.subviews.lazy.compactMap(findScope).first
  }

  @Test func settledFieldStopsDrawingUntilTheSceneMoves() async throws {
    let counter = SignalFieldDrawCounter(try #require(SignalFieldRenderer.make()))
    func content(_ scene: SignalFieldScene) -> AnyView {
      AnyView(DotScopeMetalView(
        state: scene, isStill: false, isPaused: false, isDark: true,
        makeRenderer: { counter }, configure: { $0.field.scene = scene; return true }
      ).frame(width: 390, height: 844))
    }
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    let host = UIHostingController(rootView: content(scene(.welcome)))
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }

    // Welcome's first frame is its resting state: drawn, then nothing.
    #expect(await eventually { counter.draws > 0 })
    let scope = try #require(findScope(host.view))
    #expect(await eventually { scope.isPaused })
    let rested = counter.draws
    try await Task.sleep(for: .milliseconds(500))
    #expect(counter.draws == rested, "A settled field draws nothing")

    // The camera's scan rings travel for as long as they show.
    host.rootView = content(scene(.camera))
    #expect(await eventually { !scope.isPaused })
    let scanning = counter.draws
    try await Task.sleep(for: .milliseconds(500))
    #expect(counter.draws > scanning + 10, "\(counter.draws - scanning) frames while scanning")
    #expect(!scope.isPaused, "Scan rings never settle")

    // Connected: the ripples, the heartbeat and its second beat play out, then it rests.
    host.rootView = content(scene(.connected, heartbeats: 1))
    #expect(await eventually(timeout: .seconds(5)) { scope.isPaused })
    #expect(counter.field.isSettled)
    let settled = counter.draws
    try await Task.sleep(for: .milliseconds(500))
    #expect(counter.draws == settled, "\(counter.draws - settled) frames after the field settled")

    // A change that moves no spring (the aperture) draws once and stays paused.
    var moved = scene(.connected, heartbeats: 1)
    moved.aperture.origin.x += 20
    host.rootView = content(moved)
    #expect(await eventually { counter.draws > settled })
    try await Task.sleep(for: .milliseconds(300))
    #expect(scope.isPaused)
    #expect(counter.draws <= settled + 2, "\(counter.draws - settled) frames for a still change")
  }

  /// The production view: at rest it stops, and whatever changes the
  /// picture (a live tune, a new size, the phase) draws again.
  @Test func onboardingFieldWakesForEverythingThatChangesIt() async throws {
    let tuning = TuningStore.shared
    let wasEnabled = tuning.isEnabled
    tuning.setEnabled(true)
    OnboardingTunables.register()
    defer {
      tuning.reset(OnboardingTunables.restingLight.key)
      tuning.setEnabled(wasEnabled)
    }
    func content(_ scene: SignalFieldScene, width: CGFloat = 390) -> AnyView {
      // A test window's scene isn't foreground-active; the field pauses outside one.
      AnyView(SignalFieldView(scene: scene).frame(width: width, height: 844).environment(\.scenePhase, .active))
    }
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    let host = UIHostingController(rootView: content(scene(.story)))
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true; window.rootViewController = nil }
    #expect(await eventually { findScope(host.view) != nil })
    let scope = try #require(findScope(host.view))
    // Count the frames through the view's own delegate.
    let counter = DelegateDrawCounter(try #require(scope.delegate))
    scope.delegate = counter
    #expect(await eventually { counter.draws > 0 && scope.isPaused }, "Story at rest stops the 60 fps display link")
    try await Task.sleep(for: .milliseconds(100))
    var drawn = counter.draws
    try await Task.sleep(for: .milliseconds(300))
    #expect(counter.draws == drawn, "\(counter.draws - drawn) frames at rest")

    tuning.set(OnboardingTunables.restingLight.key, to: .number(0.12))
    #expect(await eventually { counter.draws > drawn }, "A live tune redraws the field")
    #expect(scope.isPaused)
    drawn = counter.draws

    host.rootView = content(scene(.story), width: 320)
    #expect(await eventually { counter.draws > drawn }, "A new size redraws the field")
    #expect(scope.isPaused)
    drawn = counter.draws

    host.rootView = content(scene(.camera), width: 320)
    #expect(await eventually { !scope.isPaused }, "Scanning runs the display link")
    #expect(await eventually { counter.draws > drawn + 10 })
    scope.delegate = counter.base
  }
}

@MainActor private final class DelegateDrawCounter: NSObject, MTKViewDelegate {
  let base: any MTKViewDelegate
  var draws = 0
  init(_ base: any MTKViewDelegate) { self.base = base }
  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    base.mtkView(view, drawableSizeWillChange: size)
  }
  func draw(in view: MTKView) {
    draws += 1
    base.draw(in: view)
  }
}

@MainActor private final class SignalFieldDrawCounter: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  let field: SignalFieldRenderer
  var draws = 0
  init(_ field: SignalFieldRenderer) { self.field = field }
  var device: MTLDevice { field.device }
  var isDark: Bool {
    get { field.isDark }
    set { field.isDark = newValue }
  }
  var isStill: Bool {
    get { field.isStill }
    set { field.isStill = newValue }
  }
  var isSettled: Bool { field.isSettled }
  func resetClock() { field.resetClock() }
  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    field.mtkView(view, drawableSizeWillChange: size)
  }
  func draw(in view: MTKView) {
    draws += 1
    field.draw(in: view)
  }
}
