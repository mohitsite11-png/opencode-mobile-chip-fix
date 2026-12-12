import UIKit

/// A repeating Core Animation loop (a spinner's turn, a placeholder's sweep)
/// that runs on the render server while its view is in a window and should
/// move, and keeps running. A reused cell's `prepareForReuse` strips its
/// layers' animations, so every `isEnabled` set puts a missing loop back.
/// Core Animation can also leave a loop attached but no longer moving, or
/// drop it, when the app is suspended, so a layer that still holds the
/// animation isn't proof it's turning: the loop puts a fresh copy on
/// whenever the view enters a window and whenever its scene comes back to
/// the foreground or becomes active. Each copy is
/// phase-locked to the layer's clock, so a fresh copy lands exactly where the
/// old one would have been (no jump), and every loop of a duration turns in
/// step.
///
/// The owning view sets `isEnabled` (false under Reduce Motion, or when there
/// is nothing to show) and calls `windowChanged(_:)` from `didMoveToWindow`,
/// and `restart()` when what `make` builds changes (a new width).
@MainActor
final class RenderServerLoop: NSObject {
  private weak var layer: CALayer?
  private let key: String
  private let make: () -> CABasicAnimation?
  private var isInWindow = false
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  /// Whether the loop should turn. Every set, changed or not, puts the
  /// animation back if something took it off: a reused cell's
  /// `prepareForReuse` strips its layers' animations, then sets the same
  /// value again.
  var isEnabled = false {
    didSet { sync(fresh: false) }
  }

  /// Whether the animation is on the layer now.
  var isRunning: Bool { layer?.animation(forKey: key) != nil }

  /// `make` builds one cycle (its `duration` is the period), or nil when it
  /// can't run yet (no size). The loop sets the repeat, phase and retention.
  init(layer: CALayer, key: String, make: @escaping () -> CABasicAnimation?) {
    self.layer = layer
    self.key = key
    self.make = make
    super.init()
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(sceneResumed), name: UIScene.willEnterForegroundNotification, object: nil)
    center.addObserver(self, selector: #selector(sceneResumed), name: UIScene.didActivateNotification, object: nil)
  }

  /// From the owning view's `didMoveToWindow`.
  func windowChanged(_ window: UIWindow?) {
    isInWindow = window != nil
    sync(fresh: true)
  }

  /// Puts a fresh copy on (or takes it off): after anything that may have
  /// stopped it, or when `make` would build a different cycle.
  func restart() {
    sync(fresh: true)
  }

  @objc private func sceneResumed() {
    guard isEnabled, isInWindow else { return }
    sync(fresh: true)
  }

  private func sync(fresh: Bool) {
    guard let layer else { return }
    guard isEnabled, isInWindow, let animation = make(), animation.duration > 0 else {
      layer.removeAnimation(forKey: key)
      return
    }
    if !fresh, layer.animation(forKey: key) != nil { return }
    animation.repeatCount = .infinity
    animation.isRemovedOnCompletion = false
    animation.beginTime = 0
    // One cycle is there and back for an autoreversing loop.
    let cycle = animation.duration * (animation.autoreverses ? 2 : 1)
    animation.timeOffset = layer.convertTime(CACurrentMediaTime(), from: nil).truncatingRemainder(dividingBy: cycle)
    layer.add(animation, forKey: key)
  }
}

extension RenderServerLoop {
  /// The shared breath (`AmbientClock`) on `keyPath`: from `rest` to
  /// `trough` and back once per `Motion.breathPeriod`, on a sine curve, in
  /// phase with every other breath on screen.
  static func breath(layer: CALayer, key: String, keyPath: String, rest: Any, trough: Any) -> RenderServerLoop {
    RenderServerLoop(layer: layer, key: key) {
      let animation = CABasicAnimation(keyPath: keyPath)
      animation.fromValue = rest
      animation.toValue = trough
      animation.duration = AmbientClock.breathPeriod / 2
      animation.autoreverses = true
      animation.timingFunction = AmbientClock.breathTimingFunction
      return animation
    }
  }

  /// The shared sweep (`AmbientClock`) on `keyPath`: `from` to `to` once per
  /// `Motion.sweepPeriod` (or `fraction` of it, for a small spinner), at an
  /// even speed, in phase with every other sweep.
  static func sweep(layer: CALayer, key: String, keyPath: String, from: Any, to: Any, fraction: Double = 1) -> RenderServerLoop {
    RenderServerLoop(layer: layer, key: key) {
      let animation = CABasicAnimation(keyPath: keyPath)
      animation.fromValue = from
      animation.toValue = to
      animation.duration = AmbientClock.sweepPeriod * fraction
      animation.timingFunction = CAMediaTimingFunction(name: .linear)
      return animation
    }
  }
}
