import Foundation
import Testing
@testable import OpenCode

/// The connection card's status machine and beat shapes
/// (`prototypes/settings-connection`, round 4): the status follows the
/// trace, so each change lands at its moment on it.
struct ConnectionHealthTests {
  private typealias Health = ConnectionHealth

  /// A check that leaves at `t` and is answered `milliseconds` later.
  private func beat(_ health: inout Health, at t: Double, milliseconds: Int) -> Double {
    let id = health.beginCheck(at: t)
    let arrival = t + Double(milliseconds) / 1000
    health.answer(id, milliseconds: milliseconds, at: arrival)
    return t + BeatShape(milliseconds: milliseconds).spike
  }

  @Test func connectedLandsOnTheFirstFullBeatsSpike() throws {
    var health = Health(link: .reconnecting, at: 0)
    #expect(health.display.status == .reconnecting)
    health.setLink(.connected, at: 1)
    #expect(health.display.status == .reconnecting, "Reconnected, the card waits for the trace")
    let due = try #require(health.nextCheck)
    #expect(abs(due - 1.15) < 1e-9, "Checks at once on reconnect")
    let spike = beat(&health, at: due, milliseconds: 40)
    health.advance(to: spike - 0.001)
    #expect(health.display.status == .reconnecting, "Not before the spike")
    health.advance(to: spike)
    #expect(health.display == .init(status: .connected, milliseconds: 40, target: nil))
  }

  @Test func reconnectingLandsWhenTheFirstUnansweredCheckWouldHaveBeenAnswered() throws {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    health.setLink(.reconnecting, at: 10)
    #expect(health.display.status == .connected, "The link changed; the trace hasn't shown it yet")
    let due = try #require(health.nextCheck)
    #expect(abs(due - 10.3) < 1e-9)
    _ = health.beginCheck(at: due)
    health.advance(to: due + Health.reconnectingDelay - 0.01)
    #expect(health.display.status == .connected)
    health.advance(to: due + Health.reconnectingDelay)
    #expect(health.display == .init(status: .reconnecting, milliseconds: nil, target: nil))
    #expect(health.nextCheck.map { abs($0 - (due + Health.reconnectingCadence)) < 1e-9 } == true)
  }

  @Test func anAnswerWhileReconnectingDrawsItsSpikeButKeepsTheStatus() {
    var health = Health(link: .reconnecting, at: 0)
    let spike = beat(&health, at: 0.3, milliseconds: 30)
    health.advance(to: spike + 1)
    #expect(health.display.status == .reconnecting, "Home's reconnect decides, not a check")
    #expect(health.beats.last?.outcome == .answered(milliseconds: 30))
  }

  @Test func offlineShowsAtOnceAndDropsWaitingChanges() {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    let spike = beat(&health, at: 0, milliseconds: 500)
    health.setLink(.offline, at: 0.4)
    #expect(health.display == .init(status: .offline, milliseconds: nil, target: nil))
    health.advance(to: spike + 1)
    #expect(health.display.status == .offline, "A spike scheduled before the drop doesn't bring it back")
    #expect(health.nextCheck == nil, "No checks while offline; Retry is the way back")
  }

  @Test func redOnlyWhileActuallyOffline() {
    var health = Health(link: .connected, at: 0)
    health.setLink(.offline, at: 2)
    #expect(health.isRed(at: 3))
    #expect(!health.isRed(at: 1))
    health.setLink(.reconnecting, at: 5)
    #expect(health.isOffline(at: 3), "The flat stretch stays flat")
    #expect(!health.isRed(at: 3), "but goes back to pearl once Retry starts")
    #expect(!health.isOffline(at: 5.5))
  }

  @Test func switchingShowsAtOnceAndSweepsTheTraceClear() {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    let before = health.origin(at: 9.9)
    health.setLink(.switching(to: "studio"), at: 10)
    #expect(health.display == .init(status: .switching, milliseconds: nil, target: "studio"))
    #expect(health.eraseStart == 10)
    #expect(health.clearAt == 10 + Health.eraseDuration)
    #expect(health.origin(at: 10.5) == before, "The pen carries on while the old trace is erased")
    #expect(health.origin(at: health.clearAt) == health.clearAt, "then starts again at the left")
    #expect(health.nextCheck == nil)
    health.setLink(.connected, at: 11)
    #expect(health.display.status == .switching, "The new server is named on its first beat")
    let spike = beat(&health, at: 11.15, milliseconds: 6)
    health.advance(to: spike)
    #expect(health.display.status == .connected)
  }

