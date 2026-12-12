import QuartzCore
import SwiftUI
import UIKit

extension View {
  /// DEBUG: registers this view's frame with `MotionProbe` as `name`, and with
  /// `followsGlass`, every layer drawn across its band too (SwiftUI glass has
  /// no view of its own). Nothing in Release.
  func motionProbeAnchor(_ name: String, followsGlass: Bool = false) -> some View {
    background {
      #if DEBUG || MOTION_PROBE
      MotionProbeAnchor(name: name, followsGlass: followsGlass)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      #endif
    }
  }
}

#if DEBUG || MOTION_PROBE
private struct MotionProbeAnchor: UIViewRepresentable {
  let name: String
  let followsGlass: Bool

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    MotionProbe.register(name, view: view) { [followsGlass] anchor in
      guard let window = anchor.window else { return [] }
      let own = MotionProbe.sample("anchor", layer: anchor.layer, in: window)
      guard followsGlass else { return [own] }
      return [own] + MotionProbe.layers(around: anchor, slack: 60, maxHeight: 80)
    }
    return view
  }

  func updateUIView(_ view: UIView, context: Context) {}
}

/// DEBUG-only on-device motion probe. Views register as sources; while a burst
/// runs, a display link samples every live source's *rendered* layers (their
/// presentation frames in window points) once per display frame and appends
/// JSON lines to `Documents/motion-probe.jsonl`. Geometry only: no text,
/// titles, or other content, and no logging.
///
/// Pull it from a phone with
/// `xcrun devicectl device copy from --device <udid> --domain-type appDataContainer
///  --domain-identifier ai.opencode.mobilecode --source Documents/motion-probe.jsonl --destination <dir>`.
///
/// Lines: `{"type":"burst",…}` when a source reports a change, then
/// `{"type":"frame","burst":N,"t":…,"src":…,"layers":[{"n","k","f":[x,y,w,h],"o","a"}]}`.
@MainActor
enum MotionProbe {
  struct Sample {
    /// A stable role ("glass", "label") or a layer identity for discovered layers.
    var name: String
    /// The layer's class, and its view's when it backs one.
    var kind: String
    /// Presentation frame in window points.
    var frame: CGRect
    var opacity: Float
    /// Core Animation animations attached to the layer this frame.
    var animations: Int
    /// UI copy a label draws ("Add", "3"), never user content.
    var text: String? = nil
    /// Resolved fill or text colour, `#rrggbb`.
    var color: String? = nil
    var fontSize: CGFloat? = nil
  }

  static func hex(_ color: UIColor, traits: UITraitCollection) -> String {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
    func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
    return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
  }

  /// Registers `view` (held weakly) as a source sampled by `sample` while a
  /// burst runs and the view is in a window. Register once, from `init` or
  /// `makeUIView`; a source goes when its view does.
  static func register(_ name: String, view: UIView, sample: @escaping @MainActor (UIView) -> [Sample]) {
    recorder.sources.removeAll { $0.view == nil || $0.view === view }
    recorder.sources.append(Source(name: name, view: view, sample: sample))
  }

  /// Samples every source for `duration` from now (extending a running burst),
  /// headed by an event line naming what changed.
  static func burst(_ source: String, event: String, duration: CFTimeInterval = 0.9) {
    recorder.burst(source: source, event: event, duration: duration)
  }

  /// One sample for `layer` (its presentation, if animating) in `window`.
  static func sample(_ name: String, layer: CALayer, in window: UIWindow) -> Sample {
    Sample(name: name, kind: kind(of: layer), frame: windowFrame(of: layer, in: window),
           opacity: (layer.presentation() ?? layer).opacity, animations: layer.animationKeys()?.count ?? 0)
  }

  /// Every layer drawn over `anchor`'s band (its frame widened by `slack`
  /// each side), no taller than `maxHeight`: how a SwiftUI-hosted effect such
  /// as glass, which has no view of its own, can be found and followed.
  static func layers(around anchor: UIView, slack: CGFloat, maxHeight: CGFloat, limit: Int = 4_000) -> [Sample] {
    guard let window = anchor.window else { return [] }
    let band = windowFrame(of: anchor.layer, in: window).insetBy(dx: -slack, dy: -8)
    var root: UIView = anchor
    while let parent = root.superview, !(parent is UIWindow) {
      root = parent
      if NSStringFromClass(type(of: parent)).contains("HostingView") { break }
    }
    var out: [Sample] = []
    var stack: [CALayer] = [root.layer]
    var visited = 0
    while let layer = stack.popLast(), visited < limit {
      visited += 1
      if layer.isHidden || layer === anchor.layer { continue }
      stack.append(contentsOf: (layer.sublayers ?? []).reversed())
      let frame = windowFrame(of: layer, in: window)
      // No width cap: a glass container can draw several shapes in one layer.
      guard frame.intersects(band), frame.height <= maxHeight, frame.width > 0.5, frame.height > 0.5 else { continue }
      let id = String(UInt(bitPattern: ObjectIdentifier(layer).hashValue) & 0xFFFFFF, radix: 16)
      var item = MotionProbe.sample("L" + id, layer: layer, in: window)
      item.frame = frame
      out.append(item)
    }
    return out
  }

