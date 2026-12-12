import ComposableArchitecture
import Foundation

/// The model list's sections (D-20 round 7, its list from round 6 option 1):
/// Favorites, then one section per provider, as the TUI and desktop app group
/// them. A model several providers offer is listed under each, so the row you
/// tap is the provider. Searching drops Favorites and matches names and
/// providers.
nonisolated struct ModelPickerSection: Equatable, Identifiable, Sendable {
  enum Kind: Equatable, Sendable {
    case favorites
    case recent
    case allModels
    case searchResults
    case provider(String)
  }

  var kind: Kind
  var models: [OpenCodeModel]

  var id: String {
    switch kind {
    case .favorites: "favorites"
    case .recent: "recent"
    case .allModels: "all"
    case .searchResults: "search"
    case let .provider(id): "provider-\(id)"
    }
  }

  var title: String {
    switch kind {
    case .favorites: "Favorites"
    case .recent: "Recent"
    case .allModels: "All Models"
    case .searchResults: ""
    case let .provider(id): ModelProviderGroup.title(for: id)
    }
  }

  /// `recents` (most recent first) adds a Recent section of up to
  /// `recentLimit` models after Favorites, leaving out favorites (New Model
  /// Picker, OC-469). Searching drops both.
  static func sections(
    models: [OpenCodeModel],
    favorites: Set<String>,
    filter: String = "",
    recents: [String] = [],
    recentLimit: Int = 0
  ) -> [ModelPickerSection] {
    let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    // Searching, providers come in the order of their best match.
    let shown = ModelSearch.rank(models, query: needle, favorites: favorites)
    var sections: [ModelPickerSection] = []
    if needle.isEmpty {
      let favored = shown.filter { favorites.contains($0.id) }
      if !favored.isEmpty { sections.append(ModelPickerSection(kind: .favorites, models: favored)) }
      let byID = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let recent = recents.lazy
        .filter { !favorites.contains($0) }
        .compactMap { byID[$0] }
        .prefix(max(recentLimit, 0))
      if !recent.isEmpty { sections.append(ModelPickerSection(kind: .recent, models: Array(recent))) }
    }
    // Providers in the order the server lists them.
    var order: [String] = []
    var byProvider: [String: [OpenCodeModel]] = [:]
    for model in shown {
      if byProvider[model.providerID] == nil { order.append(model.providerID) }
      byProvider[model.providerID, default: []].append(model)
    }
    sections += order.map { ModelPickerSection(kind: .provider($0), models: byProvider[$0] ?? []) }
    return sections
  }
}

