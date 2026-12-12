import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization

extension SessionFeature.State.DraftState {
  nonisolated var isEmpty: Bool {
    text.isEmpty && attachments.isEmpty && files.isEmpty && location == nil && undoSnapshot == nil
  }
}

extension SharedComposerDraft {
  nonisolated init(composer: SessionFeature.State.DraftState, projectID: String? = nil) {
    self.init(
      text: composer.text,
      attachments: composer.attachments,
      files: [],
      parkedFiles: composer.files,
      location: composer.location,
      chips: composer.chips,
      projectID: projectID
    )
  }

  nonisolated init(restored: RestoredComposerDraft) {
    self.init(
      composer: restored.draft,
      projectID: restored.project?.id
    )
  }

  nonisolated var draftState: SessionFeature.State.DraftState {
    SessionFeature.State.DraftState(
      text: text,
      attachments: attachments,
      files: parkedFiles,
      location: location,
      chips: chips
    )
  }
}

nonisolated struct RestoredComposerDraft: Equatable, Sendable {
  var project: OpenCodeProject?
  var draft: SessionFeature.State.DraftState
  var updatedAt: Date
}

nonisolated struct RestoredOutboxEntry: Equatable, Sendable {
  var serverID: String
  var sessionID: String?
  var draftID: String?
  var directory: String?
  var newSessionID: String
  var createdSession: OpenCodeSession?
  var pending: SessionFeature.PendingPrompt
  var isHeld: Bool
  var backgroundKey: String?
  var updatedAt: Date
}

