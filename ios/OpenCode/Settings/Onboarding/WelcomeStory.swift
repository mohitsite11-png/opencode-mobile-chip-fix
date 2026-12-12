import SwiftUI

/// The welcome scene's timing and springs (Tuning › Welcome).
nonisolated enum WelcomeTunables {
  static let words = Tunable<Double>("welcome.story.words", "Dictation, words a second", default: 3.2, in: 1.5...6, step: 0.1)
  static let stream = Tunable<Double>("welcome.story.stream", "Reply, words a second", default: 14, in: 6...30, step: 1)
  static let travel = Tunable<Double>("welcome.story.travel", "Message travel", default: 0.75, in: 0.3...1.4, step: 0.05)
  static let browse = Tunable<Double>("welcome.story.browse", "Browser before the edit", default: 0.8, in: 0.3...2, step: 0.05)
  static let proof = Tunable<Double>("welcome.story.proof", "Edited page before screenshot", default: 0.6, in: 0.2...2, step: 0.05)
  static let hold = Tunable<Double>("welcome.story.hold", "Hold the result", default: 1.6, in: 0.5...6, step: 0.1)
  static let lead = Tunable<Double>("welcome.story.lead", "Wait before dictating", default: 1.5, in: 0...4, step: 0.1)
  static let dim = Tunable<Double>("welcome.story.dim", "Unfocused device dim", default: 0.42, in: 0...0.8, step: 0.01)
}

nonisolated extension WelcomeTunables {
  static let devices = TunableSpring("welcome.motion.devices", "Devices settle", duration: 0.8, bounce: 0.12)
  static let intro = TunableSpring("welcome.motion.intro", "Copy entrance", duration: 0.6, bounce: 0)
  static let focus = TunableSpring("welcome.motion.focus", "Focus shift", duration: 0.65, bounce: 0)
  static let enter = TunableSpring("welcome.motion.enter", "Rows enter", duration: 0.42, bounce: 0)
  static let lift = TunableSpring("welcome.motion.lift", "Bubble lift", duration: 0.52, bounce: 0.08)
  static let grow = TunableSpring("welcome.motion.grow", "Button grows", duration: 0.48, bounce: 0.15)
  static let replace = TunableSpring("welcome.motion.replace", "Loop restart", duration: 0.55, bounce: 0)
  static let step = TunableSpring("welcome.motion.step", "Next step", duration: 0.55, bounce: 0)
  static let pearlArc = Tunable<CGFloat>("welcome.motion.pearlArc", "Light arc lift", default: 0.25, in: 0.05...0.5, step: 0.01)
  static let shotArc = Tunable<CGFloat>("welcome.motion.shotArc", "Screenshot arc lift", default: 0.16, in: 0.02...0.4, step: 0.01)
  static let shotScale = Tunable<CGFloat>("welcome.motion.shotScale", "Screenshot apex lift", default: 0.09, in: 0...0.25, step: 0.01)

  /// Lists every knob up front: most are read only inside the running story.
  static func register() {
    let store = TuningStore.shared
    store.register(words, stream, travel, browse, proof, hold, lead, dim)
    store.register(pearlArc, shotArc, shotScale)
    for spring in [devices, intro, focus, enter, lift, grow, replace, step] {
      store.register(spring)
    }
  }
}

extension TuningContext {
  static let welcome = TuningContext("welcome", label: "Welcome")
}

