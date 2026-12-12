import CoreGraphics
import SwiftUI

/// A visual or motion value to dial in live (Settings → Diagnostics →
/// Developer Mode → Tuning). Declare it once, where it's used, in a
/// `nonisolated enum` named for its feature, and read `.value`:
///
///     nonisolated enum DrawerTunables {
///       static let recedeScale = Tunable<CGFloat>("drawer.depth.recedeScale", "List recede scale", default: 0.96, in: 0.85...1)
///     }
///     let scale = DrawerTunables.recedeScale.value
///
/// While tuning is off, `value` is the default after one atomic load. On, it's
/// the phone's override (from the panel, the Mac's tune page, or
/// `bun scripts/tune.ts set …`), and SwiftUI bodies that read it redraw when
/// it changes. The key's first segment is its group in the panel. Keep the
/// call on one line in this form: `bun scripts/tune.ts bake` rewrites the
/// `default:` literal with the tuned value.
nonisolated struct Tunable<Value: TunableValue>: Sendable {
  let key: String
  let label: String
  let defaultValue: Value
  let range: ClosedRange<Double>?
  let step: Double?

  init(_ key: String, _ label: String, default defaultValue: Value, in range: ClosedRange<Double>? = nil, step: Double? = nil) {
    self.key = key
    self.label = label
    self.defaultValue = defaultValue
    self.range = range
    self.step = step
  }

  var value: Value { TuningStore.shared.value(of: self) }

  var descriptor: TunableDescriptor {
    TunableDescriptor(
      key: key,
      label: label,
      kind: Value.kind,
      swiftType: Value.swiftType,
      defaultValue: defaultValue.tuneValue,
      range: range,
      step: step,
      choices: Value.choices
    )
  }
}

/// A spring in SwiftUI's terms (duration and bounce), tuned as two numbers:
/// `<key>.duration` and `<key>.bounce`.
nonisolated struct TunableSpring: Sendable {
  let duration: Tunable<Double>
  let bounce: Tunable<Double>

  init(_ key: String, _ label: String, duration: Double, bounce: Double) {
    self.duration = Tunable("\(key).duration", "\(label) duration", default: duration, in: 0.05...2, step: 0.01)
    self.bounce = Tunable("\(key).bounce", "\(label) bounce", default: bounce, in: -0.5...0.9, step: 0.01)
  }

  var spring: Spring { Spring(duration: duration.value, bounce: bounce.value) }
  var animation: Animation { .spring(duration: duration.value, bounce: bounce.value) }
}

/// Turns a camelCase identifier segment into Title Case words:
/// `"catchUp"` reads `"Catch Up"`.
nonisolated enum TuningTitle {
  static func format(_ segment: String) -> String {
    var words = ""
    for character in segment {
      if character.isUppercase, !words.isEmpty { words.append(" ") }
      words.append(character)
    }
    return words.prefix(1).uppercased() + words.dropFirst()
  }
}

/// A screen, for the tuning panel: it lists only the groups (a key's first
/// segment) registered for what's on screen. A screen names itself with
/// `.tuningContext(_:)`; a context's groups default to its own id, so
/// `TuningContext("catchUp")` shows `catchUp.*` knobs. Declare new ones
/// anywhere:
///
///     extension TuningContext {
///       static let voice = TuningContext("voice", groups: ["voice", "scope"])
///     }
nonisolated struct TuningContext: Hashable, Codable, Sendable {
  let id: String
  let label: String?
  let groups: [String]

  init(_ id: String, label: String? = nil, groups: [String]? = nil) {
    self.id = id
    self.label = label
    self.groups = groups ?? [id]
  }

  var displayTitle: String { label ?? TuningTitle.format(id) }

  /// Its groups, then the global ones every screen lists
  /// (`TuningPanelGroups.globalGroups`).
  var panelGroups: [String] {
    groups + TuningPanelGroups.globalGroups.filter { !groups.contains($0) }
  }

  /// This context as the panel shows it, for the Mac's page.
  var withGlobalGroups: TuningContext {
    TuningContext(id, label: label, groups: panelGroups)
  }

  static let session = TuningContext("session", groups: ["session", "motion", "composer", "modelPicker", "projectPicker", "call", "transcript", "numbers", "launch", "mark"])
  static let motion = TuningContext("motion")
  static let drawer = TuningContext("drawer")
  static let catchUp = TuningContext("catchUp")
  static let settings = TuningContext("settings")
  static let transcriptPlayground = TuningContext("transcriptPlayground", label: "Transcript", groups: ["transcript", "session", "composer", "launch"])
  static let sessionListPlayground = TuningContext("sessionListPlayground", label: "Session List", groups: ["drawer", "catchUp", "launch"])
  static let catchUpPlayground = TuningContext("catchUpPlayground", label: "Catch Up", groups: ["catchUp", "drawer"])
  static let composerPlayground = TuningContext("composerPlayground", label: "Composer", groups: ["launch", "composer", "modelPicker", "projectPicker", "drawer", "transcript", "call"])
  static let motionPlayground = TuningContext("motionPlayground", label: "Motion", groups: ["motion"])
}

