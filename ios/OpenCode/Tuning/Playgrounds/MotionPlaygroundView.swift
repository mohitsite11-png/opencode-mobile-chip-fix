#if !APP_STORE
import ScrawlKit
#endif
import SwiftUI

/// The Motion Playground (Developer › Playgrounds › Motion): one live example
/// of each role, built only from the motion primitives, so tuning the
/// Tuning Panel's Motion group shows on real elements before any screen
/// moves to it. Reduce Motion is an override for this screen only.
struct MotionPlaygroundView: View {
  @State private var session = MotionPlaygroundSession()
  @State private var reduceMotion = false
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 28) {
          Toggle("Reduce Motion", isOn: $reduceMotion)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(MotionStageBackground())
            .accessibilityIdentifier("motion-playground-reduce-motion")
          MicroStage()
          PanelStage()
          LayoutStage()
          SwapStage()
          PressStage()
          ReleaseStage()
          FlightStage()
          AmbientStage()
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 40)
      }
      .navigationTitle("Motion")
      .navigationBarTitleDisplayMode(.large)
    }
    .transformEnvironment(\._accessibilityReduceMotion) { value in
      value = reduceMotion
    }
#if !APP_STORE
    .scrawlScreen("Playground › Motion")
    .scrawlContext("playground", TuningPlayground.motion.rawValue)
#endif
    .onAppear {
      reduceMotion = systemReduceMotion
      session.begin(reduceMotion: reduceMotion)
    }
    .onChange(of: reduceMotion) { _, reduceMotion in session.report(reduceMotion: reduceMotion) }
    .onDisappear { session.end() }
    .accessibilityIdentifier("playground-host-motion")
  }
}

/// What the Motion Playground tells tuning: its context (the Motion group)
/// while it's on screen, and its status for the Mac's page.
@MainActor
final class MotionPlaygroundSession {
  private let token = UUID()
  private let tuning: TuningStore
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor

  init(tuning: TuningStore = .shared) {
    self.tuning = tuning
  }

  func begin(reduceMotion: Bool) {
    Motion.register(in: tuning)
    tuning.setPlaygroundContext(.motionPlayground, token: token)
    report(reduceMotion: reduceMotion)
  }

  func report(reduceMotion: Bool) {
    tuning.setPlaygroundStatus(PlaygroundStatus(active: .motion, timeScale: AnimationTimeScale.shared.scale, reduceMotion: reduceMotion))
  }

  func end() {
    tuning.clearPlaygroundContext(token: token)
  }
}

// MARK: - Stage

/// One example: a title, an optional action, and the example on a plain surface.
struct MotionStage<Content: View, Accessory: View>: View {
  let title: String
  /// Off when the example is itself the surface (the press card).
  var showsSurface = true
  @ViewBuilder let accessory: () -> Accessory
  @ViewBuilder let content: () -> Content

  init(_ title: String, showsSurface: Bool = true, @ViewBuilder accessory: @escaping () -> Accessory, @ViewBuilder content: @escaping () -> Content) {
    self.title = title
    self.showsSurface = showsSurface
    self.accessory = accessory
    self.content = content
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        accessory()
      }
      // The action's 44 pt target reaches past the row; the row stays text-high.
      .frame(height: 28)
      .padding(.horizontal, 4)
      content()
        .frame(maxWidth: .infinity)
        .background { if showsSurface { MotionStageBackground() } }
    }
  }
}

extension MotionStage where Accessory == EmptyView {
  init(_ title: String, showsSurface: Bool = true, @ViewBuilder content: @escaping () -> Content) {
    self.init(title, showsSurface: showsSurface, accessory: { EmptyView() }, content: content)
  }
}

struct MotionStageBackground: View {
  var body: some View {
    RoundedRectangle(cornerRadius: 22, style: .continuous)
      .fill(Color(.secondarySystemGroupedBackground))
  }
}

/// A stage's action: a plain text button with a 44 pt target.
struct MotionStageAction: View {
  let title: String
  let identifier: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .contentTransition(.identity)
        .frame(minWidth: 44, alignment: .trailing)
        .openCodeTapTarget()
    }
    .buttonStyle(.plain)
    .foregroundStyle(.tint)
    .accessibilityIdentifier("motion-playground-\(identifier)")
  }
}

// MARK: - Micro

private struct MicroStage: View {
  @State private var isShown = true

  var body: some View {
    MotionStage("Micro") {
      MotionStageAction(title: isShown ? "Hide" : "Show", identifier: "micro") {
        isShown.toggle()
      }
      .haptic(.tap, trigger: isShown) { _, shown in shown }
    } content: {
      ZStack {
        if isShown {
          Text("3 New")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.accentColor))
            .motionMicroTransition()
        }
      }
      .frame(height: 104)
    }
  }
}

// MARK: - Panel

private struct PanelStage: View {
  @State private var isOpen = false
  @State private var rowsIn = false
  @Namespace private var glass
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private static let rows = [("photo.on.rectangle", "Photos"), ("camera", "Camera"), ("doc", "Files")]

