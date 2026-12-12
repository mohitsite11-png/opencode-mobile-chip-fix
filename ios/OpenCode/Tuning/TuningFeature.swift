import ComposableArchitecture
import Dependencies
import Foundation
import Observation
import Synchronization

/// Synchronously delivers remote playground commands from `TuningFeature` to
/// the mounted `PlaygroundHostView` (even when a command opens the playground
/// and configures/replays it in the same turn).
nonisolated final class PlaygroundCommandCenter: Observable, Sendable {
  fileprivate static let live = PlaygroundCommandCenter()
  static let didEnqueue = Notification.Name("OpenCodePlaygroundCommandDidEnqueue")

  private struct State {
    var commandGeneration = 0
    var controlsOnMac = false
    var pending: [PlaygroundCommand] = []
  }

  private let state = Mutex(State())
  private let registrar = ObservationRegistrar()

  var commandGeneration: Int {
    registrar.access(self, keyPath: \.commandGeneration)
    return state.withLock { $0.commandGeneration }
  }

  var controlsOnMac: Bool {
    get {
      registrar.access(self, keyPath: \.controlsOnMac)
      return state.withLock { $0.controlsOnMac }
    }
    set {
      registrar.withMutation(of: self, keyPath: \.controlsOnMac) {
        state.withLock { $0.controlsOnMac = newValue }
      }
    }
  }

  func enqueue(_ command: PlaygroundCommand) {
    if command.action == "controlsOnMac", let flag = command.flag {
      controlsOnMac = flag
    }
    registrar.withMutation(of: self, keyPath: \.commandGeneration) {
      state.withLock {
        $0.pending.append(command)
        $0.commandGeneration += 1
      }
    }
    NotificationCenter.default.post(name: Self.didEnqueue, object: self)
  }

  func drain() -> [PlaygroundCommand] {
    state.withLock {
      guard !$0.pending.isEmpty else { return [] }
      let items = $0.pending
      $0.pending.removeAll(keepingCapacity: true)
      return items
    }
  }

  func reset() {
    state.withLock { $0.pending.removeAll(keepingCapacity: false) }
    controlsOnMac = false
  }
}

nonisolated extension PlaygroundCommandCenter: DependencyKey {
  static let liveValue = PlaygroundCommandCenter.live
  static var testValue: PlaygroundCommandCenter { PlaygroundCommandCenter() }
}

nonisolated extension DependencyValues {
  var playgroundCommands: PlaygroundCommandCenter {
    get { self[PlaygroundCommandCenter.self] }
    set { self[PlaygroundCommandCenter.self] = newValue }
  }
}

/// The tuning panel and its link to a tune server on a Mac. Values live in
/// `TuningStore`; this owns what the panel shows and the socket: it applies
/// what the server sends and forwards every change the store makes.
/// The phone's slow-motion choice: the speed now, and the slow speed the
/// quick toggle (`TuningGestures`' two-finger triple tap) returns to. Lives
/// only in memory, so every launch starts at `1×`.
nonisolated struct SlowMotion: Equatable, Sendable {
  static let scales: [Double] = AnimationTimeScale.supportedScales
  static let defaultSlowScale = 0.25

  private(set) var scale: Double = 1.0
  private(set) var lastSlowScale: Double = defaultSlowScale

  var isSlowed: Bool { scale != 1.0 }

  /// A speed from the panel or the Mac; a slow one becomes the toggle's.
  mutating func select(_ requested: Double) {
    scale = AnimationTimeScale.normalizeScale(requested)
    if isSlowed { lastSlowScale = scale }
  }

  /// `1×` to the last slow speed, or back to `1×`.
  mutating func toggle() {
    select(isSlowed ? 1.0 : lastSlowScale)
  }

  /// "0.25×".
  static func label(_ scale: Double) -> String {
    scale == scale.rounded() ? "\(Int(scale))×" : "\(scale)×"
  }
}

@Reducer
struct TuningFeature {
  enum LinkStatus: Equatable, Sendable {
    case off
    case connecting
    /// `name` is the Mac's.
    case connected(name: String?)
    /// Lost; trying again after a pause.
    case retrying
    /// Wrong pairing code; waits for a new link.
    case refused

    var isConnected: Bool { if case .connected = self { true } else { false } }
  }

