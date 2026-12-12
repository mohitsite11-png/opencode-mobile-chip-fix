import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

struct CaptionRevealTests {
  @Test func queuedWordsAppearAtLeastSpacingApart() {
    var reveal = CaptionReveal()
    reveal.sync([CaptionTarget(id: "user-1", isUser: true, text: "Check the retry test.")])
    #expect(reveal.nextRevealDelay(now: 10) == 0)
    reveal.revealNext(at: 10)
    #expect(reveal.nextRevealDelay(now: 10.02)! > 0.024)
    reveal.revealNext(at: 10.045)
    reveal.revealNext(at: 10.09)
    reveal.revealNext(at: 10.135)
    #expect(reveal.lines[0].revealedAt == [10, 10.045, 10.09, 10.135])
    #expect(reveal.nextRevealDelay(now: 11) == nil)
  }

  @Test func openingOntoACallShowsEverythingAtOnce() {
    var reveal = CaptionReveal()
    reveal.sync([CaptionTarget(id: "user-1", isUser: true, text: "Hello there")], revealed: true)
    #expect(!reveal.hasQueued)
  }

  @Test func liveReplyHoldsBackItsUnfinishedWordAndKeepsRevealsWhenItSettles() {
    var reveal = CaptionReveal()
    reveal.sync([CaptionTarget(id: "assistant-a1", isUser: false, text: "Sure. The upl", isLive: true)])
    #expect(reveal.lines[0].revealable == 2)
    reveal.revealNext(at: 1)
    reveal.revealNext(at: 2)
    #expect(!reveal.hasQueued)
    reveal.sync([CaptionTarget(id: "assistant-a1", isUser: false, text: "Sure. The upload test.")])
    #expect(reveal.lines[0].revealedAt == [1, 2])
    #expect(reveal.lines[0].revealable == 4)
  }

  /// A streamed delta splits only the line that changed: every settled line
  /// is kept as it was (its words' buffer untouched), reveals included.
  @Test func aDeltaSplitsOnlyTheLineThatChanged() {
    let settled = (0..<49).map { CaptionTarget(id: "line-\($0)", isUser: $0.isMultiple(of: 2), text: "Settled line \($0) has a few words") }
    func buffer(_ line: CaptionReveal.Line) -> UnsafeRawPointer? {
      line.words.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
    }
    var reveal = CaptionReveal()
    reveal.sync(settled + [CaptionTarget(id: "assistant-live", isUser: false, text: "Sure", isLive: true)], revealed: true)
    let before = reveal.lines.prefix(49).map(buffer)
    let revealed = reveal.lines.prefix(49).map(\.revealedAt)
    var text = "Sure"
    for index in 0..<100 {
      text += " word\(index)"
      reveal.sync(settled + [CaptionTarget(id: "assistant-live", isUser: false, text: text, isLive: true)])
    }
    #expect(reveal.lines.prefix(49).map(buffer) == before, "No settled line was split again")
    #expect(reveal.lines.prefix(49).map(\.revealedAt) == revealed)
    #expect(reveal.lines.last?.words.count == 101)
    #expect(reveal.lines.last?.revealable == 100, "The live line still holds back its unfinished word")
  }

  /// A 48-minute call had 220 lines, and every streamed word laid out all of
  /// them word by word, until the UI stalled (build 590). The column keeps
  /// only the newest lines, however long the call runs.
  @Test func aLongCallKeepsOnlyTheNewestLines() {
    func targets(_ count: Int) -> [CaptionTarget] {
      (0..<count).map { CaptionTarget(id: "line-\($0)", isUser: $0.isMultiple(of: 2), text: "Line \($0) words") }
    }
    var reveal = CaptionReveal()
    reveal.sync(targets(220), revealed: true)
    reveal.trim(force: true)
    #expect(reveal.lines.map(\.id) == (190..<220).map { "line-\($0)" })

    reveal.sync(targets(240))
    #expect(reveal.lines.count == 50)
    let trimmedAtFifty = reveal.trim()
    #expect(!trimmedAtFifty)
    reveal.revealNext(at: 1)
    #expect(reveal.lines[30].revealedAt == [1])

    reveal.sync(targets(241))
    let trimmedPastFifty = reveal.trim()
    #expect(trimmedPastFifty)
    #expect(reveal.lines.map(\.id) == (211..<241).map { "line-\($0)" })
    #expect(reveal.lines[9].revealedAt == [1])

    reveal.sync(targets(260))
    #expect(reveal.lines.first?.id == "line-211")
    #expect(reveal.lines.count == 49)
  }

