import Observation
import SwiftUI
import UIKit

/// The reply block a view draws, when the transcript selects its text as one
/// document (`TranscriptReplySelectionView`); nil on other Markdown
/// surfaces, whose text keeps SwiftUI's own `.textSelection`.
struct TranscriptSelectionBlockScope: Equatable {
  var itemID: String
  var blockID: Int
}

/// The reply rows whose leaves mount their anchors (`TranscriptSelectionAnchorView`):
/// the turn a finger is on and the turn text is selected in. Every other
/// leaf mounts nothing, so a list nobody selects in carries no views, geometry
/// readers or layout reports per paragraph. Outside the list (no arming),
/// leaves always report.
@MainActor
@Observable
final class TranscriptSelectionArming {
  nonisolated deinit {}
  private(set) var items: Set<String> = []

  func arm(_ items: Set<String>) {
    if self.items != items { self.items = items }
  }
}

extension EnvironmentValues {
  @Entry var transcriptSelectionBlock: TranscriptSelectionBlockScope?
  @Entry var transcriptSelectionArming: TranscriptSelectionArming? = nil
}

extension View {
  /// Selectable text: on its own (`.textSelection(.enabled)`), or inside a
  /// transcript reply, one leaf of the reply's selection, reporting the
  /// layout SwiftUI drew it with (`Text.LayoutKey`), so highlights and
  /// handles sit on the drawn glyphs by construction. `selectableAlone`
  /// false leaves text outside replies unselectable (table cells).
  func selectableTranscriptText(part: Int = 0, selectableAlone: Bool = true) -> some View {
    modifier(SelectableTranscriptText(part: part, leaf: .text, alone: selectableAlone))
  }

  /// An image read as text (a typeset display formula): one leaf selected whole.
  func selectableTranscriptImage(part: Int = 0) -> some View {
    modifier(SelectableTranscriptText(part: part, leaf: .image, alone: false))
  }

  /// `.textSelection(.enabled)` everywhere but a transcript reply, whose
  /// leaves select themselves (a list item's row around its marker and text).
  func textSelectionOutsideReplies() -> some View {
    modifier(SelectableTranscriptText(part: 0, leaf: nil, alone: true))
  }
}

private struct SelectableTranscriptText: ViewModifier {
  enum Leaf { case text, image }
  let part: Int
  let leaf: Leaf?
  let alone: Bool
  @Environment(\.transcriptSelectionBlock) private var scope
  @Environment(\.transcriptSelectionArming) private var arming

  func body(content: Content) -> some View {
    if let scope {
      let key = TranscriptSelectionLeafKey(itemID: scope.itemID, blockID: scope.blockID, part: part)
      // Arming changes only what's behind the text, never the text's own
      // identity: its fades and line holds carry on.
      let armed = arming?.items.contains(scope.itemID) ?? true
      switch leaf {
      case .image:
        content.background {
          if armed { TranscriptSelectionAnchor(key: key, layout: nil) }
        }
      case .text:
        content.backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
          if armed {
            GeometryReader { proxy in
              TranscriptSelectionAnchor(
                key: key,
                layout: layouts.first.map { TranscriptSelectionAnchorView.DrawnLayout(origin: proxy[$0.origin], layout: $0.layout) }
              )
            }
          }
        }
      case nil:
        content
      }
    } else if alone {
      content.textSelection(.enabled)
    } else {
      content
    }
  }
}

private struct TranscriptSelectionAnchor: UIViewRepresentable {
  let key: TranscriptSelectionLeafKey
  let layout: TranscriptSelectionAnchorView.DrawnLayout?

  func makeUIView(context: Context) -> TranscriptSelectionAnchorView {
    TranscriptSelectionAnchorView()
  }

  func updateUIView(_ view: TranscriptSelectionAnchorView, context: Context) {
    view.update(key: key, layout: layout)
  }

  static func dismantleUIView(_ view: TranscriptSelectionAnchorView, coordinator: ()) {
    view.update(key: nil, layout: nil)
  }
}

/// A leaf's place on screen: a non-interactive view over its text holding
/// the `Text.Layout` SwiftUI drew it with. The list's selection reads glyph
/// and line boxes from it only while something is selected.
final class TranscriptSelectionAnchorView: UIView {
  struct DrawnLayout: Equatable {
    var origin: CGPoint
    var layout: Text.Layout
  }

  struct Line {
    /// Its line box in this view's coordinates.
    var rect: CGRect
    var glyphs: Range<Int>
  }

  struct Glyph {
    /// The drawn characters it shows.
    var drawn: Range<Int>
    var rect: CGRect
  }

