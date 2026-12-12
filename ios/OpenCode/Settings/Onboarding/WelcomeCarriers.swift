import SwiftUI

/// What carries each message between the devices, over both of them: a
/// pearl of light with a continuous comet tail for what the person says,
/// leaving the phone's ↑ and absorbing into the laptop's bubble, and the
/// dark OpenCode webpage screenshot itself for the proof, lifting off the
/// browser and landing seamlessly on its tile in the phone's transcript.
struct WelcomeCarriers: View {
  let frame: WelcomeFrame
  let targets: [WelcomeTarget: CGRect]
  let layout: WelcomeSceneLayout

  var body: some View {
    ZStack(alignment: .topLeading) {
      Canvas { context, _ in
        let radius = max(2.8, layout.size.width * 0.011)
        if let flight = frame.outbound, let from = targets[.phoneSend], let to = targets[.deskPrompt] {
          Self.drawPearl(flight, from: from, to: to, lift: frame.pearlArc, radius: radius, in: &context)
        }
        if let flight = frame.outbound2, let from = targets[.phoneSend], let to = targets[.deskShip] {
          Self.drawPearl(flight, from: from, to: to, lift: frame.pearlArc, radius: radius, in: &context)
        }
      }
      if let flight = frame.inbound, let from = targets[.browserPage], let to = targets[.phoneShot] {
        WelcomeScreenshotCarrier(
          flight: flight, from: from, to: to,
          lift: frame.shotArc, apexScale: frame.shotScale,
          fromRadius: 8.5 * layout.laptopScale,
          toRadius: JustifiedImageRows.cornerRadius * layout.phoneScale
        )
      }
    }
    .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
  }

  /// Smooth thrown-arc progress `tau` seconds into a trip of `travel` seconds:
  /// crisp launch impulse off the button, visible arc across the gap, and a
  /// zero-overshoot glide into the destination.
  static func along(_ tau: Double, travel: Double) -> Double {
    guard tau > 0 else { return 0 }
    guard tau < travel, travel > 0 else { return 1 }
    let u = (tau / travel).clamped01
    return 1 - pow(1 - u, 2.4)
  }

