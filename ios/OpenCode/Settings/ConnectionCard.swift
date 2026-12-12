import SwiftUI

/// Settings' connection card (D-21 · A · Monitor sweep, text layout A2): the
/// health checks as an EKG in an inset box, then the server's name with the
/// status trailing on the same line, then the address and route, quietest.
/// The whole card is the button (no chevron) and opens the server page;
/// Retry sits inline while Offline, and Edit Server… when the server refused
/// the saved password, which no retry can fix.
struct ConnectionCard: View {
  let server: OpenCodeServer
  let status: HomeFeature.State.ConnectionStatus
  /// The server a switch is connecting to, while Home waits for it.
  let switchingTo: OpenCodeServer?
  let error: String?
  /// The server refused the saved credentials (a 401).
  let credentialsRejected: Bool
  let onRetry: () -> Void
  let onEditServer: () -> Void
  let onSwitch: (OpenCodeServer) -> Void
  let onRename: () -> Void
  /// Server management on the server page: Home's actions.
  let onServerAction: (HomeFeature.Action) -> Void

  @State private var slot = MadeOnce<ConnectionMonitor>()
  @State private var isOnScreen = false
  @State private var isPressed = false
  @State private var showsServer = false
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  static let cornerRadius: CGFloat = 26
  /// The scope box's inset from the card; the text column's from the box.
  static let boxInset: CGFloat = 6, textInset: CGFloat = 12

  init(
    server: OpenCodeServer,
    status: HomeFeature.State.ConnectionStatus,
    switchingTo: OpenCodeServer? = nil,
    error: String?,
    credentialsRejected: Bool = false,
    onRetry: @escaping () -> Void,
    onEditServer: @escaping () -> Void = {},
    onSwitch: @escaping (OpenCodeServer) -> Void,
    onRename: @escaping () -> Void,
    onServerAction: @escaping (HomeFeature.Action) -> Void,
    /// Settings opened by Manage Servers…: the server page is pushed at once.
    opensServerPage: Bool = false
  ) {
    self.server = server
    self.status = status
    self.switchingTo = switchingTo
    self.error = error
    self.credentialsRejected = credentialsRejected
    self.onRetry = onRetry
    self.onEditServer = onEditServer
    self.onSwitch = onSwitch
    self.onRename = onRename
    self.onServerAction = onServerAction
    _showsServer = State(initialValue: opensServerPage)
  }

  /// Made once for the view's lifetime: this `init` runs on every render of
  /// the page above, and a monitor built here was thrown away each time.
  private var monitor: ConnectionMonitor {
    slot.make { ConnectionMonitor(server: server, link: link) }
  }

  private var link: ConnectionHealth.Link {
    ConnectionMonitor.link(status, switchingTo: switchingTo, credentialsRejected: credentialsRejected)
  }

  private var isLive: Bool { isOnScreen && scenePhase == .active }
  private var display: ConnectionHealth.Display { monitor.health.display }
  private var presentation: ConnectionStatusPresentation { ConnectionStatusPresentation(display) }

  var body: some View {
    Button { showsServer = true } label: { content }
      .buttonStyle(PressReportingStyle(isPressed: $isPressed))
      .overlayPreferenceValue(RetrySlot.self) { anchor in
        GeometryReader { proxy in
          if let anchor, let action = CardAction(display.status) {
            let rect = proxy[anchor]
            actionButton(action)
              .position(x: rect.midX, y: rect.midY)
              .motionMicroTransition()
          }
        }
      }
      .motionPressEffect(isPressed)
      .navigationDestination(isPresented: $showsServer) {
        ServerPage(
          monitor: monitor, status: status, error: error,
          onRetry: { monitor.retry(onRetry) }, onEditServer: onEditServer,
          onSwitch: { server in
            // Back on the card, the switch plays out on its trace: the old
            // line sweeps clear, then the new server's first beat names it.
            showsServer = false
            onSwitch(server)
          },
          onRename: onRename, onServerAction: onServerAction
        )
      }
      .onAppear { isOnScreen = true }
      .onDisappear { isOnScreen = false }
      .onChange(of: link) { _, link in monitor.update(server: server, link: link) }
      .onChange(of: server) { _, server in monitor.update(server: server, link: link) }
      .onChange(of: reduceMotion, initial: true) { _, reduce in
        monitor.reduceMotion = reduce
      }
      .task(id: isLive) {
        guard isLive else { return }
        await monitor.run()
      }
  }

