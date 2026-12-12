import Foundation

/// One change in What’s New: a **feature**, listed by day with its own page,
/// or a **smaller change** (a fix or nuance), listed together under Smaller
/// Changes. IDs are permanent: a seen ID never shows as new again, so reword
/// an entry freely but give a new feature a new ID. Merging entries keeps the
/// newest one’s ID and day, so anyone who saw it doesn’t see it again.
nonisolated struct WhatsNewEntry: Identifiable, Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case feature
    case smaller
  }

  /// Who sees a feature in What’s New: everyone on the main list, or
  /// Developer Mode under Developer Updates.
  enum Audience: Equatable, Sendable {
    case everyone
    case developer
  }

  /// The tile’s colour, as a Settings row’s.
  enum Tint: String, Equatable, Sendable {
    case blue, brown, cyan, gray, green, indigo, mint, orange, pink, purple, red, teal
  }

  /// Where an entry’s action goes, from its row and its page. Each only
  /// navigates: nothing is ever sent.
  enum Destination: Hashable, Sendable {
    /// A new session.
    case newSession
    /// A new session with this prompt typed in its composer, not sent.
    case prompt(String)
    /// The open session’s model list.
    case modelList
    /// A call in the open session; Voice’s settings while Voice isn’t set up.
    case call
    /// A Settings page, pushed on What’s New’s own stack.
    case open(SettingsDestination)

    /// Settings’ server page, with the Servers section.
    static var servers: Self { .open(.servers) }
    /// Settings → Notifications.
    static var notifications: Self { .open(.notifications) }
  }

  /// A Settings page an entry opens.
  enum SettingsDestination: Hashable, Sendable {
    /// Settings › Appearance › Themes.
    case themes
    /// Settings › Sessions (the transcript and the composer).
    case sessions
    /// Settings › Voice.
    case voice
    /// Settings › Notifications.
    case notifications
    /// Settings’ server page, with the Servers section.
    case servers
    /// Settings › Experimental.
    case experimental
    /// Settings › Experimental, scrolled to this experiment’s row
    /// (`ExperimentalFeature.rawValue`; `WhatsNewTests` checks each names one).
    case experiment(String)
    /// Settings › Developer.
    case developer
  }

  let id: String
  /// The day it shipped; the list groups features by it.
  let day: DateComponents
  let kind: Kind
  let audience: Audience
  /// Title Case, a few words.
  let title: String
  /// SF Symbol name.
  let symbol: String
  let tint: Tint
  /// One or two short sentences.
  let summary: String
  /// A feature’s further details, one short sentence each.
  let details: [String]
  /// A feature’s concrete thing to try.
  let example: String?
  /// What the entry’s row and page offer to open or try.
  let destination: Destination?

  static func feature(
    id: String, day: String, audience: Audience = .everyone, title: String, symbol: String, tint: Tint,
    summary: String, details: [String], example: String, tryIt destination: Destination? = nil
  ) -> WhatsNewEntry {
    WhatsNewEntry(id: id, day: day, kind: .feature, audience: audience, title: title, symbol: symbol, tint: tint,
                  summary: summary, details: details, example: example, destination: destination)
  }

  static func smaller(
    id: String, day: String, title: String, symbol: String, summary: String, tryIt destination: Destination? = nil
  ) -> WhatsNewEntry {
    WhatsNewEntry(id: id, day: day, kind: .smaller, audience: .everyone, title: title, symbol: symbol, tint: .gray,
                  summary: summary, details: [], example: nil, destination: destination)
  }

  init(
    id: String, day: String, kind: Kind = .feature, audience: Audience = .everyone,
    title: String, symbol: String = "sparkles", tint: Tint = .blue,
    summary: String, details: [String] = [], example: String? = nil, destination: Destination? = nil
  ) {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    self.id = id
    self.day = DateComponents(year: parts[0], month: parts[1], day: parts[2])
    self.kind = kind
    self.audience = audience
    self.title = title
    self.symbol = symbol
    self.tint = tint
    self.summary = summary
    self.details = details
    self.example = example
    self.destination = destination
  }
}

/// Every shipped entry, one file each in `Entries/`; `WhatsNewEntry.all`
/// (generated at build time by `scripts/registries.py`) lists them newest first.
nonisolated enum WhatsNewShipped {}

/// The entries that shipped on one day: one section in the list.
nonisolated struct WhatsNewDay: Identifiable, Equatable, Sendable {
  let day: DateComponents
  var entries: [WhatsNewEntry]

  /// `yyyy-MM-dd`, unique per day.
  var id: String {
    String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
  }

  /// Groups entries by day in the order each day first appears, so a day
  /// never yields two sections even if its entries aren’t adjacent.
  static func group(_ entries: [WhatsNewEntry]) -> [WhatsNewDay] {
    var days: [WhatsNewDay] = []
    for entry in entries {
      if let index = days.firstIndex(where: { $0.day == entry.day }) {
        days[index].entries.append(entry)
      } else {
        days.append(WhatsNewDay(day: entry.day, entries: [entry]))
      }
    }
    return days
  }
}

extension WhatsNewEntry {
  static var features: [WhatsNewEntry] { all.filter { $0.kind == .feature && $0.audience == .everyone } }
  static var developerFeatures: [WhatsNewEntry] { all.filter { $0.kind == .feature && $0.audience == .developer } }
  static var smallerChanges: [WhatsNewEntry] { all.filter { $0.kind == .smaller } }
}
