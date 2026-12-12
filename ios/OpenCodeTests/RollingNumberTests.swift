import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct RollingNumberTests {
  @Test func placesKeyFromTheRightAcrossCarriesAndDecreases() {
    let model = RollingNumberModel()
    let style = RollingNumberStyle()
    let font = RollingNumberFont.system(size: 20, weight: .bold, monospacedDigits: true).uiFont()
    let metrics = RollingNumberMetrics.shared(for: font)
    let start = Date(timeIntervalSince1970: 0)

    model.retarget(to: "9", at: start, animated: false, style: style)
    #expect(!model.isMoving)

    model.retarget(to: "10", at: start, animated: true, style: style)
    #expect(model.isMoving)

    let mid = model.frame(at: start.addingTimeInterval(0.12), metrics: metrics, style: style)
    #expect(mid.slots.count == 2)
    // Ones place rolls 9 -> 10 (0), tens place opens from 0 -> 1.
    if case let .reel(pos) = mid.slots[1].content {
      #expect(pos > 9.0 && pos < 10.0)
    } else {
      Issue.record("Expected ones slot to be a digit reel")
    }

    // 99 -> 100 -> 1,000 keeps ones/tens/hundreds keyed from the right and adds group:3 comma.
    let parsed1000 = RollingNumberModel.parse("1,000", locale: Locale(identifier: "en_US"))
    #expect(parsed1000.magnitudes == [1000])
    #expect(parsed1000.tokens.map(\.0) == [
      .integer(run: 0, place: 3),
      .group(run: 0, place: 3),
      .integer(run: 0, place: 2),
      .integer(run: 0, place: 1),
      .integer(run: 0, place: 0),
    ])

    // Outward `Motion.staggerStep` stagger from the right on 9 -> 1,000: ones, tens, hundreds, group:3, thousands one step apart.
    let step = style.stagger
    model.retarget(to: "9", locale: Locale(identifier: "en_US"), at: start, animated: false, style: style)
    model.retarget(to: "1,000", locale: Locale(identifier: "en_US"), at: start, animated: true, style: style)
    let delaysByKey = Dictionary(uniqueKeysWithValues: model.slots.map { ($0.key, $0.delay) })
    #expect(delaysByKey[.integer(run: 0, place: 0)] == 0)
    #expect(abs((delaysByKey[.integer(run: 0, place: 1)] ?? -1) - step) < 0.0001)
    #expect(abs((delaysByKey[.integer(run: 0, place: 2)] ?? -1) - 2 * step) < 0.0001)
    #expect(abs((delaysByKey[.group(run: 0, place: 3)] ?? -1) - 3 * step) < 0.0001)
    #expect(abs((delaysByKey[.integer(run: 0, place: 3)] ?? -1) - 4 * step) < 0.0001)

    // Existing multi-digit roll (123 -> 456) staggers reels from the right, one step apart.
    model.retarget(to: "123", at: start, animated: false, style: style)
    model.retarget(to: "456", at: start, animated: true, style: style)
    let early = model.frame(at: start.addingTimeInterval(0.015), metrics: metrics, style: style)
    if case let .reel(onesEarly) = early.slots[2].content,
       case let .reel(hundredsEarly) = early.slots[0].content {
      #expect(onesEarly > 3.0)
      #expect(abs(hundredsEarly - 1.0) < 0.0001)
    } else {
      Issue.record("Expected ones and hundreds digit reels")
    }

    // Decrease across carry (100 -> 95): hundreds place marks removing while tens rolls 10 -> 9 and ones rolls 10 -> 5.
    model.retarget(to: "100", at: start, animated: false, style: style)
    model.retarget(to: "95", at: start, animated: true, style: style)
    #expect(model.slots.first(where: { $0.key == .integer(run: 0, place: 2) })?.removing == true)
    #expect(model.slots.first(where: { $0.key == .integer(run: 0, place: 1) })?.reel.target == -1)
    #expect(model.slots.first(where: { $0.key == .integer(run: 0, place: 0) })?.reel.target == -5)
  }

  @Test func interruptionsPreservePositionAndVelocityAndSettleToZeroWork() {
    let model = RollingNumberModel()
    let style = RollingNumberStyle()
    let font = RollingNumberFont.system(size: 32, weight: .bold, monospacedDigits: true).uiFont()
    let metrics = RollingNumberMetrics.shared(for: font)
    let t0 = Date(timeIntervalSince1970: 100)

    model.retarget(to: "8", at: t0, animated: false, style: style)
    model.retarget(to: "12", at: t0, animated: true, style: style)

    let t1 = t0.addingTimeInterval(0.10)
    let beforeInterrupt = model.frame(at: t1, metrics: metrics, style: style)
    guard case let .reel(posBefore) = beforeInterrupt.slots.last?.content,
          let velBefore = beforeInterrupt.slots.last?.velocity else {
      Issue.record("Expected ones reel")
      return
    }
    #expect(posBefore > 8.2 && posBefore < 12.0)
    #expect(velBefore > 4.0)
    #expect(!beforeInterrupt.blurBands.isEmpty)

    // Retarget mid-roll to 14: position and upward velocity continue without jumping or resetting.
    model.retarget(to: "14", at: t1, animated: true, style: style)
    let afterInterrupt = model.frame(at: t1.addingTimeInterval(1.0 / 120.0), metrics: metrics, style: style)
    guard case let .reel(posAfter) = afterInterrupt.slots.last?.content else {
      Issue.record("Expected ones reel after interruption")
      return
    }
    #expect(posAfter > posBefore)
    #expect(posAfter - posBefore < 0.8)

    // Settle completely and confirm isMoving is false and blurBands are empty (zero per-frame work).
    var settledFrame = afterInterrupt
    for step in 1...400 where !settledFrame.isSettled {
      settledFrame = model.frame(at: t1.addingTimeInterval(Double(step) / 60.0), metrics: metrics, style: style)
    }
    #expect(settledFrame.isSettled)
    #expect(!model.isMoving)
    #expect(settledFrame.blurBands.isEmpty)
  }

  @Test func unwrapChoosesShortestPathWhenOverFiveFacesAway() {
    // 15 -> 8: ones digit 5 -> 8 is 3 faces up vs 7 faces down through 0; takes 5 -> 8.
    let target = RollingNumberModel.unwrap(8, near: 5, up: false)
    #expect(target == 8)

    // 8 -> 12: ones digit 8 -> 2 is 4 faces up (8, 9, 10, 11, 12); honors upward trend.
    let upTarget = RollingNumberModel.unwrap(2, near: 8, up: true)
    #expect(upTarget == 12)
  }

  @Test func stationarySeparatorsCurrencyPercentAndMultiRunStrings() {
    let model = RollingNumberModel()
    let style = RollingNumberStyle()
    let font = RollingNumberFont.textStyle(.callout, monospacedDigits: true).uiFont()
    let metrics = RollingNumberMetrics.shared(for: font)
    let start = Date(timeIntervalSince1970: 0)

    // Currency: "$0.18" -> "$0.42" keeps '$', '0', and '.' stationary while '1' -> '4' and '8' -> '2' roll.
    model.retarget(to: "$0.18", locale: Locale(identifier: "en_US"), at: start, animated: false, style: style)
    model.retarget(to: "$0.42", locale: Locale(identifier: "en_US"), at: start, animated: true, style: style)
    let mid = model.frame(at: start.addingTimeInterval(0.10), metrics: metrics, style: style)
    #expect(mid.slots.count == 5)
    // '$' (index 0) and '.' (index 2) have zero velocity and progress == 1.
    if case let .symbol(from, to, progress) = mid.slots[0].content {
      #expect(from == "$")
      #expect(to == "$")
      #expect(progress == 1.0)
      #expect(mid.slots[0].velocity == 0)
    } else {
      Issue.record("Expected stationary currency prefix")
    }
    if case let .symbol(from, to, progress) = mid.slots[2].content {
      #expect(from == ".")
      #expect(to == ".")
      #expect(progress == 1.0)
      #expect(mid.slots[2].velocity == 0)
    } else {
      Issue.record("Expected stationary decimal point")
    }

    // Request dock "1 of 3" -> "2 of 3" rolls only page 1 -> 2 while " of " and "3" stay at rest.
    model.retarget(to: "1 of 3", at: start, animated: false, style: style)
    model.retarget(to: "2 of 3", at: start, animated: true, style: style)
    let pageMid = model.frame(at: start.addingTimeInterval(0.10), metrics: metrics, style: style)
    #expect(pageMid.slots.first?.velocity ?? 0 > 0)
    #expect(pageMid.slots.last?.velocity == 0)
  }

  @Test func localesAndNonRollableScriptsAreHandledCleanly() {
    // German locale: '.' is grouping, ',' is decimal.
    let de = RollingNumberModel.parse("1.234,56 €", locale: Locale(identifier: "de_DE"))
    #expect(de.magnitudes == [1234.56])
    #expect(de.tokens.contains(where: { $0.0 == .group(run: 0, place: 3) && $0.1 == "." }))
    #expect(de.tokens.contains(where: { $0.0 == .point(run: 0) && $0.1 == "," }))

    // French locale: narrow no-break space grouping, ',' decimal.
    let fr = RollingNumberModel.parse("12\u{202F}345,5", locale: Locale(identifier: "fr_FR"))
    #expect(fr.magnitudes == [12345.5])
    #expect(fr.tokens.contains(where: { $0.0 == .group(run: 0, place: 3) && $0.1 == "\u{202F}" }))

    // Multi-run strings and negative numbers.
    let multi = RollingNumberModel.parse("1 subagent · 12 shells", locale: Locale(identifier: "en_US"))
    #expect(multi.magnitudes == [1, 12])
    let negative = RollingNumberModel.parse("-15", locale: Locale(identifier: "en_US"))
    #expect(negative.magnitudes == [-15])

    #expect(RollingNumberModel.isRollable("64% of 400K"))
    #expect(!RollingNumberModel.isRollable("١٢٣"))
    #expect(!RollingNumberModel.isRollable("\u{202E}123"))
  }

  @Test func reduceMotionAndInactiveSceneSettleImmediatelyAndVoiceOverReadsFinalValue() {
    let model = RollingNumberModel()
    let style = RollingNumberStyle()
    let font = RollingNumberFont.textStyle(.subheadline, weight: .medium, monospacedDigits: true).uiFont()
    let metrics = RollingNumberMetrics.shared(for: font)
    let t0 = Date(timeIntervalSince1970: 50)

    model.sync(to: "9", animated: false, style: style, settles: 0)
    model.sync(to: "10", animated: true, style: style, settles: 0)
    #expect(model.isMoving)
    #expect(model.shownText == "10")

    // Pausing when the scene becomes inactive or Reduce Motion turns on settles immediately.
    model.sync(to: "10", animated: false, style: style, settles: 0)
    #expect(!model.isMoving)
    let settled = model.frame(at: t0.addingTimeInterval(0.05), metrics: metrics, style: style)
    #expect(settled.isSettled)
    #expect(settled.blurBands.isEmpty)

    // Trailing alignment pins the trailing edge at targetWidth throughout carries.
    model.retarget(to: "99%", at: t0, animated: false, style: style)
    model.retarget(to: "100%", at: t0, animated: true, style: style)
    let targetW = RollingNumberModel.targetWidth(of: "100%", metrics: metrics)
    let trailingMid = model.frame(at: t0.addingTimeInterval(0.08), metrics: metrics, style: style, targetWidth: targetW, alignment: .trailing)
    let lastSlot = trailingMid.slots.last!
    #expect(abs((lastSlot.x + lastSlot.width) - targetW) < 0.01)

    // Dynamic Type scaling and VoiceOver label on RollingNumber view.
    let regularFont = RollingNumberFont.textStyle(.body).uiFont(dynamicTypeSize: .large, legibilityWeight: .regular)
    let axFont = RollingNumberFont.textStyle(.body).uiFont(dynamicTypeSize: .accessibility3, legibilityWeight: .bold)
    #expect(axFont.pointSize > regularFont.pointSize)
    let view = RollingNumber(text: "1 of 3", accessibilityLabel: "Question 1 of 3")
    #expect(view.text == "1 of 3")
    #expect(view.accessibilityOverride == "Question 1 of 3")
  }

  // MARK: Measured width (OC-355)

  private static let titles = ["1 queued", "2 queued", "10 queued", "1 subagent · 2 shells", "64% of 400K"]
  private static let pillFont = RollingNumberFont.textStyle(.subheadline, weight: .medium, monospacedDigits: true)

  /// The width a rolling title lays out at is the width SwiftUI gives the same
  /// string as `Text`, on the pixel grid, and holds every glyph it draws.
  @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility3])
  func rollingTitleMeasuresWhatItDraws(size: DynamicTypeSize) {
    let scale: CGFloat = 3
    for bold in [false, true] {
      let font = Self.pillFont.uiFont(dynamicTypeSize: size, legibilityWeight: bold ? .bold : .regular)
      let metrics = RollingNumberMetrics.shared(for: font)
      for title in Self.titles {
        let laidOut = RollingNumberModel.targetWidth(of: title, metrics: metrics, scale: scale)
        let text = UIHostingController(rootView: Text(verbatim: title).font(Font(font)))
          .sizeThatFits(in: CGSize(width: 2000, height: 2000)).width
        #expect(abs(laidOut - text) < 0.01, "\(title) at \(size), bold \(bold): \(laidOut) laid out, Text needs \(text)")
        #expect((laidOut * scale - (laidOut * scale).rounded()).magnitude < 0.001, "\(title) sits on the pixel grid")

        let model = RollingNumberModel()
        model.retarget(to: title, at: .now, animated: false, style: RollingNumberStyle())
        let drawn = model.frame(at: .now, metrics: metrics, style: RollingNumberStyle(), targetWidth: laidOut)
        let extent = drawn.slots.map { $0.x + $0.width }.max() ?? 0
        #expect(extent <= laidOut + 0.001, "\(title) draws inside its frame")
        #expect(laidOut - extent < 1 / scale, "\(title) is at most a pixel wider than it draws")
      }
    }
  }

  final class SizeBox { var size: CGSize = .zero }

  /// The composer's queued pill: proposed the width its frame snaps to, the
  /// rolling title keeps its reels and every character, at default, large and
  /// accessibility sizes, with Bold Text on and off.
  @Test(.serialized, arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility3])
  func rollingTitleSurvivesPixelSnapping(size: DynamicTypeSize) async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 1000, height: 400)
    window.isHidden = false
    defer {
      window.rootViewController = nil
      window.isHidden = true
    }
    let scale = window.traitCollection.displayScale
    for bold in [false, true] {
      let weight: LegibilityWeight = bold ? .bold : .regular
      let font = Self.pillFont.uiFont(dynamicTypeSize: size, legibilityWeight: weight)
      for title in Self.titles {
        func number() -> some View {
          RollingNumber(text: title, font: Self.pillFont)
            .environment(\.dynamicTypeSize, size)
            .environment(\.legibilityWeight, weight)
            .environment(\.scenePhase, .active)
        }
        let text = UIHostingController(rootView: Text(verbatim: title).font(Font(font)))
          .sizeThatFits(in: CGSize(width: 2000, height: 2000)).width
        let ideal = SizeBox()
        let idealHost = UIHostingController(rootView: number()
          .fixedSize()
          .onGeometryChange(for: CGSize.self) { $0.size } action: { ideal.size = $0 })
        window.rootViewController = idealHost
        window.layoutIfNeeded()
        idealHost.view.layoutIfNeeded()
        for _ in 0..<60 where ideal.size.width == 0 {
          try await Task.sleep(for: .milliseconds(15))
          window.layoutIfNeeded()
          idealHost.view.layoutIfNeeded()
        }
        // The layout rounds a frame's edges to the nearest pixel.
        let snapped = (ideal.size.width * scale).rounded() / scale
        let box = SizeBox()
        let boxHost = UIHostingController(rootView: HStack(spacing: 0) {
          number()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { box.size = $0 }
            .frame(width: snapped)
          Spacer(minLength: 0)
        })
        window.rootViewController = boxHost
        window.layoutIfNeeded()
        boxHost.view.layoutIfNeeded()
        for _ in 0..<60 where box.size.width == 0 {
          try await Task.sleep(for: .milliseconds(15))
          window.layoutIfNeeded()
          boxHost.view.layoutIfNeeded()
        }
        #expect(box.size.width >= text - 0.01, "\(title) at \(size), bold \(bold): laid out \(box.size.width) in \(snapped), needs \(text)")
      }
    }
  }

  /// 2 → 3 → 10 → 3 queued: the frame is the final width at once and every
  /// rolling frame draws inside it, moving less than a few points per frame.
  @Test func countRollNeverClipsOrJumps() {
    let scale: CGFloat = 3
    let style = RollingNumberStyle()
    let metrics = RollingNumberMetrics.shared(for: Self.pillFont.uiFont())
    let model = RollingNumberModel()
    var t = Date(timeIntervalSince1970: 100)
    model.retarget(to: "2 queued", at: t, animated: false, style: style)
    for title in ["3 queued", "10 queued", "3 queued", "2 queued"] {
      let laidOut = RollingNumberModel.targetWidth(of: title, metrics: metrics, scale: scale)
      model.retarget(to: title, at: t, animated: true, style: style)
      var previous: RollingNumberFrame?
      for _ in 0..<120 {
        t = t.addingTimeInterval(1.0 / 120)
        let frame = model.frame(at: t, metrics: metrics, style: style, targetWidth: laidOut)
        let canvas = max(frame.width, laidOut)
        for slot in frame.slots where slot.opacity > 0.01 {
          #expect(slot.x >= -0.001 && slot.x + slot.width <= canvas + 0.001, "\(title): a glyph leaves the canvas")
        }
        if let previous {
          #expect(abs(frame.width - previous.width) < 3, "\(title): width jumps \(previous.width) → \(frame.width)")
          for (a, b) in zip(previous.slots, frame.slots) where a.opacity > 0.5 && b.opacity > 0.5 {
            #expect(abs(a.x - b.x) < 3, "\(title): a glyph jumps \(a.x) → \(b.x)")
          }
        }
        previous = frame
        if frame.isSettled { break }
      }
      #expect(previous?.isSettled == true)
      #expect(abs((previous?.width ?? 0) - laidOut) < 1 / scale, "\(title) settles at its laid-out width")
    }
  }

  @Test func tunablesDefaultToOption3AndRespondToLiveOverrides() {
    let off = TuningStore(defaults: nil)
    #expect(RollingNumberTunables.blurAmount.defaultValue == 1.0)
    #expect(RollingNumberTunables.edgeFade.defaultValue == 0.18)

    // The roll runs on `Motion.layout`, its places `Motion.staggerStep` apart.
    let defaultStyle = RollingNumberTunables.style(in: off)
    #expect(defaultStyle.duration == Motion.layoutSpring.duration.defaultValue)
    #expect(defaultStyle.bounce == Motion.layoutSpring.bounce.defaultValue)
    #expect(defaultStyle.stagger == Motion.staggerStep.defaultValue)
    #expect(defaultStyle.motionBlur)
    #expect(defaultStyle.blurAmount == 1.0)
    #expect(defaultStyle.edgeFade == 0.18)

    let live = TuningStore(defaults: nil)
    live.setEnabled(true)
    RollingNumberTunables.register(in: live)
    #expect(live.descriptors.map(\.group).allSatisfy { $0 == "numbers" })
    #expect(TuningContext.session.groups.contains("numbers"))

    Motion.register(in: live)
    live.set("motion.springs.layout.duration", to: .number(0.42))
    live.set("numbers.blur", to: .number(0))
    let tuned = RollingNumberTunables.style(in: live)
    #expect(tuned.duration == 0.42)
    #expect(!tuned.motionBlur)
  }
}