  var body: some View {
    MotionStage("Panel") {
      ZStack(alignment: .bottomLeading) {
        Color.black
          .opacity(isOpen ? 0.12 : 0)
          .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
          .animation(Motion.dim.animation(isOpen ? .enter : .exit, reduceMotion: reduceMotion), value: isOpen)
          .allowsHitTesting(isOpen)
          .accessibilityHidden(true)
          .onTapGesture { set(false) }
        GlassEffectContainer {
          if isOpen {
            panel
          } else {
            button
          }
        }
        .padding(16)
      }
      .frame(height: 208)
      .haptic(.tap, trigger: isOpen) { _, open in open }
    }
  }

  private var button: some View {
    Button {
      set(true)
    } label: {
      Image(systemName: "plus")
        .font(.title3.weight(.medium))
        .frame(width: 48, height: 48)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("panel", in: glass)
        .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
        .openCodeTapTarget(minSize: 48)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open Panel")
    .accessibilityIdentifier("motion-playground-panel-open")
  }

  private var panel: some View {
    let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
    return VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(Self.rows.enumerated()), id: \.offset) { index, row in
        Button {
          set(false)
        } label: {
          Label(row.1, systemImage: row.0)
            .font(.body)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .motionPose(rowsIn ? .identity : .microIn, reduceMotion: reduceMotion)
        .animation(Motion.microIn.staggered(index: index, reduceMotion: reduceMotion), value: rowsIn)
      }
    }
    .padding(.vertical, 8)
    .frame(width: 216, alignment: .leading)
    .glassEffect(.regular, in: shape)
    .glassEffectID("panel", in: glass)
    .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
    .onAppear { rowsIn = true }
    .onDisappear { rowsIn = false }
    .accessibilityIdentifier("motion-playground-panel")
  }

  private func set(_ open: Bool) {
    withAnimation(open ? Motion.panelOpen.animation(reduceMotion: reduceMotion) : Motion.panelClose.animation(reduceMotion: reduceMotion)) {
      isOpen = open
    }
  }
}

// MARK: - Layout

private struct LayoutStage: View {
  @State private var isExpanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    MotionStage("Layout") {
      VStack(alignment: .leading, spacing: 0) {
        Button {
          withAnimation((isExpanded ? Motion.collapse : Motion.layout).animation(reduceMotion: reduceMotion)) {
            isExpanded.toggle()
          }
        } label: {
          HStack(spacing: 12) {
            Image(systemName: "folder")
              .foregroundStyle(.tint)
            Text("opencode-ios")
              .font(.body.weight(.medium))
            Spacer()
            Image(systemName: "chevron.right")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.tertiary)
              .rotationEffect(MotionReduce.rotation(.degrees(isExpanded ? 90 : 0), reduceMotion: reduceMotion))
              .accessibilityHidden(true)
          }
          .frame(minHeight: 56)
          .padding(.horizontal, 18)
          .contentShape(Rectangle())
        }
        .openCodePressStyle()
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("motion-playground-layout")
        .haptic(.tap, trigger: isExpanded) { _, expanded in expanded }
        if isExpanded {
          VStack(alignment: .leading, spacing: 8) {
            Label("main", systemImage: "arrow.triangle.branch")
            Label("12 sessions", systemImage: "bubble.left.and.bubble.right")
            Label("Updated 2 min ago", systemImage: "clock")
          }
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 18)
          .padding(.bottom, 18)
          .frame(maxWidth: .infinity, alignment: .leading)
          .motionSwapTransition()
        }
      }
    }
  }
}

// MARK: - Swap

private struct SwapStage: View {
  @State private var count = 12
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isDone: Bool { !count.isMultiple(of: 2) }

  var body: some View {
    MotionStage("Swap") {
      MotionStageAction(title: "Next", identifier: "swap") {
        withAnimation(Motion.layout.animation(reduceMotion: reduceMotion)) {
          count += 1
        }
      }
      .haptic(.tap, trigger: count)
    } content: {
      HStack {
        MotionSwap(isDone) { done in
          Label(done ? "Done" : "Working", systemImage: done ? "checkmark.circle.fill" : "circle.dotted")
            .font(.headline)
            .foregroundStyle(done ? Color.green : Color.primary)
        }
        Spacer()
        MotionSwap(count, roll: .up) { value in
          Text(value, format: .number)
            .font(.system(size: 40, weight: .semibold, design: .rounded))
            .monospacedDigit()
        }
      }
      .padding(.horizontal, 22)
      .frame(height: 104)
    }
  }
}

// MARK: - Press

private struct PressStage: View {
  @State private var presses = 0

  var body: some View {
    MotionStage("Press", showsSurface: false) {
      Button {
        presses += 1
      } label: {
        HStack(spacing: 14) {
          Image(systemName: "server.rack")
            .font(.title3)
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.indigo))
          VStack(alignment: .leading, spacing: 2) {
            Text("Studio")
              .font(.body.weight(.semibold))
            Text("Connected")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          Spacer()
        }
        .padding(18)
        .background(MotionStageBackground())
        .contentShape(Rectangle())
      }
      .openCodePressStyle()
      .haptic(.tap, trigger: presses)
      .accessibilityIdentifier("motion-playground-press")
    }
  }
}
