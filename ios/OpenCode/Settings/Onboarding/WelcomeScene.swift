import SwiftUI

/// Where the laptop and phone sit: the phone stands in front of the lid's
/// right edge, a little taller than the laptop and centred on it, so neither
/// leaves a dead band beside the other. Everything scales with the width it's
/// given, capped by `maxHeight`.
nonisolated struct WelcomeSceneLayout: Equatable, Sendable {
  /// The phone's height over the laptop's.
  static let phoneRatio: CGFloat = 1.45
  /// How much of the phone's width stands over the laptop.
  static let overlap: CGFloat = 0.8

  var size: CGSize
  var lid: CGRect
  var laptopScreen: CGRect
  var base: CGRect
  var phone: CGRect
  var phoneScreen: CGRect

  init(width: CGFloat, maxHeight: CGFloat) {
    // Laid out for a lid 1 pt wide, then scaled.
    let lidBezel: CGFloat = 0.016
    let screen = CGSize(width: 1 - 2 * lidBezel, height: (1 - 2 * lidBezel) * WelcomeDesktop.size.height / WelcomeDesktop.size.width)
    let lidHeight = screen.height + 2 * lidBezel
    let baseOverhang: CGFloat = 0.043, baseHeight: CGFloat = 0.024
    let laptopWidth = 1 + 2 * baseOverhang
    let laptopHeight = lidHeight + baseHeight
    let phoneHeight = laptopHeight * Self.phoneRatio
    let phoneBezelRatio: CGFloat = 0.026
    let phoneAspect = WelcomePhone.size.height / WelcomePhone.size.width
    let phoneWidth = phoneHeight / ((1 - 2 * phoneBezelRatio) * phoneAspect + 2 * phoneBezelRatio)
    let unit = CGSize(width: laptopWidth + phoneWidth * (1 - Self.overlap), height: phoneHeight)
    let scale = max(0, min(width / unit.width, maxHeight / unit.height))

    size = CGSize(width: unit.width * scale, height: unit.height * scale)
    let laptopTop = (phoneHeight - laptopHeight) / 2 * scale
    lid = CGRect(x: baseOverhang * scale, y: laptopTop, width: scale, height: lidHeight * scale)
    laptopScreen = CGRect(origin: .zero, size: screen).applying(.init(scaleX: scale, y: scale))
      .offsetBy(dx: lid.minX + lidBezel * scale, dy: lid.minY + lidBezel * scale)
    base = CGRect(x: 0, y: lid.maxY - 0.5, width: laptopWidth * scale, height: baseHeight * scale)
    phone = CGRect(x: size.width - phoneWidth * scale, y: 0, width: phoneWidth * scale, height: phoneHeight * scale)
    let phoneBezel = phoneWidth * phoneBezelRatio * scale
    phoneScreen = phone.insetBy(dx: phoneBezel, dy: phoneBezel)
  }

  var laptopScale: CGFloat { laptopScreen.width / WelcomeDesktop.size.width }
  var phoneScale: CGFloat { phoneScreen.width / WelcomePhone.size.width }

  /// A point in the desktop's logical space, in the scene.
  func desktop(_ point: CGPoint) -> CGPoint {
    CGPoint(x: laptopScreen.minX + point.x * laptopScale, y: laptopScreen.minY + point.y * laptopScale)
  }
}

/// The welcome's illustration: the laptop running OpenCode and the phone
/// steering it, telling `WelcomeStory` on a loop. One `TimelineView` draws
/// it, paused under Reduce Motion, on the pairing step and whenever the app
/// isn't active; every frame is computed from the time, not accumulated.
struct WelcomeScene: View {
  let layout: WelcomeSceneLayout
  let pairing: Bool
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var appeared = AnimationTimeScale.referenceTime()
  @State private var voice = WelcomeVoice()
  @State private var idleRevision = 0
  /// When the story's time 0 is, pushed back to replay from the start.
  @State private var storyStart = AnimationTimeScale.referenceTime() + WelcomeTunables.lead.value

