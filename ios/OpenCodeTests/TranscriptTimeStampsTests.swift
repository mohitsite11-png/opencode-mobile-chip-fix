import Foundation
import Testing
@testable import OpenCode

/// Day and time stamps over the messages that open a day or resume after a
/// pause (D-45).
struct TranscriptTimeStampsTests {
  private static func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    calendar.locale = Locale(identifier: "en_US")
    return calendar
  }

  private let calendar = Self.calendar("America/Los_Angeles")
  private let locale = Locale(identifier: "en_US")

  private func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int, in calendar: Calendar? = nil) -> Date {
    let calendar = calendar ?? self.calendar
    return calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
  }

  /// An ID in OpenCode's ascending format, minted at `date`.
  private func id(_ date: Date, counter: UInt64 = 1) -> String {
    let milliseconds = UInt64(date.timeIntervalSince1970 * 1000)
    let value = (milliseconds &* 0x1000 &+ counter) & 0xFFFF_FFFF_FFFF
    return "msg_" + String(format: "%012llx", value) + "StampsFixture1"
  }

  private func user(_ id: String, _ text: String = "Question", source: OpenCodePromptSource? = nil) -> OpenCodeTranscriptItem {
    .userText(id: id, text: text, source: source)
  }

  private func reply(_ messageID: String) -> OpenCodeTranscriptItem {
    .assistantMarkdown(id: "\(messageID)-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Answer"))
  }

  /// A prompt sent at `date` and its reply 40 s later.
  private func turn(_ date: Date, text: String = "Question") -> [OpenCodeTranscriptItem] {
    [user(id(date), text), reply(id(date.addingTimeInterval(40), counter: 2))]
  }

  /// Whitespace as the formatter writes it (a narrow space before AM).
  private func plain(_ stamps: [String: String]) -> [String: String] {
    stamps.mapValues { $0.replacingOccurrences(of: "\u{202F}", with: " ") }
  }

  private func stamps(_ items: [OpenCodeTranscriptItem], sentNow: Bool? = nil, now: Date) -> [String: String] {
    plain(TranscriptTimeStamps.stamps(in: items, sentNow: sentNow, now: now, calendar: calendar, locale: locale))
  }

  @Test func datesTheFirstMessageOfEachDayAndTimesLongPauses() {
    let now = at(10, 12, 9, 41)
    let times = [
      at(10, 5, 8, 25), at(10, 5, 8, 31), at(10, 6, 8, 18), at(10, 7, 8, 24), at(10, 7, 14, 10),
      at(10, 9, 8, 40), at(10, 11, 21, 5), at(10, 12, 8, 39),
    ]
    let result = stamps(times.flatMap { turn($0) }, now: now)
    #expect(result == [
      id(times[0]): "Mon, Oct 5\t8:25 AM",
      id(times[2]): "Tuesday\t8:18 AM",
      id(times[3]): "Wednesday\t8:24 AM",
      id(times[4]): "2:10 PM",
      id(times[5]): "Friday\t8:40 AM",
      id(times[6]): "Yesterday\t9:05 PM",
      id(times[7]): "Today\t8:39 AM",
    ])
  }

  /// A pause is time without activity, not time since the last message: a
  /// long run leaves no gap before the next message.
  @Test func pausesAreMeasuredFromTheLastActivity() {
    let now = at(10, 12, 18, 0)
    let first = at(10, 12, 8, 0)
    let items = [user(id(first)), reply(id(at(10, 12, 9, 30)))] + turn(at(10, 12, 9, 40))
    #expect(stamps(items, now: now) == [id(first): "Today\t8:00 AM"])

    // 59 minutes is no pause; an hour is.
    let short = turn(first) + turn(first.addingTimeInterval(40 + 59 * 60))
    #expect(stamps(short, now: now).count == 1)
    let long = turn(first) + turn(first.addingTimeInterval(40 + 60 * 60 + 1))
    #expect(stamps(long, now: now)[id(first.addingTimeInterval(40 + 60 * 60 + 1))] == "9:00 AM")
  }

  @Test func aNewDayIsDatedEvenRightAfterTheLastReply() {
    let now = at(10, 12, 9, 0)
    let late = at(10, 11, 23, 50)
    // The reply ran past midnight; the next message is the new day's first.
    let items = [user(id(late)), reply(id(at(10, 12, 0, 5)))] + turn(at(10, 12, 0, 20))
    #expect(stamps(items, now: now)[id(at(10, 12, 0, 20))] == "Today\t12:20 AM")
  }

  @Test func idsWithoutTimes() {
    let now = at(10, 12, 9, 41)
    // The app's own message IDs (`msg_` and a UUID) and fixture IDs carry no time.
    #expect(TranscriptTimeStamps.date(ofID: "msg_E621E1F8C36C495A93FC0C247A3E6E5F", now: now) == nil)
    #expect(TranscriptTimeStamps.date(ofID: "msg_00000000000000000000000000000000", now: now) == nil)
    #expect(TranscriptTimeStamps.date(ofID: "msg_lab_user", now: now) == nil)
    #expect(TranscriptTimeStamps.date(ofID: "u1", now: now) == nil)
    // A part's item ID carries its message's time.
    let sent = at(10, 7, 8, 24)
    let parsed = TranscriptTimeStamps.date(ofID: id(sent) + "-tool-call_1", now: now)
    #expect(parsed.map { abs($0.timeIntervalSince(sent)) < 0.01 } == true)

    // A message sent from this phone takes its reply's time.
    let yesterday = at(10, 11, 21, 5)
    let phone = "msg_E621E1F8C36C495A93FC0C247A3E6E5F"
    let items = turn(yesterday) + [user(phone), reply(id(at(10, 12, 8, 39, in: calendar), counter: 2))]
    #expect(stamps(items, now: now)[phone] == "Today\t8:39 AM")
    // One still waiting for its reply was sent just now.
    let waiting = turn(yesterday) + [user(phone)]
    #expect(stamps(waiting, now: now)[phone] == "Today\t9:41 AM")
    // A fixture with no times at all gets no stamps, unless it's a new session.
    let fixture = [user("msg_lab_user"), reply("msg_lab_reply"), user("msg_lab_next")]
    #expect(stamps(fixture, now: now).isEmpty)
    #expect(stamps([user(phone)], sentNow: true, now: now) == [phone: "Today\t9:41 AM"])
  }

  /// A server clock a little ahead of the phone's mints IDs from the
  /// phone's future: they read as now, never ~795 days back.
  @Test func aServerClockAheadOrBehindReadsAsNow() {
    let now = at(10, 12, 9, 41)
    for skew in [0.05, 40, 3600] {
      let ahead = TranscriptTimeStamps.date(ofID: id(now.addingTimeInterval(skew)), now: now)
      #expect(ahead == now, "\(skew) s ahead reads as now")
    }
    let behind = TranscriptTimeStamps.date(ofID: id(now.addingTimeInterval(-40)), now: now)
    #expect(behind.map { abs($0.timeIntervalSince(now) + 40) < 0.01 } == true)
    // Old IDs still read as old, up to the range's ~795 days.
    let old = now.addingTimeInterval(-700 * 86_400)
    #expect(TranscriptTimeStamps.date(ofID: id(old), now: now).map { abs($0.timeIntervalSince(old)) < 0.01 } == true)

    // A message from this phone whose reply the server dated 50 ms (or 40 s)
    // ahead is today's, and the next one isn't a new day.
    let phone = "msg_E621E1F8C36C495A93FC0C247A3E6E5F"
    let second = "msg_0A1B2C3D4E5F60718293A4B5C6D7E8F9"
    for skew in [0.05, 40.0] {
      // Read on the phone the moment the reply lands, still ahead of its clock.
      let items = turn(at(10, 11, 21, 5)) + [user(phone), reply(id(now.addingTimeInterval(skew), counter: 2))]
      let result = stamps(items, now: now)
      #expect(result[phone] == "Today\t9:41 AM", "\(skew) s ahead")
      #expect(result.count == 2)
      // The next message, a minute on, is no new day.
      let more = items + [user(second), reply(id(now.addingTimeInterval(60 + skew), counter: 2))]
      #expect(stamps(more, now: now.addingTimeInterval(60)).count == 2, "No spurious stamp \(skew) s ahead")
    }
  }

  /// Across the 48-bit wrap: an ID minted just before it, read just after.
  @Test func acrossTheWrap() {
    // 2^36 ms is where `ms × 4096` wraps 48 bits; the 26th wrap falls in 2026.
    let wrap = Date(timeIntervalSince1970: Double(26 * (UInt64(1) << 36)) / 1000)
    let now = wrap.addingTimeInterval(0.01)
    let before = wrap.addingTimeInterval(-1)
    #expect(TranscriptTimeStamps.date(ofID: id(before), now: now).map { abs($0.timeIntervalSince(before)) < 0.01 } == true)
    #expect(TranscriptTimeStamps.date(ofID: id(wrap.addingTimeInterval(0.03)), now: now) == now)
    let after = wrap.addingTimeInterval(-0.5)
    #expect(TranscriptTimeStamps.date(ofID: id(after), now: wrap.addingTimeInterval(-0.4)).map { abs($0.timeIntervalSince(after)) < 0.01 } == true)
  }

  /// A message from this phone that never got a reply (stopped, or failed)
  /// has no time: it gets no stamp, and never takes a later turn's time.
  @Test func anUnansweredMessageNeverTakesALaterTurnsTime() {
    let now = at(10, 12, 9, 41)
    let stopped = "msg_0A1B2C3D4E5F60718293A4B5C6D7E8F9"
    let next = "msg_E621E1F8C36C495A93FC0C247A3E6E5F"
    let yesterday = turn(at(10, 11, 21, 5)) + [user(stopped)]
    // The next day's message, waiting for its reply: it's the one sent now.
    let waiting = stamps(yesterday + [user(next)], now: now)
    #expect(waiting[stopped] == nil)
    #expect(waiting[next] == "Today\t9:41 AM")
    // Its reply arrives: the stopped one still doesn't take its time.
    let answered = stamps(yesterday + [user(next), reply(id(at(10, 12, 9, 41), counter: 2))], now: now.addingTimeInterval(60))
    #expect(answered[stopped] == nil)
    #expect(answered[next] == "Today\t9:41 AM")
    // Nor a later prompt's own time (another client's).
    let other = at(10, 12, 8, 0)
    let fromElsewhere = stamps(yesterday + turn(other), now: now)
    #expect(fromElsewhere[stopped] == nil)
    #expect(fromElsewhere[id(other)] == "Today\t8:00 AM")
    // Only the latest unanswered message is sent now: of two, the earlier gets none.
    let two = stamps(turn(at(10, 11, 21, 5)) + [user(stopped), user(next)], now: now)
    #expect(two == [id(at(10, 11, 21, 5)): "Yesterday\t9:05 PM", next: "Today\t9:41 AM"])
  }

  /// A prompt's images and text are one message, dated once, over its first row.
  @Test func imagesAndTextAreOneMessage() {
    let now = at(10, 12, 9, 41)
    let sent = id(at(10, 12, 8, 0))
    let items: [OpenCodeTranscriptItem] = [.userImages(id: "\(sent)-images", images: []), user(sent)]
    #expect(stamps(items, now: now) == [sent: "Today\t8:00 AM"])
    let entries = TranscriptTimeStamps.inserting(stamps(items, now: now), into: TranscriptEntry.build(from: items))
    #expect(entries.map(\.id) == [TranscriptTimeStamps.prefix + sent, "user-\(sent)-images"])
    // `.userText` and `.userImages` with the same item ID derive distinct prompt IDs.
    #expect(stamps([user("\(sent)-images")], now: now) == ["\(sent)-images": "Today\t8:00 AM"])
    #expect(stamps([.userImages(id: "\(sent)-images", images: [])], now: now) == [sent: "Today\t8:00 AM"])
  }

  /// Voice delegations and messages another agent sent are messages in the
  /// session like any other.
  @Test func voiceAndAgentMessagesAreDatedToo() {
    let now = at(10, 12, 9, 41)
    let voice = at(10, 9, 8, 40)
    let agent = at(10, 12, 8, 0)
    let items = [user(id(voice), "Voice delegation (continued).\n\nCheck the build")] + [reply(id(voice.addingTimeInterval(30), counter: 2))]
      + [user(id(agent), "Forwarded", source: .session(id: "ses_other")), reply(id(agent.addingTimeInterval(20), counter: 2))]
    #expect(stamps(items, now: now) == [id(voice): "Friday\t8:40 AM", id(agent): "Today\t8:00 AM"])
  }

  @Test func daylightSavingTime() {
    let calendar = Self.calendar("America/New_York")
    func newYork(_ items: [OpenCodeTranscriptItem], now: Date) -> [String: String] {
      plain(TranscriptTimeStamps.stamps(in: items, now: now, calendar: calendar, locale: locale))
    }
    // Clocks go back at 2:00 on November 1: 1:50 EDT, then 1:20 EST, is 30 minutes.
    let beforeFallBack = Date(timeIntervalSince1970: 1_793_512_200) // 2026-11-01 05:50 UTC, 1:50 EDT
    let afterFallBack = beforeFallBack.addingTimeInterval(30 * 60) // 1:20 EST
    let fallNow = beforeFallBack.addingTimeInterval(8 * 3600)
    #expect(newYork(turn(beforeFallBack) + turn(afterFallBack), now: fallNow).keys.sorted() == [id(beforeFallBack)])
    // Clocks go forward at 2:00 on March 8: 1:50 EST, then 3:10 EDT, is 20 minutes.
    let beforeSpring = Date(timeIntervalSince1970: 1_772_952_600) // 2026-03-08 06:50 UTC, 1:50 EST
    let afterSpring = beforeSpring.addingTimeInterval(20 * 60)
    let springNow = at(3, 12, 10, 0, in: calendar)
    let spring = newYork(turn(beforeSpring) + turn(afterSpring), now: springNow)
    #expect(spring.keys.sorted() == [id(beforeSpring)])
    // Days are counted on the calendar across the change: March 6 is within the week of March 12.
    #expect(spring[id(beforeSpring)] == "Sunday\t1:50 AM")
    let friday = at(3, 6, 9, 0, in: calendar)
    let thursday = at(3, 5, 9, 0, in: calendar)
    #expect(newYork(turn(friday), now: springNow)[id(friday)] == "Friday\t9:00 AM")
    #expect(newYork(turn(thursday), now: springNow)[id(thursday)] == "Thu, Mar 5\t9:00 AM")
  }

  /// A week ago today is a date, never the weekday that also names today.
  @Test func aWeekAgoIsADate() {
    let now = at(10, 12, 9, 41)
    let lastMonday = at(10, 5, 10, 0)
    #expect(stamps(turn(lastMonday), now: now)[id(lastMonday)] == "Mon, Oct 5\t10:00 AM")
  }

  @Test func insertsEachStampAboveItsMessage() {
    let now = at(10, 12, 9, 41)
    let items = turn(at(10, 11, 9, 0)) + turn(at(10, 12, 9, 0))
    let entries = TranscriptTimeStamps.inserting(stamps(items, now: now), into: TranscriptEntry.build(from: items))
    let kinds = entries.map { entry -> String in
      if TranscriptTimeStamps.isStamp(entry) { return "stamp" }
      if case .userGroup = entry { return "user" }
      if case .replyEnd = entry { return "end" }
      return "reply"
    }
    #expect(kinds == ["stamp", "user", "reply", "end", "stamp", "user", "reply", "end"])
    // Above the user message it dates: 16 over, 4 under.
    #expect(entries[0].rowInsets.top == TranscriptMetrics.sectionHalf)
    #expect(entries[0].rowInsets.bottom == TranscriptMetrics.compact)
  }

  @Test func readsAsDayCommaTime() {
    #expect(TranscriptTimeStamps.accessibilityLabel("Wednesday\t8:24 AM") == "Wednesday, 8:24 AM")
    #expect(TranscriptTimeStamps.accessibilityLabel("2:10 PM") == "2:10 PM")
  }

  @Test func followsTheLocale() {
    let german = Locale(identifier: "de_DE")
    var calendar = self.calendar
    calendar.locale = german
    let now = at(10, 12, 9, 41)
    let wednesday = at(10, 7, 8, 24)
    let today = at(10, 12, 8, 0)
    let result = TranscriptTimeStamps.stamps(in: turn(wednesday) + turn(today), now: now, calendar: calendar, locale: german)
    #expect(result[id(wednesday)] == "Mittwoch\t8:24")
    #expect(result[id(today)] == "Heute\t8:00")
  }
}
