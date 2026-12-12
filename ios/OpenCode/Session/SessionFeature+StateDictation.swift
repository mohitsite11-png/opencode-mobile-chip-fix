import ComposableArchitecture
import Foundation

extension SessionFeature.State {
    var isDictating: Bool { dictation.isDictating }
    var isPreparingDictation: Bool { dictation.isPreparing }
    var isFinishingDictation: Bool { dictation.isFinishing }

    /// Recording, or finalizing its last words.
    var hasLiveDictation: Bool { dictation.hasLive }

    nonisolated static let raiseToTalkGrace: TimeInterval = DictationFeature.State.raiseToTalkGrace

    /// Raise to Talk never starts a call while the mic records or finalizes
    /// a message (held, locked, or tapped dictation, or an earlier one still
    /// finalizing to send), nor within `raiseToTalkGrace` after one ends.
    func dictationBlocksRaise(at now: @autoclosure () -> Date) -> Bool {
      dictation.blocksRaise(at: now)
    }

    /// Shows the words after what was typed: in the hold while the mic is
    /// held or locked, otherwise straight in the draft.
    mutating func showDictation(_ transcript: String) {
      if let text = dictation.show(transcript), text != draft {
        draft = text
        autocomplete.setCaret(offset: nil, draftLength: (text as NSString).length)
      }
    }

    /// The composer as typed, without the running recording's words.
    var composerWithoutDictation: DraftState {
      var composer = draftState
      if hasLiveDictation, dictationHold == nil {
        composer.text = String(dictationBase.dropLast(dictationBase.hasSuffix(" ") ? 1 : 0))
      }
      return composer
    }

    /// The typed text changed under a running recording (something shared,
    /// Catch Up's composer coming back): its words follow the new text.
    mutating func rebaseDictation(onto typed: String) {
      if let text = dictation.rebase(onto: typed, draft: draft) { draft = text }
    }

    var carriedDictation: CarriedDictation? {
      guard hasLiveDictation || sendingDictation != nil else { return nil }
      return CarriedDictation(
        phase: dictationPhase, recording: dictationRecording, press: dictationPress, hold: dictationHold,
        transcript: dictation.transcript(in: draft), sending: sendingDictation,
        isAnswer: isAnsweringRequest && hasLiveDictation
      )
    }

    /// Text typed into the composer by the app (a failed send coming back,
    /// a setup prompt): a running recording's words follow it.
    mutating func setTyped(_ text: String) {
      if hasLiveDictation { rebaseDictation(onto: text) } else { draft = text }
    }

    /// Text the app adds (What’s New’s Try It) below what's already
    /// typed, never over it, and once: a repeat tap finds it there. Words a
    /// running recording is writing stay as they are.
    mutating func typeBelow(_ text: String) {
      let added = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if draft.isEmpty {
        setTyped(text)
      } else if !hasLiveDictation, !added.isEmpty, !draft.contains(added) {
        draft = SharedComposerDraft.joined(draft, text)
      }
    }

    /// Words that won't be sent after all land in this composer, after
    /// what's there, with their attachments.
    mutating func keepAsDraft(_ kept: DraftState) {
      applySessionComposer { $0.append(kept) }
      if parkedComposer == nil { clearEditedUndoDraft() }
    }

    /// Takes over a recording from the screen this one replaces. Its words
    /// follow this composer's text; what was typed there stays there. A held
    /// mic carries on locked, so only Send sends it. A send asked for on the
    /// other screen lands here as a draft instead of going to a session the
    /// user didn't send in.
    mutating func adoptDictation(_ carried: CarriedDictation) {
      dictationRecording = carried.recording
      dictationPress = carried.press
      sendingDictation = carried.sending
      guard carried.phase != .idle else { return }
      if carried.isAnswer {
        // An answer's words never land in another session: the mic stops
        // when this screen's task starts.
        discardedDictation = .init(recording: carried.recording, press: carried.press)
        dictationRecording += 1
        return
      }
      // A message's recording is never an answer: the request waits for it.
      if isAnsweringRequest { endAnswering() }
      if case .finishing(send: .some) = carried.phase {
        dictationPhase = .finishing(send: nil)
      } else {
        dictationPhase = carried.phase
      }
      dictationBase = DictationFeature.State.base(after: draft)
      if var hold = carried.hold {
        if !hold.isLocked {
          hold.isLocked = true
          hold.armed = nil
        }
        hold.text = draft
        dictationHold = hold
      }
      showDictation(carried.transcript)
    }

    /// A dictated message on its way to Send: a request arriving meanwhile
    /// waits for it, so the words never become an answer or a denial.
    var dictationSendPending: Bool {
      get { dictation.sendPending }
      set { dictation.sendPending = newValue }
    }
    /// An answer's recording carried here from the screen it answered on,
    /// to stop as this screen's task starts.
    var discardedDictation: DiscardedDictation? {
      get { dictation.discarded }
      set { dictation.discarded = newValue }
    }
}
