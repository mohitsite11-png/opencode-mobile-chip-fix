import MetalKit
import SwiftUI

/// The connection card's EKG: the call scope's LED dot matrix
/// (`DotScopeView`) drawing one beat per health check as a monitor sweep,
/// with an erase gap ahead of the pen and older beats fading. Green while
/// connected and orange while slow or unstable (the system colours), pearl
/// on dark or ink on light (the orb's) while reconnecting or switching, and
/// red only while offline. It stops drawing off
/// screen and when the scene isn't active; under Reduce Motion it's a still
/// trace that matches the status.
struct ConnectionScopeView: View {
  let monitor: ConnectionMonitor
  /// Off screen: no GPU work.
  var isHidden: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let highContrast = contrast == .increased
    // The pen moves under a column per frame at 30 fps; afterglow is per frame.
    DotScopeMetalView(
      state: monitor.health.display,
      fps: 30,
      isStill: reduceMotion,
      isPaused: isHidden || scenePhase != .active,
      isDark: colorScheme == .dark,
      makeRenderer: ConnectionScopeRenderer.make
    ) { renderer in
      renderer.monitor = monitor
      renderer.highContrast = highContrast
      return true
    }
  }
}

/// Rasterises the trace on the CPU each frame and draws the lit grid.
final class ConnectionScopeRenderer: NSObject, MTKViewDelegate, DotScopeMetalRenderer {
  private struct Uniforms {
    var grid: SIMD4<Float>
    var origin: SIMD4<Float>
    var state: SIMD4<Float>
    var window: SIMD4<Float>
    var main: SIMD4<Float>, mainCore: SIMD4<Float>, alert: SIMD4<Float>, alertCore: SIMD4<Float>
  }

  /// Where the trace fades in from each side of the box, and over how long
  /// (pt): its visible edge meets the card's text column.
  static let windowInset: Float = 7, windowFade: Float = 10
  static let cornerRadius: Float = 20

  var device: MTLDevice { buffers.shared.device }
  private let buffers: DotScopeFieldBuffers
  private var raster = ConnectionTraceRaster()
  private var lastFrame: CFTimeInterval?
  /// The trace's colour now, easing toward the status's (`ConnectionTraceTint`).
  private var trace: (main: SIMD4<Float>, core: SIMD4<Float>)?

  weak var monitor: ConnectionMonitor?
  var isDark = true
  var isStill = false
  var highContrast = false

  nonisolated private static let shared = DotScopeMetalShared.make(fragment: "connectionScopeFragment")

  static func make() -> ConnectionScopeRenderer? {
    shared.map(ConnectionScopeRenderer.init)
  }

  private init(_ shared: DotScopeMetalShared) {
    buffers = DotScopeFieldBuffers(shared)
    super.init()
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    if isStill { view.setNeedsDisplay() }
  }

  /// After a pause the afterglow starts fresh instead of smearing the gap.
  func resetClock() {
    lastFrame = nil
    raster.reseed()
  }

  func draw(in view: MTKView) {
    guard let monitor, let grid = buffers.prepareGrid(in: view) else { return }

    let now = CACurrentMediaTime()
    let elapsed = min(0.1, now - (lastFrame ?? now))
    lastFrame = now

    let palette = Self.palette(dark: isDark, highContrast: highContrast)
    let target = ConnectionTraceTint.colors(for: monitor.health.display.status, dark: isDark, highContrast: highContrast)
      ?? (palette.main, palette.mainCore)
    if let current = trace, !isStill, elapsed > 0 {
      // The whole trace takes the new status's colour over about a third of a second.
      let k = Float(1 - exp(-elapsed / 0.12))
      trace = (current.main + (target.main - current.main) * k, current.core + (target.core - current.core) * k)
    } else {
      trace = target
    }

    buffers.draw(in: view, grid: grid, uniforms: uniforms(grid: grid, palette: palette)) {
      raster.render(
        monitor.health, grid: grid, time: now, elapsed: elapsed, still: isStill, highContrast: highContrast, into: $0
      )
    }
  }

  /// Pearl on dark (the call scope's cool pearl), ink on light (the orb's), and red for Offline.
  static func palette(dark: Bool, highContrast: Bool) -> (main: SIMD4<Float>, mainCore: SIMD4<Float>, alert: SIMD4<Float>, alertCore: SIMD4<Float>) {
    switch (dark, highContrast) {
    case (true, false): ([0.70, 0.75, 0.84, 1], [0.92, 0.95, 1.0, 1], [1.0, 0.36, 0.33, 1], [1.0, 0.66, 0.62, 1])
    case (true, true): ([0.86, 0.89, 0.96, 1], [1.0, 1.0, 1.0, 1], [1.0, 0.45, 0.42, 1], [1.0, 0.76, 0.72, 1])
    case (false, false): ([0.27, 0.32, 0.42, 1], [0.09, 0.12, 0.20, 1], [0.85, 0.17, 0.12, 1], [0.66, 0.08, 0.05, 1])
    case (false, true): ([0.14, 0.18, 0.26, 1], [0.03, 0.05, 0.10, 1], [0.72, 0.10, 0.06, 1], [0.52, 0.04, 0.02, 1])
    }
  }