  var body: some View {
    let paused = reducedMotion || pairing || scenePhase != .active
    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: paused)) { context in
      content(at: context.date)
    }
    .id(idleRevision)
    .frame(width: layout.size.width, height: layout.size.height)
    .animation(WelcomeTunables.step.animation, value: pairing)
    .onChange(of: paused) { _, _ in
      idleRevision &+= 1
    }
    .onChange(of: pairing) { _, isPairing in
      // Back from pairing replays the story from its empty start.
      if !isPairing { storyStart = AnimationTimeScale.referenceTime() + 0.35 }
    }
    .accessibilityElement()
    .accessibilityLabel(pairing
      ? "OpenCode’s pairing code on a laptop, and a phone’s camera scanning it"
      : "Someone dictates a task on a phone, OpenCode does it on a laptop and takes a screenshot, and the screenshot comes back to the phone")
    .accessibilityAddTraits(.isImage)
  }

  private func content(at date: Date) -> some View {
    let story = WelcomeStory.tuned
    let now = AnimationTimeScale.referenceTime(date)
    let wall = now - appeared
    let devices = WelcomeTunables.devices.spring
    let laptopIn = reducedMotion ? 1 : WelcomeStory.progress(wall - 0.36, devices)
    let phoneIn = reducedMotion ? 1 : WelcomeStory.progress(wall - 0.56, devices)
    let focusOn = reducedMotion ? 1 : WelcomeStory.progress(wall - 1.1, WelcomeTunables.focus.spring)
    let t = reducedMotion ? story.still : Self.storyTime(now - storyStart, loop: story.loop)
    let frame = story.frame(at: t, focusOn: focusOn, reduced: reducedMotion)
    return ZStack(alignment: .topLeading) {
      laptop(frame, wall: wall)
        .welcomeSettle(laptopIn, dy: 26, reduced: reducedMotion)
      phone(frame)
        .environment(\.dictationLevels, voice.levels)
        .welcomeSettle(phoneIn, dy: 54, reduced: reducedMotion)
    }
    .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    .overlayPreferenceValue(WelcomeTargets.self) { anchors in
      if !reducedMotion, !pairing {
        GeometryReader { proxy in
          WelcomeCarriers(frame: frame, targets: anchors.mapValues { proxy[$0] }, layout: layout)
        }
        .allowsHitTesting(false)
      }
    }
    // The dictation bar's scope listens to the story's voice, as it would the mic.
    .onChange(of: frame.voice) { _, level in voice.play(level) }
  }

  /// Story time for `elapsed` seconds since time 0: negative before the
  /// first loop, then wrapping.
  static func storyTime(_ elapsed: Double, loop: Double) -> Double {
    guard elapsed > 0, loop > 0 else { return elapsed }
    return elapsed.truncatingRemainder(dividingBy: loop)
  }

  // MARK: Devices

  private func laptop(_ frame: WelcomeFrame, wall: Double) -> some View {
    let lid = layout.lid, screen = layout.laptopScreen, base = layout.base
    let corner = lid.width * 0.035
    let lidShape = UnevenRoundedRectangle(
      topLeadingRadius: corner, bottomLeadingRadius: corner * 0.22,
      bottomTrailingRadius: corner * 0.22, topTrailingRadius: corner,
      style: .continuous
    )
    let screenShape = UnevenRoundedRectangle(
      topLeadingRadius: corner * 0.56, topTrailingRadius: corner * 0.56,
      style: .continuous
    )
    let baseShape = UnevenRoundedRectangle(
      topLeadingRadius: 1.2, bottomLeadingRadius: base.height * 0.92,
      bottomTrailingRadius: base.height * 0.92, topTrailingRadius: 1.2,
      style: .continuous
    )
    return ZStack(alignment: .topLeading) {
      lidShape
        .fill(
          LinearGradient(
            colors: [WelcomeInk.hex(0x141416), WelcomeInk.hex(0x060607)],
            startPoint: .top, endPoint: .bottom
          )
        )
        .overlay {
          lidShape.strokeBorder(
            LinearGradient(
              stops: [
                .init(color: .white.opacity(0.28), location: 0),
                .init(color: .white.opacity(0.11), location: 0.35),
                .init(color: .white.opacity(0.04), location: 1),
              ],
              startPoint: .top, endPoint: .bottom
            ),
            lineWidth: 0.9
          )
        }
        .shadow(color: .black.opacity(0.42), radius: 22, y: 14)
        .frame(width: lid.width, height: lid.height)
        .offset(x: lid.minX, y: lid.minY)
      WelcomeDesktop(frame: frame, wall: wall, pairing: pairing, reduced: reducedMotion)
        .scaleEffect(layout.laptopScale, anchor: .topLeading)
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .overlay(Color.black.opacity(frame.laptopDim).allowsHitTesting(false))
        .clipShape(screenShape)
        .overlay {
          screenShape.strokeBorder(.white.opacity(0.06), lineWidth: 0.5)
        }
        .overlay(alignment: .top) {
          ZStack {
            UnevenRoundedRectangle(bottomLeadingRadius: 2.5, bottomTrailingRadius: 2.5, style: .continuous)
              .fill(WelcomeInk.hex(0x050506))
            Circle()
              .fill(WelcomeInk.hex(0x182238))
              .frame(width: max(1.6, lid.width * 0.0065), height: max(1.6, lid.width * 0.0065))
          }
          .frame(width: lid.width * 0.1, height: max(2.2, lid.width * 0.016))
        }
        .offset(x: screen.minX, y: screen.minY)
      baseShape
        .fill(
          LinearGradient(
            stops: [
              .init(color: WelcomeInk.hex(0x4F4F55), location: 0),
              .init(color: WelcomeInk.hex(0x2E2E33), location: 0.5),
              .init(color: WelcomeInk.hex(0x151518), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
          )
        )
        .overlay {
          // Cylindrical falloff at the curved aluminum ends.
          LinearGradient(
            stops: [
              .init(color: .black.opacity(0.36), location: 0),
              .init(color: .clear, location: 0.07),
              .init(color: .clear, location: 0.93),
              .init(color: .black.opacity(0.36), location: 1),
            ],
            startPoint: .leading, endPoint: .trailing
          )
          .clipShape(baseShape)
        }
        .overlay(alignment: .top) {
          // Hinge seam + machined top lip highlight.
          VStack(spacing: 0) {
            Rectangle()
              .fill(
                LinearGradient(
                  colors: [.clear, .white.opacity(0.34), .white.opacity(0.34), .clear],
                  startPoint: .leading, endPoint: .trailing
                )
              )
              .frame(height: 0.65)
            Spacer(minLength: 0)
          }
          .clipShape(baseShape)
        }
        .overlay(alignment: .top) {
          UnevenRoundedRectangle(bottomLeadingRadius: 3, bottomTrailingRadius: 3, style: .continuous)
            .fill(WelcomeInk.hex(0x1F1F23))
            .overlay(alignment: .bottom) {
              Capsule()
                .fill(.white.opacity(0.16))
                .frame(height: 0.5)
                .padding(.horizontal, 2)
            }
            .frame(width: base.width * 0.145, height: base.height * 0.42)
        }
        .shadow(color: .black.opacity(0.55), radius: 3, y: 2)
        .shadow(color: .black.opacity(0.4), radius: 14, y: 8)
        .frame(width: base.width, height: base.height)
        .offset(x: base.minX, y: base.minY)
    }
    .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
  }

  private func phone(_ frame: WelcomeFrame) -> some View {
    let phone = layout.phone, screen = layout.phoneScreen
    let corner = phone.width * 0.174
    let outerShape = RoundedRectangle(cornerRadius: corner, style: .continuous)
    let screenRadius = max(0, corner - (screen.minX - phone.minX))
    let innerShape = RoundedRectangle(cornerRadius: screenRadius, style: .continuous)
    return ZStack(alignment: .topLeading) {
      outerShape
        .fill(
          LinearGradient(
            stops: [
              .init(color: WelcomeInk.hex(0x525257), location: 0),
              .init(color: WelcomeInk.hex(0x252529), location: 0.38),
              .init(color: WelcomeInk.hex(0x3B3B40), location: 0.78),
              .init(color: WelcomeInk.hex(0x1E1E22), location: 1),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing
          )
        )
        .overlay {
          outerShape.strokeBorder(
            LinearGradient(
              colors: [.white.opacity(0.32), .white.opacity(0.12), .white.opacity(0.2)],
              startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            lineWidth: 0.85
          )
        }
        .shadow(color: .black.opacity(0.55), radius: 5, x: -3, y: 4)
        .shadow(color: .black.opacity(0.52), radius: 22, x: -6, y: 18)
        .frame(width: phone.width, height: phone.height)
        .offset(x: phone.minX, y: phone.minY)
      WelcomePhone(frame: frame, pairing: pairing, reduced: reducedMotion)
        .scaleEffect(layout.phoneScale, anchor: .topLeading)
        .frame(width: screen.width, height: screen.height, alignment: .topLeading)
        .overlay(Color.black.opacity(frame.phoneDim).allowsHitTesting(false))
        .clipShape(innerShape)
        .overlay {
          innerShape.strokeBorder(.white.opacity(0.06), lineWidth: 0.5)
        }
        .offset(x: screen.minX, y: screen.minY)
    }
    .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
  }
}

/// The story's voice in its own dictation meter, as the mic would feed the
/// app's: the phone's dictation bar follows it through `\.dictationLevels`,
/// so the welcome never touches the live meter.
@MainActor
final class WelcomeVoice {
  let levels = DictationLevels()

  func play(_ level: Double) {
    levels.set(Float(level))
  }
}

private extension View {
  /// A device settling in: it rises on a spring and fades in early.
  func welcomeSettle(_ p: Double, dy: CGFloat, reduced: Bool) -> some View {
    opacity((p * 1.8).clamped01)
      .scaleEffect(reduced ? 1 : 0.965 + 0.035 * p, anchor: .bottom)
      .offset(y: reduced ? 0 : dy * (1 - p))
  }
}
