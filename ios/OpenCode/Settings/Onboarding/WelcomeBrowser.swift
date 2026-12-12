import SwiftUI

/// The OpenCode website (`opencode.ai`) in dark mode, as the laptop's browser
/// shows it on `localhost:3000`: warm dark canvas, architectural grid rails,
/// the pixel wordmark, monospace hero, install command, and the platform CTA
/// that `grow` expands from a modest desktop chip (0) into a full-width
/// “Download for iPhone” button (1).
struct WelcomeSitePage: View {
  var grow: Double = 1
  var sheen: Double = 0

  nonisolated static let size = CGSize(width: 330, height: 206)
  private static let railInset: CGFloat = 18
  private static let columnWidth: CGFloat = 274

  private static let canvas = WelcomeInk.hex(0x131010)
  private static let card = WelcomeInk.hex(0x1A1616)
  private static let tabStrip = WelcomeInk.hex(0x211C1C)
  private static let grid = WelcomeInk.hex(0x2E2828)
  private static let border = WelcomeInk.hex(0x362F2F)
  private static let strong = WelcomeInk.hex(0xF2ECEC)
  private static let muted = WelcomeInk.hex(0x827A7A)

  var body: some View {
    ZStack(alignment: .top) {
      Self.canvas
      EllipticalGradient(
        colors: [WelcomeInk.hex(0x241D1D), Self.canvas.opacity(0)],
        center: UnitPoint(x: 0.5, y: 0.16), startRadiusFraction: 0, endRadiusFraction: 0.62
      )
      architectureRails
      VStack(spacing: 0) {
        navBar
        Rectangle().fill(Self.grid).frame(height: 0.75)
        hero
        Spacer(minLength: 0)
      }
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .overlay {
      RoundedRectangle(cornerRadius: 0)
        .strokeBorder(.white.opacity(0.08), lineWidth: 0.75)
    }
    .tracking(0)
  }

  /// `opencode.ai`'s vertical container lines framing the centered column.
  private var architectureRails: some View {
    HStack(spacing: 0) {
      Rectangle().fill(Self.grid).frame(width: 0.75)
      Spacer(minLength: 0)
      Rectangle().fill(Self.grid).frame(width: 0.75)
    }
    .padding(.horizontal, Self.railInset)
  }

  private var navBar: some View {
    HStack(spacing: 10) {
      WelcomeWordmark()
        .frame(width: 72, height: 13)
      Spacer(minLength: 0)
      HStack(spacing: 10) {
        Text("Docs")
        Text("Zen")
        Text("GitHub")
      }
      .font(.custom("BerkeleyMonoVariable-Regular", size: 8.5))
      .foregroundStyle(Self.muted)
    }
    .frame(width: Self.columnWidth, height: 30)
  }

  private var hero: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("The open source\nAI coding agent.")
        .font(.custom("BerkeleyMonoVariable-Regular", size: 13.5).weight(.bold))
        .tracking(-0.25)
        .lineSpacing(2)
        .foregroundStyle(Self.strong)
        .fixedSize(horizontal: false, vertical: true)
      Text("Claude, GPT & Gemini — terminal, desktop, or phone.")
        .font(.custom("BerkeleyMonoVariable-Regular", size: 7.5))
        .foregroundStyle(Self.muted)
        .lineLimit(1)
        .padding(.top, 4)
      installCard
        .padding(.top, 9)
      ctaButton
        .frame(height: 30, alignment: .leading)
        .padding(.top, 9)
    }
    .frame(width: Self.columnWidth, alignment: .leading)
    .padding(.top, 11)
  }

  private var installCard: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        VStack(spacing: 3) {
          Text("curl").foregroundStyle(Self.strong)
          Rectangle().fill(Self.strong).frame(width: 18, height: 1.25)
        }
        .padding(.top, 3)
        Text("bun").foregroundStyle(Self.muted)
        Text("brew").foregroundStyle(Self.muted)
        Spacer(minLength: 0)
      }
      .font(.custom("BerkeleyMonoVariable-Regular", size: 7.5))
      .padding(.horizontal, 9)
      .frame(height: 16)
      .background(Self.tabStrip)
      Rectangle().fill(Self.grid).frame(height: 0.75)
      HStack(spacing: 0) {
        Text("$ ")
          .foregroundStyle(WelcomeInk.hex(0x615959))
        Text("curl -fsSL ")
          .foregroundStyle(Self.muted)
        Text("opencode.ai/install")
          .foregroundStyle(Self.strong)
        Text(" | bash")
          .foregroundStyle(Self.muted)
        Spacer(minLength: 0)
        Image(systemName: "square.on.square")
          .font(.system(size: 7.5, weight: .medium))
          .foregroundStyle(Self.muted)
      }
      .font(.custom("BerkeleyMonoVariable-Regular", size: 8))
      .padding(.horizontal, 9)
      .frame(height: 23)
    }
    .frame(width: Self.columnWidth)
    .background(Self.card, in: .rect(cornerRadius: 4))
    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Self.border, lineWidth: 0.75))
  }

  private var ctaButton: some View {
    let g = CGFloat(grow)
    let clamped = min(max(g, 0), 1)
    let width = max(96, 118 + (Self.columnWidth - 118) * g)
    let height = max(18, 21 + 8 * min(g, 1.08))
    let radius = 4 + 2 * clamped
    let beforeOut = max(0, 1 - clamped * 2.6)
    let afterIn = ((clamped - 0.22) / 0.58).clamped01
    let glow = max(0, sin(.pi * Double(clamped))) * (1 - Double(clamped) * 0.35)
    return ZStack {
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .fill(Self.card)
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Self.border, lineWidth: 0.75))
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .fill(Self.strong)
        .opacity(Double(clamped))
        .shadow(color: WelcomeInk.hex(0xEEF5B2, 0.28 * glow), radius: 8, y: 0)
      HStack(spacing: 5) {
        Image(systemName: "desktopcomputer")
          .font(.system(size: 8, weight: .medium))
        Text("macOS & Linux")
          .font(.custom("BerkeleyMonoVariable-Regular", size: 8))
      }
      .foregroundStyle(Self.muted)
      .opacity(Double(beforeOut))
      HStack(spacing: 6) {
        Image(systemName: "iphone")
          .font(.system(size: 10.5, weight: .semibold))
        Text("Download for iPhone")
          .font(.system(size: 10.5, weight: .semibold))
        Spacer(minLength: 0)
        Text("couch-ready →")
          .font(.custom("BerkeleyMonoVariable-Regular", size: 7.5))
          .foregroundStyle(WelcomeInk.hex(0x3E3737))
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(Self.canvas.opacity(0.09), in: .rect(cornerRadius: 3))
      }
      .padding(.horizontal, 10)
      .foregroundStyle(Self.canvas)
      .opacity(afterIn)
      if sheen > 0.01 && sheen < 0.99 {
        GeometryReader { proxy in
          LinearGradient(
            colors: [.clear, .white.opacity(0.55 * (1 - sheen)), .clear],
            startPoint: .leading, endPoint: .trailing
          )
          .frame(width: proxy.size.width * 0.42)
          .offset(x: (CGFloat(sheen) * 1.45 - 0.45) * proxy.size.width)
        }
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
      }
    }
    .frame(width: width, height: height, alignment: .leading)
  }
}

