import SwiftUI

/// The queued messages, opened from the queued pill (D-59 option 3, Fitted
/// Sheet · Rows): a sheet only as tall as the queue, growing as it does and
/// scrolling once it reaches `maximumHeight`. Each message is a numbered row
/// of two lines (a tap reads the rest) with quiet trailing icons: ↑ Send Now
/// on a small grey disc and a trash glyph for Cancel Message. A swipe left
/// cancels (a full swipe acts); a swipe right only reveals Send Now, so a
/// careless full swipe never sends. Holding a row offers Send Now, Copy and
/// Cancel Message. Nothing here is red.
struct QueuedMessagesSheet: View {
  let messages: [OpenCodeQueuedInput]
  var server: OpenCodeServer? = nil
  let onSendNow: (String) -> Void
  let onCopy: (String) -> Void
  let onCancel: (String) -> Void
  let onClose: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// Each row's measured height, by message.
  @State private var rowHeights: [String: CGFloat] = [:]
  @State private var emptyHeight: CGFloat = 0
  /// The navigation bar above the rows and the home indicator below them.
  @State private var chrome = EdgeInsets()

  static let listTop: CGFloat = 4
  static let listBottom: CGFloat = 12
  /// What a row is taken to be before it has been measured.
  static let estimatedRowHeight: CGFloat = 76

  var body: some View {
    NavigationStack {
      List {
        ForEach(Array(messages.enumerated()), id: \.element.id) { index, input in
          QueuedMessageRow(
            input: input,
            number: index + 1,
            count: messages.count,
            server: server,
            onSendNow: { onSendNow(input.id) },
            onCopy: { onCopy(input.text) },
            onCancel: { onCancel(input.id) }
          )
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeights[input.id] = $0 }
          .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 8))
          .listRowBackground(Color.clear)
          // Hairlines only between messages.
          .listRowSeparator(.hidden, edges: index == 0 ? .top : [])
          .listRowSeparator(.hidden, edges: index == messages.count - 1 ? .bottom : [])
        }
        if messages.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "tray")
              .font(.title2)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text("No Queued Messages")
              .font(.headline)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 24)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { emptyHeight = $0 }
          .listRowBackground(Color.clear)
          .listRowSeparator(.hidden)
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .environment(\.defaultMinListRowHeight, 0)
      .contentMargins(.top, Self.listTop, for: .scrollContent)
      .contentMargins(.bottom, Self.listBottom, for: .scrollContent)
      .scrollBounceBehavior(.basedOnSize)
      .animation(Motion.layout.animation(reduceMotion: reducedMotion), value: messages.map(\.id))
      .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { chrome = $0 }
      .accessibilityIdentifier("queued-message-list")
      .navigationTitle("Queued Messages")
      .screenName("Queued Messages")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(role: .close, action: onClose)
            .accessibilityIdentifier("queued-messages-close")
        }
      }
    }
    .presentationDetents([.height(fittedHeight)])
    .presentationDragIndicator(.visible)
    .onChange(of: messages.map(\.id)) { _, ids in
      rowHeights = rowHeights.filter { ids.contains($0.key) }
    }
  }

  /// The queue's own height with the bar above it and the home indicator
  /// below, up to `maximumHeight`.
  private var fittedHeight: CGFloat {
    let rows = messages.isEmpty
      ? max(emptyHeight, 96)
      : messages.reduce(0) { $0 + (rowHeights[$1.id] ?? Self.estimatedRowHeight) }
    let content = chrome.top + Self.listTop + rows + Self.listBottom + chrome.bottom
    return min(content.rounded(.up), Self.maximumHeight)
  }

  /// Just short of the large detent: past it, the rows scroll.
  static var maximumHeight: CGFloat {
    let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.height }.first ?? 900
    return max(screen - 110, 320)
  }
}

/// One queued message: its number in the sending order, two lines of its
/// text (a tap reads the rest) under any attachment chips, and the quiet
/// Cancel Message and Send Now icons trailing it.
struct QueuedMessageRow: View {
  let input: OpenCodeQueuedInput
  let number: Int
  let count: Int
  var server: OpenCodeServer? = nil
  let onSendNow: () -> Void
  let onCopy: () -> Void
  let onCancel: () -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var expanded = false
  @State private var fullTextHeight: CGFloat = 0
  @State private var shownTextHeight: CGFloat = 0
  /// Half the body's first line: the icons centre on it.
  @ScaledMetric(relativeTo: .body) private var firstLineCentre: CGFloat = 11
  @ScaledMetric(relativeTo: .body) private var numberWidth: CGFloat = 20
  /// Lines the number (subheadline) up with the body's first line.
  @ScaledMetric(relativeTo: .body) private var numberDrop: CGFloat = 1.5
  @ScaledMetric(relativeTo: .body) private var thumbnail: CGFloat = 40
  @ScaledMetric(relativeTo: .body) private var disc: CGFloat = 30

  /// A queued voice delegation reads as its Voice message, not its prompt.
  private var text: String {
    VoiceHandoff.parse(input.text)?.displayText ?? input.text
  }

  /// More than two lines: a tap shows the rest.
  private var canExpand: Bool { expanded || fullTextHeight > shownTextHeight + 1 }

