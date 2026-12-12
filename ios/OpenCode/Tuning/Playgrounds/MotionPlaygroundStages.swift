import Observation
import SwiftUI
import UIKit

// MARK: - Release

/// A card dragged between two slots: it follows the finger (banded past the
/// ends), commits on the one flick rule, and settles on `Motion.release`
/// stepped by `SpringSolver` at the display's rate, so a catch mid-return
/// picks it up exactly where it's drawn.
struct ReleaseStage: View {
  @State private var model = ReleaseModel()
  @State private var dragStart: CGFloat?
  @State private var isArmed = false
  @State private var crossings = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private static let card: CGFloat = 64
  private static let inset: CGFloat = 20

  var body: some View {
    MotionStage("Release") {
      GeometryReader { proxy in
        let travel = max(1, proxy.size.width - Self.card - Self.inset * 2)
        ZStack(alignment: .leading) {
          HStack {
            slot
            Spacer()
            slot
          }
          .padding(.horizontal, Self.inset)
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.accentColor)
            .overlay {
              Image(systemName: "arrow.left.and.right")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            }
            .frame(width: Self.card, height: Self.card)
            .offset(x: Self.inset + model.offset(travel: travel))
            .gesture(drag(travel: travel))
            .accessibilityElement()
            .accessibilityLabel("Card")
            .accessibilityValue(model.side == 0 ? "Left" : "Right")
            .accessibilityAction(named: "Move") { move(travel: travel) }
            .accessibilityIdentifier("motion-playground-release")
        }
        .frame(maxHeight: .infinity)
      }
      .frame(height: 112)
      .haptic(.threshold, trigger: crossings)
    }
  }

  private var slot: some View {
    RoundedRectangle(cornerRadius: 18, style: .continuous)
      .strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
      .frame(width: Self.card, height: Self.card)
      .accessibilityHidden(true)
  }

  private func drag(travel: CGFloat) -> some Gesture {
    DragGesture(minimumDistance: 2)
      .onChanged { value in
        let band = MotionRubberBand(dimension: travel)
        if dragStart == nil {
          dragStart = band.unband(model.grab(travel: travel), in: 0...travel)
        }
        let raw = (dragStart ?? 0) + value.translation.width
        model.follow(band.band(raw, in: 0...travel), travel: travel)
        let armed = MotionRelease.shouldCommit(progress: progress(raw, travel: travel), velocity: 0)
        if armed != isArmed {
          isArmed = armed
          crossings += 1
        }
      }
      .onEnded { value in
        let band = MotionRubberBand(dimension: travel)
        let raw = (dragStart ?? 0) + value.translation.width
        dragStart = nil
        isArmed = false
        let towardOther = model.side == 0 ? value.velocity.width : -value.velocity.width
        if MotionRelease.shouldCommit(progress: progress(raw, travel: travel), velocity: towardOther) {
          model.side = 1 - model.side
        }
        // Past an end, the card is drawn moving at the band's slope.
        let excess = raw < 0 ? raw : max(0, raw - travel)
        model.release(travel: travel, velocity: value.velocity.width * band.slope(at: excess), reduceMotion: reduceMotion)
      }
  }

  private func progress(_ raw: CGFloat, travel: CGFloat) -> CGFloat {
    model.side == 0 ? raw / travel : 1 - raw / travel
  }

  private func move(travel: CGFloat) {
    _ = model.grab(travel: travel)
    model.side = 1 - model.side
    model.release(travel: travel, velocity: 0, reduceMotion: reduceMotion)
  }
}

/// The card's position, a plain object stepping `SpringSolver` on a
/// `MotionDisplayLink` (motion at the display's rate stays out of state).
@MainActor @Observable
final class ReleaseModel {
  /// `0` left, `1` right: where it rests.
  var side: CGFloat = 0
  /// Drawn position as a fraction of the travel, banded past the ends.
  private(set) var position: CGFloat = 0
  @ObservationIgnored private var solver: SpringSolver?
  @ObservationIgnored private var link: MotionDisplayLink?
  @ObservationIgnored private var travel: CGFloat = 1
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  func offset(travel: CGFloat) -> CGFloat { position * travel }

  /// Stops any settle and returns where the card is drawn, in points.
  func grab(travel: CGFloat) -> CGFloat {
    link?.stop()
    solver = nil
    return position * travel
  }

  func follow(_ offset: CGFloat, travel: CGFloat) {
    position = offset / max(travel, 1)
  }

  /// Settles on `side` on `Motion.release`, carrying `velocity` (points per second).
  func release(travel: CGFloat, velocity: CGFloat, reduceMotion: Bool) {
    self.travel = max(travel, 1)
    solver = SpringSolver(.release, value: position * self.travel, velocity: velocity, target: side * self.travel, reduceMotion: reduceMotion)
    if link == nil {
      link = MotionDisplayLink(surface: "motion-playground-release") { [weak self] tick in
        self?.step(tick.dt) ?? .stop
      }
    }
    link?.start()
  }