  /// Walks the model chain and maps through each layer's presentation
  /// geometry by hand. `presentation().convert(_:to:)` reads a detached copy
  /// while a transition or a fresh animation is attached, which drops the
  /// ancestors' offsets for a frame (phone capture, Oct 21: labels 256 pt off).
  static func windowFrame(of layer: CALayer, in window: UIWindow) -> CGRect {
    var current: CALayer? = layer
    var rect = (layer.presentation() ?? layer).bounds
    while let model = current, model !== window.layer {
      let p = model.presentation() ?? model
      let b = p.bounds
      var t = CGAffineTransform(translationX: -b.minX - b.width * p.anchorPoint.x, y: -b.minY - b.height * p.anchorPoint.y)
      t = t.concatenating(CATransform3DGetAffineTransform(p.transform))
      t = t.concatenating(CGAffineTransform(translationX: p.position.x, y: p.position.y))
      rect = rect.applying(t)
      if let parent = model.superlayer {
        let pp = parent.presentation() ?? parent
        if !CATransform3DIsIdentity(pp.sublayerTransform) {
          let pb = pp.bounds
          let ax = pb.minX + pb.width * pp.anchorPoint.x, ay = pb.minY + pb.height * pp.anchorPoint.y
          var s = CGAffineTransform(translationX: -ax, y: -ay)
          s = s.concatenating(CATransform3DGetAffineTransform(pp.sublayerTransform))
          s = s.concatenating(CGAffineTransform(translationX: ax, y: ay))
          rect = rect.applying(s)
        }
      }
      current = model.superlayer
    }
    return rect
  }

  private static func kind(of layer: CALayer) -> String {
    let name = NSStringFromClass(type(of: layer))
    guard let view = layer.delegate as? UIView else { return name }
    return name + "/" + NSStringFromClass(type(of: view))
  }

  fileprivate static let recorder = Recorder()
}

private struct Source {
  let name: String
  weak var view: UIView?
  let sample: @MainActor (UIView) -> [MotionProbe.Sample]
}

@MainActor
private final class Recorder: NSObject {
  var sources: [Source] = []
  private var link: CADisplayLink?
  private var until: CFTimeInterval = 0
  private var burstID = 0
  private var lines: [String] = []
  /// Stops appending past this, so a forgotten probe can't fill the phone.
  private let maxBytes: UInt64 = 24 << 20

  private lazy var url: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
    .appendingPathComponent("motion-probe.jsonl")

  func burst(source: String, event: String, duration: CFTimeInterval) {
    burstID += 1
    let now = CACurrentMediaTime()
    let model = UIDevice.current.model
    let scale = AnimationTimeScale.shared.scale
    let wall = Date().timeIntervalSince1970
    lines.append(#"{"type":"burst","burst":\#(burstID),"t":\#(fmt(now)),"wall":\#(fmt(wall)),"scale":\#(fmt(scale)),"source":"\#(source)","event":"\#(event)","device":"\#(Self.machine)","model":"\#(model)"}"#)
    sample(now: now)
    // Slow motion stretches the animation in real time: record it all.
    until = max(until, now + duration / max(scale, 0.05))
    guard link == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  @objc private func tick(_ link: CADisplayLink) {
    let now = CACurrentMediaTime()
    sample(now: now, vsync: link.timestamp, target: link.targetTimestamp)
    if now >= until { stop() }
  }

  private func sample(now: CFTimeInterval, vsync: CFTimeInterval? = nil, target: CFTimeInterval? = nil) {
    for source in sources {
      guard let view = source.view, view.window != nil else { continue }
      let samples = source.sample(view)
      // Virtual time (`AnimationTimeScale`) is what animations advance on:
      // per-frame steps divide by it, so slow-motion captures still compare.
      let clock = AnimationTimeScale.shared
      var line = #"{"type":"frame","burst":\#(burstID),"t":\#(fmt(now)),"vt":\#(fmt(clock.now(at: now))),"scale":\#(fmt(clock.scale))"#
      if let vsync, let target { line += #","vsync":\#(fmt(vsync)),"target":\#(fmt(target))"# }
      line += #","src":"\#(source.name)","layers":["#
      line += samples.map { s in
        var extra = ""
        if let text = s.text { extra += #","x":"\#(text.replacingOccurrences(of: "\"", with: ""))""# }
        if let color = s.color { extra += #","c":"\#(color)""# }
        if let size = s.fontSize { extra += #","fs":\#(fmt(size))"# }
        return #"{"n":"\#(s.name)","k":"\#(s.kind)","f":[\#(fmt(s.frame.minX)),\#(fmt(s.frame.minY)),\#(fmt(s.frame.width)),\#(fmt(s.frame.height))],"o":\#(fmt(Double(s.opacity))),"a":\#(s.animations)\#(extra)}"#
      }.joined(separator: ",")
      line += "]}"
      lines.append(line)
    }
    // A slow-motion burst runs for seconds: don't hold it all until it ends.
    if lines.count >= 480 { flush() }
  }

  private func stop() {
    link?.invalidate()
    link = nil
    flush()
  }

  private func flush() {
    guard !lines.isEmpty, let url else { return }
    let data = Data((lines.joined(separator: "\n") + "\n").utf8)
    lines.removeAll(keepingCapacity: true)
    let manager = FileManager.default
    if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
    do {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      guard try handle.seekToEnd() + UInt64(data.count) <= maxBytes else { return }
      try handle.write(contentsOf: data)
    } catch {
      AppLog.app.error("Couldn’t write motion probe: \((error as NSError).code)")
    }
  }

  private func fmt(_ value: CGFloat) -> String { fmt(Double(value)) }
  private func fmt(_ value: Double) -> String { String(format: "%.4f", value) }

  private static let machine: String = {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
  }()
}
#endif