  @Test func captionsStartingOverShowFromTheirFirstLine() {
    var reveal = CaptionReveal()
    reveal.sync((0..<60).map { CaptionTarget(id: "old-\($0)", isUser: false, text: "Old") }, revealed: true)
    reveal.trim(force: true)
    reveal.sync([CaptionTarget(id: "new-0", isUser: true, text: "Hello there")])
    #expect(reveal.lines.map(\.id) == ["new-0"])
    #expect(reveal.firstLineID == nil)
  }

  @Test func settlingUnderANewIDInheritsByPosition() {
    var reveal = CaptionReveal()
    reveal.sync([CaptionTarget(id: "assistant-live", isUser: false, text: "Sure thing ", isLive: true)])
    reveal.revealNext(at: 1)
    reveal.revealNext(at: 2)
    reveal.sync([CaptionTarget(id: "assistant-xyz", isUser: false, text: "Sure, thing")])
    #expect(reveal.lines[0].revealedAt == [])
    reveal.sync([CaptionTarget(id: "assistant-live", isUser: false, text: "Sure thing ", isLive: true)])
    reveal.revealNext(at: 1)
    reveal.sync([CaptionTarget(id: "assistant-xyz", isUser: false, text: "Sure thing done")])
    #expect(reveal.lines[0].revealedAt == [1])
  }

  /// Draws one caption line word by word at phone widths: every pixel an
  /// earlier word painted stays the same as each word is appended, so no word
  /// moves once it has appeared, and both speakers start at the leading edge.
  @Test(arguments: [true, false], [CGFloat(354), 300])
  func appendingWordsNeverMovesEarlierWords(isUser: Bool, width: CGFloat) throws {
    let words = (
      "Sure. The upload test races the progress callback, so the assertion can run before the last event lands. "
        + "I’ll add an expectation, wait for it, and run both the upload and retry tests again."
    ).split(separator: " ").map(String.init)
    var previous = try draw(CaptionReveal.Line(id: "line", isUser: isUser, words: words, revealedAt: [], revealable: words.count), width: width)
    for count in 1...words.count {
      let image = try draw(
        CaptionReveal.Line(id: "line", isUser: isUser, words: words, revealedAt: (0..<count).map(TimeInterval.init), revealable: words.count),
        width: width
      )
      let moved = previous.ink.count { image.pixels[$0] != previous.pixels[$0] }
      #expect(moved == 0, "Appending “\(words[count - 1])” repainted \(moved) pixels of earlier words")
      if count == 1 {
        #expect((image.ink.map { $0 % image.width }.min() ?? .max) < Int(Self.inset) + 2, "The first word starts at the leading edge")
      }
      previous = image
    }
    #expect(Set(previous.ink.map { $0 / previous.width / 22 }).count > 3, "The sample wraps onto several lines")
  }

  /// A word fades in out of a light blur where it will rest: its ink never
  /// sits lower or higher than the settled word's (opacity only under Reduce Motion).
  @Test(arguments: [false, true])
  func wordsFadeInWhereTheyLie(reduceMotion: Bool) throws {
    let line = CaptionReveal.Line(id: "line", isUser: false, words: ["Sure."], revealedAt: [0], revealable: 1)
    let settled = try draw(line, width: 120, scale: 3, renderer: CaptionWordRenderer(now: 1, reduceMotion: reduceMotion))
    for now in [0.02, 0.06, 0.12, 0.25] {
      let revealing = try draw(line, width: 120, scale: 3, renderer: CaptionWordRenderer(now: now, reduceMotion: reduceMotion))
      #expect(revealing.weight < settled.weight * 0.95, "Still fading in at \(now) s")
      // Faint blurred edges round to white, so allow 2 px (at 3×); a rise of a
      // third of the line height moved it 18 px at 0.02 s.
      #expect(abs(revealing.centroid.y - settled.centroid.y) < 2, "No rise at \(now) s: \(revealing.centroid.y) vs \(settled.centroid.y)")
      #expect(abs(revealing.centroid.x - settled.centroid.x) < 2)
    }
  }

  private struct Drawing {
    var width: Int
    var pixels: [UInt32]
    /// Indices of the pixels text painted.
    var ink: [Int]