  @ObservableState
  struct State: Equatable {
    /// On screen at all: the panel, its pill, or its tab at an edge.
    var isPanelShown = false
    /// Every group, not just this screen's.
    var showsAll = false
    var remote: LinkStatus = .off
    var didCopy = false
    var lastCopied: String?
    /// The key the Mac just set: the panel scrolls to it and marks it.
    var highlightedKey: String?
    /// The active in-app tuning playground, if one is open.
    var activePlayground: TuningPlayground?
    var slowMotion = SlowMotion()
    /// Folded into the pill. Kept across launches, like where it sits.
    @Shared(.tuningPanelCollapsed) var isCollapsed = false
    @Shared(.tuningLink) var linkText: String?
    @Shared(.tuningEnabled) var enabled = false
    /// The Mac owns the controls by default; an explicit phone/Mac choice survives reconnects.
    @Shared(.tuningControlsOnMac) var controlsOnMacWhenPaired = true

    var link: TuningLink? { linkText.flatMap(TuningLink.init) }
  }

  enum Action: Equatable {
    case task
    /// Tuning turned off: the socket closes, the link stays for next time.
    case stopped
    /// The secret gesture (`TuningGestures`): shows the panel, or hides it.
    case summoned
    case closeTapped
    case collapseTapped
    case expandTapped
    case showsAllToggled
    /// Settles a group out of the panel (its values stay), or brings it back.
    case groupHidden(String, Bool)
    /// Turns tuning off: every value reads its default until it's on again.
    case turnOffTapped
    case valueChanged(key: String, value: TuneValue?)
    /// A preset of the set registered as `key`.
    case presetSelected(key: String, index: Int)
    case randomizeTapped(group: String)
    case undoRollTapped(group: String)
    case resetTapped(group: String?)
    case copyValuesTapped(group: String?)
    case copySwiftTapped(group: String?)
    case copiedShown
    case highlightEnded
    case playgroundSelected(TuningPlayground?)
    case pasteLinkTapped
    /// A pasted or opened `opencode://tune` link.
    case linkReceived(String)
    case disconnectTapped
    case remote(RemoteEvent)
    /// The panel's Slow Motion control.
    case slowMotionSelected(Double)
    /// The quick toggle (`TuningGestures`): `1×` ↔ the last slow speed.
    case slowMotionToggled
  }

  @CasePathable
  enum RemoteEvent: Equatable {
    case connecting
    case message(TuningServerMessage)
    case dropped
    case refused
  }

  nonisolated enum CancelID: Hashable, Sendable {
    case connection, copied, highlight
  }

  /// The pause before reconnecting after the `attempt`th failure in a row.
  static func retryDelay(attempt: Int) -> Duration {
    .seconds(min(15, 1 << min(attempt, 4)))
  }

