import ComposableArchitecture
import SwiftUI

extension VoiceSettingsFeature.State {
  var showsDelegatorRow: Bool {
    ExperimentalFeature.voiceSessionDelegator.isActive(voiceSessionDelegatorExperiment)
  }

  var delegatorRouteAvailability: VoiceDelegatorRouteAvailability {
    .resolve(
      route: route,
      selectedEngine: voiceEngine,
      isGeminiProvider: broker.isEnabled && broker.provider == .geminiLive
    )
  }

  /// Root sessions on the connected server for picking a delegator session.
  var delegatorSessions: [OpenCodeSession] {
    let source: [OpenCodeSession]
    if !sessions.isEmpty {
      source = sessions
    } else if let server = connectedServer, let cached = cachedHomeSnapshots[server.persistenceID]?.snapshot.sessions {
      source = cached
    } else {
      source = []
    }
    let pickedID = voiceDelegatorChoice.picked?.sessionID
    return source
      .filter { $0.parentID == nil && ($0.archivedMilliseconds == nil || $0.id == pickedID) }
      .sorted { lhs, rhs in
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id > rhs.id
      }
  }

  /// Cross-server mismatch when the saved picked session belongs to another server.
  var crossServerPickedSession: VoiceDelegatorChoice.PickedSession? {
    guard let picked = voiceDelegatorChoice.picked,
          let server = connectedServer,
          picked.serverID != VoiceDelegatorWorkspace.serverID(server)
    else { return nil }
    return picked
  }

  var delegatorRowValue: String {
    let choice = voiceDelegatorChoice
    switch delegatorRouteAvailability {
    case .geminiLive, .unsupportedEngine:
      return choice.usesOpenCodeSession ? "Direct · Session unavailable" : "Direct"
    case .available:
      switch choice {
      case .builtIn:
        return "Built-in"
      case .automaticSession:
        return "Automatic"
      case .viewedSession:
        return "Viewed Session"
      case let .pickedSession(picked):
        if crossServerPickedSession != nil {
          return "\(picked.displayTitle) · Another server"
        }
        let liveTitle = delegatorSessions.first(where: { $0.id == picked.sessionID })
          .flatMap { VoiceFeature.State.usableTitle($0.title) }
        return liveTitle ?? picked.displayTitle
      }
    }
  }
}

/// Settings › Voice › Delegator row.
struct VoiceDelegatorSettingsRow: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void

  var body: some View {
    NavigationLink {
      VoiceDelegatorSettingsPage(store: store, send: send)
    } label: {
      LabeledContent("Delegator", value: store.delegatorRowValue)
    }
    .accessibilityIdentifier("voice-delegator-row")
  }
}

/// Settings › Voice › Delegator: chooses Built-in or an OpenCode Session target
/// (Automatic `"Voice"`, Viewed Session, or a picked session on this server).
struct VoiceDelegatorSettingsPage: View {
  let store: StoreOf<VoiceSettingsFeature>
  var send: (HomeFeature.SettingsAction) -> Void
  @State private var searchQuery = ""

  private var availability: VoiceDelegatorRouteAvailability {
    store.delegatorRouteAvailability
  }

