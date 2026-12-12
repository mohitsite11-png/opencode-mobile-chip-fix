import AppKit
import CoreGraphics
import CoreText
import Darwin
import Foundation

signal(SIGPIPE, SIG_IGN)

// Renders a crisp 60 fps RGBA HUD pill stream to stdout for ffmpeg rawvideo input:
//   render-hud --frames N --fps 60 --speed 0.25 --lead 0.15 --label "stream-text · steady" [--width 560] [--height 56]

var frames = 60
var fps = 60.0
var speed = 1.0
var lead = 0.15
var label = "moment"
var width = 880
var height = 68

var args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
  switch args[i] {
  case "--frames": frames = Int(args[i + 1]) ?? 60; i += 2
  case "--fps": fps = Double(args[i + 1]) ?? 60.0; i += 2
  case "--speed": speed = Double(args[i + 1]) ?? 1.0; i += 2
  case "--lead": lead = Double(args[i + 1]) ?? 0.15; i += 2
  case "--label": label = args[i + 1]; i += 2
  case "--width": width = Int(args[i + 1]) ?? 880; i += 2
  case "--height": height = Int(args[i + 1]) ?? 68; i += 2
  default: i += 1
  }
}

let bytesPerRow = width * 4
var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
let colorSpace = CGColorSpaceCreateDeviceRGB()
let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

let speedText: String
if abs(speed - 1.0) < 1e-4 {
  speedText = "1×"
} else {
  let slowFactor = Int((1.0 / speed).rounded())
  let cleanSpeed = String(format: "%g", speed)
  speedText = "\(cleanSpeed)× (\(slowFactor)× slow)"
}

let fontScale = min(1.0, max(0.48, CGFloat(width) / 860.0))
let monoFont = NSFont.monospacedSystemFont(ofSize: round(25 * fontScale), weight: .semibold)
let labelFont = NSFont.systemFont(ofSize: round(23 * fontScale), weight: .medium)
let badgeFont = NSFont.monospacedSystemFont(ofSize: round(24 * fontScale), weight: .bold)

let textAttrs: [NSAttributedString.Key: Any] = [
  .font: monoFont,
  .foregroundColor: NSColor(calibratedWhite: 0.98, alpha: 1.0),
]
let dimAttrs: [NSAttributedString.Key: Any] = [
  .font: labelFont,
  .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 1.0),
]
let badgeAttrs: [NSAttributedString.Key: Any] = [
  .font: badgeFont,
  .foregroundColor: abs(speed - 1.0) < 1e-4
    ? NSColor(calibratedRed: 0.65, green: 0.88, blue: 1.0, alpha: 1.0)
    : NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.36, alpha: 1.0),
]

let leadFrames = Int((lead * fps).rounded())

buffer.withUnsafeMutableBytes { rawPtr in
  guard let baseAddress = rawPtr.baseAddress,
        let ctx = CGContext(
          data: baseAddress,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: bytesPerRow,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        )
  else {
    exit(1)
  }

  let pillRect = CGRect(x: 4, y: 4, width: CGFloat(width - 8), height: CGFloat(height - 8))
  let pillPath = CGPath(roundedRect: pillRect, cornerWidth: CGFloat(height - 8) / 2, cornerHeight: CGFloat(height - 8) / 2, transform: nil)

  for f in 0..<max(1, frames) {
    memset(baseAddress, 0, bytesPerRow * height)

    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.84))
    ctx.fillPath()

    ctx.addPath(pillPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
    ctx.setLineWidth(1.5)
    ctx.strokePath()

    let relFrame = f - leadFrames
    let wallSec = Double(relFrame) / fps
    let virtSec = wallSec * speed
    let sign = virtSec >= -1e-6 ? "+" : "-"
    let absVirt = abs(virtSec)
    let timeStr = abs(speed - 1.0) < 1e-4
      ? String(format: "%@%.2fs", sign, absVirt)
      : String(format: "v%@%.3fs", sign, absVirt)
    let frameStr = String(format: "F%03d", f)

    let composed = NSMutableAttributedString()
    composed.append(NSAttributedString(string: speedText, attributes: badgeAttrs))
    composed.append(NSAttributedString(string: "  \(timeStr)  \(frameStr)", attributes: textAttrs))
    if !label.isEmpty {
      composed.append(NSAttributedString(string: "  ·  \(label)", attributes: dimAttrs))
    }

    let line = CTLineCreateWithAttributedString(composed)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    let x = max(20, (CGFloat(width) - lineWidth) * 0.5)
    let y = (CGFloat(height) - (ascent + descent)) * 0.5 + descent

    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, ctx)
    ctx.restoreGState()

    let written = write(STDOUT_FILENO, baseAddress, bytesPerRow * height)
    if written < bytesPerRow * height {
      exit(0)
    }
  }
}