  private func step(_ dt: CGFloat) -> MotionDisplayLink.Action {
    guard var solver else { return .stop }
    let step = solver.step(dt: dt)
    self.solver = solver
    position = step.value / travel
    if step.isSettled {
      self.solver = nil
      return .stop
    }
    return .continue
  }
}

// MARK: - Flight

/// A thumbnail flying to a wider slot on `Motion.flight`, its width leading
/// its height (`MotionFlightGeometry`); a cross-fade under Reduce Motion.
struct FlightStage: View {
  @State private var hasFlown = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    MotionStage("Flight") {
      MotionStageAction(title: hasFlown ? "Return" : "Fly", identifier: "flight") {
        withAnimation(Motion.flight.animation(reduceMotion: reduceMotion)) {
          hasFlown.toggle()
        }
      }
    } content: {
      GeometryReader { proxy in
        let source = CGRect(x: 20, y: (proxy.size.height - 56) / 2, width: 56, height: 56)
        let slot = CGRect(x: proxy.size.width - 20 - 144, y: (proxy.size.height - 88) / 2, width: 144, height: 88)
        ZStack(alignment: .topLeading) {
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            .frame(width: slot.width, height: slot.height)
            .offset(x: slot.minX, y: slot.minY)
            .accessibilityHidden(true)
          if reduceMotion {
            Thumbnail()
              .modifier(FlightPlacement(progress: 0, from: source, to: slot))
              .opacity(hasFlown ? 0 : 1)
              .accessibilityHidden(hasFlown)
              .allowsHitTesting(false)
            Thumbnail()
              .modifier(FlightPlacement(progress: 1, from: source, to: slot))
              .opacity(hasFlown ? 1 : 0)
              .accessibilityHidden(!hasFlown)
              .allowsHitTesting(false)
          } else {
            Thumbnail()
              .modifier(FlightPlacement(progress: hasFlown ? 1 : 0, from: source, to: slot))
          }
        }
      }
      .frame(height: 128)
      .haptic(.tap, trigger: hasFlown)
    }
  }
}

private struct Thumbnail: View {
  var body: some View {
    RoundedRectangle(cornerRadius: 12, style: .continuous)
      .fill(LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
      .overlay {
        Image(systemName: "mountain.2.fill")
          .font(.title3)
          .foregroundStyle(.white.opacity(0.9))
      }
      .accessibilityLabel("Photo")
  }
}

private struct FlightPlacement: ViewModifier, Animatable {
  var progress: CGFloat
  let from: CGRect
  let to: CGRect

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func body(content: Content) -> some View {
    let rect = MotionFlightGeometry.rect(from: from, to: to, progress: progress)
    content
      .frame(width: rect.width, height: rect.height)
      .offset(x: rect.minX, y: rect.minY)
  }
}

// MARK: - Ambient

/// The shared clock: a glyph breathing on `AmbientTimelineView` and a sweep
/// on the render server (`RenderServerLoop.sweep`), both settled under
/// Reduce Motion.
struct AmbientStage: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    MotionStage("Ambient") {
      HStack(spacing: 28) {
        AmbientTimelineView { sample in
          Image(systemName: "ellipsis.bubble.fill")
            .font(.system(size: 34))
            .foregroundStyle(.tint)
            .opacity(1 - 0.6 * sample.breath)
            .scaleEffect(1 - 0.06 * sample.breath)
        }
        .accessibilityLabel("Working")
        SweepBar(isMoving: !reduceMotion)
          .frame(height: 6)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, 24)
      .frame(height: 104)
    }
  }
}

private struct SweepBar: UIViewRepresentable {
  let isMoving: Bool

  func makeUIView(context: Context) -> SweepBarView { SweepBarView() }

  func updateUIView(_ view: SweepBarView, context: Context) {
    view.isMoving = isMoving
  }
}

/// A capsule track with a highlight sweeping across it, once per
/// `Motion.sweepPeriod`, on the render server.
final class SweepBarView: UIView {
  private let highlight = CAGradientLayer()
  private lazy var loop = RenderServerLoop.sweep(
    layer: highlight,
    key: "sweep",
    keyPath: "locations",
    from: [-0.4, -0.2, 0] as [NSNumber],
    to: [1, 1.2, 1.4] as [NSNumber]
  )

  var isMoving = false {
    didSet { loop.isEnabled = isMoving }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = UIColor.tertiarySystemFill
    clipsToBounds = true
    highlight.startPoint = CGPoint(x: 0, y: 0.5)
    highlight.endPoint = CGPoint(x: 1, y: 0.5)
    highlight.locations = [-0.4, -0.2, 0]
    layer.addSublayer(highlight)
    updateColors()
    registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: SweepBarView, _: UITraitCollection) in
      view.updateColors()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.cornerRadius = bounds.height / 2
    highlight.frame = bounds
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    loop.windowChanged(window)
  }

  private func updateColors() {
    let shine = UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.5)
    highlight.colors = [shine.withAlphaComponent(0).cgColor, shine.cgColor, shine.withAlphaComponent(0).cgColor]
  }
}
