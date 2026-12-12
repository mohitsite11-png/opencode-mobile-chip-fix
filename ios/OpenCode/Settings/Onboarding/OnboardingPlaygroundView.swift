import ComposableArchitecture
import SwiftUI

/// The Onboarding Playground: the onboarding's pages over the dot field,
/// with a hideable control bar for the variant, every phase, the simulated
/// server's latency and failures, and Replay.
struct OnboardingPlaygroundView: View {
  @Bindable var store: StoreOf<OnboardingPlaygroundFeature>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The shared centre slot (the camera aperture) in screen points.
  @State private var aperture = CGRect(x: 0, y: 0, width: 240, height: 240)
  /// Under the first session's header, where Quiet Relay's band lands.
  @State private var headerLine: CGFloat = 0
  /// The page the heartbeat wipe is carrying away.
  @State private var wipedPage: Phase = .connected

  typealias Phase = OnboardingPlaygroundFeature.Phase

  var body: some View {
    ZStack {
      Color(.systemBackground).ignoresSafeArea()
      SignalFieldView(scene: scene)
      OnboardingPages(store: store, wipedPage: wipedPage)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if store.controlsHidden {
            // Tucked away: one small button brings the controls back.
            Button("Show Controls", systemImage: "chevron.up") {
              store.send(.controlsHiddenChanged(false), animation: OnboardingMotion.layout(reduceMotion))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("onboarding-show-controls")
            .transition(.opacity)
          } else {
            OnboardingPlaygroundControls(store: store)
              .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
          }
        }
        .onPreferenceChange(OnboardingApertureKey.self) { if let frame = $0 { aperture = frame } }
        .onPreferenceChange(OnboardingHeaderKey.self) { if let line = $0 { headerLine = line } }
    }
    .onChange(of: store.phase) { old, new in
      if new == .session, old != .session { wipedPage = old }
    }
    .task { store.send(.task) }
    .onAppear { OnboardingTunables.register() }
    .tuningContext(.onboardingPlayground)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("onboarding-playground")
    .statusBarHidden(false)
  }

  private var scene: SignalFieldScene {
    SignalFieldScene(
      phase: store.phase,
      variant: store.variant,
      heartbeats: store.heartbeats,
      aperture: aperture,
      traceY: store.phase == .session && store.variant == .quietRelay ? headerLine : aperture.midY
    )
  }
}

/// The springs the pages share, live from the tune page.
enum OnboardingMotion {
  static func layout(_ reduceMotion: Bool) -> Animation {
    reduceMotion ? fade : OnboardingTunables.layout.animation
  }

  /// Reduce Motion: no travel, a short cross-fade.
  static let fade = Animation.spring(duration: 0.18, bounce: 0)

  /// Entrances stagger; exits run shorter and together.
  static func entrance(_ isActive: Bool, index: Int, reduceMotion: Bool) -> Animation {
    guard !reduceMotion else { return fade }
    let spring = OnboardingTunables.layout
    let duration = spring.duration.value, bounce = spring.bounce.value
    return isActive
      ? .spring(duration: duration, bounce: bounce).delay(Double(index) * OnboardingTunables.stagger.value)
      : .spring(duration: duration * 0.8, bounce: 0)
  }
}

private struct OnboardingApertureKey: PreferenceKey {
  static let defaultValue: CGRect? = nil
  static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

private struct OnboardingHeaderKey: PreferenceKey {
  static let defaultValue: CGFloat? = nil
  static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

/// One piece of a page entering or leaving: opacity, a little blur and rise,
/// staggered by `index`. Under Reduce Motion, opacity alone.
private struct Entrance: ViewModifier {
  let isActive: Bool
  let index: Int
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    let travel = reduceMotion ? 0 : 1.0
    content
      .opacity(isActive ? 1 : 0) // tap-target: ok a page piece's entrance; inactive pages leave the tree once it ends
      .blur(radius: isActive ? 0 : OnboardingTunables.pageBlur.value * travel)
      .offset(y: isActive ? 0 : OnboardingTunables.pageRise.value * travel)
      .scaleEffect(isActive ? 1 : 1 - 0.015 * travel)
      .animation(OnboardingMotion.entrance(isActive, index: index, reduceMotion: reduceMotion), value: isActive)
  }
}

private extension View {
  func entrance(_ isActive: Bool, _ index: Int) -> some View {
    modifier(Entrance(isActive: isActive, index: index))
  }
}

/// Every page stays mounted, so each leaves on its own spring while the next
/// arrives and a reversal mid-flight retargets from where it is.
private struct OnboardingPages: View {
  let store: StoreOf<OnboardingPlaygroundFeature>
  let wipedPage: OnboardingPlaygroundFeature.Phase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  typealias Phase = OnboardingPlaygroundFeature.Phase

