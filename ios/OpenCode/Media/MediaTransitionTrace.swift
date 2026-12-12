#if DEBUG
import UIKit

/// `-lab-media-trace`: follows the full-screen image in flight frame by
/// frame (its on-screen frame and corner radius, the backdrop, and whether
/// the thumbnail is out of the transcript), so UI tests can check the open,
/// the drag, the spring back, and the flight home. The log outlives the
/// viewer on a window of its own, as the `media-trace` element's value:
/// one line per phase, `name|source x,y,w,h,r|rest x,y,w,h|page x,y,w,h|`
/// then `x,y,w,h,r,backdrop,sourceAlpha,t` samples separated by spaces
/// (`t`: seconds since the phase began, so steps compare per 120 Hz frame).
@MainActor
final class MediaTransitionTrace {
  static let isEnabled = ProcessInfo.processInfo.arguments.contains("-lab-media-trace")

  private struct Phase {
    var name: String
    var source: (CGRect, CGFloat)?
    var rest: CGRect
    var start = CACurrentMediaTime()
    var samples: [String] = []
  }

  private static var lines: [String] = [] {
    didSet { trace.value = lines.joined(separator: "\n") }
  }
  private static var trace = LabTraceWindow(identifier: "media-trace", label: "Media trace")

  private var phase: Phase?
  private weak var flight: UIView?
  private weak var backdrop: UIView?
  private weak var state: MediaViewerState?
  private var link: CADisplayLink?

  func begin(_ name: String, flight: UIView, backdrop: UIView, source: (CGRect, CGFloat)?, rest: CGRect, state: MediaViewerState) {
    guard Self.isEnabled else { return }
    if let current = phase?.name { end(current) }
    Self.trace.install(in: flight.window, initialValue: Self.lines.joined(separator: "\n"))
    self.flight = flight
    self.backdrop = backdrop
    self.state = state
    phase = Phase(name: name, source: source, rest: rest)
    // Where it leaves from, before the display link's first tick.
    sample()
    let link = DisplayLinkTarget.link { [weak self] _ in self?.sample() }
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    self.link = link
  }

  func end(_ name: String) {
    guard Self.isEnabled, self.phase?.name == name else { return }
    sample()
    guard let phase = self.phase else { return }
    link?.invalidate()
    link = nil
    self.phase = nil
    let source = phase.source.map { Self.format($0.0) + "," + Self.number($0.1) } ?? "-"
    let page = state?.mediaFrame.map(Self.format) ?? "-"
    let line = [phase.name, "source " + source, "rest " + Self.format(phase.rest), "page " + page, phase.samples.joined(separator: " ")]
      .joined(separator: "|")
    Self.lines.append(line)
  }

  fileprivate func sample() {
    guard phase != nil, let flight, let window = flight.window else { return }
    if flight.layer.presentation() == nil, !(flight.layer.animationKeys() ?? []).isEmpty { return }
    let layer = flight.layer.presentation() ?? flight.layer
    let frame = flight.superview?.layer.convert(layer.frame, to: window.layer) ?? layer.frame
    let backdrop = (backdrop?.layer.presentation() ?? backdrop?.layer)?.opacity ?? 0
    let sourceAlpha = MediaZoomSources.shared.view(for: state?.sourceID).map { $0.alpha } ?? -1
    let time = CACurrentMediaTime() - (phase?.start ?? 0)
    phase?.samples.append([Self.format(frame), Self.number(layer.cornerRadius), Self.number(CGFloat(backdrop)), Self.number(sourceAlpha), String(format: "%.4f", time)]
      .joined(separator: ","))
  }

  private static func number(_ value: CGFloat) -> String {
    String(format: "%.2f", value)
  }

  private static func format(_ rect: CGRect) -> String {
    [rect.minX, rect.minY, rect.width, rect.height].map(number).joined(separator: ",")
  }
}
#endif
