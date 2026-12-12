import ComposableArchitecture
import Foundation

/// Composer Autocomplete fixtures and the `autocomplete` replay: typing a
/// search the way Kit's Scrawl did (`@pu`, back to `@`, then `@hell`) so
/// Motion X-ray can capture what each keystroke animates (OC-474).
extension PlaygroundFixtureEngine {
  nonisolated static let autocompleteSkills: [OpenCodeAutocompleteSkill] = [
    .init(id: "kit-motion", name: "kit-motion", description: "Continuity, spring palette & tunables"),
    .init(id: "puckett", name: "puckett", description: "Interface Craft alignment & edges"),
    .init(id: "plain-prose", name: "plain-prose", description: "Plain, natural prose"),
    .init(id: "problems-board", name: "problems-board", description: "Operate the OpenCode team board"),
    .init(id: "effect", name: "effect", description: "Effect v4 services, layers & schemas"),
    .init(id: "solidjs", name: "solidjs", description: "SolidJS signals, stores & routing"),
    .init(id: "fieldwork-prove", name: "fieldwork-prove", description: "Scoped repeatable proof loops"),
    .init(id: "shell-helper", name: "shell-helper", description: "Shell and terminal helpers"),
  ]

  nonisolated static let autocompleteAgents: [OpenCodeAutocompleteAgent] = [
    .init(name: "explore", description: "Fast codebase exploration"),
    .init(name: "general", description: "Multi-step subagent work"),
  ]

  nonisolated static let autocompleteFiles: [String] = [
    "OpenCode/Composer/ComposerTextInput.swift",
    "OpenCode/Composer/AutocompleteViews.swift",
    "OpenCode/Session/SessionView.swift",
    "OpenCode/Core/HelloWorld.swift",
    "OpenCode/Core/HapticsClient.swift",
    "scripts/push-release.sh",
    "docs/help.md",
    "docs/composer.md",
  ]

  nonisolated static func installAutocompleteFixtures(in client: inout OpenCodeClient) {
    client.skills = { _, _ in autocompleteSkills }
    client.agents = { _, _ in autocompleteAgents }
    client.findFiles = { _, directory, query, limit in
      let needle = query.lowercased()
      return autocompleteFiles
        .filter { needle.isEmpty || $0.lowercased().contains(needle) }
        .prefix(limit)
        .map { OpenCodeAutocompleteFile(relativePath: $0, absolutePath: directory + "/" + $0, directory: directory) }
    }
  }

  /// Types `@pu`, backspaces to `@`, types `@hell`, then clears the draft.
  func playAutocompleteSearchSequence(
    in store: StoreOf<HomeFeature>,
    bridge: ComposerPlaygroundBridge,
    dependencies: DependencyValues? = nil,
    onStateChanged: @escaping (ComposerPlaygroundState) -> Void
  ) {
    bridge.setDrawer(false)
    let type: (String) -> PanelStep = { text in
      .run { store.scope(\.sessionDetail, action: \.sessionDetail.presented)?.draft = text }
    }
    playPanelSequence(in: store, bridge: bridge, dependencies: dependencies, onStateChanged: onStateChanged, steps: [
      (.state(.empty), 300),
      (type("@"), 520),
      (type("@p"), 150),
      (type("@pu"), 520),
      (type("@p"), 130),
      (type("@"), 520),
      (type("@h"), 140),
      (type("@he"), 140),
      (type("@hel"), 140),
      (type("@hell"), 600),
      (type(""), 500),
    ])
  }
}
