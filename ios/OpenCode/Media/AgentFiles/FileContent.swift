import AVKit
import QuickLook
import SwiftUI

struct FileContent: View {
  let file: ViewerFile
  let server: OpenCodeServer
  let phase: ViewerFile.Phase
  let showsSource: Bool
  let wrapsLines: Bool
  let retry: () -> Void
  let confirm: () -> Void
  let open: (AgentFileReference) -> Void

  var onZoomChange: (Bool) -> Void

  private var reference: AgentFileReference { file.reference }

  @ViewBuilder var body: some View {
    switch phase {
    case .opening:
      status(detail: "Opening…", progress: nil)
    case let .downloading(received, expected):
      status(detail: ViewerFile.progressText(received: received, expected: expected), progress: expected.map { Double(received) / Double(max($0, 1)) })
    case let .confirmLarge(size):
      VStack(spacing: TranscriptMetrics.turn) {
        fileGlyph
        VStack(spacing: TranscriptMetrics.compact) {
          Text(reference.name).font(.headline).multilineTextAlignment(.center)
          Text("This file is \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)). Download it to view it on this device?")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        Button("Download") { confirm() }
          .openCodePrimaryButton()
      }
      .padding(32)
    case let .failed(error):
      ContentUnavailableView {
        Label(error.title, systemImage: error == .notFound ? "questionmark.folder" : "exclamationmark.triangle")
      } description: {
        Text(error.detail)
      } actions: {
        Button("Try Again") { retry() }
          .openCodeSecondaryButton()
      }
    case .ready(.image, _):
      EmptyView() // The common zoomable page renders decoded images.
    case let .ready(.player(playback), _):
      Group {
        if reference.kind == .video { VideoPage(player: playback.player, onZoomChange: onZoomChange) }
        else { AgentFilePlayer(player: playback.player, isAudio: true, name: reference.name, isClear: true) }
      }
        .ignoresSafeArea(edges: .bottom)
        .accessibilityIdentifier(playback.loader != nil ? "agent-file-player-streaming" : "agent-file-player")
    case let .ready(.quickLook(url), _):
      QuickLookPreview(url: url)
        .ignoresSafeArea(edges: .bottom)
        .accessibilityIdentifier("agent-file-quick-look")
    case let .ready(.text(document), _):
      AgentCodeView(document: document, wrapsLines: wrapsLines)
    case let .ready(.markdown(blocks, source), _):
      if showsSource {
        AgentCodeView(document: source, wrapsLines: wrapsLines)
      } else {
        ScrollView {
          MarkdownBlocksView(
            blocks: blocks,
            server: server,
            directory: file.fileDirectory,
            onOpenFile: open
          )
          .frame(maxWidth: 720, alignment: .leading)
          .padding(.horizontal, TranscriptMetrics.contentGutter)
          .padding(.vertical, TranscriptMetrics.turn)
          .frame(maxWidth: .infinity)
        }
        // File paths in the document carry a private link; web links open
        // in the browser.
        .environment(\.openURL, OpenURLAction { url in
          guard let file = AgentFileReference(linkURL: url) else {
            return BrowserLinkPolicy.isInstallLink(url) ? .discarded : .systemAction
          }
          open(file)
          return .handled
        })
        .accessibilityIdentifier("agent-file-markdown")
      }
    }
  }

  private var fileGlyph: some View {
    Image(systemName: reference.symbolName)
      .font(.system(size: 44, weight: .regular))
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
  }

  private func status(detail: String, progress: Double?) -> some View {
    VStack(spacing: TranscriptMetrics.turn) {
      fileGlyph
      VStack(spacing: TranscriptMetrics.compact) {
        Text(reference.name).font(.headline).multilineTextAlignment(.center)
        Text(detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
      }
      Group {
        if let progress {
          ProgressView(value: min(max(progress, 0), 1)).progressViewStyle(.linear)
        } else {
          ProgressView().progressViewStyle(.linear)
        }
      }
      .frame(maxWidth: 240)
    }
    .padding(32)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("agent-file-status")
  }


}

/// AVKit's player, with a glyph and name above the controls for audio.
struct AgentFilePlayer: UIViewControllerRepresentable {
  let player: AVPlayer
  let isAudio: Bool
  let name: String
  /// Letterboxing shows the dark room behind, so it lifts with a drag.
  let isClear: Bool
  var videoGravity: AVLayerVideoGravity = .resizeAspect

  func makeUIViewController(context: Context) -> AVPlayerViewController {
    let controller = AVPlayerViewController()
    controller.player = player
    controller.allowsPictureInPicturePlayback = !isAudio
    controller.view.backgroundColor = isClear && !isAudio ? .clear : .black
    if isAudio, let overlay = controller.contentOverlayView {
      // Opaque, so it replaces AVKit's generic audio artwork beneath it.
      let host = UIHostingController(rootView: AudioArtwork(name: name))
      controller.addChild(host)
      host.view.backgroundColor = .black
      host.view.translatesAutoresizingMaskIntoConstraints = false
      overlay.addSubview(host.view)
      NSLayoutConstraint.activate([
        host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
        host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
        host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
        host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
      ])
      host.didMove(toParent: controller)
    }
    return controller
  }

  func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
    controller.videoGravity = videoGravity
    if controller.player !== player { controller.player = player }
  }

  private struct AudioArtwork: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
      VStack(spacing: TranscriptMetrics.turn) {
        Image(systemName: "waveform")
          .font(.system(size: 72, weight: .light))
          .foregroundStyle(.white.opacity(0.85))
          .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reducedMotion)
        Text(name)
          .font(.headline)
          .foregroundStyle(.white)
          .lineLimit(2)
          .multilineTextAlignment(.center)
      }
      .padding(32)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityHidden(true)
    }
  }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
  let url: URL

  func makeCoordinator() -> Coordinator { Coordinator(url: url) }

  func makeUIViewController(context: Context) -> QLPreviewController {
    let controller = QLPreviewController()
    controller.dataSource = context.coordinator
    return controller
  }

  func updateUIViewController(_ controller: QLPreviewController, context: Context) {
    guard context.coordinator.url != url else { return }
    context.coordinator.url = url
    controller.reloadData()
  }

  final class Coordinator: NSObject, QLPreviewControllerDataSource {
    var url: URL

    init(url: URL) { self.url = url }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
      url as NSURL
    }
  }
}

