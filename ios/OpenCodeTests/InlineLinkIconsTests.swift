import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

struct InlineLinkIconsTests {
  private let device = "https://vercel.com/oauth/device?user_code=SPTL-FFCD"

  private func markdown(_ source: String) throws -> AttributedString {
    try AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
  }

  private func shown(_ text: AttributedString) -> String {
    String(text.characters).replacingOccurrences(of: "\u{2060}", with: "")
  }

  private func slots(_ text: AttributedString) -> [(String, InlineLinkSlot)] {
    text.runs[InlineLinkSlotKey.self].compactMap { slot, range in
      slot.map { (String(text[range].characters), $0) }
    }
  }

  /// Concatenating parts keeps their order and looks like one text.
  @Test @MainActor func concatenatedTextMatchesTheSameStringInOnePiece() throws {
    func size(_ text: Text) throws -> CGSize {
      let renderer = ImageRenderer(content: text.font(.body).fixedSize())
      return try #require(renderer.uiImage).size
    }
    let words = ["The ", "quick ", "brown ", "fox ", "jumps"]
    for count in 1...words.count {
      let joined = try size(Text.concatenated(words.prefix(count).map { Text(verbatim: $0) }))
      let whole = try size(Text(verbatim: words.prefix(count).joined()))
      #expect(abs(joined.width - whole.width) < 1 && abs(joined.height - whole.height) < 1)
    }
  }

  /// A reply with many links decorates into thousands of text pieces. Joined
  /// one at a time they nested as deep as the list, and resolving that
  /// overflowed the 1 MB device main-thread stack while measuring the row
  /// (~70 links, TestFlight 735). 2,000 links would overflow even the
  /// simulator's 8 MB stack if the nesting came back.
  @Test @MainActor func aReplyWithThousandsOfLinksRendersWithoutDeepNesting() throws {
    let source = (0..<2_000).map { "[l\($0)](https://example.com/\($0))" }.joined(separator: " ")
    let decorated = try #require(InlineLinkText.decorate(try markdown(source), style: .icon, isGrowing: false))
    #expect(slots(decorated.text).count == 2_000)
    let metrics = InlineLinkIconMetrics(font: .preferredFont(forTextStyle: .body))
    let renderer = InlineLinkIconRenderer(
      image: { _ in InlineLinkIconImages.image(.clear, metrics: metrics, scale: 2, dark: false) },
      spacer: InlineLinkIconImages.image(.clear, metrics: metrics, scale: 2, dark: false)
    )
    let image = ImageRenderer(content: renderer.text(decorated.text).frame(width: 390).fixedSize(horizontal: false, vertical: true))
    #expect(try #require(image.uiImage).size.height > 100)
  }

  @Test func todayAndTextWithoutWebLinksAreUntouched() throws {
    let text = try markdown("Open \(device) now")
    #expect(InlineLinkText.decorate(text, style: .today, isGrowing: false) == nil)
    #expect(InlineLinkText.decorate(try markdown("No links, just `code`."), style: .address, isGrowing: false) == nil)
  }

  @Test func cleanAddressIsTheDefault() {
    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    InlineLinkTunables.register(in: store)
    #expect(InlineLinkStyle.resolved(store: store) == .address)
    // D-68: Kit picked option 4; options 1–3 stay as presets to compare.
    #expect(InlineLinkTunables.options.presets.map(\.name) == ["Today", "Icon Before Links", "Compact Chip", "Clean Address"])
    store.applyPreset("transcript.linkIcons", at: 0)
    #expect(InlineLinkStyle.resolved(store: store) == .today)
    store.applyPreset("transcript.linkIcons", at: 2)
    #expect(InlineLinkStyle.resolved(store: store) == .chip)
    store.applyPreset("transcript.linkIcons", at: 3)
    #expect(InlineLinkStyle.resolved(store: store) == .address)
  }

