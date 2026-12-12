import SwiftUI

/// Pieces both devices' screens draw with. The screens are illustrations at
/// fixed logical sizes, scaled into the devices, so their type is fixed too
/// (the phone's real views get Large): the welcome's own copy carries
/// Dynamic Type and VoiceOver.
nonisolated enum WelcomeInk {
  static func gray(_ white: Double, _ opacity: Double = 1) -> Color {
    Color(.sRGB, white: white, opacity: opacity)
  }

  static func hex(_ value: UInt32, _ opacity: Double = 1) -> Color {
    Color(
      .sRGB,
      red: Double((value >> 16) & 0xff) / 255,
      green: Double((value >> 8) & 0xff) / 255,
      blue: Double(value & 0xff) / 255,
      opacity: opacity
    )
  }

  /// iOS dark mode's secondary and tertiary labels.
  static let label2 = Color(.sRGB, red: 235 / 255, green: 235 / 255, blue: 245 / 255, opacity: 0.6)
  static let label3 = Color(.sRGB, red: 235 / 255, green: 235 / 255, blue: 245 / 255, opacity: 0.3)
}

extension View {
  /// Shows a row by its entrance progress `p` (0…1), rising `dy` points and
  /// sharpening from a blur, optionally leaving by `out` (0…1). Reduce
  /// Motion keeps only the fade.
  func welcomeShow(
    _ p: Double, dy: CGFloat = 6, blur: CGFloat = 3, scale: CGFloat = 1, out: Double = 0,
    anchor: UnitPoint = .center, reduced: Bool
  ) -> some View {
    let q = CGFloat(1 - p)
    let radius = reduced ? 0 : blur * min(max(q, 0), 1) + blur * CGFloat(out)
    return opacity((p * 1.5).clamped01 * (1 - out))
      .scaleEffect(reduced ? 1 : 1 - (1 - scale) * q, anchor: anchor)
      .offset(y: reduced ? 0 : dy * q)
      .blur(radius: radius > 0.05 ? radius : 0)
  }
}

extension View {
  /// The desktop's live status: the text dims a little and a light runs
  /// through it, by `amount` (0 at rest). Still under Reduce Motion.
  func welcomeShimmer(_ amount: Double, wall: Double, reduced: Bool) -> some View {
    modifier(WelcomeShimmer(amount: reduced ? 0 : amount.clamped01, wall: wall))
  }
}

private struct WelcomeShimmer: ViewModifier {
  let amount: Double
  let wall: Double

  func body(content: Content) -> some View {
    content
      .opacity(1 - 0.45 * amount)
      .overlay {
        if amount > 0.01 {
          GeometryReader { proxy in
            let phase = CGFloat((wall / 1.5).truncatingRemainder(dividingBy: 1))
            LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: proxy.size.width * 0.6)
              .offset(x: (phase * 1.6 - 0.6) * proxy.size.width)
          }
          .mask { content }
          .opacity(amount)
        }
      }
  }
}

/// Labels in one place, crossfading by weight (“New session” → the title).
struct WelcomeStack: View {
  let labels: [String]
  let weights: [Double]
  var alignment: Alignment = .leading
  var reduced = false

  var body: some View {
    ZStack(alignment: alignment) {
      ForEach(labels.indices, id: \.self) { index in
        // Each label mostly clears before the next lands, so two never read at once.
        let shown = ((weights[index] - 0.35) / 0.65).clamped01
        Text(labels[index])
          .lineLimit(1)
          .fixedSize()
          .blur(radius: reduced ? 0 : 2.5 * (1 - shown))
          .opacity(shown)
      }
    }
  }
}

/// Text arriving a word at a time; `progress` counts how far in it is. The
/// words still to come are laid out clear, so the text's lines never move.
struct WelcomeStreamedText: View {
  let words: [String]
  let progress: Double
  let color: Color
  /// How many words each word's fade spans.
  var fade = 2.2
  /// Words in backticks, drawn as code.
  var code: Font?

  var body: some View {
    Text(Self.attributed(words, progress: progress, color: color, fade: fade, code: code))
  }

  static func attributed(_ words: [String], progress: Double, color: Color, fade: Double = 2.2, code: Font? = nil) -> AttributedString {
    var text = AttributedString()
    for (index, word) in words.enumerated() {
      let isCode = code != nil && word.hasPrefix("`")
      let shown = isCode ? word.replacingOccurrences(of: "`", with: "") : word
      var run = AttributedString(index == words.count - 1 ? shown : shown + " ")
      if isCode, let code {
        run.font = code
      }
      run.foregroundColor = color.opacity(((progress - Double(index)) / fade).clamped01)
      text.append(run)
    }
    return text
  }
}

/// How much of its height a row takes in `WelcomeColumn`: 0 closed, 1 open.
nonisolated struct WelcomeRowOpen: LayoutValueKey {
  static let defaultValue: CGFloat = 1
}

/// How far a row still is from its place, toward the composer below the
/// column: 0 in place, 1 where the composer's text was.
nonisolated struct WelcomeRowLift: LayoutValueKey {
  static let defaultValue: CGFloat = 0
}

extension View {
  /// A row in `WelcomeColumn` that takes `open` of its height, `lift` of
  /// the way from its place down to the composer.
  func welcomeRow(_ open: Double, lift: Double = 0) -> some View {
    layoutValue(key: WelcomeRowOpen.self, value: CGFloat(max(0, open)))
      .layoutValue(key: WelcomeRowLift.self, value: CGFloat(lift))
      .opacity(open > 0.001 ? 1 : 0) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
  }
}