/// Highlighted source with line numbers for small files, or a lazy TextKit 2
/// non-contiguous layout view for large files. Lines scroll sideways together,
/// or wrap; a `path:42` reference opens centered on line 42.
struct AgentCodeView: View {
  let document: AgentTextDocument
  let wrapsLines: Bool

  private var gutterDigits: Int { max(String(document.lines.count).count, 2) }

  var body: some View {
    if document.usesLazyTextView {
      AgentLazyCodeView(document: document, wrapsLines: wrapsLines)
        .ignoresSafeArea(edges: .bottom)
        .accessibilityIdentifier("agent-file-code")
    } else {
      GeometryReader { geometry in
        ScrollViewReader { proxy in
          ScrollView(wrapsLines ? .vertical : [.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(document.lines.indices, id: \.self) { index in
                row(number: index + 1, line: document.lines[index])
                  .frame(minWidth: geometry.size.width, alignment: .leading)
                  .background(index + 1 == document.focusLine ? Color.yellow.opacity(0.22) : Color.clear)
                  .id(index + 1)
              }
            }
            .padding(.vertical, TranscriptMetrics.standard)
            // A short file starts at the top instead of floating centered.
            .frame(minHeight: geometry.size.height, alignment: .top)
          }
          .scrollIndicators(.automatic)
          .onAppear {
            guard let line = document.focusLine else { return }
            DispatchQueue.main.async { proxy.scrollTo(line, anchor: .center) }
          }
        }
      }
      .accessibilityIdentifier("agent-file-code")
    }
  }