/// The story the scene tells, as times in story seconds: the person dictates
/// a task on the phone and sends it; OpenCode on the laptop reads the repo,
/// opens OpenCode's own dark-mode site in a browser, edits `Hero.tsx`, watches
/// the “Download for iPhone” button spring open and takes a screenshot; the
/// screenshot and reply land on the phone; the person dictates “Ship it” and
/// the laptop runs `git push`. Every frame is a pure function of time, so the
/// loop never accumulates state and Reduce Motion draws the proof moment.
nonisolated struct WelcomeStory: Equatable, Sendable {
  static let prompt = "Add an iPhone download button and show me"
  static let shipIt = "Ship it"
  static let reply = "Done: added the Download for iPhone button to `Hero.tsx` on the home page."
  static let title = "Download for iPhone"
  static let project = "opencode"
  static let promptWords = words(prompt)
  static let shipWords = words(shipIt)
  static let replyWords = words(reply)

  static func words(_ text: String) -> [String] {
    text.split(separator: " ").map(String.init)
  }

  var words = 3.2
  var stream = 14.0
  var travel = 0.75
  var browse = 0.8
  var proof = 0.6
  var hold = 1.6
  var dim = 0.42
  var enter = Spring(duration: 0.42, bounce: 0)
  var lift = Spring(duration: 0.52, bounce: 0.08)
  var grow = Spring(duration: 0.48, bounce: 0.15)
  var focus = Spring(duration: 0.65, bounce: 0)
  var replace = Spring(duration: 0.55, bounce: 0)
  var pearlArc: CGFloat = 0.25
  var shotArc: CGFloat = 0.16
  var shotScale: CGFloat = 0.09

  /// The tuned story.
  static var tuned: WelcomeStory {
    WelcomeStory(
      words: WelcomeTunables.words.value, stream: WelcomeTunables.stream.value,
      travel: WelcomeTunables.travel.value, browse: WelcomeTunables.browse.value,
      proof: WelcomeTunables.proof.value, hold: WelcomeTunables.hold.value, dim: WelcomeTunables.dim.value,
      enter: WelcomeTunables.enter.spring, lift: WelcomeTunables.lift.spring, grow: WelcomeTunables.grow.spring,
      focus: WelcomeTunables.focus.spring, replace: WelcomeTunables.replace.spring,
      pearlArc: WelcomeTunables.pearlArc.value, shotArc: WelcomeTunables.shotArc.value,
      shotScale: WelcomeTunables.shotScale.value
    )
  }

  // The prompt.
  let listen = 0.5
  /// The first word lands this long after the mic opens.
  let firstWord = 0.35
  var promptEnd: Double { listen + firstWord + Double(Self.promptWords.count) / words }
  var send: Double { promptEnd + 0.28 }
  var launch: Double { send + 0.08 }
  var arrive: Double { launch + travel }
  var titled: Double { arrive + 0.9 }

  // The laptop's work.
  var explore: Double { arrive + 0.3 }
  var open: Double { explore + 0.52 }
  var edit: Double { open + browse }
  var grown: Double { edit + 0.28 }
  var shot: Double { grown + proof }
  var close: Double { shot + 0.42 }
  var deskReply: Double { shot + 0.35 }

  // The screenshot comes back.
  var back: Double { shot + 0.06 }
  var land: Double { back + travel }
  var phoneReply: Double { land + 0.16 }
  var streaming: Double { Double(Self.replyWords.count) / stream }
  var replied: Double { phoneReply + streaming }

  // “Ship it”.
  var again: Double { replied + 0.5 }
  var shipEnd: Double { again + firstWord + Double(Self.shipWords.count) / words }
  var send2: Double { shipEnd + 0.24 }
  var launch2: Double { send2 + 0.08 }
  var arrive2: Double { launch2 + travel }
  var run2: Double { arrive2 + 0.36 }

  var end: Double { run2 + hold }
  var loop: Double { end + replace.duration + 0.2 }
  /// The proof moment, for Reduce Motion: the screenshot and the reply on both screens.
  var still: Double { replied + 0.3 }

  /// Spring progress (0 → 1, overshooting with bounce) `tau` seconds after it starts.
  static func progress(_ tau: Double, _ spring: Spring) -> Double {
    tau <= 0 ? 0 : spring.value(target: 1.0, time: tau)
  }

  /// A row's entrance progress, from story time `start`.
  func entered(_ t: Double, at start: Double, _ spring: Spring? = nil) -> Double {
    Self.progress(t - start, spring ?? enter)
  }

  /// Words heard of an utterance whose mic opened at `start`: fractional,
  /// so each word can fade in as it's heard.
  func heard(_ t: Double, from start: Double) -> Double {
    max(0, (t - start - firstWord) * words + 1)
  }

  /// The scene at story time `t`. `focusOn` fades the focus dim in after
  /// the entrance; `reduced` drops the lights and dims.
  func frame(at t: Double, focusOn: Double = 1, reduced: Bool = false) -> WelcomeFrame {
    var f = WelcomeFrame()
    f.pearlArc = pearlArc
    f.shotArc = shotArc
    f.shotScale = shotScale
    let loopFade = reduced ? 0 : entered(t, at: end, replace)
    let live = 1 - loopFade
    f.transcript = live
    f.loopBlur = 4 * loopFade

    // The phone's composer: the mic opens, words arrive, ↑ sends.
    let secondUtterance = t >= again - 0.2
    let listenAt = secondUtterance ? again : listen
    let sendAt = secondUtterance ? send2 : send
    let wordCount = secondUtterance ? Self.shipWords.count : Self.promptWords.count
    f.utterance = secondUtterance ? 1 : 0
    f.dictation = entered(t, at: listenAt) * (1 - entered(t, at: sendAt))
    f.heard = min(Double(wordCount) + 2, heard(t, from: listenAt))
    f.draft = 1 - (entered(t, at: sendAt) * 4).clamped01
    // The words' line opens over the bar as the first word is heard.
    f.lines = entered(t, at: listenAt + firstWord - 0.08) * (1 - entered(t, at: sendAt + 0.05))
    f.voice = reduced ? 0 : Self.voice(t - listenAt - firstWord + 0.12, words: wordCount, rate: words) * (1 - entered(t, at: sendAt))

    // The phone's transcript.
    f.prompt = t >= send ? entered(t, at: send, lift) : 0
    f.toolCount = t >= land ? 5 : t >= edit ? 4 : t >= open ? 3 : t >= explore ? 2 : 0
    f.tools = entered(t, at: explore)
    // The screenshot's slot opens while it flies; once it lands the resting
    // tile is 100% opaque immediately underneath the cooling carrier so two
    // half-alpha layers never dip to 75%.
    f.screenshotSlot = entered(t, at: back + 0.12)
    f.screenshot = t >= land ? 1 : 0
    f.reply = entered(t, at: phoneReply)
    f.replyWords = (t - phoneReply) * stream
    f.working = entered(t, at: send + 0.24) * (1 - entered(t, at: replied))
    f.ship = t >= send2 ? entered(t, at: send2, lift) : 0
    f.working2 = entered(t, at: send2 + 0.24)
    f.named = t >= titled && live > 0.5

    // The laptop.
    f.deskPrompt = entered(t, at: arrive - 0.06)
    f.explore = entered(t, at: explore)
    f.explored = entered(t, at: open - 0.1)
    f.browse = entered(t, at: open)
    f.edit = entered(t, at: edit)
    f.edited = entered(t, at: grown)
    f.screenshotRow = entered(t, at: shot)
    f.deskWords = (t - deskReply) * stream
    f.deskReply = entered(t, at: deskReply)
    f.deskShip = entered(t, at: arrive2 - 0.06)
    f.run = entered(t, at: run2)
    f.deskWorking = (entered(t, at: arrive) * (1 - entered(t, at: deskReply + streaming)) + entered(t, at: arrive2)) * live
    f.deskNamed = entered(t, at: titled) * live
    f.followUp = entered(t, at: arrive) * live

    // The browser: it opens on the dark OpenCode page, hot-reloads the edit
    // as the button grows, flashes the screenshot, and recedes as the
    // screenshot lifts toward the phone.
    f.browser = entered(t, at: open) * (1 - entered(t, at: close))
    let reloadProgress = ((t - edit) / 0.28).clamped01
    f.reload = 1 - pow(1 - reloadProgress, 2.2)
    f.reloading = ((t - edit) / 0.06).clamped01 * (1 - ((t - grown - 0.04) / 0.24).clamped01)
    f.buttonGrow = entered(t, at: grown, grow)
    f.buttonSheen = reduced ? 0 : ((t - grown - 0.05) / 0.46).clamped01
    f.browserRecede = reduced ? 0 : entered(t, at: back)
    f.flash = reduced ? 0 : Self.flash(t - shot)

    // The eye: the phone while dictating, the laptop while it works, the
    // phone for the proof and “Ship it”, the laptop as it ships.
    if !reduced {
      let laptopFocus = (entered(t, at: send + 0.1, focus) - entered(t, at: back + 0.22, focus) + entered(t, at: send2 + 0.1, focus)) * live
      f.laptopDim = dim * focusOn * (1 - laptopFocus)
      f.phoneDim = dim * focusOn * laptopFocus
      f.outbound = flight(t - launch, live)
      f.inbound = flight(t - back, live)
      f.outbound2 = flight(t - launch2, live)
    }
    return f
  }

  /// A flight `tau` seconds after it leaves, or nil when it isn't in the air
  /// or landing.
  private func flight(_ tau: Double, _ multiplier: Double) -> WelcomeFrame.Flight? {
    guard tau >= 0, tau <= travel + WelcomeFrame.Flight.afterglow, multiplier > 0.001 else { return nil }
    return WelcomeFrame.Flight(tau: tau, travel: travel, opacity: multiplier)
  }

  /// The mic's level `tau` seconds into an utterance of `words` words: a
  /// syllable-paced envelope while speaking, silence before and after.
  static func voice(_ tau: Double, words: Int, rate: Double) -> Double {
    let span = Double(words) / rate
    guard tau > 0, tau < span + 0.15 else { return 0 }
    let envelope = (tau / 0.12).clamped01 * (1 - ((tau - span) / 0.15).clamped01)
    let syllables = 0.5 + 0.5 * sin(tau * rate * 2.1 * .pi * 2)
    let phrase = 0.75 + 0.25 * sin(tau * 1.3 * .pi * 2 + 0.6)
    return envelope * (0.28 + 0.6 * syllables * phrase)
  }

  /// The screenshot's flash: up in a few frames, cooling smoothly over a third of a second.
  static func flash(_ tau: Double) -> Double {
    guard tau > 0 else { return 0 }
    let cool = 1 - ((tau - 0.04) / 0.34).clamped01
    return (tau / 0.04).clamped01 * cool * cool
  }
}

