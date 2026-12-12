import SwiftUI

/// The phone's screen: this app's session in dark mode, at a logical
/// 440 × 956 (iPhone 17 Pro Max) scaled into the phone. The transcript is
/// the app's own rows (`TranscriptMessageRow`, `ToolImageMosaic`,
/// `WorkingIndicator`) fed the story, and the dictation bar is the app's
/// `DictationScopeBar`; the header and composer are drawn from the app's own
/// parts and metrics, since the real ones belong to a session's store.
/// Pairing cross-fades to the scanner.
struct WelcomePhone: View {
  let frame: WelcomeFrame
  let pairing: Bool
  let reduced: Bool

  nonisolated static let size = CGSize(width: 440, height: 956)
  /// The composer's bottom edge, above the home indicator.
  static let composerBottom: CGFloat = 922
  static let headerTop: CGFloat = 69
  /// Where the transcript's rows start and end.
  static let columnTop: CGFloat = 122
  static let columnBottom: CGFloat = 858

  private static let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")

  var body: some View {
    ZStack(alignment: .topLeading) {
      Color.black
      ZStack(alignment: .topLeading) {
        transcript
          .opacity(frame.transcript)
          .blur(radius: reduced || frame.loopBlur < 0.05 ? 0 : frame.loopBlur)
        header
        composer
      }
      .opacity(pairing ? 0 : 1) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
      .blur(radius: reduced || !pairing ? 0 : 3)
      scanner
        .opacity(pairing ? 1 : 0) // tap-target: ok a drawn mock inside the scene, which takes no touches and is hidden from VoiceOver
        .scaleEffect(reduced || pairing ? 1 : 1.04)
        .blur(radius: reduced || pairing ? 0 : 6)
      statusBar
      Capsule()
        .fill(.white.opacity(0.85))
        .frame(width: 140, height: 5)
        .frame(width: Self.size.width)
        .offset(y: Self.size.height - 13)
    }
    .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    .foregroundStyle(.primary)
    .environment(\.colorScheme, .dark)
    .environment(\.transcriptLayoutTuning, TranscriptLayoutTuning())
    .dynamicTypeSize(.large)
    .allowsHitTesting(false)
  }

  private var statusBar: some View {
    ZStack(alignment: .topLeading) {
      Text("9:41")
        .font(.system(size: 16.5, weight: .semibold))
        .frame(width: 146)
        .offset(y: 19)
      Capsule()
        .fill(.black)
        .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        .frame(width: 120, height: 34)
        .frame(width: Self.size.width)
        .offset(y: 12)
      HStack(spacing: 6) {
        Image(systemName: "cellularbars")
        Image(systemName: "wifi")
        Image(systemName: "battery.100percent")
      }
      .font(.system(size: 14.5, weight: .semibold))
      .frame(width: Self.size.width - 30, alignment: .trailing)
      .offset(y: 20)
    }
    .foregroundStyle(.white)
  }

  // MARK: Header

  /// The session header's parts (`SessionView+Header`): the drawer and
  /// More circles and the title capsule, on glass.
  private var header: some View {
    let size = HeaderBlurTunables.buttonSize.value
    return ZStack {
      HStack(spacing: 10) {
        DrawerGlyph()
          .foregroundStyle(.primary)
          .openCodeGlassCircle(size)
        Spacer(minLength: 0)
        Image(systemName: "ellipsis")
          .font(.body.weight(.semibold))
          .foregroundStyle(.primary)
          .openCodeGlassCircle(size)
      }
      .padding(.horizontal, 12)
      VStack(spacing: 0) {
        SyncingSessionTitle(title: frame.named ? WelcomeStory.title : "New Session", isSyncing: false, isLastKnown: false, animates: !reduced)
        ProjectHeaderSubtitle(project: WelcomeStory.project)
          .font(HeaderBlurTunables.projectFont.value.font)
          .foregroundStyle(.primary.opacity(0.75))
          .lineLimit(1)
      }
      .padding(.horizontal, HeaderBlurTunables.titleInset.value)
      .padding(.vertical, 3)
      .frame(minHeight: size)
      .mask { Capsule().padding(.vertical, -8) }
      .glassEffect(.regular, in: .capsule)
      .animation(reduced ? nil : .smooth(duration: 0.45), value: frame.named)
    }
    .frame(width: Self.size.width, height: size)
    .offset(y: Self.headerTop)
  }

  // MARK: Transcript

