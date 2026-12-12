import Foundation
import Synchronization

/// Centred times over the messages that open a new day or resume after a
/// pause (D-45): the day over the first message of each day (“Wednesday
/// 8:24 AM”) and the time alone (“2:10 PM”) over one sent an hour or more
/// after the session last moved.
///
/// Times come from OpenCode's ascending IDs. A message this phone sent has a
/// client-made ID that carries no time, so it takes its reply's (seconds
/// later); one still waiting for its reply was sent just now.
nonisolated enum TranscriptTimeStamps {
  /// Rows of centred times; their text is "<day>\t<time>", or the time alone.
  static let prefix = "stamp-"
  static let pauseGap: TimeInterval = 60 * 60

  /// A stamp's text by prompt ID, for the prompts in `items` that get one.
  /// A prompt with no time of its own (the app's `msg_<UUID>`) takes the
  /// first timed item of its own turn, before the next prompt (its reply,
  /// seconds later). Only the last prompt, with nothing timed after it, may
  /// count as sent now, and only where `sentNow` allows: true where it can
  /// only be a send still waiting for its reply (the session has timed IDs,
  /// or it's new), false for fixtures whose IDs carry no times at all. Any
  /// other prompt without a time (one stopped or failed before a reply) gets
  /// no stamp and doesn't count as activity.
  private struct StampsCacheKey: Equatable {
    var itemIDs: [String]
    var promptIDs: [String?]
    var sentNow: Bool?
    var nowBucket: Int64
    var calendarID: Calendar.Identifier
    var timeZoneID: String
    var localeID: String
  }

  private static let lastStamps = Mutex<(key: StampsCacheKey, value: [String: String])?>(nil)

  static func stamps(
    in items: [OpenCodeTranscriptItem],
    sentNow: Bool? = nil,
    now: Date = Date(),
    calendar: Calendar = .current,
    locale: Locale = .current
  ) -> [String: String] {
    let promptIDs = items.map(TranscriptEntry.promptID(for:))
    // When the transcript ends on an unanswered prompt, `sentNow` stamps it at
    // `now`, so keep millisecond resolution there; while an assistant reply or
    // tool is at the tail, `now` only anchors day/week boundaries and skew.
    let nowBucket: Int64 = if let last = promptIDs.last, last != nil {
      Int64((now.timeIntervalSince1970 * 1_000).rounded())
    } else {
      Int64(now.timeIntervalSince1970)
    }
    let cacheKey = StampsCacheKey(
      itemIDs: items.map(\.id),
      promptIDs: promptIDs,
      sentNow: sentNow,
      nowBucket: nowBucket,
      calendarID: calendar.identifier,
      timeZoneID: calendar.timeZone.identifier,
      localeID: locale.identifier
    )
    if let hit = lastStamps.withLock({ $0.flatMap { $0.key == cacheKey ? $0.value : nil } }) {
      return hit
    }
    let explicit = items.map { date(ofID: $0.id, now: now) }
    let sentNow = sentNow ?? explicit.contains { $0 != nil }
    // Each prompt's rows: a prompt's text, images, and files are one message.
    var prompts: [(id: String, range: Range<Int>)] = []
    var index = items.startIndex
    while index < items.endIndex {
      guard let promptID = promptIDs[index] else {
        index += 1
        continue
      }
      var end = index + 1
      while end < items.endIndex, promptIDs[end] == promptID { end += 1 }
      prompts.append((promptID, index..<end))
      index = end
    }
    var result: [String: String] = [:]
    var lastPrompt: Date?
    var lastActivity: Date?
    var activityIndex = items.startIndex
    func advanceActivity(to end: Int) {
      while activityIndex < end {
        if promptIDs[activityIndex] == nil, let time = explicit[activityIndex] {
          lastActivity = max(lastActivity ?? time, time)
        }
        activityIndex += 1
      }
    }
    for (position, prompt) in prompts.enumerated() {
      advanceActivity(to: prompt.range.lowerBound)
      let turnEnd = position + 1 < prompts.count ? prompts[position + 1].range.lowerBound : items.endIndex
      let isLast = position == prompts.count - 1
      let time = date(ofID: prompt.id, now: now)
        ?? explicit[prompt.range.upperBound..<turnEnd].lazy.compactMap { $0 }.first
        ?? (sentNow && isLast ? now : nil)
      guard let time else { continue }
      if let text = stamp(at: time, lastPrompt: lastPrompt, lastActivity: lastActivity, now: now, calendar: calendar, locale: locale) {
        result[prompt.id] = text
      }
      lastPrompt = time
      lastActivity = max(lastActivity ?? time, time)
    }
    lastStamps.withLock { $0 = (cacheKey, result) }
    return result
  }

  private static func stamp(
    at time: Date,
    lastPrompt: Date?,
    lastActivity: Date?,
    now: Date,
    calendar: Calendar,
    locale: Locale
  ) -> String? {
    // The first message we have, or the first of a new day, is dated.
    guard let lastPrompt, calendar.isDate(time, inSameDayAs: lastPrompt) else {
      return text(time, showsDay: true, now: now, calendar: calendar, locale: locale)
    }
    guard let lastActivity, time.timeIntervalSince(lastActivity) >= pauseGap else { return nil }
    return text(time, showsDay: false, now: now, calendar: calendar, locale: locale)
  }

  /// Puts each stamp just above the message it dates.
  static func inserting(_ stamps: [String: String], into entries: [TranscriptEntry]) -> [TranscriptEntry] {
    guard !stamps.isEmpty else { return entries }
    var result: [TranscriptEntry] = []
    result.reserveCapacity(entries.count + stamps.count)
    for entry in entries {
      if let id = entry.userMessageID, let text = stamps[id] {
        result.append(.single(.info(id: prefix + id, text: text)))
      }
      result.append(entry)
    }
    return result
  }

  static func isStamp(_ entry: TranscriptEntry) -> Bool {
    if case let .single(.info(id, _)) = entry { id.hasPrefix(prefix) } else { false }
  }

  // MARK: Times

  /// When an OpenCode ID was minted. After the prefix, the server's IDs are
  /// 12 lowercase hex digits holding the low 48 bits of
  /// `milliseconds × 4096 + counter` and 14 random characters (a part's
  /// item ID adds a `-` suffix). They wrap every ~795 days, so the time is
  /// recovered relative to `now`: up to a day ahead of it (a server clock
  /// ahead of the phone's) reads as now rather than wrapping ~795 days back,
  /// and anything else as that far in the past. Other IDs, such as the app's
  /// own `msg_<UUID>`, have no time.
  /// How far ahead of the phone a server's clock may be: a day, in ID units.
  private static let maximumSkew: UInt64 = 24 * 60 * 60 * 1000 * 0x1000

  static func date(ofID id: String, now: Date) -> Date? {
    guard let value = parsedValue(ofID: id) else { return nil }
    return recoveredDate(from: value, now: now)
  }

  /// Whether `id` carries an OpenCode timestamp minted at or before `milliseconds`.
  static func isAtOrBefore(_ milliseconds: Int64, id: String) -> Bool? {
    guard let ahead = ahead(ofID: id, milliseconds: milliseconds) else { return nil }
    return ahead == 0 || ahead > halfRange
  }

  /// Whether `id` carries an OpenCode timestamp minted strictly before `milliseconds`.
  static func isBefore(_ milliseconds: Int64, id: String) -> Bool? {
    guard let ahead = ahead(ofID: id, milliseconds: milliseconds) else { return nil }
    return ahead > halfRange
  }

  /// How far the ID's 48-bit time sits ahead of `milliseconds`, through the
  /// mask's wrap: more than `halfRange` ahead is really behind. Nil when the
  /// ID carries no time.
  private static func ahead(ofID id: String, milliseconds: Int64) -> UInt64? {
    guard milliseconds > 0, let value = parsedValue(ofID: id) else { return nil }
    let itemMS = (value >> 12) & timeMask
    let cutoffMS = UInt64(bitPattern: milliseconds) & timeMask
    return (itemMS &- cutoffMS) & timeMask
  }

  /// The 48 bits of milliseconds an ID carries, and half of them.
  private static let timeMask: UInt64 = 0xF_FFFF_FFFF
  private static let halfRange: UInt64 = timeMask >> 1

  private static func parsedValue(ofID id: String) -> UInt64? {
    if let parsed = id.utf8.withContiguousStorageIfAvailable({ buffer -> UInt64? in
      let n = buffer.count
      var underscore = -1
      for i in 0..<n where buffer[i] == 0x5F {
        underscore = i
        break
      }
      guard underscore >= 0 else { return nil }
      let bodyStart = underscore + 1
      var bodyEnd = bodyStart
      while bodyEnd < n, buffer[bodyEnd] != 0x2D { bodyEnd += 1 }
      guard bodyEnd - bodyStart == 26 else { return nil }
      var value: UInt64 = 0
      for i in bodyStart..<(bodyStart + 12) {
        let b = buffer[i]
        let digit: UInt64
        if b >= 0x30, b <= 0x39 {
          digit = UInt64(b - 0x30)
        } else if b >= 0x61, b <= 0x66 {
          digit = UInt64(b - 0x61 + 10)
        } else {
          return nil
        }
        value = (value << 4) | digit
      }
      for i in (bodyStart + 12)..<bodyEnd {
        let b = buffer[i]
        let isAlnum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        if !isAlnum { return nil }
      }
      return value
    }) {
      return parsed
    }
    guard let underscore = id.firstIndex(of: "_") else { return nil }
    let body = id[id.index(after: underscore)...].prefix { $0 != "-" }
    guard body.count == 26 else { return nil }
    let hex = body.prefix(12)
    guard hex.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }),
          body.dropFirst(12).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
          let value = UInt64(hex, radix: 16) else { return nil }
    return value
  }

  private static func recoveredDate(from value: UInt64, now: Date) -> Date {
    let mask: UInt64 = 0xFFFF_FFFF_FFFF
    let nowValue = (UInt64(max(0, now.timeIntervalSince1970) * 1000) &* 0x1000) & mask
    // A server clock ahead of the phone's: its IDs are from the phone's
    // future, by up to a day of skew, and read as now.
    let ahead = (value &- nowValue) & mask
    if ahead <= maximumSkew { return now }
    let distance = (nowValue &- value) & mask
    return now.addingTimeInterval(-Double(distance) / 0x1000 / 1000)
  }

  // MARK: Text

  /// "Today\t2:41 PM", "Yesterday\t…", a weekday within the week, else a
  /// short date; the time alone when `showsDay` is false. Locale-aware.
  static func text(_ time: Date, showsDay: Bool, now: Date, calendar: Calendar, locale: Locale) -> String {
    // The transcript asks on every update; the same minute reads the same
    // until the day it falls on moves (Today becomes Yesterday at midnight).
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: time), to: calendar.startOfDay(for: now)).day ?? 0
    return texts.text(for: time, dayBucket: showsDay ? days : -1, calendar: calendar, locale: locale) {
      uncachedText(time, showsDay: showsDay, now: now, calendar: calendar, locale: locale)
    }
  }

  private static let texts = MinuteTimestampCache()

  private static func uncachedText(_ time: Date, showsDay: Bool, now: Date, calendar: Calendar, locale: Locale) -> String {
    var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    style.capitalizationContext = .standalone
    let clock = time.formatted(style)
    guard showsDay else { return clock }
    return "\(day(time, now: now, calendar: calendar, locale: locale))\t\(clock)"
  }

  /// Today and Yesterday by calendar day, the weekday for the rest of the
  /// week, else “Mon, Oct 5”.
  static func day(_ time: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: time), to: calendar.startOfDay(for: now)).day ?? 0
    var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    style.capitalizationContext = .beginningOfSentence
    switch days {
    case 0, 1:
      return relativeDay(daysAgo: days, calendar: calendar, locale: locale)
    case 2..<7:
      return time.formatted(style.weekday(.wide))
    default:
      return time.formatted(style.weekday(.abbreviated).month(.abbreviated).day())
    }
  }

  /// The locale's own word for today or yesterday. Foundation names a day
  /// only relative to the real clock, so it's asked about a date the same
  /// number of days from that clock.
  private static func relativeDay(daysAgo: Int, calendar: Calendar, locale: Locale) -> String {
    let key = "\(locale.identifier)|\(calendar.identifier)|\(calendar.timeZone.identifier)|\(daysAgo)"
    if let word = relativeDays.withLock({ $0[key] }) { return word }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    formatter.doesRelativeDateFormatting = true
    formatter.formattingContext = .beginningOfSentence
    let real = Date()
    let date = calendar.date(byAdding: .day, value: -daysAgo, to: real) ?? real
    let word = formatter.string(from: date)
    relativeDays.withLock { $0[key] = word }
    return word
  }

  private static let relativeDays = Mutex<[String: String]>([:])

  /// What VoiceOver reads: “Wednesday, 8:24 AM”.
  static func accessibilityLabel(_ text: String) -> String {
    text.split(separator: "\t", maxSplits: 1).joined(separator: ", ")
  }
}

/// Bounded minute-and-day string cache shared by transcript and drawer timestamps.
nonisolated final class MinuteTimestampCache: Sendable {
  private let storage = Mutex<[String: String]>([:])

  func text(
    for date: Date,
    dayBucket: Int,
    calendar: Calendar,
    locale: Locale,
    make: () -> String
  ) -> String {
    let localeHash = locale == .autoupdatingCurrent ? Locale.current.hashValue : locale.hashValue
    let key = "\(Int(date.timeIntervalSince1970 / 60))|\(dayBucket)|\(locale.identifier)|\(localeHash)|\(calendar.identifier)|\(calendar.timeZone.identifier)|\(calendar.hashValue)"
    if let hit = storage.withLock({ $0[key] }) { return hit }
    let formatted = make()
    storage.withLock { cache in
      if cache.count > 2_000 { cache.removeAll() }
      cache[key] = formatted
    }
    return formatted
  }
}
