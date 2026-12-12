import Foundation
import Sharing

/// Which models one server's pickers list (Hide Unused Models, OC-510).
/// Kept on this iPhone, per server. Hidden providers hide all their models;
/// otherwise **Hide** lists every model but `hiddenModelIDs`, and **Only
/// Show** lists just `shownModelIDs`. Each list is kept when switching, so
/// trying the other choice loses nothing.
nonisolated struct ModelVisibility: Codable, Equatable, Sendable {
  enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
    case hide, onlyShow

    var id: String { rawValue }

    var title: String {
      switch self {
      case .hide: "Hide Selected"
      case .onlyShow: "Only Show Selected"
      }
    }
  }

  var mode: Mode = .hide
  var hiddenProviderIDs: Set<String> = []
  var hiddenModelIDs: Set<String> = []
  var shownModelIDs: Set<String> = []

  /// Only Show lists just the chosen models `catalog` still offers; with
  /// none of them left (nothing chosen yet, or only models the server has
  /// since dropped) it lists everything, so stale choices never empty the
  /// picker.
  func isVisible(_ model: OpenCodeModel, in catalog: [OpenCodeModel]) -> Bool {
    isVisible(model, liveShownIDs: liveShownIDs(in: catalog))
  }

  private func isVisible(_ model: OpenCodeModel, liveShownIDs: Set<String>) -> Bool {
    guard !hiddenProviderIDs.contains(model.providerID) else { return false }
    switch mode {
    case .hide: return !hiddenModelIDs.contains(model.id)
    case .onlyShow: return liveShownIDs.isEmpty || liveShownIDs.contains(model.id)
    }
  }

  private func liveShownIDs(in catalog: [OpenCodeModel]) -> Set<String> {
    shownModelIDs.intersection(catalog.map(\.id))
  }

  /// Model and provider IDs this choice names that `catalog` no longer
  /// offers. Settings lists them so they can be forgotten.
  func staleEntries(in catalog: [OpenCodeModel]) -> StaleEntries {
    let modelIDs = Set(catalog.map(\.id))
    let providerIDs = Set(catalog.map(\.providerID))
    return StaleEntries(
      providerIDs: hiddenProviderIDs.subtracting(providerIDs),
      modelIDs: hiddenModelIDs.union(shownModelIDs).subtracting(modelIDs)
    )
  }

  mutating func forget(_ stale: StaleEntries) {
    hiddenProviderIDs.subtract(stale.providerIDs)
    hiddenModelIDs.subtract(stale.modelIDs)
    shownModelIDs.subtract(stale.modelIDs)
  }

  struct StaleEntries: Equatable, Sendable {
    var providerIDs: Set<String> = []
    var modelIDs: Set<String> = []

    var isEmpty: Bool { providerIDs.isEmpty && modelIDs.isEmpty }
    /// Sorted for display: providers first, then models.
    var all: [String] { providerIDs.sorted() + modelIDs.sorted() }
  }

  /// Whether the model's own switch is on, whatever its provider's.
  func isModelOn(_ model: OpenCodeModel) -> Bool {
    switch mode {
    case .hide: !hiddenModelIDs.contains(model.id)
    case .onlyShow: shownModelIDs.contains(model.id)
    }
  }

  mutating func setModel(_ model: OpenCodeModel, on: Bool) {
    switch mode {
    case .hide:
      if on { hiddenModelIDs.remove(model.id) } else { hiddenModelIDs.insert(model.id) }
    case .onlyShow:
      if on { shownModelIDs.insert(model.id) } else { shownModelIDs.remove(model.id) }
    }
  }

  mutating func setProvider(_ providerID: String, shown: Bool) {
    if shown { hiddenProviderIDs.remove(providerID) } else { hiddenProviderIDs.insert(providerID) }
  }

  /// `models` as the picker lists them, keeping the current model so its
  /// checkmark never vanishes.
  func visible(_ models: [OpenCodeModel], keeping currentID: String?) -> [OpenCodeModel] {
    let live = liveShownIDs(in: models)
    return models.filter { isVisible($0, liveShownIDs: live) || $0.id == currentID }
  }
}

extension SharedKey where Self == FileStorageKey<[String: ModelVisibility]>.Default {
  /// Each saved server's model visibility, keyed by its persistence ID.
  static var modelVisibilityByServer: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "model-visibility.json")), default: [:]]
  }
}