    /// Total darkness, and its centre in pixels.
    var weight: Double { ink.reduce(0) { $0 + darkness(at: $1) } }
    var centroid: CGPoint {
      let total = weight
      return ink.reduce(.zero) { point, index in
        let w = darkness(at: index) / total
        return CGPoint(x: point.x + Double(index % width) * w, y: point.y + Double(index / width) * w)
      }
    }

    private func darkness(at index: Int) -> Double { Double(255 - (pixels[index] & 0xFF)) }
  }

  private static let inset: CGFloat = 8

  private func draw(
    _ line: CaptionReveal.Line, width: CGFloat, scale: CGFloat = 1,
    renderer textRenderer: CaptionWordRenderer = CaptionWordRenderer(now: .infinity, reduceMotion: false)
  ) throws -> Drawing {
    let renderer = ImageRenderer(
      content: CaptionLine(line: line)
        .textRenderer(textRenderer)
        .frame(width: width, alignment: .leading)
        .padding(Self.inset)
        .frame(height: 220, alignment: .top)
        .background(.white)
        .environment(\.colorScheme, .light)
    )
    renderer.scale = scale
    let image = try #require(renderer.cgImage)
    var pixels = [UInt32](repeating: 0, count: image.width * image.height)
    pixels.withUnsafeMutableBytes { buffer in
      let context = CGContext(
        data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
      context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return Drawing(width: image.width, pixels: pixels, ink: pixels.indices.filter { pixels[$0] & 0x00FF_FFFF != 0x00FF_FFFF })
  }
}


struct VoiceAudioQualityTests {
  @Test func starvedRunsAndThePrerollShowInTheWindow() throws {
    let quality = VoiceAudioQuality()
    quality.setPreroll(milliseconds: 200)
    quality.assistantArrived(milliseconds: 100, queuedBefore: 0)
    let steady = try #require(quality.takeWindow())
    #expect(!steady.problem)
    #expect(steady.text.contains("pre-roll 200 ms"))
    #expect(steady.text.contains("dropouts 0"))

    quality.assistantArrived(milliseconds: 100, queuedBefore: 0)
    quality.assistantStarved(silentMilliseconds: 42, prerollMilliseconds: 300)
    let starved = try #require(quality.takeWindow())
    #expect(starved.problem)
    #expect(starved.text.contains("dropouts 1 (42 ms silent)"))
    #expect(starved.text.contains("pre-roll 300 ms"))
    #expect(quality.hasProblems)
  }

  @Test func onlyAStarvedRunIsADropout() throws {
    let quality = VoiceAudioQuality()
    // A sentence, a pause the player drains through, and the next sentence
    // behind the pre-roll: the scheduler saw no starvation, so no dropout.
    var scheduler = PlaybackScheduler()
    for (now, speech) in [(Int64(0), true), (2_400, false), (40_800, true)] {
      let decision = scheduler.schedule(frames: 2_400, itemID: "a", hasSpeech: speech, now: now)
      quality.assistantArrived(milliseconds: 100, queuedBefore: 0)
      if let gap = decision.underrunFrames {
        quality.assistantStarved(silentMilliseconds: Double(gap) / 24, prerollMilliseconds: 200)
      }
    }
    let quiet = try #require(quality.takeWindow())
    #expect(!quiet.problem)
    #expect(quiet.text.contains("dropouts 0"))
    #expect(!quality.hasProblems)

    // Speech runs dry mid-sentence: a dropout.
    quality.assistantArrived(milliseconds: 100, queuedBefore: 0)
    quality.assistantStarved(silentMilliseconds: 80, prerollMilliseconds: 300)
    // A barge-in flush is not.
    quality.assistantFlushed()
    quality.assistantArrived(milliseconds: 100, queuedBefore: 0)
    quality.captured(dropped: false)
    quality.captured(dropped: true)

    let window = try #require(quality.takeWindow())
    #expect(window.problem)
    #expect(window.text.contains("dropouts 1 (80 ms silent)"))
    #expect(window.text.contains("voice in: 2 chunks"))
    #expect(window.text.contains("dropped 1"))
    // The window resets; an empty one reports nothing.
    #expect(quality.takeWindow() == nil)
  }

  @Test func aSteadyWindowIsNotFlagged() throws {
    let quality = VoiceAudioQuality()
    for _ in 0..<5 { quality.assistantArrived(milliseconds: 100, queuedBefore: 200) }
    quality.captured(dropped: false)
    let window = try #require(quality.takeWindow())
    #expect(!window.problem)
    #expect(window.text.contains("dropouts 0"))
  }
}