  var body: some View {
    let phase = store.phase
    let wipes = store.variant.wipes && !reduceMotion
    let wipe: CGFloat = phase == .session && wipes ? 1 : 0
    ZStack {
      ApertureLayer(store: store)
      Group {
        welcome(isShown(.welcome, wipes))
        story(isShown(.story, wipes))
        camera(isShown(.camera, wipes))
        waiting(isShown(.waiting, wipes))
        connected(isShown(.connected, wipes))
        failed(isShown(.failed, wipes))
      }
      .wipeMask(wipe, revealing: false, active: wipes)
      FirstSessionPage(store: store, isActive: phase == .session, wipes: wipes)
        .wipeMask(wipe, revealing: true, active: wipes)
    }
    .animation(OnboardingTunables.landing(store.variant).animation, value: wipe)
  }

  /// The active page, or the page the heartbeat wipe is carrying off until the front passes.
  private func isShown(_ page: Phase, _ wipes: Bool) -> Bool {
    store.phase == page || (store.phase == .session && wipes && wipedPage == page)
  }

  private func welcome(_ on: Bool) -> some View {
    OnboardingPageLayout(isActive: on, id: "welcome") {
      Text("opencode")
        .font(.custom("BerkeleyMonoVariable-Regular", size: 44, relativeTo: .largeTitle).weight(.bold))
        .accessibilityLabel("OpenCode")
        .entrance(on, 0)
    } centre: {
      Color.clear.frame(height: 120)
    } below: {
      VStack(spacing: 10) {
        Text("Your agents.\nWithin reach.")
          .font(.largeTitle.bold())
          .entrance(on, 1)
        Text("Pick up a session. Talk through an idea. Keep things moving from your phone.")
          .font(.body)
          .foregroundStyle(.secondary)
          .entrance(on, 2)
      }
    } footer: {
      PrimaryButton(title: "Get Started", id: "onboarding-get-started") { store.send(.getStartedTapped) }
        .entrance(on, 3)
      Text("Your code stays on your computer")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(minHeight: 44)
        .entrance(on, 4)
    }
  }

  private func story(_ on: Bool) -> some View {
    OnboardingPageLayout(isActive: on, id: "story", title: "OpenCode on iPhone", onBack: { store.send(.backTapped) }) {
      Text("Take the work\nwith you.")
        .font(.largeTitle.bold())
        .entrance(on, 0)
    } centre: {
      Color.clear.frame(height: 120)
    } below: {
      VStack(alignment: .leading, spacing: 14) {
        StoryLine(symbol: "arrow.trianglehead.2.clockwise", text: "Continue a session from anywhere").entrance(on, 1)
        StoryLine(symbol: "waveform", text: "Talk with your agent on a voice call").entrance(on, 2)
        StoryLine(symbol: "bell.badge", text: "Come back when it needs your input").entrance(on, 3)
      }
    } footer: {
      PrimaryButton(title: "Connect Your Server", id: "onboarding-connect") { store.send(.connectTapped) }
        .entrance(on, 4)
      SecondaryButton(title: "Back") { store.send(.backTapped) }
        .entrance(on, 5)
    }
  }

