import Dependencies
import Foundation
import Observation
import Synchronization

/// What changed in a `TuningStore`, for the remote link.
nonisolated enum TuningEvent: Equatable, Sendable {
  /// A key's value; nil is back to its default.
  case changed(key: String, value: TuneValue?)
  /// A whole preset, committed and echoed together.
  case values([String: TuneValue?])
  /// A tunable read for the first time while tuning is on.
  case registered(TunableDescriptor)
  /// What's on screen changed.
  case context(TuningContext)
  /// The settled groups changed.
  case hiddenGroups([String])
  /// The groups whose last dice roll can be undone changed.
  case rollUndoGroups([String])
  /// A preset set registered.
  case presets(TuningPresets)
  /// Playground state changed on the phone.
  case playgroundStatus(PlaygroundStatus)
  /// Live jump detections updated.
  case jumps([MotionWatchEvent])
  /// A full scenario capture finished.
  case capture(MotionCaptureWire)
  #if DEBUG
  /// A full Motion X-Ray layer + spring capture finished.
  case xrayCapture(MotionXRayCaptureWire)
  #endif
}

/// The one place tuned values live. Tunables register themselves the first
/// time they're read while tuning is on, so the panel and the tune page list
/// exactly what this build uses. Overrides persist across launches. Readable
/// from any thread; SwiftUI bodies that read a value observe it.
nonisolated final class TuningStore: Observable, Sendable {
  static let shared = TuningStore(defaults: .standard)
  static let storageKey = "tuning-overrides"
  static let hiddenGroupsKey = "tuning-hidden-groups"
  private struct State {
    var overrides: [String: TuneValue] = [:]
    var descriptors: [String: TunableDescriptor] = [:]
    var order: [String] = []
    var presets: [TuningPresets] = []
    var hiddenGroups: Set<String> = []
    /// Each group's values before its last dice roll (`nil` means default).
    var lastRollBefore: [String: [String: TuneValue?]] = [:]
    var lastReadGroup: String?
    var appContext = TuningContext.session
    var playgroundOverride: (token: UUID, context: TuningContext)?
    var effectiveContext: TuningContext { playgroundOverride?.context ?? appContext }
    var playgroundStatus = PlaygroundStatus()
    var jumps: [MotionWatchEvent] = []
    var labHeaderStyle: SessionHeaderStyle?
    var revision = 0
    var catalogRevision = 0
    var catalogNotificationPending = false
    var listeners: [UUID: AsyncStream<TuningEvent>.Continuation] = [:]
  }

  private let enabled = Atomic<Bool>(false)
  private let state: Mutex<State>
  private let registrar = ObservationRegistrar()
  private nonisolated(unsafe) let defaults: UserDefaults?
  let appBuild: String

  static func defaultAppBuild(bundle: Bundle = .main) -> String {
    let info = bundle.infoDictionary ?? [:]
    let version = info["OpenCodeVersion"] as? String ?? info["CFBundleShortVersionString"] as? String ?? "?"
    let build = info["CFBundleVersion"] as? String
    let commit = info["OpenCodeCommit"] as? String
    var text = version
    if let build, !build.isEmpty, !text.contains("(\(build))") { text += " (\(build))" }
    if let commit, !commit.isEmpty { text += " · \(commit)" }
    return text
  }

  /// `defaults` nil keeps everything in memory (tests).
  init(defaults: UserDefaults?, appBuild: String = TuningStore.defaultAppBuild()) {
    self.defaults = defaults
    self.appBuild = appBuild
    var initial = State()
    if let data = defaults?.data(forKey: Self.storageKey),
       let overrides = try? JSONDecoder().decode([String: TuneValue].self, from: data) {
      initial.overrides = overrides
    }
    initial.hiddenGroups = Set(defaults?.stringArray(forKey: Self.hiddenGroupsKey) ?? [])
    state = Mutex(initial)
  }

  // MARK: Reading

  var isEnabled: Bool { enabled.load(ordering: .relaxed) }

  /// Bumps on every value change; observed by every body that reads a value.
  var revision: Int {
    registrar.access(self, keyPath: \.revision)
    return state.withLock { $0.revision }
  }

  /// Bumps when tunables register; the panel observes it.
  var catalogRevision: Int {
    registrar.access(self, keyPath: \.catalogRevision)
    return state.withLock { $0.catalogRevision }
  }

  /// Optional `/lab/header-style` override in DEBUG session-lab runs.
  var labHeaderStyle: SessionHeaderStyle? {
    registrar.access(self, keyPath: \.revision)
    return state.withLock { $0.labHeaderStyle }
  }

  func setLabHeaderStyle(_ style: SessionHeaderStyle?) {
    registrar.withMutation(of: self, keyPath: \.revision) {
      state.withLock { state in
        guard state.labHeaderStyle != style else { return }
        state.labHeaderStyle = style
        state.revision += 1
      }
    }
  }

  func value<Value>(of tunable: Tunable<Value>) -> Value {
    // Observed even while off, so a body drawn then redraws (and registers)
    // when tuning turns on. Outside a body this is a thread-local check.
    registrar.access(self, keyPath: \.revision)
    guard enabled.load(ordering: .relaxed) else { return tunable.defaultValue }
    var sanitized = false
    let stored = state.withLock { state -> TuneValue? in
      let group = String(tunable.key.prefix { $0 != "." })
      if state.lastReadGroup != group { state.lastReadGroup = group }
      if state.descriptors[tunable.key] == nil { sanitized = register(tunable.descriptor, in: &state) }
      return state.overrides[tunable.key]
    }
    if sanitized { persist() }
    return stored.flatMap(Value.init(tuneValue:)) ?? tunable.defaultValue
  }

  /// Registers without reading, so a tunable shows before its view first
  /// draws (a spring only read mid-animation).
  func register<Value>(_ tunables: Tunable<Value>...) {
    registrar.access(self, keyPath: \.revision)
    guard enabled.load(ordering: .relaxed) else { return }
    let sanitized = state.withLock { state in
      var sanitized = false
      for tunable in tunables where state.descriptors[tunable.key] == nil {
        sanitized = register(tunable.descriptor, in: &state) || sanitized
      }
      return sanitized
    }
    if sanitized { persist() }
  }

  func register(_ spring: TunableSpring) {
    register(spring.duration, spring.bounce)
  }

  /// Removes registered tunables whose key starts with `prefix` (for example,
  /// when an experimental surface is turned off).
  func unregister(prefix: String, excluding excludedPrefix: String? = nil) {
    unregister { key in
      key.hasPrefix(prefix) && (excludedPrefix == nil || !key.hasPrefix(excludedPrefix!))
    }
  }

  private func unregister(where predicate: (String) -> Bool) {
    let removed = state.withLock { state -> Bool in
      let matching = state.order.filter(predicate)
      guard !matching.isEmpty else { return false }
      let matchingSet = Set(matching)
      for key in matching { state.descriptors.removeValue(forKey: key) }
      state.order.removeAll { matchingSet.contains($0) }
      return true
    }
    guard removed else { return }
    registrar.withMutation(of: self, keyPath: \.catalogRevision) {
      state.withLock { $0.catalogRevision += 1 }
    }
  }

  /// Lists `presets` in the panel, with every tunable they name (while
  /// tuning is on).
  func register(_ presets: TuningPresets) {
    registrar.access(self, keyPath: \.revision)
    guard enabled.load(ordering: .relaxed) else { return }
    let sanitized = state.withLock { state in
      guard !state.presets.contains(where: { $0.key == presets.key }) else { return false }
      state.presets.append(presets)
      emit(.presets(presets), in: state)
      var sanitized = false
      let hadAllKeys = presets.descriptors.allSatisfy { state.descriptors[$0.key] != nil }
      for descriptor in presets.descriptors where state.descriptors[descriptor.key] == nil {
        sanitized = register(descriptor, in: &state) || sanitized
      }
      // Listed together in the set's order, where its first already was,
      // unless the caller already registered every key in its own order.
      let keys = presets.keys
      if !hadAllKeys, let first = state.order.firstIndex(where: keys.contains) {
        state.order.removeAll(where: keys.contains)
        state.order.insert(contentsOf: keys, at: min(first, state.order.count))
      }
      notifyCatalog(in: &state)
      return sanitized
    }
    if sanitized { persist() }
  }

  /// Every registered preset set, in the order they registered.
  var presets: [TuningPresets] {
    state.withLock { $0.presets }
  }

  /// Every registered tunable, in the order they registered.
  var descriptors: [TunableDescriptor] {
    state.withLock { state in state.order.compactMap { state.descriptors[$0] } }
  }

  func descriptor(for key: String) -> TunableDescriptor? {
    state.withLock { $0.descriptors[key] }
  }

  /// Overrides only: keys at their default are absent.
  var overrides: [String: TuneValue] {
    state.withLock { $0.overrides }
  }

  /// The overrides, observed like `value(of:)`: a body that reads them
  /// redraws when any value changes.
  var observedOverrides: [String: TuneValue] {
    registrar.access(self, keyPath: \.revision)
    return overrides
  }

  func currentValue(for key: String) -> TuneValue? {
    state.withLock { state in state.overrides[key] ?? state.descriptors[key]?.defaultValue }
  }

  /// Groups settled and taken out of the panel (their values stay applied).
  /// Kept across launches; observed like the catalog.
  var hiddenGroups: Set<String> {
    registrar.access(self, keyPath: \.catalogRevision)
    return state.withLock { $0.hiddenGroups }
  }

  /// Settles `group` (out of the panel) or brings it back.
  func setHidden(_ group: String, _ hidden: Bool) {
    guard state.withLock({ $0.hiddenGroups.contains(group) != hidden }) else { return }
    registrar.withMutation(of: self, keyPath: \.catalogRevision) {
      state.withLock { state in
        if hidden { state.hiddenGroups.insert(group) } else { state.hiddenGroups.remove(group) }
        state.catalogRevision += 1
        emit(.hiddenGroups(state.hiddenGroups.sorted()), in: state)
      }
    }
    defaults?.set(state.withLock { $0.hiddenGroups.sorted() }, forKey: Self.hiddenGroupsKey)
  }

  /// What's on screen (`.tuningContext(_:)` says, or the active playground):
  /// the panel shows its groups.
  var context: TuningContext {
    registrar.access(self, keyPath: \.context)
    return state.withLock { $0.effectiveContext }
  }

  func setContext(_ context: TuningContext) {
    updateContext { state in
      state.appContext = context
      return true
    }
  }

  /// Pins the tuning panel and Mac page to `context` while the playground
  /// identified by `token` is on screen, without losing the app screen
  /// underneath.
  func setPlaygroundContext(_ context: TuningContext, token: UUID) {
    updateContext { state in
      state.playgroundOverride = (token, context)
      return true
    }
  }

  /// Releases the playground context only if `token` still owns it, restoring
  /// the underlying app screen's `TuningContext`.
  func clearPlaygroundContext(token: UUID) {
    updateContext { state in
      guard state.playgroundOverride?.token == token else { return false }
      state.playgroundOverride = nil
      return true
    }
  }

  private func updateContext(_ mutate: (inout State) -> Bool) {
    let shouldNotify = state.withLock { state -> Bool in
      let before = state.effectiveContext
      guard mutate(&state) else { return false }
      return state.effectiveContext != before
    }
    guard shouldNotify else { return }
    registrar.withMutation(of: self, keyPath: \.context) {
      state.withLock { state in
        emit(.context(state.effectiveContext), in: state)
      }
    }
  }

  /// The group of the tunable read most recently: what's likely on screen.
  var lastReadGroup: String? {
    state.withLock { $0.lastReadGroup }
  }

  /// Current playground status reported to the Mac page.
  var playgroundStatus: PlaygroundStatus {
    state.withLock { $0.playgroundStatus }
  }

  func setPlaygroundStatus(_ status: PlaygroundStatus) {
    state.withLock { state in
      guard state.playgroundStatus != status else { return }
      state.playgroundStatus = status
      emit(.playgroundStatus(status), in: state)
    }
  }

  /// Current recorded motion jumps reported to the Mac page.
  var jumps: [MotionWatchEvent] {
    state.withLock { $0.jumps }
  }

  func setJumps(_ jumps: [MotionWatchEvent]) {
    state.withLock { state in
      guard state.jumps != jumps else { return }
      state.jumps = jumps
      emit(.jumps(jumps), in: state)
    }
  }

  func emitCapture(_ capture: MotionCaptureWire) {
    state.withLock { state in
      emit(.capture(capture), in: state)
    }
  }

  #if DEBUG
  func emitXRayCapture(_ capture: MotionXRayCaptureWire) {
    state.withLock { state in
      emit(.xrayCapture(capture), in: state)
    }
  }
  #endif

  // MARK: Changing

  func setEnabled(_ isOn: Bool) {
    guard enabled.load(ordering: .relaxed) != isOn else { return }
    if !isOn { AnimationTimeScale.shared.reset() }
    registrar.withMutation(of: self, keyPath: \.revision) {
      enabled.store(isOn, ordering: .relaxed)
      state.withLock { $0.revision += 1 }
    }
  }

  enum SetResult: Equatable, Sendable {
    /// What's stored: nil when the key is at its default.
    case applied(TuneValue?)
    /// The wrong kind of value for the key.
    case refused
  }

  /// Sets `key` (nil resets it). A registered key takes only a value of its
  /// kind, clamped to its range.
  @discardableResult
  func set(_ key: String, to value: TuneValue?) -> SetResult {
    let started = TuningPerf.start()
    let result: SetResult = state.withLock { state in
      guard let value, let descriptor = state.descriptors[key] else { return .applied(value) }
      guard let valid = descriptor.accepting(value) else { return .refused }
      return .applied(descriptor.isDefault(valid) ? nil : valid)
    }
    guard case let .applied(stored) = result else { return .refused }
    // Unchanged: no redraw.
    guard state.withLock({ $0.overrides[key] != stored }) else { return result }
    var revision = 0
    registrar.withMutation(of: self, keyPath: \.revision) {
      state.withLock { state in
        state.overrides[key] = stored
        state.revision += 1
        revision = state.revision
        emit(.changed(key: key, value: stored), in: state)
      }
    }
    persist()
    if let started { TuningPerf.applied(started, keys: 1, revision: revision) }
    return result
  }

  func reset(_ key: String) {
    set(key, to: nil)
  }

  /// Sets several keys at once (nil resets one). They land in the same
  /// update, so views redraw once with all of them.
  func set(_ values: [String: TuneValue?]) {
    let started = TuningPerf.start()
    let changes = state.withLock { state in
      var changes: [String: TuneValue?] = [:]
      for (key, value) in values {
        var stored = value
        if let value, let descriptor = state.descriptors[key] {
          guard let valid = descriptor.accepting(value) else { continue }
          stored = descriptor.isDefault(valid) ? nil : valid
        }
        if state.overrides[key] != stored { changes.updateValue(stored, forKey: key) }
      }
      return changes
    }
    guard !changes.isEmpty else { return }
    var revision = 0
    registrar.withMutation(of: self, keyPath: \.revision) {
      state.withLock { state in
        for (key, value) in changes { state.overrides[key] = value }
        state.revision += 1
        revision = state.revision
        emit(.values(changes), in: state)
      }
    }
    persist()
    if let started { TuningPerf.applied(started, keys: changes.count, revision: revision) }
  }

  /// Applies the preset at `index` of the set registered as `key`.
  func applyPreset(_ key: String, at index: Int) {
    guard let presets = state.withLock({ $0.presets.first { $0.key == key } }) else { return }
    set(presets.changes(applying: index))
  }

  /// Resets every key, or those in `group`.
  func resetAll(group: String? = nil) {
    let keys = state.withLock { state in
      state.overrides.keys.filter { key in group.map { String(key.prefix { $0 != "." }) == $0 } ?? true }
    }
    takeRollUndo(group: group)
    set(Dictionary(uniqueKeysWithValues: keys.map { ($0, nil as TuneValue?) }))
  }

  // MARK: Randomizing (Dice) & Undo

  /// Whether `group` has a dice roll that can be undone.
  func canUndoRoll(group: String) -> Bool {
    registrar.access(self, keyPath: \.revision)
    return state.withLock { $0.lastRollBefore[group] != nil }
  }

  /// Every group whose last dice roll can be undone.
  var undoableRollGroups: [String] {
    registrar.access(self, keyPath: \.revision)
    return state.withLock { $0.lastRollBefore.keys.sorted() }
  }

  /// Rolls every registered tunable in `group` to a random value within its
  /// declared range (snapped to its step), as one undoable change.
  func randomize(group: String) {
    var generator = SystemRandomNumberGenerator()
    randomize(group: group, using: &generator)
  }

  func randomize(group: String, using generator: inout some RandomNumberGenerator) {
    let (descriptors, before) = state.withLock { state -> ([TunableDescriptor], [String: TuneValue?]) in
      let rows = state.order.compactMap { state.descriptors[$0] }.filter { $0.group == group }
      let snapshot = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, state.overrides[($0.key)]) })
      return (rows, snapshot)
    }
    guard !descriptors.isEmpty else { return }
    var rolled: [String: TuneValue?] = [:]
    for descriptor in descriptors {
      let value = descriptor.randomValue(using: &generator)
      rolled[descriptor.key] = descriptor.isDefault(value) ? nil : value
    }
    if rolled == before, let first = descriptors.first(where: \.hasMultipleValues) {
      let current = (before[first.key] ?? nil) ?? first.defaultValue
      let alternate = first.alternateValue(from: current, using: &generator)
      rolled[first.key] = first.isDefault(alternate) ? nil : alternate
    }
    recordRollUndo(group: group, before: before)
    set(rolled)
  }

  /// Restores `group` to the values it had before its last dice roll.
  func undoRoll(group: String) {
    guard let before = takeRollUndo(group: group) else { return }
    set(before)
  }

  private func recordRollUndo(group: String, before: [String: TuneValue?]) {
    registrar.withMutation(of: self, keyPath: \.revision) {
      state.withLock { state in
        let had = state.lastRollBefore[group] != nil
        state.lastRollBefore[group] = before
        state.revision += 1
        if !had { emit(.rollUndoGroups(state.lastRollBefore.keys.sorted()), in: state) }
      }
    }
  }

  @discardableResult
  private func takeRollUndo(group: String?) -> [String: TuneValue?]? {
    let hadUndo = state.withLock { state in
      group.map { state.lastRollBefore[$0] != nil } ?? !state.lastRollBefore.isEmpty
    }
    guard hadUndo else { return nil }
    var removed: [String: TuneValue?]?
    registrar.withMutation(of: self, keyPath: \.revision) {
      state.withLock { state in
        if let group { removed = state.lastRollBefore.removeValue(forKey: group) }
        else { state.lastRollBefore.removeAll() }
        state.revision += 1
        emit(.rollUndoGroups(state.lastRollBefore.keys.sorted()), in: state)
      }
    }
    return removed
  }

  // MARK: Listening

  func events() -> AsyncStream<TuningEvent> {
    let (stream, continuation) = AsyncStream<TuningEvent>.makeStream(bufferingPolicy: .unbounded)
    let id = UUID()
    state.withLock { $0.listeners[id] = continuation }
    continuation.onTermination = { [weak self] _ in
      self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
    }
    return stream
  }

  // MARK: Copy as Swift

  /// The changed values as Swift: each tunable's declaration with its tuned
  /// default (a spring's as one `TunableSpring`), and what it was.
  func swiftSnippet(group: String? = nil) -> String {
    let (descriptors, overrides) = state.withLock { state in
      (state.order.compactMap { state.descriptors[$0] }, state.overrides)
    }
    let byKey = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.key, $0) })
    var lines: [String] = []
    var handled: Set<String> = []
    for descriptor in descriptors where overrides[descriptor.key] != nil && !handled.contains(descriptor.key) {
      if let group, descriptor.group != group { continue }
      if let spring = Self.springBase(descriptor.key),
         let duration = byKey[spring + ".duration"], let bounce = byKey[spring + ".bounce"] {
        handled.formUnion([duration.key, bounce.key])
        let label = duration.label.hasSuffix(" duration") ? String(duration.label.dropLast(" duration".count)) : duration.label
        let tunedDuration = overrides[duration.key] ?? duration.defaultValue
        let tunedBounce = overrides[bounce.key] ?? bounce.defaultValue
        lines.append(
          "TunableSpring(\(Self.quoted(spring)), \(Self.quoted(label)), duration: \(duration.swiftLiteral(tunedDuration)), bounce: \(bounce.swiftLiteral(tunedBounce)))"
            + "  // was duration: \(duration.swiftLiteral(duration.defaultValue)), bounce: \(bounce.swiftLiteral(bounce.defaultValue))"
        )
        continue
      }
      handled.insert(descriptor.key)
      guard let tuned = overrides[descriptor.key] else { continue }
      var call = "Tunable<\(descriptor.swiftType)>(\(Self.quoted(descriptor.key)), \(Self.quoted(descriptor.label)), default: \(descriptor.swiftLiteral(tuned))"
      if let range = descriptor.range {
        call += ", in: \(TunableDescriptor.decimal(range.lowerBound))...\(TunableDescriptor.decimal(range.upperBound))"
      }
      if let step = descriptor.step { call += ", step: \(TunableDescriptor.decimal(step))" }
      lines.append(call + ")  // was \(descriptor.swiftLiteral(descriptor.defaultValue))")
    }
    return lines.joined(separator: "\n")
  }

  /// A compact human- and agent-readable block of changed values (`group`,
  /// `key = value` lines, and the app build) to paste into chat or the board.
  func valuesSnippet(group: String? = nil, appBuild: String? = nil) -> String {
    let (descriptors, overrides) = state.withLock { state in
      (state.order.compactMap { state.descriptors[$0] }, state.overrides)
    }
    var lines: [String] = []
    var groups: [String] = []
    for descriptor in descriptors {
      if let group, descriptor.group != group { continue }
      guard let tuned = overrides[descriptor.key] else { continue }
      if !groups.contains(descriptor.group) { groups.append(descriptor.group) }
      lines.append("\(descriptor.key) = \(descriptor.valueText(tuned))")
    }
    guard !lines.isEmpty else { return "" }
    let title = (group.map { [$0] } ?? groups).map(TuningTitle.format).joined(separator: ", ")
    let build = appBuild ?? self.appBuild
    return (["# Tuning · \(title) (\(build))"] + lines).joined(separator: "\n")
  }

  // MARK: Private

  private static func springBase(_ key: String) -> String? {
    for suffix in [".duration", ".bounce"] where key.hasSuffix(suffix) {
      return String(key.dropLast(suffix.count))
    }
    return nil
  }

  private static func quoted(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  /// Returns whether a saved override had to change, so the caller
  /// persists it once out of the lock.
  @discardableResult
  private func register(_ descriptor: TunableDescriptor, in current: inout State) -> Bool {
    current.descriptors[descriptor.key] = descriptor
    current.order.append(descriptor.key)
    emit(.registered(descriptor), in: current)
    // An override saved for another type or range (or a default since baked
    // to it) is made valid or dropped, and the Mac hears what's left.
    var sanitized = false
    if let stored = current.overrides[descriptor.key] {
      let valid = descriptor.accepting(stored).flatMap { descriptor.isDefault($0) ? nil : $0 }
      if valid != stored {
        current.overrides[descriptor.key] = valid
        emit(.changed(key: descriptor.key, value: valid), in: current)
        sanitized = true
      }
    }
    notifyCatalog(in: &current)
    return sanitized
  }

  /// Registration happens inside view bodies; tell the panel afterwards.
  private func notifyCatalog(in current: inout State) {
    guard !current.catalogNotificationPending else { return }
    current.catalogNotificationPending = true
    DispatchQueue.main.async { [self] in
      registrar.withMutation(of: self, keyPath: \.catalogRevision) {
        state.withLock { state in
          state.catalogRevision += 1
          state.catalogNotificationPending = false
        }
      }
    }
  }

  private func emit(_ event: TuningEvent, in state: State) {
    for continuation in state.listeners.values { continuation.yield(event) }
  }

  private func persist() {
    guard let defaults else { return }
    let overrides = state.withLock { $0.overrides }
    if overrides.isEmpty {
      defaults.removeObject(forKey: Self.storageKey)
    } else if let data = try? JSONEncoder().encode(overrides) {
      defaults.set(data, forKey: Self.storageKey)
    }
  }
}

