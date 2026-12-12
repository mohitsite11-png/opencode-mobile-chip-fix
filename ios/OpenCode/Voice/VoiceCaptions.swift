import ComposableArchitecture
import SwiftUI

/// Which words of each caption line have appeared, and when. New words queue
/// and appear at least `spacing` apart, so a burst of streamed text still
/// flows in word by word.
struct CaptionReveal: Equatable {
  struct Line: Equatable, Identifiable {
    var id: String
    var isUser: Bool
    var words: [String]
    /// Reveal times of the leading words; the rest are still queued.
    var revealedAt: [TimeInterval]
    /// Words the pacer may reveal; a live line holds back its unfinished last word.
    var revealable: Int
    /// What it was built from: a target that hasn't changed keeps its line.
    var source: CaptionTarget?
    var text: String { words.joined(separator: " ") }
  }

  static let spacing: TimeInterval = 0.045
  /// Every line is laid out word by word on each update, so the column keeps
  /// only the newest lines: past `maxLines` it drops back to `keptLines`.
  static let keptLines = 30
  static let maxLines = 50
  var lines: [Line] = []
  var lastReveal: TimeInterval = -.infinity
  /// The oldest line still shown; lines before it have dropped off the top.
  var firstLineID: String?

  /// Matches lines by ID (or, when the live reply settles under a new ID, by
  /// position and speaker) and keeps the reveal of every unchanged leading word.
  /// `revealed` shows everything at once, for opening onto a call in progress.
  mutating func sync(_ targets: [CaptionTarget], revealed: Bool = false) {
    var targets = targets[...]
    if let firstLineID {
      if let start = targets.firstIndex(where: { $0.id == firstLineID }) {
        targets = targets[start...]
      } else {
        self.firstLineID = nil
      }
    }
    let ids = Set(targets.map(\.id))
    let byID = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    lines = targets.enumerated().map { index, target in
      var previous = byID[target.id]
      // Settled lines don't change while the live one streams: only a
      // changed line is split into words again.
      if !revealed, let previous, previous.source == target { return previous }
      let words = target.text.split(whereSeparator: \.isWhitespace).map(String.init)
      let hasUnfinishedWord = target.isLive && !(target.text.last?.isWhitespace ?? true)
      let revealable = hasUnfinishedWord ? max(0, words.count - 1) : words.count
      if previous == nil, lines.indices.contains(index), lines[index].isUser == target.isUser, !ids.contains(lines[index].id) {
        previous = lines[index]
      }
      let revealedAt: [TimeInterval]
      if revealed {
        revealedAt = Array(repeating: -.infinity, count: revealable)
      } else if let previous {
        let unchanged = zip(previous.words, words).prefix { $0 == $1 }.count
        revealedAt = Array(previous.revealedAt.prefix(min(unchanged, revealable)))
      } else {
        revealedAt = []
      }
      return Line(id: target.id, isUser: target.isUser, words: words, revealedAt: revealedAt, revealable: revealable, source: target)
    }
  }

  /// Drops the oldest lines once more than `maxLines` show (any past
  /// `keptLines` when `force`d). Call it only while nothing is appearing, so
  /// the column's shrink is never read as growth to glide.
  @discardableResult
  mutating func trim(force: Bool = false) -> Bool {
    guard lines.count > (force ? Self.keptLines : Self.maxLines) else { return false }
    lines.removeFirst(lines.count - Self.keptLines)
    firstLineID = lines.first?.id
    return true
  }

  var hasQueued: Bool { lines.contains { $0.revealedAt.count < $0.revealable } }

  /// Seconds until the next queued word may appear, or nil when none is queued.
  func nextRevealDelay(now: TimeInterval) -> TimeInterval? {
    hasQueued ? max(0, lastReveal + Self.spacing - now) : nil
  }

  mutating func revealNext(at now: TimeInterval) {
    guard let index = lines.firstIndex(where: { $0.revealedAt.count < $0.revealable }) else { return }
    lines[index].revealedAt.append(now)
    lastReveal = now
  }
}

/// A word's reveal time, for `CaptionWordRenderer`.
struct CaptionWordReveal: TextAttribute {
  var at: TimeInterval
}

/// Each word fades in where it lies, out of a light blur.
struct CaptionWordRenderer: TextRenderer {
  static let duration: TimeInterval = 0.42
  var now: TimeInterval
  var reduceMotion: Bool

  var displayPadding: EdgeInsets { EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4) }

  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    for line in layout {
      for run in line {
        let at = run[CaptionWordReveal.self]?.at ?? -.infinity
        let progress = (now - at) / Self.duration
        if progress >= 1 {
          context.draw(run)
          continue
        }
        guard progress > 0 else { continue }
        let eased = 1 - pow(1 - progress, 3)
        var word = context
        word.opacity = eased
        if !reduceMotion {
          word.addFilter(.blur(radius: (1 - eased) * 3))
        }
        word.draw(run)
      }
    }
  }
}

// Both speakers start at the leading edge; your lines are dimmer. No visible
// speaker labels: VoiceOver hears “You:” before yours.
struct CaptionLine: View, Equatable {
  let line: CaptionReveal.Line
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.legibilityWeight) private var legibilityWeight

  var body: some View {
    // A line is laid out as its words appear, so the column glides when it wraps.
    CaptionWordFlow(spaceWidth: spaceWidth) {
      ForEach(line.revealedAt.indices, id: \.self) { index in
        Text(verbatim: line.words[index])
          .customAttribute(CaptionWordReveal(at: line.revealedAt[index]))
      }
    }
    .font(.body)
    .foregroundStyle(line.isUser ? .secondary : .primary)
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isStaticText)
    .accessibilityLabel(line.isUser ? "You: \(line.text)" : line.text)
  }

  private var spaceWidth: CGFloat {
    let traits = UITraitCollection {
      $0.preferredContentSizeCategory = UIContentSizeCategory(dynamicTypeSize)
      $0.legibilityWeight = legibilityWeight == .bold ? .bold : .regular
    }
    return (" " as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)]).width
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.line == rhs.line }
}

/// Words wrapped greedily, one view each. A paragraph of `Text` avoids leaving
/// one word on its last line by pulling the word before it down, so appending
/// a word there would move the previous one; here a word never moves once placed.
private struct CaptionWordFlow: Layout {
  var spaceWidth: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let frames = frames(width: proposal.width ?? .infinity, subviews: subviews)
    return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
      subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
    }
  }

  private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
    var frames: [CGRect] = []
    var row = (y: CGFloat(0), height: CGFloat(0))
    var x: CGFloat = 0
    for subview in subviews {
      var size = subview.sizeThatFits(.unspecified)
      if size.width > width {
        // A word wider than the line wraps within its own row.
        size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
      }
      if x > 0, x + spaceWidth + size.width > width {
        row = (row.y + row.height, 0)
        x = 0
      } else if x > 0 {
        x += spaceWidth
      }
      frames.append(CGRect(origin: CGPoint(x: x, y: row.y), size: size))
      x += size.width
      row.height = max(row.height, size.height)
    }
    return frames
  }
}
