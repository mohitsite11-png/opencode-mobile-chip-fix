import SwiftUI

/// The laptop's screen: the OpenCode desktop app in its dark theme, drawn
/// from its captures at a logical 720 × 450 (about 1.7× the app's own
/// scale, so it reads at the scene's size) and scaled into the lid. The
/// session works through the story, with the browser it drives in a window
/// over it; pairing cross-fades to Settings › Pairing with its code.
struct WelcomeDesktop: View {
  let frame: WelcomeFrame
  let wall: Double
  let pairing: Bool
  let reduced: Bool

  nonisolated static let size = CGSize(width: 720, height: 450)
  /// The panel below the title bar, inset 6 pt.
  static let panel = CGRect(x: 6, y: 38, width: 708, height: 406)
  /// The session's column, in panel coordinates, kept left of the phone that overlaps the lid.
  static let column = CGRect(x: 40, y: 50, width: 404, height: 258)
  /// The composer, in panel coordinates.
  static let composer = CGRect(x: 24, y: 316, width: 436, height: 78)
  /// The browser window, in screen coordinates: centred in the part of the
  /// screen the phone leaves in view, below the prompt's bubble.
  static let browser = CGRect(origin: CGPoint(x: 84, y: 110), size: WelcomeBrowserWindow.size)

  private let text = WelcomeInk.hex(0xEDEDED)
  private let dim = WelcomeInk.hex(0x8F8F8F)