/// A transcript's rows, pinned to the latest like the app's list: stacked
/// from the top, and scrolled up once the last would pass the bottom. Each
/// row takes its height times its `WelcomeRowOpen`, so a row opening on a
/// spring pushes what follows (and the scroll) smoothly; a sent message
/// rises from the composer, `liftDrop` below the column's bottom.
struct WelcomeColumn: Layout {
  var liftDrop: CGFloat = 0

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions()
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)) }
    let heights = zip(subviews, sizes).map { subview, size in size.height * subview[WelcomeRowOpen.self] }
    var y = bounds.minY + min(0, bounds.height - heights.reduce(0, +))
    for (index, subview) in subviews.enumerated() {
      let lift = subview[WelcomeRowLift.self]
      let from = bounds.maxY + liftDrop
      subview.place(
        at: CGPoint(x: bounds.minX, y: y + (from - y) * lift), anchor: .topLeading,
        proposal: ProposedViewSize(width: bounds.width, height: sizes[index].height)
      )
      y += heights[index]
    }
  }
}

/// The places the scene's lights fly between, wherever the devices' layout
/// puts them.
enum WelcomeTarget: Hashable {
  case phoneSend, phoneShot, deskPrompt, deskShip, browserPage
}

struct WelcomeTargets: PreferenceKey {
  static var defaultValue: [WelcomeTarget: Anchor<CGRect>] { [:] }

  static func reduce(value: inout [WelcomeTarget: Anchor<CGRect>], nextValue: () -> [WelcomeTarget: Anchor<CGRect>]) {
    value.merge(nextValue()) { $1 }
  }
}

extension View {
  /// Marks this view's bounds as `target` for the scene's lights.
  func welcomeTarget(_ target: WelcomeTarget) -> some View {
    anchorPreference(key: WelcomeTargets.self, value: .bounds) { [target: $0] }
  }
}

/// The apps' working glyph: a 3 × 3 dot matrix with a light running through it.
struct WelcomeWorkingDots: View {
  let wall: Double
  var dot: CGFloat = 3
  var gap: CGFloat = 2
  var color: Color = .white
  var reduced = false

  var body: some View {
    Canvas { context, _ in
      for index in 0..<9 {
        let row = index / 3, column = index % 3
        let wave = 0.5 + 0.5 * sin((wall * 2.4 - Double(row + column) * 0.33) * .pi * 2)
        let opacity = reduced ? 0.6 : 0.22 + 0.78 * wave * wave
        let rect = CGRect(x: CGFloat(column) * (dot + gap), y: CGFloat(row) * (dot + gap), width: dot, height: dot)
        context.fill(Path(ellipseIn: rect), with: .color(color.opacity(opacity)))
      }
    }
    .frame(width: dot * 3 + gap * 2, height: dot * 3 + gap * 2)
  }
}

/// A pairing code's look: finder squares and seeded modules around a hole
/// for the mark. Not a readable code.
struct WelcomeQRShape: Shape {
  nonisolated static let modules = 29
  nonisolated static let hole = 11

  nonisolated func path(in rect: CGRect) -> Path {
    let unit = min(rect.width, rect.height) / CGFloat(Self.modules)
    var path = Path()
    for cell in Self.cells {
      path.addRect(CGRect(x: rect.minX + CGFloat(cell.x) * unit, y: rect.minY + CGFloat(cell.y) * unit, width: unit, height: unit))
    }
    for corner in [(0, 0), (Self.modules - 7, 0), (0, Self.modules - 7)] {
      let x = rect.minX + CGFloat(corner.0) * unit, y = rect.minY + CGFloat(corner.1) * unit
      path.addRect(CGRect(x: x, y: y, width: unit * 7, height: unit * 7))
      path.addRect(CGRect(x: x + unit, y: y + unit, width: unit * 5, height: unit * 5))
      path.addRect(CGRect(x: x + unit * 2, y: y + unit * 2, width: unit * 3, height: unit * 3))
    }
    return path
  }

  private nonisolated static let cells: [(x: Int, y: Int)] = {
    var seed: UInt32 = 7
    var cells: [(x: Int, y: Int)] = []
    let low = (modules - hole) / 2, high = low + hole
    for y in 0..<modules {
      for x in 0..<modules {
        let finder = (y < 8 && x < 8) || (y < 8 && x >= modules - 8) || (y >= modules - 8 && x < 8)
        let inHole = y >= low && y < high && x >= low && x < high
        seed = seed &* 1_103_515_245 &+ 12345
        if !finder, !inHole, Double(seed & 0x7fff_ffff) / Double(0x7fff_ffff) < 0.48 {
          cells.append((x, y))
        }
      }
    }
    return cells
  }()
}

/// The pairing code with the OpenCode mark in its hole.
struct WelcomeQRCode: View {
  var body: some View {
    GeometryReader { proxy in
      let side = min(proxy.size.width, proxy.size.height)
      let holeSide = side * CGFloat(WelcomeQRShape.hole) / CGFloat(WelcomeQRShape.modules)
      ZStack {
        WelcomeQRShape()
          .fill(.white, style: FillStyle(eoFill: true))
        Image("OpenCodeAppMark")
          .resizable()
          .scaledToFit()
          .frame(width: holeSide * 0.7, height: holeSide * 0.7)
          .environment(\.colorScheme, .dark)
      }
      .frame(width: side, height: side)
    }
    .aspectRatio(1, contentMode: .fit)
  }
}
