import ComposableArchitecture
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// Lightweight off-main-thread SVG rasterizer for project favicons and logos
/// (`<svg>`, `<g>`, `<rect>`, `<circle>`, `<ellipse>`, `<line>`, `<polygon>`,
/// `<polyline>`, `<path>`, local `<image>` and Composer background paints).
/// Unsupported image layers return nil so the tile falls back
/// to the project's initial.
nonisolated enum ProjectSVGRasterizer {
  static func rasterize(data: Data, side: Int, depth: Int = 0) -> CGImage? {
    guard depth <= 2, data.count <= ProjectIcon.maxInputBytes,
          side > 0, side <= ProjectIcon.maximumPixels else { return nil }
    let parser = SVGDocumentParser(data: data)
    guard let document = parser.parse(),
          document.viewBox.width > 0,
          document.viewBox.height > 0,
          !document.commands.isEmpty
    else { return nil }

    guard let context = CGContext(
      data: nil,
      width: side,
      height: side,
      bitsPerComponent: 8,
      bytesPerRow: side * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return nil }

    context.interpolationQuality = .high
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)

    // Flip to SVG top-left coordinate system.
    context.translateBy(x: 0, y: CGFloat(side))
    context.scaleBy(x: 1, y: -1)

    let scale = min(CGFloat(side) / document.viewBox.width, CGFloat(side) / document.viewBox.height)
    let offsetX = (CGFloat(side) - document.viewBox.width * scale) / 2
    let offsetY = (CGFloat(side) - document.viewBox.height * scale) / 2
    context.translateBy(x: offsetX, y: offsetY)
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -document.viewBox.minX, y: -document.viewBox.minY)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    // A second parse, only for an icon that paints with a gradient.
    let gradients = document.commands.contains { $0.gradient != nil } ? ProjectSVGPaint.gradients(in: data) : [:]
    for command in document.commands {
      context.saveGState()
      if command.opacity < 1 {
        context.setAlpha(command.opacity)
      }
      if let bytes = command.imageData {
        // XMLParser cannot parse a child document from inside a delegate callback.
        let decoded = ProjectIcon.looksLikeSVG(bytes)
          ? rasterize(data: bytes, side: side, depth: depth + 1)
          : ProjectIcon.decodeRaster(data: bytes)
        guard let image = decoded else { return nil }
        let rect = command.path.boundingBoxOfPath
        let scale = min(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        context.translateBy(x: rect.midX - width / 2, y: rect.midY + height / 2)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()
        continue
      }
      if let id = command.gradient, let gradient = gradients[id] {
        context.saveGState()
        context.addPath(command.path)
        context.clip(using: command.evenOdd ? .evenOdd : .winding)
        gradient.draw(in: context, bounds: command.path.boundingBoxOfPath)
        context.restoreGState()
      }
      if let fill = command.fill {
        context.setFillColor(CGColor(colorSpace: colorSpace, components: [fill.r, fill.g, fill.b, fill.a])!)
        context.addPath(command.path)
        context.fillPath(using: command.evenOdd ? .evenOdd : .winding)
      }
      if let stroke = command.stroke, command.strokeWidth > 0 {
        context.setStrokeColor(CGColor(colorSpace: colorSpace, components: [stroke.r, stroke.g, stroke.b, stroke.a])!)
        context.setLineWidth(command.strokeWidth)
        context.setLineCap(command.lineCap)
        context.setLineJoin(command.lineJoin)
        context.addPath(command.path)
        context.strokePath()
      }
      context.restoreGState()
    }
    return context.makeImage()
  }

  fileprivate struct RGBA: Equatable {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat
    var a: CGFloat
  }

  fileprivate struct DrawCommand {
    var path: CGPath
    var fill: RGBA?
    var evenOdd: Bool
    var stroke: RGBA?
    var strokeWidth: CGFloat
    var lineCap: CGLineCap
    var lineJoin: CGLineJoin
    var opacity: CGFloat
    var imageData: Data? = nil
    var gradient: String? = nil
  }

  fileprivate struct StyleState {
    var fill: RGBA? = RGBA(r: 0, g: 0, b: 0, a: 1)
    var fillOpacity: CGFloat = 1
    var evenOdd: Bool = false
    var stroke: RGBA? = nil
    var strokeOpacity: CGFloat = 1
    var strokeWidth: CGFloat = 1
    var lineCap: CGLineCap = .butt
    var lineJoin: CGLineJoin = .miter
    var opacity: CGFloat = 1
    var gradient: String? = nil
  }

  fileprivate struct Document {
    var viewBox: CGRect
    var commands: [DrawCommand]
  }

  private final class SVGDocumentParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var imageCount = 0
    private var invalidImage = false
    private var viewBox: CGRect?
    private var commands: [DrawCommand] = []
    private var styleStack: [StyleState] = [StyleState()]
    private var ignoredDepth = 0

    private static let ignoredElements: Set<String> = [
      "defs", "style", "script", "clippath", "mask", "lineargradient", "radialgradient",
      "filter", "title", "desc", "metadata", "symbol",
    ]

    init(data: Data) {
      self.data = data
    }

    func parse() -> Document? {
      let parser = XMLParser(data: data)
      parser.delegate = self
      parser.shouldProcessNamespaces = false
      parser.shouldReportNamespacePrefixes = false
      parser.shouldResolveExternalEntities = false
      guard parser.parse(), !invalidImage else { return nil }
      return Document(viewBox: viewBox ?? CGRect(x: 0, y: 0, width: 64, height: 64), commands: commands)
    }

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let tag = elementName.lowercased()
      if ignoredDepth > 0 || Self.ignoredElements.contains(tag) {
        ignoredDepth += 1
        return
      }

      var attributes = attributeDict
      if let inlineStyle = attributeDict["style"] {
        for pair in inlineStyle.split(separator: ";") {
          let parts = pair.split(separator: ":", maxSplits: 1)
          if parts.count == 2 {
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if attributes[key] == nil { attributes[key] = value }
          }
        }
      }

      var style = styleStack.last ?? StyleState()
      applyStyle(attributes: attributes, to: &style)
      styleStack.append(style)

      switch tag {
      case "svg":
        if let parsed = Self.parseViewBox(attributes) {
          if viewBox == nil || viewBox == CGRect(x: 0, y: 0, width: 512, height: 512) {
            viewBox = parsed
          }
        }
      case "rect":
        let w = Self.number(attributes["width"]) ?? 0
        let h = Self.number(attributes["height"]) ?? 0
        let x = Self.number(attributes["x"]) ?? 0
        let y = Self.number(attributes["y"]) ?? 0
        guard w > 0, h > 0, w <= 65_536, h <= 65_536, abs(x) <= 65_536, abs(y) <= 65_536 else { break }
        let rawRx = Self.number(attributes["rx"]) ?? Self.number(attributes["ry"]) ?? 0
        let rawRy = Self.number(attributes["ry"]) ?? rawRx
        let rx = max(0, min(rawRx, (w / 2).nextDown))
        let ry = max(0, min(rawRy, (h / 2).nextDown))
        let rect = CGRect(x: x, y: y, width: w, height: h)
        let path = rx > 0 && ry > 0
          ? CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
          : CGPath(rect: rect, transform: nil)
        appendCommand(path: path, style: style)
      case "circle":
        let r = Self.number(attributes["r"]) ?? 0
        let cx = Self.number(attributes["cx"]) ?? 0
        let cy = Self.number(attributes["cy"]) ?? 0
        guard r > 0, r <= 65_536, abs(cx) <= 65_536, abs(cy) <= 65_536 else { break }
        let path = CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), transform: nil)
        appendCommand(path: path, style: style)
      case "ellipse":
        let rx = Self.number(attributes["rx"]) ?? 0
        let ry = Self.number(attributes["ry"]) ?? 0
        let cx = Self.number(attributes["cx"]) ?? 0
        let cy = Self.number(attributes["cy"]) ?? 0
        guard rx > 0, ry > 0, rx <= 65_536, ry <= 65_536, abs(cx) <= 65_536, abs(cy) <= 65_536 else { break }
        let path = CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2), transform: nil)
        appendCommand(path: path, style: style)
      case "line":
        let x1 = Self.number(attributes["x1"]) ?? 0
        let y1 = Self.number(attributes["y1"]) ?? 0
        let x2 = Self.number(attributes["x2"]) ?? 0
        let y2 = Self.number(attributes["y2"]) ?? 0
        guard abs(x1) <= 65_536, abs(y1) <= 65_536, abs(x2) <= 65_536, abs(y2) <= 65_536 else { break }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x1, y: y1))
        path.addLine(to: CGPoint(x: x2, y: y2))
        appendCommand(path: path, style: style)
      case "polygon", "polyline":
        guard let points = attributes["points"] else { break }
        let values = Self.parseNumbers(points)
        guard values.count >= 4 else { break }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: values[0], y: values[1]))
        var idx = 2
        while idx + 1 < values.count {
          path.addLine(to: CGPoint(x: values[idx], y: values[idx + 1]))
          idx += 2
        }
        if tag == "polygon" { path.closeSubpath() }
        appendCommand(path: path, style: style)
      case "path":
        guard let d = attributes["d"], let path = SVGPathParser.parse(d) else { break }
        appendCommand(path: path, style: style)
      case "image":
        imageCount += 1
        guard imageCount <= 8,
              let source = attributes["href"] ?? attributes["xlink:href"],
              source.utf8.count <= ProjectIcon.maxInputBytes,
              let bytes = ProjectIcon.decodeDataURL(source),
              bytes.count <= ProjectIcon.maxInputBytes,
              let width = Self.number(attributes["width"]),
              let height = Self.number(attributes["height"]),
              width > 0, height > 0, width <= 65_536, height <= 65_536
        else {
          invalidImage = true
          parser.abortParsing()
          return
        }
        let x = Self.number(attributes["x"]) ?? 0
        let y = Self.number(attributes["y"]) ?? 0
        guard abs(x) <= 65_536, abs(y) <= 65_536 else {
          invalidImage = true
          parser.abortParsing()
          return
        }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        appendCommand(path: CGPath(rect: rect, transform: nil), style: style, imageData: bytes)
      default:
        break
      }
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      if ignoredDepth > 0 {
        ignoredDepth -= 1
        return
      }
      if styleStack.count > 1 {
        styleStack.removeLast()
      }
    }

    private func appendCommand(path: CGPath, style: StyleState, imageData: Data? = nil) {
      var fill = style.fill
      if var f = fill {
        f.a *= style.fillOpacity
        fill = f.a > 0 ? f : nil
      }
      var stroke = style.stroke
      if var s = stroke {
        s.a *= style.strokeOpacity
        stroke = s.a > 0 ? s : nil
      }
      guard imageData != nil || style.gradient != nil || fill != nil || (stroke != nil && style.strokeWidth > 0) else { return }
      commands.append(
        DrawCommand(
          path: path,
          fill: fill,
          evenOdd: style.evenOdd,
          stroke: stroke,
          strokeWidth: style.strokeWidth,
          lineCap: style.lineCap,
          lineJoin: style.lineJoin,
          opacity: style.opacity,
          imageData: imageData,
          gradient: style.gradient
        )
      )
    }

    private func applyStyle(attributes: [String: String], to style: inout StyleState) {
      if let fillAttr = attributes["fill"] {
        style.gradient = ProjectSVGPaint.reference(fillAttr)
        if fillAttr.caseInsensitiveCompare("none") == .orderedSame || fillAttr.lowercased().hasPrefix("url(") {
          style.fill = nil
        } else if let color = Self.parseColor(fillAttr) {
          style.fill = color
        }
      }
      if let fillOp = Self.number(attributes["fill-opacity"]) {
        style.fillOpacity = min(max(fillOp, 0), 1)
      }
      if let rule = attributes["fill-rule"] ?? attributes["clip-rule"] {
        style.evenOdd = rule.caseInsensitiveCompare("evenodd") == .orderedSame
      }
      if let strokeAttr = attributes["stroke"] {
        if strokeAttr.caseInsensitiveCompare("none") == .orderedSame || strokeAttr.lowercased().hasPrefix("url(") {
          style.stroke = nil
        } else if let color = Self.parseColor(strokeAttr) {
          style.stroke = color
        }
      }
      if let strokeOp = Self.number(attributes["stroke-opacity"]) {
        style.strokeOpacity = min(max(strokeOp, 0), 1)
      }
      if let width = Self.number(attributes["stroke-width"]) {
        style.strokeWidth = max(0, width)
      }
      if let cap = attributes["stroke-linecap"]?.lowercased() {
        style.lineCap = switch cap {
        case "round": .round
        case "square": .square
        default: .butt
        }
      }
      if let join = attributes["stroke-linejoin"]?.lowercased() {
        style.lineJoin = switch join {
        case "round": .round
        case "bevel": .bevel
        default: .miter
        }
      }
      if let op = Self.number(attributes["opacity"]) {
        style.opacity *= min(max(op, 0), 1)
      }
    }

    private static func parseViewBox(_ attributes: [String: String]) -> CGRect? {
      if let vb = attributes["viewBox"] ?? attributes["viewbox"] {
        let nums = parseNumbers(vb)
        if nums.count == 4,
           abs(nums[0]) <= 65_536, abs(nums[1]) <= 65_536,
           nums[2] > 0, nums[3] > 0,
           nums[2] <= 65_536, nums[3] <= 65_536
        {
          return CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
        }
      }
      if let w = number(attributes["width"]),
         let h = number(attributes["height"]),
         w > 0, h > 0, w <= 65_536, h <= 65_536
      {
        return CGRect(x: 0, y: 0, width: w, height: h)
      }
      return nil
    }

    private static func number(_ raw: String?) -> CGFloat? {
      guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
      if text.hasSuffix("px") { text.removeLast(2) }
      guard let value = Double(text), value.isFinite else { return nil }
      return CGFloat(value)
    }

    static func parseNumbers(_ text: String) -> [CGFloat] {
      var results: [CGFloat] = []
      var current = ""
      var hasDot = false
      var chars = text.makeIterator()
      func appendFinite(_ raw: String) {
        if let v = Double(raw), v.isFinite, abs(v) <= 65_536 {
          results.append(CGFloat(v))
        }
      }
      while let ch = chars.next() {
        if ch.isNumber {
          current.append(ch)
        } else if ch == "." {
          if hasDot {
            appendFinite(current)
            current = "0."
          } else {
            hasDot = true
            current.append(ch)
          }
        } else if ch == "-" || ch == "+" {
          if !current.isEmpty && current.last != "e" && current.last != "E" {
            appendFinite(current)
            current = String(ch)
            hasDot = false
          } else {
            current.append(ch)
          }
        } else if ch == "e" || ch == "E" {
          current.append(ch)
        } else {
          if !current.isEmpty {
            appendFinite(current)
            current = ""
            hasDot = false
          }
        }
      }
      if !current.isEmpty {
        appendFinite(current)
      }
      return results
    }

    private static func parseColor(_ raw: String) -> RGBA? {
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let color = ProjectSVGPaint.color(text),
         let converted = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
         let components = converted.components, components.count == 4 {
        return RGBA(r: components[0], g: components[1], b: components[2], a: components[3])
      }
      switch text {
      case "white", "currentcolor": return RGBA(r: 1, g: 1, b: 1, a: 1)
      case "black": return RGBA(r: 0, g: 0, b: 0, a: 1)
      case "transparent": return RGBA(r: 0, g: 0, b: 0, a: 0)
      default: break
      }
      if text.hasPrefix("#") {
        let hex = String(text.dropFirst())
        if hex.count == 3 {
          let chars = Array(hex)
          guard let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                let b = UInt8(String([chars[2], chars[2]]), radix: 16)
          else { return nil }
          return RGBA(r: CGFloat(r) / 255, g: CGFloat(g) / 255, b: CGFloat(b) / 255, a: 1)
        }
        if hex.count == 6, let val = UInt32(hex, radix: 16) {
          return RGBA(
            r: CGFloat((val >> 16) & 0xff) / 255,
            g: CGFloat((val >> 8) & 0xff) / 255,
            b: CGFloat(val & 0xff) / 255,
            a: 1
          )
        }
        if hex.count == 8, let val = UInt32(hex, radix: 16) {
          return RGBA(
            r: CGFloat((val >> 24) & 0xff) / 255,
            g: CGFloat((val >> 16) & 0xff) / 255,
            b: CGFloat((val >> 8) & 0xff) / 255,
            a: CGFloat(val & 0xff) / 255
          )
        }
      }
      if text.hasPrefix("rgb") {
        let nums = parseNumbers(text)
        if nums.count >= 3 {
          let a = nums.count >= 4 ? min(max(nums[3], 0), 1) : 1
          return RGBA(r: nums[0] / 255, g: nums[1] / 255, b: nums[2] / 255, a: a)
        }
      }
      return nil
    }
  }
}

