import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// A drawer title that overruns its row fades at its own end and keeps its
/// own start in view, in either layout direction (OC-527); while the time
/// reveal slides a row under the card, the whole row fades at the card's
/// edge, growing in without a step (R-174).
@MainActor
struct DrawerTitleFadeTests {
  private let english = "Streaming Markdown Profiling with Instruments and signposts"
  private let hebrew = "שלום עולם זוהי כותרת ארוכה מאוד של שיחה שלא נכנסת בשורה"

  @Test func writingDirectionFollowsTheFirstStrongCharacter() {
    #expect(DrawerListTitleView.writingDirection(of: english) == .leftToRight)
    #expect(DrawerListTitleView.writingDirection(of: hebrew) == .rightToLeft)
    #expect(DrawerListTitleView.writingDirection(of: "42 — \(hebrew)") == .rightToLeft)
    #expect(DrawerListTitleView.writingDirection(of: "مرحبا") == .rightToLeft)
    #expect(DrawerListTitleView.writingDirection(of: "123 …") == nil)
  }

  @Test(arguments: [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft])
  func englishShowsItsStartAndFadesOnTheRight(layout: UISemanticContentAttribute) {
    let title = laidOut(english, layout: layout)
    #expect(title.label.frame.minX == 0, "The title's first words are on the left (\(layout.rawValue))")
    #expect(title.clearEnd == .right, "It fades out at the right edge (\(layout.rawValue))")
  }

  @Test(arguments: [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft])
  func hebrewShowsItsStartAndFadesOnTheLeft(layout: UISemanticContentAttribute) {
    let title = laidOut(hebrew, layout: layout)
    #expect(abs(title.label.frame.maxX - 200) < 0.5, "The title's first words are on the right (\(layout.rawValue))")
    #expect(title.clearEnd == .left, "It fades out at the left edge (\(layout.rawValue))")
  }

  @Test func aShortTitleIsUnfaded() {
    let title = laidOut("Short title", layout: .forceLeftToRight)
    #expect(title.label.frame.minX == 0)
    #expect(title.clearEnd == nil)
  }

  /// While the time reveal slides a row under the card, the whole row fades
  /// out over the last `titleFade` points before the row's resting trailing
  /// edge (the card's edge), wherever the slide has carried it. A row at
  /// rest, or barely moved, is untouched.
  @Test(arguments: [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft])
  func theRevealFadesTheWholeRowAtTheCardEdge(layout: UISemanticContentAttribute) throws {
    let cell = makeDrawerTestCell(layout: layout)
    let edge = cell.contentView.bounds.width - DrawerListStyle().rowEdge
    let fade = DrawerListStyle().row.titleFade
    #expect(maskAlpha(cell, at: edge - 1) == 1, "At rest the row runs to its edge (\(layout.rawValue))")
    cell.applyReveal(offset: 1, progress: 0)
    #expect(maskAlpha(cell, at: edge - 3) > 0.9, "The first point of slide changes little (\(layout.rawValue))")
    cell.applyReveal(offset: 150, progress: 1)
    #expect(maskAlpha(cell, at: edge - fade - 10) == 1, "Short of the card it's opaque (\(layout.rawValue))")
    #expect(maskAlpha(cell, at: edge - 0.5) < 0.05, "At the card's edge it's faded out (\(layout.rawValue))")
    let middle = maskAlpha(cell, at: edge - fade / 2)
    #expect(middle > 0.3 && middle < 0.7, "It fades over the last \(fade) pt (\(layout.rawValue))")
    #expect(maskAlpha(cell, at: -40) == 1, "The revealed time in the gutter isn't masked off")
    cell.applyReveal(offset: 0, progress: 0)
    #expect(cell.contentView.layer.mask == nil, "Back at rest the mask is gone")
  }

  /// No point of slide steps any part of the row's alpha: the fade moves onto
  /// the edge over `revealFadeRamp` points, a little at a time.
  @Test func theFadeGrowsInWithoutAStep() {
    let cell = makeDrawerTestCell(layout: .forceLeftToRight)
    let edge = cell.contentView.bounds.width - DrawerListStyle().rowEdge
    var previous: [Double]?
    for offset in stride(from: CGFloat(0), through: 48, by: 2) {
      cell.applyReveal(offset: offset, progress: min(offset / 60, 1))
      let samples = stride(from: edge - 24, to: edge, by: 2).map { maskAlpha(cell, at: $0) }
      if let previous {
        let step = zip(previous, samples).map { abs($0 - $1) }.max() ?? 0
        #expect(step < 0.1, "2 pt more slide changed alpha by \(step) at \(offset) pt")
      }
      previous = samples
    }
  }

  /// A row laid out again mid-reveal (a reused cell, a height change) keeps
  /// its fade at the card's edge.
  @Test func aRelayoutMidRevealKeepsTheFadeAtTheEdge() {
    let cell = makeDrawerTestCell(layout: .forceLeftToRight)
    let edge = cell.contentView.bounds.width - DrawerListStyle().rowEdge
    cell.applyReveal(offset: 150, progress: 1)
    cell.setNeedsLayout()
    cell.layoutIfNeeded()
    #expect(maskAlpha(cell, at: edge - 0.5) < 0.05, "Still faded out at the card's edge")
    #expect(maskAlpha(cell, at: edge - DrawerListStyle().row.titleFade - 10) == 1)
  }

