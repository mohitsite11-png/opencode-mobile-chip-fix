import Dependencies
import UIKit

/// Coordinates are in the upright image's pixels, independent of the screen,
/// its safe area and the eventual attachment size.
nonisolated struct ImageDrawing: Equatable {
  enum Ink: String, CaseIterable {
    case white, black, red, yellow, green, blue

    var color: UIColor {
      switch self {
      case .white: .white
      case .black: .black
      case .red: UIColor(red: 1, green: 59/255, blue: 48/255, alpha: 1)
      case .yellow: UIColor(red: 1, green: 204/255, blue: 0, alpha: 1)
      case .green: UIColor(red: 52/255, green: 199/255, blue: 89/255, alpha: 1)
      case .blue: UIColor(red: 10/255, green: 132/255, blue: 1, alpha: 1)
      }
    }
  }

  struct Stroke: Equatable {
    var ink: Ink
    var points: [CGPoint]

    func draw(in context: CGContext, width: CGFloat) {
      guard let first = points.first, let last = points.last else { return }
      if points.count == 1 {
        context.setFillColor(ink.color.cgColor)
        context.fillEllipse(in: CGRect(x: first.x - width/2, y: first.y - width/2, width: width, height: width))
        return
      }
      context.beginPath()
      context.move(to: first)
      for (a, b) in zip(points, points.dropFirst()) {
        context.addQuadCurve(to: CGPoint(x: (a.x + b.x)/2, y: (a.y + b.y)/2), control: a)
      }
      context.addLine(to: last)
      context.setLineWidth(width)
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.setStrokeColor(ink.color.cgColor)
      context.strokePath()
    }
  }

  var ink: Ink = .red
  var strokes: [Stroke] = []
  var changed: Bool { !strokes.isEmpty }

  mutating func undo() { _ = strokes.popLast() }

  static func pixels(of image: UIImage) -> CGSize {
    CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
  }

  /// Render once at the composer's JPEG cap, rather than allocating another
  /// full-size bitmap just to downsample it again.
  @concurrent func attachment(over image: UIImage, id: UUID) async -> OpenCodeOutgoingAttachment? {
    let pixels = Self.pixels(of: image)
    guard changed, min(pixels.width, pixels.height) > 0 else { return nil }
    let scale = min(1, CGFloat(SharedImageEncoder.maxPixelSize) / max(pixels.width, pixels.height))
    let size = CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: SharedImageEncoder.compressionQuality) { renderer in
      let rect = CGRect(origin: .zero, size: size)
      UIColor.black.setFill()
      renderer.fill(rect)
      image.draw(in: rect)
      let context = renderer.cgContext
      context.scaleBy(x: size.width / pixels.width, y: size.height / pixels.height)
      for stroke in strokes { stroke.draw(in: context, width: min(pixels.width, pixels.height) * 0.01) }
    }
    return OpenCodeOutgoingAttachment(id: id, data: jpeg, mime: SharedImageEncoder.mime)
  }
}

/// Flattens a drawing over its image into the copy Add to Prompt attaches.
nonisolated struct ImageDrawingClient: Sendable {
  var flatten: @Sendable (ImageDrawing, UIImage, UUID) async -> OpenCodeOutgoingAttachment? = { _, _, _ in nil }
}

nonisolated extension ImageDrawingClient: DependencyKey {
  static let liveValue = Self(flatten: { drawing, image, id in await drawing.attachment(over: image, id: id) })
  static let testValue = Self()
}

nonisolated extension DependencyValues {
  var imageDrawing: ImageDrawingClient {
    get { self[ImageDrawingClient.self] }
    set { self[ImageDrawingClient.self] = newValue }
  }
}
