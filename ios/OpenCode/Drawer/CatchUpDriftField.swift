import MetalKit
import SwiftUI
import UIKit

// MARK: - Drift Field Backdrop

/// The calm dot-matrix Drift field behind the Catch Up stack that blooms as
/// the last card goes (D-33 option 3).
struct CatchUpDriftFieldView: View {
  let isFinished: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let isDark = colorScheme == .dark
    let isStill = reduceMotion
    // A slow drift: 30 frames a second look the same as 60 (`CatchUpDriftRenderer`).
    DotScopeMetalView(
      state: isFinished,
      fps: CatchUpDriftRenderer.framesPerSecond,
      isStill: isStill,
      isPaused: scenePhase != .active,
      isDark: isDark,
      makeRenderer: CatchUpDriftRenderer.make
    ) { renderer in
      let stateChanged = renderer.isFinished != isFinished || renderer.isDark != isDark || renderer.isStill != isStill
      renderer.setFinished(isFinished)
      return stateChanged
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

final class CatchUpDriftRenderer: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  private struct Uniforms {
    var grid: SIMD4<Float>
    var origin: SIMD4<Float>
    var look: SIMD4<Float>
    var centre: SIMD4<Float>
    var you: SIMD4<Float>, youCore: SIMD4<Float>, agent: SIMD4<Float>, agentCore: SIMD4<Float>
  }

  /// The field drifts over seconds and its dots' sizes follow a noise with
  /// a 105 pt period, so it's drawn at three quarters of the screen's pixel
  /// density (each dot is still 4–6 pixels across, its edge antialiased) and
  /// 30 times a second: under a third of the fragments of a full-density 60 fps
  /// field, which looks the same.
  static let resolution: CGFloat = 0.75
  static let framesPerSecond = 30

  private static let stackLevel: Float = 0.28
  private static let finishLevel: Float = 0.56
  private static let stillTime: Float = 1.3
  private static let pitchPt: Float = 3.5

  var device: MTLDevice { shared.device }
  private let shared: DotScopeMetalShared
  private let startTime = AnimationTimeScale.shared.now()
  private var finishStartTime: CFTimeInterval?

  private(set) var isFinished = false
  var isDark = true
  var isStill = false

  nonisolated private static let shared = DotScopeMetalShared.make(fragment: "catchUpDriftFragment")

  static func make() -> CatchUpDriftRenderer? {
    shared.map(CatchUpDriftRenderer.init)
  }

  private init(_ shared: DotScopeMetalShared) {
    self.shared = shared
    super.init()
  }

  func setFinished(_ finished: Bool) {
    guard finished != isFinished else { return }
    isFinished = finished
    finishStartTime = finished ? AnimationTimeScale.shared.now() : nil
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    if size.width >= 1, size.height >= 1 {
      draw(in: view)
    }
    if isStill { view.setNeedsDisplay() }
  }

  /// The drawable's density for a screen of `native` pixels per point.
  static func drawableScale(native: CGFloat) -> CGFloat {
    max(native * resolution, 1)
  }

  func draw(in view: MTKView) {
    // UIKit puts the screen's own density back when the view moves windows
    // or traits change; set ours before reading the drawable.
    let target = Self.drawableScale(native: view.traitCollection.displayScale)
    if abs(view.contentScaleFactor - target) > 0.001 { view.contentScaleFactor = target }
    let size = view.drawableSize
    // Pixels per point as drawn, whatever the drawable caught up to.
    let scale = view.bounds.width > 0 ? Float(size.width / view.bounds.width) : 0
    guard size.width >= 1, size.height >= 1, scale > 0 else { return }

    let widthPt = Float(size.width) / scale
    let heightPt = Float(size.height) / scale
    let cols = floor(widthPt / Self.pitchPt)
    let rows = floor(heightPt / Self.pitchPt)
    let originXPt = (widthPt - cols * Self.pitchPt) * 0.5
    let originYPt = (heightPt - rows * Self.pitchPt) * 0.5

    let now = AnimationTimeScale.shared.now()
    let time: Float = isStill ? Self.stillTime : Float(now - startTime)
    let level: Float
    let swell: Float
    let finishTime: Float
    if isFinished {
      if isStill {
        level = Self.finishLevel
        swell = 0.65
        finishTime = 0.6
      } else {
        let tf = Float(max(0, now - (finishStartTime ?? now)))
        let k = min(1, tf / 0.65)
        let smooth = k * k * (3 - 2 * k)
        level = Self.stackLevel + (Self.finishLevel - Self.stackLevel) * smooth
        swell = min(1, tf / 0.55)
        finishTime = tf
      }
    } else {
      level = Self.stackLevel
      swell = 0
      finishTime = -1
    }

    let safe = view.window?.safeAreaInsets ?? .zero
    let stageTop = Float(safe.top + CatchUpMetrics.headerHeight)
    let stageBottom = heightPt - Float(safe.bottom + CatchUpMetrics.footerHeight)
    let centreX = widthPt * 0.5
    let centreY = (stageTop + stageBottom) * 0.5

    let (you, youCore, agent, agentCore) = DotScopeMetalShared.pearlPalette(dark: isDark)

    let uniforms = Uniforms(
      grid: [Self.pitchPt * scale, cols, rows, scale],
      origin: [originXPt * scale, originYPt * scale, Float(size.height), isDark ? 1 : 0],
      look: [time, level, swell, finishTime],
      centre: [centreX, centreY, 82, 42],
      you: you, youCore: youCore, agent: agent, agentCore: agentCore
    )

    guard let commands = shared.queue.makeCommandBuffer() else { return }
    shared.encodeTriangle(in: view, commands: commands, uniforms: uniforms)
  }
}