  @Test func iconBeforeLinksKeepsEveryCharacter() throws {
    let text = try markdown("Open \(device) and [the docs](https://vercel.com/docs/cli/login).")
    let decorated = try #require(InlineLinkText.decorate(text, style: .icon, isGrowing: false))
    #expect(String(decorated.text.characters) == String(text.characters))
    #expect(decorated.edits.isEmpty)
    let marks = slots(decorated.text)
    #expect(marks.map(\.0) == ["h", "t"], "On each link's first character")
    #expect(marks.map(\.1.domain) == ["vercel.com", "vercel.com"])
    #expect(decorated.hosts == ["vercel.com"])
    // Taps and Copy Link still use the link's own URL.
    #expect(decorated.text.runs[\.link].compactMap(\.0).map(\.absoluteString) == [device, "https://vercel.com/docs/cli/login"])
  }

  @Test func aChipFoldsABareURLToItsDomainAndAShortPath() throws {
    let text = try markdown("Open \(device) and check.")
    let decorated = try #require(InlineLinkText.decorate(text, style: .chip, isGrowing: false))
    #expect(shown(decorated.text) == "Open vercel.com/oauth/device… and check.")
    // One unbreakable run: word joiners between its characters.
    let chip = try #require(decorated.text.runs[\.link].first { $0.0 != nil })
    #expect(String(decorated.text[chip.1].characters).contains("vercel.com".map(String.init).joined(separator: "\u{2060}")))
    #expect(chip.0?.absoluteString == device)
    #expect(InlineLinkText.displayed(URL(string: "https://example.com/search?q=oauth&page=2")!, style: .chip)?.replacingOccurrences(of: "\u{2060}", with: "") == "example.com/search…")
    #expect(InlineLinkText.displayed(URL(string: "https://www.example.com/a/b/c/d")!, style: .chip)?.replacingOccurrences(of: "\u{2060}", with: "") == "example.com/a/b…")
  }

  @Test func linksWithTheirOwnTextKeepIt() throws {
    let text = try markdown("[Vercel CLI docs](https://vercel.com/docs/cli/login)")
    for style in [InlineLinkStyle.icon, .chip, .address] {
      let decorated = try #require(InlineLinkText.decorate(text, style: style, isGrowing: false))
      #expect(shown(decorated.text) == "Vercel CLI docs")
    }
  }

  @Test func aCleanAddressDropsOnlyHTTPS() throws {
    let text = try markdown("Open \(device) or http://example.com/plain")
    let decorated = try #require(InlineLinkText.decorate(text, style: .address, isGrowing: false))
    #expect(shown(decorated.text) == "Open vercel.com/oauth/device?user_code=SPTL-FFCD or http://example.com/plain")
    #expect(InlineLinkText.displayed(URL(string: "https://www.example.com/")!, style: .address) == "example.com")
  }

  @Test func streamedArrivalsMapPastAFoldedURL() throws {
    let text = try markdown("Open \(device) and check.")
    let decorated = try #require(InlineLinkText.decorate(text, style: .address, isGrowing: false))
    let start = "Open ".count
    let after = start + device.count
    #expect(decorated.offset(0) == 0)
    #expect(decorated.offset(start) == start)
    #expect(decorated.offset(after) == after - "https://".count)
    #expect(decorated.offset(after + 4) == after - "https://".count + 4)
    #expect(decorated.offset(start + 3) == start + 3, "Inside the URL it stays inside")
  }

  @Test func aURLStillArrivingKeepsItsTextAndAsksForNothing() throws {
    let text = try markdown("Open https://vercel.c")
    let decorated = try #require(InlineLinkText.decorate(text, style: .chip, isGrowing: true))
    #expect(shown(decorated.text) == "Open https://vercel.c")
    #expect(slots(decorated.text).first?.1.isOpen == true)
    #expect(decorated.fetchable.isEmpty)
    let settled = try #require(InlineLinkText.decorate(text, style: .chip, isGrowing: false))
    #expect(settled.fetchable.count == 1)
  }

  @Test func privateLinksGetANeutralSlotAndNoDomain() throws {
    let text = try markdown("See http://devbox.tail1234.ts.net:3000/preview and https://example.com/?token=abc")
    let decorated = try #require(InlineLinkText.decorate(text, style: .icon, isGrowing: false))
    #expect(slots(decorated.text).map(\.1.domain) == [nil, nil])
    #expect(decorated.fetchable.isEmpty)
  }