  @Dependency(\.tuning) var tuning
  @Dependency(\.tuningRemote) var remoteClient
  @Dependency(\.playgroundCommands) var playgroundCommands
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.continuousClock) var clock
  @Dependency(\.haptics) var haptics

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .task:
        guard let link = state.link else { return .none }
        return connect(link)

      case .stopped:
        return stopSession(&state)

      case .summoned:
        let recoveringControls = playgroundCommands.controlsOnMac
        if recoveringControls {
          state.$controlsOnMacWhenPaired.withLock { $0 = false }
          setControlsOnMac(false)
        }
        state.isPanelShown = recoveringControls || !state.isPanelShown
        guard state.isPanelShown else { return .none }
        haptics.play(.confirm)
        // Paired with a Mac that isn't connected yet: start folded, as it
        // will be once the Mac's page takes over, rather than flashing open.
        if state.link != nil, !state.remote.isConnected { state.$isCollapsed.withLock { $0 = true } }
        return .none

      case .closeTapped:
        state.isPanelShown = false
        return .none

      case .collapseTapped:
        state.$isCollapsed.withLock { $0 = true }
        return .none

      case .expandTapped:
        state.$isCollapsed.withLock { $0 = false }
        return .none

      case .showsAllToggled:
        state.showsAll.toggle()
        return .none

      case let .groupHidden(group, hidden):
        tuning.setHidden(group, hidden)
        return .none

      case .turnOffTapped:
        state.$enabled.withLock { $0 = false }
        tuning.setEnabled(false)
        return stopSession(&state)

      case let .slowMotionSelected(scale):
        guard AnimationTimeScale.normalizeScale(scale) != state.slowMotion.scale else { return .none }
        state.slowMotion.select(scale)
        haptics.play(.selection)
        applySlowMotion(state.slowMotion.scale)
        return .none

      case .slowMotionToggled:
        state.slowMotion.toggle()
        haptics.play(.selection)
        applySlowMotion(state.slowMotion.scale)
        return .none

      case let .valueChanged(key, value):
        tuning.set(key, to: value)
        return .none

      case let .presetSelected(key, index):
        tuning.applyPreset(key, at: index)
        return .none

      case let .randomizeTapped(group):
        tuning.randomize(group: group)
        return .none

      case let .undoRollTapped(group):
        tuning.undoRoll(group: group)
        return .none

      case let .resetTapped(group):
        tuning.resetAll(group: group)
        return .none

      case let .copyValuesTapped(group):
        return copySnippet(tuning.valuesSnippet(group: group), state: &state)

      case let .copySwiftTapped(group):
        return copySnippet(tuning.swiftSnippet(group: group), state: &state)

      case .copiedShown:
        state.didCopy = false
        return .none

      case .highlightEnded:
        state.highlightedKey = nil
        return .none

      case let .playgroundSelected(playground):
        selectPlayground(playground, state: &state)
        return .none

      case .pasteLinkTapped:
        let pasteboard = pasteboard
        return .run { send in
          guard let text = await pasteboard.string() else { return }
          await send(.linkReceived(text))
        }

      case let .linkReceived(text):
        guard let link = TuningLink(text) else { return .none }
        state.$linkText.withLock { $0 = link.url.absoluteString }
        return connect(link)

      case .disconnectTapped:
        state.$linkText.withLock { $0 = nil }
        state.remote = .off
        setControlsOnMac(false)
        return .cancel(id: CancelID.connection)

      case .remote(.connecting):
        if state.remote != .retrying { state.remote = .connecting }
        setControlsOnMac(false)
        return .none

      case let .remote(.message(message)):
        switch message {
        case let .welcome(name, _):
          state.remote = .connected(name: name)
          // One flag hides both the playground deck and every overlay form,
          // including a collapsed pill or tucked tab. Keep the panel's own
          // visibility so disconnecting restores what was there.
          setControlsOnMac(state.controlsOnMacWhenPaired)
          if !state.controlsOnMacWhenPaired {
            state.$isCollapsed.withLock { $0 = true }
          }
        case let .set(key, value):
          tuning.set(key, to: value)
          // An open panel shows the knob even from another screen; a folded
          // or hidden one stays out of the way.
          let group = String(key.prefix { $0 != "." })
          if state.isPanelShown, !state.isCollapsed, !tuning.context.groups.contains(group) { state.showsAll = true }
          state.highlightedKey = key
          return .run { [clock] send in
            try await clock.sleep(for: .seconds(1.2))
            await send(.highlightEnded)
          }
          .cancellable(id: CancelID.highlight, cancelInFlight: true)
        case let .setValues(values):
          tuning.set(values)
        case let .resetAll(group):
          tuning.resetAll(group: group)
        case let .randomize(group):
          tuning.randomize(group: group)
        case let .undoRoll(group):
          tuning.undoRoll(group: group)
        case let .panel(shown):
          if shown {
            state.$controlsOnMacWhenPaired.withLock { $0 = false }
            setControlsOnMac(false)
          }
          state.isPanelShown = shown
          if shown { state.$isCollapsed.withLock { $0 = false } }
        case let .preset(key, index):
          tuning.applyPreset(key, at: index)
        case let .hide(group, hidden):
          tuning.setHidden(group, hidden)
        case let .playground(playground):
          selectPlayground(playground, state: &state)
        case let .slowmo(scale):
          let applied = applyTimeScale(scale)
          state.slowMotion.select(applied)
          playgroundCommands.enqueue(PlaygroundCommand(action: "timeScale", number: applied))
        case let .playgroundCommand(command):
          switch command.action {
          case "select":
            let target = command.value.flatMap { TuningPlayground(rawValue: $0) ?? TuningPlayground(argument: $0) }
            selectPlayground(target, state: &state)
          case "timeScale":
            if let requested = command.number {
              state.slowMotion.select(applyTimeScale(requested))
            }
            playgroundCommands.enqueue(command)
          case "controlsOnMac":
            let flag = command.flag ?? false
            state.$controlsOnMacWhenPaired.withLock { $0 = flag }
            setControlsOnMac(flag)
          case "drawerPreset", "drawerToggle":
            if state.activePlayground != .sessionList {
              state.activePlayground = .sessionList
            }
            playgroundCommands.enqueue(command)
          case "composerCategory", "composerState":
            if state.activePlayground != .composer {
              state.activePlayground = .composer
            }
            playgroundCommands.enqueue(command)
          case "transcriptPreset":
            if state.activePlayground != .transcript {
              state.activePlayground = .transcript
            }
            playgroundCommands.enqueue(command)
          case "replay", "loop":
            if let action = command.value,
               (["call", "dictation", "plusMenu", "plusPhotos", "picker", "level"].contains(action) || action.hasPrefix("float")) {
              if state.activePlayground != .composer { state.activePlayground = .composer }
            } else if state.activePlayground == nil {
              state.activePlayground = .transcript
            }
            playgroundCommands.enqueue(command)
          case "runScenario":
            if let target = command.scenario?.playground, state.activePlayground != target {
              state.activePlayground = target
            } else if state.activePlayground == nil {
              state.activePlayground = .transcript
            }
            playgroundCommands.enqueue(command)
          default:
            if state.activePlayground == nil, command.action != "clearJumps" {
              state.activePlayground = .transcript
            }
            playgroundCommands.enqueue(command)
          }
        case .unknown:
          break
        }
        return .none

      case .remote(.dropped):
        state.remote = .retrying
        setControlsOnMac(false)
        return .none

      case .remote(.refused):
        state.remote = .refused
        setControlsOnMac(false)
        return .none
      }
    }
  }

  private func setControlsOnMac(_ onMac: Bool) {
    playgroundCommands.enqueue(PlaygroundCommand(action: "controlsOnMac", flag: onMac))
    var status = tuning.playgroundStatus
    status.controlsOnMac = onMac
    tuning.setPlaygroundStatus(status)
  }

  /// Slows the app's clock and tells the Mac's page and any playground.
  private func applySlowMotion(_ scale: Double) {
    playgroundCommands.enqueue(PlaygroundCommand(action: "timeScale", number: applyTimeScale(scale)))
  }

  private func stopSession(_ state: inout State) -> Effect<Action> {
    state.isPanelShown = false
    state.activePlayground = nil
    state.remote = .off
    state.slowMotion.select(1.0)
    AnimationTimeScale.shared.reset()
    playgroundCommands.reset()
    tuning.setPlaygroundStatus(.init())
    return .cancel(id: CancelID.connection)
  }

  private func copySnippet(_ snippet: String, state: inout State) -> Effect<Action> {
    guard !snippet.isEmpty else { return .none }
    haptics.play(.tap)
    state.didCopy = true
    state.lastCopied = snippet
    return .run { [remoteClient, clock] send in
      await remoteClient.copy(snippet)
      try await clock.sleep(for: .seconds(1.5))
      await send(.copiedShown)
    }
    .cancellable(id: CancelID.copied, cancelInFlight: true)
  }

  private func selectPlayground(_ playground: TuningPlayground?, state: inout State) {
    state.activePlayground = playground
    if playground == nil {
      var status = tuning.playgroundStatus
      status.active = nil
      status.isReplaying = false
      tuning.setPlaygroundStatus(status)
    }
  }

  private func applyTimeScale(_ scale: Double) -> Double {
    let applied = AnimationTimeScale.shared.setScale(scale)
    var status = tuning.playgroundStatus
    status.timeScale = applied
    tuning.setPlaygroundStatus(status)
    return applied
  }

  /// Opens the socket, says hello with everything registered, then forwards
  /// the store's changes and applies the server's until it drops; reconnects
  /// with backoff until cancelled or refused.
  private func connect(_ link: TuningLink) -> Effect<Action> {
    .run { [tuning, remoteClient, clock] send in
      var attempt = 0
      var tries = 0
      while !Task.isCancelled {
        await send(.remote(.connecting))
        let welcomed = LockIsolated(false)
        // Each try takes the next of the Mac's addresses.
        let address = link.candidates[tries % link.candidates.count]
        tries += 1
        do {
          let socket = try await remoteClient.open(address)
          defer { socket.close() }
          // Subscribe before the snapshot, so nothing between them is lost.
          let events = tuning.events()
          let device = await remoteClient.device()
          try await socket.send(.hello(.init(
            code: link.code, device: device.name, app: device.app,
            schema: tuning.descriptors, values: tuning.overrides,
            context: tuning.context, hidden: tuning.hiddenGroups.sorted(),
            canUndo: tuning.undoableRollGroups, presets: tuning.presets,
            playgroundStatus: tuning.playgroundStatus, jumps: tuning.jumps
          )))
          // A slider sends a value a frame: only each key's latest goes out,
          // so what the Mac sets next is never stuck behind a backlog.
          let outbox = TuningOutbox()
          let batchEchoes = LockIsolated(false)
          let (ready, readyContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
          try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
              for await event in events {
                await outbox.push(TuningPhoneMessage(event))
                readyContinuation.yield()
              }
              readyContinuation.finish()
            }
            group.addTask {
              for await _ in ready {
                for message in await outbox.drain(supportsBatches: batchEchoes.value) { try await socket.send(message) }
              }
            }
            group.addTask {
              for try await message in socket.messages {
                if case let .welcome(_, capabilities) = message {
                  batchEchoes.setValue(capabilities.contains("values"))
                  welcomed.setValue(true)
                }
                await send(.remote(.message(message)))
              }
            }
            try await group.next()
            group.cancelAll()
          }
        } catch TuningRemoteError.refused {
          await send(.remote(.refused))
          return
        } catch {
          if error is CancellationError { return }
        }
        guard !Task.isCancelled else { return }
        if welcomed.value { attempt = 0 }
        await send(.remote(.dropped))
        try await clock.sleep(for: Self.retryDelay(attempt: attempt))
        attempt += 1
      }
    }
    .cancellable(id: CancelID.connection, cancelInFlight: true)
  }
}

