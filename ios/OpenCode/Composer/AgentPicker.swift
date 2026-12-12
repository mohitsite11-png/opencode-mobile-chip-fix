import ComposableArchitecture
import Sharing
import SwiftUI

// Agent Selection (experimental `agentSelection`, OC-511): choose the primary
// agent (Build, Plan, or a custom one) from the composer.

extension SharedKey where Self == AppStorageKey<String>.Default {
  /// The agent new sessions start with (an agent ID); empty is the server's default.
  nonisolated static var defaultAgentID: Self {
    Self[.appStorage("default-agent"), default: ""]
  }
}

extension SharedKey where Self == FileStorageKey<[String: String]>.Default {
  /// The agent picked in each session (session ID → agent ID).
  nonisolated static var sessionAgents: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "session-agents.json")), default: [:]]
  }
}

extension SharedKey where Self == FileStorageKey<[OpenCodeAutocompleteAgent]>.Default {
  /// The primary agents last listed, for Settings' Default Agent.
  nonisolated static var knownPrimaryAgents: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "primary-agents.json")), default: []]
  }
}

nonisolated extension OpenCodeAutocompleteAgent {
  /// The agents a person can choose: primary (or all-mode) and not hidden.
  static func choosable(_ agents: [OpenCodeAutocompleteAgent]) -> [OpenCodeAutocompleteAgent] {
    agents.filter { !$0.hidden && ($0.mode == "primary" || $0.mode == "all") }
  }

  /// “build” → “Build”: servers name built-in agents in lowercase.
  var displayName: String {
    name == id ? AgentDisplayName.titleCased(name) : name
  }

  /// The description's first sentence, for a menu's subtitle.
  var shortDescription: String? {
    guard let description = description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty else { return nil }
    let sentence = description.split(separator: ".", maxSplits: 1).first.map(String.init) ?? description
    return sentence.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// The agent chip beside the model chip, only while Agent Selection is on.
struct ComposerAgentChip: View {
  let store: StoreOf<SessionFeature>
  var isFolded = false
  @Shared(.experimental(.agentSelection)) private var isOnSetting

  var body: some View {
    if ExperimentalFeature.agentSelection.isActive(isOnSetting) {
      AgentChip(
        name: store.currentAgentName,
        currentID: store.currentAgentID,
        agents: store.primaryAgents,
        onOpen: { store.send(.agentsRequested) },
        onPick: { store.send(.agentPicked($0)) }
      )
      .composerHidden(isFolded)
    }
  }
}

/// The composer's agent chip: the current agent's name, opening a menu of
/// the server's primary agents.
struct AgentChip: View {
  var name: String
  var currentID: String?
  var agents: [OpenCodeAutocompleteAgent]
  var onOpen: () -> Void
  var onPick: (String) -> Void

  var body: some View {
    Menu {
      if agents.isEmpty {
        Text("Loading Agents…")
      } else {
        Section("Agent") {
          ForEach(agents) { agent in
            // A menu's toggle draws the system checkmark and a subtitle.
            Toggle(isOn: Binding(get: { agent.id == currentID }, set: { _ in onPick(agent.id) })) {
              Text(agent.displayName)
              if let detail = agent.shortDescription { Text(detail) }
            }
          }
        }
      }
    } label: {
      HStack(spacing: 6) {
        Text(name)
          .lineLimit(1)
        Image(systemName: "chevron.down")
          .font(.caption2.weight(.semibold))
          .accessibilityHidden(true)
      }
      .font(.subheadline.weight(.medium))
      .foregroundStyle(.secondary)
      // A menu takes touches across its label's frame, whatever its content
      // shape says: the whole menu moves its target down and its ink back.
      .offset(y: -ComposerLayout.pickerTargetDrop)
      .openCodeTapTarget()
    }
    .menuOrder(.fixed)
    .buttonStyle(.plain)
    .offset(y: ComposerLayout.pickerTargetDrop)
    // Mounted as the composer expands: the list is fresh before it opens.
    .task { onOpen() }
    .accessibilityLabel("Choose agent")
    .accessibilityValue(name)
    .accessibilityIdentifier("composer-agent")
  }
}

/// Settings › Sessions › Default Agent: the agent new sessions start with,
/// only while Agent Selection is on.
struct DefaultAgentSection: View {
  var onChange: (String) -> Void
  @Shared(.experimental(.agentSelection)) private var isOnSetting
  @Shared(.defaultAgentID) private var selection = ""
  @Shared(.knownPrimaryAgents) private var agents: [OpenCodeAutocompleteAgent] = []

  var body: some View {
    if ExperimentalFeature.agentSelection.isActive(isOnSetting) {
      section
    }
  }

  private var section: some View {
    Section {
      Picker("Default Agent", selection: Binding(get: { selection }, set: onChange)) {
        Text("Server Default").tag("")
        ForEach(agents) { agent in
          Text(agent.displayName).tag(agent.id)
        }
        // A saved agent this server doesn't list stays choosable.
        if !selection.isEmpty, !agents.contains(where: { $0.id == selection }) {
          Text(AgentDisplayName.titleCased(selection)).tag(selection)
        }
      }
      .accessibilityIdentifier("settings-default-agent")
    } footer: {
      Text("New sessions start with this agent. Each session remembers the one you choose.")
    }
  }
}