  private func uniforms(
    grid: DotScopeGrid,
    palette: (main: SIMD4<Float>, mainCore: SIMD4<Float>, alert: SIMD4<Float>, alertCore: SIMD4<Float>)
  ) -> Uniforms {
    var palette = palette
    if let trace {
      palette.main = trace.main
      palette.mainCore = trace.core
    }
    return Uniforms(
      grid: [grid.pitch, Float(grid.columns), Float(grid.rows), grid.scale],
      origin: [grid.originX, grid.originY, grid.width, grid.height],
      state: [isDark ? 1 : 0, highContrast ? 1.3 : 1, 0, 0],
      window: [Self.windowInset, Self.windowFade, Self.windowInset, Self.cornerRadius],
      main: palette.main, mainCore: palette.mainCore, alert: palette.alert, alertCore: palette.alertCore
    )
  }
}

/// The monitor sweep on the dot grid (`prototypes/settings-connection/main.js`'s
/// `sweep`): each column is the trace at its moment, the pen at the newest
/// with an erase gap ahead of it, older beats dimmer, and per-dot afterglow.
nonisolated struct ConnectionTraceRaster {
  private var grid: DotScopeGrid?
  private var light: [Float] = []
  private var inst: [Float] = []
  private var ys: [Float] = []
  private var main: [Float] = []
  private var alert: [Float] = []
  private var fresh = true
  /// Where Switching's wipe was last frame, so it sweeps every column it passes.
  private var lastErase = -1.0

  /// Seconds for the phosphor's afterglow.
  static let afterglow = 0.14

  mutating func reseed() { fresh = true }

  private static func ease(_ p: Double) -> Double { 0.5 - 0.5 * cos(.pi * min(1, max(0, p))) }

  mutating func render(
    _ health: ConnectionHealth, grid: DotScopeGrid, time T: Double, elapsed dt: Double,
    still: Bool, highContrast: Bool, into field: UnsafeMutableBufferPointer<SIMD4<Float>>
  ) {
    if grid != self.grid {
      self.grid = grid
      light = Array(repeating: 0, count: grid.count * 2)
      inst = light
      ys = Array(repeating: 0, count: grid.columns)
      main = ys
      alert = ys
      fresh = true
    }
    for k in inst.indices { inst[k] = 0 }
    let n = grid.columns, rows = grid.rows
    let mid = Float(rows) * 0.6, amp = Float(rows) * 0.42
    let sweep = ConnectionHealth.sweep
    let span = sweep / Double(n)
    let gap = Double(max(3, Int((Float(n) * 0.06).rounded())))

    let beats = still ? ConnectionTrace.stillBeats(health.display, at: T) : health.beats.filter { $0.time > T - sweep * 1.1 - ConnectionTrace.beatLength }
    let showsOffline = health.display.status == .offline || health.display.status == .signInFailed
    let offline: (Double) -> Bool = still ? { _ in showsOffline } : { health.isOffline(at: $0) }
    let red: (Double) -> Bool = still ? { _ in showsOffline } : { health.isRed(at: $0) }

    var phase = ((T - health.origin(at: T)) / sweep).truncatingRemainder(dividingBy: 1)
    if phase < 0 { phase += 1 }
    let head = phase * Double(n)
    var erase = -1.0
    if !still, let start = health.eraseStart, T < health.clearAt {
      erase = Self.ease((T - start) / ConnectionHealth.eraseDuration) * Double(n)
    }
    let floor = highContrast ? 0.45 : 0.28

    for i in 0..<n {
      let behind = (head - Double(i) + Double(n)).truncatingRemainder(dividingBy: Double(n))
      let tw = T - behind / Double(n) * sweep
      let blank = behind > Double(n) - gap || (T >= health.clearAt && tw < health.clearAt) || (erase >= 0 && Double(i) < erase)
      ys[i] = mid - amp * (blank ? 0 : Float(ConnectionTrace.sample(tw, span: span, beats: beats, offline: offline)))
      let brightness: Float = blank ? 0 : Float(floor + (1 - floor) * exp(-(T - tw) / 2.2))
      let isRed = red(tw)
      main[i] = isRed ? 0 : brightness
      alert[i] = isRed ? brightness : 0
    }
    // The wipe: a bar over every column it crossed since the last frame,
    // left to fade in the afterglow, so it reads as one sweep at any frame rate.
    if erase >= 0 {
      let from = lastErase >= 0 && lastErase <= erase ? lastErase : erase - 1
      let lo = max(0, Int(from.rounded(.up))), hi = min(n - 1, Int(erase))
      if lo <= hi {
        for i in lo...hi {
          for r in Int((mid - amp * 0.7).rounded())...Int((mid + amp * 0.3).rounded()) { add(i, r, 1, 0.75) }
        }
      }
    }
    lastErase = erase
    stroke(main, channel: 1)
    stroke(alert, channel: 0)
    if !still, health.link.target == nil {
      let hx = min(n - 1, Int(head))
      splat(Float(hx), ys[hx], channel: alert[hx] > 0 ? 0 : 1, 1.1)
    }

    let keep: Float = still || fresh ? 0 : Float(exp(-dt / Self.afterglow))
    fresh = false
    for d in 0..<grid.count {
      var now: Float = 0, total: Float = 0
      for k in 0..<2 {
        let m = d * 2 + k
        light[m] = max(inst[m], light[m] * keep)
        now += inst[m]
        total += light[m]
      }
      field[d] = SIMD4(light[d * 2], light[d * 2 + 1], min(1, now / max(total, 1e-4)), 0)
    }
  }

  /// Lights dot (i, j) on `channel` (0 alert, 1 main) to at least `v`.
  private mutating func add(_ i: Int, _ j: Int, _ channel: Int, _ v: Float) {
    guard let grid, i >= 0, j >= 0, i < grid.columns, j < grid.rows else { return }
    let m = (j * grid.columns + i) * 2 + channel
    if v > inst[m] { inst[m] = v }
  }

  /// A trace: `ys[i]` is column i's row, `brightness[i]` its light.
  private mutating func stroke(_ brightness: [Float], channel: Int) {
    guard let grid else { return }
    let cols = grid.columns, rows = grid.rows
    for i in 0..<cols where brightness[i] > 0 {
      let y = ys[i]
      let before = i > 0 ? (y + ys[i - 1]) / 2 : y
      let after = i < cols - 1 ? (y + ys[i + 1]) / 2 : y
      let lo = min(y, before, after), hi = max(y, before, after)
      let j0 = max(0, Int(lo.rounded(.down)) - 2), j1 = min(rows - 1, Int(hi.rounded(.up)) + 2)
      guard j0 <= j1 else { continue }
      for j in j0...j1 {
        let fj = Float(j)
        let d = fj < lo ? lo - fj : fj > hi ? fj - hi : 0
        let v = (exp(-(d * d) / 0.25) + 0.45 * exp(-d / 0.8)) * brightness[i]
        add(i, j, channel, min(1.2, v))
      }
    }
  }

  /// The pen: a soft point at fractional (x, y).
  private mutating func splat(_ x: Float, _ y: Float, channel: Int, _ v: Float) {
    let i0 = Int((x - 1).rounded(.down)), j0 = Int((y - 1).rounded(.down))
    for i in i0...(i0 + 3) {
      for j in j0...(j0 + 3) {
        let d2 = (Float(i) - x) * (Float(i) - x) + (Float(j) - y) * (Float(j) - y)
        add(i, j, channel, v * (exp(-d2 / 0.3) + 0.4 * exp(-d2.squareRoot() / 0.8)))
      }
    }
  }
}

