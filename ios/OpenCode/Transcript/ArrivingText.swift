import SwiftUI

/// Fades a layer or whole block in from where its arrival's clock stands.
/// Only opacity changes per frame; what it draws is laid out and rendered
/// once. Whole blocks are always wrapped, arriving or not, so a fade never
/// changes their identity or resets their state (a loaded image, a table's rules).
struct ArrivalFade<Content: View>: View, Equatable {
  let time: TimeInterval
  let duration: TimeInterval
  var contentKey: ArrivingText<Content>.ChunkKey?
  @ViewBuilder let content: () -> Content
  @State private var opacity: Double
  @State private var animatedTime: TimeInterval?

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    guard let lk = lhs.contentKey, let rk = rhs.contentKey else { return false }
    return lhs.time == rhs.time && lhs.duration == rhs.duration && lk == rk
  }

  /// A block's view is made when it first appears, which is when it arrives.
  init(
    arriving: Bool = true,
    at time: TimeInterval,
    duration: TimeInterval = TranscriptTextReveal.duration,
    contentKey: ArrivingText<Content>.ChunkKey? = nil,
    @ViewBuilder content: @escaping () -> Content
  ) {
    self.time = time
    self.duration = duration
    self.contentKey = contentKey
    self.content = content
    if arriving {
      let elapsed = max(0, AnimationTimeScale.shared.referenceNow() - time)
      let u = min(1, max(0, elapsed / max(0.01, duration)))
      _opacity = State(initialValue: 1 - (1 - u) * (1 - u))
      _animatedTime = State(initialValue: nil)
    } else {
      _opacity = State(initialValue: 1)
      _animatedTime = State(initialValue: time)
    }
  }

  var body: some View {
    content()
      .opacity(opacity)
      .onAppear { startFadeIfNeeded() }
      .onChange(of: time) { _, _ in startFadeIfNeeded() }
  }

  private func startFadeIfNeeded() {
    guard animatedTime != time else { return }
    animatedTime = time
    let now = AnimationTimeScale.shared.referenceNow()
    let delay = max(0, time - now)
    let elapsed = max(0, now - time)
    let remaining = duration - elapsed
    guard remaining > 0.02 else {
      opacity = 1
      return
    }
    let u = min(1, max(0, elapsed / max(0.01, duration)))
    var snap = Transaction(animation: nil)
    snap.disablesAnimations = true
    withTransaction(snap) {
      opacity = 1 - (1 - u) * (1 - u)
    }
    let wallRemaining = AnimationTimeScale.shared.wallSeconds(forVirtual: remaining)
    let wallDelay = AnimationTimeScale.shared.wallSeconds(forVirtual: delay)
    // motion-allow: bare-system-curve -- the agent reply reveal, a signature moment on TextRevealTunables (Phase 4); clock-corrected per chunk, opacity only
    var transaction = Transaction(animation: .easeOut(duration: wallRemaining).delay(wallDelay))
    transaction.isArrival = true
    withTransaction(transaction) {
      opacity = 1
    }
  }
}