nonisolated struct PersistedComposerState: Codable, Equatable, Sendable {
  static let currentVersion = 1
  static let stalenessInterval: TimeInterval = 30 * 24 * 60 * 60

  struct AttachmentRecord: Codable, Equatable, Sendable {
    var id: UUID, mime: String, name: String?, mediaHash: String?, byteCount: Int64?
    var hasPastedText: Bool, pasted: PastedTextSummary?, videoDuration: TimeInterval?

    var localVideoAssetIdentifier: String?

    init(_ attachment: OpenCodeOutgoingAttachment) {
      id = attachment.id; mime = attachment.mime; name = attachment.name
      mediaHash = attachment.mediaHash; byteCount = attachment.byteCount
      hasPastedText = attachment.pastedText != nil; pasted = attachment.pasted
      videoDuration = attachment.videoDuration
      localVideoAssetIdentifier = attachment.localVideoAssetIdentifier
    }
  }

  struct UploadedFileRecord: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var mime: String
    var size: Int64
    var uploadedPath: String

    init?(_ file: ComposerFileAttachment) {
      guard case let .uploaded(path) = file.status else { return nil }
      id = file.id
      name = file.name
      mime = file.mime
      size = file.size
      uploadedPath = path
    }
  }

  struct DraftRecord: Codable, Equatable, Sendable {
    var serverID: String
    var sessionID: String?
    var project: OpenCodeProject?
    var text: String
    var attachments: [AttachmentRecord]
    var files: [UploadedFileRecord] = []
    var location: SharedLocation?
    var chips: [ComposerAutocompleteChip] = []
    var undoSnapshot: SessionFeature.State.UndoSnapshot? = nil
    var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
      case serverID, sessionID, project, text, attachments, files, location, chips, undoSnapshot, updatedAt
    }

    init(
      serverID: String,
      sessionID: String?,
      project: OpenCodeProject? = nil,
      text: String,
      attachments: [AttachmentRecord],
      files: [UploadedFileRecord] = [],
      location: SharedLocation? = nil,
      chips: [ComposerAutocompleteChip] = [],
      undoSnapshot: SessionFeature.State.UndoSnapshot? = nil,
      updatedAt: Date
    ) {
      self.serverID = serverID
      self.sessionID = sessionID
      self.project = project
      self.text = text
      self.attachments = attachments
      self.files = files
      self.location = location
      self.chips = chips
      self.undoSnapshot = undoSnapshot
      self.updatedAt = updatedAt
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      serverID = try container.decode(String.self, forKey: .serverID)
      sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
      project = try container.decodeIfPresent(OpenCodeProject.self, forKey: .project)
      text = try container.decode(String.self, forKey: .text)
      attachments = try container.decode([AttachmentRecord].self, forKey: .attachments)
      files = try container.decodeIfPresent([UploadedFileRecord].self, forKey: .files) ?? []
      location = try container.decodeIfPresent(SharedLocation.self, forKey: .location)
      chips = try container.decodeIfPresent([ComposerAutocompleteChip].self, forKey: .chips) ?? []
      undoSnapshot = try container.decodeIfPresent(SessionFeature.State.UndoSnapshot.self, forKey: .undoSnapshot)
      updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    var hasPersistedContent: Bool {
      !text.isEmpty || !attachments.isEmpty || !files.isEmpty || location != nil || undoSnapshot != nil
    }
  }

  struct PendingPromptRecord: Codable, Equatable, Sendable {
    var messageID: String
    var text: String
    var attachments: [AttachmentRecord]
    var files: [UploadedFileRecord]
    var wasRunning: Bool
    var delivery: OpenCodeDelivery
    var requestEpoch: Int
    var model: OpenCodeModelRef?
    var page: PageShareRequest?
    var mentions: OpenCodeAutocompleteMentions?
    var chips: [ComposerAutocompleteChip] = []

    private enum CodingKeys: String, CodingKey {
      case messageID, text, attachments, files, wasRunning, delivery, requestEpoch, model, page, mentions, chips
    }

    init(
      messageID: String,
      text: String,
      attachments: [AttachmentRecord],
      files: [UploadedFileRecord],
      wasRunning: Bool,
      delivery: OpenCodeDelivery,
      requestEpoch: Int,
      model: OpenCodeModelRef?,
      page: PageShareRequest?,
      mentions: OpenCodeAutocompleteMentions? = nil,
      chips: [ComposerAutocompleteChip] = []
    ) {
      self.messageID = messageID
      self.text = text
      self.attachments = attachments
      self.files = files
      self.wasRunning = wasRunning
      self.delivery = delivery
      self.requestEpoch = requestEpoch
      self.model = model
      self.page = page
      self.mentions = mentions
      self.chips = chips
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      messageID = try container.decode(String.self, forKey: .messageID)
      text = try container.decode(String.self, forKey: .text)
      attachments = try container.decode([AttachmentRecord].self, forKey: .attachments)
      files = try container.decode([UploadedFileRecord].self, forKey: .files)
      wasRunning = try container.decode(Bool.self, forKey: .wasRunning)
      delivery = try container.decode(OpenCodeDelivery.self, forKey: .delivery)
      requestEpoch = try container.decode(Int.self, forKey: .requestEpoch)
      model = try container.decodeIfPresent(OpenCodeModelRef.self, forKey: .model)
      page = try container.decodeIfPresent(PageShareRequest.self, forKey: .page)
      mentions = try container.decodeIfPresent(OpenCodeAutocompleteMentions.self, forKey: .mentions)
      chips = try container.decodeIfPresent([ComposerAutocompleteChip].self, forKey: .chips) ?? []
    }
  }

  struct OutboxRecord: Codable, Equatable, Sendable {
    var serverID: String
    var sessionID: String?
    var draftID: String?
    var directory: String?
    var newSessionID: String
    var createdSession: OpenCodeSession?
    var pending: PendingPromptRecord
    var isHeld: Bool
    var backgroundKey: String?
    var updatedAt: Date
  }

  struct UndeliveredRecord: Codable, Equatable, Sendable {
    var serverID: String
    var sessionID: String?
    var pending: PendingPromptRecord
    var reason: String
    var updatedAt: Date
  }

  var version = Self.currentVersion
  var drafts: [DraftRecord] = []
  var outbox: [OutboxRecord] = []
  var undelivered: [UndeliveredRecord] = []
  /// Optional so files written before it existed still decode.
  var sessionStates: [SessionStateRecord]?

  var isEmpty: Bool {
    !drafts.contains(where: \.hasPersistedContent) && outbox.isEmpty && undelivered.isEmpty && (sessionStates ?? []).isEmpty
  }

  var referencedAttachmentIDs: Set<UUID> {
    var ids = Set<UUID>()
    for draft in drafts where draft.hasPersistedContent {
      for attachment in draft.attachments { ids.insert(attachment.id) }
    }
    for item in outbox {
      for attachment in item.pending.attachments { ids.insert(attachment.id) }
    }
    for item in undelivered {
      for attachment in item.pending.attachments { ids.insert(attachment.id) }
    }
    return ids
  }

  mutating func pruneStale(at now: Date) -> Bool {
    guard version == Self.currentVersion else {
      self = Self()
      return true
    }
    let cutoff = now.addingTimeInterval(-Self.stalenessInterval)
    let hadStale = drafts.contains { $0.updatedAt < cutoff }
      || outbox.contains { $0.updatedAt < cutoff }
      || undelivered.contains { $0.updatedAt < cutoff }
      || (sessionStates ?? []).contains { $0.updatedAt < cutoff }
    guard hadStale else { return false }
    drafts.removeAll { $0.updatedAt < cutoff }
    sessionStates?.removeAll { $0.updatedAt < cutoff }
    outbox.removeAll { $0.updatedAt < cutoff }
    undelivered.removeAll { $0.updatedAt < cutoff }
    return true
  }
}