  private(set) var key: TranscriptSelectionLeafKey?
  private(set) var drawnLayout: DrawnLayout?
  private var cachedLines: [Line]?
  private var cachedGlyphs: [Glyph] = []
  private weak var registry: TranscriptSelectionRegistry?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    backgroundColor = .clear
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func update(key: TranscriptSelectionLeafKey?, layout: DrawnLayout?) {
    let keyChanged = key != self.key
    if layout != drawnLayout {
      drawnLayout = layout
      cachedLines = nil
    }
    if keyChanged {
      registry?.remove(self, key: self.key)
      self.key = key
      register()
    }
    registry?.anchorChanged(self)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    register()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // An image leaf's box is its bounds.
    if drawnLayout == nil { cachedLines = nil }
    registry?.anchorChanged(self)
  }

  private func register() {
    guard let key, window != nil else { return }
    if registry == nil {
      var cursor = superview
      while let view = cursor, !(view is TranscriptCollectionView) { cursor = view.superview }
      registry = (cursor as? TranscriptCollectionView)?.selectionRegistry
    }
    registry?.add(self, key: key)
  }

  // MARK: Geometry (this view's coordinates)

  /// The drawn string's paragraphs (split at its newlines), from the leaf:
  /// `Text.Layout` counts each paragraph's characters from zero.
  var paragraphs: [Range<Int>] = [] {
    didSet { if paragraphs != oldValue { cachedLines = nil } }
  }

  var lines: [Line] {
    if let cachedLines { return cachedLines }
    var lines: [Line] = []
    var glyphs: [Glyph] = []
    var paragraphOf: [Int] = []
    if let drawnLayout {
      let origin = drawnLayout.origin
      let paragraphs = self.paragraphs.isEmpty ? [0..<Int.max] : self.paragraphs
      var paragraph = 0
      var previousMax: Int?
      for line in drawnLayout.layout {
        let start = glyphs.count
        let lineBounds = line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
        var local: [(low: Int, high: Int, rect: CGRect)] = []
        for run in line {
          for index in run.indices {
            let slice = run[index]
            let characters = slice.characterIndices.map(Self.offset)
            guard let low = characters.min(), let high = characters.max() else { continue }
            local.append((low, high, slice.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)))
          }
        }
        guard let lineMin = local.map(\.low).min(), let lineMax = local.map(\.high).max() else { continue }
        // Counting starts over: the next paragraph with any characters.
        if let previousMax, lineMin <= previousMax {
          var next = paragraph + 1
          while next < paragraphs.count - 1, paragraphs[next].isEmpty { next += 1 }
          paragraph = min(next, paragraphs.count - 1)
        }
        previousMax = lineMax
        let base = paragraphs[paragraph].lowerBound
        for glyph in local {
          glyphs.append(Glyph(
            drawn: base + glyph.low..<base + glyph.high + 1,
            rect: CGRect(x: glyph.rect.minX, y: lineBounds.minY, width: glyph.rect.width, height: lineBounds.height)
          ))
          paragraphOf.append(paragraph)
        }
        // Reading order within the line, whatever order runs came in.
        glyphs[start...].sort { $0.rect.minX < $1.rect.minX }
        lines.append(Line(rect: lineBounds, glyphs: start..<glyphs.count))
      }
      // A glyph names only its cluster's first characters (an emoji, a
      // ligature): it covers everything up to the next glyph's, or to its
      // paragraph's end.
      let order = glyphs.indices.sorted { glyphs[$0].drawn.lowerBound < glyphs[$1].drawn.lowerBound }
      for (position, index) in order.enumerated() {
        let low = glyphs[index].drawn.lowerBound
        let end = paragraphs[paragraphOf[index]].upperBound
        var next = end
        if position + 1 < order.count, paragraphOf[order[position + 1]] == paragraphOf[index] {
          next = min(end, glyphs[order[position + 1]].drawn.lowerBound)
        }
        if next > glyphs[index].drawn.upperBound, next != .max { glyphs[index].drawn = low..<next }
      }
    } else if bounds.width > 0, bounds.height > 0 {
      glyphs = [Glyph(drawn: 0..<1, rect: bounds)]
      lines = [Line(rect: bounds, glyphs: 0..<1)]
    }
    cachedGlyphs = glyphs
    cachedLines = lines
    return lines
  }

  var glyphs: [Glyph] {
    _ = lines
    return cachedGlyphs
  }

  /// `Text.Layout.CharacterIndex` is a frozen wrapper around a UTF-16 offset
  /// into the glyph's paragraph, which it doesn't expose (a frozen layout
  /// can't change; `glyphBoxesSitOnTheDrawnInk` pins the meaning). Were it ever
  /// another size, offsets read 0 and selection degrades rather than crashes.
  private static func offset(_ index: Text.Layout.CharacterIndex) -> Int {
    guard MemoryLayout<Text.Layout.CharacterIndex>.size == MemoryLayout<Int>.size else { return 0 }
    return withUnsafeBytes(of: index) { $0.load(as: Int.self) }
  }

  /// The drawn character boundary nearest `point`: on the nearest line, the
  /// boundary before the first glyph whose middle is past it.
  func drawnOffset(at point: CGPoint) -> Int? {
    let lines = self.lines
    guard let line = lines.min(by: { Self.distance(point.y, $0.rect) < Self.distance(point.y, $1.rect) }) else { return nil }
    let glyphs = self.glyphs
    for index in line.glyphs where point.x < glyphs[index].rect.midX {
      return glyphs[index].drawn.lowerBound
    }
    return glyphs[line.glyphs.upperBound - 1].drawn.upperBound
  }

  /// How far `point` is from the nearest line, vertically first.
  func distance(to point: CGPoint) -> CGFloat {
    lines.map { line in
      let dy = Self.distance(point.y, line.rect)
      let dx = max(0, line.rect.minX - point.x, point.x - line.rect.maxX)
      return dy * 4 + dx
    }.min() ?? .infinity
  }

  private static func distance(_ y: CGFloat, _ rect: CGRect) -> CGFloat {
    max(0, rect.minY - y, y - rect.maxY)
  }

  /// The caret before drawn character `offset`: a zero-width line-high rect.
  func caretRect(drawn offset: Int) -> CGRect? {
    let glyphs = self.glyphs
    guard !glyphs.isEmpty else { return nil }
    for line in lines {
      for index in line.glyphs where glyphs[index].drawn.upperBound > offset {
        let glyph = glyphs[index]
        let x = offset <= glyph.drawn.lowerBound ? glyph.rect.minX : glyph.rect.maxX
        return CGRect(x: x, y: line.rect.minY, width: 0, height: line.rect.height)
      }
    }
    let last = lines[lines.count - 1]
    return CGRect(x: glyphs[last.glyphs.upperBound - 1].rect.maxX, y: last.rect.minY, width: 0, height: last.rect.height)
  }

  /// One box per line for drawn characters `range`, each reaching down to
  /// the next line so a highlight over several lines has no stripes.
  func lineRects(drawn range: Range<Int>) -> [CGRect] {
    guard !range.isEmpty else { return [] }
    let glyphs = self.glyphs
    let lines = self.lines
    return lines.indices.compactMap { index in
      let line = lines[index]
      var minX = CGFloat.infinity, maxX = -CGFloat.infinity
      for glyph in line.glyphs where glyphs[glyph].drawn.overlaps(range) {
        minX = min(minX, glyphs[glyph].rect.minX)
        maxX = max(maxX, glyphs[glyph].rect.maxX)
      }
      guard minX < maxX else { return nil }
      let bottom = index + 1 < lines.count ? max(line.rect.maxY, lines[index + 1].rect.minY) : line.rect.maxY
      return CGRect(x: minX, y: line.rect.minY, width: maxX - minX, height: bottom - line.rect.minY)
    }
  }

  /// The nearest horizontally scrolling band (code, a table, a formula) it
  /// sits in, whose visible bounds clip its highlights.
  var clippingScrollView: UIScrollView? {
    var cursor = superview
    while let view = cursor, !(view is TranscriptCollectionView) {
      if let scroll = view as? UIScrollView { return scroll }
      cursor = view.superview
    }
    return nil
  }
}

