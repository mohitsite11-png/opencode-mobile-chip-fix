import ComposableArchitecture
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct DrawerSpacingTests {
  /// What the drawer ships: D-66's Sidebar Grey spacing.
  @Test func defaultsAreWhatShipped() {
    let shipped: [(Tunable<CGFloat>, CGFloat)] = [
      (DrawerTunables.rowHeight, 44), (DrawerTunables.rowGap, 0), (DrawerTunables.rowEdge, 10),
      (DrawerTunables.textInset, 10), (DrawerTunables.trailingInset, 12), (DrawerTunables.rowCornerRadius, 10),
      (DrawerTunables.sectionAbove, 18), (DrawerTunables.sectionHeight, 34), (DrawerTunables.sectionBelow, 4),
      (DrawerTunables.shortcutsTop, 4), (DrawerTunables.shortcutsGap, 0), (DrawerTunables.shortcutsBelow, 0),
      (DrawerTunables.headerBottom, 4), (DrawerTunables.searchGap, 12),
      (DrawerTunables.footerHeight, 50), (DrawerTunables.footerPadding, 18),
      (DrawerTunables.topGap, 4), (DrawerTunables.bottomGap, 12),
      (DrawerTunables.fade, 19), (DrawerTunables.blurRadius, 2.5),
      (DrawerTunables.washStop, 0.84), (DrawerTunables.controlsReach, 0.5),
      (DrawerTunables.bottomFade, 14), (DrawerTunables.bottomBlurRadius, 2.5),
      (DrawerTunables.bottomWashStop, 0.65),
    ]
    let off = TuningStore(defaults: nil)
    for (tunable, value) in shipped {
      #expect(tunable.defaultValue == value, "\(tunable.key)")
      #expect(tunable.read(off) == value, "\(tunable.key)")
    }
    #expect(DrawerTunables.washOpacity.defaultValue == 0.7)
    #expect(DrawerTunables.bottomWashOpacity.defaultValue == 0.75)
    #expect(DrawerTunables.blurCurve.defaultValue == .smoothstep)
    #expect(DrawerTunables.bottomBlurCurve.defaultValue == .smoothstep)
    #expect(DrawerTunables.bottomEdge.defaultValue == .soft)
    #expect(DrawerTunables.bottomMode.defaultValue == .system)
    #expect(DrawerTunables.rowFont.defaultValue == .body)
    // D-66 Sidebar Grey: headline secondary headers and a title-size title,
    // with D-51's medium unread and waiting rows, read rows at 86% and a
    // 15 pt Catch Up count.
    #expect(DrawerTunables.sectionFont.defaultValue == .headline)
    #expect(DrawerTunables.sectionTone.defaultValue == .secondary)
    #expect(DrawerTunables.unreadWeight.defaultValue == .medium)
    #expect(DrawerTunables.readOpacity.defaultValue == 0.86)
    #expect(DrawerTunables.countFont.defaultValue == .subheadline)
    #expect(DrawerTunables.titleFont.defaultValue == .title)
    #expect(DrawerTextStyle.headline.heading == .headline)
    #expect(DrawerTextStyle.title2.font == .title2)
    #expect(DrawerTextStyle.body.font == .body)

    // Off, the metrics are those values, the one leading edge among them.
    // (A simulator where the panel was summoned keeps tuning on.)
    guard !TuningStore.shared.isEnabled else { return }
    #expect(DrawerMetrics.rowEdge == 10)
    #expect(DrawerMetrics.textInset == 10)
    #expect(DrawerMetrics.trailingInset == 12)
    #expect(DrawerMetrics.leadingEdge == 20)
    #expect(DrawerMetrics.rowCornerRadius == 10)
    #expect(DrawerMetrics.rowHeight == 44)
  }

  @Test func drawerRowsReadSelectedThenActiveThenReadThenMuted() {
    #expect(DrawerRowEmphasis(selected: true, muted: false, indicator: .unread) == .selected)
    #expect(DrawerRowEmphasis(selected: false, muted: true, indicator: .attention) == .muted)
    #expect(DrawerRowEmphasis(selected: false, muted: false, indicator: .unread) == .active)
    #expect(DrawerRowEmphasis(selected: false, muted: false, indicator: .attention) == .active)
    #expect(DrawerRowEmphasis(selected: false, muted: false, indicator: .running) == .active)
    #expect(DrawerRowEmphasis(selected: false, muted: false, indicator: .none) == .read)
    guard !TuningStore.shared.isEnabled else { return }
    #expect(DrawerRowEmphasis.selected.weight == .semibold)
    #expect(DrawerRowEmphasis.active.weight == .medium)
    #expect(DrawerRowEmphasis.read.weight == .regular)
    #expect(DrawerRowEmphasis.read.opacity(increasedContrast: false) == 0.86)
    // Increase Contrast keeps read rows at full strength.
    #expect(DrawerRowEmphasis.read.opacity(increasedContrast: true) == 1)
    #expect(DrawerRowEmphasis.active.opacity(increasedContrast: false) == 1)
  }

  @Test func topAndBottomEdgeTunablesAreIndependentUnderTheDrawerGroup() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    DrawerTunables.registerEdges(in: store)
    let keys = store.descriptors.map(\.key)
    #expect(keys.contains("drawer.edge.fade"))
    #expect(keys.contains("drawer.edge.blurRadius"))
    #expect(keys.contains("drawer.edge.washStop"))
    #expect(keys.contains("drawer.edge.bottom.mode"))
    #expect(keys.contains("drawer.edge.bottom.fade"))
    #expect(keys.contains("drawer.edge.bottom.blurRadius"))
    #expect(keys.contains("drawer.edge.bottom.blurCurve"))
    #expect(keys.contains("drawer.edge.bottom.washOpacity"))
    #expect(keys.contains("drawer.edge.bottom.washStop"))
    #expect(keys.contains("drawer.edge.bottomGap"))
    #expect(keys.contains("drawer.edge.controlsReach"))
    #expect(keys.contains("drawer.edge.bottomEdge"))
    #expect(store.descriptors.allSatisfy { $0.group == "drawer" })
    #expect(TuningContext.drawer.groups.contains("drawer"))

    // Tuning the bottom edge leaves the top edge at Kit's baked values.
    store.set("drawer.edge.bottom.fade", to: .number(32))
    store.set("drawer.edge.bottom.blurRadius", to: .number(9))
    store.set("drawer.edge.bottom.washOpacity", to: .number(0.85))
    store.set("drawer.edge.bottom.washStop", to: .number(0.72))
    #expect(DrawerTunables.fade.read(store) == 19)
    #expect(DrawerTunables.blurRadius.read(store) == 2.5)
    #expect(DrawerTunables.washStop.read(store) == 0.84)
    #expect(DrawerTunables.bottomFade.read(store) == 32)
    #expect(DrawerTunables.bottomBlurRadius.read(store) == 9)
    #expect(DrawerTunables.bottomWashOpacity.read(store) == 0.85)
    #expect(DrawerTunables.bottomWashStop.read(store) == 0.72)

    // Rolling, copying values, and undoing on the drawer group covers the bottom edge tunables too.
    let beforeBottom = store.overrides
    store.randomize(group: "drawer")
    #expect(store.canUndoRoll(group: "drawer"))
    let values = store.valuesSnippet(group: "drawer", appBuild: "0.2.0 (333) · test")
    #expect(values.hasPrefix("# Tuning · Drawer (0.2.0 (333) · test)"))
    #expect(values.contains("drawer.edge.bottom."))
    store.undoRoll(group: "drawer")
    #expect(!store.canUndoRoll(group: "drawer"))
    #expect(store.overrides == beforeBottom)
  }

  @Test func topAndBottomBackdropsCoverToTheScreenEdgesWithoutHardSteps() {
    func alpha(_ color: Color) -> Double { Double(UIColor(color).cgColor.alpha) }

    for curve in [DrawerEdgeCurve.smoothstep, .linear] {
      let topStops = DrawerHeaderBackdrop.stops(
        background: .black, safeStop: 62.0 / 141.0,
        washStop: 122.0 * DrawerTunables.washStop.defaultValue / 141.0,
        washOpacity: DrawerTunables.washOpacity.defaultValue,
        curve: curve
      )
      #expect(topStops.first?.location == 0)
      #expect(topStops.last?.location == 1)
      #expect(topStops.map(\.location) == topStops.map(\.location).sorted())
      let topAlphas = topStops.map { alpha($0.color) }
      #expect(abs((topAlphas.first ?? 0) - 1) < 1e-6, "Solid through the status bar")
      #expect(abs(topAlphas.last ?? 1) < 1e-6, "Fades completely to 0 at the bottom of the top band")
      for index in 1..<topAlphas.count {
        let step = topAlphas[index - 1] - topAlphas[index]
        #expect(step >= -1e-6, "Monotonically non-increasing")
        #expect(step <= 0.35, "Bounded step across top stops (step=\(step))")
      }

      for reach in [DrawerTunables.controlsReach.defaultValue, 0.35] {
        let bar = 96 - 50 * reach
        let height = bar + DrawerTunables.bottomFade.defaultValue
        let safeStop = min(34.0 / height, 0.5)
        let washStop = min(max(bar * DrawerTunables.bottomWashStop.defaultValue / height, safeStop), 1)
        let bottomStops = DrawerFooterBackdrop.stops(
          background: .black, safeStop: safeStop, washStop: washStop,
          washOpacity: DrawerTunables.bottomWashOpacity.defaultValue, curve: curve
        )
        #expect(bottomStops.first?.location == 0)
        #expect(bottomStops.last?.location == 1)
        #expect(bottomStops.map(\.location) == bottomStops.map(\.location).sorted())
        let bottomAlphas = bottomStops.map { alpha($0.color) }
        #expect(abs(bottomAlphas.first ?? 1) < 1e-6, "Starts at 0 where the bottom edge begins")
        #expect(abs((bottomAlphas.last ?? 0) - 1) < 1e-6, "Reaches solid 1.0 through the bottom safe area")
        for index in 1..<bottomAlphas.count {
          let step = bottomAlphas[index] - bottomAlphas[index - 1]
          #expect(step >= -1e-6, "Monotonically non-decreasing")
          #expect(step <= 0.16, "No hard step between stops (step=\(step))")
        }
      }

      let topBlur = DrawerEdgeBlur.strengths(fadeStart: 122.0 / 141.0, curve: curve, edge: .top)
      #expect(topBlur.count == 33)
      #expect(topBlur.first == 1)
      #expect(abs(topBlur.last ?? 1) < 1e-6)
      for index in 1..<topBlur.count {
        #expect(topBlur[index - 1] >= topBlur[index] - 1e-6)
      }

      let bottomBlur = DrawerEdgeBlur.strengths(fadeStart: 0.65, curve: curve, edge: .bottom)
      #expect(bottomBlur.count == 33)
      #expect(abs(bottomBlur.first ?? 1) < 1e-6)
      #expect(bottomBlur.last == 1)
      for index in 1..<bottomBlur.count {
        #expect(bottomBlur[index] >= bottomBlur[index - 1] - 1e-6)
      }
    }
  }

  @Test func presetsAreNumberedFromTodayAndValidForTheirKnobs() {
    let spacing = DrawerTunables.spacing
    #expect(spacing.group == "drawer")
    #expect(spacing.presets.map(\.name) == ["Today", "Compact", "Comfortable", "Airy"])
    #expect(spacing.presets[0].values.isEmpty)
    for preset in spacing.presets {
      for value in preset.values {
        #expect(value.descriptor.accepting(value.value) == value.value, "\(preset.name) \(value.key)")
        #expect(!value.descriptor.isDefault(value.value), "\(preset.name) \(value.key) is already the default")
      }
    }
    // Every spacing knob is in some preset, so every one is listed and
    // Today puts every one back.
    let knobs = ["drawer.row.height", "drawer.row.gap", "drawer.row.edge", "drawer.row.textInset", "drawer.row.trailingInset",
                 "drawer.row.cornerRadius", "drawer.row.font", "drawer.section.above", "drawer.section.height",
                 "drawer.section.below", "drawer.section.font", "drawer.shortcuts.top", "drawer.shortcuts.gap",
                 "drawer.shortcuts.below", "drawer.header.bottom", "drawer.header.searchGap",
                 "drawer.header.font", "drawer.footer.height", "drawer.footer.padding",
                 "drawer.edge.topGap", "drawer.edge.bottomGap", "drawer.edge.fade"]
    #expect(Set(spacing.keys) == Set(knobs))
  }

  /// Sidebar Style's 1 is what shipped (D-66's Sidebar Grey): every knob
  /// it owns defaults to the shipped value, so nothing changes unless tuned.
  @Test func sidebarStylesStartFromTheShippedList() {
    let styles = DrawerTunables.listStyles
    #expect(styles.group == "drawer")
    #expect(styles.presets.map(\.name) == ["Today", "Quiet Hierarchy", "Compact", "Airy", "Editorial", "Mail", "Sidebar"])
    let defaults = Dictionary(uniqueKeysWithValues: styles.descriptors.map { ($0.key, $0.defaultValue) })
    let shipped: [String: TuneValue] = [
      "drawer.row.height": .number(44), "drawer.row.gap": .number(0), "drawer.row.edge": .number(10),
      "drawer.row.textInset": .number(10), "drawer.row.cornerRadius": .number(10), "drawer.row.font": .choice("body"),
      "drawer.row.unreadWeight": .choice("medium"), "drawer.row.readOpacity": .number(0.86),
      "drawer.section.font": .choice("headline"), "drawer.section.tone": .choice("secondary"),
      "drawer.section.above": .number(18), "drawer.section.height": .number(34), "drawer.section.below": .number(4),
      "drawer.shortcuts.countFont": .choice("subheadline"), "drawer.header.font": .choice("title"),
      "drawer.list.headerWeight": .choice("semibold"), "drawer.list.headerCase": .choice("titleCase"),
      "drawer.list.headerTracking": .number(0), "drawer.list.sectionBreak": .choice("header"),
      "drawer.list.unreadTone": .choice("primary"), "drawer.list.readWeight": .choice("regular"),
      "drawer.list.selection": .choice("fill"), "drawer.list.selectionOpacity": .number(0.14),
      "drawer.list.searchSize": .number(44),
    ]
    for (key, value) in shipped { #expect(defaults[key] == value, "\(key)") }
    // Every new knob is in the card, so the Mac page shows it there.
    #expect(styles.keys.filter { $0.hasPrefix("drawer.list.") }.count == 10)

    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(styles)
    for index in styles.presets.indices {
      store.applyPreset(styles.key, at: index)
      #expect(styles.matching(store.overrides) == index, "\(styles.presets[index].name)")
    }
    store.applyPreset(styles.key, at: 0)
    #expect(store.overrides.isEmpty)
    #expect(DrawerTunables.selection.read(store) == .fill)

    // 2 is D-51's Quiet Hierarchy, the list that shipped before D-66.
    store.applyPreset(styles.key, at: 1)
    let quiet: [String: TuneValue] = [
      "drawer.row.edge": .number(12), "drawer.row.textInset": .number(8), "drawer.row.cornerRadius": .number(12),
      "drawer.section.font": .choice("subheadline"), "drawer.section.above": .number(8), "drawer.section.height": .number(36),
      "drawer.header.font": .choice("title2"),
    ]
    #expect(store.overrides == quiet)
    #expect(DrawerTunables.rowEdge.read(store) + DrawerTunables.textInset.read(store) == 20)
  }

  @Test func applyingAPresetSetsItsKnobsAndTodayPutsThemBack() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    store.register(DrawerTunables.spacing)
    // Registering the presets lists their knobs.
    #expect(store.presets.map(\.key) == ["drawer.spacing"])
    #expect(Set(store.descriptors.map(\.key)) == Set(DrawerTunables.spacing.keys))
    #expect(DrawerTunables.spacing.matching(store.overrides) == 0)

    // A knob no preset names is left alone throughout.
    store.set("drawer.edge.blurRadius", to: .number(20))
    store.applyPreset("drawer.spacing", at: 3)
    #expect(DrawerTunables.rowHeight.read(store) == 52)
    #expect(DrawerTunables.rowEdge.read(store) == 16)
    #expect(DrawerTunables.titleFont.read(store) == .title)
    #expect(DrawerTunables.topGap.read(store) == 10)
    #expect(DrawerTunables.spacing.matching(store.overrides) == 3)

    // Another preset leaves nothing of Airy behind: what it doesn't name is
    // back at its default.
    store.applyPreset("drawer.spacing", at: 2)
    #expect(DrawerTunables.rowHeight.read(store) == 48)
    #expect(DrawerTunables.rowEdge.read(store) == 12)
    #expect(DrawerTunables.titleFont.read(store) == .title2)
    #expect(DrawerTunables.spacing.matching(store.overrides) == 2)

    // A tweak on top matches none.
    store.set("drawer.row.height", to: .number(47))
    #expect(DrawerTunables.spacing.matching(store.overrides) == nil)

    store.applyPreset("drawer.spacing", at: 0)
    #expect(store.overrides == ["drawer.edge.blurRadius": .number(20)])
    #expect(DrawerTunables.spacing.matching(store.overrides) == 0)
  }

  @Test func presetsListOnlyWhileTuningIsOn() {
    let store = TuningStore(defaults: nil)
    store.register(DrawerTunables.spacing)
    #expect(store.presets.isEmpty)
    #expect(store.descriptors.isEmpty)
  }

  @Test func cardFeelsStayInRangeAndNativeRestoresOnlyTheirOwnControls() {
    let cards = DrawerTunables.layoutCardPresets + DrawerTunables.edgeCardPresets
      + TranscriptTunables.cardPresets + ComposerTunables.cardPresets
      + HeaderBlurTunables.cardPresets + CatchUpTunables.cardPresets
    var claimed: Set<String> = []
    for card in cards {
      // The drawer's whole sidebar styles start from Today, like its Spacing.
      #expect(card.presets.first?.name == (card.key == "drawer.list.presets" ? "Today" : "Native"), "\(card.key)")
      #expect(card.presets.first?.values.isEmpty == true)
      #expect((3...(card.key == "drawer.list.presets" ? 7 : 5)).contains(card.presets.count))
      #expect(claimed.isDisjoint(with: card.keys), "Each key belongs to one card: \(card.key)")
      claimed.formUnion(card.keys)
      let store = TuningStore(defaults: nil)
      store.setEnabled(true)
      store.register(card)
      store.set("unrelated.test", to: .number(123))
      for (index, preset) in card.presets.enumerated() {
        for entry in preset.values {
          #expect(entry.descriptor.accepting(entry.value) == entry.value, "\(card.key) \(preset.name) \(entry.key)")
        }
        store.applyPreset(card.key, at: index)
        #expect(card.matching(store.overrides) == index, "\(card.key) \(preset.name)")
      }
      store.applyPreset(card.key, at: 0)
      #expect(store.overrides == ["unrelated.test": .number(123)])
    }
  }

  @Test func thePanelAppliesAPreset() async {
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    tuning.register(DrawerTunables.spacing)
    let store = TestStore(initialState: TuningFeature.State()) { TuningFeature() } withDependencies: {
      $0.tuning = tuning
    }
    await store.send(.presetSelected(key: "drawer.spacing", index: 1))
    #expect(DrawerTunables.rowHeight.read(tuning) == 38)
    #expect(DrawerTunables.rowFont.read(tuning) == .callout)
    await store.send(.presetSelected(key: "drawer.spacing", index: 0))
    #expect(tuning.overrides.isEmpty)
    // An unknown set or index changes nothing.
    await store.send(.presetSelected(key: "drawer.nothing", index: 1))
    await store.send(.presetSelected(key: "drawer.spacing", index: 9))
    #expect(tuning.overrides.isEmpty)
  }
}