  private func camera(_ on: Bool) -> some View {
    OnboardingPageLayout(isActive: on, id: "camera", title: "Connect Your Server", onBack: { store.send(.backTapped) }) {
      VStack(spacing: 8) {
        Text("Find your signal.")
          .font(.largeTitle.bold())
          .entrance(on, 0)
        Text("Run this on your computer:")
          .foregroundStyle(.secondary)
          .entrance(on, 1)
        Text("opencode pair --remote")
          .font(.custom("BerkeleyMonoVariable-Regular", size: 15, relativeTo: .callout))
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8))
          .entrance(on, 2)
      }
    } centre: {
      Color.clear.frame(height: ApertureLayer.side)
    } below: {
      Text("Point your camera at the pairing code")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .entrance(on, 3)
    } footer: {
      SecondaryButton(title: "Use Sample Code", id: "onboarding-sample-code") { store.send(.sampleCodeTapped) }
        .entrance(on, 4)
    }
  }

  private func waiting(_ on: Bool) -> some View {
    OnboardingPageLayout(isActive: on, id: "waiting", title: "Pairing", onBack: { store.send(.backTapped) }) {
      VStack(spacing: 8) {
        Text("Code found.")
          .font(.largeTitle.bold())
          .entrance(on, 0)
        Text("Waiting for your server to answer…")
          .foregroundStyle(.secondary)
          .entrance(on, 1)
      }
    } centre: {
      Color.clear.frame(height: ApertureLayer.side)
    } below: {
      Text("The signal stays quiet until it replies")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .entrance(on, 2)
    } footer: {
      SecondaryButton(title: "Cancel", id: "onboarding-cancel") { store.send(.cancelTapped) }
        .entrance(on, 3)
    }
  }

  private func connected(_ on: Bool) -> some View {
    OnboardingPageLayout(isActive: on, id: "connected", title: "Connected", onBack: { store.send(.backTapped) }) {
      VStack(spacing: 10) {
        Image(systemName: "checkmark")
          .font(.title.weight(.semibold))
          .frame(width: 56, height: 56)
          .background(Color(.tertiarySystemFill), in: .circle)
          .accessibilityHidden(true)
          .entrance(on, 0)
        Text("You’re connected.")
          .font(.largeTitle.bold())
          .entrance(on, 1)
        Text("My Mac is ready.")
          .foregroundStyle(.secondary)
          .entrance(on, 2)
      }
    } centre: {
      Color.clear.frame(height: 120)
    } below: {
      Text("Your next session starts here")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .entrance(on, 3)
    } footer: {
      PrimaryButton(title: "Start a Session", id: "onboarding-start-session") { store.send(.startSessionTapped) }
        .entrance(on, 4)
      SecondaryButton(title: "Pair Again") { store.send(.scanAgainTapped) }
        .entrance(on, 5)
    }
  }

  private func failed(_ on: Bool) -> some View {
    let wrongCode = store.failedWith == .wrongCode
    return OnboardingPageLayout(isActive: on, id: "failed", title: "Pairing", onBack: { store.send(.backTapped) }) {
      VStack(spacing: 10) {
        Text(wrongCode ? "Couldn’t read that\npairing code" : "Couldn’t connect\nto your server")
          .font(.largeTitle.bold())
          .contentTransition(.opacity)
          .entrance(on, 0)
        Text(wrongCode
             ? "Run opencode pair --remote again, then scan the new code."
             : "Check that OpenCode is running on your computer, then try again.")
          .foregroundStyle(.secondary)
          .contentTransition(.opacity)
          .entrance(on, 1)
      }
    } centre: {
      Color.clear.frame(height: 120)
    } below: {
      EmptyView()
    } footer: {
      PrimaryButton(title: "Try Again", id: "onboarding-try-again") { store.send(.tryAgainTapped) }
        .entrance(on, 2)
      SecondaryButton(title: "Scan Again") { store.send(.scanAgainTapped) }
        .entrance(on, 3)
    }
  }
}

