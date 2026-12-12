import AppIntents
import Foundation

nonisolated enum DeliveryOption: String, AppEnum {
  case steer, queue

  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Delivery"
  static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
    .steer: DisplayRepresentation(title: "Steer", image: .init(systemName: "arrow.turn.up.right")),
    .queue: DisplayRepresentation(title: "Queue", image: .init(systemName: "text.badge.plus")),
  ]

  var delivery: OpenCodeDelivery {
    switch self {
    case .steer: .steer
    case .queue: .queue
    }
  }
}

/// Sends a typed or dictated message to a session from Siri, Shortcuts or
/// the Action button, without opening the app.
struct AskOpenCodeIntent: AppIntent {
  static let title: LocalizedStringResource = "Ask OpenCode"
  static let description = IntentDescription("Sends a message to an OpenCode session without opening the app.")
  static let supportedModes: IntentModes = .background
  static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

  @Parameter(title: "Message", inputOptions: .init(multiline: true), requestValueDialog: "What should OpenCode do?")
  var message: String

  @Parameter(title: "Session")
  var session: SessionEntity?

  @Parameter(title: "Delivery", default: .steer)
  var delivery: DeliveryOption

  static var parameterSummary: some ParameterSummary {
    Summary("Ask \(\.$session) \(\.$message)") {
      \.$delivery
    }
  }

  init() {}

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let sent = try await SystemPromptSender.send(message, to: session?.id, delivery: delivery.delivery)
    return .result(dialog: "\(sent.confirmation)")
  }
}

/// Works in Siri and Spotlight without any setup. Settings › Controls &
/// Shortcuts lists one phrase of each that every build has: keep it in step.
nonisolated struct OpenCodeShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: AskOpenCodeIntent(),
      phrases: [
        "Ask \(.applicationName)",
        "Send a message to \(.applicationName)",
        "Tell \(.applicationName)",
      ],
      shortTitle: "Ask OpenCode",
      systemImageName: "text.bubble"
    )
    AppShortcut(
      intent: StartVoiceCallIntent(),
      phrases: [
        "Start a voice call in \(.applicationName)",
        "Call \(.applicationName)",
        "Talk to \(.applicationName)",
        "Call \(.applicationName) about \(\.$session)",
      ],
      shortTitle: "Start Voice Call",
      systemImageName: "waveform"
    )
#if !APP_STORE
    AppShortcut(
      intent: StartBackgroundVoiceCallIntent(),
      phrases: [
        "Start a background call in \(.applicationName)",
      ],
      shortTitle: "Background Call",
      systemImageName: "button.programmable"
    )
#endif
    AppShortcut(
      intent: NewSessionIntent(),
      phrases: [
        "New \(.applicationName) session",
        "Start a new session in \(.applicationName)",
        "New \(.applicationName) session in \(\.$project)",
      ],
      shortTitle: "New Session",
      systemImageName: "square.and.pencil"
    )
    AppShortcut(
      intent: OpenSessionIntent(),
      phrases: [
        "Open \(\.$target) in \(.applicationName)",
        "Show \(\.$target) in \(.applicationName)",
      ],
      shortTitle: "Open Session",
      systemImageName: "bubble.left"
    )
  }
}