  private var content: some View {
    let cardShape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    return VStack(alignment: .leading, spacing: 0) {
      ConnectionScopeView(monitor: monitor, isHidden: !isOnScreen)
        .frame(height: 96)
        .background(wellFill, in: .rect(cornerRadius: Self.cornerRadius - Self.boxInset, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: Self.cornerRadius - Self.boxInset, style: .continuous)
            .strokeBorder(wellEdge, lineWidth: 0.5)
        }
        .padding([.top, .horizontal], Self.boxInset)
        .accessibilityHidden(true)
      text
        .padding(.horizontal, Self.boxInset + Self.textInset)
        .padding(.top, 11)
        .padding(.bottom, 14)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      cardShape
        .fill(Color(.secondarySystemGroupedBackground))
        .overlay {
          // Pressed, the card tints; under Reduce Motion the shared press
          // dims it instead (see `MotionPress`).
          cardShape
            .fill(Color.primary.opacity(isPressed && !reduceMotion ? 0.06 : 0))
            .animation(Motion.press.animation(isPressed ? .enter : .exit, reduceMotion: reduceMotion), value: isPressed)
        }
    }
    .contentShape(cardShape)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(monitor.name)
    .accessibilityValue(accessibilityValue)
    .accessibilityHint("Shows the server")
    .accessibilityIdentifier("connection-card")
  }

  private var wellFill: Color {
    colorScheme == .dark ? .black.opacity(contrast == .increased ? 0.5 : 0.32) : Color(.systemGroupedBackground)
  }

  private var wellEdge: Color {
    (colorScheme == .dark ? Color.white : .black).opacity(contrast == .increased ? 0.16 : 0.06)
  }

  /// Name and status share the first line, the status trailing on the
  /// text column's edge (the box's inset plus the trace's), the name
  /// truncating first. At accessibility sizes the status stacks under it.
  private var text: some View {
    let stacked = dynamicTypeSize.isAccessibilitySize
    let line = stacked
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
      : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
    return VStack(alignment: .leading, spacing: 2) {
      line {
        Text(monitor.name)
          .font(.headline)
          .foregroundStyle(.primary)
          .lineLimit(stacked ? 3 : 1)
          .truncationMode(.tail)
          .frame(maxWidth: stacked ? nil : .infinity, alignment: .leading)
          .contentTransition(.interpolate)
        ConnectionStatusLabel(presentation: presentation, style: ConnectionStatusPresentation.Style.current)
          .fixedSize(horizontal: !stacked, vertical: false)
          .layoutPriority(1)
      }
      address
    }
  }

  private var address: some View {
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 2) {
          Text(monitor.server.host)
            .font(.caption.monospaced())
            .lineLimit(2)
            .truncationMode(.middle)
          Text(monitor.route.rawValue)
            .font(.caption)
            .lineLimit(1)
        }
      } else {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
          Text(monitor.server.host)
            .font(.caption.monospaced())
            .lineLimit(1)
            .truncationMode(.middle)
          Text(verbatim: " · ")
            .font(.caption)
          Text(monitor.route.rawValue)
            .font(.caption)
            .lineLimit(1)
            .layoutPriority(1)
        }
      }
    }
    .foregroundStyle(.tertiary)
    .padding(.top, 1)
  }

  private func actionButton(_ action: CardAction) -> some View {
    Button {
      switch action {
      case .retry: monitor.retry(onRetry)
      case .editServer: onEditServer()
      }
    } label: {
      RetryLabel(title: action.title)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
    }
    .buttonStyle(RetryStyle())
    .accessibilityIdentifier(action.identifier)
  }

  private var accessibilityValue: String {
    [presentation.spokenStatus, monitor.server.host, monitor.route.rawValue].joined(separator: ", ")
  }
}