/// What the phone has yet to tell the Mac: in order, one message per key,
/// a newer value replacing one not yet sent.
actor TuningOutbox {
  private var order: [String] = []
  private var messages: [String: TuningPhoneMessage] = [:]

  func push(_ message: TuningPhoneMessage) {
    // Fold overlapping edits into a waiting batch in arrival order. No stale
    // per-key echo can follow the preset that superseded it.
    if case let .values(values) = message {
      var merged: [String: TuneValue?] = [:]
      for id in order {
        if case let .value(name, value) = messages[id] {
          merged.updateValue(value, forKey: name)
          messages.removeValue(forKey: id)
        } else if case let .values(pending) = messages[id] {
          merged.merge(pending, uniquingKeysWith: { _, new in new })
        }
      }
      order.removeAll { messages[$0] == nil }
      merged.merge(values, uniquingKeysWith: { _, new in new })
      if messages["values"] == nil { order.append("values") }
      messages["values"] = .values(merged)
      return
    }
    if case let .value(name, value) = message, case var .values(values) = messages["values"] {
      values.updateValue(value, forKey: name)
      messages["values"] = .values(values)
      return
    }
    let key: String
    switch message {
    case let .value(name, _): key = "value:" + name
    case .values: key = "values"
    case let .registered(descriptor): key = "registered:" + descriptor.key
    case .hello: key = "hello"
    case .context: key = "context"
    case .hidden: key = "hidden"
    case .canUndo: key = "canUndo"
    case let .presets(presets): key = "presets:" + presets.key
    case .playgroundStatus: key = "playgroundStatus"
    case .jumps: key = "jumps"
    case let .capture(capture): key = "capture:" + capture.id
    #if DEBUG
    case let .xrayCapture(capture): key = "xrayCapture:" + capture.id
    #endif
    }
    if messages[key] == nil { order.append(key) }
    messages[key] = message
  }

  func drain(supportsBatches: Bool = true) -> [TuningPhoneMessage] {
    defer {
      order = []
      messages = [:]
    }
    return order.compactMap { messages[$0] }.flatMap { message -> [TuningPhoneMessage] in
      if !supportsBatches, case let .values(values) = message {
        return values.keys.sorted().map { .value(key: $0, value: values[$0] ?? nil) }
      }
      return [message]
    }
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  /// Tuning: the floating panel and live values (Diagnostics, under
  /// Developer Mode). Off by default; off, every tunable is its default.
  nonisolated static var tuningEnabled: Self {
    Self[.appStorage("tuning-enabled"), default: false]
  }
}

/// Which groups the panel lists.
nonisolated enum TuningPanelGroups {
  /// Groups every screen lists after its own: the motion roles move
  /// everything, so they're tunable wherever you are.
  static let globalGroups = ["motion"]

  /// This screen's groups (then the global ones) that have tunables and
  /// aren't settled, in the screen's order; with `showsAll`, every unsettled
  /// group, this screen's first.
  static func shown(registered: [String], context: TuningContext, showsAll: Bool, hidden: Set<String>) -> [String] {
    let available = registered.filter { !hidden.contains($0) }
    let here = context.panelGroups.filter(available.contains)
    guard showsAll else { return here }
    return here + available.filter { !here.contains($0) }
  }
}

extension SharedKey where Self == AppStorageKey<Bool>.Default {
  nonisolated static var tuningPanelCollapsed: Self {
    Self[.appStorage("tuning-panel-collapsed"), default: false]
  }

  nonisolated static var tuningControlsOnMac: Self {
    Self[.appStorage("tuning-controls-on-mac"), default: true]
  }
}

extension SharedKey where Self == AppStorageKey<String?> {
  /// The last tune server's `opencode://tune` link; reconnects on launch.
  nonisolated static var tuningLink: Self {
    .appStorage("tuning-link")
  }
}
