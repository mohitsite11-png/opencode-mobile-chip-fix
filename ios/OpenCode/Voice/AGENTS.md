# `OpenCode/Voice`: Voice Calls (GPT-Live WebRTC & Realtime)

Specs: [docs/voice.md](../../docs/voice.md), [docs/voice-gpt-live.md](../../docs/voice-gpt-live.md), [docs/voice-resume.md](../../docs/voice-resume.md).

## What lives here

- **Call reducer & UI:** `VoiceFeature.swift`, `VoiceView.swift`, `FloatingCall.swift`, `CallVoice.swift`, `VoiceTimeline.swift`.
- **Live (WebRTC) & Realtime transports:** `LiveClient.swift`, `LiveProtocol.swift`, `LiveRTC.swift`, `RealtimeClient.swift`, `RealtimeProtocol.swift`, `VoiceCallClient.swift`.
- **Call routes & Server Voice (calls a server brokers on its own keys, on for everyone):** `VoiceRoute.swift` (the precedence table, and `VoiceBroker`, the one place that resolves Settings › Voice › Voice Provider into the server that brokers a call), `VoiceProvider.swift` (each provider's state, Automatic's order, and a failed call's sentence and fix), `VoiceProviderViews.swift` (provider tiles, status, the failure card and their Tunables), `VoiceFeature+Start.swift` (starting a call on its route), `VoiceAIConsent.swift` (the App Store build's once-per-provider consent sheet before a call), `ServerVoiceClient.swift` (the server's voice routes and model list, and the stored `VoiceServerChoice`) and `VoiceBrokerTransport.swift` (sessions the server brokers on its own key).
- **Turn-taking, delegation & workspace tools:** `VoiceTurnTaking.swift`, `VoiceTranscript.swift`, `VoiceDelegator.swift`, `VoiceDelegatorWorkspace.swift`, `VoiceDelegatorChoice.swift`, `VoiceSessionDelegator.swift`, `VoiceFeature+SessionDelegator.swift`, `VoiceAppState.swift` (Developer Mode screenshots: the capture client and app state), `VoiceWorkClient.swift`, `VoiceQuietGate.swift`, `VoiceSessionBoard.swift`, `VoiceUplinkWatch.swift`.
- **Audio, sensors, haptics & call logs:** `VoiceAudioClient.swift` (the client, levels, PCM, playback scheduling), `VoiceAudioEngine.swift` (the session and engine), `VoiceCallSounds.swift` (cue scheduling), `VoiceCallCues.swift` (Wisp's bundled cues in `Sounds/`, packs, tool mapping), `VoiceAudioQuality.swift`, `ObjCExceptionCatcher.h`, `ObjCExceptionCatcher.m`, `RaiseToEar.swift`, `ScreenAwakeClient.swift`, `VoiceHapticDesign.swift`, `VoiceHapticEngine.swift`, `VoiceCallLog.swift`, `VoiceCallLogging.swift`, `VoiceCallLogView.swift`.
- **Call client tools & rows (experimental):** `VoiceCallRows.swift` (composer-glass rows and `VoiceCallRowsPanel`), `VoiceCallStatusCapsule.swift` (the call's Reconnecting / Call failed pill above the composer, and its Retry / Dismiss menu), `VoiceScreenRequestFeature.swift` and `VoiceScreenRequestCard.swift` (Share Screen with Agents), `VoiceOpenLinkFeature.swift` and `VoiceOpenLinkCard.swift` (Open Links from Calls), `VoiceCallAudio.swift` (`CallAudioPlayer` on the call's engine, ducking, the `callAudio` client), `VoiceCallAudioFeature.swift`, and `VoiceCallAudioRow.swift` (Audio in Calls).
- **DotScope & voice lab hooks:** `DotScopeView.swift`, `DotScopeSimulation.swift`, `DotScopeBeamField.swift` (lights the grid on the GPU), `DotScopeShaders.metal`, `VoiceLabDemo.swift`, `VoiceLabTriggers.swift`.
- **Does not belong here:** Live Activity widget extension UI (`System/LiveActivity/` and `OpenCodeWidgets/`).

## Canonical primitives (reuse, don't duplicate)

- **Shared Metal device:** `DotScopeView` uses `DotScopeMetalShared` (`Session/AgentActivity/AgentActivityGlyph.swift`).
- **Shared retry budget:** Multi-step voice delegator/workspace tools share a single `RetryBudget` (`Server/NetworkRetry.swift`) so tool chains cannot multiply retry storms.
- **Audio exception catching:** `AVFAudio` can throw Objective-C `NSException`s during route/engine changes; wrap risky `AVAudioEngine` operations with `ObjCExceptionCatcher` (exposed via `OpenCode/OpenCode-Bridging-Header.h`).

## Invariants & traps

- **No per-frame reducer actions:** Audio meters, `DotScopeSimulation`, and WebRTC stats run in plain objects at 60–120 Hz and send `VoiceFeature` only coarse semantic transitions.
- **`packages/voice-lab` source sync:** `packages/voice-lab/src/server/spec.ts` parses prompt templates, tool schemas, and `VoiceCallTiming` directly from `VoiceDelegator.swift`, `VoiceTranscript.swift`, `LiveProtocol.swift`, `RealtimeProtocol.swift`, `CallVoice.swift`, `VoiceCallClient.swift`, and `VoiceWorkClient.swift`. Keep constant/function signatures in those files compatible with `packages/voice-lab` (`bun test` in `packages/voice-lab`).
- **Voice haptics:** Follow `docs/voice.md` and `VoiceHapticDesign.swift`; while a call is active, pending-request dock `.attention` haptics are suppressed.

## Verification

- Unit: `VoiceFeatureTests`, `VoiceSessionDelegatorTests`, `VoiceLiveTests`, `VoiceRouteTests`, `ServerVoiceTests`, `VoiceServerPickerTests`, `VoiceProviderTests`, `VoiceTurnTakingTests`, `VoiceSessionToolsTests`, `VoiceHandoffParseTests`, `VoiceResumeTests`, `VoiceLatencyBudgetTests`, `VoiceHapticTests`, `AudioSessionHapticsTests`, `CallVoiceTests`, `DotScopeSimulationTests`, `FloatingCallModelTests`, `ScreenAwakeTests`.
- UI: `~/bin/mac-sim-lease -- scripts/test-tier.sh area voice`.
