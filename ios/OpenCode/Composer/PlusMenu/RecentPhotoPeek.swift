import ComposableArchitecture
import SwiftUI

/// Holding + with the New Plus Menu on (OC-354): a strip of the newest
/// photos stands over the composer with everything else blurred; sliding
/// along it picks one (a selection tick at each), and letting go adds it.
/// Letting go off the strip adds nothing. Only shown when the library is
/// already readable, so a hold never raises the access alert.
@MainActor @Observable
final class RecentPhotoPeek {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private(set) var isShown = false
  /// The photo under the finger.
  private(set) var highlighted: String?
  /// The photos on the strip and where each rests, in
  /// `AttachmentMenuAnchors.space`, fixed as it opens.
  private(set) var tiles: [Tile] = []

  struct Tile: Equatable, Identifiable {
    let id: String
    let frame: CGRect
  }

  @ObservationIgnored @Dependency(\.haptics) private var haptics

  static let spacing: CGFloat = 8
  /// Between the composer's top and the strip's bottom.
  static let gap: CGFloat = 14
  /// Slop around + before the finger counts as having left it.
  private static let buttonSlop: CGFloat = 8

  /// Where `count` tiles rest above `composer`, as many as fit its width.
  static func layout(_ ids: [String], above composer: CGRect) -> [Tile] {
    let columns = composer.width > 600 ? 7 : 5
    let n = min(ids.count, columns)
    guard n > 0, composer.width > 0 else { return [] }
    let side = ((composer.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
    let y = composer.minY - gap - side
    return ids.prefix(n).enumerated().map { i, id in
      Tile(id: id, frame: CGRect(x: composer.minX + CGFloat(i) * (side + spacing), y: y, width: side, height: side))
    }
  }

  func show(_ ids: [String], above composer: CGRect) {
    tiles = Self.layout(ids, above: composer)
    guard !tiles.isEmpty else { return }
    highlighted = nil
    isShown = true
    haptics.play(.lightTap)
  }

  /// Sliding reads only the finger's x, once it has left +.
  func moved(to point: CGPoint, button: CGRect) {
    guard isShown else { return }
    let left = !button.insetBy(dx: -Self.buttonSlop, dy: -Self.buttonSlop).contains(point)
    let id = left ? Self.tile(atX: point.x, in: tiles) : nil
    guard id != highlighted else { return }
    highlighted = id
    if id != nil { haptics.play(.selection) }
  }

  /// The photo to add, if the finger let go on one.
  func ended() -> String? {
    defer { hide() }
    guard let highlighted else { return nil }
    haptics.play(.lightTap)
    return highlighted
  }

  func hide() {
    highlighted = nil
    isShown = false
  }

  static func tile(atX x: CGFloat, in tiles: [Tile]) -> String? {
    guard let first = tiles.first, let last = tiles.last else { return nil }
    // Past either end, the end tile: a thumb overshoots.
    if x < first.frame.minX { return first.id }
    if x > last.frame.maxX { return last.id }
    return tiles.first { x <= $0.frame.maxX + spacing / 2 }?.id
  }
}

/// The strip itself, over a blur of the whole screen. Its tiles arrive out
/// of the + one after another, out of a blur, and leave the same way.
struct RecentPhotoPeekOverlay: View {
  let peek: RecentPhotoPeek
  let library: PlusPhotoLibrary
  /// The tile under the finger tells it where it is; letting go sends it
  /// flying into the composer from there.
  let flights: PhotoFlights

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    GeometryReader { proxy in
      let origin = proxy.frame(in: .named(AttachmentMenuAnchors.space)).origin
      let stripTop = (peek.tiles.first?.frame.minY ?? (proxy.size.height - 160)) - origin.y
      ZStack(alignment: .topLeading) {
        RecentPhotoPeekBackdrop(
          progress: peek.isShown ? 1 : 0,
          shown: peek.isShown,
          stripTop: stripTop,
          size: proxy.size,
          blur: reduceTransparency ? 0 : MotionReduce.blur(PlusMenuTunables.peekBlur.value, reduceMotion: reduceMotion),
          dim: PlusMenuTunables.peekDim.value * (reduceTransparency ? 1.6 : 1),
          feather: PlusMenuTunables.peekFeather.value
        )
        .animation(Motion.panelOpen.animation(peek.isShown ? .enter : .exit, reduceMotion: reduceMotion), value: peek.isShown)
        ForEach(Array(peek.tiles.enumerated()), id: \.element.id) { index, tile in
          RecentPhotoPeekTile(
            id: tile.id,
            cacheKey: library.cacheKey(for: tile.id, side: tile.frame.width, scale: displayScale),
            duration: library.photo(tile.id)?.formattedDuration,
            side: tile.frame.width,
            scale: displayScale,
            isHighlighted: peek.highlighted == tile.id,
            inFlight: flights.hidesPhoto(tile.id),
            flights: flights,
            cached: library.cachedThumbnail(tile.id, side: tile.frame.width, scale: displayScale)
              ?? library.cachedThumbnail(tile.id, side: PlusPhotoLibrary.gridThumbnailSide, scale: displayScale),
            load: { [library] id, side, scale, onDegraded in
              await library.thumbnail(id, side: side, scale: scale, onDegraded: onDegraded)
            }
          )
          .modifier(PeekArrival(
            shown: peek.isShown ? 1 : 0, reduceMotion: reduceMotion,
            // From just above +, the first tile's corner.
            from: CGSize(width: -tile.frame.minX + (peek.tiles.first?.frame.minX ?? 0) - CGFloat(index) * 6, height: tile.frame.height * 0.35)
          ))
          // One after another out of +, all at once back into it.
          .animation(
            peek.isShown
              ? Motion.microIn.staggered(index: index, reduceMotion: reduceMotion)
              : Motion.microOut.animation(reduceMotion: reduceMotion),
            value: peek.isShown
          )
          .offset(x: tile.frame.minX - origin.x, y: tile.frame.minY - origin.y)
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Blurs only the bottom band around the recent-photo strip and composer,
/// leaving the transcript above untouched.
private struct RecentPhotoPeekBackdrop: View, Animatable {
  var progress: CGFloat
  let shown: Bool
  let stripTop: CGFloat
  let size: CGSize
  let blur: CGFloat
  let dim: CGFloat
  let feather: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    let strength = Double(min(max(progress, 0), 1))
    let top = max(stripTop - feather, 0)
    let bandHeight = max(size.height - top, 1)
    let rampEnd = min(max(Double(feather / bandHeight), 0.05), 0.85)
    ZStack(alignment: .topLeading) {
      if shown || strength > 0.001 {
        if dim > 0 {
          LinearGradient(
            colors: [.clear, .black.opacity(Double(dim) * strength)],
            startPoint: .top,
            endPoint: .bottom
          )
          .frame(width: size.width, height: bandHeight)
          .offset(y: top)
        }
        if blur > 0 {
          ProgressiveBlur(
            band: rampEnd...1,
            radius: (blur * CGFloat(strength) * 2).rounded() / 2
          )
          .frame(width: size.width, height: bandHeight)
          .offset(y: top)
        }
      }
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
  }
}

private struct RecentPhotoPeekTile: View {
  let id: String
  let cacheKey: PlusPhotoLibrary.ThumbnailCacheKey
  let duration: String?
  let side: CGFloat
  let scale: CGFloat
  let isHighlighted: Bool
  let inFlight: Bool
  let flights: PhotoFlights
  let cached: UIImage?
  let load: @MainActor (String, CGFloat, CGFloat, @escaping @MainActor (UIImage) -> Void) async -> UIImage?

  @State private var image: UIImage?
  @State private var placed = PhotoTilePlace()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let radius: CGFloat = 14
  static let lift: CGFloat = 1.14
  static let rise: CGFloat = 6

  private var resolvedImage: UIImage? { image ?? cached }

  /// Highlighted, where it's drawn (lifted and scaled from its foot), with
  /// its ring: where a flight leaves from.
  private func report() {
    let frame = placed.frame
    guard isHighlighted, frame != .zero else { return flights.source(id, nil) }
    let lifted = reduceMotion ? 1 : Self.lift
    let width = frame.width * lifted, height = frame.height * lifted
    let drawn = CGRect(x: frame.midX - width / 2, y: frame.maxY - height - (reduceMotion ? 0 : Self.rise), width: width, height: height)
    flights.source(id, PhotoFlights.Source(frame: drawn, radius: Self.radius * lifted, ring: 0.9, image: resolvedImage))
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
    Color(.secondarySystemFill)
      .overlay {
        if let resolvedImage {
          Image(uiImage: resolvedImage).resizable().scaledToFill()
        }
      }
      .overlay(alignment: .bottomLeading) {
        if let duration {
          VideoDurationBadge(duration: duration, style: .compact)
        }
      }
      .frame(width: side, height: side)
      .clipShape(shape)
      .overlay(shape.stroke(.white.opacity(isHighlighted ? 0.9 : 0), lineWidth: 2))
      .shadow(color: .black.opacity(isHighlighted ? 0.35 : 0.15), radius: isHighlighted ? 12 : 6, y: isHighlighted ? 6 : 3)
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
        placed.frame = frame
        if isHighlighted { report() }
      }
      .scaleEffect(isHighlighted && !reduceMotion ? Self.lift : 1, anchor: .bottom)
      .offset(y: isHighlighted && !reduceMotion ? -Self.rise : 0)
      .animation(Motion.microIn.animation(isHighlighted ? .enter : .exit, reduceMotion: reduceMotion), value: isHighlighted)
      // Its photo in the air: gone from the strip at once.
      .opacity(inFlight ? 0 : 1) // tap-target: ok its photo is in the air for one flight (~0.3 s); the slot comes back on landing
      .onChange(of: isHighlighted) { report() }
      .onChange(of: resolvedImage.map(ObjectIdentifier.init)) { report() }
      .task(id: cacheKey) {
        if let cached { image = cached }
        if let loaded = await load(id, side, scale, { preview in
          if image == nil { image = preview }
        }) {
          image = loaded
        }
      }
  }
}

/// A tile arriving out of + (and out of a blur), and leaving back into it.
private struct PeekArrival: ViewModifier, Animatable {
  var shown: CGFloat
  let reduceMotion: Bool
  let from: CGSize

  var animatableData: CGFloat {
    get { shown }
    set { shown = newValue }
  }

  func body(content: Content) -> some View {
    let p = min(max(shown, 0), 1.2)
    let clamped = min(max(shown, 0), 1)
    let away = reduceMotion ? 0 : 1 - p
    content
      .scaleEffect(reduceMotion ? 1 : 0.4 + 0.6 * p, anchor: .bottomLeading)
      .offset(x: from.width * away, y: from.height * away)
      .blur(radius: reduceMotion || clamped > 0.98 || clamped < 0.02 ? 0 : (1 - clamped) * 10)
      .opacity(Double(clamped))
  }
}