/// What the card offers inline beside its status: Retry while Offline, and
/// Edit Server… when the password was refused (Retry couldn't help).
private enum CardAction {
  case retry, editServer

  init?(_ status: ConnectionHealth.Status) {
    switch status {
    case .offline: self = .retry
    case .signInFailed: self = .editServer
    default: return nil
    }
  }

  var title: String { self == .retry ? "Retry" : "Edit Server…" }
  var identifier: String { self == .retry ? "connection-card-retry" : "connection-card-edit-server" }
}

/// The status as shown: an SF Symbol for its kind, then the live round
/// trip. A measured state needs no word: the glyph names it and the trace
/// shows it. States without a number say their word.
struct ConnectionStatusPresentation: Equatable {
  enum Style {
    /// Glyph and number; the word only without one (the default).
    case glyph
    /// Glyph, word, and number.
    case full

    static var current: Style {
#if DEBUG
      if UserDefaults.standard.string(forKey: "lab-connection-status-style") == "full" { return .full }
#endif
      return .glyph
    }
  }

  var status: ConnectionHealth.Status
  var symbol: String
  var word: String
  var milliseconds: Int?
  var target: String?
  /// The HTTP status a refused sign-in came back with.
  var code: Int?

  init(_ display: ConnectionHealth.Display) {
    status = display.status
    target = display.target
    switch display.status {
    case .connected: symbol = "waveform.path.ecg"; word = "Connected"
    case .slow: symbol = "tortoise.fill"; word = "Slow"
    case .unstable: symbol = "wifi.exclamationmark"; word = "Unstable"
    case .reconnecting: symbol = "arrow.trianglehead.2.clockwise"; word = "Reconnecting"
    case .offline: symbol = "network.slash"; word = "Offline"
    case .signInFailed: symbol = "lock.slash"; word = "Sign-in failed"; code = HomeFeature.State.credentialsRejectedStatus
    case .switching: symbol = "arrow.left.arrow.right"; word = display.target.map { "Switching to \($0)" } ?? "Switching"
    }
    milliseconds = [.connected, .slow, .unstable].contains(display.status) ? display.milliseconds : nil
  }

  var spokenStatus: String {
    if let code { return "\(word), HTTP \(code)" }
    return milliseconds.map { "\(word), \($0) milliseconds" } ?? word
  }

  /// The word, with a refused sign-in's status code.
  var text: String { code.map { "\(word) · \($0)" } ?? word }

  /// Offline and a refused sign-in read red.
  var isAlert: Bool { status == .offline || status == .signInFailed }

  var foregroundStyle: AnyShapeStyle {
    isAlert ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
  }
}

private struct ConnectionStatusLabel: View {
  let presentation: ConnectionStatusPresentation
  let style: ConnectionStatusPresentation.Style
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack(alignment: .trailing) {
      line
        .id(identity)
        .motionSwapTransition()
    }
    .modifier(RetryReservation(action: CardAction(presentation.status)))
  }

  /// A measured line keeps its identity, so its glyph swaps and its digits
  /// roll in place. Any other change replaces the whole line where it
  /// stands on the trailing edge, so the glyph never slides across words.
  private var identity: String {
    presentation.milliseconds == nil ? presentation.word : "measured"
  }

  private var line: some View {
    HStack(alignment: .firstTextBaseline, spacing: 5) {
      Image(systemName: presentation.symbol)
        .font(.footnote.weight(.semibold))
        .contentTransition(.symbolEffect(.replace))
        .symbolEffect(.rotate, isActive: presentation.status == .reconnecting && !reduceMotion)
        .accessibilityHidden(true)
      if style == .full || presentation.milliseconds == nil {
        Text(presentation.text)
          .contentTransition(.interpolate)
      }
      if let milliseconds = presentation.milliseconds {
        if style == .full {
          Text(verbatim: "·").foregroundStyle(.tertiary)
        }
        RollingNumber(
          text: "\(milliseconds) ms",
          font: .textStyle(.subheadline, monospacedDigits: true),
          alignment: .trailing
        )
      }
    }
    .font(.subheadline.monospacedDigit())
    .foregroundStyle(presentation.foregroundStyle)
    .lineLimit(1)
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: presentation.milliseconds)
  }
}