  @Test @MainActor func holdingTheIconFindsItsLink() throws {
    let text = try markdown("\(device) is the link to open on any device you have nearby today.")
    let decorated = try #require(InlineLinkText.decorate(text, style: .address, isGrowing: false))
    let layout = LinkHitLayout()
    let traits = UITraitCollection(preferredContentSizeCategory: .large)
    layout.update(text: decorated.text, textStyle: .body, lineSpacing: 4, width: 430, traits: traits)
    let metrics = InlineLinkIconMetrics(font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits))
    let hit = try #require(layout.link(at: CGPoint(x: metrics.side / 2, y: 10)))
    #expect(hit.url.absoluteString == device)
    #expect(hit.rects.count == 1, "Icon and address are one link on one line")
  }

  @Test @MainActor func headingWithLinkCoversBothIconAndLinkTextInHitLayout() throws {
    let url = URL(string: "https://linear.app/opencode/issue/DGN-115")!
    let traits = UITraitCollection(preferredContentSizeCategory: .large)
    let style = MarkdownStyle(dynamicTypeSize: .large)
    let store = LinkPreviewStore(client: LinkPreviewFixtures.immediateClient)

    func findLinkMenuView(in view: UIView) -> LinkMenuView? {
      if let linkView = view as? LinkMenuView { return linkView }
      for subview in view.subviews {
        if let found = findLinkMenuView(in: subview) { return found }
      }
      return nil
    }

    for level in 1...3 {
      let hashes = String(repeating: "#", count: level)
      let block = try #require(
        OpenCodeMarkdownBlock.blocks(
          from: "\(hashes) [DGN-115](\(url.absoluteString)): Reply row growth",
          inlineCache: nil
        ).first
      )
      guard case let .heading(parsedLevel, attributed) = block.kind else {
        Issue.record("Expected heading block at level \(level)")
        continue
      }
      #expect(parsedLevel == level)
      let headingFont = style.headingUIFont(level)
      let styled = style.styled(attributed, inHeading: level)
      let decorated = try #require(InlineLinkText.decorate(styled, style: .address, isGrowing: false))
      let metrics = InlineLinkIconMetrics(font: headingFont)

      let layout = LinkHitLayout()
      layout.update(text: decorated.text, font: headingFont, lineSpacing: 0, width: 360, traits: traits)
      let laidOut = try #require(layout.laidOutLinks.first)
      let rect = try #require(laidOut.rects.first)
      let iconPoint = CGPoint(x: metrics.side / 2, y: rect.midY)
      let textPoint = CGPoint(x: metrics.width + 24, y: rect.midY)
      #expect(layout.link(at: iconPoint)?.url == url, "H\(level) hit layout covers the inline icon")
      #expect(layout.link(at: textPoint)?.url == url, "H\(level) hit layout covers the link text")

      var tuning = TranscriptLayoutTuning()
      tuning.linkStyle = .address
      var openedURL: URL?
      let root = MarkdownBlockView(
        block: block,
        server: OpenCodeServer(url: "http://localhost:9", username: "", password: ""),
        directory: nil
      )
      .environment(\.transcriptLayoutTuning, tuning)
      .environment(\.linkPreviewStore, store)
      .environment(\.linkMenu, LinkMenuHandler { _, _ in })
      .environment(\.openURL, OpenURLAction { target in
        openedURL = target
        return .handled
      })
      let host = UIHostingController(rootView: root)
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 120))
      window.rootViewController = host
      window.makeKeyAndVisible()
      host.view.layoutIfNeeded()

      let menuView = try #require(findLinkMenuView(in: host.view), "H\(level) heading installs LinkMenuView with headingUIFont")
      #expect(menuView.font == headingFont)
      #expect(menuView.hitTest(iconPoint, with: nil) === menuView, "Tapping the H\(level) icon hits LinkMenuView")
      #expect(menuView.hitTest(textPoint, with: nil) === menuView, "Tapping the H\(level) link text hits LinkMenuView")
      menuView.open(url)
      #expect(openedURL == url)
    }
  }

  @Test @MainActor func linkLayoutMeasuresTunedBodySizeInlineCodeAndScaledLeading() throws {
    let blocks = OpenCodeMarkdownBlock.blocks(
      from: "Run `opencode serve --port 4096` on the host machine and then open [the dashboard](https://example.com/dashboard) to verify.",
      inlineCache: nil
    )
    guard case let .paragraph(paragraph)? = blocks.first?.kind else {
      Issue.record("Expected a paragraph")
      return
    }

    let store = TuningStore(defaults: nil)
    store.setEnabled(true)
    TranscriptTunables.register(in: store)

    let defaultStyle = MarkdownStyle(dynamicTypeSize: .large, store: store)
    let styledDefault = defaultStyle.styled(paragraph)
    let traits = UITraitCollection(preferredContentSizeCategory: .large)

    let defaultLayout = LinkHitLayout()
    defaultLayout.update(
      text: styledDefault,
      font: defaultStyle.bodyUIFont,
      lineSpacing: defaultStyle.lineSpacing,
      width: 240,
      traits: traits
    )
    let defaultLink = try #require(defaultLayout.laidOutLinks.first)
    let defaultRect = try #require(defaultLink.rects.last)

    // Tune body size to 20 pt and body leading to 7 pt; LinkHitLayout and
    // LinkMenuView must measure with those exact resolved metrics.
    store.set("transcript.typography.bodySize", to: .number(20))
    store.set("transcript.typography.bodyLeading", to: .number(7))
    let tunedStyle = MarkdownStyle(dynamicTypeSize: .large, store: store)
    #expect(tunedStyle.bodyUIFont.pointSize == 20)
    #expect(tunedStyle.lineSpacing == 7)

    let tunedLayout = LinkHitLayout()
    tunedLayout.update(
      text: tunedStyle.styled(paragraph),
      font: tunedStyle.bodyUIFont,
      lineSpacing: tunedStyle.lineSpacing,
      width: 240,
      traits: traits
    )
    let tunedLink = try #require(tunedLayout.laidOutLinks.first)
    let tunedRect = try #require(tunedLink.rects.last)
    #expect(tunedRect.minY > defaultRect.minY, "Larger tuned body font and leading push the wrapped link lower")
    #expect(tunedRect.width != defaultRect.width || tunedRect.minY != defaultRect.minY)
    #expect(defaultLayout.link(at: CGPoint(x: tunedRect.midX, y: tunedRect.midY)) == nil, "17 pt layout does not hit at the 20 pt wrapped position")

    let hitPoint = CGPoint(x: tunedRect.midX, y: tunedRect.midY)
    #expect(tunedLayout.link(at: hitPoint)?.url == URL(string: "https://example.com/dashboard")!)

    let menuView = LinkMenuView(frame: CGRect(x: 0, y: 0, width: 240, height: 300))
    menuView.text = tunedStyle.styled(paragraph)
    menuView.font = tunedStyle.bodyUIFont
    menuView.lineSpacing = tunedStyle.lineSpacing
    menuView.handler = LinkMenuHandler { _, _ in }
    #expect(menuView.hitTest(hitPoint, with: nil) === menuView)
  }

  @Test func iconsStayWithinTheAscentAndCentreOnCapHeight() {
    var previousSide: CGFloat = 0
    for size in [11.0, 12, 15, 17, 18, 20, 22, 28, 34, 53] {
      for weight in [UIFont.Weight.regular, .semibold, .bold] {
        let font = UIFont.systemFont(ofSize: size, weight: weight)
        let metrics = InlineLinkIconMetrics(font: font)
        #expect(metrics.side > font.capHeight && metrics.side <= font.ascender, "No line grows for its icon")
        #expect(metrics.baselineOffset == (font.capHeight - metrics.side) / 2)
        #expect(metrics.baselineOffset < 0)
        #expect(abs((metrics.baselineOffset + metrics.side / 2) - font.capHeight / 2) < 0.001, "Icon centre sits at the cap-height midpoint")
        #expect(metrics.baselineOffset + metrics.side <= font.ascender, "Icon top stays within font ascent")
        #expect(metrics.baselineOffset >= font.descender, "Icon bottom stays within font descent")
      }
      let regularMetrics = InlineLinkIconMetrics(font: .systemFont(ofSize: size))
      #expect(regularMetrics.side >= previousSide, "Icon size scales with font size")
      previousSide = regularMetrics.side
    }
    for dynamicType in [DynamicTypeSize.xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
      let style = MarkdownStyle(dynamicTypeSize: dynamicType)
      for font in [style.bodyUIFont, style.headingUIFont(1), style.headingUIFont(2), style.headingUIFont(3)] {
        let metrics = InlineLinkIconMetrics(font: font)
        #expect(metrics.baselineOffset == (font.capHeight - metrics.side) / 2)
        #expect(abs((metrics.baselineOffset + metrics.side / 2) - font.capHeight / 2) < 0.001)
        #expect(metrics.baselineOffset + metrics.side <= font.ascender)
        #expect(metrics.baselineOffset >= font.descender)
      }
    }
    #expect((14...16).contains(InlineLinkIconMetrics(font: .systemFont(ofSize: 17)).side))
  }

  @Test @MainActor func centredIconsKeepLineHeightAndAlignOpticallyAcrossStylesAndDynamicType() throws {
    let iconData = LinkPreviewFixtures.iconPNG(side: 64, letter: "L", color: .red)
    let siteIcon = try #require(SiteIcon(data: iconData))
    let issueMarkdown = try markdown("[DGN-115](https://linear.app/anomaly/issue/DGN-115): **Reply icons centre on caps**")
    let decorated = try #require(InlineLinkText.decorate(issueMarkdown, style: .address, isGrowing: false))

    func makeRenderer(metrics: InlineLinkIconMetrics, baselineOffset: CGFloat) -> InlineLinkIconRenderer {
      InlineLinkIconRenderer(
        image: { _ in InlineLinkIconImages.image(.site(domain: "linear.app", icon: siteIcon), metrics: metrics, scale: 3, dark: true) },
        spacer: InlineLinkIconImages.image(.clear, metrics: metrics, scale: 3, dark: true),
        baselineOffset: baselineOffset
      )
    }

    func verticalCentres(_ view: some View, iconWidth: CGFloat) throws -> (iconMidY: CGFloat, textMidY: CGFloat) {
      let renderer = ImageRenderer(content: view.fixedSize().background(.black).environment(\.colorScheme, .dark))
      renderer.scale = 3
      let cg = try #require(renderer.cgImage)
      let w = cg.width, h = cg.height
      let ctx = try #require(CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ))
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      let ptr = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
      let iconBoundaryX = Int((iconWidth * 3).rounded(.up))
      var rMinY = h, rMaxY = 0, wMinY = h, wMaxY = 0
      for y in 0..<h {
        for x in 0..<w {
          let i = (y * w + x) * 4
          let r = Int(ptr[i]), g = Int(ptr[i + 1]), b = Int(ptr[i + 2])
          if x <= iconBoundaryX, r > 180, g < 100, b < 100 {
            rMinY = min(rMinY, y); rMaxY = max(rMaxY, y)
          } else if x > iconBoundaryX, max(r, max(g, b)) > 120 {
            wMinY = min(wMinY, y); wMaxY = max(wMaxY, y)
          }
        }
      }
      #expect(rMinY < rMaxY && wMinY < wMaxY)
      return (CGFloat(rMinY + rMaxY) / 6.0, CGFloat(wMinY + wMaxY) / 6.0)
    }

    for dynamicType in [DynamicTypeSize.xSmall, .large, .accessibility5] {
      let style = MarkdownStyle(dynamicTypeSize: dynamicType)
      let bodyUIFont = style.bodyUIFont
      let bodyFont = Font(bodyUIFont)
      let metrics = InlineLinkIconMetrics(font: bodyUIFont)
      let centred = makeRenderer(metrics: metrics, baselineOffset: metrics.baselineOffset)
      let uncentred = makeRenderer(metrics: metrics, baselineOffset: 0)

      // 1. Body & bold text, single-line and wrapped multi-line: line height never grows.
      let styledBody = style.styled(decorated.text)
      for width in [CGFloat(1200), 220] {
        let centredHost = UIHostingController(
          rootView: centred.text(styledBody).font(bodyFont).lineSpacing(style.lineSpacing).environment(\.dynamicTypeSize, dynamicType)
        )
        let uncentredHost = UIHostingController(
          rootView: uncentred.text(styledBody).font(bodyFont).lineSpacing(style.lineSpacing).environment(\.dynamicTypeSize, dynamicType)
        )
        let centredSize = centredHost.sizeThatFits(in: CGSize(width: width, height: 1000))
        let uncentredSize = uncentredHost.sizeThatFits(in: CGSize(width: width, height: 1000))
        #expect(abs(centredSize.height - uncentredSize.height) < 0.01, "Line height unchanged at \(dynamicType) width \(width)")
      }

      // 2. Optical centre in body/bold text and bullet list item matches the cap-height midpoint.
      let shortIssue = try #require(InlineLinkText.decorate(try markdown("[DGN-115](https://linear.app/anomaly/issue/DGN-115)"), style: .address, isGrowing: false))
      let bodyCentres = try verticalCentres(
        centred.text(shortIssue.text).font(bodyFont).foregroundStyle(.white),
        iconWidth: metrics.width
      )
      let uncentredBodyCentres = try verticalCentres(
        uncentred.text(shortIssue.text).font(bodyFont).foregroundStyle(.white),
        iconWidth: metrics.width
      )
      #expect(abs(bodyCentres.iconMidY - bodyCentres.textMidY) <= 0.5, "Centred icon aligns with cap-height centre at \(dynamicType)")
      #expect(abs(bodyCentres.iconMidY - bodyCentres.textMidY) < abs(uncentredBodyCentres.iconMidY - uncentredBodyCentres.textMidY), "Closer than uncentred baseline icon at \(dynamicType)")

      // 3. List item with leading bullet keeps the same row height and aligns icon with text.
      let listView = HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text("•").font(bodyFont).foregroundStyle(.secondary).frame(minWidth: 20, alignment: .trailing)
        centred.text(shortIssue.text).font(bodyFont).foregroundStyle(.white)
      }
      let uncentredListView = HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text("•").font(bodyFont).foregroundStyle(.secondary).frame(minWidth: 20, alignment: .trailing)
        uncentred.text(shortIssue.text).font(bodyFont).foregroundStyle(.white)
      }
      let listHeight = UIHostingController(rootView: listView).sizeThatFits(in: CGSize(width: 1200, height: 500)).height
      let uncentredListHeight = UIHostingController(rootView: uncentredListView).sizeThatFits(in: CGSize(width: 1200, height: 500)).height
      #expect(abs(listHeight - uncentredListHeight) < 0.01)

      // 4. Headings (H1, H2, H3) scale the icon and keep the heading line height unchanged.
      for level in 1...3 {
        let hUIFont = style.headingUIFont(level)
        let hFont = Font(hUIFont)
        let hMetrics = InlineLinkIconMetrics(font: hUIFont)
        let hCentred = makeRenderer(metrics: hMetrics, baselineOffset: hMetrics.baselineOffset)
        let hUncentred = makeRenderer(metrics: hMetrics, baselineOffset: 0)
        let hCentredHeight = UIHostingController(rootView: hCentred.text(shortIssue.text).font(hFont)).sizeThatFits(in: CGSize(width: 1200, height: 500)).height
        let hUncentredHeight = UIHostingController(rootView: hUncentred.text(shortIssue.text).font(hFont)).sizeThatFits(in: CGSize(width: 1200, height: 500)).height
        #expect(abs(hCentredHeight - hUncentredHeight) < 0.01, "H\(level) height unchanged at \(dynamicType)")
        let hCentres = try verticalCentres(
          hCentred.text(shortIssue.text).font(hFont).foregroundStyle(.white),
          iconWidth: hMetrics.width
        )
        #expect(abs(hCentres.iconMidY - hCentres.textMidY) <= 0.5, "H\(level) icon centres on caps at \(dynamicType)")
      }
    }
  }
}