private extension CGFloat {
  var clamped01: Double { Double(Swift.min(Swift.max(self, 0), 1)) }
}

/// The `opencode` ornate pixel wordmark (`39 × 7` unit grid from
/// `logo-ornate-dark.svg`): `open` in warm silver, `code` in ivory, with dark
/// inner blocks.
struct WelcomeWordmark: View {
  private static let openColor = WelcomeInk.hex(0xB7B1B1)
  private static let codeColor = WelcomeInk.hex(0xF1ECEC)
  private static let shadeColor = WelcomeInk.hex(0x4B4646)

  private static let shades: [(Int, Int, Int, Int)] = [
    (1, 3, 2, 2), (6, 3, 2, 2), (11, 4, 3, 1), (16, 3, 2, 3),
    (21, 3, 3, 2), (26, 3, 2, 2), (31, 3, 2, 2), (36, 4, 3, 1),
  ]
  private static let openCells: [(Int, Int, Int, Int)] = [
    // o
    (0, 1, 4, 1), (0, 5, 4, 1), (0, 2, 1, 3), (3, 2, 1, 3),
    // p
    (5, 1, 4, 1), (5, 2, 1, 5), (8, 2, 1, 3), (6, 5, 3, 1),
    // e
    (10, 1, 4, 1), (10, 2, 1, 4), (13, 2, 1, 2), (11, 3, 2, 1), (11, 5, 3, 1),
    // n
    (15, 1, 3, 1), (15, 2, 1, 4), (18, 2, 1, 4),
  ]
  private static let codeCells: [(Int, Int, Int, Int)] = [
    // c
    (20, 1, 4, 1), (20, 2, 1, 4), (21, 5, 3, 1),
    // o
    (25, 1, 4, 1), (25, 5, 4, 1), (25, 2, 1, 3), (28, 2, 1, 3),
    // d
    (33, 0, 1, 1), (30, 1, 4, 1), (30, 5, 4, 1), (30, 2, 1, 3), (33, 2, 1, 3),
    // e
    (35, 1, 4, 1), (35, 2, 1, 4), (38, 2, 1, 2), (36, 3, 2, 1), (36, 5, 3, 1),
  ]

