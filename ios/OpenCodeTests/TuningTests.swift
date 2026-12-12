import ComposableArchitecture
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

nonisolated private enum EdgeStyle: String, TunableChoice {
  case soft, hard
}

nonisolated private enum Knobs {
  static let fade = Tunable<CGFloat>("drawer.edge.fade", "Fade", default: 28, in: 0...80, step: 1)
  static let wash = Tunable<Double>("drawer.edge.wash", "Wash", default: 0.7, in: 0...1)
  static let rows = Tunable<Int>("drawer.list.rows", "Rows", default: 4, in: 1...10)
  static let hairline = Tunable<Bool>("drawer.edge.hairline", "Hairline", default: false)
  static let style = Tunable<EdgeStyle>("drawer.edge.style", "Style", default: .soft)
  static let morph = TunableSpring("drawer.search.morph", "Search morph", duration: 0.3, bounce: 0.15)
}

@MainActor
struct TuningStoreTests {
  @Test func offReadsEveryDefaultAndRegistersNothing() {
    let store = TuningStore(defaults: nil)
    store.set("drawer.edge.fade", to: .number(50))
    #expect(Knobs.fade.read(store) == 28)
    #expect(store.descriptors.isEmpty)
  }

  @Test func onReadsOverridesAndRegistersWhatWasRead() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    // Set before it registered (from the Mac): kept, applied once read.
    store.set("drawer.edge.fade", to: .number(50))
    #expect(Knobs.fade.read(store) == 50)
    #expect(Knobs.style.read(store) == .soft)
    #expect(store.descriptors.map(\.key) == ["drawer.edge.fade", "drawer.edge.style"])
    #expect(store.descriptors.map(\.group) == ["drawer", "drawer"])
    #expect(store.lastReadGroup == "drawer")
  }

  @Test func valuesAreMadeValidForTheirTunable() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(Knobs.fade)
    store.register(Knobs.rows)
    store.register(Knobs.style)

    #expect(store.set("drawer.edge.fade", to: .number(500)) == .applied(.number(80)))
    #expect(store.set("drawer.edge.fade", to: .number(-3)) == .applied(.number(0)))
    #expect(store.set("drawer.edge.fade", to: .bool(true)) == .refused)
    #expect(store.set("drawer.list.rows", to: .number(6.6)) == .applied(.number(7)))
    #expect(store.set("drawer.edge.style", to: .choice("glass")) == .refused)
    #expect(store.set("drawer.edge.style", to: .choice("hard")) == .applied(.choice("hard")))
    #expect(Knobs.style.read(store) == .hard)
    // The default itself isn't an override.
    #expect(store.set("drawer.edge.fade", to: .number(28)) == .applied(nil))
    #expect(store.overrides["drawer.edge.fade"] == nil)
  }

  @Test func resetAllTakesOneGroupOrEverything() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.set("drawer.edge.fade", to: .number(40))
    store.set("send.flight.duration", to: .number(0.5))
    store.resetAll(group: "drawer")
    #expect(store.overrides == ["send.flight.duration": .number(0.5)])
    store.resetAll()
    #expect(store.overrides.isEmpty)
  }

  @Test func aPresetCommitsValidValuesAndResetsInOneRevisionAndEcho() async throws {
    let suite = "tuning-batch-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TuningStore(defaults: defaults)
    store.setEnabled(true)
    store.register(Knobs.fade)
    store.register(Knobs.wash)
    store.register(Knobs.style)
    store.set("drawer.edge.wash", to: .number(0.4))
    var events = store.events().makeAsyncIterator()
    let revision = store.revision
    store.set(["drawer.edge.fade": .number(500), "drawer.edge.wash": nil, "drawer.edge.style": .number(1)])
    #expect(store.revision == revision + 1)
    #expect(store.overrides == ["drawer.edge.fade": .number(80)])
    #expect(TuningStore(defaults: defaults).overrides == store.overrides)
    #expect(await events.next() == .values(["drawer.edge.fade": .number(80), "drawer.edge.wash": nil]))
    store.set(["drawer.edge.fade": .number(500), "drawer.edge.wash": nil])
    #expect(store.revision == revision + 1, "An unchanged preset neither redraws nor echoes")
    store.resetAll()
    #expect(store.revision == revision + 2)
    #expect(await events.next() == .values(["drawer.edge.fade": nil]))
  }

  @Test func overridesPersistAndAStaleOneIsMadeValid() throws {
    let suite = "tuning-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let first = TuningStore(defaults: defaults)
    first.setEnabled(true)
    first.set("drawer.edge.fade", to: .number(120))
    first.set("drawer.edge.style", to: .number(3))

    let second = TuningStore(defaults: defaults)
    #expect(second.overrides == ["drawer.edge.fade": .number(120), "drawer.edge.style": .number(3)])
    second.setEnabled(true)
    #expect(Knobs.fade.read(second) == 80, "Clamped to the range once it registers")
    #expect(Knobs.style.read(second) == .soft, "The wrong kind is dropped")
    #expect(second.overrides == ["drawer.edge.fade": .number(80)])
    #expect(TuningStore(defaults: defaults).overrides == ["drawer.edge.fade": .number(80)], "What was made valid is saved")
  }

  @Test func aDefaultReachedBySliderStepsIsNoOverride() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(Knobs.morph)
    #expect(store.set("drawer.search.morph.duration", to: .number(0.05 + 25 * 0.01)) == .applied(nil))
    #expect(store.set("drawer.search.morph.duration", to: .number(0.1 + 0.2)) == .applied(nil))
    #expect(store.overrides.isEmpty)
  }

  @Test func aSavedOverrideMadeValidIsAnnounced() async {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.set("drawer.edge.fade", to: .number(200))
    let events = store.events()
    _ = Knobs.fade.read(store)
    var received: [TuningEvent] = []
    for await event in events {
      received.append(event)
      if received.count == 2 { break }
    }
    #expect(received == [.registered(Knobs.fade.descriptor), .changed(key: "drawer.edge.fade", value: .number(80))])
  }

  @Test func changesAndRegistrationsAreStreamed() async {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    let events = store.events()
    _ = Knobs.wash.read(store)
    store.set("drawer.edge.wash", to: .number(0.4))
    store.set("drawer.edge.wash", to: .number(0.4))
    store.reset("drawer.edge.wash")
    var received: [TuningEvent] = []
    for await event in events {
      received.append(event)
      if received.count == 3 { break }
    }
    #expect(received == [
      .registered(Knobs.wash.descriptor),
      .changed(key: "drawer.edge.wash", value: .number(0.4)),
      .changed(key: "drawer.edge.wash", value: nil),
    ])
  }

  @Test func copyAsSwiftWritesTheTunedDeclarations() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(Knobs.fade)
    store.register(Knobs.wash)
    store.register(Knobs.hairline)
    store.register(Knobs.style)
    store.register(Knobs.morph)
    #expect(store.swiftSnippet().isEmpty)

    store.set("drawer.edge.fade", to: .number(36))
    store.set("drawer.edge.wash", to: .number(0.55))
    store.set("drawer.edge.hairline", to: .bool(true))
    store.set("drawer.edge.style", to: .choice("hard"))
    store.set("drawer.search.morph.bounce", to: .number(0.2))
    #expect(store.swiftSnippet() == """
    Tunable<CGFloat>("drawer.edge.fade", "Fade", default: 36, in: 0...80, step: 1)  // was 28
    Tunable<Double>("drawer.edge.wash", "Wash", default: 0.55, in: 0...1)  // was 0.7
    Tunable<Bool>("drawer.edge.hairline", "Hairline", default: true)  // was false
    Tunable<EdgeStyle>("drawer.edge.style", "Style", default: .hard)  // was .soft
    TunableSpring("drawer.search.morph", "Search morph", duration: 0.3, bounce: 0.2)  // was duration: 0.3, bounce: 0.15
    """)
    #expect(store.swiftSnippet(group: "send").isEmpty)
  }

  @Test func copyValuesWritesCompactGroupAndBuildBlock() {
    let store = TuningStore(defaults: nil, appBuild: "0.2.0 (1) · 709091b6")
    store.setEnabled(true)
    store.register(Knobs.fade)
    store.register(Knobs.wash)
    store.register(Knobs.hairline)
    store.register(Knobs.style)
    let sessionRadius = Tunable<CGFloat>("session.header.blurRadius", "Radius", default: 8, in: 0...24, step: 0.5)
    store.register(sessionRadius)
    #expect(store.valuesSnippet().isEmpty)

    store.set("drawer.edge.fade", to: .number(36))
    store.set("drawer.edge.wash", to: .number(0.55))
    store.set("drawer.edge.hairline", to: .bool(true))
    store.set("drawer.edge.style", to: .choice("hard"))
    store.set("session.header.blurRadius", to: .number(14.5))

    #expect(store.valuesSnippet(group: "drawer") == """
    # Tuning · Drawer (0.2.0 (1) · 709091b6)
    drawer.edge.fade = 36
    drawer.edge.wash = 0.55
    drawer.edge.hairline = true
    drawer.edge.style = hard
    """)
    #expect(store.valuesSnippet() == """
    # Tuning · Drawer, Session (0.2.0 (1) · 709091b6)
    drawer.edge.fade = 36
    drawer.edge.wash = 0.55
    drawer.edge.hairline = true
    drawer.edge.style = hard
    session.header.blurRadius = 14.5
    """)
    #expect(store.valuesSnippet(group: "catchUp").isEmpty)
  }

  @Test func randomizeStaysInRangeSnapsStepsAndUndoesLastRoll() {
    struct SeededGenerator: RandomNumberGenerator {
      var state: UInt64
      mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
      }
    }

    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(Knobs.fade)
    store.register(Knobs.wash)
    store.register(Knobs.rows)
    store.register(Knobs.hairline)
    store.register(Knobs.style)
    store.register(Knobs.morph)
    let untouched = Tunable<CGFloat>("session.header.blurRadius", "Radius", default: 8, in: 0...24, step: 0.5)
    store.register(untouched)
    store.set("session.header.blurRadius", to: .number(12))
    store.set("drawer.edge.fade", to: .number(42))

    #expect(!store.canUndoRoll(group: "drawer"))
    var rng = SeededGenerator(state: 0xC0FFEE)

    for _ in 0..<40 {
      store.randomize(group: "drawer", using: &rng)
      #expect(store.canUndoRoll(group: "drawer"))
      #expect(!store.canUndoRoll(group: "session"))
      #expect(untouched.read(store) == 12, "Other groups are untouched")

      let fade = Knobs.fade.read(store)
      #expect((0...80).contains(fade) && fade == fade.rounded(), "Step-snapped in 0...80: \(fade)")
      let wash = Knobs.wash.read(store)
      #expect((0...1).contains(wash), "In 0...1: \(wash)")
      let rows = Knobs.rows.read(store)
      #expect((1...10).contains(rows), "Int in 1...10: \(rows)")
      let duration = Knobs.morph.duration.read(store)
      #expect((0.05...2.0).contains(duration))
      #expect(abs((duration * 100).rounded() - duration * 100) < 1e-6, "Step 0.01: \(duration)")
      let bounce = Knobs.morph.bounce.read(store)
      #expect((-0.5...0.9).contains(bounce))
      #expect(abs((bounce * 100).rounded() - bounce * 100) < 1e-6, "Step 0.01: \(bounce)")
      #expect([EdgeStyle.soft, .hard].contains(Knobs.style.read(store)))
    }

    // Undo restores the state right before the last roll; rolling once from a
    // known state and undoing brings that exact state back.
    store.resetAll(group: "drawer")
    #expect(!store.canUndoRoll(group: "drawer"))
    store.set("drawer.edge.fade", to: .number(42))
    store.set("drawer.edge.style", to: .choice("hard"))
    let beforeOverrides = store.overrides

    store.randomize(group: "drawer", using: &rng)
    #expect(store.canUndoRoll(group: "drawer"))
    #expect(store.overrides != beforeOverrides)

    store.undoRoll(group: "drawer")
    #expect(!store.canUndoRoll(group: "drawer"))
    #expect(store.overrides == beforeOverrides)
    #expect(Knobs.fade.read(store) == 42)
    #expect(Knobs.style.read(store) == .hard)

    // Reset still restores defaults and clears undo.
    store.randomize(group: "drawer", using: &rng)
    #expect(store.canUndoRoll(group: "drawer"))
    store.resetAll(group: "drawer")
    #expect(!store.canUndoRoll(group: "drawer"))
    #expect(store.overrides == ["session.header.blurRadius": .number(12)])

    // Edge cases where step exceeds the range stay snapped to the lower bound.
    let narrow = TunableDescriptor(
      key: "test.narrow", label: "Narrow", kind: .number, swiftType: "Double",
      defaultValue: .number(0), range: 0...0.2, step: 1, choices: nil
    )
    #expect(!narrow.hasMultipleValues)
    for _ in 0..<10 {
      #expect(narrow.randomValue(using: &rng) == .number(0))
      #expect(narrow.alternateValue(from: .number(0), using: &rng) == .number(0))
    }
    let narrowInt = TunableDescriptor(
      key: "test.narrowInt", label: "Narrow Int", kind: .number, swiftType: "Int",
      defaultValue: .number(0), range: 0...1, step: 2, choices: nil
    )
    #expect(!narrowInt.hasMultipleValues)
    for _ in 0..<10 {
      #expect(narrowInt.randomValue(using: &rng) == .number(0))
      #expect(narrowInt.alternateValue(from: .number(0), using: &rng) == .number(0))
    }
  }

  @Test(arguments: [
    (initiallyEnabled: true, initialValue: nil as TuneValue?, mutateTo: TuneValue?.some(.number(40)), expectedChanges: 1),
    (initiallyEnabled: false, initialValue: nil, mutateTo: nil, expectedChanges: 1),
    (initiallyEnabled: true, initialValue: .number(40), mutateTo: .number(40), expectedChanges: 0),
  ])
  func readersObserveChanges(
    _ scenario: (initiallyEnabled: Bool, initialValue: TuneValue?, mutateTo: TuneValue?, expectedChanges: Int)
  ) {
    let store = TuningStore(defaults: nil)
    if scenario.initiallyEnabled { store.setEnabled(true) }
    if let initialValue = scenario.initialValue { store.set("drawer.edge.fade", to: initialValue) }
    let changed = LockIsolated(0)
    withObservationTracking {
      _ = Knobs.fade.read(store)
    } onChange: {
      changed.withValue { $0 += 1 }
    }
    if let mutateTo = scenario.mutateTo {
      store.set("drawer.edge.fade", to: mutateTo)
    } else {
      store.setEnabled(true)
    }
    #expect(changed.value == scenario.expectedChanges)
  }

  @Test func springsReadBothHalves() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.set("drawer.search.morph.duration", to: .number(0.5))
    #expect(Knobs.morph.duration.read(store) == 0.5)
    #expect(Knobs.morph.bounce.read(store) == 0.15)
  }

  @Test func composerKeyboardTunablesRegisterInComposerGroup() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    #expect(ComposerTunables.keyboardChipTravel.read(store) == 6)
    #expect(ComposerTunables.keyboardChipBlur.read(store) == 3)
    #expect(store.descriptors.map(\.key) == [
      "composer.keyboard.chipTravel",
      "composer.keyboard.chipBlur",
    ])
    #expect(store.descriptors.allSatisfy { $0.group == "composer" })
  }

  @Test func plusMenuAndModelPickerReconcileSharedComposerMorphTunables() {
    let plusMenuOnly = ComposerMorphTunables.plusMenuSheetDescriptors
    let plusMenuKeys = ComposerMorphTunables.plusMenuSheetKeys
    #expect(!plusMenuKeys.contains("composer.plusMenu.drop"))
    #expect(!plusMenuKeys.contains("composer.plusMenu.inset"))
    #expect(!plusMenuKeys.contains("composer.flight.duration"))

    for first in [false, true] {
      for second in [false, true] {
        for third in [false, true] {
          let store = TuningStore(defaults: nil)
          store.setEnabled(true)
          let mainReference = TuningStore(defaults: nil)
          mainReference.setEnabled(true)

          // Seed explicit overrides on shared keys before toggling; they must survive every transition.
          store.set("composer.morph.topRadius", to: .number(31))
          store.set("composer.flight.duration", to: .number(0.44))
          store.set("composer.plusMenu.drop", to: .number(12))

          for modelPicker in [first, second, third] {
            if modelPicker {
              ModelPickerTunables.register(in: store)
              ModelPickerTunables.register(in: mainReference)
            } else {
              ModelPickerTunables.unregister(in: store)
              ModelPickerTunables.unregister(in: mainReference)
            }
            ComposerMorphTunables.registerPlusMenuSheet(in: store)

            #expect(store.descriptors.filter { !plusMenuKeys.contains($0.key) } == mainReference.descriptors)
            #expect(store.descriptors.filter { plusMenuKeys.contains($0.key) } == plusMenuOnly)

            if modelPicker {
              #expect(store.descriptor(for: "composer.flight.duration")?.defaultValue == .number(0.34))
            }

            // Explicit overrides of shared keys survive every toggle order.
            #expect(store.overrides["composer.morph.topRadius"] == .number(31))
            #expect(store.overrides["composer.flight.duration"] == .number(0.44))
            #expect(store.overrides["composer.plusMenu.drop"] == .number(12))

            // Idempotent repeat does not mutate descriptors or bump catalogRevision.
            let revisionBeforeRepeat = store.catalogRevision
            ComposerMorphTunables.registerPlusMenuSheet(in: store)
            #expect(store.catalogRevision == revisionBeforeRepeat)
          }
        }
      }
    }
  }

  @Test func drawerMotionTunablesDefaultToNativeLiterals() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    DrawerTunables.register(in: store)

    #expect(DrawerTunables.recedeScale.read(store) == 0.96)
    #expect(DrawerTunables.dimDark.read(store) == 0.7)
    #expect(DrawerTunables.dimLight.read(store) == 0.6)
    #expect(DrawerTunables.dimPower.read(store) == 1.3)
    #expect(abs(DrawerDepth.scale(progress: 0, reducedMotion: false) - 0.96) < 1e-6)
    #expect(abs(DrawerDepth.scale(progress: 1, reducedMotion: false) - 1.0) < 1e-6)
    #expect(abs(DrawerDim.maximum(for: UITraitCollection(userInterfaceStyle: .dark)) - 0.7) < 1e-6)
    #expect(abs(DrawerDim.maximum(for: UITraitCollection(userInterfaceStyle: .light)) - 0.6) < 1e-6)
    #expect(abs(DrawerDim.alpha(progress: 0, maximum: 0.7) - 0.7) < 1e-6)
    #expect(abs(DrawerDim.alpha(progress: 1, maximum: 0.7)) < 1e-6)
  }
}

struct TuningWireTests {
  @Test func anOlderMacReceivesEveryBatchedValueAndResetAsLegacyEchoes() async throws {
    let outbox = TuningOutbox()
    await outbox.push(.values(["a": nil, "b": .number(2)]))
    #expect(await outbox.drain(supportsBatches: false) == [
      .value(key: "a", value: nil), .value(key: "b", value: .number(2)),
    ])
    let decoder = JSONDecoder()
    #expect(try decoder.decode(TuningServerMessage.self, from: Data(#"{"type":"welcome","name":"Old Mac"}"#.utf8)) == .welcome(name: "Old Mac"))
    #expect(try decoder.decode(TuningServerMessage.self, from: Data(#"{"type":"welcome","capabilities":["values"]}"#.utf8)) == .welcome(name: nil, capabilities: ["values"]))
  }
  @Test func batchEchoKeepsResetsAndSupersedesEditsInBothDirections() async throws {
    let outbox = TuningOutbox()
    await outbox.push(.value(key: "a", value: .number(1)))
    await outbox.push(.values(["a": nil, "b": .number(2)]))
    await outbox.push(.value(key: "b", value: .number(3)))
    await outbox.push(.values(["c": nil]))
    let values: [String: TuneValue?] = ["a": nil, "b": .number(3), "c": nil]
    #expect(await outbox.drain() == [.values(values)])
    let bytes = try JSONEncoder().encode(TuningPhoneMessage.values(values))
    let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let wire = try #require(object["values"] as? [String: Any])
    #expect(wire["a"] is NSNull)
    #expect(wire["c"] is NSNull)
    #expect(wire["b"] as? Int == 3)
  }
  @Test func linksParseAndRefuseAnythingElse() throws {
    let link = try #require(TuningLink("opencode://tune?u=ws://my-mac.tail1234.ts.net:4791/phone&c=K7Q2MX"))
    #expect(link.socketURL.absoluteString == "ws://my-mac.tail1234.ts.net:4791/phone")
    #expect(link.code == "K7Q2MX")
    #expect(link.hostLabel == "my-mac.tail1234.ts.net")
    #expect(TuningLink(link.url.absoluteString) == link)
    #expect(TuningLink("opencode://tune?u=http://my-mac:4791/phone&c=K7Q2MX") == nil)
    #expect(TuningLink("opencode://tune?u=ws://my-mac:4791/phone&c=no") == nil)
    #expect(TuningLink("opencode://tune?u=ws://my-mac:4791/phone&c=K7Q2M%26") == nil)
    #expect(TuningLink("opencode://session?u=ws://my-mac:4791/phone&c=K7Q2MX") == nil)
    // Only a Mac on the tailnet, the local network, or this device.
    for host in ["127.0.0.1", "100.101.102.103", "192.168.1.20", "10.0.0.4", "my-mac.local", "my-mac", "[::1]"] {
      #expect(TuningLink("opencode://tune?u=ws://\(host):4791/phone&c=K7Q2MX") != nil, "\(host)")
    }
    for host in ["example.com", "8.8.8.8", "100.200.1.1", "evil.ts.net.example.com", "134744072", "[2606:4700:4700::1111]"] {
      #expect(TuningLink("opencode://tune?u=wss://\(host)/phone&c=K7Q2MX") == nil, "\(host)")
    }
  }

  @Test func theOutboxSendsOnlyEachKeysLatest() async {
    let outbox = TuningOutbox()
    await outbox.push(.registered(Knobs.fade.descriptor))
    for value in stride(from: 30.0, through: 40, by: 1) {
      await outbox.push(.value(key: "drawer.edge.fade", value: .number(value)))
    }
    await outbox.push(.value(key: "drawer.edge.wash", value: nil))
    #expect(await outbox.drain() == [
      .registered(Knobs.fade.descriptor),
      .value(key: "drawer.edge.fade", value: .number(40)),
      .value(key: "drawer.edge.wash", value: nil),
    ])
    #expect(await outbox.drain().isEmpty)
  }

  @Test func serverMessagesDecode() throws {
    func decode(_ json: String) throws -> TuningServerMessage {
      try JSONDecoder().decode(TuningServerMessage.self, from: Data(json.utf8))
    }
    #expect(try decode(#"{"type":"welcome","name":"My Mac"}"#) == .welcome(name: "My Mac"))
    #expect(try decode(#"{"type":"set","key":"a.b","value":36}"#) == .set(key: "a.b", value: .number(36)))
    #expect(try decode(#"{"type":"set","key":"a.b","value":true}"#) == .set(key: "a.b", value: .bool(true)))
    #expect(try decode(#"{"type":"set","key":"a.b","value":"hard"}"#) == .set(key: "a.b", value: .choice("hard")))
    #expect(try decode(#"{"type":"set","key":"a.b","value":null}"#) == .set(key: "a.b", value: nil))
    #expect(try decode(#"{"type":"setValues","values":{"a":null,"b":0.78}}"#) == .setValues(["a": nil, "b": .number(0.78)]))
    #expect(try decode(#"{"type":"resetAll","group":"drawer"}"#) == .resetAll(group: "drawer"))
    #expect(try decode(#"{"type":"randomize","group":"drawer"}"#) == .randomize(group: "drawer"))
    #expect(try decode(#"{"type":"undoRoll","group":"drawer"}"#) == .undoRoll(group: "drawer"))
    #expect(try decode(#"{"type":"panel","shown":true}"#) == .panel(shown: true))
    #expect(try decode(#"{"type":"preset","key":"drawer.spacing","index":2}"#) == .preset(key: "drawer.spacing", index: 2))
    #expect(try decode(#"{"type":"hide","group":"drawer","hidden":true}"#) == .hide(group: "drawer", hidden: true))
    #expect(try decode(#"{"type":"later"}"#) == .unknown("later"))
  }

  @Test func phoneMessagesEncodeTheSchema() throws {
    let message = TuningPhoneMessage.hello(.init(
      code: "K7Q2MX", device: "iPhone", app: "1.0",
      schema: [Knobs.fade.descriptor], values: ["drawer.edge.fade": .number(36)]
    ))
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    #expect(json["type"] as? String == "hello")
    let schema = try #require((json["schema"] as? [[String: Any]])?.first)
    #expect(schema["key"] as? String == "drawer.edge.fade")
    #expect(schema["group"] as? String == "drawer")
    #expect(schema["kind"] as? String == "number")
    #expect(schema["default"] as? Double == 28)
    #expect(schema["min"] as? Double == 0 && schema["max"] as? Double == 80 && schema["step"] as? Double == 1)
    #expect((json["values"] as? [String: Double]) == ["drawer.edge.fade": 36])

    let reset = try JSONSerialization.jsonObject(with: JSONEncoder().encode(TuningPhoneMessage.value(key: "a.b", value: nil))) as? [String: Any]
    #expect(reset?["value"] is NSNull)
    let decoded = try JSONDecoder().decode(TunableDescriptor.self, from: JSONEncoder().encode(Knobs.fade.descriptor))
    #expect(decoded == Knobs.fade.descriptor)
  }

  @Test func phoneMessagesTellTheMacWhatsOnScreen() throws {
    func json(_ message: TuningPhoneMessage) throws -> [String: Any] {
      try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    }
    let hello = try json(.hello(.init(
      code: "K7Q2MX", device: "iPhone", app: "1.0", schema: [], values: [:],
      context: .drawer, hidden: ["catchUp"], presets: [DrawerTunables.spacing]
    )))
    #expect((hello["context"] as? [String: Any])?["id"] as? String == "drawer")
    #expect((hello["context"] as? [String: Any])?["groups"] as? [String] == ["drawer", "motion"])
    #expect(hello["hidden"] as? [String] == ["catchUp"])
    let presets = try #require((hello["presets"] as? [[String: Any]])?.first)
    #expect(presets["key"] as? String == "drawer.spacing")
    #expect(presets["group"] as? String == "drawer")
    let compact = try #require((presets["presets"] as? [[String: Any]])?[1])
    #expect(compact["name"] as? String == "Compact")
    #expect((compact["values"] as? [String: Any])?["drawer.row.height"] as? Double == 38)

    #expect(try json(TuningPhoneMessage(.context(.session)))["type"] as? String == "context")
    #expect(try json(TuningPhoneMessage(.hiddenGroups(["drawer"])))["groups"] as? [String] == ["drawer"])
    #expect(try json(TuningPhoneMessage(.rollUndoGroups(["drawer"])))["groups"] as? [String] == ["drawer"])
    #expect(try json(TuningPhoneMessage(.presets(DrawerTunables.spacing)))["type"] as? String == "presets")
  }

  @Test func aLinkCarriesTheMacsOtherAddresses() throws {
    let text = "opencode://tune?u=ws://my-mac.tail1234.ts.net:4791/phone&a=ws://192.168.1.20:4791/phone&a=ws://8.8.8.8:4791/phone&c=K7Q2MX"
    let link = try #require(TuningLink(text))
    // A public address is never taken.
    #expect(link.candidates.map(\.absoluteString) == ["ws://my-mac.tail1234.ts.net:4791/phone", "ws://192.168.1.20:4791/phone"])
    #expect(TuningLink(link.url.absoluteString) == link)
  }
}

@MainActor
@Suite(.serialized)
struct TuningFeatureTests {
  /// A socket the test drives: what the phone sent, and a way to answer.
  nonisolated final class FakeServer: Sendable {
    let sent = LockIsolated<[TuningPhoneMessage]>([])
    let opened = LockIsolated<[URL]>([])
    let continuation = LockIsolated<AsyncThrowingStream<TuningServerMessage, any Error>.Continuation?>(nil)

    var client: TuningRemoteClient {
      TuningRemoteClient(
        open: { url in
          self.opened.withValue { $0.append(url) }
          let (stream, continuation) = AsyncThrowingStream<TuningServerMessage, any Error>.makeStream()
          self.continuation.setValue(continuation)
          return TuningSocket(messages: stream, send: { message in self.sent.withValue { $0.append(message) } }, close: {})
        },
        device: { ("Kit’s iPhone", "1.0") },
        copy: { _ in }
      )
    }

    func say(_ message: TuningServerMessage) { continuation.value?.yield(message) }
    func drop(_ error: any Error = URLError(.networkConnectionLost)) { continuation.value?.finish(throwing: error) }
  }

  private let link = "opencode://tune?u=ws://127.0.0.1:4791/phone&c=K7Q2MX"

  @Test(arguments: [false, true])
  func echoesUseTheConnectedMacsCapabilities(batchEchoes: Bool) async {
    let server = FakeServer()
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.register(Knobs.fade)
    tuning.register(Knobs.wash)
    let store = makeStore(server, tuning: tuning, clock: TestClock())
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.linkReceived(link))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 1 }
    server.say(.welcome(name: "Mac", capabilities: batchEchoes ? ["values"] : []))
    await store.receive(\.remote.message)
    let values: [String: TuneValue?] = ["drawer.edge.fade": .number(50), "drawer.edge.wash": .number(0.2)]
    server.say(.setValues(values))
    await store.receive(\.remote.message)
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) {
      if batchEchoes { return server.sent.value.contains(.values(values)) }
      return server.sent.value.contains(.value(key: "drawer.edge.fade", value: .number(50)))
        && server.sent.value.contains(.value(key: "drawer.edge.wash", value: .number(0.2)))
    }
    #expect(server.sent.value.contains(.values(values)) == batchEchoes)
    await store.send(.disconnectTapped)
  }

  @Test func theMacSetsAWholePresetInOneRevision() async {
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.register(Knobs.fade)
    tuning.register(Knobs.wash)
    let store = makeStore(FakeServer(), tuning: tuning, clock: TestClock())
    let revision = tuning.revision
    await store.send(.remote(.message(.setValues([
      "drawer.edge.fade": .number(60), "drawer.edge.wash": .number(0.4),
    ]))))
    #expect(tuning.revision == revision + 1)
    #expect(Knobs.fade.read(tuning) == 60)
    #expect(Knobs.wash.read(tuning) == 0.4)
  }

  private func makeStore(
    _ server: FakeServer,
    tuning: TuningStore,
    clock: TestClock<Duration>,
    playgroundCommands: PlaygroundCommandCenter = PlaygroundCommandCenter()
  ) -> TestStoreOf<TuningFeature> {
    TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.tuningRemote = server.client
      $0.continuousClock = clock
      $0.playgroundCommands = playgroundCommands
    }
  }

  @Test func theMacSetsValuesAndSeesEveryChange() async {
    let server = FakeServer()
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.register(Knobs.fade)
    tuning.set("drawer.edge.fade", to: .number(40))
    let clock = TestClock()
    let playgroundCommands = PlaygroundCommandCenter()
    let store = makeStore(server, tuning: tuning, clock: clock, playgroundCommands: playgroundCommands)

    await store.send(.linkReceived(link)) {
      $0.$linkText.withLock { $0 = "opencode://tune?u=ws://127.0.0.1:4791/phone&c=K7Q2MX" }
    }
    await store.receive(\.remote.connecting) { $0.remote = .connecting }
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { !server.sent.value.isEmpty }
    #expect(server.opened.value.map(\.absoluteString) == ["ws://127.0.0.1:4791/phone"])
    #expect(server.sent.value == [.hello(.init(
      code: "K7Q2MX", device: "Kit’s iPhone", app: "1.0",
      schema: [Knobs.fade.descriptor], values: ["drawer.edge.fade": .number(40)]
    ))])

    server.say(.welcome(name: "My Mac"))
    await store.receive(\.remote.message) {
      $0.remote = .connected(name: "My Mac")
    }
    #expect(playgroundCommands.controlsOnMac)

    // The Mac sets a value: stored clamped, and echoed as stored.
    server.say(.set(key: "drawer.edge.fade", value: .number(99)))
    await store.receive(\.remote.message) {
      $0.highlightedKey = "drawer.edge.fade"
    }
    #expect(Knobs.fade.read(tuning) == 80)
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.sent.value.contains(.value(key: "drawer.edge.fade", value: .number(80))) }
    await clock.advance(by: .seconds(1.2))
    await store.receive(\.highlightEnded) { $0.highlightedKey = nil }

    // The panel changes one: the Mac hears it.
    await store.send(.valueChanged(key: "drawer.edge.fade", value: nil))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.sent.value.contains(.value(key: "drawer.edge.fade", value: nil)) }
    #expect(server.sent.value.filter { if case .value = $0 { true } else { false } } == [
      .value(key: "drawer.edge.fade", value: .number(80)),
      .value(key: "drawer.edge.fade", value: nil),
    ])

    server.say(.panel(shown: true))
    await store.receive(\.remote.message) {
      $0.isPanelShown = true
      $0.$isCollapsed.withLock { $0 = false }
      $0.$controlsOnMacWhenPaired.withLock { $0 = false }
    }

    await store.send(.disconnectTapped) {
      $0.$linkText.withLock { $0 = nil }
      $0.remote = .off
    }
  }

  @Test func theMacsPageDrivesPresetsAndSettledGroups() async {
    let server = FakeServer()
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.register(DrawerTunables.spacing)
    let playgroundCommands = PlaygroundCommandCenter()
    let store = makeStore(server, tuning: tuning, clock: TestClock(), playgroundCommands: playgroundCommands)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.summoned) { $0.isPanelShown = true }
    await store.send(.linkReceived(link))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 1 }
    server.say(.welcome(name: "My Mac"))
    await store.receive(\.remote.message)
    // Every panel form leaves the screen while the Mac owns the controls.
    #expect(playgroundCommands.controlsOnMac)

    server.say(.preset(key: "drawer.spacing", index: 1))
    await store.receive(\.remote.message)
    #expect(DrawerTunables.rowHeight.read(tuning) == 38)
    server.say(.hide(group: "drawer", hidden: true))
    await store.receive(\.remote.message)
    #expect(tuning.hiddenGroups == ["drawer"])
    // Asked for the panel, it comes back unfolded.
    server.say(.panel(shown: true))
    await store.receive(\.remote.message)
    #expect(store.state.isPanelShown && !store.state.isCollapsed)
    #expect(!playgroundCommands.controlsOnMac)
  }

  @Test func macControlsAreAutomaticPersistChoicesAndRecoverOnDisconnectOrGesture() async {
    let tuning = TuningStore(defaults: nil)
    let playgroundCommands = PlaygroundCommandCenter()
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.playgroundCommands = playgroundCommands
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    #expect(store.state.controlsOnMacWhenPaired)
    await store.send(.summoned)
    await store.send(.collapseTapped)
    await store.send(.remote(.message(.welcome(name: "My Mac"))))
    #expect(playgroundCommands.controlsOnMac)
    #expect(tuning.playgroundStatus.controlsOnMac)
    #expect(store.state.isPanelShown && store.state.isCollapsed, "Remember the pill while the overlay is hidden")

    await store.send(.remote(.dropped))
    #expect(!playgroundCommands.controlsOnMac)
    #expect(!tuning.playgroundStatus.controlsOnMac)
    #expect(store.state.controlsOnMacWhenPaired, "Losing a socket is not a change of preference")
    await store.send(.remote(.message(.welcome(name: "My Mac"))))
    #expect(playgroundCommands.controlsOnMac)

    await store.send(.remote(.message(.playgroundCommand(.init(action: "controlsOnMac", flag: false)))))
    #expect(!playgroundCommands.controlsOnMac)
    #expect(!TuningFeature.State().controlsOnMacWhenPaired, "An explicitly chosen phone mode survives recreating the state")
    await store.send(.remote(.dropped))
    await store.send(.remote(.message(.welcome(name: "My Mac"))))
    #expect(!playgroundCommands.controlsOnMac)

    await store.send(.remote(.message(.playgroundCommand(.init(action: "controlsOnMac", flag: true)))))
    #expect(TuningFeature.State().controlsOnMacWhenPaired)
    await store.send(.summoned)
    #expect(!playgroundCommands.controlsOnMac)
    #expect(store.state.isPanelShown, "The recovery gesture shows the panel even when it was hidden as a pill")
    #expect(!tuning.playgroundStatus.controlsOnMac)

    await store.send(.remote(.message(.playgroundCommand(.init(action: "controlsOnMac", flag: true)))))
    await store.send(.disconnectTapped)
    #expect(!playgroundCommands.controlsOnMac)
    #expect(store.state.controlsOnMacWhenPaired)
  }

  @Test func pastingATuneLinkReadsThroughPasteboardDependency() async {
    let server = FakeServer()
    let clock = TestClock()
    let tuning = TuningStore(defaults: nil)
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.tuningRemote = server.client
      $0.continuousClock = clock
      $0.pasteboard.string = { self.link }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.pasteLinkTapped)
    await store.receive(.linkReceived(link))
    await store.receive(.remote(.connecting))
    #expect(store.state.linkText == link)
    await store.send(.disconnectTapped)
  }

  @Test func aDroppedLinkReconnectsWithBackoff() async {
    let server = FakeServer()
    let clock = TestClock()
    let tuning = TuningStore(defaults: nil)
    let store = makeStore(server, tuning: tuning, clock: clock)
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.linkReceived(link))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 1 }
    server.say(.welcome(name: nil))
    await store.receive(\.remote.message)
    #expect(store.state.remote == .connected(name: nil))

    server.drop()
    await store.receive(\.remote.dropped)
    #expect(store.state.remote == .retrying)
    await Task.megaYield()
    await clock.advance(by: .milliseconds(900))
    #expect(server.opened.value.count == 1, "Waits a second before the first retry")
    await clock.advance(by: .milliseconds(100))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 2 }
    #expect(store.state.remote == .retrying, "Still retrying until the server welcomes it")

    server.drop()
    await store.receive(\.remote.dropped)
    await Task.megaYield()
    await clock.advance(by: .seconds(1))
    #expect(server.opened.value.count == 2, "Never welcomed: the next pause doubles")
    await clock.advance(by: .seconds(1))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 3 }

    await store.send(.stopped)
    #expect(store.state.remote == .off)
    #expect(store.state.link != nil, "Turning tuning off keeps the link for next time")
  }

  @Test func aWrongCodeStopsTrying() async {
    let server = FakeServer()
    let clock = TestClock()
    let store = makeStore(server, tuning: TuningStore(defaults: nil), clock: clock)
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.linkReceived(link))
    await eventually(timeout: .seconds(1), step: .milliseconds(5), yield: true) { server.opened.value.count == 1 }
    server.drop(TuningRemoteError.refused)
    await store.receive(\.remote.refused)
    #expect(store.state.remote == .refused)
    await clock.advance(by: .seconds(60))
    #expect(server.opened.value.count == 1)
  }

  @Test func panelControlsAndCopyAsSwift() async {
    let copied = LockIsolated<[String]>([])
    let tuning = TuningStore(defaults: nil, appBuild: "0.2.0 (1) · test")
    tuning.setEnabled(true)
    tuning.register(Knobs.fade)
    let clock = TestClock()
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.continuousClock = clock
      $0.tuningRemote.copy = { text in copied.withValue { $0.append(text) } }
    }

    await store.send(.summoned) { $0.isPanelShown = true }
    await store.send(.collapseTapped) { $0.$isCollapsed.withLock { $0 = true } }
    await store.send(.expandTapped) { $0.$isCollapsed.withLock { $0 = false } }
    await store.send(.showsAllToggled) { $0.showsAll = true }
    await store.send(.copySwiftTapped(group: nil))
    await store.send(.copyValuesTapped(group: nil))
    #expect(copied.value.isEmpty, "Nothing changed, nothing to copy")

      await store.send(.valueChanged(key: "drawer.edge.fade", value: .number(36)))
    await store.send(.copySwiftTapped(group: nil)) {
      $0.didCopy = true
      $0.lastCopied = #"Tunable<CGFloat>("drawer.edge.fade", "Fade", default: 36, in: 0...80, step: 1)  // was 28"#
    }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.copiedShown) { $0.didCopy = false }
    #expect(copied.value == [#"Tunable<CGFloat>("drawer.edge.fade", "Fade", default: 36, in: 0...80, step: 1)  // was 28"#])

    await store.send(.copyValuesTapped(group: "drawer")) {
      $0.didCopy = true
      $0.lastCopied = """
      # Tuning · Drawer (0.2.0 (1) · test)
      drawer.edge.fade = 36
      """
    }
    await clock.advance(by: .seconds(1.5))
    await store.receive(\.copiedShown) { $0.didCopy = false }
    #expect(copied.value.last == """
    # Tuning · Drawer (0.2.0 (1) · test)
    drawer.edge.fade = 36
    """)

    await store.send(.randomizeTapped(group: "drawer"))
    #expect(tuning.canUndoRoll(group: "drawer"))
    #expect(Knobs.fade.read(tuning) != 36)
    await store.send(.undoRollTapped(group: "drawer"))
    #expect(!tuning.canUndoRoll(group: "drawer"))
    #expect(Knobs.fade.read(tuning) == 36)

    await store.send(.resetTapped(group: "drawer"))
    #expect(tuning.overrides.isEmpty)
    await store.send(.linkReceived("https://example.com"))
    await store.send(.closeTapped) { $0.isPanelShown = false }
  }

  @Test func aGroupSettlesOutOfThePanelAndComesBack() async {
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: { $0.tuning = tuning }
    tuning.set("drawer.edge.fade", to: .number(40))
    await store.send(.groupHidden("drawer", true))
    #expect(tuning.hiddenGroups == ["drawer"])
    // Its values stay applied.
    #expect(tuning.overrides["drawer.edge.fade"] == .number(40))
    await store.send(.groupHidden("drawer", false))
    #expect(tuning.hiddenGroups.isEmpty)
  }

  @Test func turningTuningOffReadsEveryDefault() async {
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.set("drawer.edge.fade", to: .number(40))
    var shown = TuningFeature.State()
    shown.isPanelShown = true
    let store = TestStore(initialState: shown) { TuningFeature() } withDependencies: { $0.tuning = tuning }
    await store.send(.turnOffTapped) {
      $0.isPanelShown = false
      $0.$enabled.withLock { $0 = false }
    }
    #expect(!tuning.isEnabled)
    #expect(Knobs.fade.read(tuning) == 28)
  }

  @Test func composerReplaysAndLoopsRouteStraightToComposerPlayground() async {
    let tuning = TuningStore(defaults: nil)
    let playgroundCommands = PlaygroundCommandCenter()
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
      $0.playgroundCommands = playgroundCommands
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    for action in ["call", "dictation", "plusMenu", "plusPhotos", "picker", "level"] {
      await store.send(.remote(.message(.playgroundCommand(.init(action: "select", value: "transcript")))))
      #expect(store.state.activePlayground == .transcript)
      await store.send(.remote(.message(.playgroundCommand(.init(action: "replay", value: action)))))
      #expect(store.state.activePlayground == .composer, "replay:\(action)")

      await store.send(.remote(.message(.playgroundCommand(.init(action: "select", value: "transcript")))))
      #expect(store.state.activePlayground == .transcript)
      await store.send(.remote(.message(.playgroundCommand(.init(action: "loop", value: action, flag: true)))))
      #expect(store.state.activePlayground == .composer, "loop:\(action)")
    }
  }
}

@MainActor
struct TuningSummonTests {
  @Test func theGestureShowsThePanelThenHidesIt() async {
    let played = LockIsolated<[Haptic]>([])
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = TuningStore(defaults: nil)
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    await store.send(.summoned) { $0.isPanelShown = true }
    #expect(played.value == [.confirm])
    // The gesture again: it goes, quietly.
    await store.send(.summoned) { $0.isPanelShown = false }
    #expect(played.value == [.confirm])
  }

  @Test func onlyDebugBuildsOrDeveloperModeGetTuning() {
    #expect(InternalBuild.isDebug)
    // Under the lab's release gate, Developer Mode alone opens it.
    #expect(TuningAccess.isAvailable == (!TuningAccess.actsAsRelease || DeveloperMode.isEnabled))
  }

  @Test func theRecognizersNeverGetInTheWay() {
    let recognizers = TuningGestures.makeRecognizers(action: {}, toggleSlowMotion: {})
    #expect(recognizers.count == 3)
    let taps = recognizers.compactMap { $0 as? UITapGestureRecognizer }.map { [$0.numberOfTouchesRequired, $0.numberOfTapsRequired] }
    #expect(taps == [[3, 2], [2, 3]]) // Summon; Slow Motion's toggle.
    let hold = recognizers.compactMap { $0 as? UILongPressGestureRecognizer }.first
    #expect(hold?.numberOfTouchesRequired == 4 && hold?.minimumPressDuration == 0.45)
    for recognizer in recognizers {
      #expect(!recognizer.cancelsTouchesInView && !recognizer.delaysTouchesBegan && !recognizer.delaysTouchesEnded)
      #expect(recognizer.delegate?.gestureRecognizer?(recognizer, shouldRecognizeSimultaneouslyWith: UIPanGestureRecognizer()) == true)
    }
  }
}

struct TuningPanelGroupTests {
  @Test func aScreenListsOnlyItsOwnGroups() {
    let registered = ["drawer", "catchUp", "composer", "session", "projectPicker"]
    #expect(TuningPanelGroups.shown(registered: registered, context: .drawer, showsAll: false, hidden: []) == ["drawer"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .catchUp, showsAll: false, hidden: []) == ["catchUp"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .session, showsAll: false, hidden: []) == ["session", "composer", "projectPicker"]) // Own order, only groups with tunables
    #expect(TuningPanelGroups.shown(registered: registered, context: .composerPlayground, showsAll: false, hidden: []) == ["composer", "projectPicker", "drawer"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .settings, showsAll: false, hidden: []).isEmpty)
  }

  @Test func allListsEveryGroupThisScreensFirst() {
    let registered = ["drawer", "catchUp", "composer", "session"]
    #expect(TuningPanelGroups.shown(registered: registered, context: .session, showsAll: true, hidden: []) == ["session", "composer", "drawer", "catchUp"])
    #expect(TuningPanelGroups.shown(registered: registered, context: .settings, showsAll: true, hidden: []) == registered)
  }

  @Test func settledGroupsLeaveThePanel() {
    let registered = ["drawer", "composer", "session"]
    #expect(TuningPanelGroups.shown(registered: registered, context: .drawer, showsAll: false, hidden: ["drawer"]).isEmpty)
    #expect(TuningPanelGroups.shown(registered: registered, context: .session, showsAll: true, hidden: ["drawer", "session"]) == ["composer"])
  }

  @Test func contextsAreDeclaredAnywhere() {
    let voice = TuningContext("voice", groups: ["voice", "scope"])
    #expect(TuningContext("catchUp").groups == ["catchUp"])
    #expect(TuningPanelGroups.shown(registered: ["scope", "voice", "drawer"], context: voice, showsAll: false, hidden: []) == ["voice", "scope"])
  }

  @Test func settledGroupsPersist() throws {
    let suite = "tuning-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = TuningStore(defaults: defaults)
    let changed = LockIsolated(0)
    withObservationTracking { _ = first.hiddenGroups } onChange: { changed.withValue { $0 += 1 } }
    first.setHidden("drawer", true)
    first.setHidden("drawer", true)
    #expect(changed.value == 1)
    #expect(TuningStore(defaults: defaults).hiddenGroups == ["drawer"])
    first.setHidden("drawer", false)
    #expect(TuningStore(defaults: defaults).hiddenGroups.isEmpty)
  }

  @Test func titlesAndSectionsReadAsWords() {
    #expect(TuningTitle.format("catchUp") == "Catch Up")
    #expect(TuningTitle.format("drawer") == "Drawer")
    let rows = [Knobs.fade.descriptor, Knobs.morph.duration.descriptor, Knobs.rows.descriptor]
    #expect(TuningPanel.sections(rows).map(\.title) == ["Edge", "Search", "List"])
    #expect(TuningPanel.sections(rows, namesGroups: true).map(\.title) == ["Drawer · Edge", "Drawer · Search", "Drawer · List"])
  }

  @MainActor @Test func theStoreKnowsTheScreen() {
    let store = TuningStore(defaults: nil)
    #expect(store.context == .session)
    let changed = LockIsolated(0)
    withObservationTracking { _ = store.context } onChange: { changed.withValue { $0 += 1 } }
    store.setContext(.drawer)
    store.setContext(.drawer)
    #expect(store.context == .drawer)
    #expect(changed.value == 1)
  }

  @MainActor @Test func playgroundContextPinsAndRestoresTheUnderlyingScreenByOwnerToken() async {
    let store = TuningStore(defaults: nil)
    store.setContext(.settings)
    #expect(store.context == .settings)

    let firstToken = UUID()
    let secondToken = UUID()
    store.setPlaygroundContext(.transcriptPlayground, token: firstToken)
    #expect(store.context == .transcriptPlayground)
    #expect(store.context.displayTitle == "Transcript")

    // An app screen changing underneath (or a background view reporting) updates
    // appContext without displacing the active playground.
    store.setContext(.drawer)
    #expect(store.context == .transcriptPlayground)

    // Switching playgrounds hands ownership to the new token; the old token's
    // late teardown cannot clear the new playground's context.
    store.setPlaygroundContext(.sessionListPlayground, token: secondToken)
    #expect(store.context == .sessionListPlayground)
    #expect(store.context.displayTitle == "Session List")
    store.clearPlaygroundContext(token: firstToken)
    #expect(store.context == .sessionListPlayground)

    // Releasing the active token restores the underlying app context.
    store.clearPlaygroundContext(token: secondToken)
    #expect(store.context == .drawer)
  }

  @MainActor @Test func drawerAndComposerNamespacesRegisterAllExpectedKeys() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    DrawerTunables.register(in: store)
    CatchUpTunables.register(in: store)
    ComposerTunables.register(in: store)
    LevelScrubberTunables.register(in: store)
    TranscriptTunables.register(in: store)
    let keys = Set(store.descriptors.map(\.key))
    #expect(keys.contains("catchUp.swipe.commitFraction"))
    #expect(keys.contains("catchUp.swipe.decelerationRate"))
    #expect(keys.contains("catchUp.swipe.velocityThreshold"))
    #expect(keys.contains("catchUp.swipe.hapticThreshold"))
    #expect(keys.contains("catchUp.swipe.rubberBand"))
    #expect(keys.contains("catchUp.stack.backScale"))
    #expect(keys.contains("catchUp.stack.backOffset"))
    #expect(keys.contains("catchUp.stack.backLiftRatio"))
    #expect(keys.contains("catchUp.stack.backRotation"))
    #expect(keys.contains("catchUp.stack.revealFraction"))
    #expect(keys.contains("catchUp.card.cornerRadius"))
    #expect(keys.contains("catchUp.card.dragRotation"))
    #expect(keys.contains("catchUp.card.sideInset"))

    let catchUpRows = store.descriptors.filter { $0.group == "catchUp" }
    expectSections(catchUpRows, declared: [CatchUpTunables.sectionTitles, CatchUpFinishTunables.sectionTitles])
    store.randomize(group: "catchUp")
    #expect(store.canUndoRoll(group: "catchUp"))
    #expect(store.valuesSnippet(group: "catchUp").contains("catchUp."))
    store.undoRoll(group: "catchUp")
    #expect(store.overrides.filter { $0.key.hasPrefix("catchUp.") }.isEmpty)
    #expect(keys.contains("drawer.depth.recedeScale"))
    #expect(keys.contains("drawer.row.height"))
    #expect(keys.contains("drawer.edge.fade"))
    #expect(keys.contains("drawer.edge.bottom.mode"))
    #expect(keys.contains("composer.size.barHeight"))
    #expect(keys.contains("composer.size.cornerRadius"))
    #expect(keys.contains("composer.size.textStyle"))
    #expect(keys.contains("composer.spacing.horizontalMargin"))
    #expect(keys.contains("composer.spacing.bottomGap"))
    #expect(keys.contains("composer.spacing.textLeading"))
    #expect(keys.isSuperset(of: ["composer.lines.grow.duration", "composer.lines.grow.bounce", "composer.lines.sendShrinkSpeed", "composer.controls.plusOffset"]))
    #expect(keys.contains("composer.controls.buttonDiameter"))
    #expect(keys.contains("composer.controls.trailingGap"))
    #expect(keys.isSuperset(of: ["composer.level.arcStroke", "composer.level.arcSpan"]))
    #expect(keys.contains("transcript.row.flowHalf"))
    #expect(keys.contains("transcript.row.turnHalf"))
    #expect(keys.contains("transcript.row.sectionHalf"))
    #expect(keys.contains("transcript.bubble.cornerRadius"))
    #expect(keys.contains("transcript.arrivals.workingFinale"))
    #expect(keys.contains("transcript.growth.softEdge"))
    #expect(keys.contains("transcript.follow.arrivalOmega"))
    #expect(keys.contains("transcript.promotion.labelRise"))
    #expect(keys.isSuperset(of: ["transcript.send.flightOmega", "transcript.send.bubbleWaitMax"]))
    #expect(keys.contains("transcript.jump.duration"))
    #expect(keys.contains("transcript.reveal.agentGlowRise"))
    #expect(keys.contains("transcript.typography.bodySize"))
    #expect(keys.contains("transcript.typography.bodyLeading"))
    #expect(keys.contains("transcript.typography.bodyTone"))
    #expect(keys.contains("transcript.typography.h1Size"))
    #expect(keys.contains("transcript.typography.h2Size"))
    #expect(keys.contains("transcript.typography.h3Size"))
    #expect(keys.contains("transcript.typography.h3Weight"))
    #expect(keys.contains("transcript.typography.metaSize"))
    #expect(keys.contains("transcript.typography.listNumSize"))
    #expect(keys.contains("transcript.typography.codeLeading"))
    #expect(keys.contains("transcript.typography.paragraphGap"))

    let composerRows = store.descriptors.filter { $0.group == "composer" }
    expectSections(composerRows, declared: [
      ComposerTunables.sectionTitles, ComposerAutocompleteTunables.sectionTitles, LevelScrubberTunables.sectionTitles,
    ])

    let transcriptRows = store.descriptors.filter { $0.group == "transcript" }
    expectSections(transcriptRows, declared: [
      TranscriptTunables.sectionTitles, AgentImageTunables.sectionTitles, TextRevealTunables.sectionTitles,
      EmptyStateTunables.sectionTitles, InlineLinkTunables.sectionTitles, SessionLinkTunables.sectionTitles,
    ])
  }

  /// A group's panel shows exactly the sections its Tunables enums declare
  /// (`sectionTitles`, beside their tunables), each enum's in its own order.
  private func expectSections(_ rows: [TunableDescriptor], declared: [[String]], sourceLocation: SourceLocation = #_sourceLocation) {
    let shown = TuningPanel.sections(rows).map(\.title)
    #expect(Set(shown) == Set(declared.joined()), "Sections shown vs declared", sourceLocation: sourceLocation)
    for titles in declared {
      #expect(shown.filter(titles.contains) == titles, "\(titles) keep their order in \(shown)", sourceLocation: sourceLocation)
    }
  }

  @MainActor @Test func composerAndTranscriptPresetsRoundTripAndKeepShippedDefaults() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    ComposerTunables.register(in: store)
    TranscriptTunables.register(in: store)

    #expect(ComposerTunables.barHeight.read(store) == 56)
    #expect(ComposerTunables.horizontalMargin.read(store) == 20)
    #expect(ComposerTunables.plusOffset.read(store) == 28)
    #expect(ComposerTunables.buttonDiameter.read(store) == 34)
    #expect(ComposerTunables.trailingGap.read(store) == 11)
    #expect(ComposerTunables.textLeading.read(store) == 52)
    #expect(ComposerTunables.layout.matching(store.overrides) == 0)

    store.applyPreset("composer.layout", at: 1)
    #expect(ComposerTunables.barHeight.read(store) == 46)
    #expect(ComposerTunables.horizontalMargin.read(store) == 38)
    #expect(ComposerTunables.plusOffset.read(store) == 23)
    #expect(ComposerTunables.buttonDiameter.read(store) == 32)
    #expect(ComposerTunables.trailingGap.read(store) == 7)
    #expect(ComposerTunables.textLeading.read(store) == 44)
    #expect(ComposerTunables.bottomGap.read(store) == 4)
    #expect(ComposerTunables.layout.matching(store.overrides) == 1)

    store.applyPreset("composer.layout", at: 0)
    #expect(store.overrides.isEmpty)
    #expect(ComposerTunables.layout.matching(store.overrides) == 0)

    let defaultLayout = TranscriptTunables.layoutSnapshot(in: store)
    #expect(defaultLayout.flowHalf == 8 && defaultLayout.turnHalf == 12 && defaultLayout.sectionHalf == 16)
    #expect(defaultLayout.bodySize == 17 && defaultLayout.bodyLeading == 4.5 && defaultLayout.bodyTone == 0.92)
    #expect(defaultLayout.h1Size == 22 && defaultLayout.h2Size == 20 && defaultLayout.h3Size == 18 && defaultLayout.h3Weight == .bold)
    #expect(defaultLayout.metaSize == 17 && defaultLayout.listNumSize == 13 && defaultLayout.codeLeading == 3 && defaultLayout.paragraphGap == 16)
    store.set("transcript.row.flowHalf", to: .number(6))
    store.set("transcript.row.turnHalf", to: .number(9))
    store.set("transcript.row.sectionHalf", to: .number(12))
    let compactLayout = TranscriptTunables.layoutSnapshot(in: store)
    #expect(compactLayout.flowHalf == 6 && compactLayout.turnHalf == 9 && compactLayout.sectionHalf == 12)
    // Changing a motion-only tunable leaves layoutSnapshot unchanged.
    store.set("transcript.follow.arrivalOmega", to: .number(60))
    #expect(TranscriptTunables.layoutSnapshot(in: store) == compactLayout)
    // Changing a typography preset updates layoutSnapshot so rows reload.
    store.applyPreset("transcript.typography", at: 1)
    let beforeD52 = TranscriptTunables.layoutSnapshot(in: store)
    #expect(beforeD52.bodyLeading == 4 && beforeD52.bodyTone == 1 && beforeD52.h3Size == 17 && beforeD52.h3Weight == .semibold && beforeD52.codeLeading == 0)
    #expect(beforeD52 != compactLayout)
  }
}

struct TuningPlacementTests {
  /// A 402 × 874 phone: safe area 62 pt top, 34 pt bottom.
  let layout = TuningPlacementLayout(
    safeArea: CGRect(x: 0, y: 62, width: 402, height: 778),
    screen: CGRect(x: 0, y: 0, width: 402, height: 874)
  )
  let panel = CGSize(width: 300, height: 200)

  @Test func itRestsAgainstASideInsideTheSafeArea() {
    let trailing = layout.center(TuningPlacement(side: .trailing, y: 0), size: panel)
    #expect(abs(trailing.x - 244) < 0.01)
    #expect(abs(trailing.y - 170) < 0.01)
    let leading = layout.center(TuningPlacement(side: .leading, y: 1), size: panel)
    #expect(abs(leading.x - 158) < 0.01)
    #expect(abs(leading.y - 732) < 0.01)
  }

  @Test func aThrowCarriesItToTheSideItHeadsFor() {
    // Let go mid-screen moving left fast: the leading side, lower down.
    let landing = layout.placement(releasedAt: CGPoint(x: 220, y: 400), velocity: CGVector(dx: -500, dy: 300), size: panel)
    #expect(landing.side == .leading)
    #expect(!landing.isTucked)
    #expect(landing.y > 0.5 && landing.y < 1)
    // Dropped still, it stays on the side it's over.
    #expect(layout.placement(releasedAt: CGPoint(x: 260, y: 400), velocity: .zero, size: panel).side == .trailing)
  }

  @Test func nearTheTopOrBottomItSettlesIntoTheCorner() {
    #expect(layout.placement(releasedAt: CGPoint(x: 300, y: 190), velocity: .zero, size: panel).y == 0)
    #expect(layout.placement(releasedAt: CGPoint(x: 300, y: 715), velocity: .zero, size: panel).y == 1)
    #expect(layout.placement(releasedAt: CGPoint(x: 300, y: 2000), velocity: .zero, size: panel).y == 1)
  }

  @Test func thrownPastAnEdgeItTucksAway() {
    // Most of it already past the trailing edge.
    let pushed = layout.placement(releasedAt: CGPoint(x: 460, y: 400), velocity: .zero, size: panel)
    #expect(pushed.isTucked && pushed.side == .trailing)
    // A hard flick from the middle carries it past the leading edge.
    let flicked = layout.placement(releasedAt: CGPoint(x: 160, y: 400), velocity: CGVector(dx: -2400, dy: 0), size: panel)
    #expect(flicked.isTucked && flicked.side == .leading)
    // Its tab hugs that edge at the same height.
    let tab = layout.center(flicked, size: panel)
    #expect(abs(tab.x - 24) < 0.01)
    // Nudged partway off, it doesn't.
    #expect(!layout.placement(releasedAt: CGPoint(x: 300, y: 400), velocity: .zero, size: panel).isTucked)
  }

  @Test func theTabPullsBackOutOnATapOrAPullInward() {
    #expect(TuningPlacementLayout.pullsOut(translation: 0, velocity: 0, side: .trailing))
    #expect(TuningPlacementLayout.pullsOut(translation: -40, velocity: 0, side: .trailing))
    #expect(TuningPlacementLayout.pullsOut(translation: -10, velocity: -600, side: .trailing))
    #expect(!TuningPlacementLayout.pullsOut(translation: 30, velocity: 0, side: .trailing))
    #expect(TuningPlacementLayout.pullsOut(translation: 40, velocity: 0, side: .leading))
  }

  @Test func theKeyboardShrinksTheBandAndTheShareHolds() {
    let up = TuningPlacementLayout(
      safeArea: CGRect(x: 0, y: 62, width: 402, height: 778),
      screen: CGRect(x: 0, y: 0, width: 402, height: 874), keyboardTop: 500
    )
    #expect(abs(up.bounds.maxY - 492) < 0.01)
    let bottom = up.center(TuningPlacement(side: .trailing, y: 1), size: panel)
    #expect(abs(bottom.y + 100 - 492) < 0.01)
  }

  @Test func placementsAreSavedAsText() {
    let placement = TuningPlacement(side: .leading, y: 0.25, isTucked: true)
    #expect(TuningPlacement(text: placement.text) == placement)
    #expect(TuningPlacement(text: "") == TuningPlacement())
    #expect(TuningPlacement(text: "nonsense") == TuningPlacement())
  }
}
