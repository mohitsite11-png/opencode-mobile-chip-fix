import QuartzCore
import SwiftUI

/// How a batch of a reply's images is arranged (Image Previews, round 3): one image full width
/// up to `loneMaxHeight`; two side by side, or stacked when both are wide; three as a hero beside
/// (or above) the other two; four or more as a mixed grid of justified rows. Each
/// candidate arrangement is solved for the images' own shapes, and the one
/// that crops least and stands closest to a comfortable height wins, ties to
/// the first. Tiles that can't keep their shape crop gently (`crop`); a tap
/// shows the whole image. The arrangement depends only on the shapes and the
/// width, so a batch, once decided (`AgentImagePreviews.settleBento`), is
/// laid out the same way every time.
nonisolated struct AgentImageBento: Equatable {
  enum Arrangement: String, Equatable, Sendable {
    case single, pair, stack, heroLeading, heroTop, rows
  }

  struct Tile: Equatable {
    var frame: CGRect
    /// The corners on the bento's outer edge: rounded like a card.
    var corners: CACornerMask
  }

  let arrangement: Arrangement
  let tiles: [Tile]
  let height: CGFloat
  var frames: [CGRect] { tiles.map(\.frame) }

  /// Shapes are laid out within this range; a stranger one shows whole in its tile.
  static let aspects: ClosedRange<CGFloat> = JustifiedImageRows.aspects
  /// A tile cropping more than this shows its image whole instead (`fits`).
  static let maxCrop: CGFloat = 0.3

  init(aspects raw: [CGFloat], width: CGFloat, spacing: CGFloat = 4, loneMaxHeight: CGFloat = 360) {
    let aspects = raw.map { $0.isFinite && $0 > 0 ? min(max($0, Self.aspects.lowerBound), Self.aspects.upperBound) : 1 }
    guard !aspects.isEmpty, width > 0 else {
      arrangement = .single
      tiles = []
      height = 0
      return
    }
    let solver = Solver(aspects: aspects, width: width, spacing: spacing, loneMaxHeight: loneMaxHeight)
    var best: (Arrangement, [CGRect], CGFloat)?
    for (arrangement, frames) in solver.candidates() {
      let cost = solver.cost(frames, arrangement: arrangement)
      if best == nil || cost < best!.2 - 1e-9 { best = (arrangement, frames, cost) }
    }
    let (arrangement, frames, _) = best!
    let height = frames.map(\.maxY).max() ?? 0
    self.arrangement = arrangement
    self.height = height
    tiles = frames.map { frame in
      Tile(frame: frame, corners: aspects.count == 1 ? .all : Self.corners(of: frame, width: width, height: height))
    }
  }

  /// The corners of `frame` that lie on the bento's own corners.
  static func corners(of frame: CGRect, width: CGFloat, height: CGFloat) -> CACornerMask {
    let left = frame.minX < 0.5, right = frame.maxX > width - 0.5
    let top = frame.minY < 0.5, bottom = frame.maxY > height - 0.5
    var corners: CACornerMask = []
    if left, top { corners.insert(.layerMinXMinYCorner) }
    if right, top { corners.insert(.layerMaxXMinYCorner) }
    if left, bottom { corners.insert(.layerMinXMaxYCorner) }
    if right, bottom { corners.insert(.layerMaxXMaxYCorner) }
    return corners
  }

  /// How much of an image of shape `aspect` a tile of `size` cuts away when
  /// it fills it (0 when it keeps its shape).
  static func crop(_ size: CGSize, aspect: CGFloat) -> CGFloat {
    guard size.width > 0, size.height > 0, aspect > 0 else { return 0 }
    let ratio = (size.width / size.height) / aspect
    return 1 - min(ratio, 1 / ratio)
  }

  /// Whether an image of shape `aspect` shows whole in a tile of `size`
  /// (letterboxed on the tile) rather than filling it.
  static func fits(_ size: CGSize, aspect: CGFloat) -> Bool {
    !aspects.contains(aspect) || crop(size, aspect: aspect) > maxCrop
  }

  private struct Solver {
    let aspects: [CGFloat]
    let width: CGFloat
    let spacing: CGFloat
    let loneMaxHeight: CGFloat
    var count: Int { aspects.count }
    /// The tallest a bento of several images stands.
    var maxHeight: CGFloat { min(width * 1.2, 600) }
    /// No tile's short side under this.
    var minTile: CGFloat { max(56, width * 0.2) }

    func candidates() -> [(Arrangement, [CGRect])] {
      switch count {
      case 1: return [(.single, single())]
      case 2:
        return [
          (.pair, capped(row(Array(0..<2), y: 0, width: width).frames)),
          (.stack, capped(column(Array(0..<2), x: 0, width: width))),
        ]
      case 3, 4:
        var all: [(Arrangement, [CGRect])] = [(.heroLeading, capped(heroLeading())), (.heroTop, capped(heroTop()))]
        if count == 4 { all.append((.rows, capped(rows()))) }
        return all
      default: return [(.rows, capped(rows())), (.heroTop, capped(heroTop()))]
      }
    }

    /// Full width up to `loneMaxHeight`. A tall image that would stand much
    /// narrower keeps its shape and its width, leading; one only a little
    /// narrower fills the width, cropping gently.
    func single() -> [CGRect] {
      let aspect = aspects[0]
      let natural = width / aspect
      guard natural > loneMaxHeight else { return [CGRect(x: 0, y: 0, width: width, height: natural)] }
      let w = loneMaxHeight * aspect
      return [CGRect(x: 0, y: 0, width: w >= width * 0.8 ? width : w, height: loneMaxHeight)]
    }

    /// `indices` side by side across `width`, sharing one height: their own
    /// height, kept between a third of the width and the tallest allowed,
    /// with no tile narrower than `minTile`.
    func row(_ indices: [Int], x: CGFloat = 0, y: CGFloat, width: CGFloat, height: CGFloat? = nil) -> (frames: [CGRect], natural: CGFloat) {
      let room = width - spacing * CGFloat(indices.count - 1)
      let floor = min(minTile, room / CGFloat(max(indices.count, 1)))
      var widths = [CGFloat](repeating: 0, count: indices.count)
      var locked = [Bool](repeating: false, count: indices.count)
      while true {
        let taken = widths.indices.filter { locked[$0] }.reduce(CGFloat(0)) { $0 + widths[$1] }
        let remaining = max(0, room - taken)
        let openTotal = widths.indices.filter { !locked[$0] }.reduce(CGFloat(0)) { $0 + aspects[indices[$1]] }
        guard openTotal > 0 else { break }
        var clampedAny = false
        for i in widths.indices where !locked[i] {
          let share = remaining * aspects[indices[i]] / openTotal
          if share < floor - 1e-6 {
            widths[i] = floor
            locked[i] = true
            clampedAny = true
          } else {
            widths[i] = share
          }
        }
        if !clampedAny { break }
      }
      let naturalHeights = zip(widths, indices).map { $0 / aspects[$1] }
      let natural = sqrt((naturalHeights.min() ?? 0) * (naturalHeights.max() ?? 0))
      let h = height ?? min(max(natural, self.width * 0.3, minTile), maxHeight)
      var frames: [CGRect] = []
      var left = x
      for (n, w) in widths.enumerated() {
        // The last tile takes what's left, so the row ends exactly at its edge.
        let tileWidth = n == indices.count - 1 ? x + width - left : w
        frames.append(CGRect(x: left, y: y, width: tileWidth, height: h))
        left += tileWidth + spacing
      }
      return (frames, natural)
    }

    /// `indices` stacked, each `width` wide at its own height.
    func column(_ indices: [Int], x: CGFloat, width: CGFloat, y: CGFloat = 0) -> [CGRect] {
      var frames: [CGRect] = []
      var top = y
      for index in indices {
        let h = width / aspects[index]
        frames.append(CGRect(x: x, y: top, width: width, height: h))
        top += h + spacing
      }
      return frames
    }

    /// The first image on the leading side, the rest stacked beside it, both
    /// sides the same height. Solved exactly for the shapes when the hero
    /// takes 45–72% of the width; otherwise the hero keeps that share and the
    /// stack shares its height out by shape, cropping.
    func heroLeading() -> [CGRect] {
      let hero = aspects[0]
      let rest = Array(1..<count)
      let gaps = spacing * CGFloat(rest.count - 1)
      let inverse = rest.reduce(0) { $0 + 1 / aspects[$1] }
      // hero width = hero · (stack width · inverse + gaps); both widths fill the row.
      var stack = (width - spacing - hero * gaps) / (1 + hero * inverse)
      var lead = width - spacing - stack
      let share = lead / width
      if !(0.45...0.72).contains(share) || stack <= 0 {
        lead = width * min(max(share.isFinite ? share : 0.6, 0.45), 0.72)
        stack = width - spacing - lead
      }
      let height = lead / hero
      var frames = [CGRect(x: 0, y: 0, width: lead, height: height)]
      // The stack fills the hero's height, each tile by its own shape.
      let room = height - gaps
      var top: CGFloat = 0
      for (n, index) in rest.enumerated() {
        let h = n == rest.count - 1 ? height - top : room * (1 / aspects[index]) / inverse
        frames.append(CGRect(x: lead + spacing, y: top, width: stack, height: h))
        top += h + spacing
      }
      return frames
    }

    /// The first image full width (at most three quarters of the width
    /// tall), the rest in one row under it.
    func heroTop() -> [CGRect] {
      let h = min(width / aspects[0], width * 0.75)
      let below = row(Array(1..<count), y: h + spacing, width: width)
      return [CGRect(x: 0, y: 0, width: width, height: h)] + below.frames
    }

    /// Justified rows of two or three (one alone only when it's wide), the
    /// breaks chosen in order to keep each row near square tiles.
    func rows() -> [CGRect] {
      let n = count
      var best = [CGFloat](repeating: .infinity, count: n + 1)
      var from = [Int](repeating: 0, count: n + 1)
      best[0] = 0
      for end in 1...n {
        for size in 1...3 where end - size >= 0 && best[end - size] < .infinity {
          let indices = Array((end - size)..<end)
          if size == 1, aspects[indices[0]] < 1.7 { continue }
          let total = best[end - size] + rowCost(indices)
          if total < best[end] {
            best[end] = total
            from[end] = end - size
          }
        }
      }
      guard best[n] < .infinity else { return row(Array(0..<n), y: 0, width: width).frames }
      var breaks: [Range<Int>] = []
      var end = n
      while end > 0 {
        breaks.insert(from[end]..<end, at: 0)
        end = from[end]
      }
      var frames: [CGRect] = []
      var y: CGFloat = 0
      for range in breaks {
        let laid = row(Array(range), y: y, width: width)
        frames += laid.frames
        y = (laid.frames.first?.maxY ?? y) + spacing
      }
      return frames
    }

    private func rowCost(_ indices: [Int]) -> CGFloat {
      let laid = row(indices, y: 0, width: width)
      let target = width / CGFloat(indices.count) * (indices.count == 1 ? 0.5 : 0.95)
      let h = laid.frames[0].height
      var cost = pow((h - target) / width, 2)
      for (frame, index) in zip(laid.frames, indices) { cost += 4 * pow(AgentImageBento.crop(frame.size, aspect: aspects[index]), 2) }
      return cost
    }

    /// Shrunk to `maxHeight` when taller: heights scale, widths stay, so
    /// tiles crop rather than leave a ragged edge.
    func capped(_ frames: [CGRect]) -> [CGRect] {
      let height = frames.map(\.maxY).max() ?? 0
      guard height > maxHeight else { return frames }
      // Gaps keep their size; only the tiles shrink.
      let scale = maxHeight / height
      return frames.map { frame in
        let top = frame.minY * scale, bottom = frame.maxY * scale
        let gapAbove = frame.minY > 0.5 ? spacing * (1 - scale) : 0
        return CGRect(x: frame.minX, y: top + gapAbove, width: frame.width, height: max(1, bottom - top - gapAbove))
      }
    }

    /// Lower is better: crops (the worst counts most), distance from a
    /// comfortable height for the count, and any tile too small to read.
    func cost(_ frames: [CGRect], arrangement: Arrangement) -> CGFloat {
      guard frames.count == count else { return .infinity }
      let crops = zip(frames, aspects).map { AgentImageBento.crop($0.size, aspect: $1) }
      var cost = 4 * pow(crops.max() ?? 0, 2) + 2 * crops.reduce(0, +) / CGFloat(count)
      let height = frames.map(\.maxY).max() ?? 0
      let target: CGFloat = switch count {
      case 1: height / width
      case 2: 0.7
      case 3: 0.85
      case 4: 0.95
      default: 1.05
      }
      cost += pow(height / width - target, 2)
      for frame in frames where min(frame.width, frame.height) < minTile - 1e-6 {
        cost += 40 * pow((minTile - min(frame.width, frame.height)) / width, 2) + 1
      }
      // Two wide images read best stacked; otherwise side by side.
      if arrangement == .stack, !aspects.allSatisfy({ $0 >= 1.6 }) { cost += 0.25 }
      return cost
    }
  }
}

