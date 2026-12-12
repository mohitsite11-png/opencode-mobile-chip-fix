import SwiftMath
import SwiftUI

/// TeX typeset natively with SwiftMath into template images, which take
/// the colour of the text around them (light, dark, or a done task's
/// secondary). Nil for source SwiftMath can't parse.
@MainActor
enum MathRenderer {
  struct Rendered {
    let image: UIImage
    /// How far the math reaches below its baseline.
    let descent: CGFloat
  }

  private final class Entry {
    let rendered: Rendered?
    init(_ rendered: Rendered?) { self.rendered = rendered }
  }

  private static let cache: NSCache<NSString, Entry> = {
    let cache = NSCache<NSString, Entry>()
    cache.countLimit = 400
    return cache
  }()

  /// Whether SwiftMath typeset each source, whatever size it was drawn at:
  /// a formula parses or doesn't, so asking never renders it again.
  private static let typesetCache: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 400
    return cache
  }()
#if DEBUG
  /// SwiftMath renders run, for tests.
  static var rendersForTesting = 0
#endif

  static func render(_ source: String, fontSize: CGFloat, display: Bool) -> Rendered? {
    let key = "\(display ? "display" : "inline")|\(fontSize)|\(source)" as NSString
    if let entry = cache.object(forKey: key) { return entry.rendered }
#if DEBUG
    rendersForTesting += 1
#endif
    var math = MathImage(
      latex: source, fontSize: fontSize, textColor: .black,
      labelMode: display ? .display : .text, textAlignment: .left
    )
    // The only font the app ships: the build removes SwiftMath's others,
    // and SwiftMath stops the app if asked for a font it can't load.
    math.font = .latinModernFont
    let (error, image, layout) = math.asImage()
    var rendered: Rendered?
    if error == nil, let image, let layout, image.size.width > 0, image.size.height > 0 {
      rendered = Rendered(image: image.withRenderingMode(.alwaysTemplate), descent: layout.descent)
    }
    cache.setObject(Entry(rendered), forKey: key)
    typesetCache.setObject(NSNumber(value: rendered != nil), forKey: typesetKey(source, display: display))
    return rendered
  }

  /// Whether SwiftMath typesets `source` (at any size): drawn as an image,
  /// rather than as its source. Answered from the render that drew it.
  static func typesets(_ source: String, display: Bool) -> Bool {
    if let known = typesetCache.object(forKey: typesetKey(source, display: display)) { return known.boolValue }
    // Not drawn yet: typeset at the size the text draws it at by default.
    let size = InlineMath.fontSize(pointSize: 17)
    return render(source, fontSize: display ? size * 1.15 : size, display: display) != nil
  }

  private static func typesetKey(_ source: String, display: Bool) -> NSString {
    "\(display ? "display" : "inline")|\(source)" as NSString
  }
}

/// Text whose inline math (runs marked by `MathSyntax.Delimiter`) is typeset
/// in place, on the baseline, at the text's Dynamic Type size.
@MainActor
enum InlineMath {
  static func contains(_ text: AttributedString) -> Bool {
    text.runs.contains { MathSyntax.Delimiter(languageIdentifier: $0.languageIdentifier) != nil }
  }

  /// Latin Modern sits smaller than SF at the same size; this evens it out.
  static func fontSize(_ style: UIFont.TextStyle, _ dynamicTypeSize: DynamicTypeSize) -> CGFloat {
    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
    return fontSize(pointSize: UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize)
  }

  static func fontSize(pointSize: CGFloat) -> CGFloat {
    (pointSize * 1.1).rounded()
  }

  static func text(_ text: AttributedString, fontSize: CGFloat) -> Text {
    var result: Text?
    var pending = AttributedString()
    func append(_ piece: Text) {
      result = result.map { Text("\($0)\(piece)") } ?? piece
    }
    func flush() {
      guard !pending.characters.isEmpty else { return }
      append(Text(pending))
      pending = AttributedString()
    }
    for run in text.runs {
      let slice = AttributedString(text[run.range])
      guard let delimiter = MathSyntax.Delimiter(languageIdentifier: run.languageIdentifier) else {
        pending += slice
        continue
      }
      let source = String(slice.characters)
      if let rendered = MathRenderer.render(source, fontSize: fontSize, display: delimiter == .doubleDollar) {
        flush()
        append(Text(Image(uiImage: rendered.image).renderingMode(.template)).baselineOffset(-rendered.descent))
      } else {
        // Source SwiftMath can't typeset reads as code, as written.
        pending += AttributedString(delimiter.open + source + delimiter.close, attributes: run.attributes)
      }
    }
    flush()
    return result ?? Text(verbatim: "")
  }

  /// What VoiceOver reads: the text, with each formula's source.
  static func spoken(_ text: AttributedString) -> String {
    String(text.characters)
  }
}

/// Display math on the full-width band code blocks use, scrolling sideways
/// when it's wider than the screen. Source SwiftMath can't typeset shows as
/// code, as written.
struct MathDisplayView: View {
  let math: OpenCodeMarkdownBlock.MathBlock
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    let rendered = MathRenderer.render(math.source, fontSize: InlineMath.fontSize(.body, dynamicTypeSize) * 1.15, display: true)
    MarkdownBand {
      if let rendered {
        Image(uiImage: rendered.image)
          .renderingMode(.template)
          .foregroundStyle(ThemePalette.text)
          .selectableTranscriptImage()
          .padding(.vertical, 4)
      } else {
        Text(math.raw)
          .font(TranscriptMetrics.codeFont)
          .foregroundStyle(ThemePalette.text)
          .selectableTranscriptText()
      }
    }
    .transcriptDragSource(.code(source: math.raw, language: "tex"), cornerRadius: 10, surface: .band)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Equation")
    .accessibilityValue(math.source)
    .accessibilityIdentifier(rendered == nil ? "math-display-source" : "math-display")
  }
}