/// How both model pickers search (OC-331), like the TUI's: the query's words,
/// in any order, must each match the model's name or ID or its provider's name
/// or ID, so "opencode" lists that provider's models, "son 4.5" finds Claude
/// Sonnet 4.5 and "anthropic opus" Anthropic's Opus models. A word matches a
/// whole word best, then the start of one, then a version part ("5" in 4.5),
/// then anywhere inside one; three letters or more may also skip letters
/// inside a word of the name ("snt" for Sonnet). Numbers match only where a
/// number starts, so "4.5" never matches a date in an ID. Results run best
/// match first, then favorites, then the server's order.
nonisolated enum ModelSearch {
  private static let levelSynonyms: [String: String] = [
    "off": "none",
    "none": "none",
    "minimal": "minimal",
    "min": "minimal",
    "low": "low",
    "medium": "medium",
    "med": "medium",
    "high": "high",
    "xhigh": "xhigh",
    "max": "max",
    "maximum": "max",
    "ultra": "ultra",
    "default": "default",
  ]

  /// Splits out a reasoning level word when paired with model search terms
  /// (`"argon high"` → `(["argon"], "high")`, `"sonnet extra high"` → `(["sonnet"], "xhigh")`).
  static func parseLevelQuery(_ query: String) -> (terms: [String], level: String?) {
    let raw = normalize(query).split(separator: " ").map(String.init)
    guard raw.count > 1 else { return (raw, nil) }
    var terms: [String] = []
    var level: String? = nil
    var index = 0
    while index < raw.count {
      let word = raw[index]
      let next = index + 1 < raw.count ? raw[index + 1] : nil
      if level == nil, word == "extra", next == "high", raw.count > 2 {
        level = "xhigh"
        index += 2
        continue
      }
      if level == nil,
         let mapped = levelSynonyms[word],
         raw.enumerated().contains(where: { $0.offset != index && levelSynonyms[$0.element] == nil }) {
        level = mapped
        index += 1
        continue
      }
      terms.append(word)
      index += 1
    }
    return (terms, level)
  }

  /// Resolves a parsed level word against the variants `model` actually offers;
  /// `"default"` resolves to `nil` (the model's default level).
  static func resolveVariant(_ requested: String, for model: OpenCodeModel) -> String? {
    if requested == "default" { return nil }
    let sorted = ModelVariant.sorted(model.variants.filter { $0 != "default" })
    guard !sorted.isEmpty else { return nil }
    if let exact = sorted.first(where: { $0.caseInsensitiveCompare(requested) == .orderedSame }) {
      return exact
    }
    return switch requested.lowercased() {
    case "max", "ultra", "xhigh":
      sorted.last
    case "none", "minimal", "low":
      sorted.first
    case "medium":
      sorted[sorted.count / 2]
    default:
      sorted.last
    }
  }

  /// Top match for Return in the search field, plus any explicit level parsed
  /// from the query (`"argon high"` → Gemini 4 Argon at High).
  static func resolvePick(
    _ models: [OpenCodeModel],
    query: String,
    favorites: Set<String> = [],
    recents: [String] = []
  ) -> (model: OpenCodeModel, variant: String?, hasExplicitLevel: Bool)? {
    let ranked = rank(models, query: query, favorites: favorites, recents: recents, parseLevel: true)
    guard let top = ranked.first else { return nil }
    let parsed = parseLevelQuery(query)
    if let requested = parsed.level {
      return (top, resolveVariant(requested, for: top), true)
    }
    return (top, nil, false)
  }

  /// `parseLevel` (One Picker only) also scores the query
  /// without a level word, favouring models that offer that level.
  static func rank(
    _ models: [OpenCodeModel],
    query: String,
    favorites: Set<String> = [],
    recents: [String] = [],
    parseLevel: Bool = false
  ) -> [OpenCodeModel] {
    let allTerms = normalize(query).split(separator: " ").map(String.init)
    guard !allTerms.isEmpty else { return models }
    let parsed = parseLevel ? parseLevelQuery(query) : (terms: allTerms, level: String?.none)
    var recentOrder: [String: Int] = [:]
    for (idx, id) in recents.enumerated() where recentOrder[id] == nil {
      recentOrder[id] = idx
    }
    return models.enumerated()
      .compactMap { index, model -> (model: OpenCodeModel, score: Double, favorite: Bool, recentRank: Int, index: Int)? in
        let fullScore = score(model, terms: allTerms)
        let strippedScore: Double? = if let requested = parsed.level, !parsed.terms.isEmpty {
          score(model, terms: parsed.terms).map { base in
            let bonus: Double = if requested == "default" {
              0.01
            } else if model.variants.contains(where: { $0.caseInsensitiveCompare(requested) == .orderedSame }) {
              0.02
            } else if !model.variants.isEmpty {
              0.01
            } else {
              0
            }
            return base + bonus
          }
        } else {
          nil
        }
        guard let bestScore = [fullScore, strippedScore].compactMap(\.self).max() else { return nil }
        return (
          model: model,
          score: bestScore,
          favorite: favorites.contains(model.id),
          recentRank: recentOrder[model.id] ?? .max,
          index: index
        )
      }
      .sorted { a, b in
        if a.score != b.score { return a.score > b.score }
        if a.favorite != b.favorite { return a.favorite }
        if a.recentRank != b.recentRank { return a.recentRank < b.recentRank }
        return a.index < b.index
      }
      .map(\.model)
  }

  /// How well every term matches, from 0 to 1; nil when any term doesn't.
  static func score(_ model: OpenCodeModel, terms: [String]) -> Double? {
    let fields: [(text: String, weight: Double, fuzzy: Bool)] = [
      (normalize(model.name), 1, true),
      (normalize(ModelProviderGroup.title(for: model.providerID)), 0.95, false),
      (normalize(model.providerID), 0.95, false),
      (normalize(model.key), 0.8, false),
      (normalize(model.modelID), 0.8, false),
      (normalize(model.canonicalProviderID ?? ""), 0.6, false),
    ]
    var total = 0.0
    for term in terms {
      let best = fields.map { match(term, in: $0.text, fuzzy: $0.fuzzy) * $0.weight }.max() ?? 0
      guard best > 0 else { return nil }
      total += best
    }
    return total / Double(terms.count)
  }

  /// Lowercased words without accents or punctuation, keeping a version's
  /// dot: "Claude Sonnet 4.5" and "claude-sonnet-4-5" both read
  /// "claude sonnet 4.5".
  static func normalize(_ text: String) -> String {
    let characters = Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil))
    var out = ""
    for (index, character) in characters.enumerated() {
      if character.isLetter || character.isNumber {
        out.append(character)
      } else if ".-_".contains(character), index > 0, index + 1 < characters.count,
                characters[index - 1].isNumber, characters[index + 1].isNumber {
        out.append(".")
      } else if !out.isEmpty, out.last != " " {
        out.append(" ")
      }
    }
    return out.last == " " ? String(out.dropLast()) : out
  }

  static func match(_ term: String, in text: String, fuzzy: Bool) -> Double {
    guard !text.isEmpty else { return 0 }
    let words = text.split(separator: " ")
    if words.contains(where: { $0 == term }) { return 1 }
    if words.contains(where: { $0.hasPrefix(term) }) { return 0.85 }
    let characters = Array(text)
    for index in characters.indices.dropFirst() where startsPart(characters, at: index) {
      if text[text.index(text.startIndex, offsetBy: index)...].hasPrefix(term) { return 0.7 }
    }
    if term.first?.isNumber == true { return 0 }
    if text.contains(term) { return 0.5 }
    if text.replacingOccurrences(of: " ", with: "").contains(term) { return 0.4 }
    if fuzzy, term.count >= 3, words.contains(where: { $0.first == term.first && isSubsequence(term, of: $0) }) { return 0.25 }
    return 0
  }

  /// A version part or a run of digits inside a word: "5" in "4.5", "2" in "v2".
  private static func startsPart(_ characters: [Character], at index: Int) -> Bool {
    let previous = characters[index - 1], current = characters[index]
    if previous == "." { return true }
    return previous.isLetter && current.isNumber || previous.isNumber && current.isLetter
  }

  private static func isSubsequence(_ term: String, of word: Substring) -> Bool {
    var remaining = term[...]
    for character in word where character == remaining.first {
      remaining = remaining.dropFirst()
      if remaining.isEmpty { return true }
    }
    return remaining.isEmpty
  }
}

