import ComposableArchitecture
import Foundation

extension SessionFeature {
  /// A send's words lead the draft (or follow it when reverting a turn), its
  /// attachments and files join the composer's; a shared location comes back
  /// as its card.
  func returnToComposer(
    _ pending: PendingPrompt,
    appendText: Bool = false,
    preferReturnedLocation: Bool = false,
    in state: inout State
  ) {
    func join(_ incoming: String, with existing: String) -> String {
      appendText
        ? SharedComposerDraft.joined(existing, incoming)
        : SharedComposerDraft.joined(incoming, existing)
    }
    state.applySessionComposer { composer in
      // Session chips went as `@session:<id>`: their titles come back.
      let text = ComposerAutocompleteDraftResolution.draftText(fromSent: pending.text, chips: pending.chips)
      if let shared = SharedLocation.parse(text) {
        composer.location = preferReturnedLocation ? shared.location : (composer.location ?? shared.location)
        composer.text = join(shared.remainder, with: composer.text)
      } else {
        composer.text = join(text, with: composer.text)
      }
      if appendText {
        composer.attachments.append(contentsOf: pending.attachments)
        composer.files.append(contentsOf: pending.files)
      } else {
        composer.attachments.insert(contentsOf: pending.attachments, at: 0)
        composer.files.insert(contentsOf: pending.files, at: 0)
      }
      let newChips = pending.chips.filter { chip in !composer.chips.contains(where: { $0.id == chip.id }) }
      composer.chips.insert(contentsOf: newChips, at: 0)
    }
    if !appendText { state.clearEditedUndoDraft() }
  }

  /// Stages a revert on the server before touching the transcript or composer,
  /// so a failure never leaves the transcript half-removed.
  func stageRevert(
    messageID: String,
    sessionID: String,
    restoring: PendingPrompt,
    into state: inout State
  ) -> Effect<Action> {
    state.isUndoingLastMessage = true
    let server = state.server
    return .run { [mediaReferences] send in
      do throws(OpenCodeClientError) {
        try await openCodeClient.stageRevert(server, sessionID, messageID)
        var hydrated = restoring
        for index in hydrated.attachments.indices {
          guard hydrated.attachments[index].data.isEmpty,
                let hash = hydrated.attachments[index].mediaHash else { continue }
          if case let .loaded(data) = await mediaReferences.load(server, hash: hash) {
            hydrated.attachments[index].data = data
            if hydrated.attachments[index].byteCount == nil {
              hydrated.attachments[index].byteCount = Int64(data.count)
            }
            if hydrated.attachments[index].pastedText == nil,
               let pasted = PastedText.text(mime: hydrated.attachments[index].mime, data: data) {
              hydrated.attachments[index].pastedText = pasted
              hydrated.attachments[index].pasted = PastedTextSummary(pasted)
            }
          }
        }
        await send(.messageReverted(sessionID: sessionID, messageID: messageID, restored: hydrated, nil))
      } catch {
        await send(.messageReverted(sessionID: sessionID, messageID: messageID, restored: restoring, error))
      }
    }
    .cancellable(id: CancelID.revert, cancelInFlight: true)
  }

  func reportRevertError(_ error: OpenCodeClientError, in state: inout State) -> Effect<Action> {
    haptics.play(.error)
    let details = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
    appendInfo(&state, details.isEmpty ? "Couldn’t revert" : "Couldn’t revert: \(details)")
    return .none
  }

  /// Puts a reverted message's text, location, images, pasted text cards, and
  /// file references back in the composer (appended after any existing draft)
  /// and focuses the field.
  func fillComposerDraft(_ pending: PendingPrompt, focus: Bool = true, in state: inout State) {
    state.clearUntouchedUndoDraft()
    let prior = state.sessionComposer
    returnToComposer(pending, appendText: true, preferReturnedLocation: true, in: &state)
    state.undoSnapshot = State.UndoSnapshot(
      restoredDraft: state.parkedComposer?.text ?? state.draft,
      priorDraft: prior.text,
      restoredLocation: state.sessionComposer.location,
      priorLocation: prior.location,
      attachmentIDs: Set(pending.attachments.map(\.id)),
      fileIDs: Set(pending.files.map(\.id))
    )
    if focus, state.parkedComposer == nil {
      state.composerFocusRequest += 1
    }
  }
}
