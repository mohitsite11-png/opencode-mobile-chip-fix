import ComposableArchitecture
import Foundation
import Observation
import Sharing
import Synchronization
import SwiftUI
import UIKit

/// Self-contained in-process fixture engine implementing `OpenCodeClient` over
/// deterministic Swift fixture data and a broadcast `OpenCodeServerEvent` stream.
@MainActor
@Observable
final class PlaygroundFixtureEngine {
  nonisolated static let server = OpenCodeServer(
    url: "https://playground.opencode.invalid",
    username: "opencode",
    password: "",
    name: "Playground Mac"
  )
  nonisolated static let studioServer = OpenCodeServer(
    url: "https://studio.opencode.invalid",
    username: "opencode",
    password: "",
    name: "Mac Studio"
  )
  nonisolated static let kitboxServer = OpenCodeServer(
    url: "https://kitbox.opencode.invalid",
    username: "opencode",
    password: "",
    name: "Kitbox"
  )

  nonisolated static let rootSessionID = "ses_pg_root"
  nonisolated static let childSessionID = "ses_pg_child"
  nonisolated static let directory = "/Users/me/code/open-source/opencode-ios"

  nonisolated static let projects: [OpenCodeProject] = [
    OpenCodeProject(
      id: "prj_ios",
      name: "opencode-ios",
      directory: "/Users/me/code/open-source/opencode-ios",
      icon: OpenCodeProjectIcon(
        url: "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' viewBox='46 46 420 420' fill='none'><path d='M320 224V352H192V224H320Z' fill='#5A5858'/><path fill-rule='evenodd' clip-rule='evenodd' d='M384 416H128V96H384V416ZM320 160H192V352H320V160Z' fill='white'/></svg>"
      )
    ),
    OpenCodeProject(
      id: "prj_core",
      name: "opencode",
      directory: "/Users/me/code/open-source/opencode",
      icon: OpenCodeProjectIcon(
        url: "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 512 512'><rect width='512' height='512' fill='#131010'/><path d='M320 224V352H192V224H320Z' fill='#5A5858'/><path fill-rule='evenodd' clip-rule='evenodd' d='M384 416H128V96H384V416ZM320 160H192V352H320V160Z' fill='white'/></svg>"
      )
    ),
    OpenCodeProject(id: "prj_psychopomp", name: "psychopomp", directory: "/Users/me/code/open-source/psychopomp"),
    OpenCodeProject(id: "prj_hivemind", name: "hivemind", directory: "/Users/me/code/open-source/hivemind"),
    OpenCodeProject(id: "prj_board", name: "team-board", directory: "/Users/me/code/open-source/team-board"),
  ]

  nonisolated static let defaultModelRef = OpenCodeModelRef(id: "cirrus-4", providerID: "opencode", variant: "high")
  nonisolated static let secondaryModelRef = OpenCodeModelRef(id: "basalt-pro", providerID: "opencode", variant: "medium")

  /// The catalogue with `extraProviders` more providers of 18 models each,
  /// every other one with thinking levels: a heavy user's picker
  /// (`pickers.model.catalogProviders`; each open of the picker refetches).
  nonisolated static func modelCatalog(extraProviders: Int) -> OpenCodeModelCatalog {
    guard extraProviders > 0 else { return modelCatalog }
    let families = ["Cirrus", "Basalt", "Ember", "Halcyon", "Quartz", "Lumen", "Sable", "Tessera", "Vireo", "Nimbus"]
    var catalog = modelCatalog
    for provider in 1...extraProviders {
      for index in 0..<18 {
        catalog.models.append(OpenCodeModel(
          modelID: "lab-\(provider)-\(index)", providerID: "lab-provider-\(provider)",
          name: "\(families[(provider + index) % families.count]) \(index + 1).\(provider % 5)",
          inputs: ["text"], contextLimit: 200_000,
          variants: index.isMultiple(of: 2) ? ["low", "medium", "high", "max"] : []
        ))
      }
    }
    return catalog
  }

  nonisolated static let modelCatalog = OpenCodeModelCatalog(
    models: [
      OpenCodeModel(
        modelID: "cirrus-4", providerID: "opencode", name: "Cirrus 4",
        inputs: ["text", "image", "pdf"], contextLimit: 400_000,
        variants: ["low", "medium", "high", "max"]
      ),
      OpenCodeModel(
        modelID: "cirrus-4-mini", providerID: "opencode", name: "Cirrus 4 Mini",
        inputs: ["text", "image"], contextLimit: 200_000,
        variants: ["low", "medium", "high"]
      ),
      OpenCodeModel(
        modelID: "basalt-pro", providerID: "opencode", name: "Basalt Pro",
        inputs: ["text", "image", "pdf"], contextLimit: 400_000,
        variants: ["low", "medium", "high"]
      ),
      OpenCodeModel(
        modelID: "ember-3", providerID: "openrouter", name: "Ember 3",
        inputs: ["text", "image"], contextLimit: 256_000,
        variants: ["minimal", "low", "medium", "high", "xhigh"]
      ),
      OpenCodeModel(
        modelID: "quill-coder", providerID: "halcyon", name: "Quill Coder Fast",
        inputs: ["text"], contextLimit: 128_000, catalogID: "quill-coder-fast",
        variants: ["low", "medium", "high"]
      ),
    ],
    defaultModel: OpenCodeModel(
      modelID: "cirrus-4", providerID: "opencode", name: "Cirrus 4",
      inputs: ["text", "image", "pdf"], contextLimit: 400_000,
      variants: ["low", "medium", "high", "max"]
    )
  )

