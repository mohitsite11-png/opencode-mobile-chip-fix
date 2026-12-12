import ComposableArchitecture
import SwiftUI

/// The welcome's words, in one place so the headline is easy to swap.
enum WelcomeCopy {
  static let headline = "OpenCode\nanywhere."
  static let headlineSpoken = "OpenCode anywhere."
  static let subhead = "Start tasks, answer questions and review changes away from your desk."
  static let instruction = "On your computer, open OpenCode and go to Settings → Pairing."
  static let pairCommand = "opencode pair --remote"
  static let installCommand = "curl -fsSL https://opencode.ai/v2/install | bash"
}

/// The first-run welcome (Experimental › Welcome Preview): the mark, the
/// headline and the laptop-and-phone scene, then one pairing step. Values
/// from `AppFeature` come in as props: `progress` while a pairing runs,
/// `problem` when it failed.
struct WelcomeView: View {
  @Bindable var store: StoreOf<WelcomeFeature>
  var progress: String?
  var problem: String?
  var diagnosis: ConnectionDiagnosis? = nil
  var isDiagnosing = false
  var onLoadInstantDiagnosis: (() -> Void)? = nil
  var onFixAction: ((ConnectionDiagnosis.Action) -> Void)? = nil
  @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @State private var appeared = false

  private var reducedMotion: Bool {
    #if DEBUG
    if ProcessInfo.processInfo.environment["OPENCODE_LAB_FRESH_INSTALL"] == "1",
       UserDefaults.standard.bool(forKey: "lab-reduce-motion") {
      return true
    }
    #endif
    return accessibilityReduceMotion
  }

  private var pairing: Bool { store.step == .pair }

  var body: some View {
    // The actions sit below the scroll view, not in its inset, so the
    // content centres in the space it can actually be seen in.
    VStack(spacing: 0) {
      GeometryReader { proxy in
        ScrollView {
          VStack(spacing: 0) {
            header
            Spacer(minLength: 12)
            VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 20 : 28) {
              mark
              copy
              WelcomeScene(layout: sceneLayout(proxy.size), pairing: pairing)
                .environment(\._accessibilityReduceMotion, reducedMotion)
            }
            Spacer(minLength: 16)
          }
          .frame(maxWidth: 520)
          .frame(maxWidth: .infinity, minHeight: proxy.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
      }
      actions
    }
    .background(Color(.systemBackground).ignoresSafeArea())
    .animation(WelcomeTunables.step.animation, value: store.step)
    .sheet(isPresented: $store.isShowingOtherWays, onDismiss: { store.send(.otherWaysDismissed) }) {
      WelcomeOtherWays(store: store)
    }
    .onAppear {
      WelcomeTunables.register()
      withAnimation(reducedMotion ? nil : WelcomeTunables.intro.animation) { appeared = true }
    }
    .tuningContext(.welcome)
    .screenName("Welcome")
  }

  /// Wide enough to fill the phone's width; on short screens and at large
  /// text it gives up height before the words do.
  private func sceneLayout(_ size: CGSize) -> WelcomeSceneLayout {
    let width = min(size.width, 520) - 24
    let share: CGFloat = dynamicTypeSize.isAccessibilitySize ? 0.32 : 0.46
    return WelcomeSceneLayout(width: width, maxHeight: max(120, size.height * share))
  }

  // MARK: Top

  private var header: some View {
    HStack {
      Button("Back", systemImage: "chevron.backward") { store.send(.backTapped) }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .opacity(pairing ? 1 : 0)
        .allowsHitTesting(pairing)
        .accessibilityHidden(!pairing)
      Spacer()
      if store.isPreview {
        Button("Close", systemImage: "xmark") { store.send(.closeTapped) }
          .labelStyle(.iconOnly)
          .buttonStyle(.glass)
          .buttonBorderShape(.circle)
          .controlSize(.large)
          .accessibilityIdentifier("welcome-close")
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 52)
  }

  private var mark: some View {
    Image("OpenCodeAppMark")
      .resizable()
      .scaledToFit()
      .frame(width: 48, height: 48)
      .welcomeEntrance(appeared, reduced: reducedMotion, scale: 0.88)
      .accessibilityHidden(true)
  }

  /// The headline and subhead, or the pairing step's one line, in one place:
  /// the new words arrive as the old ones leave.
  private var copy: some View {
    ZStack {
      VStack(spacing: 10) {
        Text(WelcomeCopy.headline)
          .font(.largeTitle.bold())
          .accessibilityLabel(WelcomeCopy.headlineSpoken)
          .accessibilityAddTraits(.isHeader)
        Text(WelcomeCopy.subhead)
          .font(.body)
          .foregroundStyle(.secondary)
          .frame(maxWidth: 340)
      }
      .welcomeSwap(shown: !pairing, reduced: reducedMotion)
      VStack(spacing: 10) {
        Text(WelcomeCopy.instruction)
          .font(.title2.weight(.semibold))
          .accessibilityAddTraits(.isHeader)
        if let diagnosis {
          VStack(spacing: 6) {
            Text(diagnosis.headline)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.orange)
            Text(diagnosis.explanation)
              .font(.footnote)
              .foregroundStyle(.secondary)
            if diagnosis.primaryAction == .openIOSSettings || diagnosis.primaryAction == .runActiveTest,
               let onFixAction {
              Button(diagnosis.primaryAction == .openIOSSettings ? "Open iOS Settings" : (isDiagnosing ? "Testing…" : "Run Connection Test")) {
                onFixAction(diagnosis.primaryAction)
              }
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.primary)
              .openCodeSecondaryButton()
              .controlSize(.small)
              .disabled(isDiagnosing)
              .padding(.top, 4)
            }
          }
        } else if let problem {
          Text(problem)
            .font(.footnote)
            .foregroundStyle(.orange)
            .task(id: problem) {
              onLoadInstantDiagnosis?()
            }
        }
      }
      .welcomeSwap(shown: pairing, reduced: reducedMotion)
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.horizontal, 24)
    .welcomeEntrance(appeared, reduced: reducedMotion, dy: 10)
  }