/// A page's frame: a header, a block above the shared centre, the centre
/// (the aperture or the trace), a block below it, and a fixed footer. The
/// centre lands at the same height on every page, so the trace and the
/// aperture stay put while the words around them change.
private struct OnboardingPageLayout<Top: View, Centre: View, Below: View, Footer: View>: View {
  let isActive: Bool
  let id: String
  var title: String?
  var onBack: (() -> Void)?
  @ViewBuilder var top: Top
  @ViewBuilder var centre: Centre
  @ViewBuilder var below: Below
  @ViewBuilder var footer: Footer

  var body: some View {
    OnboardingSkeleton {
      HStack {
        if let onBack {
          Button("Back", systemImage: "chevron.backward", action: onBack)
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityIdentifier("onboarding-back-\(id)")
        }
        Spacer()
      }
      .overlay {
        if let title {
          Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        }
      }
      .entrance(isActive, 0)
    } top: {
      top.multilineTextAlignment(.center)
    } centre: {
      centre
    } below: {
      below.multilineTextAlignment(.center)
    } footer: {
      footer
    }
    .allowsHitTesting(isActive)
    .accessibilityElement(children: .contain)
    .accessibilityHidden(!isActive)
    .accessibilityIdentifier(isActive ? "onboarding-page-\(id)" : "")
  }
}

/// The layout every page and the aperture share.
private struct OnboardingSkeleton<Header: View, Top: View, Centre: View, Below: View, Footer: View>: View {
  @ViewBuilder var header: Header
  @ViewBuilder var top: Top
  @ViewBuilder var centre: Centre
  @ViewBuilder var below: Below
  @ViewBuilder var footer: Footer

  static var footerHeight: CGFloat { 128 }

  var body: some View {
    VStack(spacing: 0) {
      header.frame(height: 52)
      top
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      centre
      below
        .padding(.top, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      VStack(spacing: 12) { footer }
        .frame(maxWidth: .infinity, minHeight: Self.footerHeight, alignment: .bottom)
    }
    .padding(.horizontal, 24)
    .padding(.bottom, 8)
    .frame(maxWidth: 520)
    .frame(maxWidth: .infinity)
  }
}

/// The camera aperture: one view for the camera and waiting pages, so it
/// stays put when the code is found. A plain opening, not glass.
private struct ApertureLayer: View {
  let store: StoreOf<OnboardingPlaygroundFeature>
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let side: CGFloat = 240

  var body: some View {
    let phase = store.phase
    let shown = phase == .camera || phase == .waiting
    OnboardingSkeleton {
      Color.clear
    } top: {
      Color.clear
    } centre: {
      ZStack {
        Color.black
        if store.cameraFeed == .live {
          OnboardingCameraPreview(isRunning: phase == .camera) { store.send(.codeScanned($0)) }
            .hidesFromScreenshots()
        } else {
          SimulatedCameraFeed(isRunning: phase == .camera && !reduceMotion)
        }
        // Code found: the feed dims under the mark while the server answers.
        Color.black.opacity(phase == .waiting ? 0.55 : 0)
        Image(systemName: "checkmark")
          .font(.largeTitle.weight(.semibold))
          .foregroundStyle(.white)
          .opacity(phase == .waiting ? 1 : 0)
          .scaleEffect(phase == .waiting || reduceMotion ? 1 : 0.9)
          .blur(radius: phase == .waiting || reduceMotion ? 0 : 3)
          .accessibilityHidden(true)
      }
      .frame(width: Self.side, height: Self.side)
      .clipShape(.rect(cornerRadius: 32, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 32, style: .continuous)
          .strokeBorder(.white.opacity(0.18), lineWidth: 1)
      }
      .opacity(shown ? 1 : 0) // tap-target: ok the camera feed's frame, decoration with no controls
      .blur(radius: shown || reduceMotion ? 0 : 4)
      .scaleEffect(shown || reduceMotion ? 1 : 0.96)
      .animation(OnboardingMotion.layout(reduceMotion), value: phase)
      .background {
        GeometryReader { proxy in
          Color.clear.preference(key: OnboardingApertureKey.self, value: proxy.frame(in: .global))
        }
      }
      .accessibilityElement()
      .accessibilityLabel(store.cameraFeed == .live ? "Camera" : "Simulated camera")
      .accessibilityHidden(!shown)
    } below: {
      Color.clear
    } footer: {
      Color.clear
    }
    .allowsHitTesting(false)
  }
}

/// The first session the pairing opens: a new draft on the paired Mac.
private struct FirstSessionPage: View {
  let store: StoreOf<OnboardingPlaygroundFeature>
  let isActive: Bool
  /// Revealed by the heartbeat wipe rather than faded in.
  let wipes: Bool