  var body: some View {
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        // Large text: the icons drop under the message, trailing.
        VStack(alignment: .trailing, spacing: 2) {
          HStack(alignment: .top, spacing: 10) {
            numberLabel
            messageBody
          }
          actions
        }
        .padding(.vertical, 12)
      } else {
        HStack(alignment: .top, spacing: 10) {
          numberLabel
          messageBody
          actions
            // Centred on the first line; the 44 pt targets reach past the row's padding.
            .padding(.vertical, firstLineCentre - 22)
        }
        .padding(.vertical, 12)
      }
    }
    .contentShape(.rect)
    .contextMenu {
      Button("Send Now", systemImage: "arrow.up", action: onSendNow)
      if !input.text.isEmpty {
        Button("Copy", systemImage: "doc.on.doc", action: onCopy)
      }
      Button("Cancel Message", systemImage: "trash", action: onCancel)
    }
    // Left cancels, a full swipe included; right only reveals Send Now.
    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
      Button(role: .destructive, action: onCancel) {
        Label("Cancel Message", systemImage: "trash")
      }
      .tint(Color(.systemGray))
    }
    .swipeActions(edge: .leading, allowsFullSwipe: false) {
      Button(action: onSendNow) {
        Label("Send Now", systemImage: "arrow.up")
      }
      .tint(Color(.systemGray2))
    }
  }

  private var numberLabel: some View {
    Text(number, format: .number)
      .font(.subheadline)
      .monospacedDigit()
      .foregroundStyle(.tertiary)
      .frame(minWidth: numberWidth, alignment: .trailing)
      .padding(.top, numberDrop)
      .accessibilityHidden(true)
  }

  private var messageBody: some View {
    Button {
      guard canExpand else { return }
      // Opens on `layout`, closes on `collapse`.
      withAnimation(Motion.layout.animation(expanded ? .exit : .enter, reduceMotion: reduceMotion)) { expanded.toggle() }
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        attachments
        if !text.isEmpty {
          Text(text)
            .font(.body)
            .foregroundStyle(.primary)
            .lineLimit(expanded ? nil : 2)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownTextHeight = $0 }
            .background(alignment: .top) {
              // The whole text, unseen, tells whether two lines hide any.
              Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hidden()
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullTextHeight = $0 }
            }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    .accessibilityLabel(accessibilityText)
    .accessibilityValue("Queued message \(number) of \(count)")
    .accessibilityRemoveTraits(canExpand ? [] : .isButton)
    .accessibilityIdentifier("queued-message-\(number)")
    .accessibilityActions {
      Button("Send Now", action: onSendNow)
      if !input.text.isEmpty {
        Button("Copy", action: onCopy)
      }
      Button("Cancel Message", action: onCancel)
      if canExpand {
        Button(expanded ? "Show Less" : "Show More") { expanded.toggle() }
      }
    }
  }

  /// Image thumbnails and file or Pasted Text chips above the text.
  @ViewBuilder private var attachments: some View {
    let files = input.files
    let inline = input.input.inlineFiles
    if !input.images.isEmpty || !files.isEmpty || !inline.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        if !input.images.isEmpty {
          HStack(spacing: 6) {
            ForEach(input.images) { image in
              CachedImage(
                id: image.id,
                data: image.data,
                mediaHash: image.mediaHash,
                name: image.name,
                isUnavailable: image.isUnavailable,
                server: server,
                compact: true
              )
              .frame(width: thumbnail, height: thumbnail)
              .clipShape(.rect(cornerRadius: TranscriptMetrics.controlCornerRadius))
              .overlay {
                RoundedRectangle(cornerRadius: TranscriptMetrics.controlCornerRadius)
                  .strokeBorder(.quaternary, lineWidth: 0.5)
              }
            }
          }
        }
        ForEach(files, id: \.path) { file in
          chip(file.name, systemImage: AttachmentFileType.symbolName(name: file.name, mime: file.mime))
        }
        // Inline files: a PDF, or a long paste with its length.
        ForEach(inline) { file in
          chip(
            file.isUnavailable
              ? "\(file.name) · Media unavailable"
              : (file.pasted.map { "\(file.name) · \($0.length)" } ?? file.name),
            systemImage: file.pasted == nil ? file.symbolName : "doc.plaintext"
          )
        }
      }
    }
  }

  private func chip(_ title: String, systemImage: String) -> some View {
    Label(title, systemImage: systemImage)
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.middle)
  }

  private var actions: some View {
    HStack(spacing: 0) {
      Button(action: onCancel) {
        Image(systemName: "trash")
          .font(.body)
          .foregroundStyle(.secondary)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Cancel Message")
      Button(action: onSendNow) {
        Image(systemName: "arrow.up")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .frame(width: disc, height: disc)
          .background(Color(.secondarySystemFill), in: .circle)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Send Now")
    }
  }

  private var accessibilityText: String {
    var parts: [String] = []
    if !input.images.isEmpty { parts.append(input.images.count == 1 ? "Image" : "\(input.images.count) images") }
    for file in input.files { parts.append(file.name) }
    for file in input.input.inlineFiles {
      parts.append(file.pasted.map { "\(file.name), \($0.length)" } ?? file.name)
    }
    if !text.isEmpty { parts.append(text) }
    return parts.joined(separator: ", ")
  }
}
