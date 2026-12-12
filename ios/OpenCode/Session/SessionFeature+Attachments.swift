import ComposableArchitecture
import Foundation
extension SessionFeature {

  private func appendAttachments(_ attachments: [OpenCodeOutgoingAttachment], to state: inout State, haptic: Bool = true) -> Effect<Action> {
    guard !attachments.isEmpty else { return .none }
    if var parked = state.parkedComposer {
      parked.attachments.append(contentsOf: attachments)
      state.parkedComposer = parked
      return .none
    }
    guard state.takesPasteAttachments else { return .none }
    state.pendingAttachments.append(contentsOf: attachments)
    if haptic { haptics.play(.selection) }
    return .none
  }

  /// Attachments, uploads, and Location.
  func reduceAttachments(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case let .composerAttachments(.attachmentAdded(attachment)):
      return appendAttachments([attachment], to: &state)

    case let .composerAttachments(.attachmentLanded(attachment)):
      return appendAttachments([attachment], to: &state, haptic: false)

    case let .composerAttachments(.drawingAdded(attachment, identity)):
      guard state.taskIdentity == identity, state.takesPasteAttachments else { return .none }
      return appendAttachments([attachment], to: &state)

    case .composerAttachments(.attachmentRemoved),
         .composerAttachments(.locationTapped),
         .composerAttachments(.locationResponse(.failure)),
         .composerAttachments(.locationRemoved),
         .composerAttachments(.locationErrorDismissed),
         .composerAttachments(.locationSettingsTapped):
      return .none

    case let .composerAttachments(.filesStaged(files)):
      var effects: [Effect<Action>] = []
      var staged = false
      for file in files {
        // Like desktop, media the model reads natively travels inline.
        if file.mime == AttachmentFileType.pdfMime, file.size <= AttachmentFileType.maxInlineBytes,
           state.currentModelReads("pdf") {
          effects.append(
            ComposerAttachmentsFeature.readInlineFile(file)
              .map(Action.composerAttachments)
          )
          continue
        }
        if var parked = state.parkedComposer {
          parked.files.append(ComposerFileAttachment(file))
          state.parkedComposer = parked
        } else {
          state.pendingFiles.append(ComposerFileAttachment(file))
        }
        effects.append(upload(file.id, in: &state))
        staged = true
      }
      // An inline file ticks as `attachmentAdded` when its bytes are read.
      if staged { haptics.play(.selection) }
      return .merge(effects)

    case .composerAttachments(.queuedUploadsStarted):
      let ids = state.unstartedUploadIDs
      state.unstartedUploadIDs = []
      return .merge(ids.map { upload($0, in: &state) })

    case let .composerAttachments(.fileUploadProgress(id, sent)):
      updateFile(id, in: &state) { file in
        guard file.isUploading else { return }
        file.status = .uploading(sent: sent)
      }
      return .none

    case let .composerAttachments(.fileUploadFinished(id, .success(path))):
      updateFile(id, in: &state) { $0.status = .uploaded(path: path) }
      return sendIfUploadsFinished(&state)

    case let .composerAttachments(.fileUploadFinished(id, .failure(error))):
      if error.isUnsupported {
        let serverID = state.server.persistenceID
        state.$uploadUnsupportedServerIDs.withLock { _ = $0.insert(serverID) }
      }
      updateFile(id, in: &state) { file in
        file.status = .failed(error.isUnsupported ? "Server doesn’t support files" : "Couldn’t upload")
      }
      if state.pendingFiles.contains(where: { $0.id == id })
          || state.parkedComposer?.files.contains(where: { $0.id == id }) == true {
        state.sendAfterUploads = nil
        forgetSharedSend(&state)
      }
      haptics.play(.error)
      return .none

    case let .composerAttachments(.fileRetryTapped(id)):
      guard state.supportsFileUploads,
            let file = (state.pendingFiles + (state.parkedComposer?.files ?? [])).first(where: { $0.id == id }),
            file.isFailed else { return .none }
      haptics.play(.tap)
      return upload(id, in: &state)

    case .composerAttachments(.locationResponse(.success)):
      // Asked for the message: it waits there while the bar answers.
      if state.parkedComposer != nil, let found = state.pendingLocation {
        state.parkedComposer?.location = found
        state.pendingLocation = nil
      }
      return .none

    case let .composerAttachments(.fileRemoved(id)):
      guard let index = state.pendingFiles.firstIndex(where: { $0.id == id }) else { return .none }
      let file = state.pendingFiles.remove(at: index)
      return .merge(
        ComposerAttachmentsFeature.cancelUpload(id, discardURL: file.localURL)
          .map(Action.composerAttachments),
        sendIfUploadsFinished(&state)
      )

    default:
      passes = true
      return .none
    }
  }
}