/// Lays out a batch's tiles at their `AgentImageBento` frames.
struct AgentImageBentoLayout: Layout {
  let aspects: [CGFloat]
  var spacing: CGFloat = 4
  var loneMaxHeight: CGFloat = 360

  struct Cache {
    var width: CGFloat = -1
    var bento: AgentImageBento?
  }

  func makeCache(subviews: Subviews) -> Cache { Cache() }

  func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
    let width = proposal.width ?? 360
    let bento = bento(width: width, cache: &cache)
    // A lone tall image stands narrower than the width: the bento is its size.
    return CGSize(width: bento.frames.map(\.maxX).max() ?? width, height: bento.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
    let bento = bento(width: proposal.width ?? bounds.width, cache: &cache)
    for (index, subview) in subviews.enumerated() where index < bento.tiles.count {
      let frame = bento.tiles[index].frame
      subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
    }
  }

  private func bento(width: CGFloat, cache: inout Cache) -> AgentImageBento {
    if let bento = cache.bento, abs(cache.width - width) < 0.5 { return bento }
    let bento = AgentImageBento(aspects: aspects, width: width, spacing: spacing, loneMaxHeight: loneMaxHeight)
    cache = Cache(width: width, bento: bento)
    return bento
  }
}

/// What Kit judges on a phone about Image Previews' bentos and their grow.
nonisolated enum AgentImageTunables {
  /// The Tuning Panel sections it registers (the key segment after the group), in order.
  /// TuningTests checks a group shows exactly its enums' sections.
  static let sectionTitles = ["Images"]

  static let gutter = Tunable<CGFloat>("transcript.images.gutter", "Bento gutter (pt)", default: 4, in: 0...12, step: 0.5)
  static let linkMaxHeight = Tunable<CGFloat>("transcript.images.linkMaxHeight", "Image link height (pt)", default: 220, in: 160...300, step: 10)
  /// Corners inside the bento; its outer ones are the card corner radius.
  static let innerRadius = Tunable<CGFloat>("transcript.images.innerRadius", "Bento inner corners (pt)", default: 4, in: 0...14, step: 1)

  static func register(in store: TuningStore = .shared) {
    store.register(gutter, innerRadius, linkMaxHeight)
  }
}
