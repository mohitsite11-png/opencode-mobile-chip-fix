import ComposableArchitecture
import SwiftUI

/// A long paste (`PastedText`) as a card: its name and length over its first
/// lines. In the composer it sits with images and files; on a sent message,
/// where its images go. A tap opens the whole text.
struct PastedTextCard: View {
  /// The whole text, read only when the card is opened.
  let text: String
  /// What the card shows, computed once with the text.
  let summary: PastedTextSummary
  /// Its zoom source, so the viewer opens out of the card.
  let id: String
  var width: CGFloat = 240
  var height: CGFloat? = nil
  var fill: Color = Color(.secondarySystemBackground)
  var cornerRadius: CGFloat = TranscriptMetrics.cardCornerRadius
  /// Tight trailing corners where a sent card meets another surface of its run.
  var corners = UserSurfaceCorners.round
  /// Room on the header's trailing end for a remove button over the corner.
  var headerTrailingInset: CGFloat = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Button(action: open) { face }
      .buttonStyle(.plain)
      .transcriptDragSource(
        .pastedText(text: text, name: PastedText.name),
        cornerRadius: cornerRadius
      )
      .accessibilityLabel(PastedText.name)
      .accessibilityValue(summary.summary)
      .accessibilityHint("Opens the text")
      .accessibilityIdentifier("pasted-text-card")
  }

  private var face: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "doc.plaintext")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text(PastedText.name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer(minLength: 6)
        Text(summary.length)
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .lineLimit(1)
      }
      .padding(.trailing, headerTrailingInset)
      VStack(alignment: .leading, spacing: 1) {
        ForEach(Array(summary.preview.enumerated()), id: \.offset) { _, line in
          Text(line)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      // The text goes on past the card.
      .mask(LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .black.opacity(0.25), location: 1)], startPoint: .top, endPoint: .bottom))
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(width: width, alignment: .topLeading)
    .frame(minHeight: height ?? 0, alignment: .top)
    .background(fill, in: corners.shape(radius: cornerRadius))
    .contentShape(corners.shape(radius: cornerRadius))
    .mediaZoomSource(id: id, cornerRadius: cornerRadius)
  }

  private func open() {
    let text = text
    let summary = summary
    MediaPresenter.present(sourceID: id, isMedia: false, reducesMotion: reduceMotion, screenName: "Pasted Text Viewer") { _ in
      PastedTextViewer(text: text, summary: summary)
    }
  }
}

/// The whole paste, with Copy and Share: numbered and wrapped in the code
/// viewer, its lines built off the main actor; past the code viewer's 2 MB
/// limit, or with a line too long for one row, as plain text in a
/// read-only text view, which lays out only what's on screen.
struct PastedTextViewer: View {
  let text: String
  let summary: PastedTextSummary
  @State private var document: AgentTextDocument?
  @State private var wrapsLines = true
  @State private var copied = false
  @Dependency(\.haptics) private var haptics
  @Dependency(\.pasteboard) private var pasteboard
  @Environment(\.dismiss) private var dismiss
  @Environment(\.mediaViewer) private var viewer

  var body: some View {
    NavigationStack {
      content
        .background(Color(.systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
              Text(PastedText.name).font(.headline)
              Text(summary.summary).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
          }
          ToolbarItem(placement: .cancellationAction) {
            Button("Done") { if let viewer { viewer.dismiss() } else { dismiss() } }
              .accessibilityIdentifier("pasted-text-done")
          }
          ToolbarItemGroup(placement: .primaryAction) {
            if !summary.opensAsPlainText {
              Button(wrapsLines ? "Don’t Wrap Lines" : "Wrap Lines", systemImage: wrapsLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing") {
                wrapsLines.toggle()
              }
            }
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
              haptics.play(.tap)
              let pasteboard = pasteboard
              let text = text
              Task { await pasteboard.setString(text) }
              copied = true
            }
            .contentTransition(.symbolEffect(.replace))
            .accessibilityIdentifier("pasted-text-copy")
            ShareLink(item: text)
          }
        }
        .task(id: copied) {
          guard copied else { return }
          try? await Task.sleep(for: .seconds(1.5))
          copied = false
        }
        .task {
          guard document == nil else { return }
          document = await Self.document(for: text)
        }
    }
    .accessibilityIdentifier("pasted-text-viewer")
  }

  @ViewBuilder
  private var content: some View {
    if let document {
      if summary.opensAsPlainText {
        PlainTextView(text: document.text)
          .ignoresSafeArea(edges: .bottom)
          .accessibilityIdentifier("pasted-text-plain")
      } else {
        AgentCodeView(document: document, wrapsLines: wrapsLines)
      }
    } else {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// Plain lines, never highlighted: built off the main actor.
  @concurrent
  static func document(for text: String) async -> AgentTextDocument {
    AgentTextDocument(plainText: text)
  }
}

/// A read-only, selectable text view for text too big for SwiftUI rows.
private struct PlainTextView: UIViewRepresentable {
  let text: String

  func makeUIView(context: Context) -> BoundedPlainTextView {
    let view = BoundedPlainTextView(usingTextLayoutManager: true)
    view.isEditable = false
    view.isSelectable = true
    view.dataDetectorTypes = []
    view.alwaysBounceVertical = true
    view.backgroundColor = .clear
    view.font = AgentTextDocument.codeUIFont
    view.adjustsFontForContentSizeCategory = true
    view.textColor = ThemePalette.uiText
    view.textContainer.lineFragmentPadding = 0
    view.textContainerInset = UIEdgeInsets(top: TranscriptMetrics.standard, left: TranscriptMetrics.standard, bottom: TranscriptMetrics.standard, right: TranscriptMetrics.standard)
    view.text = text
    return view
  }

  func updateUIView(_ view: BoundedPlainTextView, context: Context) {}

  final class BoundedPlainTextView: UITextView {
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