/// Text whose newest characters fade in. The text is laid out once as it
/// is: the characters still arriving are drawn clear in it, and drawn again
/// above, each chunk exactly its own characters: Today as one layer per chunk
/// whose opacity animates on the render server, the sweeps as one overlay
/// whose renderer knows each glyph's chunk. No glyph moves and none takes
/// another chunk's clock. Once every fade has run it is plain text again.
struct ArrivingText<Styled: View>: View {
  let text: AttributedString
  let arrivals: [TranscriptTextReveal.Arrival]
  var knownLength: Int?
  /// Text streaming in keeps its lines: SwiftUI pulls a line's last word down
  /// to keep a short last line company, so each new word could move the word
  /// before it to the next line and back (flashing). A clear run of word
  /// joiners and zero-width spaces after the text keeps the last line long
  /// enough that it never does, without changing any settled layout's lines.
  var holdsLines = false
  /// Keeps `lineHold` active on a prose block while its final chunk fade finishes
  /// after a new block has started below it; never set on code blocks.
  var holdsLinesWhileFading = false
  /// The text style or resolved point size inline math is typeset at.
  var mathStyle: UIFont.TextStyle = .body
  var mathFontSize: CGFloat?
  /// The text's own style or resolved font and line spacing, so tapping or
  /// holding a link (and its inline icon slot) finds it.
  var linkStyle: UIFont.TextStyle?
  var linkFont: UIFont?
  var lineSpacing: CGFloat = 0
  /// Draws Link Icons' slots into every layer (`InlineLinkPresentation`).
  var icons: InlineLinkIconRenderer?
  /// Whether `text` carries session chips, when the caller knows (nil looks),
  /// so text without them never scans for them.
  var hasSessionChips: Bool?
  @ViewBuilder let style: (Text) -> Styled
  /// Re-evaluates the body once the last fade ends, to drop the overlay.
  @State private var settled = 0
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.transcriptTextReveal) private var reveal
  @Environment(\.transcriptTimelineGate) private var timelineGate

  var body: some View {
    if linkFont != nil || linkStyle != nil, !InlineMath.contains(text) {
      content
        .sessionChips(drawn: hasSessionChips ?? SessionChipText.contains(text))
        .linkMenu(for: text, textStyle: linkStyle ?? .body, font: linkFont, lineSpacing: lineSpacing)
        .transcriptDragSource(
          TranscriptDragPayload.hasInlineFileLinks(in: text)
            ? .inlineFileLinks(text: text, textStyle: linkStyle ?? .body, font: linkFont, lineSpacing: lineSpacing)
            : nil,
          cornerRadius: 6,
          surface: .inlineLink
        )
    } else {
      // Typeset math draws images the link layout can't follow.
      content.sessionChips(drawn: hasSessionChips ?? SessionChipText.contains(text))
    }
  }

  @ViewBuilder private var content: some View {
    let _ = settled
    let revealStyle = StreamTextRevealStyle.current
    let now = reveal?.now() ?? AnimationTimeScale.shared.referenceNow()
    // Behind another screen or in the background no fade runs: the text
    // stands as it will once they have. Uncovered, a fade still under way
    // carries on from its own clock. Only text with a fade to run reads the
    // gate, so settled text never observes it.
    let fading = arrivals.contains { now - $0.time < $0.duration }
    let paused = fading && timelineGate?.isPaused == true
    let active = paused ? [] : arrivals.filter { now - $0.time < $0.duration }
    let holding = holdsLines || (holdsLinesWhileFading && fading)
    if InlineMath.contains(text) {
      // Typeset math sits in the text as images; it appears without the
      // per-character fade, which draws characters, not images.
      style(InlineMath.text(text, fontSize: mathFontSize ?? InlineMath.fontSize(mathStyle, dynamicTypeSize)))
        .selectableTranscriptText()
        .accessibilityLabel(InlineMath.spoken(text))
        .accessibilityIdentifier("inline-math")
    } else if !holding, active.isEmpty {
      style(render(text)).selectableTranscriptText()
    } else {
      let ends = active.map { $0.time + $0.duration }.max()
      let chunks = Self.splitChunks(text, active: active, knownLength: knownLength)
      ZStack(alignment: .topLeading) {
        selectable(holding ? text : chunks.base, holding: holding)
        if holding { heldLayer(chunks.base, holding: true) }
        Group {
          if revealStyle == .chunk {
            // Each chunk is its own layer holding its prefix up to the word
            // boundary, built lazily inside the fade and keyed by an O(1)
            // ChunkKey so later chunks never re-evaluate or snap earlier fades.
            ForEach(chunks.overlays, id: \.offset) { slice in
              ArrivalFade(at: slice.time, duration: slice.duration, contentKey: slice.key(holding: holding)) {
                style(render(slice.heldText(holding: holding)))
              }
              .equatable()
            }
          } else if !chunks.overlays.isEmpty {
            StreamSweepOverlay(chunks: chunks.overlays, style: revealStyle, suffix: holding ? Self.lineHold : nil, render: render) { style($0) }
          }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .modifier(ReadsAs(text: text, style: style))
      .task(id: ends) {
        let clock = reveal?.now ?? { AnimationTimeScale.shared.referenceNow() }
        guard let ends, await TranscriptTextReveal.wait(until: ends, now: clock) else { return }
        settled += 1
      }
    }
  }

  /// VoiceOver reads the layered text as the one text it shows. Drawn layers
  /// (the held copy, the fading chunks) are `accessibilityHidden`, but inside
  /// the transcript's hosted cells that doesn't keep them out of the tree, so
  /// the whole stack is represented by the text itself.
  private struct ReadsAs: ViewModifier {
    let text: AttributedString
    let style: (Text) -> Styled

    func body(content: Content) -> some View {
      content.accessibilityRepresentation { style(Text(text)) }
    }
  }

  /// See `holdsLines`.
  static var lineHold: AttributedString {
    var hold = AttributedString(String(repeating: "\u{200B}\u{2060}", count: 6))
    hold.foregroundColor = .clear
    return hold
  }

  private func held(_ text: AttributedString, holding: Bool? = nil) -> AttributedString {
    (holding ?? holdsLines) ? text + Self.lineHold : text
  }

  /// The text as drawn: with its link icons' slots when Link Icons is on.
  private func render(_ text: AttributedString) -> Text {
    let plain: (AttributedString) -> Text = { icons?.text($0) ?? Text($0) }
    if hasSessionChips == false { return plain(text) }
    return SessionChipText.text(text, rest: plain) ?? plain(text)
  }

  /// What selection, Copy and VoiceOver read: the text itself, never the
  /// hold. While the hold is drawn, this copy lays out under it unseen.
  private func selectable(_ text: AttributedString, holding: Bool) -> some View {
    style(render(Self.selectableText(text, holding: holding))).selectableTranscriptText()
  }

  /// The drawn copy that keeps its lines, out of reach of touch and VoiceOver.
  private func heldLayer(_ text: AttributedString, holding: Bool? = nil) -> some View {
    style(render(held(text, holding: holding)))
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  /// The selectable layer's string: `text` as it is, drawn clear while a held
  /// copy is drawn over it.
  static func selectableText(_ text: AttributedString, holding: Bool) -> AttributedString {
    guard holding else { return text }
    var clear = text
    hide(&clear, from: clear.startIndex, to: clear.endIndex)
    return clear
  }

  /// Draws `range` clear: its glyphs keep their place in the layout and
  /// draw no ink. Its background (inline code's pill) is removed rather than
  /// made clear: Core Text fills a clear background rect by rect on the CPU,
  /// across every hidden line, and fills nothing for none. A background never
  /// changes line breaking, so the layout stays the same.
  static func hide(_ text: inout AttributedString, from lower: AttributedString.Index, to upper: AttributedString.Index) {
    guard lower < upper else { return }
    let range = lower..<upper
    text[range].foregroundColor = .clear
    text[range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = nil
    text[range][AttributeScopes.UIKitAttributes.BackgroundColorAttribute.self] = nil
  }

  /// O(1)-sized identity key for an active chunk overlay: its character bounds,
  /// line-hold state, and the chunk's own characters (never the O(n) prefix).
  nonisolated struct ChunkKey: Equatable {
    var offset: Int
    var endOffset: Int
    var layoutEndOffset: Int
    var holding: Bool
    var characters: AttributedString
  }

  struct ChunkSlice: Equatable {
    var time: TimeInterval
    /// Full-text source and index bounds; `text`, `stableText`, and `prefix`
    /// are built lazily so each flush does `O(active tail)` work instead of
    /// copying and clearing `O(n)` prefixes for every active chunk.
    var source = AttributedString()
    var startIndex: AttributedString.Index?
    var endIndex: AttributedString.Index?
    var layoutEndIndex: AttributedString.Index?
    var offset: Int = 0
    var endOffset: Int = 0
    var layoutEndOffset: Int = 0
    var duration: TimeInterval = TranscriptTextReveal.duration
    /// The chunk's own characters (`O(chunk size)`).
    var characters = AttributedString()

    /// Text before this chunk, built on demand.
    var prefix: AttributedString {
      let chars = source.characters
      guard let startIndex, chars.startIndex < startIndex else { return AttributedString() }
      return AttributedString(source[chars.startIndex..<startIndex])
    }

    /// The whole text with everything but this chunk clear, so it lays out
    /// exactly as the base text does. Built on demand.
    var text: AttributedString {
      let chars = source.characters
      let start = startIndex ?? chars.startIndex
      let end = endIndex ?? chars.endIndex
      var slice = source
      ArrivingText.hide(&slice, from: chars.startIndex, to: start)
      ArrivingText.hide(&slice, from: end, to: chars.endIndex)
      return slice
    }

    func heldText(holding: Bool) -> AttributedString {
      let chars = source.characters
      let start = startIndex ?? chars.startIndex
      let end = endIndex ?? chars.endIndex
      let layoutEnd = layoutEndIndex ?? end
      var slice = AttributedString(source[chars.startIndex..<layoutEnd])
      ArrivingText.hide(&slice, from: chars.startIndex, to: start)
      ArrivingText.hide(&slice, from: end, to: layoutEnd)
      return holding ? slice + ArrivingText.lineHold : slice
    }

    func key(holding: Bool) -> ChunkKey {
      ChunkKey(
        offset: offset,
        endOffset: endOffset,
        layoutEndOffset: layoutEndOffset,
        holding: holding,
        characters: characters
      )
    }
  }

  /// Resolves all active chunk boundaries in a single backwards walk from
  /// `endIndex` (`O(active tail)`) and returns the settled base string plus
  /// character-exact overlay slices for each active chunk.
  static func splitChunks(
    _ text: AttributedString,
    active: [TranscriptTextReveal.Arrival],
    knownLength: Int? = nil
  ) -> (base: AttributedString, overlays: [ChunkSlice], count: Int) {
    let sorted = active.sorted { $0.offset < $1.offset }
    guard !sorted.isEmpty else {
      return (text, [], knownLength ?? text.characters.count)
    }
    let characters = text.characters
    let count = knownLength ?? characters.count
    // Walk backwards once from `endIndex` through the sorted active offsets.
    var indices = Array(repeating: characters.endIndex, count: sorted.count)
    var offsets = Array(repeating: count, count: sorted.count)
    var cursor = characters.endIndex
    var cursorOffset = count
    for i in stride(from: sorted.count - 1, through: 0, by: -1) {
      let clamped = min(max(sorted[i].offset, 0), count)
      let delta = clamped - cursorOffset
      if delta < 0 {
        cursor = characters.index(cursor, offsetBy: delta, limitedBy: characters.startIndex) ?? characters.startIndex
        cursorOffset = clamped
      }
      indices[i] = cursor
      offsets[i] = cursorOffset
    }
    var base = text
    let firstIdx = indices[0]
    hide(&base, from: firstIdx, to: characters.endIndex)
    var overlays: [ChunkSlice] = []
    overlays.reserveCapacity(sorted.count)
    for i in 0..<sorted.count {
      let startIdx = indices[i]
      let endIdx = i + 1 < sorted.count ? indices[i + 1] : characters.endIndex
      let startOff = offsets[i]
      let endOff = i + 1 < sorted.count ? offsets[i + 1] : count
      var layoutEndIdx = endIdx
      var layoutEndOff = endOff
      if layoutEndIdx > characters.startIndex {
        let prevIdx = characters.index(before: layoutEndIdx)
        if !characters[prevIdx].isWhitespace {
          while layoutEndIdx < characters.endIndex, !characters[layoutEndIdx].isWhitespace {
            layoutEndIdx = characters.index(after: layoutEndIdx)
            layoutEndOff += 1
          }
        }
      }
      overlays.append(ChunkSlice(
        time: sorted[i].time,
        source: text,
        startIndex: startIdx,
        endIndex: endIdx,
        layoutEndIndex: layoutEndIdx,
        offset: startOff,
        endOffset: endOff,
        layoutEndOffset: layoutEndOff,
        duration: sorted[i].duration,
        characters: AttributedString(text[startIdx..<endIdx])
      ))
    }
    return (base, overlays, count)
  }

  /// Splits `text` once at `firstOffset` into a base string (with `firstOffset..<end`
  /// clear) and a single overlay string (with `0..<firstOffset` clear).
  /// Walks backwards from `endIndex` when `firstOffset` is in the second half
  /// of the string, so streaming into a long block is `O(active tail)` instead of `O(total length)`.
  static func split(
    _ text: AttributedString,
    at firstOffset: Int,
    knownLength: Int? = nil
  ) -> (base: AttributedString, overlay: AttributedString, count: Int) {
    let characters = text.characters
    let count = knownLength ?? characters.count
    let clamped = min(max(firstOffset, 0), count)
    let splitIndex: AttributedString.Index
    if clamped >= count {
      splitIndex = characters.endIndex
    } else if clamped <= 0 {
      splitIndex = characters.startIndex
    } else if clamped > count / 2 {
      splitIndex = characters.index(
        characters.endIndex,
        offsetBy: clamped - count,
        limitedBy: characters.startIndex
      ) ?? characters.startIndex
    } else {
      splitIndex = characters.index(
        characters.startIndex,
        offsetBy: clamped,
        limitedBy: characters.endIndex
      ) ?? characters.endIndex
    }
    var base = text
    hide(&base, from: splitIndex, to: characters.endIndex)
    var overlay = text
    hide(&overlay, from: characters.startIndex, to: splitIndex)
    return (base, overlay, count)
  }
}

/// Frontier and Focus sweeps: each active chunk's glyphs reveal in reading
/// order. The overlay is one `Text` whose chunks carry a `StreamChunkTag`, so
/// `StreamSweepRenderer` knows exactly which glyphs belong to which chunk from
/// SwiftUI's own layout; nothing estimates where a chunk sits on screen, so a
/// glyph never takes another chunk's clock. It draws per frame only while a
/// chunk is arriving.
private struct StreamSweepOverlay<Styled: View>: View {
  let chunks: [ArrivingText<Styled>.ChunkSlice]
  let style: StreamTextRevealStyle
  var suffix: AttributedString?
  var render: (AttributedString) -> Text = { Text($0) }
  @ViewBuilder let styled: (Text) -> Styled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let text = Self.taggedText(chunks, suffix: suffix, render: render)
    let feather = TextRevealTunables.feather.value
    let blurRadius = reduceMotion ? 0 : TextRevealTunables.blurRadius.value
    let lift = TextRevealTunables.phosphorLift.value
    // Never paused on `scenePhase`: transcript rows are `UIHostingConfiguration`
    // cells, where it reads its default (`.background`), which froze the sweep
    // between chunks so they popped in whole. It only exists while a chunk
    // arrives (under a second).
    TimelineView(.animation) { context in
      let now = AnimationTimeScale.shared.referenceNow(at: context.date.timeIntervalSinceReferenceDate)
      styled(text).textRenderer(StreamSweepRenderer(
        progress: chunks.map { min(1, max(0, (now - $0.time) / max(0.01, $0.duration))) },
        focus: style == .focus,
        feather: feather,
        blurRadius: blurRadius,
        lift: lift
      ))
    }
  }

  /// The text before the first chunk (not drawn), then each chunk tagged with its index.
  static func taggedText(
    _ chunks: [ArrivingText<Styled>.ChunkSlice],
    suffix: AttributedString? = nil,
    render: (AttributedString) -> Text = { Text($0) }
  ) -> Text {
    guard let first = chunks.first else { return Text("") }
    var parts = [render(first.prefix)]
    for (index, chunk) in chunks.enumerated() {
      parts.append(render(chunk.characters).customAttribute(StreamChunkTag(index: index)))
    }
    if let suffix { parts.append(Text(suffix)) }
    return Text.concatenated(parts)
  }
}

nonisolated struct StreamChunkTag: TextAttribute {
  var index: Int
}

/// Draws each tagged chunk's glyphs with the sweep's opacity for their place
/// in the chunk's reading order; untagged text (already shown by the base) is skipped.
nonisolated struct StreamSweepRenderer: TextRenderer {
  var progress: [Double]
  var focus: Bool
  var feather: Double
  var blurRadius: Double
  var lift: Double

  func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
    var counts = Array(repeating: 0, count: progress.count)
    for line in layout {
      for run in line {
        if let tag = run[StreamChunkTag.self], tag.index < counts.count { counts[tag.index] += run.count }
      }
    }
    // Focus blurs glyphs by how far they still have to go. A filter on each
    // glyph would be a layer per glyph each frame; glyphs share a few layers
    // instead, one per step of blur.
    let steps = 6
    var blurred = Array(repeating: [(Text.Layout.RunSlice, Double)](), count: steps + 1)
    var seen = Array(repeating: 0, count: progress.count)
    for line in layout {
      for run in line {
        guard let tag = run[StreamChunkTag.self], tag.index < progress.count else { continue }
        let u = progress[tag.index]
        if u >= 1 {
          ctx.draw(run)
          seen[tag.index] += run.count
          continue
        }
        let count = max(1, counts[tag.index])
        for slice in run {
          let position = (Double(seen[tag.index]) + 0.5) / Double(count)
          seen[tag.index] += 1
          let alpha = Self.alpha(progress: u, position: position, feather: feather)
          guard alpha > 0.004 else { continue }
          let step = focus && blurRadius > 0 ? Int(((1 - alpha) * Double(steps)).rounded()) : 0
          if step == 0 {
            var glyph = ctx
            glyph.opacity = alpha
            glyph.draw(slice)
          } else {
            blurred[step].append((slice, alpha))
          }
        }
      }
    }
    for step in 1...steps where !blurred[step].isEmpty {
      let remaining = Double(step) / Double(steps)
      ctx.drawLayer { layer in
        let radius = remaining * blurRadius
        if radius >= 0.25 { layer.addFilter(.blur(radius: radius)) }
        let boost = Float(1 + lift * remaining)
        if boost > 1.001 {
          var matrix = ColorMatrix()
          matrix.r1 = boost; matrix.g2 = boost; matrix.b3 = boost
          layer.addFilter(.colorMatrix(matrix))
        }
        for (slice, alpha) in blurred[step] {
          var glyph = layer
          glyph.opacity = alpha
          glyph.draw(slice)
        }
      }
    }
  }

  /// A feathered frontier crossing the chunk (positions 0…1) as `progress`
  /// runs 0…1, reaching full opacity everywhere by the end, so handing the
  /// chunk to the base text never changes a pixel. The head moves evenly and
  /// the feather spans most of a chunk, so each glyph fades over about half
  /// the reveal rather than popping in as the head passes.
  static func alpha(progress u: Double, position p: Double, feather scale: Double) -> Double {
    guard u < 1 else { return 1 }
    let feather = 0.9 * max(0.05, scale)
    let head = -feather * 0.25 + (1 + feather * 1.1) * u
    let lo = head - feather * 0.65, hi = head + feather * 0.35
    let t = min(1, max(0, (p - lo) / (hi - lo)))
    let sweep = 1 - t * t * (3 - 2 * t)
    let settledT = min(1, max(0, (u - 0.76) / 0.24))
    let settled = settledT * settledT * (3 - 2 * settledT)
    return min(1, max(0, sweep + (1 - sweep) * settled))
  }
}