/// The trace's colour by status: the system green while connected, orange
/// while slow or unstable; nil keeps the neutral pearl or ink (reconnecting,
/// switching), and offline draws in the alert red. On light the colours are
/// the system's increased-contrast variants: plain system green is under 2:1
/// on the scope's well, too faint for single dots (3.9:1 this way; 9.2:1 on
/// dark).
nonisolated enum ConnectionTraceTint {
  static func colors(for status: ConnectionHealth.Status, dark: Bool, highContrast: Bool) -> (main: SIMD4<Float>, core: SIMD4<Float>)? {
    let color: UIColor
    switch status {
    case .connected: color = .systemGreen
    case .slow, .unstable: color = .systemOrange
    case .reconnecting, .switching, .offline, .signInFailed: return nil
    }
    let traits = UITraitCollection(traitsFrom: [
      UITraitCollection(userInterfaceStyle: dark ? .dark : .light),
      UITraitCollection(accessibilityContrast: highContrast || !dark ? .high : .normal),
    ])
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
    let main = SIMD4<Float>(Float(r), Float(g), Float(b), 1)
    // The pen's hot core: toward white on dark, deeper on light, like the neutral trace's.
    let toward: SIMD4<Float> = dark ? [1, 1, 1, 1] : [0, 0, 0, 1]
    let core = main + (toward - main) * (dark ? 0.45 : 0.3)
    return (main, core)
  }
}