  /// Race A: a Reconnecting scheduled for its moment on the trace must not
  /// land after the link has already come back.
  @Test func aFastReconnectCancelsTheWaitingReconnecting() throws {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    health.setLink(.reconnecting, at: 10)
    let due = try #require(health.nextCheck)
    _ = health.beginCheck(at: due)
    #expect(health.changes.contains { $0.display.status == .reconnecting }, "Reconnecting waits for its moment")
    health.setLink(.connected, at: due + 0.1)
    #expect(!health.changes.contains { $0.display.status == .reconnecting })
    health.advance(to: due + Health.reconnectingDelay + 0.01)
    #expect(health.display.status == .connected, "Connected never flips back to Reconnecting")
    let spike = beat(&health, at: try #require(health.nextCheck), milliseconds: 30)
    health.advance(to: spike)
    #expect(health.display == .init(status: .connected, milliseconds: 30, target: nil))
  }

  /// Race B: a check that left while reconnecting and goes unanswered after
  /// the link came back says nothing about the new connection.
  @Test func aCheckFromBeforeTheConnectionDoesNotMakeItUnstable() throws {
    var health = Health(link: .reconnecting, at: 0)
    let early = health.beginCheck(at: 0.3)
    health.setLink(.connected, at: 0.5)
    health.advance(to: 0.3 + Health.answerDeadline + 0.01)
    #expect(health.beats.first { $0.id == early }?.outcome == .unanswered)
    #expect(!health.changes.contains { $0.display.status == .unstable })
    #expect(health.display.status != .unstable)
    let spike = beat(&health, at: try #require(health.nextCheck), milliseconds: 35)
    health.advance(to: max(spike, 2))
    #expect(health.display == .init(status: .connected, milliseconds: 35, target: nil))
    // The same for a check that fails outright after the link came back.
    var failed = Health(link: .reconnecting, at: 0)
    let id = failed.beginCheck(at: 0.3)
    failed.setLink(.connected, at: 0.5)
    failed.fail(id, at: 0.6)
    failed.advance(to: 0.6)
    #expect(failed.display.status != .unstable)
  }

  /// A switch: the old server's checks, still out, never mark the new one
  /// Unstable, and its first beat replaces Switching.
  @Test func aSwitchLeavesSwitchingOnTheNewServersFirstBeat() throws {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    _ = health.beginCheck(at: 9.9)
    health.setLink(.switching(to: "studio"), at: 10)
    health.setLink(.connected, at: 10.4)
    health.advance(to: 11.2)
    #expect(health.display.status == .switching, "The old server's dropped check doesn't end the switch")
    let spike = beat(&health, at: try #require(health.nextCheck), milliseconds: 5)
    health.advance(to: spike)
    #expect(health.display == .init(status: .connected, milliseconds: 5, target: nil))
  }

  /// A refused password: Sign-in failed at once, the trace flat and red, and
  /// no checks until the server is edited.
  @Test func aRefusedPasswordIsSignInFailedWithoutChecks() {
    var health = Health(link: .connected, at: 0, milliseconds: 38)
    let spike = beat(&health, at: 0, milliseconds: 400)
    health.setLink(.rejected, at: 0.2)
    #expect(health.display == .init(status: .signInFailed, milliseconds: nil, target: nil))
    health.advance(to: spike + 1)
    #expect(health.display.status == .signInFailed)
    #expect(health.nextCheck == nil)
    #expect(health.isRed(at: 0.5))
    let opened = Health(link: .rejected, at: 0)
    #expect(opened.display.status == .signInFailed && opened.isRed(at: 0))
    #expect(ConnectionMonitor.link(.disconnected, credentialsRejected: true) == .rejected)
    let studio = OpenCodeServer(url: "http://192.168.1.40:4096", username: "opencode", password: "", name: "studio")
    #expect(ConnectionMonitor.link(.connected, switchingTo: studio) == .switching(to: "studio"), "A switch wins")
  }

  @Test func anUnansweredCheckIsUnstableAtItsDeadlineKeepingTheLastNumber() {
    var health = Health(link: .connected, at: 0)
    health.advance(to: beat(&health, at: 0, milliseconds: 41))
    let id = health.beginCheck(at: 2)
    health.advance(to: 2 + Health.answerDeadline - 0.01)
    #expect(health.display.status == .connected)
    health.advance(to: 2 + Health.answerDeadline + 0.01)
    #expect(health.display == .init(status: .unstable, milliseconds: 41, target: nil))
    // A late answer stays a dropped beat.
    health.answer(id, milliseconds: 1300, at: 3.3)
    #expect(health.beats.first { $0.id == id }?.outcome == .unanswered)
  }

  @Test func unstableHoldsUntilFiveCleanChecks() {
    var health = Health(link: .connected, at: 0)
    _ = health.beginCheck(at: 0)
    health.advance(to: 1.5)
    #expect(health.display.status == .unstable)
    var t = 2.0
    for k in 1...5 {
      health.advance(to: beat(&health, at: t, milliseconds: 40))
      #expect(health.display.status == (k < 5 ? .unstable : .connected), "check \(k)")
      t += Health.cadence
    }
  }

  @Test func aFailedCheckIsUnansweredAtOnce() {
    var health = Health(link: .connected, at: 0)
    let id = health.beginCheck(at: 0)
    health.fail(id, at: 0.1)
    health.advance(to: 0.1)
    #expect(health.display.status == .unstable)
  }

  @Test func slowFromTheMedianOfTheLastThreeRoundTrips() {
    var health = Health(link: .connected, at: 0)
    health.advance(to: beat(&health, at: 0, milliseconds: 40))
    health.advance(to: beat(&health, at: 2, milliseconds: 480))
    #expect(health.display.status == .connected, "One slow answer is a blip")
    health.advance(to: beat(&health, at: 4, milliseconds: 520))
    #expect(health.display == .init(status: .slow, milliseconds: 347, target: nil), "The number is the average")
    health.advance(to: beat(&health, at: 6, milliseconds: 35))
    health.advance(to: beat(&health, at: 8, milliseconds: 30))
    #expect(health.display == .init(status: .connected, milliseconds: 195, target: nil))
  }

  /// Like a game's ping: the number is the rolling average of the last
  /// `averaged` answers, so one slow answer nudges it instead of jolting it.
  @Test func theNumberIsARollingAverageOfTheLastThreeAnswers() {
    var health = Health(link: .connected, at: 0)
    for (k, (ms, shown)) in [(30, 30), (90, 60), (30, 50), (30, 50), (30, 30)].enumerated() {
      health.advance(to: beat(&health, at: Double(k) * Health.cadence, milliseconds: ms))
      #expect(health.display.milliseconds == shown, "check \(k + 1)")
    }
    // A drop doesn't count toward the average; it keeps the number.
    _ = health.beginCheck(at: 10)
    health.advance(to: 10 + Health.answerDeadline + 0.01)
    #expect(health.display == .init(status: .unstable, milliseconds: 30, target: nil))
    health.advance(to: beat(&health, at: 12, milliseconds: 80))
    #expect(health.display.milliseconds == 47)
  }

  /// The number Settings opens on averages in until three real answers
  /// arrive, so the first check doesn't jump from it; a new link drops it.
  @Test func theOpeningNumberAveragesInUntilThreeAnswers() {
    var health = Health(link: .connected, at: 0, milliseconds: 100)
    #expect(health.display.milliseconds == 100)
    health.advance(to: beat(&health, at: 0, milliseconds: 40))
    #expect(health.display.milliseconds == 70)
    for k in 1...2 { health.advance(to: beat(&health, at: Double(k) * Health.cadence, milliseconds: 40)) }
    #expect(health.display.milliseconds == 40, "Three answers fill the window")

    var reconnected = Health(link: .connected, at: 0, milliseconds: 100)
    reconnected.setLink(.reconnecting, at: 1)
    reconnected.setLink(.connected, at: 2)
    reconnected.advance(to: beat(&reconnected, at: 2.15, milliseconds: 40))
    #expect(reconnected.display.milliseconds == 40, "A new connection starts its own average")
  }

  @Test func checkCadence() {
    var health = Health(link: .connected, at: 0)
    #expect(health.nextCheck == 0, "Checks at once")
    _ = health.beginCheck(at: 0)
    #expect(health.nextCheck == Health.cadence)
    health.setLink(.reconnecting, at: 1)
    _ = health.beginCheck(at: 1.3)
    #expect(health.nextCheck == 1.3 + Health.reconnectingCadence)
    health.setLink(.offline, at: 2)
    #expect(health.nextCheck == nil)
  }

  @Test func nextWakeIsTheEarliestDeadlineChangeOrCheck() {
    var health = Health(link: .connected, at: 0)
    _ = health.beginCheck(at: 0)
    #expect(health.nextWake.map { abs($0 - (Health.answerDeadline + 0.01)) < 1e-9 } == true)
  }

  // MARK: Beat shapes

  @Test func fastBeatsAreTallAndCrispSlowOnesLowAndWide() {
    let fast = BeatShape(milliseconds: 30), slow = BeatShape(milliseconds: 600)
    #expect(fast.height > slow.height)
    #expect(fast.width < slow.width)
    #expect(fast.gap < slow.gap)
    var last = BeatShape(milliseconds: 0)
    for ms in stride(from: 10, through: 1200, by: 10) {
      let shape = BeatShape(milliseconds: ms)
      #expect(shape.height <= last.height && shape.width >= last.width && shape.gap >= last.gap, "\(ms) ms")
      last = shape
    }
  }

  @Test func theSpikeNeverComesBeforeItsAnswer() {
    for ms in stride(from: 0, through: 1200, by: 25) {
      #expect(BeatShape(milliseconds: ms).gap >= Double(ms) / 1000, "\(ms) ms")
    }
  }

  @Test func anUnansweredBeatIsOnlyItsPWave() {
    let samples = stride(from: 0.0, through: 2.0, by: 0.002)
    let dropped = samples.map { BeatShape.value($0, .unanswered) }.max() ?? 0
    let answered = samples.map { BeatShape.value($0, .answered(milliseconds: 38)) }.max() ?? 0
    let slow = samples.map { BeatShape.value($0, .answered(milliseconds: 600)) }.max() ?? 0
    #expect(dropped < 0.25)
    #expect(answered > 0.8)
    #expect(slow < answered && slow > dropped)
  }

  @Test func offlineFlattensTheTrace() {
    let beats = [ConnectionHealth.Beat(id: 1, time: 0, outcome: .answered(milliseconds: 38))]
    let peak = BeatShape(milliseconds: 38).spike
    #expect(ConnectionTrace.signal(at: peak, beats: beats, offline: { _ in false }) > 0.5)
    #expect(ConnectionTrace.signal(at: peak, beats: beats, offline: { _ in true }) == 0)
  }

  @Test func stillTracesMatchTheirState() {
    let connected = ConnectionTrace.stillBeats(.init(status: .connected, milliseconds: 38), at: 100)
    #expect(connected.count == 5 && connected.allSatisfy { $0.outcome == .answered(milliseconds: 38) })
    let reconnecting = ConnectionTrace.stillBeats(.init(status: .reconnecting), at: 100)
    #expect(reconnecting.allSatisfy { $0.outcome == .unanswered })
    #expect(ConnectionTrace.stillBeats(.init(status: .unstable, milliseconds: 80), at: 100).contains { $0.outcome == .unanswered })
    #expect(ConnectionTrace.stillBeats(.init(status: .offline), at: 100).isEmpty)
    #expect(ConnectionTrace.stillBeats(.init(status: .switching, target: "studio"), at: 100).isEmpty)
  }

  // MARK: Names and routes

  /// ULA and link-local prefixes count only for parsed IPv6 literals; names
  /// that happen to start with them are public.
  @Test func routesClassifyParsedAddressesNotSpellings() {
    let cases: [(String, ConnectionRoute)] = [
      ("https://fd.example.com", .internet),
      ("https://fc.example.com:8443", .internet),
      ("https://fe80.example.com", .internet),
      ("http://[fc00::1]:4096", .localNetwork),
      ("http://[fd12::1]:4096", .localNetwork),
      ("http://[FD12:3456::1]:4096", .localNetwork),
      ("http://[fe80::1%25en0]:4096", .localNetwork),
      ("http://[febf::1]:4096", .localNetwork),
      ("http://[fec0::1]:4096", .internet),
      ("http://[fd7a:115c:a1e0::1]:4096", .tailscale),
      ("http://[2606:4700:4700::1111]:4096", .internet),
      ("http://100.64.0.1:4096", .tailscale),
      ("http://100.101.102.103:4096", .tailscale),
      ("http://100.128.0.1:4096", .internet),
      ("https://box.tail1234.ts.net", .tailscale),
      ("http://192.168.1.20:4096", .localNetwork),
      ("http://10.0.0.5:4096", .localNetwork),
      ("http://172.16.0.1:4096", .localNetwork),
      ("http://172.32.0.1:4096", .internet),
      ("http://169.254.1.1:4096", .localNetwork),
      ("http://studio.local:4096", .localNetwork),
      ("http://localhost:4096", .loopback),
      ("http://127.0.0.1:4096", .loopback),
      ("http://[::1]:4096", .loopback),
      ("http://127.0.0.2:4096", .loopback),
      ("http://127.255.255.254:4096", .loopback),
      ("http://[::ffff:127.0.0.1]:4096", .loopback),
      ("http://[::ffff:192.168.1.20]:4096", .localNetwork),
      ("http://[::ffff:c0a8:114]:4096", .localNetwork),
      ("http://[::ffff:10.0.0.5]:4096", .localNetwork),
      ("http://[::ffff:100.64.0.1]:4096", .tailscale),
      ("http://[::ffff:203.0.113.9]:4096", .internet),
      ("http://[::ffff:0:192.168.1.20]:4096", .internet),
      ("http://203.0.113.9:4096", .internet),
      ("https://example.com", .internet),
      ("http://10.0.0.5.example.com", .internet),
    ]
    for (url, route) in cases {
      #expect(ConnectionRoute(url: url) == route, "\(url)")
    }
    #expect(OpenCodeServer.reachabilityRank("https://fd.example.com") == 0)
    #expect(OpenCodeServer.reachabilityRank("https://fcm.example.com") == 0)
    #expect(OpenCodeServer.reachabilityRank("http://[fc00::1]:4096") == 5)
    #expect(OpenCodeServer.reachabilityRank("http://[fd7a:115c:a1e0::1]:4096") == 3)
    #expect(OpenCodeServer.reachabilityRank("http://localhost:4096") == 7)
    #expect(OpenCodeServer.reachabilityRank("http://127.0.0.2:4096") == 7)
    #expect(OpenCodeServer.reachabilityRank("http://[::ffff:127.0.0.1]:4096") == 7)
    #expect(OpenCodeServer.reachabilityRank("http://[::ffff:192.168.1.20]:4096") == 5)
    #expect(OpenCodeServer.reachabilityRank("http://[::ffff:100.64.0.1]:4096") == 3)
    #expect(OpenCodeServer.reachabilityRank("http://[::ffff:203.0.113.9]:4096") == 1)
    #expect(OpenCodeServer.isLoopback("http://127.0.0.2:4096"))
    #expect(OpenCodeServer.reachabilityRank("not a url") == 8)
    #expect(OpenCodeServer.isLoopback("http://[::1]:4096"))
    #expect(!OpenCodeServer.isLoopback("http://localhost.example.com"))
  }

  @Test func lookupAddressesAreParsedIPsOnly() {
    func lookup(_ url: String) -> String? {
      ServerCardName.lookupAddress(OpenCodeServer(url: url, username: "opencode", password: ""))
    }
    #expect(lookup("http://100.101.102.103:4096") == "100.101.102.103")
    #expect(lookup("http://[fd12::1]:4096") == "fd12::1")
    #expect(lookup("https://fd.example.com") == nil)
    #expect(lookup("http://127.0.0.1:4096") == nil)
    #expect(lookup("http://[::1]:4096") == nil)
    #expect(lookup("http://[fe80::1%25en0]:4096") == nil)
  }

  @Test func theCardNamesTheMachineNotItsAddress() {
    let direct = OpenCodeServer(url: "http://100.101.102.103:4096", username: "opencode", password: "")
    #expect(ServerCardName.lookupAddress(direct) == "100.101.102.103")
    #expect(ServerCardName.name(for: direct, resolved: nil) == "Server 103")
    #expect(ServerCardName.name(for: direct, resolved: "my-mac") == "My Mac")
    let loopback = OpenCodeServer(url: "http://127.0.0.1:4117", username: "opencode", password: "")
    #expect(ServerCardName.name(for: loopback, resolved: nil) == "Server 1")
    var named = direct
    named.name = "Work"
    #expect(ServerCardName.name(for: named, resolved: "my-mac") == "Work", "The user's name wins")
    let tailnet = OpenCodeServer(url: "http://100.101.102.103:4096", username: "opencode", password: "",
                                 alternateURLs: ["https://my-mac.tail1234.ts.net"])
    #expect(ServerCardName.name(for: tailnet, resolved: nil) == "My Mac")
    var renamedTailnet = tailnet
    renamedTailnet.name = "studio"
    #expect(ServerCardName.name(for: renamedTailnet, resolved: nil) == "studio", "Custom name on renamed server is preserved")
    #expect(ServerCardName.lookupAddress(OpenCodeServer(url: "https://deadbeef.cafe", username: "", password: "")) == nil)
    #expect(ServerCardName.lookupAddress(OpenCodeServer(url: "http://127.0.0.1:4096", username: "", password: "")) == nil)
  }

  @Test func machineNamesFromReverseLookups() {
    #expect(ServerCardName.machineName(fromReverse: "my-mac.tail1234.ts.net.") == "my-mac")
    #expect(ServerCardName.machineName(fromReverse: "studio.local") == "studio")
    #expect(ServerCardName.machineName(fromReverse: "100.101.102.103") == nil)
    #expect(ServerCardName.machineName(fromReverse: "") == nil)
  }

  // MARK: Presentation

  @Test func statusShowsAGlyphAndTheLiveNumber() {
    let connected = ConnectionStatusPresentation(.init(status: .connected, milliseconds: 38))
    #expect(connected.symbol == "waveform.path.ecg" && connected.milliseconds == 38)
    #expect(connected.spokenStatus == "Connected, 38 milliseconds")
    let reconnecting = ConnectionStatusPresentation(.init(status: .reconnecting, milliseconds: 38))
    #expect(reconnecting.milliseconds == nil && reconnecting.word == "Reconnecting")
    #expect(ConnectionStatusPresentation(.init(status: .switching, target: "studio")).word == "Switching to studio")
    let rejected = ConnectionStatusPresentation(.init(status: .signInFailed))
    #expect(rejected.text == "Sign-in failed · 401" && rejected.symbol == "lock.slash" && rejected.isAlert)
    #expect(rejected.spokenStatus == "Sign-in failed, HTTP 401")
  }

  /// Connected draws in the system green, slow and unstable in orange, and
  /// the rest keep the neutral trace (offline its red). On light it's the
  /// increased-contrast green, readable on the scope's pale well.
  /// WCAG contrast ratio between two sRGB colours.
  private static func contrast(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
    func luminance(_ c: SIMD4<Float>) -> Float {
      func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
      return 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
    }
    let (l1, l2) = (luminance(a), luminance(b))
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  @Test func traceColoursFollowTheStatus() throws {
    let dark = try #require(ConnectionTraceTint.colors(for: .connected, dark: true, highContrast: false))
    #expect(dark.main.y > dark.main.x && dark.main.y > dark.main.z, "Green")
    let light = try #require(ConnectionTraceTint.colors(for: .connected, dark: false, highContrast: false))
    #expect(light.main.y > light.main.x && light.main.y > light.main.z, "Green")
    // Against the scope's well: systemGroupedBackground on light, near black on dark.
    let lightWell = SIMD4<Float>(0xF2, 0xF2, 0xF7, 255) / 255, darkWell = SIMD4<Float>(0x13, 0x13, 0x13, 255) / 255
    #expect(Self.contrast(light.main, lightWell) >= 3, "Readable on light: \(Self.contrast(light.main, lightWell))")
    #expect(Self.contrast(dark.main, darkWell) >= 3, "Readable on dark: \(Self.contrast(dark.main, darkWell))")
    let slow = try #require(ConnectionTraceTint.colors(for: .slow, dark: true, highContrast: false))
    #expect(slow.main.x > slow.main.y && slow.main.y > slow.main.z, "Orange")
    for status in [ConnectionHealth.Status.reconnecting, .switching, .offline, .signInFailed] {
      #expect(ConnectionTraceTint.colors(for: status, dark: true, highContrast: false) == nil, "\(status) keeps its own colour")
    }
  }

  @Test func probeSendsCustomHeadersAndRecordsServerContact() async throws {
    let server = OpenCodeServer(
      url: "http://100.101.102.103:4096",
      username: "opencode",
      password: "secret",
      headers: [
        .init(name: "CF-Access-Client-Id", value: "id-123"),
        .init(name: "CF-Access-Client-Secret", value: "sec-456"),
      ]
    )
    let contact = ServerContact()
    let answer = try await ConnectionProbeClient.liveCheck(server: server, contact: contact) { request in
      #expect(request.url?.absoluteString == "http://100.101.102.103:4096/api/info")
      #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id-123")
      #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "sec-456")
      #expect(request.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
      #expect(NetworkRetry.policy == .once)
      let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
      return (Data(#"{"version":"2.1.0"}"#.utf8), response)
    }
    #expect(answer.version == "2.1.0")
    #expect(answer.milliseconds >= 1)
    #expect(contact.hasAnsweredHTTPOrigin(URL(string: "http://100.101.102.103:4096/api/info")!))
  }
}
