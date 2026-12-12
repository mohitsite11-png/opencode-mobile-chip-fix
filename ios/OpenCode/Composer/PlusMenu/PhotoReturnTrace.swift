#if DEBUG
import SwiftUI
import UIKit

/// Report-only probe: the whole return, even frames where SwiftUI did not
/// reevaluate a body. Mounted behind the composer, never over its input.
@MainActor enum PhotoReturnTrace {
  static weak var composer: UIView?
  static weak var attachments: UIView?
  static weak var transcript: TranscriptListViewController?
  static var sheet = CGRect.zero
  static var summary = ""
  private static var capture: Capture?
  private static let profilesBodies = ProcessInfo.processInfo.arguments.contains("-lab-photo-profile")

  static func bodyChanges<V: View>(_ view: V.Type) {
    guard profilesBodies else { return }
    V._printChanges()
    mark("body-\(String(describing: V.self))")
  }

  static func mark(_ name: String) {
    capture?.sample(event: name)
  }

  static func begin() {
    capture?.stop()
    summary = ""
    capture = Capture()
  }

  private final class Capture: NSObject {
    var link: CADisplayLink?
    let started = CACurrentMediaTime()
    var rows: [[Double]] = []
    var frames: [[String: Any]] = []
    override init() {
      super.init()
      let link = CADisplayLink(target: self, selector: #selector(tick))
      self.link = link
      link.add(to: .main, forMode: .common)
      sample(event: "begin")
    }
    func stop() { link?.invalidate(); link = nil }
    @objc func tick(_ link: CADisplayLink) {
      sample(event: "frame")
      frames[frames.count - 1]["displayMs"] = (link.timestamp - started) * 1000
      frames[frames.count - 1]["targetMs"] = (link.targetTimestamp - started) * 1000
      let time = (CACurrentMediaTime() - started) * 1000
      if let view = composer, let window = view.window,
         let origin = PhotoFlightLayout.drawnOrigin(of: view.layer, in: window.layer) {
        let size = (view.layer.presentation() ?? view.layer).bounds.size
        var alpha: Float = 1
        var layer: CALayer? = view.layer
        while let current = layer {
          let drawn = current.presentation() ?? current
          alpha *= drawn.isHidden ? 0 : drawn.opacity
          layer = current.superlayer
        }
        rows.append([time, origin.x, origin.y, size.width, size.height, Double(alpha), sheet.minX, sheet.minY, sheet.width, sheet.height])
      } else {
        rows.append([time, 0, 0, 0, 0, 0, sheet.minX, sheet.minY, sheet.width, sheet.height])
      }
      if time >= 1800 {
        stop()
        if let data = try? JSONSerialization.data(withJSONObject: rows) {
          summary = String(decoding: data, as: UTF8.self)
        }
        if let data = try? JSONSerialization.data(withJSONObject: frames) {
          do {
            try data.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("photo-return.json"))
          } catch {
            AppLog.app.error("Couldn’t write photo return trace: \((error as NSError).code)")
          }
        }
      }
    }

    func sample(event: String) {
      guard link != nil else { return }
      func rect(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height] }
      func shown(_ view: UIView?) -> [Double] {
        guard let view, let window = view.window else { return [] }
        let layer = view.layer.presentation() ?? view.layer
        return rect(layer.convert(layer.bounds, to: window.layer.presentation() ?? window.layer))
      }
      var f: [String: Any] = ["ms": (CACurrentMediaTime() - started) * 1000, "event": event,
        "composer": shown(composer), "attachments": shown(attachments), "sheet": rect(sheet)]
      if let t = transcript, let list = t.collectionView {
        f["offset"] = list.contentOffset.y
        f["presentedOffset"] = (list.layer.presentation() ?? list.layer).bounds.minY
        f["inset"] = list.contentInset.bottom
        f["safeBottom"] = list.safeAreaInsets.bottom
        f["list"] = shown(list)
        f["tail"] = shown(list.visibleCells.max(by: { $0.frame.maxY < $1.frame.maxY }))
        f["composerHeight"] = t.composerHeight
        f["targetHeight"] = t.targetComposerHeight
        f["keyboardInset"] = t.keyboardInset
        f["placedObstruction"] = t.placedComposerObstruction
        f["keyboardGuide"] = rect(list.window?.keyboardLayoutGuide.layoutFrame ?? .zero)
        f["drawnOffset"] = t.drawnOffset
        f["shift"] = t.keyboardMove?.totalShift
        f["shiftFrom"] = t.keyboardMove?.totalShiftFrom
        f["landsOnArrival"] = t.keyboardMove?.landsOnArrival
        f["keyboardCurve"] = t.keyboardMove?.curve.description
        f["animations"] = list.layer.animationKeys() ?? []
      }
      frames.append(f)
    }
  }
}

struct PhotoReturnComposerProbe: UIViewRepresentable {
  var isAttachment = false
  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    if isAttachment { PhotoReturnTrace.attachments = view }
    else { PhotoReturnTrace.composer = view }
    if !isAttachment, ProcessInfo.processInfo.arguments.contains("-lab-photo-profile") {
      do {
        try String(ProcessInfo.processInfo.processIdentifier).write(
          to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("photo-profile.pid"),
          atomically: true, encoding: .utf8
        )
      } catch { AppLog.app.error("Couldn’t write photo profile PID: \((error as NSError).code)") }
    }
    return view
  }
  func updateUIView(_ view: UIView, context: Context) {}
}
#endif