/// Reserves the inline action's width after the status (Retry while
/// Offline, Edit Server… after a refused sign-in) and reports where it is,
/// so the real button (drawn over the card, outside its button) sits inline
/// on the text column's trailing edge.
private struct RetryReservation: ViewModifier {
  let action: CardAction?

  func body(content: Content) -> some View {
    HStack(spacing: 8) {
      content
      if let action {
        RetryLabel(title: action.title)
          .hidden()
          .accessibilityHidden(true)
          .frame(height: 1)
          .anchorPreference(key: RetrySlot.self, value: .bounds) { $0 }
          .transition(.opacity)
      }
    }
  }
}

private struct RetrySlot: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

private struct RetryLabel: View {
  var title = "Retry"

  var body: some View {
    Text(title)
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(.primary)
      .padding(.horizontal, 14)
      .frame(height: 30)
      .background(Color.primary.opacity(0.11), in: .capsule)
      .fixedSize()
  }
}

private struct RetryStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
  }
}

/// A plain button that reports its press, so the whole card (Retry included)
/// can scale and highlight together.
private struct PressReportingStyle: ButtonStyle {
  @Binding var isPressed: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
  }
}

/// The server in use: its connection, address, route and version, then the
/// one place to manage servers (`SettingsServersSection`: switch, add,
/// rename, edit, remove), and Rename. Opened from the connection card or
/// the drawer's Manage Servers….
struct ServerPage: View {
  let monitor: ConnectionMonitor
  let status: HomeFeature.State.ConnectionStatus
  let error: String?
  let onRetry: () -> Void
  let onEditServer: () -> Void
  let onSwitch: (OpenCodeServer) -> Void
  let onRename: () -> Void
  let onServerAction: (HomeFeature.Action) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    let presentation = ConnectionStatusPresentation(monitor.health.display)
    List {
      Section {
        Group {
          LabeledContent("Status") {
            HStack(spacing: 5) {
              Image(systemName: presentation.symbol).accessibilityHidden(true)
              if let milliseconds = presentation.milliseconds {
                RollingNumber(
                  text: "\(presentation.word) · \(milliseconds) ms",
                  font: .textStyle(.body, monospacedDigits: true),
                  alignment: .trailing
                )
              } else {
                Text(presentation.text)
                  .monospacedDigit()
              }
            }
            .foregroundStyle(presentation.foregroundStyle)
            .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: presentation.milliseconds)
          }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Status")
          .accessibilityValue(presentation.spokenStatus)
          LabeledContent("Address") {
            Text(monitor.server.host)
              .font(.body.monospaced())
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
          }
          LabeledContent("Connection", value: monitor.route.rawValue)
          if let version = monitor.version {
            LabeledContent("Version", value: version)
          }
        }
        if presentation.status == .offline {
          Button("Retry", action: onRetry)
            .foregroundStyle(.primary)
        } else if presentation.status == .signInFailed {
          Button("Edit Server…", action: onEditServer)
            .foregroundStyle(.primary)
            .accessibilityIdentifier("server-page-edit-server")
        }
      } footer: {
        if let error, status != .connected {
          Text(error).textSelection(.enabled)
        }
      }

      ServerDiagnosticsSection(
        monitor: monitor,
        error: error,
        onOpenSettings: { onServerAction(.openIOSSettingsRequested) },
        onEditServer: onEditServer
      )

      SettingsServersSection(
        current: monitor.server,
        status: status,
        connectionErrorMessage: error,
        // A refused password already offers Edit Server… above.
        offersEditCurrent: presentation.status != .signInFailed,
        send: onServerAction,
        onSwitch: onSwitch
      )

      Section {
        Button("Rename Server…", action: onRename)
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle(monitor.name)
    .screenName("Settings › Server")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: scenePhase == .active) {
      guard scenePhase == .active else { return }
      await monitor.run()
    }
  }
}