extension SessionFeature.State {
  /// Resolve a label without borrowing another provider's capabilities.
  var currentModelName: String {
    guard let currentModel else { return "Model" }
    if let model = currentModelInfo,
       ModelDisplayNames.usable(model.name, key: model.key, modelID: model.modelID) { return model.name }
    let remembered = modelDisplayNamesByServer[server.persistenceID] ?? ModelDisplayNames()
    return remembered.name(for: currentModel)
      ?? ModelDisplayNames(models: models).unambiguousName(for: currentModel)
      ?? remembered.unambiguousName(for: currentModel)
      ?? ModelDisplayNames.prettify(currentModel.id)
  }

  /// Only the live catalogue can supply availability and capabilities.
  var currentModelInfo: OpenCodeModel? {
    currentModel.flatMap { models.model(for: $0) }
  }

  var currentModelLabel: String {
    guard let variant = currentModel?.variant, variant != "default" else { return currentModelName }
    return "\(currentModelName) · \(ModelVariant.label(variant))"
  }

  /// The model list as the picker shows it.
  var modelSections: [ModelPickerSection] {
    ModelPickerSection.sections(models: models, favorites: favoriteModelIDs, filter: modelFilter)
  }

  /// The current model's levels, when it has any to choose between.
  var currentLevelScale: ModelLevelScale? {
    guard let model = currentModelInfo else { return nil }
    let scale = ModelLevelScale(variants: model.variants)
    return scale.isAdjustable ? scale : nil
  }

  /// The current level; nil is the model's default.
  var currentLevel: String? {
    currentModel?.variant.flatMap { $0 == "default" ? nil : $0 }
  }

  /// Compact name for the composer chip (`"Opus 5.5"` for `"Claude Opus 5.5"`).
  var currentModelShortName: String {
    guard let currentModel else { return currentModelName }
    return OpenCodeModel(
      modelID: currentModel.id, providerID: currentModel.providerID, name: currentModelName,
      canonicalProviderID: currentModelInfo?.canonicalProviderID
    ).shortName
  }

  /// The level word shown on the chip (`"High"`), or nil at the model's
  /// default level or when the current model has no adjustable variants, so
  /// the model name keeps the room.
  var currentChipLevelLabel: String? {
    guard currentLevelScale != nil, let currentLevel else { return nil }
    return ModelLevelScale.label(currentLevel)
  }

  /// The level shown for `model` on its row in One Picker (and picked when
  /// tapping its name): a level parsed from the search query when searching,
  /// else the active level for the current model, else the remembered variant
  /// in `modelVariants`, else `nil` (`"Default"`).
  func rememberedLevel(for model: OpenCodeModel) -> String? {
    let scale = ModelLevelScale(variants: model.variants)
    guard scale.isAdjustable else { return nil }
    if isFilteringModels,
       let parsed = ModelSearch.parseLevelQuery(modelFilter).level {
      return ModelSearch.resolveVariant(parsed, for: model)
    }
    if currentModelInfo?.id == model.id {
      return currentLevel.flatMap { model.variants.contains($0) ? $0 : nil }
    }
    return model.savedLevel(in: modelVariants)
  }
}

extension Store where State == SessionFeature.State, Action == SessionFeature.Action {
  func rememberedLevel(for model: OpenCodeModel) -> String? {
    state.rememberedLevel(for: model)
  }
}

extension Array {
  /// Case-insensitive multi-field filter used by the picker sheets.
  func filtered(by query: String, fields: (Element) -> [String]) -> [Element] {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard !query.isEmpty else { return self }
    return filter { element in
      fields(element).contains { $0.localizedCaseInsensitiveContains(query) }
    }
  }
}