/// Every mounted leaf in the list, by key, for the list's selection.
@MainActor
final class TranscriptSelectionRegistry {
  private var anchors: [TranscriptSelectionLeafKey: NSHashTable<TranscriptSelectionAnchorView>] = [:]
  /// A leaf mounted, moved, or re-laid out (only listened to while selecting).
  var onChange: (() -> Void)?

  func add(_ anchor: TranscriptSelectionAnchorView, key: TranscriptSelectionLeafKey) {
    let table = anchors[key] ?? NSHashTable<TranscriptSelectionAnchorView>.weakObjects()
    table.add(anchor)
    anchors[key] = table
    onChange?()
  }

  func remove(_ anchor: TranscriptSelectionAnchorView, key: TranscriptSelectionLeafKey?) {
    guard let key, let table = anchors[key] else { return }
    table.remove(anchor)
    if table.count == 0 { anchors[key] = nil }
  }

  func anchorChanged(_ anchor: TranscriptSelectionAnchorView) {
    onChange?()
  }

  /// The leaf's view on screen in `root`, if mounted (a cell being reused
  /// can briefly hold a second copy: the one in the window wins).
  func anchor(for key: TranscriptSelectionLeafKey, in root: UIView) -> TranscriptSelectionAnchorView? {
    anchors[key]?.allObjects.first { $0.key == key && $0.window != nil && !$0.isHidden && $0.isDescendant(of: root) }
  }
}