/// One drawn moment of the story: what each device shows, mostly 0…1
/// progress values.
nonisolated struct WelcomeFrame: Equatable, Sendable {
  /// A message's light in the air: `tau` seconds since it left a trip of `travel` seconds.
  struct Flight: Equatable, Sendable {
    /// How long the light glows where it landed.
    static let afterglow = 0.45
    var tau: Double
    var travel: Double
    var opacity: Double
  }

  var transcript = 1.0
  var loopBlur = 0.0
  var pearlArc: CGFloat = 0.25
  var shotArc: CGFloat = 0.16
  var shotScale: CGFloat = 0.09

  // Phone composer.
  var utterance = 0
  var dictation = 0.0
  var heard = 0.0
  var draft = 1.0
  var lines = 0.0
  var voice = 0.0

  // Phone transcript.
  var prompt = 0.0
  var toolCount = 0
  var tools = 0.0
  var screenshotSlot = 0.0
  var screenshot = 0.0
  var reply = 0.0
  var replyWords = 0.0
  var working = 0.0
  var ship = 0.0
  var working2 = 0.0
  var named = false

  // Laptop.
  var deskPrompt = 0.0
  var explore = 0.0
  var explored = 0.0
  var browse = 0.0
  var edit = 0.0
  var edited = 0.0
  var screenshotRow = 0.0
  var deskReply = 0.0
  var deskWords = 0.0
  var deskShip = 0.0
  var run = 0.0
  var deskWorking = 0.0
  var deskNamed = 0.0
  var followUp = 0.0
  var browser = 0.0
  var reload = 0.0
  var reloading = 0.0
  var buttonGrow = 0.0
  var buttonSheen = 0.0
  var browserRecede = 0.0
  var flash = 0.0

  var laptopDim = 0.0
  var phoneDim = 0.0
  var outbound: Flight?
  var inbound: Flight?
  var outbound2: Flight?
}

nonisolated extension Double {
  /// Clamped to 0…1.
  var clamped01: Double { min(max(self, 0), 1) }
}