extension EnvironmentValues {
  /// True inside an active tuning playground, so embedded app views don't
  /// overwrite the underlying screen's `TuningContext`.
  @Entry var isTuningPlayground = false
}

private struct TuningContextModifier: ViewModifier {
  let context: TuningContext
  @Environment(\.isTuningPlayground) private var isTuningPlayground

  func body(content: Content) -> some View {
    content.onChange(of: context, initial: true) { _, context in
      guard !isTuningPlayground else { return }
      TuningStore.shared.setContext(context)
    }
  }
}

extension View {
  /// Names what's on screen for the tuning panel, which lists only this
  /// context's groups (unless All is on).
  func tuningContext(_ context: TuningContext) -> some View {
    modifier(TuningContextModifier(context: context))
  }
}

/// What a tunable holds on the wire and in storage.
nonisolated enum TuneValue: Codable, Equatable, Hashable, Sendable {
  case number(Double)
  case bool(Bool)
  case choice(String)

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let bool = try? container.decode(Bool.self) {
      self = .bool(bool)
    } else if let number = try? container.decode(Double.self) {
      self = .number(number)
    } else {
      self = .choice(try container.decode(String.self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case let .number(number): try container.encode(number)
    case let .bool(bool): try container.encode(bool)
    case let .choice(choice): try container.encode(choice)
    }
  }
}

nonisolated enum TuneKind: String, Codable, Sendable {
  case number, bool, choice
}

/// A tunable's metadata: what the panel, the tune page, and the CLI show.
nonisolated struct TunableDescriptor: Codable, Equatable, Hashable, Sendable {
  var key: String
  var label: String
  var kind: TuneKind
  var swiftType: String
  var defaultValue: TuneValue
  var range: ClosedRange<Double>?
  var step: Double?
  var choices: [String]?

  /// The key's first segment: "drawer.edge.blurRadius" is in "drawer".
  var group: String { String(key.prefix { $0 != "." }) }

  /// `value` made valid for this tunable: numbers clamped to the range and
  /// whole for whole types, choices one of the cases. Nil when the kind is
  /// wrong.
  func accepting(_ value: TuneValue) -> TuneValue? {
    switch (kind, value) {
    case (.number, .number(var number)):
      guard number.isFinite else { return nil }
      if let range { number = min(max(number, range.lowerBound), range.upperBound) }
      // A slider's 0.05 + 25 × 0.01 is 0.30000000000000004: keep it 0.3.
      number = swiftType == "Int" ? number.rounded() : (number * 1e9).rounded() / 1e9
      return .number(number)
    case (.bool, .bool):
      return value
    case let (.choice, .choice(choice)):
      return choices?.contains(choice) == true ? value : nil
    default:
      return nil
    }
  }

  func isDefault(_ value: TuneValue) -> Bool {
    TuningPresets.same(value, defaultValue)
  }

  /// The value as a Swift literal for this type.
  func swiftLiteral(_ value: TuneValue) -> String {
    if case let .choice(choice) = value { return ".\(choice)" }
    return valueText(value)
  }

  /// The value as `tune.ts set` and `Copy Values` write it: numbers,
  /// `true`/`false`, or the choice's raw name.
  func valueText(_ value: TuneValue) -> String {
    switch value {
    case let .number(number):
      if swiftType == "Int" { return String(Int(number.rounded())) }
      return TunableDescriptor.decimal(number)
    case let .bool(bool):
      return bool ? "true" : "false"
    case let .choice(choice):
      return choice
    }
  }

  /// The declared range, or a sensible span around the default when none was declared.
  var effectiveRange: ClosedRange<Double> {
    if let range { return range }
    guard case let .number(fallback) = defaultValue else { return 0...1 }
    if fallback == 0 { return 0...1 }
    return min(0, fallback * 2)...max(1, fallback * 2)
  }

  /// Discrete step grid (`0...count`) for integer or stepped numeric tunables,
  /// or `nil` when continuous. `count` is negative when no integer fits in `bounds`.
  private var steppedGrid: (count: Int, valueAt: (Int) -> Double)? {
    let bounds = effectiveRange
    if swiftType == "Int" {
      let stepSize = max(1, Int((step ?? 1).rounded()))
      let low = Int(bounds.lowerBound.rounded(.up))
      let high = Int(bounds.upperBound.rounded(.down))
      guard high >= low else { return (-1, { _ in bounds.lowerBound }) }
      return (max(0, (high - low) / stepSize), { Double(low + $0 * stepSize) })
    }
    if let step, step > 0 {
      let count = max(0, Int(((bounds.upperBound - bounds.lowerBound) / step + 1e-9).rounded(.down)))
      return (count, { min(bounds.lowerBound + Double($0) * step, bounds.upperBound) })
    }
    return nil
  }

  /// Whether this tunable has more than one valid value.
  var hasMultipleValues: Bool {
    switch kind {
    case .number:
      let bounds = effectiveRange
      guard bounds.upperBound > bounds.lowerBound else { return false }
      return steppedGrid.map { $0.count > 0 } ?? true
    case .bool:
      return true
    case .choice:
      return (choices?.count ?? 0) > 1
    }
  }

  /// A random valid value within `range`, snapped to `step` (or a random
  /// choice for enums and booleans).
  func randomValue(using generator: inout some RandomNumberGenerator) -> TuneValue {
    switch kind {
    case .number:
      let bounds = effectiveRange
      guard bounds.upperBound > bounds.lowerBound else {
        return accepting(.number(bounds.lowerBound)) ?? defaultValue
      }
      if let grid = steppedGrid {
        guard grid.count >= 0 else { return accepting(.number(bounds.lowerBound)) ?? defaultValue }
        let index = Int.random(in: 0...grid.count, using: &generator)
        return accepting(.number(grid.valueAt(index))) ?? defaultValue
      }
      let raw = Double.random(in: bounds, using: &generator)
      let rounded = (raw * 100).rounded() / 100
      return accepting(.number(rounded)) ?? defaultValue
    case .bool:
      return .bool(Bool.random(using: &generator))
    case .choice:
      guard let choices, !choices.isEmpty else { return defaultValue }
      return .choice(choices.randomElement(using: &generator)!)
    }
  }

  /// A valid value different from `current` when possible, so rolling a
  /// group never lands on the exact same values it started with.
  func alternateValue(from current: TuneValue, using generator: inout some RandomNumberGenerator) -> TuneValue {
    guard hasMultipleValues else { return current }
    switch (kind, current) {
    case let (.bool, .bool(flag)):
      return .bool(!flag)
    case let (.choice, .choice(choice)):
      let others = (choices ?? []).filter { $0 != choice }
      return others.randomElement(using: &generator).map(TuneValue.choice) ?? current
    case (.number, _):
      for _ in 0..<16 {
        let candidate = randomValue(using: &generator)
        if !TuningPresets.same(candidate, current) { return candidate }
      }
      let bounds = effectiveRange
      let (first, last) = steppedGrid.map { ($0.valueAt(0), $0.valueAt($0.count)) }
        ?? (bounds.lowerBound, bounds.upperBound)
      let fallback = TuningPresets.same(current, .number(last)) ? first : last
      return accepting(.number(fallback)) ?? current
    default:
      return randomValue(using: &generator)
    }
  }

  /// Shortest form that reads back as the same number to 4 places: 28, 0.7, 0.3125.
  static func decimal(_ number: Double) -> String {
    let rounded = (number * 10_000).rounded() / 10_000
    if rounded == rounded.rounded(), abs(rounded) < 1e15 { return String(Int(rounded)) }
    var text = String(format: "%.4f", rounded)
    while text.hasSuffix("0") { text.removeLast() }
    return text
  }

  private enum CodingKeys: String, CodingKey {
    case key, label, kind, swiftType, defaultValue = "default", min, max, step, choices, group
  }

  init(key: String, label: String, kind: TuneKind, swiftType: String, defaultValue: TuneValue,
       range: ClosedRange<Double>?, step: Double?, choices: [String]?) {
    self.key = key
    self.label = label
    self.kind = kind
    self.swiftType = swiftType
    self.defaultValue = defaultValue
    self.range = range
    self.step = step
    self.choices = choices
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    key = try container.decode(String.self, forKey: .key)
    label = try container.decode(String.self, forKey: .label)
    kind = try container.decode(TuneKind.self, forKey: .kind)
    swiftType = try container.decode(String.self, forKey: .swiftType)
    defaultValue = try container.decode(TuneValue.self, forKey: .defaultValue)
    if let low = try container.decodeIfPresent(Double.self, forKey: .min),
       let high = try container.decodeIfPresent(Double.self, forKey: .max), low <= high {
      range = low...high
    } else {
      range = nil
    }
    step = try container.decodeIfPresent(Double.self, forKey: .step)
    choices = try container.decodeIfPresent([String].self, forKey: .choices)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(key, forKey: .key)
    try container.encode(label, forKey: .label)
    try container.encode(kind, forKey: .kind)
    try container.encode(swiftType, forKey: .swiftType)
    try container.encode(defaultValue, forKey: .defaultValue)
    try container.encodeIfPresent(range?.lowerBound, forKey: .min)
    try container.encodeIfPresent(range?.upperBound, forKey: .max)
    try container.encodeIfPresent(step, forKey: .step)
    try container.encodeIfPresent(choices, forKey: .choices)
    try container.encode(group, forKey: .group)
  }
}

/// A type a `Tunable` can hold.
nonisolated protocol TunableValue: Sendable, Equatable {
  static var kind: TuneKind { get }
  static var swiftType: String { get }
  static var choices: [String]? { get }
  var tuneValue: TuneValue { get }
  init?(tuneValue: TuneValue)
}

nonisolated extension TunableValue {
  static var choices: [String]? { nil }
}

nonisolated extension Double: TunableValue {
  static var kind: TuneKind { .number }
  static var swiftType: String { "Double" }
  var tuneValue: TuneValue { .number(self) }
  init?(tuneValue: TuneValue) {
    guard case let .number(number) = tuneValue else { return nil }
    self = number
  }
}

nonisolated extension CGFloat: TunableValue {
  static var kind: TuneKind { .number }
  static var swiftType: String { "CGFloat" }
  var tuneValue: TuneValue { .number(Double(self)) }
  init?(tuneValue: TuneValue) {
    guard case let .number(number) = tuneValue else { return nil }
    self = CGFloat(number)
  }
}

nonisolated extension Int: TunableValue {
  static var kind: TuneKind { .number }
  static var swiftType: String { "Int" }
  var tuneValue: TuneValue { .number(Double(self)) }
  init?(tuneValue: TuneValue) {
    guard case let .number(number) = tuneValue, number.isFinite else { return nil }
    self = Int(number.rounded())
  }
}

nonisolated extension Bool: TunableValue {
  static var kind: TuneKind { .bool }
  static var swiftType: String { "Bool" }
  var tuneValue: TuneValue { .bool(self) }
  init?(tuneValue: TuneValue) {
    guard case let .bool(bool) = tuneValue else { return nil }
    self = bool
  }
}

/// A string enum as a tunable: `enum EdgeStyle: String, TunableChoice { case soft, hard }`.
nonisolated protocol TunableChoice: TunableValue, CaseIterable, RawRepresentable where RawValue == String {}

nonisolated extension TunableChoice {
  static var kind: TuneKind { .choice }
  static var swiftType: String { String(describing: Self.self) }
  static var choices: [String]? { allCases.map(\.rawValue) }
  var tuneValue: TuneValue { .choice(rawValue) }
  init?(tuneValue: TuneValue) {
    guard case let .choice(choice) = tuneValue else { return nil }
    self.init(rawValue: choice)
  }
}

/// One tunable's value in a `TuningPreset`: `DrawerTunables.rowHeight.preset(40)`.
nonisolated struct TunablePresetValue: Sendable, Equatable, Hashable {
  let descriptor: TunableDescriptor
  let value: TuneValue

  var key: String { descriptor.key }
}

nonisolated extension Tunable {
  /// This tunable at `value`, in a preset.
  func preset(_ value: Value) -> TunablePresetValue {
    TunablePresetValue(descriptor: descriptor, value: value.tuneValue)
  }
}

/// A named variant: the values it sets. A key it doesn't name is at its
/// default while it's applied.
nonisolated struct TuningPreset: Sendable, Equatable, Hashable {
  let name: String
  let values: [TunablePresetValue]

  init(_ name: String, _ values: TunablePresetValue...) {
    self.name = name
    self.values = values
  }
}

/// Variants of a set of tunables, picked by number in the tuning panel. The
/// first is usually what shipped (no values: every default). Applying one
/// sets every key any of them names, to its value or else its default, so
/// switching never leaves another's values behind; keys none of them names
/// are left alone. Declare them beside their tunables and register them
/// where those are read (which lists every tunable they name, too):
///
///     static let spacing = TuningPresets("drawer.spacing", "Spacing", [
///       TuningPreset("Today"),
///       TuningPreset("Compact", rowHeight.preset(40), rowGap.preset(0)),
///     ])
///     TuningStore.shared.register(DrawerTunables.spacing)
nonisolated struct TuningPresets: Sendable, Equatable, Hashable {
  /// Its first segment is the panel group it shows in.
  let key: String
  let label: String
  let presets: [TuningPreset]
  /// Extra tunables in the same family that every preset keeps at their
  /// default (and applying a preset resets if tweaked).
  let resetting: [TunableDescriptor]

  init(_ key: String, _ label: String, resetting: [TunableDescriptor] = [], _ presets: [TuningPreset]) {
    self.key = key
    self.label = label
    self.resetting = resetting
    self.presets = presets
  }

  var group: String { String(key.prefix { $0 != "." }) }

  /// Every tunable a preset names (or resets): in the order the fullest preset
  /// names them, then any the others add.
  var descriptors: [TunableDescriptor] {
    var descriptors: [TunableDescriptor] = []
    let fullestFirst = presets.enumerated().sorted { ($0.element.values.count, -$0.offset) > ($1.element.values.count, -$1.offset) }
    for value in fullestFirst.flatMap(\.element.values) where !descriptors.contains(where: { $0.key == value.key }) {
      descriptors.append(value.descriptor)
    }
    for descriptor in resetting where !descriptors.contains(where: { $0.key == descriptor.key }) {
      descriptors.append(descriptor)
    }
    return descriptors
  }

  var keys: [String] { descriptors.map(\.key) }

  /// What applying `index` sets each key to: nil is its default.
  func changes(applying index: Int) -> [String: TuneValue?] {
    guard presets.indices.contains(index) else { return [:] }
    let named = Dictionary(presets[index].values.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
    return Dictionary(uniqueKeysWithValues: keys.map { key in (key, named[key]) })
  }

  /// The preset these values match, if any: each key's override (absent is
  /// its default) against the preset's.
  func matching(_ overrides: [String: TuneValue]) -> Int? {
    let descriptors = descriptors
    return presets.indices.first { index in
      let changes = changes(applying: index)
      return descriptors.allSatisfy { descriptor in
        let current = overrides[descriptor.key] ?? descriptor.defaultValue
        let wanted = (changes[descriptor.key] ?? nil) ?? descriptor.defaultValue
        return Self.same(current, wanted)
      }
    }
  }

  static func same(_ a: TuneValue, _ b: TuneValue) -> Bool {
    if case let .number(x) = a, case let .number(y) = b { return abs(x - y) < 1e-9 }
    return a == b
  }
}
