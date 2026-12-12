import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct PhotoSheetRenderTests {
  nonisolated private static let enabled = ProcessInfo.processInfo.environment["OPENCODE_PHOTO_PILL_TRACE"] == "1"

  @Test(.enabled(if: enabled))
  func returnDurationChangesRenderedFoldAndFooterFadesWithIt() async throws {
    let tuning = TuningStore.shared
    let key = Motion.panelCloseSpring.duration.key
    let previous = tuning.overrides[key]
    let wasEnabled = tuning.isEnabled
    tuning.register(Motion.panelCloseSpring)
    tuning.setEnabled(true)
    defer { tuning.set(key, to: previous); tuning.setEnabled(wasEnabled) }
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.frame = scene.screen.bounds
    let morph = ComposerMorph()
    let menu = CGRect(x: 16, y: 600, width: 220, height: 156)
    let seed = CGRect(x: 24, y: 810, width: 34, height: 34)
    let sheet = CGRect(x: 8, y: 500, width: 386, height: 366)
    let view = ComposerMorphSurface(
      morph: morph, source: menu, openedFrom: menu, landsOn: seed,
      sourceRadius: 28, target: { _, _ in sheet }, contentKey: 0,
      foot: AnyView(Color.green.frame(height: 44).photoPillTrace("foot")),
      outgoing: AnyView(Text("Photos")), seed: seed, continuousGlass: true,
      dismissesDown: true, stretchesUpward: true, translatesDownward: true,
      backdropBlur: 0, backdropDim: 0, onDismiss: {}
    ) { Color.blue }
    let host = UIHostingController(rootView: view)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      morph.reset()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    func anchor(_ name: String, _ view: UIView) -> UIView? {
      if view.accessibilityIdentifier == "photo-pill-trace-" + name { return view }
      return view.subviews.lazy.compactMap { anchor(name, $0) }.first
    }
    func width() -> CGFloat {
      guard let view = anchor("sheet", host.view) else { return 0 }
      return (view.layer.presentation() ?? view.layer).bounds.width
    }
    func opacity(_ name: String) -> CGFloat {
      guard let view = anchor(name, host.view) else { return 0 }
      var alpha: CGFloat = 1
      var layer: CALayer? = view.layer
      while let node = layer {
        alpha *= CGFloat((node.presentation() ?? node).opacity)
        layer = node.superlayer
      }
      return alpha
    }
    func frames(_ count: Int) async -> [(time: Double, width: CGFloat, glass: CGFloat, foot: CGFloat)] {
      var samples: [(Double, CGFloat, CGFloat, CGFloat)] = []
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        var driver: MotionDisplayLink?
        driver = MotionDisplayLink(surface: "photo-sheet-render-test") { _ in
          // The native menu lens now stays mounted as Glass.identity after
          // retirement; its transparent probe's layer alpha is then meaningless.
          samples.append((CACurrentMediaTime(), width(), morph.isShown ? opacity("sheet") : 0, opacity("foot")))
          if samples.count == count {
            continuation.resume()
            driver = nil
            return .stop
          }
          return .continue
        }
        driver?.start()
      }
      return samples
    }
    var halfTimes: [Double] = []
    for duration in [0.2, 0.8] {
      tuning.set(key, to: .number(duration))
      var still = Transaction()
      still.disablesAnimations = true
      withTransaction(still) { morph.open(); morph.drag = 150 }
      _ = await frames(20)
      #expect(abs(width() - sheet.width) < 0.5)
      let start = CACurrentMediaTime()
      morph.fold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: false, contentFollowsFold: true)
      let samples = await frames(100)
      print("PHOTO_RETURN_TRACE \(duration) " + samples.prefix(30).map { "\($0.time - start):\($0.width):\($0.glass):\($0.foot)" }.joined(separator: " "))
      let half = try #require(samples.first { $0.width < (sheet.width + seed.width) / 2 })
      halfTimes.append(half.time - start)
      #expect(samples.filter { $0.glass > 0.1 }.allSatisfy { abs($0.foot - $0.glass) < 0.15 }, "Footer fades on the return spring, not the unrelated content-out clock")
      print("PHOTO_RETURN duration=\(duration) halfTime=\(half.time - start)")
      morph.reset()
    }
    #expect(halfTimes[1] > halfTimes[0] * 2, "Changing return duration must visibly change the rendered fold")
  }
}
