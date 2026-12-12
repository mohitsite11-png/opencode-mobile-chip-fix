import SwiftUI

/// The two-line file card desktop uses for attachments (session-ui
/// `AttachmentCard`): the name above a type label, here with a type glyph.
struct FileAttachmentCard<Detail: View>: View {
  let name: String
  let symbolName: String
  var width: CGFloat = 200
  var height: CGFloat? = nil
  var detailLines = 1
  /// A quiet glyph after the text, such as play for media.
  var trailingSymbolName: String? = nil
  @ViewBuilder var detail: Detail

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: symbolName)
        .font(.title3)
        .foregroundStyle(.secondary)
        .frame(width: 28)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        detail
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(detailLines)
      }
      Spacer(minLength: 0)
      if let trailingSymbolName {
        Image(systemName: trailingSymbolName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .padding(.horizontal, TranscriptMetrics.standard)
    .padding(.vertical, 10)
    .frame(width: width, alignment: .leading)
    .frame(minHeight: height ?? 0)
  }
}

/// Sent files on a user message, trailing like the message's images. An
/// uploaded file opens in the viewer from the server's copy.
struct TranscriptFileChips: View {
  let files: [OpenCodeTranscriptFile]
  var onOpen: ((AgentFileReference) -> Void)? = nil
  /// The trailing card's corners, tight where it meets another surface of
  /// its message's run (`UserMessageRun`).
  var trailingCorners = UserSurfaceCorners.round

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: TranscriptMetrics.clustered) {
        ForEach(files) { file in
          let corners = file.id == files.last?.id ? trailingCorners : .round
          if let text = file.text, let summary = file.pasted {
            PastedTextCard(text: text, summary: summary, id: "pasted-\(file.id)", corners: corners)
          } else if file.isUnavailable || file.mediaHash != nil {
            TranscriptMediaFileChip(file: file, corners: corners, onOpen: onOpen)
          } else {
            chip(file, corners: corners)
          }
        }
      }
    }
    .scrollIndicators(.hidden)
    .defaultScrollAnchor(.trailing, for: .alignment)
    .frame(maxWidth: .infinity, alignment: .trailing)
  }

  @ViewBuilder private func chip(_ file: OpenCodeTranscriptFile, corners: UserSurfaceCorners) -> some View {
    let card = FileAttachmentCard(name: file.name, symbolName: file.symbolName) {
      Text(file.typeLabel)
    }
    .background(Color(.secondarySystemBackground), in: corners.shape(radius: TranscriptMetrics.cardCornerRadius))
    if let onOpen, let path = file.path {
      Button { onOpen(AgentFileReference(path: path)) } label: { card }
        .buttonStyle(.plain)
        .transcriptDragSource(
          .agentFile(file: AgentFileReference(path: path), mime: file.mime, displayName: file.name),
          cornerRadius: TranscriptMetrics.cardCornerRadius
        )
        .accessibilityLabel("Attached file \(file.name)")
        .accessibilityValue(file.typeLabel)
        .accessibilityHint("Opens the file")
    } else {
      card
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Attached file \(file.name)")
        .accessibilityValue(file.typeLabel)
    }
  }
}

/// Media and documents the agent pointed at, beneath the paragraph that
/// names them. Each opens in the viewer.
struct AgentFileCards: View {
  let files: [AgentFileReference]
  let onOpen: (AgentFileReference) -> Void

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: TranscriptMetrics.clustered) {
        ForEach(files) { file in
          Button { onOpen(file) } label: {
            FileAttachmentCard(
              name: file.name,
              symbolName: file.symbolName,
              width: files.count == 1 ? 260 : 220,
              trailingSymbolName: file.kind.isTimeBased ? "play.fill" : "chevron.right"
            ) {
              Text(file.typeLabel)
            }
            .frame(minHeight: 44)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            .contentShape(.rect(cornerRadius: TranscriptMetrics.cardCornerRadius))
            .mediaZoomSource(id: file.zoomSourceID, cornerRadius: TranscriptMetrics.cardCornerRadius)
          }
          .buttonStyle(.plain)
          .transcriptDragSource(.agentFile(file: file), cornerRadius: TranscriptMetrics.cardCornerRadius)
          .accessibilityLabel("Open \(file.name)")
          .accessibilityValue(file.typeLabel)
          .accessibilityIdentifier("agent-file-card")
        }
      }
    }
    .scrollIndicators(.hidden)
    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A composer file: name, size, and upload progress, or a retry when the
/// upload failed.
struct ComposerFileChip: View {
  let file: ComposerFileAttachment
  let canRetry: Bool
  var cornerRadius: CGFloat = 22
  let onRetry: () -> Void

  /// The least height: larger text grows the chip rather than clipping it.
  static let height: CGFloat = 76
  static let width: CGFloat = 220

  var body: some View {
    let card = FileAttachmentCard(
      name: file.name,
      symbolName: AttachmentFileType.symbolName(name: file.name, mime: file.mime),
      width: Self.width,
      height: Self.height,
      detailLines: file.isFailed ? 2 : 1
    ) {
      switch file.status {
      case .uploading:
        VStack(alignment: .leading, spacing: 5) {
          Text("Uploading \(Self.percent(file.progress))")
            .monospacedDigit()
          ProgressView(value: file.progress)
            .progressViewStyle(.linear)
            .frame(maxWidth: 120)
        }
      case .uploaded:
        Text(Self.subtitle(file))
      case let .failed(message):
        Label(message, systemImage: canRetry ? "arrow.clockwise" : "exclamationmark.triangle")
          .labelStyle(.titleAndIcon)
          .foregroundStyle(.red)
      }
    }
    .background(Color(.secondarySystemFill), in: .rect(cornerRadius: cornerRadius, style: .continuous))

    if file.isFailed, canRetry {
      Button(action: onRetry) { card }
        .buttonStyle(.plain)
        .accessibilityLabel("Retry uploading \(file.name)")
        .accessibilityValue(statusDescription)
        .accessibilityIdentifier("pending-file-\(file.name)")
    } else {
      card
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("File attachment \(file.name)")
        .accessibilityValue(statusDescription)
        .accessibilityIdentifier("pending-file-\(file.name)")
    }
  }

  private var statusDescription: String {
    switch file.status {
    case .uploading: "Uploading, \(Self.percent(file.progress))"
    case .uploaded: Self.subtitle(file)
    case let .failed(message): message
    }
  }

  static func subtitle(_ file: ComposerFileAttachment) -> String {
    AttachmentFileType.subtitle(name: file.name, mime: file.mime, size: file.size)
  }

  static func percent(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0)))
  }
}
