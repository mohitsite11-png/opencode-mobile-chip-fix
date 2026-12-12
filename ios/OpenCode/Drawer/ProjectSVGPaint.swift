import CoreGraphics
import Foundation

/// Paint emitted by the V2 server's Icon Composer wrapper (PR #57671).
/// Parsing and rasterization are entirely local; SVG references never fetch resources.
nonisolated enum ProjectSVGPaint {
  static func reference(_ value: String) -> String? {
    guard value.hasPrefix("url(#"), value.hasSuffix(")") else { return nil }
    return String(value.dropFirst(5).dropLast())
  }

  static func color(_ value: String) -> CGColor? {
    guard value.hasPrefix("color("), value.hasSuffix(")") else { return nil }
    let parts = value.dropFirst(6).dropLast().split(whereSeparator: { $0.isWhitespace || $0 == "/" })
    guard parts.count == 5 else { return nil }
    let space: CFString
    switch parts[0] {
    case "srgb": space = CGColorSpace.sRGB
    case "display-p3": space = CGColorSpace.displayP3
    default: return nil
    }
    let values = parts.dropFirst().compactMap { Double($0) }
    guard values.count == 4, values.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
          let colorSpace = CGColorSpace(name: space) else { return nil }
    return CGColor(colorSpace: colorSpace, components: values.map { CGFloat($0) })
  }

  struct Gradient {
    var colors: [CGColor] = []
    var stops: [CGFloat] = []
    var start = CGPoint.zero
    var end = CGPoint(x: 1, y: 0)

    func draw(in context: CGContext, bounds: CGRect) {
      guard colors.count >= 2, stops == stops.sorted(),
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                      colors: colors as CFArray, locations: stops) else { return }
      context.drawLinearGradient(
        gradient,
        start: CGPoint(x: bounds.minX + start.x * bounds.width, y: bounds.minY + start.y * bounds.height),
        end: CGPoint(x: bounds.minX + end.x * bounds.width, y: bounds.minY + end.y * bounds.height),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
      )
    }
  }

  static func gradients(in data: Data) -> [String: Gradient] {
    let delegate = GradientParser()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.delegate = delegate
    return parser.parse() ? delegate.gradients : [:]
  }

  private final class GradientParser: NSObject, XMLParserDelegate {
    var gradients: [String: Gradient] = [:]
    private var current: (id: String, value: Gradient)?

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributes: [String: String] = [:]) {
      switch elementName {
      case "linearGradient":
        guard gradients.count < 16, let id = attributes["id"],
              attributes["gradientUnits"] == nil || attributes["gradientUnits"] == "objectBoundingBox",
              attributes["gradientTransform"] == nil else { return }
        current = (id, Gradient(
          start: CGPoint(x: coordinate(attributes["x1"], default: 0), y: coordinate(attributes["y1"], default: 0)),
          end: CGPoint(x: coordinate(attributes["x2"], default: 1), y: coordinate(attributes["y2"], default: 0))
        ))
      case "stop":
        guard current != nil, current!.value.stops.count < 64,
              let raw = attributes["stop-color"], let color = ProjectSVGPaint.color(raw) else { return }
        current?.value.colors.append(color)
        current?.value.stops.append(coordinate(attributes["offset"], default: 0))
      default: break
      }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
      if elementName == "linearGradient", let value = current {
        gradients[value.id] = value.value
        current = nil
      }
    }

    private func coordinate(_ raw: String?, default fallback: CGFloat) -> CGFloat {
      guard let raw else { return fallback }
      let percent = raw.hasSuffix("%")
      guard let number = Double(percent ? String(raw.dropLast()) : raw), number.isFinite else { return fallback }
      return min(1, max(0, CGFloat(number) / (percent ? 100 : 1)))
    }
  }
}
