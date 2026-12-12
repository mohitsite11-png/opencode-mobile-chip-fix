import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
extension RaiseToTalkTests {
  @Test func setAtEarBeforeRunningIsNotLost() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let clock = TestClock()
    let engine = VoiceAudioEngine(atEar: false, demo: false, clock: clock, session: fake)
    // Arrives before `engine.start()` sets `running = true`.
    await engine.setAtEar(true)
    let audio = try await engine.start()
    await audio.enqueue(Data([1, 2]), nil)

    #expect(fake.events == [
      .setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .mixWithOthers]),
      .setActive(true),
      .overrideOutputAudioPort(.none),
      .playbackStarted,
      .playbackEnqueued(bytes: 2),
    ])
    #expect(!fake.events.contains(.overrideOutputAudioPort(.speaker)))
    await audio.stop()

    // Also verify end-to-end through SessionFeature (.raisedToEar -> .start)
    // that the start config carries `isAtEar == true`.
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let startedAtEar = LockIsolated<[Bool]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
      $0.realtimePreflight.verify = { _, _ in }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, config in
        startedAtEar.withValue { $0.append(config.isAtEar) }
        return AsyncThrowingStream { _ in }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.raisedToEar)
    await store.receive(\.voiceTapped)
    await store.receive(\.atEarChanged)
    await store.send(.voice(.presented(.start)))
    await store.skipInFlightEffects()
    #expect(startedAtEar.value == [true])
  }

  @Test func loweringRampsAndOverridesToSpeakerWithoutResettingCategory() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let notes = LockIsolated<[String]>([])
    let clock = TestClock()
    let engine = VoiceAudioEngine(
      atEar: true,
      demo: false,
      clock: clock,
      session: fake,
      note: { _, text in notes.withValue { $0.append(text) } }
    )
    let audio = try await engine.start()
    fake.clearEvents()
    notes.setValue([])

    // Lowering from the ear drops gain before overriding to speaker, then ramps to 1.0.
    await audio.setAtEar(false)
    #expect(fake.events == [
      .volumeChanged(VoiceAudioEngine.speakerRampStartVolume),
      .overrideOutputAudioPort(.speaker),
    ])
    #expect(!fake.events.contains(where: {
      if case .setCategory = $0 { true } else { false }
    }))
    #expect(notes.value.contains("Ramping speaker gain (280 ms)"))
    #expect(notes.value.contains(where: { $0.hasPrefix("Away from the ear: speaker · ") }))

    await clock.advance(by: VoiceAudioEngine.speakerRampDuration)
    let volumes = fake.volumes
    #expect(volumes.first == VoiceAudioEngine.speakerRampStartVolume)
    #expect(volumes.last == 1.0)
    #expect(volumes.count == VoiceAudioEngine.speakerRampSteps + 1)
    for pair in zip(volumes, volumes.dropFirst()) {
      #expect(pair.1 > pair.0)
    }

    // Raising back to the ear mid-ramp cancels the ramp and restores 1.0 immediately.
    await audio.setAtEar(true)
    await audio.setAtEar(false)
    await clock.advance(by: .milliseconds(80))
    fake.clearEvents()
    notes.setValue([])
    await audio.setAtEar(true)
    #expect(fake.events == [
      .volumeChanged(1.0),
      .overrideOutputAudioPort(.none),
    ])
    #expect(notes.value.count == 1)
    #expect(notes.value.first?.hasPrefix("At the ear: earpiece · ") == true)
    await audio.stop()
  }

  @Test func externalRouteIgnoresTheEarAndLowering() async throws {
    let externalPorts: [AVAudioSession.Port] = [
      .headphones,
      .bluetoothHFP,
      .bluetoothA2DP,
      .carAudio,
      .airPlay,
      .usbAudio,
    ]
    for port in externalPorts {
      let fake = FakeVoiceAudioSession(outputPorts: [port])
      let notes = LockIsolated<[String]>([])
      let clock = TestClock()
      let engine = VoiceAudioEngine(
        atEar: false,
        demo: false,
        clock: clock,
        session: fake,
        note: { _, text in notes.withValue { $0.append(text) } }
      )
      let audio = try await engine.start()
      // External route on start never overrides to speaker.
      #expect(!fake.events.contains(.overrideOutputAudioPort(.speaker)))

      fake.clearEvents()
      notes.setValue([])
      await audio.setAtEar(true)
      await audio.setAtEar(false)
      #expect(fake.events.isEmpty)
      #expect(notes.value.isEmpty)
      await audio.stop()
    }
  }

  @Test func oldDeviceUnavailableFallsBackToReceiverAtEarOrSpeakerWithRamp() async throws {
    let clock = TestClock()

    // 1. Unplugging headphones while at the ear falls back to the receiver without ramping.
    let earFake = FakeVoiceAudioSession(outputPorts: [.headphones])
    let earNotes = LockIsolated<[String]>([])
    let earEngine = VoiceAudioEngine(
      atEar: false,
      demo: false,
      clock: clock,
      session: earFake,
      note: { _, text in earNotes.withValue { $0.append(text) } }
    )
    let earAudio = try await earEngine.start()
    // User raises phone to ear while wearing headphones (remembered, not routed yet).
    await earAudio.setAtEar(true)
    earFake.clearEvents()
    earNotes.setValue([])

    // Headphones come out: route falls back to the built-in receiver.
    earFake.setOutputPorts([.builtInReceiver])
    await earEngine.handleRouteChange(.oldDeviceUnavailable)
    #expect(earFake.events == [
      .overrideOutputAudioPort(.none),
    ])
    #expect(earNotes.value.first?.hasPrefix("At the ear: earpiece · ") == true)
    await earAudio.stop()

    // 2. Taking AirPods out while away from the ear falls back to the speaker with the gain ramp.
    let speakerFake = FakeVoiceAudioSession(outputPorts: [.bluetoothHFP])
    let speakerNotes = LockIsolated<[String]>([])
    let speakerEngine = VoiceAudioEngine(
      atEar: false,
      demo: false,
      clock: clock,
      session: speakerFake,
      note: { _, text in speakerNotes.withValue { $0.append(text) } }
    )
    let speakerAudio = try await speakerEngine.start()
    speakerFake.clearEvents()
    speakerNotes.setValue([])

    speakerFake.setOutputPorts([.builtInReceiver])
    await speakerEngine.handleRouteChange(.oldDeviceUnavailable)
    #expect(speakerFake.events == [
      .volumeChanged(VoiceAudioEngine.speakerRampStartVolume),
      .overrideOutputAudioPort(.speaker),
    ])
    #expect(speakerNotes.value.contains("Ramping speaker gain (280 ms)"))
    #expect(speakerNotes.value.contains(where: { $0.hasPrefix("Away from the ear: speaker · ") }))

    await clock.advance(by: VoiceAudioEngine.speakerRampDuration)
    #expect(speakerFake.volumes.last == 1.0)

    // 3. Connecting a new external device while on speaker clears the speaker override.
    speakerFake.clearEvents()
    speakerFake.setOutputPorts([.bluetoothHFP])
    await speakerEngine.handleRouteChange(.newDeviceAvailable)
    #expect(speakerFake.events == [
      .overrideOutputAudioPort(.none),
    ])
    await speakerAudio.stop()
  }

  @Test func failedPreflightFollowedByManualCallStartsOnSpeaker() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    struct PreflightFailure: LocalizedError {
      var errorDescription: String? { "Preflight failed" }
    }
    let host = VoiceCallHost()
    let shouldFailPreflight = LockIsolated(true)
    let startedAtEar = LockIsolated<[Bool]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
      $0.realtimePreflight.verify = { _, _ in
        if shouldFailPreflight.value { throw PreflightFailure() }
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.setAtEar = { atEar in await host.setAtEar(atEar) }
      $0.voiceCall.end = { await host.end() }
      $0.voiceCall.start = { apiKey, config in
        startedAtEar.withValue { $0.append(config.isAtEar) }
        return try await host.start(
          apiKey: apiKey,
          config: config,
          realtime: .testValue,
          live: LiveClient(connect: { _, _ in
            LiveConnection(events: AsyncThrowingStream { _ in }, send: { _ in }, close: {})
          }),
          audio: VoiceAudioClient(
            start: { try await VoiceAudioClient.testValue.start() },
            startAtEar: { atEar in
              startedAtEar.withValue { $0.append(atEar) }
              return try await VoiceAudioClient.testValue.start()
            }
          )
        )
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // 1. Raise-start fails during preflight before `voiceCall.start` is reached.
    await store.send(.raisedToEar)
    await store.receive(\.voiceTapped)
    await store.receive(\.atEarChanged)
    await store.send(.voice(.presented(.start)))
    await store.receive(\.voice.presented.callEnded)
    #expect(store.state.voice?.phase == .failed("Preflight failed"))
    #expect(startedAtEar.value.isEmpty)

    // Dismiss the failed card and start a manual call via the call button.
    await store.send(.voice(.presented(.endTapped)))
    await store.receive(\.voice.presented.delegate.ended)
    #expect(store.state.voice == nil)

    shouldFailPreflight.setValue(false)
    await store.send(.voiceTapped)
    #expect(store.state.voice?.isAtEar == false)
    await store.send(.voice(.presented(.start)))
    await store.skipInFlightEffects()
    // Both config.isAtEar and the audio engine's startAtEar must be `false` (speaker).
    #expect(startedAtEar.value == [false, false])
    await host.end()
  }

  @Test func loweringDuringPreflightStartsOnSpeakerAndConnectedReappliesCurrentState() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    let state = SessionFeature.State(server: server, session: session, cachedItems: [])
    state.$voiceModeEnabled.withLock { $0 = true }
    state.$openAIAPIKey.withLock { $0 = "sk-test" }
    defer {
      state.$voiceModeEnabled.withLock { $0 = false }
      state.$openAIAPIKey.withLock { $0 = nil }
    }
    let (preflightStream, preflightContinuation) = AsyncStream<Void>.makeStream()
    let startedConfigs = LockIsolated<[Bool]>([])
    let setAtEarCalls = LockIsolated<[Bool]>([])
    let (callEvents, callContinuation) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.continuousClock = ImmediateClock()
      $0.realtimePreflight.verify = { _, _ in
        for await _ in preflightStream { break }
      }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.setAtEar = { atEar in setAtEarCalls.withValue { $0.append(atEar) } }
      $0.voiceCall.start = { _, config in
        startedConfigs.withValue { $0.append(config.isAtEar) }
        return callEvents
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Raise to ear starts the call, then user lowers during preflight before `voiceCall.start`.
    await store.send(.raisedToEar)
    await store.receive(\.voiceTapped)
    await store.receive(\.atEarChanged)
    await store.send(.voice(.presented(.start)))
    await store.send(.atEarChanged(false))
    await store.receive(\.voice.presented.atEarChanged)
    #expect(store.state.voice?.isAtEar == false)

    preflightContinuation.yield(())
    preflightContinuation.finish()
    await Task.yield()
    await Task.yield()
    #expect(startedConfigs.value == [false])

    // `.connected` re-applies the current `state.isAtEar` (`false`), not only when `true`.
    setAtEarCalls.setValue([])
    callContinuation.yield(.connected)
    await store.receive(\.voice.presented.callEvent)
    callContinuation.finish()
    await store.skipInFlightEffects()
    #expect(setAtEarCalls.value == [false])
  }

  @Test func deadPreviousCoordinatorDoesNotReceiveSetAtEar() async throws {
    let host = VoiceCallHost()
    let firstAudioRoutes = LockIsolated<[Bool]>([])
    let (firstSocketEvents, firstSocketContinuation) = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()

    let config = RealtimeSessionConfig(
      engine: .gptLive,
      model: LiveSessionConfig.defaultModel,
      instructions: "test",
      tools: [],
      isAtEar: true
    )
    let events = try await host.start(
      apiKey: "sk-test",
      config: config,
      realtime: .testValue,
      live: LiveClient(connect: { _, _ in
        LiveConnection(events: firstSocketEvents, send: { _ in }, close: {})
      }),
      audio: VoiceAudioClient(
        start: {
          VoiceAudioSession(
            capture: .finished,
            events: .finished,
            enqueue: { _, _ in },
            flush: { 0 },
            setMuted: { _ in },
            setAtEar: { atEar in firstAudioRoutes.withValue { $0.append(atEar) } },
            stop: {}
          )
        }
      )
    )
    // End the first coordinator naturally (without calling `host.end()`).
    firstSocketContinuation.finish()
    do {
      for try await _ in events {}
    } catch {}
    firstAudioRoutes.setValue([])

    // `setAtEar` while `current` is already finished must not forward to the dead coordinator.
    await host.setAtEar(false)
    await host.setAtEar(true)
    #expect(firstAudioRoutes.value.isEmpty)
    await host.end()
  }

  @Test func staleSetAtEarResumingAfterNewStartDoesNotWipeCurrentOrWritePending() async throws {
    let host = VoiceCallHost()
    let (finishGate1, finishGate1Continuation) = AsyncStream<Bool>.makeStream()
    let c1 = SuspendingTestCoordinator(
      onCheckIsFinished: {
        for await value in finishGate1 { return value }
        return true
      }
    )
    await host.installForTesting(c1)

    // Interleaving 1a: `setAtEar(true)` enters while C1 is `current` (with no
    // `startingAttemptID`), and suspends at `await c1.checkIsFinished()`.
    let staleTask = Task { await host.setAtEar(true) }
    await c1.waitForIsFinishedCall(count: 1)

    // While `staleTask` is suspended, a new `start` installs C2 into `current`.
    let c2Routes = LockIsolated<[Bool]>([])
    let (socketEvents, socketContinuation) = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    let config = RealtimeSessionConfig(
      engine: .gptLive,
      model: LiveSessionConfig.defaultModel,
      instructions: "test",
      tools: [],
      isAtEar: false
    )
    let c2Events = try await host.start(
      apiKey: "sk-test",
      config: config,
      realtime: .testValue,
      live: LiveClient(connect: { _, _ in
        LiveConnection(events: socketEvents, send: { _ in }, close: {})
      }),
      audio: VoiceAudioClient(
        start: {
          VoiceAudioSession(
            capture: .finished,
            events: .finished,
            enqueue: { _, _ in },
            flush: { 0 },
            setMuted: { _ in },
            setAtEar: { atEar in c2Routes.withValue { $0.append(atEar) } },
            stop: {}
          )
        }
      )
    )

    // Now release `staleTask` with `isFinished == true`: it must NOT wipe C2 from `current`.
    finishGate1Continuation.yield(true)
    finishGate1Continuation.finish()
    await staleTask.value

    // Verify C2 is still installed in `current` and receives subsequent `setAtEar` updates.
    await host.setAtEar(true)
    #expect(c2Routes.value == [true])
    socketContinuation.finish()
    await host.end()
    _ = c2Events

    // Interleaving 1b: `setAtEar(true)` enters before `start` (`entryAttemptID == nil`),
    // and resumes while `start` is suspended inside `endCurrent()` (`startingAttemptID != nil`).
    // It must NOT write `pendingAtEar` into the new start attempt.
    let (finishGate2, finishGate2Continuation) = AsyncStream<Bool>.makeStream()
    let (endGate, endGateContinuation) = AsyncStream<Void>.makeStream()
    let c3 = SuspendingTestCoordinator(
      onCheckIsFinished: {
        for await value in finishGate2 { return value }
        return true
      },
      onEnd: {
        for await _ in endGate { break }
      }
    )
    await host.installForTesting(c3)

    let preStartTask = Task { await host.setAtEar(true) }
    await c3.waitForIsFinishedCall(count: 1)

    let startedAtEar = LockIsolated<[Bool]>([])
    let (socket2Events, socket2Continuation) = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    let startTask = Task {
      try await host.start(
        apiKey: "sk-test",
        config: config,
        realtime: .testValue,
        live: LiveClient(connect: { _, _ in
          LiveConnection(events: socket2Events, send: { _ in }, close: {})
        }),
        audio: VoiceAudioClient(
          start: { try await VoiceAudioClient.testValue.start() },
          startAtEar: { atEar in
            startedAtEar.withValue { $0.append(atEar) }
            return try await VoiceAudioClient.testValue.start()
          }
        )
      )
    }
    await c3.waitForEndCall()

    // `preStartTask` resumes while `startTask` is awaiting `endCurrent()`:
    // because `entryAttemptID` was `nil`, it must not taint `startTask`'s `pendingAtEar`.
    finishGate2Continuation.yield(true)
    finishGate2Continuation.finish()
    await preStartTask.value

    endGateContinuation.yield(())
    endGateContinuation.finish()
    _ = try await startTask.value
    #expect(startedAtEar.value == [false])
    socket2Continuation.finish()
    await host.end()
  }

  @Test func olderSetAtEarResumingAfterNewerSetAtEarDoesNotOverwritePending() async throws {
    let host = VoiceCallHost()
    let (gate1, gate1Continuation) = AsyncStream<Bool>.makeStream()
    let (gate2, gate2Continuation) = AsyncStream<Bool>.makeStream()
    let (endGate, endGateContinuation) = AsyncStream<Void>.makeStream()
    let callNumber = LockIsolated(0)
    let c1 = SuspendingTestCoordinator(
      onCheckIsFinished: {
        let index = callNumber.withValue {
          $0 += 1
          return $0
        }
        if index == 1 {
          for await value in gate1 { return value }
        } else {
          for await value in gate2 { return value }
        }
        return true
      },
      onEnd: {
        for await _ in endGate { break }
      }
    )
    await host.installForTesting(c1)

    let startedAtEar = LockIsolated<[Bool]>([])
    let (socketEvents, socketContinuation) = AsyncThrowingStream<LiveServerEvent, any Error>.makeStream()
    let config = RealtimeSessionConfig(
      engine: .gptLive,
      model: LiveSessionConfig.defaultModel,
      instructions: "test",
      tools: [],
      isAtEar: true
    )
    let startTask = Task {
      try await host.start(
        apiKey: "sk-test",
        config: config,
        realtime: .testValue,
        live: LiveClient(connect: { _, _ in
          LiveConnection(events: socketEvents, send: { _ in }, close: {})
        }),
        audio: VoiceAudioClient(
          start: { try await VoiceAudioClient.testValue.start() },
          startAtEar: { atEar in
            startedAtEar.withValue { $0.append(atEar) }
            return try await VoiceAudioClient.testValue.start()
          }
        )
      )
    }
    await c1.waitForEndCall()

    // Both `setAtEar` calls enter during `startTask`'s `endCurrent()` window:
    // older `setAtEar(true)` enters first, newer `setAtEar(false)` enters second.
    let olderCall = Task { await host.setAtEar(true) }
    await c1.waitForIsFinishedCall(count: 1)
    let newerCall = Task { await host.setAtEar(false) }
    await c1.waitForIsFinishedCall(count: 2)

    // Newer `setAtEar(false)` resumes first; older `setAtEar(true)` resumes second.
    gate2Continuation.yield(true)
    gate2Continuation.finish()
    await newerCall.value

    gate1Continuation.yield(true)
    gate1Continuation.finish()
    await olderCall.value

    // Release `endCurrent()`: the newer `false` must win over the stale `true` resume.
    endGateContinuation.yield(())
    endGateContinuation.finish()
    _ = try await startTask.value
    #expect(startedAtEar.value == [false])
    socketContinuation.finish()
    await host.end()
  }

  @Test func cancellingRampOrStartingANewRampIgnoresStaleQueuedSteps() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let clock = TestClock()
    let engine = VoiceAudioEngine(atEar: true, demo: false, clock: clock, session: fake)
    let audio = try await engine.start()

    // 1. Cancel during a ramp -> a queued step from the cancelled generation is a no-op.
    await audio.setAtEar(false)
    let cancelledGeneration = await engine.rampGeneration
    await clock.advance(by: .milliseconds(80))
    await audio.setAtEar(true)
    #expect(await engine.playbackVolume == 1.0)
    fake.clearEvents()

    await engine.stepSpeakerRamp(generation: cancelledGeneration, volume: 0.42, finished: false)
    await engine.stepSpeakerRamp(generation: cancelledGeneration, volume: 0.85, finished: true)
    #expect(await engine.playbackVolume == 1.0)
    #expect(fake.events.isEmpty)

    // 2. Starting a new ramp while an old final step is queued -> the old step is ignored.
    await audio.setAtEar(false)
    let firstGeneration = await engine.rampGeneration
    await clock.advance(by: .milliseconds(120))
    await audio.setAtEar(true)
    await audio.setAtEar(false)
    let secondGeneration = await engine.rampGeneration
    #expect(secondGeneration > firstGeneration)
    #expect(await engine.playbackVolume == VoiceAudioEngine.speakerRampStartVolume)

    // Old final step arrives while the new ramp is at its start volume.
    await engine.stepSpeakerRamp(generation: firstGeneration, volume: 1.0, finished: true)
    #expect(await engine.playbackVolume == VoiceAudioEngine.speakerRampStartVolume)

    // The new ramp still completes to 1.0.
    await clock.advance(by: VoiceAudioEngine.speakerRampDuration)
    #expect(await engine.playbackVolume == 1.0)
    await audio.stop()
  }

  @Test func manualStartSpeakerOverrideIsReappliedAcrossRecoveryPaths() async throws {
    let fake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let clock = TestClock()
    let engine = VoiceAudioEngine(atEar: false, demo: false, clock: clock, session: fake)
    let audio = try await engine.start()
    #expect(fake.outputPorts == [.builtInSpeaker])

    // 1. Interruption began cancels any active ramp; interruption ended re-applies `.speaker`.
    await engine.setAtEar(true)
    await engine.setAtEar(false)
    let interruptedGeneration = await engine.rampGeneration
    fake.clearEvents()
    await engine.handleInterruption(.began)
    await engine.stepSpeakerRamp(generation: interruptedGeneration, volume: 0.5, finished: false)
    #expect(await engine.playbackVolume == 1.0)

    // Simulate the system resetting the route to receiver during the interruption.
    fake.setOutputPorts([.builtInReceiver])
    fake.clearEvents()
    await engine.handleInterruption(.ended)
    #expect(fake.events.contains(.overrideOutputAudioPort(.speaker)))
    #expect(fake.outputPorts == [.builtInSpeaker])

    // 2. `.categoryChange` restores category and re-applies `.speaker` even if only the override was cleared.
    fake.setOutputPorts([.builtInReceiver])
    fake.clearEvents()
    await engine.handleRouteChange(.categoryChange)
    #expect(fake.events == [.overrideOutputAudioPort(.speaker)])
    #expect(fake.outputPorts == [.builtInSpeaker])

    // 3. Engine configuration change re-applies `.speaker` if the hardware reset cleared the override.
    fake.setOutputPorts([.builtInReceiver])
    fake.clearEvents()
    await engine.handleConfigurationChange()
    #expect(fake.events.contains(.overrideOutputAudioPort(.speaker)))
    #expect(fake.outputPorts == [.builtInSpeaker])

    // 4. Media services reset stops the engine and yields `.mediaServicesReset`; a fresh manual start re-applies `.speaker`.
    await engine.handleMediaReset()
    var sawReset = false
    for await event in audio.events {
      if event == .mediaServicesReset { sawReset = true }
    }
    #expect(sawReset)
    #expect(await !engine.running)

    let restartedFake = FakeVoiceAudioSession(outputPorts: [.builtInReceiver])
    let restartedEngine = VoiceAudioEngine(atEar: false, demo: false, clock: clock, session: restartedFake)
    let restartedAudio = try await restartedEngine.start()
    #expect(restartedFake.events.contains(.overrideOutputAudioPort(.speaker)))
    await restartedAudio.stop()
  }

  enum EarRoute: Equatable {
    case near(Bool)
    case raise
  }

  func listen(heldUp: Bool) -> (RaiseToEarDetector, LockIsolated<[EarRoute]>, TestClock<Duration>) {
    let (detector, events, _, clock) = listenWithNotes(isHeldUp: { heldUp })
    return (detector, events, clock)
  }

  func listenWithNotes(
    isHeldUp: @escaping () -> Bool,
    takesRaise: @escaping () -> Bool = { true }
  ) -> (RaiseToEarDetector, LockIsolated<[EarRoute]>, LockIsolated<[String]>, TestClock<Duration>) {
    let clock = TestClock()
    let events = LockIsolated<[EarRoute]>([])
    let notes = LockIsolated<[String]>([])
    let detector = RaiseToEarDetector(
      clock: clock,
      isHeldUp: isHeldUp,
      onNote: { note in notes.withValue { $0.append(note) } }
    )
    detector.start(
      onRaise: {
        events.withValue { $0.append(.raise) }
        return takesRaise()
      },
      onNear: { near in events.withValue { $0.append(.near(near)) } }
    )
    return (detector, events, notes, clock)
  }
}