  private var transcript: some View {
    WelcomeColumn(liftDrop: Self.composerBottom - 74 - Self.columnBottom) {
      row(.userGroup(id: "welcome-prompt", items: [.userText(id: "welcome-prompt", text: WelcomeStory.prompt)], startsTurn: false))
        .opacity((frame.prompt * 3).clamped01)
        .welcomeRow(frame.prompt, lift: reduced ? 0 : 1 - frame.prompt)
      row(.toolGroup(id: "welcome-tools", tools: Self.tools(frame.toolCount)))
        .welcomeShow(frame.tools, dy: 4, reduced: reduced)
        .welcomeRow(frame.toolCount > 0 ? frame.tools : 0)
      ToolImageMosaic(images: [WelcomeScreenshot.attachment]) { _ in }
        .opacity(frame.screenshot)
        .welcomeTarget(.phoneShot)
        .padding(.horizontal, TranscriptMetrics.contentGutter)
        .padding(.bottom, TranscriptMetrics.flowHalf)
        .welcomeRow(frame.screenshotSlot)
      row(.single(.assistantMarkdown(id: "welcome-reply", blocks: Self.reply(words: frame.replyWords))))
        .welcomeShow(frame.reply, dy: 4, blur: 0, reduced: reduced)
        .welcomeRow(frame.replyWords > 0 ? frame.reply : 0)
      working(frame.working)
      row(.userGroup(id: "welcome-ship", items: [.userText(id: "welcome-ship", text: WelcomeStory.shipIt)], startsTurn: true))
        .opacity((frame.ship * 3).clamped01)
        .welcomeRow(frame.ship, lift: reduced ? 0 : 1 - frame.ship)
      working(frame.working2)
    }
    .frame(width: Self.size.width, height: Self.columnBottom - Self.columnTop)
    // Rows scroll under the header like the app's edge.
    .mask {
      LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06)], startPoint: .top, endPoint: .bottom)
        .padding(.top, -24)
    }
    .offset(y: Self.columnTop)
  }

  /// One of the app's transcript rows, as the Appearance preview hosts them.
  private func row(_ entry: TranscriptEntry) -> some View {
    TranscriptMessageRow(
      rowID: entry.id, entry: entry, queued: nil, server: Self.server,
      sessionID: nil, directory: nil,
      onPreviewImage: { _ in }, onOpenFile: { _ in },
      disclosure: Self.disclosure, send: { _ in }
    )
    .padding(.horizontal, TranscriptMetrics.contentGutter)
    .fixedSize(horizontal: false, vertical: true)
  }

  private func working(_ open: Double) -> some View {
    WorkingIndicator()
      .padding(.horizontal, TranscriptMetrics.contentGutter)
      .padding(.vertical, TranscriptMetrics.flowHalf)
      .frame(maxWidth: .infinity, alignment: .leading)
      .opacity((open * 1.5).clamped01)
      .welcomeRow(open)
  }

  private static let disclosure = TranscriptDisclosureState()

  /// The agent's calls so far: reads, the browser, the edit, the screenshot.
  static func tools(_ count: Int) -> [OpenCodeTranscriptItem] {
    let names = ["read", "grep", "browser", "edit", "browser"]
    return names.prefix(max(1, count)).enumerated().map { index, name in
      .tool(id: "welcome-tool-\(index)", call: OpenCodeToolCall(
        callID: "welcome-tool-\(index)", messageID: "welcome-reply", name: name, status: .completed,
        input: .object([:]), output: [], error: nil, metadata: [:]
      ))
    }
  }

  /// The reply's first `words` words, whole, as the app parses them.
  static func reply(words: Double) -> [OpenCodeMarkdownBlock] {
    let count = min(WelcomeStory.replyWords.count, max(1, Int(words.rounded(.up))))
    return OpenCodeMarkdownBlock.blocks(from: WelcomeStory.replyWords.prefix(count).joined(separator: " "))
  }

  // MARK: Composer

  /// The composer's glass (`SessionView+Composer`, `ComposerTunables`): idle
  /// it's + · Message · mic, with Stop while the agent works; dictating, the
  /// + turns into the recording's ×, the app's `DictationScopeBar` takes the
  /// row, and the words heard so far show over it.
  private var composer: some View {
    let margin = ComposerTunables.horizontalMargin.value
    let inner = ComposerTunables.innerHorizontal.value
    let shipping = frame.utterance == 1
    let words = shipping ? WelcomeStory.shipWords : WelcomeStory.promptWords
    let line = 34 * frame.lines
    let running = max(frame.working, frame.working2).clamped01 * (1 - frame.dictation)
    return VStack(alignment: .leading, spacing: 0) {
      WelcomeStreamedText(words: words, progress: frame.heard, color: .primary, fade: 1.4)
        .font(.body)
        .lineLimit(1)
        .padding(.leading, ComposerTunables.expandedTextLeading.value)
        .frame(width: Self.size.width - 2 * margin - 2 * inner, height: line, alignment: .bottomLeading)
        .opacity(frame.draft * frame.lines)
        .clipped()
      ZStack {
        HStack(spacing: 0) {
          plus
          Text("Message")
            .font(.body)
            .foregroundStyle(.tertiary)
            .padding(.leading, ComposerTunables.textLeading.value - inner - DictationBarPose.slot)
            .opacity(1 - frame.dictation)
          Spacer(minLength: 0)
          Image(systemName: ComposerTunables.micSymbol)
            .font(.body.weight(.medium))
            .imageScale(.large)
            .foregroundStyle(.secondary)
            .frame(width: DictationBarPose.slot, height: DictationBarPose.slot)
            .opacity(1 - frame.dictation)
          Image(systemName: "stop.fill")
            .font(.caption.weight(.bold))
            .foregroundStyle(ThemePalette.sendButtonForeground)
            .frame(width: 34, height: 34)
            .background(ThemePalette.sendButtonBackground, in: .circle)
            .frame(width: DictationBarPose.slot * running, height: DictationBarPose.slot)
            .opacity(running)
            .scaleEffect(reduced ? 1 : 0.7 + 0.3 * running)
        }
        if frame.dictation > 0.001 {
          DictationScopeBar(
            pose: DictationBarPose(
              hold: .init(text: "", isLocked: true, armed: nil),
              phase: .recording, drag: DictationDrag(), reducedMotion: reduced, visuals: DictationHoldVisuals()
            ),
            isRunning: false, micCenter: nil, onStop: {}, onSend: { _ in }
          )
          .opacity(frame.dictation)
          .scaleEffect(reduced ? 1 : 0.96 + 0.04 * frame.dictation)
        }
      }
      .frame(height: DictationBarPose.slot)
      .overlay(alignment: .trailing) {
        Color.clear.frame(width: 34, height: 34).padding(.trailing, 5).welcomeTarget(.phoneSend)
      }
    }
    .padding(.horizontal, inner)
    .padding(.vertical, ComposerTunables.innerVertical.value)
    .frame(width: Self.size.width - 2 * margin, alignment: .bottomLeading)
    .glassEffect(.regular, in: .rect(cornerRadius: ComposerTunables.cornerRadius.value))
    .frame(width: Self.size.width, height: Self.composerBottom, alignment: .bottom)
  }

  /// The composer's +, turned into the recording's × on its fill.
  private var plus: some View {
    Image(systemName: "plus")
      .font(.body.weight(.medium))
      .imageScale(.large)
      .rotationEffect(.degrees(45 * frame.dictation))
      .frame(width: 34, height: 34)
      .background(Color(.tertiarySystemFill).opacity(frame.dictation), in: .circle)
      .frame(width: DictationBarPose.slot, height: DictationBarPose.slot)
  }

  // MARK: Pairing

  private func glassCircle(_ symbol: String) -> some View {
    Image(systemName: symbol)
      .font(.body.weight(.semibold))
      .openCodeGlassCircle(HeaderBlurTunables.buttonSize.value)
  }

  /// The pairing step: the camera finds the laptop's code.
  private var scanner: some View {
    ZStack(alignment: .topLeading) {
      RadialGradient(
        colors: [WelcomeInk.hex(0x1A1A1C), WelcomeInk.hex(0x050505)],
        center: UnitPoint(x: 0.5, y: 0.45), startRadius: 0, endRadius: 520
      )
      glassCircle("xmark")
        .offset(x: 16, y: Self.headerTop)
      ZStack {
        WelcomeViewfinderCorners()
          .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
        WelcomeQRCode()
          .padding(12)
          .background(WelcomeInk.hex(0x141414), in: .rect(cornerRadius: 10))
          .frame(width: 172, height: 172)
          .opacity(0.7)
          .rotation3DEffect(.degrees(10), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
          .rotationEffect(.degrees(-4))
      }
      .frame(width: 260, height: 260)
      .offset(x: 90, y: 330)
    }
  }
}

/// A camera viewfinder's four rounded corners.
struct WelcomeViewfinderCorners: Shape {
  nonisolated func path(in rect: CGRect) -> Path {
    let arm = rect.width * 0.22, radius: CGFloat = 24
    var path = Path()
    for corner in 0..<4 {
      let flipX = corner % 2 == 1, flipY = corner >= 2
      let x = flipX ? rect.maxX : rect.minX, y = flipY ? rect.maxY : rect.minY
      let dx: CGFloat = flipX ? -1 : 1, dy: CGFloat = flipY ? -1 : 1
      path.move(to: CGPoint(x: x, y: y + dy * arm))
      path.addLine(to: CGPoint(x: x, y: y + dy * radius))
      path.addQuadCurve(to: CGPoint(x: x + dx * radius, y: y), control: CGPoint(x: x, y: y))
      path.addLine(to: CGPoint(x: x + dx * arm, y: y))
    }
    return path
  }
}