  /// A point on the thrown quadratic Bézier arc from `a` to `b`, rising by
  /// `lift` of the distance between them at the apex.
  static func arc(_ s: Double, from a: CGPoint, to b: CGPoint, lift: CGFloat) -> CGPoint {
    let distance = hypot(b.x - a.x, b.y - a.y)
    let control = CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - distance * lift)
    let t = CGFloat(s)
    return CGPoint(
      x: (1 - t) * (1 - t) * a.x + 2 * (1 - t) * t * control.x + t * t * b.x,
      y: (1 - t) * (1 - t) * a.y + 2 * (1 - t) * t * control.y + t * t * b.y
    )
  }

  // MARK: The pearl

  private static let pearl = Color(.sRGB, red: 1, green: 0.96, blue: 0.9)
  private static let corona = Color(.sRGB, red: 0.45, green: 0.68, blue: 1.0)

  /// The spoken message's light: a press bloom + ring where ↑ fires, a
  /// continuous tapered comet ribbon along the arc, a velocity-aligned pearl
  /// head, and a bubble-shaped arrival ripple that cools smoothly.
  static func drawPearl(
    _ flight: WelcomeFrame.Flight, from: CGRect, to: CGRect,
    lift: CGFloat, radius r: CGFloat, in context: inout GraphicsContext
  ) {
    let start = CGPoint(x: from.midX, y: from.midY)
    let end = CGPoint(x: to.midX, y: to.midY)
    let tau = flight.tau, travel = flight.travel
    let opacity = flight.opacity

    // Leaving: ↑ flashes with a crisp press ring and warm bloom.
    let launch = (tau / 0.22).clamped01
    if launch < 1 {
      let cool = (1 - launch) * (1 - launch)
      var glow = context
      glow.addFilter(.blur(radius: r * 1.8))
      let size = r * (2.2 + 3.2 * CGFloat(launch))
      glow.fill(
        Path(ellipseIn: CGRect(x: start.x - size, y: start.y - size, width: size * 2, height: size * 2)),
        with: .color(pearl.opacity(0.55 * cool * opacity))
      )
      let ring = r * (1.6 + 3.4 * CGFloat(launch))
      context.stroke(
        Path(ellipseIn: CGRect(x: start.x - ring, y: start.y - ring, width: ring * 2, height: ring * 2)),
        with: .color(pearl.opacity(0.45 * cool * opacity)),
        lineWidth: max(0.5, r * 0.28 * CGFloat(1 - launch))
      )
    }

    // Continuous comet tail: stroked round-capped segments so the ribbon stays
    // mathematically seamless at any speed and cools into the bubble on landing.
    let tailSpan = 0.17
    if tau < travel + tailSpan {
      let headTau = min(tau, travel)
      let tailTau = max(0, tau - tailSpan)
      let postFade = 1 - ((tau - travel) / tailSpan).clamped01
      let steps = 18
      let pts = (0...steps).map { step -> CGPoint in
        let f = Double(step) / Double(steps)
        let sampleTau = tailTau + (headTau - tailTau) * f
        return arc(along(sampleTau, travel: travel), from: start, to: end, lift: lift)
      }
      var trailPath = Path()
      if let first = pts.first {
        trailPath.move(to: first)
        for pt in pts.dropFirst() { trailPath.addLine(to: pt) }
      }
      var trailGlow = context
      trailGlow.addFilter(.blur(radius: r * 1.5))
      trailGlow.stroke(
        trailPath,
        with: .color(corona.opacity(0.28 * opacity * postFade)),
        style: StrokeStyle(lineWidth: r * 1.4, lineCap: .round, lineJoin: .round)
      )
      let midS = along((tailTau + headTau) * 0.5, travel: travel)
      let depth = CGFloat(sin(.pi * midS))
      for step in 0..<steps {
        let f = CGFloat(step + 1) / CGFloat(steps)
        let width = r * (0.28 + 1.35 * f * f) * (1 + 0.22 * depth) * CGFloat(postFade)
        guard width > 0.25 else { continue }
        var seg = Path()
        seg.move(to: pts[step])
        seg.addLine(to: pts[step + 1])
        let tint = f > 0.55 ? pearl : corona
        let alpha = Double(0.05 + 0.36 * f * f) * postFade * opacity
        context.stroke(
          seg,
          with: .color(tint.opacity(alpha)),
          style: StrokeStyle(lineWidth: width, lineCap: .round)
        )
      }
    }

    if tau < travel {
      let s = along(tau, travel: travel)
      let ahead = along(min(travel, tau + 0.016), travel: travel)
      let depth = CGFloat(sin(.pi * s))
      let point = arc(s, from: start, to: end, lift: lift)
      let next = arc(ahead, from: start, to: end, lift: lift)
      let speed = min(1, hypot(next.x - point.x, next.y - point.y) / max(1, r * 3.2))
      let angle = atan2(next.y - point.y, next.x - point.x)
      let size = r * (0.82 + 0.18 * CGFloat(launch)) * (1 + 0.28 * depth)

      // Atmospheric dual halo (cool blue outer + warm inner).
      var outerHalo = context
      outerHalo.addFilter(.blur(radius: size * 2.4))
      outerHalo.fill(
        Path(ellipseIn: CGRect(x: point.x - size * 3, y: point.y - size * 3, width: size * 6, height: size * 6)),
        with: .color(corona.opacity(0.32 * opacity))
      )
      var innerHalo = context
      innerHalo.addFilter(.blur(radius: size * 1.3))
      innerHalo.fill(
        Path(ellipseIn: CGRect(x: point.x - size * 2, y: point.y - size * 2, width: size * 4, height: size * 4)),
        with: .color(pearl.opacity(0.46 * opacity))
      )

      // Velocity-stretched pearl head.
      var head = context
      head.translateBy(x: point.x, y: point.y)
      head.rotate(by: .radians(Double(angle)))
      let stretchX = 1 + 0.16 * speed
      let stretchY = 1 / sqrt(stretchX)
      let rx = size * stretchX, ry = size * stretchY
      let core = Path(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
      head.fill(core, with: .radialGradient(
        Gradient(colors: [.white, pearl, Color(.sRGB, red: 0.78, green: 0.86, blue: 1.0)]),
        center: CGPoint(x: -rx * 0.22, y: -ry * 0.28), startRadius: 0, endRadius: rx * 1.25
      ))
      head.opacity = opacity
      head.fill(
        Path(ellipseIn: CGRect(x: -rx * 0.48, y: -ry * 0.62, width: rx * 0.48, height: ry * 0.36)),
        with: .color(.white.opacity(0.92))
      )
    }

    // Absorbed: a rounded-rect glow and ripple conform to the prompt bubble
    // and cool smoothly, rather than cutting a circular ring across its text.
    let landed = tau - travel
    if landed >= 0 {
      let p = (landed / WelcomeFrame.Flight.afterglow).clamped01
      let fade = (1 - p) * (1 - p)
      let bubbleCorner = min(to.height / 2, r * 2.4)
      var glow = context
      glow.addFilter(.blur(radius: r * 2.4))
      glow.fill(
        Path(roundedRect: to.insetBy(dx: -r * 0.8, dy: -r * 0.8), cornerRadius: bubbleCorner),
        with: .color(corona.opacity(0.34 * fade * opacity))
      )
      let spread = r * 2.6 * CGFloat(1 - (1 - p) * (1 - p))
      let rippleRect = to.insetBy(dx: -spread, dy: -spread * 0.75)
      context.stroke(
        Path(roundedRect: rippleRect, cornerRadius: bubbleCorner + spread * 0.6),
        with: .color(pearl.opacity(0.52 * fade * opacity)),
        lineWidth: max(0.5, r * 0.32 * CGFloat(1 - p))
      )
      let sink = r * 0.85 * CGFloat(1 - (landed / 0.12).clamped01)
      if sink > 0.05 {
        context.fill(
          Path(ellipseIn: CGRect(x: end.x - sink, y: end.y - sink, width: sink * 2, height: sink * 2)),
          with: .color(pearl.opacity(opacity))
        )
      }
    }
  }
}

