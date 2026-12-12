import Foundation

nonisolated struct OpenCodePermissionRequest: Equatable, Identifiable, Decodable, Sendable {
  /// The tool call that asked, when a tool did.
  struct Source: Equatable, Decodable, Sendable {
    var messageID: String
    var id: String
  }

  var id: String
  var sessionID: String
  var action: String
  var resources: [String]
  var save: [String]?
  var metadata: [String: OpenCodeJSONValue]? = nil
  var source: Source? = nil

  /// An edit's unified diff (`metadata.files[0].patch`) and its file.
  var filePreview: (file: String, patch: String)? {
    guard case let .array(files)? = metadata?["files"],
          let first = files.first?.object,
          let patch = first["patch"]?.string?.nonEmpty else { return nil }
    return (first["file"]?.string ?? resources.first ?? "", patch)
  }
}

nonisolated enum OpenCodePermissionReply: String, Encodable, Equatable, Sendable {
  case once
  case always
  case reject
}

/// A question the agent asked through the question tool, as its transcript
/// row shows it. Pending questions arrive as forms.
nonisolated struct OpenCodePendingRequests: Equatable, Sendable {
  var permissions: [OpenCodePermissionRequest]
  var forms: [OpenCodeFormRequest] = []
}

/// Who sent a user-role message when an agent did rather than the person
/// at a keyboard: another session's agent (the internal plugin's cross-session
/// prompts carry `metadata["anomaly.session"].originSessionID`) or the parent
/// session's agent spawning a subagent. Voice delegations are told by their
/// text (`VoiceHandoff.parse`).
nonisolated struct OpenCodePendingInput: Equatable, Identifiable, Sendable {
  var id: String
  var text: String
  /// Compaction barriers queue like input but carry no prompt of their own.
  var isCompaction: Bool = false
  /// Synthetic instructions are not user prompts. Never show their
  /// model-facing text as a chat bubble: the transcript folds this notice
  /// into the active turn's Used N group, as it will once delivered.
  var notice: OpenCodeTranscriptItem? = nil
  var delivery: OpenCodeDelivery = .steer
  /// Path attachments from `metadata.attachments`; `text` excludes their reference lines.
  var files: [OpenCodeFileReference] = []
  /// Set when an agent sent it.
  var source: OpenCodePromptSource? = nil
  /// Inline files that aren't images: chips, and Pasted Text cards.
  var inlineFiles: [OpenCodeTranscriptFile] = []
  /// Attached images from the inbox payload (inline base64, `media:<hash>`, or unavailable placeholder).
  var images: [OpenCodeImageAttachment] = []
}

/// Client presentation for an admitted input. Local outgoing images take
/// precedence while in flight; otherwise inbox images are shown.
nonisolated struct OpenCodeQueuedInput: Equatable, Identifiable, Sendable {
  var input: OpenCodePendingInput
  var images: [OpenCodeImageAttachment]

  init(input: OpenCodePendingInput, images: [OpenCodeImageAttachment]? = nil) {
    self.input = input
    self.images = images ?? input.images
  }

  var id: String { input.id }
  var files: [OpenCodeFileReference] { input.files }
  var text: String { input.text }
  var isCompaction: Bool { input.isCompaction }
  var notice: OpenCodeTranscriptItem? { input.notice }
  var delivery: OpenCodeDelivery { input.delivery }
  /// A plain message waiting for the response to finish; everything else
  /// pending (steering, compaction, notices) shows in the transcript.
  var waitsInQueuedPill: Bool { !isCompaction && notice == nil && delivery == .queue }
}