  var body: some View {
    Canvas { context, size in
      let ux = size.width / 39, uy = size.height / 7
      func fill(_ cells: [(Int, Int, Int, Int)], _ color: Color) {
        var path = Path()
        for (x, y, w, h) in cells {
          path.addRect(CGRect(x: CGFloat(x) * ux, y: CGFloat(y) * uy, width: CGFloat(w) * ux + 0.15, height: CGFloat(h) * uy + 0.15))
        }
        context.fill(path, with: .color(color))
      }
      fill(Self.shades, Self.shadeColor)
      fill(Self.openCells, Self.openColor)
      fill(Self.codeCells, Self.codeColor)
    }
  }
}

/// The browser OpenCode drives on the laptop: a dark window over the app with
/// the `opencode.ai` dev page, the edit's reload bar, and the capture flash.
struct WelcomeBrowserWindow: View {
  let frame: WelcomeFrame

  static let toolbar: CGFloat = 26
  static var size: CGSize {
    CGSize(width: WelcomeSitePage.size.width, height: WelcomeSitePage.size.height + toolbar)
  }

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        HStack(spacing: 5.5) {
          Circle().fill(WelcomeInk.hex(0xFF5F57)).frame(width: 7.5, height: 7.5)
          Circle().fill(WelcomeInk.hex(0xFEBC2E)).frame(width: 7.5, height: 7.5)
          Circle().fill(WelcomeInk.hex(0x28C840)).frame(width: 7.5, height: 7.5)
          Image(systemName: "chevron.left")
            .padding(.leading, 8)
          Image(systemName: "chevron.right")
            .foregroundStyle(WelcomeInk.hex(0x555050))
          Spacer(minLength: 0)
        }
        .font(.system(size: 8.5, weight: .semibold))
        .foregroundStyle(WelcomeInk.hex(0x968E8E))
        .padding(.leading, 10)
        HStack(spacing: 5) {
          Circle()
            .fill(WelcomeInk.hex(0x28C840))
            .frame(width: 4.5, height: 4.5)
          Text("localhost:3000")
            .font(.custom("BerkeleyMonoVariable-Regular", size: 8.5))
            .foregroundStyle(WelcomeInk.hex(0xD2CACA))
        }
        .padding(.horizontal, 10)
        .frame(width: 148, height: 17)
        .background(WelcomeInk.hex(0x141111), in: .rect(cornerRadius: 4.5))
        .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(.white.opacity(0.07), lineWidth: 0.5))
      }
      .frame(height: Self.toolbar)
      .overlay(alignment: .bottom) {
        Rectangle().fill(WelcomeInk.hex(0x322B2B)).frame(height: 0.75)
      }
      .overlay(alignment: .bottomLeading) {
        // The edit's hot-reload bar, cooling once the page settles.
        LinearGradient(
          colors: [WelcomeInk.hex(0x3679FD), WelcomeInk.hex(0x9BC0FF)],
          startPoint: .leading, endPoint: .trailing
        )
        .frame(width: Self.size.width * frame.reload, height: 1.5)
        .opacity(frame.reloading)
      }
      WelcomeSitePage(grow: frame.buttonGrow, sheen: frame.buttonSheen)
        .overlay(Color.white.opacity(frame.flash * 0.72))
        .overlay(Color.black.opacity(frame.browserRecede * 0.38))
        .welcomeTarget(.browserPage)
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .background(WelcomeInk.hex(0x201C1C))
    .clipShape(.rect(cornerRadius: 8.5, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        .strokeBorder(.white.opacity(0.16 + 0.55 * frame.flash), lineWidth: 0.75)
    }
    .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
    .shadow(color: .black.opacity(0.62), radius: 22, y: 12)
  }
}

/// The browser's screenshot as the agent's tool sends it back: the edited
/// dark-mode OpenCode page, rendered once at 3× scale.
@MainActor
enum WelcomeScreenshot {
  static let image: UIImage = {
    let renderer = ImageRenderer(content: WelcomeSitePage(grow: 1))
    renderer.scale = 3
    return renderer.uiImage ?? UIImage()
  }()

  static let attachment: OpenCodeImageAttachment = {
    let data = image.pngData() ?? Data()
    return OpenCodeImageAttachment(
      id: "welcome-screenshot", data: data, name: "opencode.png", mime: "image/png",
      pixelWidth: Int(WelcomeSitePage.size.width * 3), pixelHeight: Int(WelcomeSitePage.size.height * 3)
    )
  }()
}