  var body: some View {
    let on = isActive || wipes
    VStack(spacing: 0) {
      HStack {
        Button("Open Sessions", systemImage: "line.3.horizontal") { store.send(.backTapped) }
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .controlSize(.large)
        Spacer()
        Button("Session Actions", systemImage: "ellipsis") {}
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .controlSize(.large)
      }
      .overlay {
        VStack(spacing: 0) {
          Text("New Session").font(.headline)
          Text("My Mac").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
      }
      .frame(height: 52)
      .background {
        GeometryReader { proxy in
          Color.clear.preference(key: OnboardingHeaderKey.self, value: proxy.frame(in: .global).maxY + 10)
        }
      }
      .entrance(on, 0)
      Spacer()
      Text("What are we building?")
        .font(.title2.weight(.semibold))
        .entrance(on, 1)
      Spacer()
      HStack {
        Text("Ask anything…").foregroundStyle(.secondary)
        Spacer()
        Image(systemName: "arrow.up")
          .font(.body.weight(.semibold))
          .foregroundStyle(Color(.systemBackground))
          .frame(width: 36, height: 36)
          .background(Color(.tertiaryLabel), in: .circle)
          .accessibilityHidden(true)
      }
      .padding(.leading, 18)
      .padding(.trailing, 8)
      .frame(minHeight: 52)
      .openCodeGlass(in: .rect(cornerRadius: 26))
      .accessibilityElement(children: .combine)
      .accessibilityLabel("Message")
      .entrance(on, 2)
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 8)
    .allowsHitTesting(isActive)
    .accessibilityElement(children: .contain)
    .accessibilityHidden(!isActive)
    .accessibilityIdentifier(isActive ? "onboarding-page-session" : "")
  }
}

private struct StoryLine: View {
  let symbol: String
  let text: String

  var body: some View {
    Label {
      Text(text)
    } icon: {
      Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 28)
    }
    .font(.body)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct PrimaryButton: View {
  let title: String
  var id: String?
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.headline)
        .foregroundStyle(Color(.systemBackground))
        .frame(maxWidth: .infinity)
    }
    .openCodePrimaryButton()
    .tint(Color(.label))
    .accessibilityIdentifier(id ?? title)
  }
}

private struct SecondaryButton: View {
  let title: String
  var id: String?
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title).font(.headline).frame(maxWidth: .infinity)
    }
    .openCodeSecondaryButton()
    .accessibilityIdentifier(id ?? title)
  }
}

private extension View {
  /// The heartbeat wipe's mask, its edge where the field's front is
  /// (`signalFieldFragment`'s `frontX`): the first session shows behind the
  /// front, the page before it ahead of it, feathered across the edge.
  func wipeMask(_ progress: CGFloat, revealing: Bool, active: Bool) -> some View {
    // Without the wipe the mask covers everything, so nothing changes identity.
    let progress = active ? progress : (revealing ? 1 : 0)
    return mask {
      GeometryReader { proxy in
        let width = proxy.size.width
        let feather = width * 0.08
        let height = proxy.size.height
        let edge = (-0.1 + progress * 1.2) * width
        HStack(spacing: 0) {
          if revealing {
            Rectangle().frame(width: width * 2, height: height)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: feather * 2, height: height)
          } else {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: feather * 2, height: height)
            Rectangle().frame(width: width * 2, height: height)
          }
        }
        .fixedSize()
        .offset(x: revealing ? edge - feather - width * 2 : edge - feather)
        .frame(width: width, height: proxy.size.height, alignment: .leading)
      }
      .ignoresSafeArea()
    }
  }
}