  private func row(number: Int, line: AttributedString) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: TranscriptMetrics.standard) {
      Text(String(number))
        .font(TranscriptMetrics.codeFont.monospacedDigit())
        .foregroundStyle(ThemePalette.tertiaryText)
        .frame(width: CGFloat(gutterDigits) * 9 + 4, alignment: .trailing)
        .accessibilityHidden(true)
      Text(line)
        .fixedSize(horizontal: !wrapsLines, vertical: true)
        .font(TranscriptMetrics.codeFont)
        .foregroundStyle(ThemePalette.text)
        .textSelection(.enabled)
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 1)
  }
}

/// Read-only `UITextView` backed by TextKit 2 (`NSTextLayoutManager`) so
/// multi-megabyte files lay out only the visible viewport paragraphs.
private struct AgentLazyCodeView: UIViewRepresentable {
  let document: AgentTextDocument
  let wrapsLines: Bool

  func makeUIView(context: Context) -> LazyCodeTextView {
    let view = LazyCodeTextView(usingTextLayoutManager: true)
    view.isEditable = false
    view.isSelectable = true
    view.dataDetectorTypes = []
    view.backgroundColor = .clear
    view.alwaysBounceVertical = true
    view.textContainerInset = UIEdgeInsets(
      top: TranscriptMetrics.standard,
      left: TranscriptMetrics.standard,
      bottom: TranscriptMetrics.standard,
      right: TranscriptMetrics.standard
    )
    view.textContainer.lineFragmentPadding = 0
    view.adjustsFontForContentSizeCategory = true
    view.accessibilityIdentifier = "agent-file-code"
    apply(to: view)
    return view
  }

  func updateUIView(_ view: LazyCodeTextView, context: Context) {
    apply(to: view)
  }

  private func apply(to view: LazyCodeTextView) {
    if view.documentID != document.id {
      view.documentID = document.id
      view.didScrollToFocus = false
      if let attributed = document.attributedText {
        view.attributedText = attributed
      } else {
        view.font = AgentTextDocument.codeUIFont
        view.textColor = ThemePalette.uiText
        view.text = document.text
      }
    }
    view.focusRange = document.focusUTF16Range
    view.setWrapsLines(wrapsLines)
  }

  final class LazyCodeTextView: UITextView {
    var documentID: UUID?
    var focusRange: NSRange?
    var didScrollToFocus = false
    private var currentWrapsLines: Bool?
    private var lastBoundsWidth: CGFloat = 0

    func setWrapsLines(_ wraps: Bool) {
      let widthChanged = bounds.width > 0 && bounds.width != lastBoundsWidth
      guard currentWrapsLines != wraps || widthChanged else { return }
      currentWrapsLines = wraps
      if bounds.width > 0 { lastBoundsWidth = bounds.width }
      if wraps {
        textContainer.widthTracksTextView = true
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        let width = max(bounds.width - textContainerInset.left - textContainerInset.right, 1)
        if bounds.width > 0, textContainer.size.width != width {
          textContainer.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
      } else {
        textContainer.widthTracksTextView = false
        alwaysBounceHorizontal = true
        showsHorizontalScrollIndicator = true
        if textContainer.size.width != 16_384 {
          textContainer.size = CGSize(width: 16_384, height: CGFloat.greatestFiniteMagnitude)
        }
      }
      textLayoutManager?.textViewportLayoutController.layoutViewport()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      if let currentWrapsLines, bounds.width != lastBoundsWidth {
        setWrapsLines(currentWrapsLines)
      }
      if !didScrollToFocus, bounds.height > 0 {
        didScrollToFocus = true
        if let focusRange, focusRange.location <= AgentTextDocument.maxHighlightedCharacters {
          scrollRangeToVisible(focusRange)
        }
      }
    }

    override var accessibilityValue: String? {
      get {
        let storage = textStorage
        guard storage.length > 4_096 else { return super.accessibilityValue }
        let nsString = storage.string as NSString
        let range = nsString.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: 4_096))
        return nsString.substring(with: range)
      }
      set { super.accessibilityValue = newValue }
    }
  }
}
