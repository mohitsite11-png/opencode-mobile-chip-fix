import ComposableArchitecture
import Foundation

extension SessionFeature.State {
  /// The run error whose line offers its action: the newest turn's, while
  /// nothing runs or waits to send. Prompting again (or anything newer in the
  /// turn) leaves the line as a quiet record.
  var actionableRunErrorID: String? {
    guard session != nil, !isRunning, failedSends.isEmpty, queuedInputs.isEmpty, session?.revertMessageID == nil else { return nil }
    let start = items.lastIndex(where: Self.isUserItem).map { $0 + 1 } ?? items.startIndex
    var found: String?
    for item in items[start...] {
      switch item {
      case let .runError(id, error):
        // The idle message repeats its step's error: the step's is the row.
        if found == nil, !error.isStop { found = id }
      case .assistantMarkdown, .tool, .compaction, .modelSwitch:
        // The turn went on after the error.
        if found != nil { return nil }
      default:
        continue
      }
    }
    return found
  }

  /// The actions the actionable run error's line and hold menu offer, its own first.
  var actionableRunErrorActions: [OpenCodeRunError.Action] {
    guard let id = actionableRunErrorID,
          case let .runError(_, error)? = items.last(where: { $0.id == id }) else { return [] }
    return runErrorActions(error)
  }

  /// The actions a run error's line and its hold menu offer now, its own first.
  func runErrorActions(_ error: OpenCodeRunError) -> [OpenCodeRunError.Action] {
    error.actions.filter { $0 != .edit || editableLastMessage != nil }
  }

  /// The last message the reader sent, when Edit can put it back in the
  /// composer whole: its words only (an image or file couldn't come back).
  var editableLastMessage: (id: String, text: String)? {
    guard let index = items.lastIndex(where: Self.isUserItem) else { return nil }
    // An agent's message (a call's delegation, another session's) isn't the reader's to edit.
    guard case let .userText(id, text, source) = items[index], source == nil, VoiceHandoff.parse(text) == nil,
          !optimisticPromptIDs.contains(id) else { return nil }
    let attached = items.contains { item in
      switch item {
      case let .userImages(itemID, _): itemID == "\(id)-images"
      case let .userFiles(itemID, _): itemID == "\(id)-files"
      default: false
      }
    }
    return attached ? nil : (id, text)
  }

  /// Rebuilds one of the reader's delivered prompts (`messageID`) with its
  /// text, images, pasted text cards, and uploaded file references so Revert
  /// to Here can put the whole message back in the composer. Returns `nil` when
  /// the message includes an inline binary file whose bytes aren't retained.
  func restoredPrompt(for messageID: String, uuid: UUIDGenerator) -> SessionFeature.PendingPrompt? {
    guard !optimisticPromptIDs.contains(messageID) else { return nil }
    let visibleSlice: ArraySlice<OpenCodeTranscriptItem>
    if let boundary = session?.revertMessageID,
       let boundaryIndex = items.firstIndex(where: { Self.item($0, startsMessage: boundary) }) {
      visibleSlice = items[..<boundaryIndex]
    } else {
      visibleSlice = items[...]
    }
    var matched = false
    var text = ""
    var images: [OpenCodeImageAttachment] = []
    var files: [OpenCodeTranscriptFile] = []
    var source: OpenCodePromptSource?
    for item in visibleSlice where TranscriptEntry.promptID(for: item) == messageID {
      matched = true
      switch item {
      case let .userText(_, value, origin):
        text = value
        source = origin
      case let .userImages(_, value):
        images = value
      case let .userFiles(_, value):
        files = value
      default:
        return nil
      }
    }
    guard matched, source == nil, VoiceHandoff.parse(text) == nil else { return nil }
    @Dependency(\.mediaReferenceClient) var mediaReferences
    var attachments: [OpenCodeOutgoingAttachment] = []
    for image in images {
      guard !image.isUnavailable else { return nil }
      let data = image.data.isEmpty
        ? (image.mediaHash.flatMap { mediaReferences.cachedData($0) } ?? Data())
        : image.data
      guard !data.isEmpty || image.mediaHash != nil else { return nil }
      attachments.append(
        OpenCodeOutgoingAttachment(
          id: uuid(),
          data: data,
          mime: image.mime ?? Self.imageMIME(for: data),
          name: image.name,
          mediaHash: image.mediaHash,
          byteCount: image.byteCount
        )
      )
    }
    var composerFiles: [ComposerFileAttachment] = []
    for file in files {
      guard !file.isUnavailable else { return nil }
      if let pasted = file.text {
        var attachment = PastedText.attachment(pasted, id: uuid())
        attachment.mediaHash = file.mediaHash
        attachments.append(attachment)
      } else if let path = file.path {
        composerFiles.append(
          ComposerFileAttachment(
            id: uuid(),
            uploaded: OpenCodeFileReference(name: file.name, mime: file.mime, path: path)
          )
        )
      } else if let mediaHash = file.mediaHash {
        let data = mediaReferences.cachedData(mediaHash) ?? Data()
        if !data.isEmpty, let pasted = PastedText.text(mime: file.mime, data: data) {
          var attachment = PastedText.attachment(pasted, id: uuid())
          attachment.mediaHash = mediaHash
          attachments.append(attachment)
        } else {
          attachments.append(
            OpenCodeOutgoingAttachment(
              id: uuid(),
              data: data,
              mime: file.mime,
              name: file.name,
              mediaHash: mediaHash,
              byteCount: file.byteCount
            )
          )
        }
      } else {
        return nil
      }
    }
    return SessionFeature.PendingPrompt(
      messageID: messageID,
      text: text,
      attachments: attachments,
      files: composerFiles,
      requestEpoch: 0
    )
  }

