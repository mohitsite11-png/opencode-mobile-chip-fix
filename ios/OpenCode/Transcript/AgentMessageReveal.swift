import SwiftUI

/// A message an agent sent (Voice, the delegator, another session, a parent
/// spawning a subagent) arriving bright and settling (`prototypes/ios-kit/phosphor-reveal`,
/// K4 Inner glow): the bubble fades in while a luminous edge inside it and a
/// slight lift of its fill rise in 70 ms, then decay like phosphor, fast and
/// then a slower tail, to exactly the plain bubble. Under Reduce Motion it
/// only fades in. Messages typed or dictated on this phone never reveal.
nonisolated enum AgentMessageReveal {
  struct Frame: Equatable {
    /// The light envelope, 0...1.
    var light: Double = 0
    /// The bubble's fill, its labels, and the Voice badge.
    var body: Double = 1
    var text: Double = 1

    static let rest = Frame()
  }

  static var rise: TimeInterval { TranscriptTunables.agentGlowRise.value }
  static let halfLife: TimeInterval = 0.18
  static let slowHalfLife: TimeInterval = 0.32
  static let slowShare = 0.22
  static let innerGlow = 0.7
  static let fillLift = 0.08
  static let fadeIn: TimeInterval = 0.14
  static let textStart: TimeInterval = 0.06
  static let textDuration: TimeInterval = 0.2
  /// About 1.39 s: the light below 2% of its peak, then a final ease to zero.
  static var duration: TimeInterval { TranscriptTunables.agentGlowDuration.value }

  /// 0 → 1 at `rise`, then the two-half-life decay.
  static func envelope(_ t: TimeInterval) -> Double {
    let rise = Self.rise
    if t <= 0 { return 0 }
    if t < rise { return cubic(t / max(0.001, rise)) }
    let x = t - rise
    return (1 - slowShare) * pow(2, -x / halfLife) + slowShare * pow(2, -x / slowHalfLife)
  }

#if DEBUG
  /// `-lab-reveal-slowmo 20` plays it 20 times slower, to capture frames.
  static let timeScale = max(1, UserDefaults.standard.double(forKey: "lab-reveal-slowmo"))
#else
  static let timeScale = 1.0
#endif

  /// Under Reduce Motion the light stays off: the bubble only fades in.
  static func frame(at t: TimeInterval, reduceMotion: Bool = false) -> Frame {
    guard t < duration else { return .rest }
    let light = reduceMotion ? 0 : envelope(t) * (1 - smootherstep(duration - 0.22, duration, t))
    return Frame(light: light, body: cubic(t / fadeIn), text: cubic((t - textStart) / textDuration))
  }

  /// The colour the fill lifts toward and the inner edge's light: the voice
  /// scope's cool pearl, a cool light (not a grey shade) in light mode.
  static func rgb(dark: Bool) -> (lift: SIMD3<Double>, glow: SIMD3<Double>) {
    dark
      ? (SIMD3(0.30, 0.33, 0.39), SIMD3(0.72, 0.80, 0.98))
      : (SIMD3(0.90, 0.93, 1.0), SIMD3(0.748, 0.822, 1.0))
  }

  static func colors(dark: Bool) -> (lift: Color, glow: Color) {
    let pair = rgb(dark: dark)
    return (
      Color(.sRGB, red: pair.lift.x, green: pair.lift.y, blue: pair.lift.z),
      Color(.sRGB, red: pair.glow.x, green: pair.glow.y, blue: pair.glow.z)
    )
  }

  private static func cubic(_ x: Double) -> Double { 1 - pow(1 - min(1, max(0, x)), 3) }

  private static func smootherstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(1, max(0, (x - a) / (b - a)))
    return t * t * t * (t * (6 * t - 15) + 10)
  }
}

/// The light inside the bubble: its fill lifted, and an edge glowing inward
/// (the prototype's exp(-depth / 7 pt) falloff, evaluated in one pass by
/// `ShaderLibrary.agentMessageRevealGlow`).
struct AgentMessageRevealLight: View {
  var light: Double
  var corners = UserSurfaceCorners.round
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let shape = corners.shape(radius: TranscriptMetrics.bubbleCornerRadius)
    let colors = AgentMessageReveal.colors(dark: colorScheme == .dark)
    let full = Float(TranscriptMetrics.bubbleCornerRadius)
    let tight = Float(UserMessageRun.tightRadius)
    let radii = SIMD4<Float>(
      full,
      full,
      corners.top ? tight : full,
      corners.bottom ? tight : full
    )
    GeometryReader { proxy in
      if light > 1e-4 {
        Rectangle()
          .fill(.white)
          .colorEffect(
            ShaderLibrary.agentMessageRevealGlow(
              .float2(proxy.size),
              .float4(radii.x, radii.y, radii.z, radii.w),
              .color(colors.lift),
              .color(colors.glow),
              .float(AgentMessageReveal.fillLift * light),
              .float(AgentMessageReveal.innerGlow * light)
            )
          )
      }
    }
    .clipShape(shape)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// When each agent's message arrived, so its reveal plays once, on arrival. The
/// list owns it, like `TranscriptTextReveal`, and hands each row its arrival
/// as a value: a reused, reconfigured, or reloaded cell reads the same clock,
/// and a message it never saw arrive (opening a session, a page of history)
/// has no reveal.
@MainActor
final class TranscriptAgentMessageReveal {
  private var arrivals: [String: TimeInterval] = [:]

  /// Records `messageID` arriving now; false if it was already seen.
  func arrive(_ messageID: String, at time: TimeInterval) -> Bool {
    guard arrivals[messageID] == nil else { return false }
    arrivals[messageID] = time
    return true
  }

  func arrival(of messageID: String) -> TimeInterval? { arrivals[messageID] }

#if DEBUG
  /// The lab's Replay Reveal.
  func replay(_ messageID: String, at time: TimeInterval) { arrivals[messageID] = time }

  static let labReplayName = "ai.opencode.lab.agent-message-reveal"
  static let labReplayNotification = Notification.Name("OpenCodeLabAgentMessageRevealReplay")

  static func installLabBridge() {
    LabDarwinNotifications.forward([labReplayName]) { _ in labReplayNotification }
  }
#endif
}

/// Samples the reveal each frame while it runs, then rests: a finished or
/// absent reveal draws `.rest`, which is the plain bubble.
struct AgentMessageRevealClock<Content: View>: View {
  let arrival: TimeInterval?
  @ViewBuilder let content: (AgentMessageReveal.Frame) -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Re-evaluates the body once the reveal ends, to pause the timeline.
  @State private var settled = 0

  var body: some View {
    let _ = settled
    let scale = AgentMessageReveal.timeScale
    let ends = arrival.map { $0 + AgentMessageReveal.duration * scale }
    let active = ends.map { AnimationTimeScale.shared.referenceNow() < $0 } ?? false
    TimelineView(.animation(paused: !active)) { context in
      let now = AnimationTimeScale.shared.referenceNow(at: context.date.timeIntervalSinceReferenceDate)
      content(active ? AgentMessageReveal.frame(
        at: (now - (arrival ?? 0)) / scale, reduceMotion: reduceMotion
      ) : .rest)
    }
    .task(id: active ? ends : nil) {
      guard active, let ends, await TranscriptTextReveal.wait(until: ends) else { return }
      settled += 1
    }
  }
}