  // MARK: Actions

  private var actions: some View {
    VStack(spacing: 4) {
      Button {
        store.send(pairing ? .scanTapped : .getStartedTapped)
      } label: {
        ZStack {
          Text("Get Started")
            .welcomeSwap(shown: !pairing, reduced: reducedMotion, blur: 2)
          HStack(spacing: 9) {
            if let progress {
              ProgressView().tint(Color(.systemBackground))
              Text(progress)
            } else {
              Image(systemName: "qrcode.viewfinder")
              Text("Scan Pairing Code")
            }
          }
          .welcomeSwap(shown: pairing, reduced: reducedMotion, blur: 2)
        }
        .font(.headline)
        .foregroundStyle(Color(.systemBackground))
        .frame(maxWidth: .infinity)
      }
      .openCodePrimaryButton()
      .tint(Color(.label))
      .disabled(progress != nil)
      .accessibilityIdentifier("welcome-primary")

      Button("Other Ways to Connect") { store.send(.otherWaysTapped) }
        .font(.body.weight(.medium))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(.rect)
        .buttonStyle(.plain)
        .opacity(pairing ? 1 : 0)
        .allowsHitTesting(pairing)
        .accessibilityHidden(!pairing)
    }
    .frame(maxWidth: 520)
    .padding(.horizontal, 24)
    .padding(.top, 8)
    .padding(.bottom, 4)
    .frame(maxWidth: .infinity)
    .welcomeEntrance(appeared, reduced: reducedMotion, dy: 14)
  }
}

/// Other Ways to Connect: the terminal command, a pasted link, a typed
/// address, and the install line for people without OpenCode yet.
private struct WelcomeOtherWays: View {
  @Bindable var store: StoreOf<WelcomeFeature>

  var body: some View {
    NavigationStack {
      Form {
        Section {
          WelcomeCommand(command: WelcomeCopy.pairCommand) { store.send(.copyTapped($0)) }
        } header: {
          Text("Run This in a Terminal")
        } footer: {
          Text("It shows a code to scan or a link to paste, and works from any network.")
        }
        Section {
          Button { store.send(.pasteTapped) } label: {
            Label("Paste a Pairing Link", systemImage: "doc.on.clipboard")
          }
          Button { store.send(.enterAddressTapped) } label: {
            Label("Enter a Server Address", systemImage: "keyboard")
          }
        } footer: {
          if let pasteError = store.pasteError {
            Text(pasteError).foregroundStyle(.orange)
          }
        }
        Section {
          WelcomeCommand(command: WelcomeCopy.installCommand) { store.send(.copyTapped($0)) }
          Link("Other Ways to Install", destination: URL(string: "https://opencode.ai/download")!)
        } header: {
          Text("Don’t Have OpenCode Yet?")
        }
      }
      .navigationTitle("Other Ways to Connect")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(role: .close) { store.isShowingOtherWays = false }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}

/// A terminal command; tapping copies it.
private struct WelcomeCommand: View {
  let command: String
  let onCopy: (String) -> Void
  @State private var copied = false
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    Button {
      onCopy(command)
      withAnimation(reducedMotion ? nil : .snappy) { copied = true }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(command)
          .font(.callout.monospaced())
          .foregroundStyle(.primary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: copied ? "checkmark" : "square.on.square")
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
          .contentTransition(reducedMotion ? .identity : .symbolEffect(.replace))
      }
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Copy \(command)")
    .accessibilityValue(copied ? "Copied" : "")
    .task(id: copied) {
      guard copied else { return }
      try? await Task.sleep(for: .seconds(1.5))
      withAnimation(reducedMotion ? nil : .snappy) { copied = false }
    }
  }
}

private extension View {
  /// One of two views sharing a place: it arrives as the other leaves, with
  /// blur, a 0.96 scale and a fade; leaving is quicker than arriving.
  func welcomeSwap(shown: Bool, reduced: Bool, blur: CGFloat = 4) -> some View {
    opacity(shown ? 1 : 0)
      .scaleEffect(reduced || shown ? 1 : 0.96)
      .blur(radius: reduced || shown ? 0 : blur)
      .animation(shown ? WelcomeTunables.step.animation : WelcomeTunables.step.animation.speed(1.4), value: shown)
      .allowsHitTesting(shown)
      .accessibilityHidden(!shown)
  }

  /// The first appearance: rises and sharpens on the intro spring.
  func welcomeEntrance(_ appeared: Bool, reduced: Bool, dy: CGFloat = 6, scale: CGFloat = 1) -> some View {
    opacity(appeared ? 1 : 0)
      .scaleEffect(reduced || appeared ? 1 : scale)
      .offset(y: reduced || appeared ? 0 : dy)
      .blur(radius: reduced || appeared ? 0 : 4)
  }
}
