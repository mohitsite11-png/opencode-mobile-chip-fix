import Foundation
import Sharing

/// Labels only: remembered names never make an unavailable model selectable or
/// supply stale capabilities. Provider/catalog identity remains authoritative.
nonisolated struct ModelDisplayNames: Codable, Equatable, Sendable {
  struct Entry: Codable, Hashable, Sendable {
    var providerID: String
    var key: String
    var modelID: String
    var name: String
  }

  var entries: [Entry] = []

  init(models: [OpenCodeModel] = []) {
    remember(models)
  }

  mutating func remember(_ models: [OpenCodeModel]) {
    let incoming = models.compactMap { model -> Entry? in
      guard Self.usable(model.name, key: model.key, modelID: model.modelID) else { return nil }
      return Entry(providerID: model.providerID, key: model.key, modelID: model.modelID, name: model.name)
    }
    let ids = Set(incoming.map { "\($0.providerID)/\($0.key)" })
    // Catalogue order varies by directory. Identical labels need neither an
    // LRU reshuffle nor a shared-file write.
    let existing = Set(entries)
    if entries.count <= 1024, incoming.allSatisfy(existing.contains) { return }
    entries = Array((incoming + entries.filter { !ids.contains("\($0.providerID)/\($0.key)") }).prefix(1024))
  }

  func name(for ref: OpenCodeModelRef) -> String? {
    entries.first { $0.providerID == ref.providerID && $0.key == ref.id }?.name
  }

  /// A provider may disappear while history still names it. Borrow only a name
  /// all matching entries agree on; never borrow their routing or capabilities.
  func unambiguousName(for ref: OpenCodeModelRef) -> String? {
    // Fast/Ultrafast entries share an API modelID with the base model but
    // have distinct catalogue keys. They cannot name a base-model ref.
    let names = Set(entries.filter { $0.key == ref.id }.map(\.name))
    return names.count == 1 ? names.first : nil
  }

  static func usable(_ name: String, key: String, modelID: String) -> Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name != key && name != modelID
  }

  /// Last resort for a ref never seen in a catalogue. Keep numeric version
  /// components together, but don't turn a dated snapshot into a version.
  static func prettify(_ id: String) -> String {
    let leaf = id.split(separator: "/").last.map(String.init) ?? id
    let words = leaf.replacingOccurrences(of: #"(?<=\d)-(?=\d(?:\D|$))"#, with: ".", options: .regularExpression)
      .split(whereSeparator: { $0 == "-" || $0 == "_" })
    return words.map { word in
      switch word.lowercased() {
      case "gpt": "GPT"
      case "openai": "OpenAI"
      default: word.prefix(1).uppercased() + word.dropFirst()
      }
    }.joined(separator: " ")
  }
}

extension SharedReaderKey where Self == BackgroundFileStorageKey<[String: ModelDisplayNames]>.Default {
  /// Written off the main actor: a new catalogue lands while One Picker opens.
  static var modelDisplayNamesByServer: Self {
    Self[BackgroundFileStorageKey(.documentsDirectory.appending(component: "model-display-names.json")), default: [:]]
  }
}