  /// What the transcript shows: everything before a staged undo, then one
  /// quiet row offering Redo.
  func hidingUndone(_ items: [OpenCodeTranscriptItem]) -> [OpenCodeTranscriptItem] {
    guard let boundary = session?.revertMessageID,
          let index = items.firstIndex(where: { Self.item($0, startsMessage: boundary) }) else { return items }
    let hidden = items[index...].filter { if case .userText = $0 { true } else { false } }.count
    return Array(items[..<index]) + [.undone(id: "undone-\(boundary)", messages: max(1, hidden))]
  }

  /// A new prompt, plain or command, ends any staged revert still in flight.
  mutating func settleRevertForNewPrompt() -> Effect<SessionFeature.Action> {
    isUndoingLastMessage = false
    dropUndone()
    return .cancel(id: SessionFeature.CancelID.revert)
  }

  /// A new prompt makes an undo final: the server drops what it hid.
  mutating func dropUndone() {
    undoSnapshot = nil
    guard let boundary = session?.revertMessageID else { return }
    if let index = items.firstIndex(where: { Self.item($0, startsMessage: boundary) }) {
      items.removeSubrange(index...)
      syncShellToolStatuses()
    }
    setRevertMessageID(nil)
  }

  private static func item(_ item: OpenCodeTranscriptItem, startsMessage messageID: String) -> Bool {
    item.startsMessage(messageID)
  }

  private static func isUserItem(_ item: OpenCodeTranscriptItem) -> Bool {
    switch item {
    case .userText, .userImages, .userFiles: true
    default: false
    }
  }

  private static func imageMIME(for data: Data) -> String {
    let bytes = Array(data.prefix(12))
    if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
    if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
    if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
    if bytes.count >= 12, bytes.starts(with: [0x52, 0x49, 0x46, 0x46]), Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
      return "image/webp"
    }
    return "image/jpeg"
  }
}

nonisolated extension OpenCodeTranscriptItem {
  /// One of the rows a user message `messageID` starts with: where a staged
  /// undo's hidden rows begin (`hidingUndone`, `SessionMediaIndex`).
  func startsMessage(_ messageID: String) -> Bool {
    switch self {
    case let .userText(id, _, _): id == messageID
    case let .userImages(id, _): id == "\(messageID)-images"
    case let .userFiles(id, _): id == "\(messageID)-files"
    default: false
    }
  }
}
