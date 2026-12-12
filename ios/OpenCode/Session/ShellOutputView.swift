import ComposableArchitecture
import SwiftUI
import UIKit

/// A shell's live output: tails while running, follows the bottom unless the
/// reader scrolls up, and ends with the command's exit status.
struct ShellOutputView: View {
  @Bindable var store: StoreOf<ShellOutputFeature>
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @State private var isFollowing = true
  @State private var jumpRequest = 0
  @State private var didCopy = false

  var body: some View {
    NavigationStack {
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomTrailing) { jumpToLatest }
        .safeAreaBar(edge: .top, spacing: 0) { earlierOutputBar }
        .safeAreaBar(edge: .bottom, spacing: 0) { statusBar }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    // Polls only while on screen and the app is active.
    .task(id: scenePhase == .active) {
      guard scenePhase == .active else { return }
      await store.send(.task).finish()
    }
    .accessibilityIdentifier("shell-output")
  }

  @ViewBuilder private var content: some View {
    if !store.output.isEmpty {
      ShellOutputTextView(
        text: store.output,
        startCursor: store.startCursor,
        isFollowing: $isFollowing,
        jumpRequest: jumpRequest
      )
    } else if store.isUnavailable {
      ContentUnavailableView(
        "Output Unavailable",
        systemImage: "terminal",
        description: Text("The server no longer has this shell’s output.")
      )
    } else if !store.isLoaded {
      ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ContentUnavailableView(
        store.isRunning ? "No Output Yet" : "No Output",
        systemImage: "terminal",
        description: store.isRunning ? Text("Output appears here as the command writes it.") : nil
      )
    }
  }

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("Close", systemImage: "xmark") { dismiss() }
        .accessibilityIdentifier("shell-output-close")
    }
    ToolbarItem(placement: .principal) {
      Text(store.shell.title)
        .font(.subheadline.weight(.semibold).monospaced())
        .lineLimit(1)
        .truncationMode(.middle)
        .accessibilityAddTraits(.isHeader)
    }
    ToolbarItemGroup(placement: .primaryAction) {
      Button(didCopy ? "Copied" : "Copy Output", systemImage: didCopy ? "checkmark" : "square.on.square") {
        store.send(.copyOutputTapped)
        didCopy = true
      }
      .disabled(store.output.isEmpty)
      .contentTransition(reducedMotion ? .identity : .symbolEffect(.replace))
      .task(id: didCopy) {
        guard didCopy else { return }
        // motion-allow: sleep-visual-timer -- Copied's 1.5 s hold, a dwell
        try? await Task.sleep(for: .seconds(1.5))
        didCopy = false
      }
      ShareLink(item: store.output, subject: Text(store.shell.title)) {
        Label("Share Output", systemImage: "square.and.arrow.up")
      }
      .disabled(store.output.isEmpty)
    }
  }

  @ViewBuilder private var earlierOutputBar: some View {
    if store.hasEarlierOutput && !store.output.isEmpty {
      HStack(spacing: 12) {
        Text(store.canLoadEarlier ? "Earlier output hidden" : "Showing the last 4 MB")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        if store.canLoadEarlier && !store.isUnavailable {
          Button {
            store.send(.loadEarlierTapped)
          } label: {
            if store.isLoadingEarlier {
              ProgressView().controlSize(.small)
            } else {
              Text("Load Earlier")
            }
          }
          .font(.footnote.weight(.semibold))
          .frame(minHeight: 44)
          .disabled(store.isLoadingEarlier)
          .accessibilityIdentifier("shell-output-load-earlier")
        }
      }
      .padding(.horizontal, 16)
    }
  }

  private var statusBar: some View {
    HStack(spacing: 12) {
      ShellStatusLabel(state: store.state)
        .frame(maxWidth: .infinity, alignment: .leading)
      if store.isRunning || store.isStopping {
        Button(role: .destructive) {
          store.send(.stopTapped)
        } label: {
          Group {
            if store.isStopping {
              ProgressView().controlSize(.small)
            } else {
              Text("Stop Shell")
            }
          }
          .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(.red)
        .disabled(store.isStopping)
        .accessibilityIdentifier("shell-output-stop")
      }
    }
    .confirmationDialog(
      "Stop This Shell?",
      isPresented: $store.isConfirmingStop,
      titleVisibility: .visible
    ) {
      Button("Stop Shell", role: .destructive) { store.send(.stopConfirmed) }
        .accessibilityIdentifier("shell-output-stop-confirm")
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The command ends now. The output shown here stays until you close it.")
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
    .frame(minHeight: 56)
  }

  @ViewBuilder private var jumpToLatest: some View {
    if !isFollowing && !store.output.isEmpty {
      Button {
        jumpRequest += 1
      } label: {
        Image(systemName: "arrow.down")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .openCodeGlassCircle()
      }
      .buttonStyle(.plain)
      .padding(16)
      .motionMicroTransition()
      .accessibilityLabel("Scroll to latest")
      .accessibilityIdentifier("shell-output-scroll-to-latest")
    }
  }
}

/// “Running · 1:23”, “Exited with code 1”, “Interrupted”: sentence-case status.
private struct ShellStatusLabel: View {
  let state: ShellOutputFeature.State

  var body: some View {
    HStack(spacing: 8) {
      icon
        .font(.subheadline)
        .frame(width: 18)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 4) {
          Text(title)
          if let startedAt = state.shell.startedAt, state.shell.status == .running || state.shell.completedAt != nil {
            Text("·").accessibilityHidden(true)
            ShellElapsedTime(since: startedAt, until: state.shell.status == .running ? nil : state.shell.completedAt)
              .monospacedDigit()
          }
        }
        .font(.subheadline.weight(.medium))
        if let error = state.errorMessage {
          Text(error).font(.caption).foregroundStyle(.red)
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("shell-output-status")
  }

  private var title: String {
    if state.isStopping { return "Stopping…" }
    switch state.shell.status {
    case .running where state.isUnavailable: return "Unavailable"
    case .running: return "Running"
    case .killed: return "Interrupted"
    case .timeout: return "Timed out"
    case .exited:
      guard let code = state.shell.exitCode, code != 0 else { return "Exited" }
      return "Exited with code \(code)"
    }
  }

  @ViewBuilder private var icon: some View {
    switch state.shell.status {
    case .running where !state.isUnavailable:
      // The sheet's own reads drive it; each one that finds more wakes it.
      ShellGlyph(shellIDs: [state.shell.id], outputEnd: state.endCursor)
    case .running, .killed:
      Image(systemName: "hand.raised.fill").foregroundStyle(.secondary)
    case .timeout:
      Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange)
    case .exited:
      if (state.shell.exitCode ?? 0) == 0 {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
      } else {
        Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
      }
    }
  }
}

/// Monospaced, wrapped, selectable output that appends in place rather than
/// re-laying out the whole capture on every poll.
struct ShellOutputTextView: UIViewRepresentable {
  let text: String
  let startCursor: Int
  @Binding var isFollowing: Bool
  let jumpRequest: Int

  static var font: UIFont {
    UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> OutputTextView {
    let view = OutputTextView(usingTextLayoutManager: false)
    view.isEditable = false
    view.isSelectable = true
    view.dataDetectorTypes = []
    view.backgroundColor = .clear
    view.alwaysBounceVertical = true
    view.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 24, right: 16)
    view.textContainer.lineFragmentPadding = 0
    view.layoutManager.allowsNonContiguousLayout = true
    view.adjustsFontForContentSizeCategory = true
    view.delegate = context.coordinator
    view.accessibilityLabel = "Shell output"
    view.accessibilityIdentifier = "shell-output-text"
    view.onResize = { [weak coordinator = context.coordinator, weak view] in
      guard let coordinator, let view, coordinator.isFollowing else { return }
      coordinator.scrollToBottom(view, animated: false)
    }
    return view
  }

  func updateUIView(_ view: OutputTextView, context: Context) {
    let coordinator = context.coordinator
    coordinator.onFollowingChanged = { following in
      if isFollowing != following { isFollowing = following }
    }
    if coordinator.jumpRequest != jumpRequest {
      coordinator.jumpRequest = jumpRequest
      coordinator.isFollowing = true
      coordinator.scrollToBottom(view, animated: true)
      coordinator.onFollowingChanged?(true)
    }
    coordinator.render(text: text, startCursor: startCursor, in: view)
  }

  final class OutputTextView: UITextView {
    var onResize: (() -> Void)?
    private var lastSize: CGSize = .zero

    override func layoutSubviews() {
      super.layoutSubviews()
      guard bounds.size != lastSize else { return }
      lastSize = bounds.size
      onResize?()
    }
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    var isFollowing = true
    var jumpRequest = 0
    var onFollowingChanged: ((Bool) -> Void)?
    private var renderedUTF8 = 0
    private var renderedStart: Int?
    /// Times the whole text was replaced rather than edited at its ends.
    private(set) var rebuilds = 0

    private var attributes: [NSAttributedString.Key: Any] {
      [.font: ShellOutputTextView.font, .foregroundColor: UIColor.label]
    }

    func render(text: String, startCursor: Int, in view: UITextView) {
      let utf8Count = text.utf8.count
      guard renderedStart != startCursor || renderedUTF8 != utf8Count else { return }
      let storage = view.textStorage
      if let renderedStart, startCursor >= renderedStart, startCursor - renderedStart <= renderedUTF8,
         startCursor + utf8Count >= renderedStart + renderedUTF8 {
        // Tailing: new bytes on the end and, past the retained window, old
        // ones off the front. Only the ends change, so the rest keeps its layout.
        let dropped = startCursor - renderedStart
        let kept = renderedUTF8 - dropped
        let anchor = isFollowing || dropped == 0 ? nil : firstVisibleCharacter(in: view)
        let anchorTop = anchor.map { lineTop(ofCharacter: $0, in: view) }
        // Read before editing: UIKit moves the offset as the text changes.
        let offset = view.contentOffset.y
        // Bytes counted in UTF-8, the text in UTF-16: a multi-byte character is one or two units.
        let droppedUTF16 = Self.utf16Length(ofUTF8Prefix: dropped, in: storage.mutableString)
        storage.beginEditing()
        if droppedUTF16 > 0 { storage.deleteCharacters(in: NSRange(location: 0, length: droppedUTF16)) }
        if utf8Count > kept {
          let index = text.utf8.index(text.utf8.startIndex, offsetBy: kept)
          storage.append(NSAttributedString(string: String(text[index...]), attributes: attributes))
        }
        storage.endEditing()
        // The front moved up by the deleted lines' height: follow it, so the
        // reader's line stays where it was on screen.
        if let anchor, let anchorTop, storage.length > 0 {
          let moved = anchorTop - lineTop(ofCharacter: min(max(0, anchor - droppedUTF16), storage.length - 1), in: view)
          let y = max(-view.adjustedContentInset.top, offset - moved)
          view.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        }
      } else {
        // Loaded earlier, or a first render: keep the reader's place.
        let anchor = isFollowing || renderedStart == nil ? nil : firstVisibleCharacter(in: view)
        let shift = (renderedStart ?? startCursor) - startCursor
        storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        rebuilds += 1
        if let anchor {
          scroll(view, toCharacter: min(max(0, anchor + shift), storage.length - 1))
        }
      }
      renderedStart = startCursor
      renderedUTF8 = utf8Count
      if isFollowing { scrollToBottom(view, animated: false) }
    }

    /// How many UTF-16 units `string`'s first `bytes` bytes of UTF-8 make:
    /// what to delete from the front when that many bytes were trimmed.
    static func utf16Length(ofUTF8Prefix bytes: Int, in string: NSString) -> Int {
      let length = string.length
      var buffer = [unichar](repeating: 0, count: 1024)
      var utf8 = 0, index = 0
      while utf8 < bytes, index < length {
        let count = min(buffer.count, length - index)
        string.getCharacters(&buffer, range: NSRange(location: index, length: count))
        for unit in buffer[..<count] {
          guard utf8 < bytes else { break }
          switch unit {
          case 0..<0x80: utf8 += 1
          case 0x80..<0x800: utf8 += 2
          // A surrogate pair is 4 bytes, counted on its second half so a cut never splits it.
          case 0xD800..<0xDC00: break
          case 0xDC00..<0xE000: utf8 += 4
          default: utf8 += 3
          }
          index += 1
        }
      }
      return index
    }

    func scrollToBottom(_ view: UITextView, animated: Bool) {
      let length = view.textStorage.length
      guard length > 0 else { return }
      view.layoutManager.ensureLayout(forCharacterRange: NSRange(location: max(0, length - 1), length: 1))
      view.layoutIfNeeded()
      let bottom = view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
      let y = max(-view.adjustedContentInset.top, bottom)
      view.setContentOffset(CGPoint(x: 0, y: y), animated: animated)
    }

    private func firstVisibleCharacter(in view: UITextView) -> Int? {
      let point = CGPoint(x: view.textContainerInset.left, y: view.contentOffset.y + view.adjustedContentInset.top - view.textContainerInset.top)
      let glyph = view.layoutManager.glyphIndex(for: point, in: view.textContainer)
      return view.layoutManager.characterIndexForGlyph(at: glyph)
    }

    /// Where the line holding `index` starts, in the text container.
    private func lineTop(ofCharacter index: Int, in view: UITextView) -> CGFloat {
      let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
      return view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer).minY
    }

    private func scroll(_ view: UITextView, toCharacter index: Int) {
      guard index >= 0 else { return }
      let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
      let rect = view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
      view.layoutIfNeeded()
      let y = rect.minY + view.textContainerInset.top - view.adjustedContentInset.top
      view.setContentOffset(CGPoint(x: 0, y: max(-view.adjustedContentInset.top, y)), animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      // Only the reader's own scrolling changes whether we follow.
      guard scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else { return }
      let distance = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
        - scrollView.bounds.height - scrollView.contentOffset.y
      let following = distance < 32
      guard following != isFollowing else { return }
      isFollowing = following
      let report = onFollowingChanged
      DispatchQueue.main.async { report?(following) }
    }
  }
}