  private var filteredSessions: [OpenCodeSession] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return store.delegatorSessions }
    return store.delegatorSessions.filter { session in
      let folder = URL(fileURLWithPath: session.directory).lastPathComponent
      return session.title.localizedStandardContains(query)
        || folder.localizedStandardContains(query)
        || session.id.localizedStandardContains(query)
    }
  }

  var body: some View {
    let choice = store.voiceDelegatorChoice
    let isAvailable = availability.isAvailable
    List {
      if let explanation = availability.explanation {
        Section {
          Label(explanation, systemImage: "info.circle")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("voice-delegator-unavailable-note")
        }
      } else if let otherServerPick = store.crossServerPickedSession {
        Section {
          Label(
            "“\(otherServerPick.displayTitle)” is on another server. Choose a session on this server, or switch servers before starting a call.",
            systemImage: "exclamationmark.triangle"
          )
          .font(.subheadline)
          .foregroundStyle(.orange)
          .accessibilityIdentifier("voice-delegator-other-server-note")
        }
      }

      Section {
        modeRow(
          title: "Built-in",
          subtitle: "Runs GPT-Live’s stateless delegator on OpenAI",
          isSelected: !choice.usesOpenCodeSession || !isAvailable,
          isEnabled: true,
          identifier: "voice-delegator-built-in"
        ) {
          select(.builtIn)
        }

        modeRow(
          title: "OpenCode Session",
          subtitle: "Steers a session on your connected OpenCode server",
          isSelected: choice.usesOpenCodeSession && isAvailable,
          isEnabled: isAvailable,
          identifier: "voice-delegator-opencode-session"
        ) {
          guard !choice.usesOpenCodeSession else { return }
          select(.automaticSession)
        }
      } footer: {
        Text("Applies to your next call.")
      }

      if choice.usesOpenCodeSession, isAvailable {
        Section("Session Target") {
          modeRow(
            title: "Automatic",
            subtitle: "Finds or creates a “Voice” session on this server",
            isSelected: choice == .automaticSession,
            isEnabled: true,
            identifier: "voice-delegator-target-automatic"
          ) {
            select(.automaticSession)
          }

          modeRow(
            title: "Viewed Session",
            subtitle: "Uses whichever session is open on your screen",
            isSelected: choice == .viewedSession,
            isEnabled: true,
            identifier: "voice-delegator-target-viewed"
          ) {
            select(.viewedSession)
          }

          if let otherServerPick = store.crossServerPickedSession {
            modeRow(
              title: otherServerPick.displayTitle,
              subtitle: "Picked on another server",
              isSelected: true,
              isEnabled: true,
              identifier: "voice-delegator-target-other-server"
            ) {}
          }
        }

        if let server = store.connectedServer {
          Section {
            if filteredSessions.isEmpty {
              Text(searchQuery.isEmpty ? "No Sessions on This Server" : "No Matching Sessions")
                .foregroundStyle(.secondary)
            } else {
              ForEach(filteredSessions) { session in
                let folder = URL(fileURLWithPath: session.directory).lastPathComponent
                let title = VoiceFeature.State.usableTitle(session.title) ?? "New session"
                let isPicked = choice.picked?.sessionID == session.id
                  && choice.picked?.serverID == VoiceDelegatorWorkspace.serverID(server)
                modeRow(
                  title: title,
                  subtitle: folder.isEmpty || folder == "/" ? nil : folder,
                  isSelected: isPicked,
                  isEnabled: true,
                  identifier: "voice-delegator-session-\(session.id)"
                ) {
                  select(.pickedSession(.init(session: session, on: server)))
                }
              }
            }
          } header: {
            Text("Pick a Session")
          } footer: {
            Text("Picking an existing session keeps its current model.")
          }
        }
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Delegator")
    .navigationBarTitleDisplayMode(.inline)
    .screenName("Settings › Voice › Delegator")
    .searchable(
      text: $searchQuery,
      placement: .navigationBarDrawer(displayMode: .automatic),
      prompt: "Filter sessions"
    )
    .task {
      store.send(.delegatorPageAppeared)
    }
  }

  private func select(_ choice: VoiceDelegatorChoice) {
    store.send(.voiceDelegatorChoiceChanged(choice))
    send(.voiceDelegatorChoiceChanged(choice))
  }

  private func modeRow(
    title: String,
    subtitle: String?,
    isSelected: Bool,
    isEnabled: Bool,
    identifier: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
          if let subtitle {
            Text(subtitle)
              .font(.footnote)
              .foregroundStyle(Color.secondary)
          }
        }
        Spacer(minLength: 4)
        Image(systemName: "checkmark")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Color.accentColor)
          .opacity(isSelected ? 1 : 0)
          .accessibilityHidden(true)
      }
      .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .accessibilityIdentifier(identifier)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}