  @Test func reduceMotionLeavesTheRowAlone() {
    let cell = makeDrawerTestCell(layout: .forceLeftToRight, reducedMotion: true)
    cell.applyReveal(offset: 150, progress: 1)
    #expect(cell.contentView.layer.mask == nil)
  }

  /// Leaving Catch Up finds the element VoiceOver should land on through
  /// plain views (whose element count is `NSNotFound`) and past a hosting
  /// view, and answers nil, not forever, when it isn't there. (SwiftUI's own
  /// elements exist only with accessibility on:
  /// `DrawerListLabTests.testLeavingCatchUpHandsVoiceOverToItsRow`.)
  @Test func catchUpFocusFindsItsElement() {
    let root = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
    var parent = root
    for _ in 0..<12 {
      let child = UIView(frame: parent.bounds)
      parent.addSubview(child)
      parent = child
    }
    let host = UIHostingController(rootView: Button("Catch Up") {})
    host.view.frame = parent.bounds
    parent.addSubview(host.view)
    let target = UIView(frame: parent.bounds)
    target.isAccessibilityElement = true
    target.accessibilityIdentifier = "drawer-catch-up"
    parent.addSubview(target)
    host.view.layoutIfNeeded()
    #expect(DrawerListController.accessibilityElement(identified: "drawer-catch-up", in: root) === target)
    #expect(DrawerListController.accessibilityElement(identified: "missing", in: root) == nil)
  }

  // MARK: Helpers

  private enum ClearEnd: Equatable { case left, right }

  /// A 200 × 24 pt title, laid out: its label and the end its mask fades to.
  private func laidOut(_ text: String, layout: UISemanticContentAttribute) -> (label: UILabel, clearEnd: ClearEnd?) {
    let view = DrawerListTitleView(frame: CGRect(x: 0, y: 0, width: 200, height: 24))
    view.semanticContentAttribute = layout
    view.configure(text: text, font: .systemFont(ofSize: 17, weight: .bold), color: .white, fade: 20, time: "", reducedMotion: false)
    view.layoutIfNeeded()
    let clip = view.subviews[0].subviews[0]
    let label = clip.subviews.compactMap { $0 as? UILabel }[0]
    guard let mask = clip.layer.mask as? CAGradientLayer, let colors = mask.colors as? [CGColor] else { return (label, nil) }
    return (label, (colors.first?.alpha ?? 1) == 0 ? .left : .right)
  }

  /// The card-edge mask's alpha at `x` in the cell's content: 1 without a
  /// mask, else its solid part, its linear ramp to clear, or clear.
  private func maskAlpha(_ cell: DrawerListSessionCell, at x: CGFloat) -> Double {
    guard let mask = cell.contentView.layer.mask, let slider = mask.sublayers?.first else { return 1 }
    let local = x - mask.frame.minX - (slider.position.x - slider.bounds.width / 2) - slider.transform.m41
    guard let parts = slider.sublayers, parts.count >= 2 else { return 1 }
    let solid = parts[0].frame, ramp = parts[1].frame
    if local < solid.minX { return 0 }
    if local <= solid.maxX { return 1 }
    if local < ramp.maxX { return Double(1 - (local - ramp.minX) / ramp.width) }
    return 0
  }
}

/// A laid-out drawer session cell on a 300 pt drawer, showing "Yesterday".
@MainActor
func makeDrawerTestCell(layout: UISemanticContentAttribute, reducedMotion: Bool = false) -> DrawerListSessionCell {
  let style = DrawerListStyle()
  let cell = DrawerListSessionCell(frame: CGRect(x: 0, y: 0, width: 300, height: style.rowHeight + style.row.rowGap))
  cell.semanticContentAttribute = layout
  cell.contentView.semanticContentAttribute = layout
  cell.configure(
    DrawerListRow(
      session: OpenCodeSession(id: "ses_reveal", title: "Reveal", projectID: "project", directory: "/work", updatedAt: .now),
      isPinnedSection: false, selected: false, indicator: .none, muted: false, unread: false, isLifted: false,
      time: "Yesterday", project: nil,
      server: OpenCodeServer(url: "https://fixture.invalid", username: "", password: ""),
      reducedMotion: reducedMotion, increasedContrast: false, style: style
    ),
    actions: DrawerListRowActions(
      select: {}, pressed: {}, menu: { UIMenu(children: []) }, beginDrag: { _, _ in }, lifted: { _ in },
      togglePin: {}, toggleRead: {}, toggleMute: {}, toggleHidden: {}, archive: {}, delete: {}, movePinUp: {}, movePinDown: {}
    ),
    pinDrag: nil,
    iconClient: ProjectIconClient()
  )
  cell.layoutIfNeeded()
  return cell
}
