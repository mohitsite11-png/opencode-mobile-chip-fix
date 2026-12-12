import QuartzCore

/// Holds a display link's callback without retaining the owner.
final class DisplayLinkTarget: NSObject {
  let onTick: (CADisplayLink) -> Void
  init(onTick: @escaping (CADisplayLink) -> Void) { self.onTick = onTick }

  @MainActor @objc func tick(_ link: CADisplayLink) { onTick(link) }

  @MainActor static func link(
    preferredFrameRateRange: CAFrameRateRange? = nil,
    onTick: @escaping (CADisplayLink) -> Void
  ) -> CADisplayLink {
    let link = CADisplayLink(target: DisplayLinkTarget(onTick: onTick), selector: #selector(tick(_:)))
    if let preferredFrameRateRange {
      link.preferredFrameRateRange = preferredFrameRateRange
    }
    link.add(to: .main, forMode: .common)
    return link
  }
}