/// Parses SVG `<path d="...">` commands into a `CGPath`.
nonisolated private enum SVGPathParser {
  private enum Token {
    case command(Character)
    case number(CGFloat)
  }

  static func parse(_ d: String) -> CGPath? {
    let tokens = tokenize(d)
    guard !tokens.isEmpty else { return nil }
    let path = CGMutablePath()
    var index = 0
    var currentCmd: Character = "M"
    var current = CGPoint.zero
    var start = CGPoint.zero
    var lastControl: CGPoint?

    func nextNumber() -> CGFloat? {
      guard index < tokens.count, case let .number(value) = tokens[index] else { return nil }
      index += 1
      return value
    }

    while index < tokens.count {
      if case let .command(cmd) = tokens[index] {
        currentCmd = cmd
        index += 1
        if cmd == "Z" || cmd == "z" {
          path.closeSubpath()
          current = start
          lastControl = nil
          continue
        }
      }

      switch currentCmd {
      case "M", "m":
        guard let x = nextNumber(), let y = nextNumber() else { return path }
        let pt = currentCmd == "m" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.move(to: pt)
        current = pt
        start = pt
        lastControl = nil
        currentCmd = currentCmd == "m" ? "l" : "L"
      case "L", "l":
        guard let x = nextNumber(), let y = nextNumber() else { return path }
        let pt = currentCmd == "l" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addLine(to: pt)
        current = pt
        lastControl = nil
      case "H", "h":
        guard let x = nextNumber() else { return path }
        let pt = CGPoint(x: currentCmd == "h" ? current.x + x : x, y: current.y)
        path.addLine(to: pt)
        current = pt
        lastControl = nil
      case "V", "v":
        guard let y = nextNumber() else { return path }
        let pt = CGPoint(x: current.x, y: currentCmd == "v" ? current.y + y : y)
        path.addLine(to: pt)
        current = pt
        lastControl = nil
      case "C", "c":
        guard let x1 = nextNumber(), let y1 = nextNumber(),
              let x2 = nextNumber(), let y2 = nextNumber(),
              let x = nextNumber(), let y = nextNumber()
        else { return path }
        let rel = currentCmd == "c"
        let c1 = rel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
        let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
        let end = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addCurve(to: end, control1: c1, control2: c2)
        lastControl = c2
        current = end
      case "S", "s":
        guard let x2 = nextNumber(), let y2 = nextNumber(),
              let x = nextNumber(), let y = nextNumber()
        else { return path }
        let rel = currentCmd == "s"
        let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
        let end = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addCurve(to: end, control1: c1, control2: c2)
        lastControl = c2
        current = end
      case "Q", "q":
        guard let x1 = nextNumber(), let y1 = nextNumber(),
              let x = nextNumber(), let y = nextNumber()
        else { return path }
        let rel = currentCmd == "q"
        let c1 = rel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
        let end = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addQuadCurve(to: end, control: c1)
        lastControl = c1
        current = end
      case "T", "t":
        guard let x = nextNumber(), let y = nextNumber() else { return path }
        let rel = currentCmd == "t"
        let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        let end = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addQuadCurve(to: end, control: c1)
        lastControl = c1
        current = end
      case "A", "a":
        guard let rx = nextNumber(), let ry = nextNumber(),
              let _ = nextNumber(), let _ = nextNumber(), let _ = nextNumber(),
              let x = nextNumber(), let y = nextNumber()
        else { return path }
        let rel = currentCmd == "a"
        let end = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        if rx == 0 || ry == 0 {
          path.addLine(to: end)
        } else {
          path.addLine(to: end)
        }
        current = end
        lastControl = nil
      default:
        return path
      }
    }
    return path.isEmpty ? nil : path
  }

  private static func tokenize(_ d: String) -> [Token] {
    var tokens: [Token] = []
    var numBuffer = ""
    var hasDot = false

    func flushNumber() {
      guard !numBuffer.isEmpty else { return }
      if let value = Double(numBuffer), value.isFinite, abs(value) <= 65_536 {
        tokens.append(.number(CGFloat(value)))
      }
      numBuffer = ""
      hasDot = false
    }

    for ch in d {
      if ch.isLetter && ch != "e" && ch != "E" {
        flushNumber()
        tokens.append(.command(ch))
      } else if ch.isNumber {
        numBuffer.append(ch)
      } else if ch == "." {
        if hasDot {
          flushNumber()
          numBuffer = "0."
          hasDot = true
        } else {
          hasDot = true
          numBuffer.append(ch)
        }
      } else if ch == "-" || ch == "+" {
        if !numBuffer.isEmpty && numBuffer.last != "e" && numBuffer.last != "E" {
          flushNumber()
        }
        numBuffer.append(ch)
      } else if ch == "e" || ch == "E" {
        numBuffer.append(ch)
      } else {
        flushNumber()
      }
    }
    flushNumber()
    return tokens
  }
}