  /// Event playback speed multiplier (`0.25`, `0.5`, `1.0`, `2.0`).
  var eventSpeed: Double = 1.0
  var isReplaying = false {
    didSet {
      if isReplaying != oldValue {
        NotificationCenter.default.post(name: Self.replayDidChange, object: self)
      }
    }
  }
  nonisolated static let replayDidChange = Notification.Name("OpenCodePlaygroundReplayDidChange")

  @ObservationIgnored nonisolated let eventSubscribers = LockIsolated<[UUID: AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation]>([:])
  @ObservationIgnored var activeReplayTask: Task<Void, Never>?
  @ObservationIgnored var audioAnimationTask: Task<Void, Never>?
  @ObservationIgnored var panelTask: Task<Void, Never>?
  @ObservationIgnored var shellStartTime = Date.now
  @ObservationIgnored var replayCounter = 0
  @ObservationIgnored var transcriptPreset: TranscriptPlaygroundPreset = .allRows
  /// Optional deterministic seed for scenario replays; when set, fixture dates
  /// and counters are anchored to `PlaygroundScenario.baseDate(seed:)`.
  var activeSeed: UInt64?

  var currentFixtureDate: Date {
    activeSeed.map(PlaygroundScenario.baseDate(seed:)) ?? .now
  }

  func beginSeededScenario(seed: UInt64?) {
    activeSeed = seed
    replayCounter = 0
  }

  // Authoritative state served by `OpenCodeClient`
  var sessions: [OpenCodeSession] = []
  var activeSessionIDs: Set<String> = []
  var activeSessionParents: [String: String] = [:]
  var itemsBySession: [String: [OpenCodeTranscriptItem]] = [:]
  var earlierItemsBySession: [String: [OpenCodeTranscriptItem]] = [:]
  var pendingInputsBySession: [String: [OpenCodePendingInput]] = [:]
  var pendingRequestsBySession: [String: OpenCodePendingRequests] = [:]
  var seededAttentionIDs: Set<String> = []
  @ObservationIgnored nonisolated let isOfflineFlag = LockIsolated(false)
  var isOffline: Bool {
    get { isOfflineFlag.value }
    set { isOfflineFlag.setValue(newValue) }
  }
  var shells: [OpenCodeShell] = []
  var contextReading: OpenCodeContextReading = .measured(
    OpenCodeContextUsage(tokens: 272_000, model: PlaygroundFixtureEngine.defaultModelRef)
  )

  init() {
    loadTranscriptPreset(.allRows)
  }

  func cancelAudioAndPanelTasks() {
    let hadAudio = audioAnimationTask != nil
    audioAnimationTask?.cancel()
    audioAnimationTask = nil
    panelTask?.cancel()
    panelTask = nil
    if hadAudio {
      VoiceAudioLevels.shared.reset()
      DictationLevels.shared.set(0)
    }
  }

  func cancelTasks() {
    activeReplayTask?.cancel()
    activeReplayTask = nil
    isReplaying = false
    if LaunchBloomController.coldLaunchController.isRunning {
      LaunchBloomController.completeColdLaunch()
    }
    cancelAudioAndPanelTasks()
  }

  func shutdown() {
    cancelTasks()
    let continuations = eventSubscribers.withValue { state -> [AsyncThrowingStream<OpenCodeServerEvent, any Error>.Continuation] in
      let all = Array(state.values)
      state.removeAll()
      return all
    }
    for continuation in continuations {
      continuation.finish()
    }
  }

  func emit(_ event: OpenCodeServerEvent) {
    AgentActivityLedger.shared.record(event)
    let continuations = eventSubscribers.withValue { Array($0.values) }
    for continuation in continuations {
      continuation.yield(event)
    }
  }

  func pause(milliseconds: Double) async -> Bool {
    let timeScale = min(1.0, max(0.1, AnimationTimeScale.shared.scale))
    let scaled = max(15, milliseconds / (max(0.1, eventSpeed) * timeScale))
    try? await Task.sleep(for: .milliseconds(scaled))
    return !Task.isCancelled
  }
}