/// Content-free timing for the opt-in native preset benchmark.
nonisolated enum TuningPerf {
  static let enabled: Bool = {
    #if DEBUG
    UserDefaults.standard.bool(forKey: "lab-tuning-perf")
    #else
    false
    #endif
  }()

  static func start() -> UInt64? { enabled ? DispatchTime.now().uptimeNanoseconds : nil }

  static func applied(_ start: UInt64?, keys: Int, revision: Int) {
    guard let start else { return }
    let end = DispatchTime.now().uptimeNanoseconds
    AppLog.app.info("tuning_perf apply keys=\(keys) revision=\(revision) us=\((end - start) / 1000) at=\(end)")
  }

  static func rendered(_ revision: Int) {
    AppLog.app.info("tuning_perf render revision=\(revision) at=\(DispatchTime.now().uptimeNanoseconds)")
  }
}

nonisolated extension TuningStore: DependencyKey {
  static let liveValue = TuningStore.shared
  static var testValue: TuningStore { TuningStore(defaults: nil) }
}

nonisolated extension DependencyValues {
  /// Reducers read tunables through this: `tuning.value(of: SomeTunables.thing)`.
  var tuning: TuningStore {
    get { self[TuningStore.self] }
    set { self[TuningStore.self] = newValue }
  }
}
