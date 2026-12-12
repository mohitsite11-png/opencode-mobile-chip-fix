import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The inline photo picker's continuous selection, mirrored onto composer
/// attachments. Every picked item gets a stable ID that becomes its image
/// attachment's or video upload's ID, so either side can remove the other:
/// deselecting removes the chip, and removing the chip deselects the item.
@MainActor @Observable
final class InlinePhotoSelection {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  struct Pick: Equatable {
    var item: PhotosPickerItem
    var id: UUID
    var isVideo: Bool
  }

  struct Change: Equatable {
    var added: [Pick] = []
    var removed: [UUID] = []
  }

  /// Bound to the picker. Ordered as the user tapped.
  var items: [PhotosPickerItem] = []

  @ObservationIgnored private var ids: [PhotosPickerItem: UUID] = [:]
  @ObservationIgnored private var reconciled: [PhotosPickerItem] = []
  /// IDs that have shown up as composer attachments at least once.
  @ObservationIgnored private var landed: Set<UUID> = []
  /// IDs deselected before their import finished; removed once they arrive.
  @ObservationIgnored private var unlandedRemovals: Set<UUID> = []

  var selectedImages: [Pick] {
    items.compactMap(pick).filter { !$0.isVideo }
  }

  /// What changed since the last call, in tap order.
  func reconcile() -> Change {
    var change = Change()
    let current = Set(items)
    for item in reconciled where !current.contains(item) {
      if let id = ids.removeValue(forKey: item) {
        if landed.remove(id) == nil { unlandedRemovals.insert(id) }
        change.removed.append(id)
      }
    }
    let previous = Set(reconciled)
    for item in items where !previous.contains(item) {
      let id = UUID()
      ids[item] = id
      change.added.append(Pick(item: item, id: id, isVideo: Self.isVideo(item)))
    }
    reconciled = items
    return change
  }

  /// Deselects items whose attachment was removed in the composer (or sent).
  /// Items still importing are kept: their attachment hasn't landed yet.
  /// Returns attachments whose item was deselected before they landed; the
  /// composer removes those.
  func attachmentsChanged(present: Set<UUID>) -> [UUID] {
    let selected = Set(ids.values)
    landed.formUnion(selected.intersection(present))
    let gone = Set(ids.filter { landed.contains($0.value) && !present.contains($0.value) }.keys)
    if !gone.isEmpty { items.removeAll(where: gone.contains) }
    let orphans = unlandedRemovals.intersection(present)
    unlandedRemovals.subtract(orphans)
    return Array(orphans)
  }

  /// Deselects items whose import failed, so the picker never shows a
  /// selection that has no chip.
  func drop(_ failed: Set<UUID>) {
    guard !failed.isEmpty else { return }
    items.removeAll { ids[$0].map(failed.contains) == true }
  }

  private func pick(_ item: PhotosPickerItem) -> Pick? {
    ids[item].map { Pick(item: item, id: $0, isVideo: Self.isVideo(item)) }
  }

  static func isVideo(_ item: PhotosPickerItem) -> Bool {
    item.supportedContentTypes.contains { $0.conforms(to: .movie) }
  }
}
