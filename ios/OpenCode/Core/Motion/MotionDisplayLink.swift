import QuartzCore
import UIKit

/// Shared 120 Hz ProMotion display-link driver clocked through `AnimationTimeScale`.
///
/// Replaces ad-hoc `CADisplayLink` target proxies across the app. Every link
/// requests `CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)`,
/// registers on `.main` in `.common` mode through a weak target proxy, and
/// derives `dt` and `now` from `link.targetTimestamp` via
/// `AnimationTimeScale.shared.sample` so frame steps never read raw
/// wall-clock `CACurrentMediaTime()`.
@MainActor
final class MotionDisplayLink {
  nonisolated static let proMotionRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

  enum Action: Equatable, Sendable {
    case `continue`
    case stop
  }

  struct Tick: Equatable, Sendable {
    let sample: AnimationTimeScale.FrameSample
    var dt: CGFloat { CGFloat(sample.dt) }
    var now: CFTimeInterval { sample.virtualNow }
    var rawFrameDuration: CFTimeInterval { sample.rawFrameDuration }
    var scale: Double { sample.scale }
  }

  let surface: String
  let maxFrames: Double
  private let onTick: @MainActor (Tick) -> Action
  private var link: CADisplayLink?
  private var previousTargetTimestamp: CFTimeInterval = 0

  var isRunning: Bool { link != nil }

  init(
    surface: String,
    maxFrames: Double = 2,
    onTick: @escaping @MainActor (Tick) -> Action
  ) {
    self.surface = surface
    self.maxFrames = maxFrames
    self.onTick = onTick
  }

  func start() {
    guard link == nil else { return }
    previousTargetTimestamp = 0
    let link = CADisplayLink(target: Target(self), selector: #selector(Target.fire(_:)))
    link.preferredFrameRateRange = Self.proMotionRange
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  func stop() {
    link?.invalidate()
    link = nil
    previousTargetTimestamp = 0
  }

  fileprivate func step(_ link: CADisplayLink) {
    let sample = AnimationTimeScale.shared.sample(
      timestamp: link.timestamp,
      targetTimestamp: link.targetTimestamp,
      previousTargetTimestamp: &previousTargetTimestamp,
      maxFrames: maxFrames
    )
    let action = onTick(Tick(sample: sample))
    if action == .stop {
      stop()
    }
  }
}

private final class Target: NSObject {
  weak var owner: MotionDisplayLink?

  init(_ owner: MotionDisplayLink) {
    self.owner = owner
  }

  @MainActor @objc func fire(_ link: CADisplayLink) {
    guard let owner else {
      link.invalidate()
      return
    }
    owner.step(link)
  }
}