/// The dark OpenCode website screenshot crossing from the laptop browser to
/// the phone: it lifts off the page along an arc with subtle bank and depth,
/// carries a crisp rim catchlight so dark-on-dark stays unmistakable in flight,
/// and cools seamlessly over the resting tile with zero opacity dip.
private struct WelcomeScreenshotCarrier: View {
  let flight: WelcomeFrame.Flight
  let from: CGRect
  let to: CGRect
  let lift: CGFloat
  let apexScale: CGFloat
  let fromRadius: CGFloat
  let toRadius: CGFloat

  var body: some View {
    let tau = flight.tau, travel = flight.travel
    let s = WelcomeCarriers.along(tau, travel: travel)
    let landed = max(0, tau - travel)
    let handoff = 1 - (landed / 0.16).clamped01
    card(s, rimFade: handoff)
      .opacity(flight.opacity * handoff)
  }

  private func card(_ s: Double, rimFade: Double) -> some View {
    let t = CGFloat(s)
    let depth = CGFloat(sin(.pi * s))
    let width = from.width + (to.width - from.width) * t
    let height = from.height + (to.height - from.height) * t
    let center = WelcomeCarriers.arc(
      s,
      from: CGPoint(x: from.midX, y: from.midY),
      to: CGPoint(x: to.midX, y: to.midY),
      lift: lift
    )
    let radius = fromRadius + (toRadius - fromRadius) * t
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    return Image(uiImage: WelcomeScreenshot.image)
      .resizable()
      .frame(width: width, height: height)
      .clipShape(shape)
      .overlay {
        shape.strokeBorder(
          LinearGradient(
            colors: [
              .white.opacity((0.28 + 0.36 * Double(depth)) * rimFade),
              .white.opacity((0.12 + 0.18 * Double(depth)) * rimFade),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing
          ),
          lineWidth: 0.75
        )
      }
      .shadow(color: .black.opacity((0.35 + 0.25 * Double(depth)) * rimFade), radius: 3 + 4 * depth, y: 2 + 2 * depth)
      .shadow(color: .black.opacity((0.28 + 0.38 * Double(depth)) * rimFade), radius: 8 + 16 * depth, y: 4 + 12 * depth)
      .rotationEffect(.degrees(-1.6 * Double(depth)))
      .scaleEffect(1 + apexScale * depth)
      .position(center)
  }
}