  var body: some View {
    ZStack(alignment: .topLeading) {
      WelcomeInk.hex(0x080808)
      titleBar
      ZStack(alignment: .topLeading) {
        WelcomeInk.hex(0x161616)
        session
          .opacity(pairing ? 0 : 1) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
          .blur(radius: reduced || !pairing ? 0 : 3)
        settings
          .opacity(pairing ? 1 : 0) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
          .blur(radius: reduced || pairing ? 0 : 3)
      }
      .frame(width: Self.panel.width, height: Self.panel.height, alignment: .topLeading)
      .clipShape(.rect(cornerRadius: 9))
      .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.07), lineWidth: 0.5))
      .offset(x: Self.panel.minX, y: Self.panel.minY)
      if !pairing {
        browserWindow
      }
    }
    .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    .font(.system(size: 14))
    .tracking(-0.1)
    .foregroundStyle(text)
  }

  // MARK: Title bar

  private var titleBar: some View {
    ZStack(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: 1.5)
        .strokeBorder(.white, lineWidth: 1.6)
        .frame(width: 7, height: 10)
        .frame(width: 18, height: 18)
        .background(WelcomeInk.hex(0x3679FD), in: .rect(cornerRadius: 5))
        .offset(x: 12, y: 10)
      Image(systemName: "square.grid.2x2")
        .font(.system(size: 12))
        .foregroundStyle(WelcomeInk.hex(0x8E8E8E))
        .offset(x: 40, y: 11)
      tab.offset(x: 62, y: 5)
      Image(systemName: "plus")
        .font(.system(size: 12))
        .foregroundStyle(WelcomeInk.hex(0x8E8E8E))
        .offset(x: 254, y: 11)
    }
  }

  private var tab: some View {
    HStack(spacing: 7) {
      ZStack {
        Text("A")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(WelcomeInk.hex(0xE0E0E0))
          .frame(width: 15, height: 15)
          .background(WelcomeInk.hex(0x5A5A5A), in: .rect(cornerRadius: 4))
          .opacity(1 - working)
        WelcomeWorkingDots(wall: wall, dot: 2.6, gap: 1.4, color: WelcomeInk.hex(0xCFCFCF), reduced: reduced)
          .opacity(working)
      }
      .frame(width: 15, height: 15)
      WelcomeStack(labels: ["New session", WelcomeStory.title], weights: [1 - named, named], reduced: reduced)
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
      Image(systemName: "xmark")
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(WelcomeInk.hex(0x7A7A7A))
    }
    .padding(.leading, 7)
    .padding(.trailing, 8)
    .frame(width: 180, height: 28)
    .background(WelcomeInk.hex(0x212121), in: .rect(cornerRadius: 7))
  }

  private var working: Double { pairing ? 0 : frame.deskWorking }
  private var named: Double { pairing ? 1 : frame.deskNamed }

  // MARK: Session

  private var session: some View {
    ZStack(alignment: .topLeading) {
      sessionHeader
      column
        .opacity(frame.transcript)
        .blur(radius: reduced || frame.loopBlur < 0.05 ? 0 : frame.loopBlur)
        .frame(width: Self.column.width, height: Self.column.height)
        .mask {
          LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08)], startPoint: .top, endPoint: .bottom)
        }
        .offset(x: Self.column.minX, y: Self.column.minY)
      composer
        .offset(x: Self.composer.minX, y: Self.composer.minY)
    }
  }

  /// The session's header row: the screen glyph, its title and ···.
  private var sessionHeader: some View {
    HStack(spacing: 9) {
      Image(systemName: "desktopcomputer")
        .font(.system(size: 11))
        .foregroundStyle(WelcomeInk.hex(0x9A9A9A))
      WelcomeStack(labels: ["New session", WelcomeStory.title], weights: [1 - named, named], reduced: reduced)
        .font(.system(size: 13, weight: .medium))
      Text("···").foregroundStyle(WelcomeInk.hex(0x8A8A8A))
    }
    .font(.system(size: 13))
    .frame(height: 40)
    .offset(x: 14)
  }

  private var column: some View {
    WelcomeColumn {
      bubble(WelcomeStory.prompt, target: .deskPrompt)
        .welcomeShow(frame.deskPrompt, dy: 6, scale: 0.95, anchor: .trailing, reduced: reduced)
        .welcomeRow(frame.deskPrompt)
      toolRow(symbol: "magnifyingglass") {
        HStack(spacing: 6) {
          WelcomeStack(labels: ["Exploring", "Explored"], weights: [1 - frame.explored, frame.explored], reduced: reduced)
            .welcomeShimmer(1 - frame.explored, wall: wall, reduced: reduced)
          Text("1 read, 1 search").foregroundStyle(dim)
        }
      }
      .padding(.top, 10)
      .welcomeShow(frame.explore, dy: 4, reduced: reduced)
      .welcomeRow(frame.explore)
      toolRow(symbol: "globe") {
        HStack(spacing: 6) {
          Text("Browser")
          Text("localhost:3000").foregroundStyle(dim)
        }
      }
      .welcomeShow(frame.browse, dy: 4, reduced: reduced)
      .welcomeRow(frame.browse)
      toolRow(symbol: "pencil") {
        HStack(spacing: 6) {
          Text("Edit")
          Text("Hero.tsx").foregroundStyle(dim)
          HStack(spacing: 5) {
            Text("+6").foregroundStyle(WelcomeInk.hex(0x3FB950))
            Text("−1").foregroundStyle(WelcomeInk.hex(0xF0605A))
          }
          .opacity(frame.edited.clamped01) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
        }
        .welcomeShimmer(1 - frame.edited, wall: wall, reduced: reduced)
      }
      .welcomeShow(frame.edit, dy: 4, reduced: reduced)
      .welcomeRow(frame.edit)
      toolRow(symbol: "camera.viewfinder") {
        HStack(spacing: 6) {
          Text("Screenshot")
          Text("opencode.png").foregroundStyle(dim)
        }
      }
      .welcomeShow(frame.screenshotRow, dy: 4, reduced: reduced)
      .welcomeRow(frame.screenshotRow)
      WelcomeStreamedText(words: WelcomeStory.replyWords, progress: frame.deskWords, color: text, code: .system(size: 13, design: .monospaced))
        .lineSpacing(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .welcomeRow(frame.deskReply)
      bubble(WelcomeStory.shipIt, target: .deskShip)
        .padding(.top, 14)
        .welcomeShow(frame.deskShip, dy: 6, scale: 0.95, anchor: .trailing, reduced: reduced)
        .welcomeRow(frame.deskShip)
      toolRow(symbol: "terminal") {
        HStack(spacing: 6) {
          Text("Running commands")
            .welcomeShimmer(1, wall: wall, reduced: reduced)
          Text("git push").font(.system(size: 12.5, design: .monospaced)).foregroundStyle(dim)
        }
      }
      .padding(.top, 10)
      .welcomeShow(frame.run, dy: 4, reduced: reduced)
      .welcomeRow(frame.run)
    }
  }

  /// A message the person sent, in the app's navy bubble on the column's right.
  private func bubble(_ message: String, target: WelcomeTarget) -> some View {
    Text(message)
      .foregroundStyle(WelcomeInk.hex(0xB9CEFF))
      .padding(.vertical, 7)
      .padding(.horizontal, 11)
      .background(WelcomeInk.hex(0x021945), in: .rect(cornerRadius: 7, style: .continuous))
      .overlay {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(WelcomeInk.hex(0x4E86FF, 0.22), lineWidth: 0.5)
      }
      .welcomeTarget(target)
      .frame(maxWidth: .infinity, alignment: .trailing)
  }

  private func toolRow(symbol: String, @ViewBuilder _ label: () -> some View) -> some View {
    HStack(spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 11))
        .foregroundStyle(dim)
        .frame(width: 14)
      label()
    }
    .font(.system(size: 13))
    .lineLimit(1)
    .frame(height: 24)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// The prompt box, as the captures show it: its placeholder, then + · the
  /// model · Send (Stop while it works).
  private var composer: some View {
    ZStack(alignment: .topLeading) {
      WelcomeStack(
        labels: ["Ask anything, / for commands, @ for context…", "Add follow-up, / for commands, @ for context…"],
        weights: [1 - frame.followUp, frame.followUp],
        reduced: reduced
      )
      .font(.system(size: 13))
      .foregroundStyle(WelcomeInk.hex(0x7E7E7E))
      .offset(x: 14, y: 13)
      HStack(spacing: 14) {
        Image(systemName: "plus").foregroundStyle(WelcomeInk.hex(0x8A8A8A))
        HStack(spacing: 6) {
          RoundedRectangle(cornerRadius: 1.5)
            .strokeBorder(WelcomeInk.hex(0x9A9A9A), lineWidth: 1.2)
            .frame(width: 8, height: 11)
          Text("Big Pickle")
          Image(systemName: "chevron.down")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(WelcomeInk.hex(0x8A8A8A))
        }
        Spacer(minLength: 0)
        ZStack {
          Image(systemName: "arrow.up")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(WelcomeInk.hex(0x2A2A2A))
            .frame(width: 24, height: 24)
            .background(WelcomeInk.hex(0x727272), in: .rect(cornerRadius: 6))
            .opacity(1 - working)
          RoundedRectangle(cornerRadius: 1.5)
            .fill(WelcomeInk.hex(0x161616))
            .frame(width: 8, height: 8)
            .frame(width: 24, height: 24)
            .background(text, in: .rect(cornerRadius: 6))
            .opacity(working)
        }
      }
      .font(.system(size: 13))
      .foregroundStyle(WelcomeInk.hex(0xC4C4C4))
      .padding(.leading, 14)
      .padding(.trailing, 8)
      .frame(width: Self.composer.width, height: 24)
      .offset(y: Self.composer.height - 8 - 24)
    }
    .frame(width: Self.composer.width, height: Self.composer.height, alignment: .topLeading)
    .background(WelcomeInk.hex(0x242424), in: .rect(cornerRadius: 10))
    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.06), lineWidth: 0.5))
  }

  /// The browser OpenCode drives, opening over the app and receding cleanly
  /// once the captured screenshot lifts off toward the phone.
  private var browserWindow: some View {
    let p = frame.browser.clamped01
    let recede = CGFloat(frame.browserRecede)
    let blur = reduced ? 0 : 3.5 * CGFloat(1 - p)
    return WelcomeBrowserWindow(frame: frame)
      .opacity(p) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
      .scaleEffect(reduced ? 1 : (0.95 + 0.05 * CGFloat(p)) * (1 - 0.025 * recede), anchor: .bottomLeading)
      .offset(y: reduced ? 0 : 8 * CGFloat(1 - p))
      .blur(radius: blur > 0.05 ? blur : 0)
      .offset(x: Self.browser.minX, y: Self.browser.minY)
  }

  // MARK: Settings › Pairing

  private static let navigation: [(symbol: String, title: String)?] = [
    ("slider.horizontal.3", "Preferences"), ("circle.lefthalf.filled", "Appearance"), ("bell", "Notifications"),
    ("keyboard", "Shortcuts"), ("ipad.and.iphone", "Pairing"), nil,
    ("folder", "Projects"), ("arrow.triangle.branch", "Worktrees"), ("cpu", "Providers"), ("sparkle", "Models"),
  ]

  private var settings: some View {
    ZStack(alignment: .topLeading) {
      VStack(alignment: .leading, spacing: 0) {
        navRow("arrow.left", "Back to app").padding(.bottom, 18)
        navRow("magnifyingglass", "Search").foregroundStyle(WelcomeInk.hex(0x7A7A7A)).padding(.bottom, 8)
        ForEach(Self.navigation.indices, id: \.self) { index in
          if let item = Self.navigation[index] {
            navRow(item.symbol, item.title)
              .foregroundStyle(item.title == "Pairing" ? .white : WelcomeInk.hex(0xD0D0D0))
              .background(item.title == "Pairing" ? WelcomeInk.hex(0x2A2A2A) : .clear, in: .rect(cornerRadius: 6))
          } else {
            Color.clear.frame(height: 10)
          }
        }
      }
      .font(.system(size: 13))
      .frame(width: 150, alignment: .leading)
      .offset(x: 60, y: 30)
      VStack(alignment: .leading, spacing: 4) {
        Text("Pairing").font(.system(size: 15, weight: .semibold))
        Text("Connect another device to this machine’s OpenCode server.")
          .font(.system(size: 13))
          .foregroundStyle(WelcomeInk.hex(0xA0A0A0))
      }
      .offset(x: 240, y: 30)
      Color.black.opacity(0.55)
      pairDialog
        .scaleEffect(reduced || pairing ? 1 : 0.96)
        .frame(width: Self.panel.width)
        .offset(y: 22)
    }
  }

  private func navRow(_ symbol: String, _ title: String) -> some View {
    HStack(spacing: 9) {
      Image(systemName: symbol)
        .font(.system(size: 12))
        .foregroundStyle(WelcomeInk.hex(0xA0A0A0))
        .frame(width: 14)
      Text(title)
    }
    .padding(.horizontal, 8)
    .frame(width: 150, height: 26, alignment: .leading)
  }

  private var pairDialog: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Pair a device").font(.system(size: 15, weight: .medium))
        Spacer()
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(WelcomeInk.hex(0x9A9A9A))
      }
      Text("Scan the code with the OpenCode app on another device, or copy the link.")
        .font(.system(size: 13))
        .lineSpacing(3)
        .foregroundStyle(WelcomeInk.hex(0xA8A8A8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
      WelcomeQRCode()
        .frame(width: 146, height: 146)
        .frame(width: 210, height: 200)
        .background(WelcomeInk.hex(0x141414), in: .rect(cornerRadius: 6))
        .padding(.top, 14)
      HStack(spacing: 7) {
        Image(systemName: "square.on.square").font(.system(size: 11))
        Text("Copy link")
      }
      .font(.system(size: 13))
      .padding(.horizontal, 12)
      .frame(height: 28)
      .background(WelcomeInk.hex(0x2B2B2B), in: .rect(cornerRadius: 7))
      .padding(.top, 12)
      Text("Expires in 4:52 · New code")
        .font(.system(size: 13))
        .foregroundStyle(WelcomeInk.hex(0xA8A8A8))
        .padding(.top, 8)
    }
    .padding(.horizontal, 18)
    .padding(.top, 16)
    .padding(.bottom, 14)
    .frame(width: 300)
    .background(WelcomeInk.hex(0x1C1C1C), in: .rect(cornerRadius: 10))
    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
  }
}
