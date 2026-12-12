import CoreGraphics
import Foundation

/// The thinking levels a model offers, as the level panel and the meter's
/// slide step through them: the model's default first, then its variants lowest to
/// highest. A nil level is the default.
nonisolated struct ModelLevelScale: Equatable, Sendable {
  let levels: [String?]

  init(variants: [String]) {
    levels = [nil] + ModelVariant.sorted(variants.filter { $0 != "default" })
  }

  var count: Int { levels.count }
  /// A model without variants has only its default: nothing to change.
  var isAdjustable: Bool { levels.count > 1 }
  /// The variants alone, for the level bars.
  var variants: [String] { levels.compactMap(\.self) }

  /// A level's stop; the default, `"default"`, or a level the model no longer
  /// offers is the first.
  func index(of level: String?) -> Int {
    guard let level, level != "default" else { return 0 }
    return levels.firstIndex(of: level) ?? 0
  }

  func level(at index: Int) -> String? {
    levels[min(max(index, 0), levels.count - 1)]
  }

  /// One step up or down, stopping at the ends (VoiceOver's adjustable action).
  func stepped(from level: String?, by delta: Int) -> String? {
    self.level(at: index(of: level) + delta)
  }

  static func label(_ level: String?) -> String {
    guard let level, level != "default" else { return "Default" }
    return ModelVariant.label(level)
  }

  // MARK: Scrub

  /// Holding the meter and sliding: every `step` points from where the hold
  /// began is one level, rounded, kept within the scale.
  func scrubIndex(from start: Int, translation: CGFloat, step: CGFloat = ModelLevelScale.scrubStep) -> Int {
    let moved = Int((translation / step).rounded())
    return min(max(start + moved, 0), levels.count - 1)
  }

  static let scrubStep: CGFloat = 30
}

nonisolated extension OpenCodeModel {
  /// The level last picked for this model (`modelVariants`, by `id`), while
  /// the model still offers it; nil is its default.
  func savedLevel(in saved: [String: String]) -> String? {
    guard ModelLevelScale(variants: variants).isAdjustable,
          let level = saved[id], level != "default", variants.contains(level) else { return nil }
    return level
  }
}

nonisolated extension OpenCodeModelCatalog {
  /// The model a new session starts on, as the TUI picks it: the `model`
  /// the person's OpenCode config sets, else the most recent pick this
  /// catalog still offers (`recents`, `OpenCodeModel.id`), else the model of
  /// their last session here (`lastSession`, standing in for the recents the
  /// phone can't read from their computer), else the server's default (its
  /// newest model). Each at the level last picked for it; a configured model
  /// or the last session's without one takes its own variant. Nil when the
  /// server names none.
  func newSessionModel(levels: [String: String], recents: [String], lastSession: OpenCodeModelRef? = nil) -> OpenCodeModelRef? {
    if let configured = offered(configuredModel, levels: levels) { return configured }
    if let recent = recents.lazy.compactMap({ id in models.first { $0.id == id } }).first {
      return recent.ref(variant: recent.savedLevel(in: levels))
    }
    if let last = offered(lastSession, levels: levels) { return last }
    guard let model = defaultModel.map({ models.model(for: $0.ref) ?? $0 }) else { return nil }
    return model.ref(variant: model.savedLevel(in: levels))
  }

  /// `ref`'s model while the catalog offers it. A level picked by hand, the
  /// default included, wins over the ref's own variant.
  private func offered(_ ref: OpenCodeModelRef?, levels: [String: String]) -> OpenCodeModelRef? {
    guard let ref, let model = models.model(for: ref) else { return nil }
    let own = ref.variant.flatMap { model.variants.contains($0) ? $0 : nil }
    return model.ref(variant: levels[model.id] == nil ? own : model.savedLevel(in: levels))
  }
}

nonisolated extension [OpenCodeSession] {
  /// The model of the root session last updated, archived ones aside: what
  /// the person last worked with on this server.
  var lastUsedModel: OpenCodeModelRef? {
    lazy.filter { $0.parentID == nil && !$0.isArchived && $0.model != nil }
      .max { $0.updatedAt < $1.updatedAt }?.model
  }
}
