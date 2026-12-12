# `OpenCode/Composer`: Prompt Composer, Attachments, Dictation, Model Picker & Requests

Spec: [docs/composer.md](../../docs/composer.md).

## What lives here

- **Text input & morph:** `ComposerTextInput.swift` (UIKit `UITextView` responder + paste/keyboard integration), `ComposerSwipe.swift` (the composer's swipe rules and drag ownership), `ComposerSendTransition.swift` (the send's text and image flight into its bubble, `SendLandingProbe`), `ComposerMorph.swift`, `ComposerPersistence.swift` (drafts, attachments and outbox prompts kept across termination).
- **The composer's views live with the session screen:** `Session/SessionView+Composer.swift`, `+ComposerControls`, `+ModelPicker`, `+Attachments`, `+PhotoSheet`, `Session/ComposerViews.swift` and `Session/DictationViews.swift`; the reducer side is `Session/SessionFeature+Send.swift` and its siblings.
- **Outbox, steering & queue:** `PromptOutbox.swift`, `UndeliveredPrompts.swift`, `QueuedMessagesSheet.swift`.
- **Pending requests (permissions & forms):** `FormModels.swift`, `RequestAnswer.swift`, `RequestDockView.swift`, `RequestReviewView.swift`.
- **Dictation:** `DictationClient.swift` (client, engine, reducer), `LiveDictation.swift` (one press at a time), `DictationAudio.swift` (the audio session, its adaptive hold and `LiveCapture`), `MicPressGesture.swift`.
- **Attachments, camera, paste, location & Plus menu:** `AttachmentMenu.swift`, `AttachmentPicker.swift`, `AttachmentFileType.swift` (shared with `OpenCodeShare`), `AttachmentCameraView.swift`, `AttachmentCameraLenses.swift`, `ComposerFileAttachment.swift`, `ComposerFileImport.swift`, `ComposerImageImport.swift`, `FileAttachmentViews.swift`, `InlinePhotoSelection.swift`, `PastedText.swift`, `PastedTextViews.swift`, `SharedLocation.swift`, `PlusMenu/` (`PhotoFlight.swift`, `PhotoLibraryClient.swift`, `PlusPhotoSheet.swift`, `PlusCameraSurface.swift`, `PhotoReturnTrace.swift`, `RecentPhotoPeek.swift`).
- **Model picker (`ModelPicker/`):** `ModelPickerSections.swift`, `ModelVisibility.swift`, `ModelPickerShared.swift`, `ModelPickerTunables.swift`, `ModelListEmptyState.swift`, `ModelDisplayNames.swift`, `ModelLevelScale.swift`, `OnePickerTunables.swift`, `OnePickerSimulation.swift`, `OnePickerController.swift`, `OnePickerChip.swift`, `OnePickerListView.swift`, `OnePickerSurface.swift`.
- **Does not belong here:** Draft project/folder browser (`Session/`), Share Extension UI (`OpenCodeShare/`), or V2 transport (`Server/`).

## Canonical primitives (reuse, don't duplicate)

- **Image downscaling & EXIF stripping:** `SharedImageEncoder` (`System/Share/SharedImageEncoder.swift`, max 1568 px, JPEG 0.8) and `ComposerImageImport.swift` share the same encoding rules.
- **File MIME & UTType classification:** `AttachmentFileType.swift` is compiled into both `OpenCode` and `OpenCodeShare` — keep it `Foundation`/`UniformTypeIdentifiers`-only and reuse it for all attachment typing.
- **Outbox & client-minted IDs:** `PromptOutbox.swift` mints deterministic client IDs (`newSessionID`, message IDs) and sends under `RetryPolicy.send`; `UndeliveredPrompts.swift` retains failed sends across screen reopens so user input is never silently dropped.

## Invariants & traps

- **Questions are V2 forms:** Server questions arrive and are answered through `/api/form` (`FormModels.swift`, `RequestAnswer.swift`), cancelled with `DELETE`. Never re-introduce legacy question endpoints.
- **Ambiguous inbox PATCH:** When replying to a permission or form request, an ambiguous `PATCH` failure must read the inbox to verify settlement; HTTP 409 is never success.
- **Dictation audio:** Never `.allowBluetoothHFP` and never touch `AVAudioSession` before a press (`prepare()` only loads the model). Hold durations are `composer.dictationAudio.*` Tunables; the reducer reports how a press ended (`DictationClient.ends`) and when the composer moves on (`releaseHold`). A call starts only after `releaseHold(.call)` returns while dictation `holdsAudio`; session changes stay on `DictationAudio`'s serial queue. Voice call audio (`VoiceAudioClient.swift`, `VoiceAudioEngine.swift`, `VoiceCallSounds.swift`) is never changed for dictation.
- **Haptics:** Docking a new pending request on the top screen (when not in a voice call) plays `.attention`; answering a request plays `.success` once (not `.tap` + `.success`); cancelling dictation plays `.cancel`.

## Verification

- Unit: `SendOutboxTests`, `RequestReviewTests`, `RequestAnswerTests`, `DictationInputTests`, `DictationHoldTrackerTests`, `LiveDictationTests`, `DictationAudioTests`, `DictationHoldReportingTests`, `ModelPickerTests`, `FileAttachmentTests`, `ComposerItemProviderLoaderTests`, `InlinePhotoSelectionTests`, `PhotoFlightTests`, `AttachmentMenuPressTests`, `AttachmentCameraLensTests`, `AttachmentCameraControlsRenderTests`, `PastedTextTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area composer`.
