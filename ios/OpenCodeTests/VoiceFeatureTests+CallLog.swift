import AVFoundation
import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
extension VoiceFeatureTests {
  /// A call is saved as a replayable log: the user and voice tracks,
  /// delegations as markers, everything closed when the call ends.
  @Test func aCallIsSavedAsAReplayableLog() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-logs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.$apiKey.withLock { $0 = "sk-test" }
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.uuid = .incrementing
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.start = { _, _ in AsyncThrowingStream { _ in } }
      $0.voiceCall.end = {}
      $0.realtimePreflight.verify = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.send(.callEvent(.connected))
    await store.send(.callEvent(.userTranscript(itemID: "u1", text: "Check the upload test", final: true)))
    await store.send(.callEvent(.assistantDelta(itemID: "a1", delta: "Checking the upload test.")))
    await store.send(.callEvent(.assistantDone(itemID: "a1", text: "Checking the upload test.")))
    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object(["text": .string("Checking the upload test.")]))))
    await store.send(.endTapped)

    let saved = try #require(recorder.list().first)
    #expect(saved.title == "Voice lab")
    #expect(saved.spans.map(\.track) == [.user, .voice, .delegator])
    #expect(saved.spans.first?.label == "Check the upload test")
    #expect(saved.spans.allSatisfy { $0.end != nil }, "Ending the call closes every span")
    #expect(saved.notes.contains { $0.kind == .marker && $0.text.hasPrefix("Delegated") })
    #expect(store.state.callLogID == nil)
  }

  @Test func delegatorSendsToOffScreenSessionAndSSEExecutionEndedAnnouncesReplyWhileViewingAnotherSession() async throws {
    let blog = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/Users/kit/blog-game", updatedAt: .distantPast)
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, blog], activeSessionIDs: [])
    )
    home.transcriptCache[session.id] = []
    home.transcriptCache[blog.id] = []
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Tell the blog game session to finish the scoring loop", id: "u1")
    home.sessionDetail?.voice = voice

    let announced = LockIsolated<[String]>([])
    let settled = LockIsolated<[String]>([])
    let (stalledWait, _) = AsyncStream<Void>.makeStream()
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        switch input.first {
        case .user:
          return .init(id: "r1", calls: [
            .init(callID: "t1", name: "send_message", arguments: #"{"session_id":"ses_blog","text":"Finish the scoring loop."}"#),
          ], text: "")
        default:
          return .init(id: "r2", calls: [], text: "Started the scoring loop in Blog game.")
        }
      }
      $0.openCodeClient.homeSnapshot = { _ in
        OpenCodeHomeSnapshot(projects: [], sessions: [session, blog], activeSessionIDs: [])
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, id in id == blog.id ? blog : session }
      $0.openCodeClient.sendDeliveredPrompt = { _, sessionID, _, _ in
        #expect(sessionID == blog.id)
        return "msg_blog"
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.voiceWork.awaitReply = { _, _, _ in
        for await _ in stalledWait { break }
        return nil
      }
      $0.voiceWork.fetchReply = { _, sessionID, promptID in
        #expect(sessionID == blog.id && promptID == "msg_blog")
        return "Finished the scoring loop and all tests pass."
      }
      $0.voiceWork.noteSessionSettled = { _, sessionID in settled.withValue { $0.append(sessionID) } }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDetail(.presented(.voice(.presented(.callEvent(.functionCall(
      callID: "d1", name: "delegate", arguments: .object([:])
    )))))))
    await store.receive(\.sessionDetail.presented.voice.presented.delegatorFinished, timeout: .seconds(5))
    #expect(store.state.sessionDetail?.session?.id == session.id, "Screen stays on the viewed session")
    #expect(store.state.sessionDetail?.voice?.replyWatch.watched.map(\.promptID) == ["msg_blog"])

    await store.send(.serverEvent(.executionEnded(sessionID: blog.id)))
    await store.receive(\.sessionDetail.presented.voice.presented.replyWatch, timeout: .seconds(5))
    await store.receive(\.sessionDetail.presented.voice.presented.replyWatch, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    #expect(settled.value == [blog.id])
    #expect(store.state.sessionDetail?.voice?.replyWatch.watched.isEmpty == true)
    #expect(announced.value.count == 1)
    #expect(announced.value.first?.contains("Blog game") == true)
    #expect(announced.value.first?.contains("Finished the scoring loop") == true)
    await store.skipInFlightEffects()
  }

  @Test func reconnectSnapshotCatchesUpWatchedSessionThatFinishedWhileOffline() async {
    let blog = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/Users/kit/blog-game", updatedAt: .distantPast)
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, blog], activeSessionIDs: [blog.id])
    )
    home.sessionDetail = home.makeDetail(for: session, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    _ = voice.replyWatch.step(.sent([.init(promptID: "msg_blog", sessionID: blog.id, title: blog.title)]))
    home.sessionDetail?.voice = voice

    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.getSession = { _, id in id == blog.id ? blog : session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.sessionFamily = { _, root in .init(sessions: [root], activeSessionIDs: []) }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.modelCatalog = { _, _ in .init(models: []) }
      $0.openCodeClient.familyPendingRequests = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Offline")
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.voiceWork.fetchReply = { _, sessionID, promptID in
        #expect(sessionID == blog.id && promptID == "msg_blog")
        return "Completed while the phone was reconnecting."
      }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(OpenCodeHomeSnapshot(projects: [], sessions: [session, blog], activeSessionIDs: [])))
    await store.receive(\.sessionDetail.presented.voice.presented.replyWatch, timeout: .seconds(5))
    await store.receive(\.sessionDetail.presented.voice.presented.replyWatch, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    #expect(store.state.sessionDetail?.voice?.replyWatch.watched.isEmpty == true)
    #expect(announced.value.count == 1)
    #expect(announced.value.first?.contains("Completed while the phone was reconnecting.") == true)
    await store.skipInFlightEffects()
  }

  @Test func voiceReconnectRefreshesActiveSessionsAndSettlesFinishedWatch() async {
    let blog = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/Users/kit/blog-game", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    _ = voice.replyWatch.step(.sent([.init(promptID: "msg_blog", sessionID: blog.id, title: blog.title)]))

    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceWork.activeSessionIDs = { _ in [] }
      $0.voiceWork.fetchReply = { _, _, _ in "Recovered on voice socket reconnect." }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.reconnected))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    await store.receive(\.replyWatch, timeout: .seconds(5))

    #expect(store.state.replyWatch.watched.isEmpty)
    #expect(announced.value.first?.contains("Recovered on voice socket reconnect.") == true)
    await store.finish()
  }

  nonisolated struct OutcomeCase: Sendable, CustomTestStringConvertible {
    var label: String
    var reply: String?
    var failure: OpenCodeClientError?
    var expectsFailedSpan: Bool
    var expectedNoticeSubstring: String
    var testDescription: String { label }

    static let all: [Self] = [
      .init(
        label: "replied",
        reply: "Updated the parser.\n\n```swift\nlet x = 1\n```\n\nAll tests pass.",
        failure: nil,
        expectsFailedSpan: false,
        expectedNoticeSubstring: "The session “Blog game” finished the work you started there."
      ),
      .init(
        label: "finishedWithoutText",
        reply: "",
        failure: nil,
        expectsFailedSpan: false,
        expectedNoticeSubstring: "The session “Blog game” finished the work you started there without a text reply."
      ),
      .init(
        label: "replyUnreadable",
        reply: nil,
        failure: OpenCodeClientError(message: "The voice request is no longer in the recent transcript."),
        expectsFailedSpan: true,
        expectedNoticeSubstring: "its latest reply couldn’t be read"
      ),
      .init(
        label: "failed",
        reply: nil,
        failure: OpenCodeClientError(message: "Run failed: error — tool crashed"),
        expectsFailedSpan: true,
        expectedNoticeSubstring: "stopped with an error on the work you started there: Run failed: error — tool crashed"
      ),
      .init(
        label: "unreachable",
        reply: nil,
        failure: OpenCodeClientError(message: "Couldn’t reach the OpenCode server"),
        expectsFailedSpan: true,
        expectedNoticeSubstring: "Couldn’t reach the OpenCode server while waiting for “Blog game”"
      ),
    ]
  }

  @Test(arguments: OutcomeCase.all)
  func everyWatchedReplyOutcomeAnnouncesAndLogsWithoutSilentDrops(
    outcomeCase: OutcomeCase
  ) async throws {
    let label = outcomeCase.label
    let reply = outcomeCase.reply
    let failure = outcomeCase.failure
    let expectsFailedSpan = outcomeCase.expectsFailedSpan
    let expectedNoticeSubstring = outcomeCase.expectedNoticeSubstring
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-watch-outcomes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let logID = UUID()
    recorder.begin(logID, title: "Voice lab", engine: "gptLive")

    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.callLogID = logID
    let initialFailures = label == "unreachable" ? ReplyWatch.maxRetryAttempts - 1 : 0
    let prompt = ReplyWatch.Prompt(promptID: "msg_\(label)", sessionID: "ses_blog", title: "Blog game", failures: initialFailures)

    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.voiceWork.awaitReply = { _, _, _ throws(OpenCodeClientError) in
        if let failure { throw failure }
        return reply
      }
      $0.voiceWork.checkSessionActive = { _, _ in true }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
      $0.voiceCall.end = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.replyWatch(.sent([prompt])))
    await store.receive(\.replyWatch, timeout: .seconds(5))

    #expect(store.state.replyWatch.watched.isEmpty)
    #expect(store.state.replyWatch.completed.map(\.promptID) == ["msg_\(label)"])
    #expect(announced.value.count == 1)
    #expect(announced.value[0].contains(expectedNoticeSubstring))
    #expect(!announced.value[0].contains("let x = 1"), "Code blocks are collapsed before announcing")

    await store.send(.endTapped)
    let saved = try #require(recorder.list().first)
    let span = try #require(saved.spans.first { $0.id == "watch-msg_\(label)" })
    #expect(span.end != nil)
    #expect(span.failed == expectsFailedSpan)
    #expect(saved.notes.contains { $0.kind == .marker && $0.text.contains("Watching “Blog game”") })
  }

  @Test func replyResolvingWhileConnectingIsQueuedUntilConnected() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .connecting
    voice.usesDelegator = true
    let prompt = ReplyWatch.Prompt(promptID: "msg_early", sessionID: "ses_blog", title: "Blog game")
    _ = voice.replyWatch.step(.sent([prompt]))

    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_early", reply: "Landed during connect.")))
    #expect(announced.value.isEmpty, "Held while the call is still connecting")
    #expect(store.state.replyWatch.connectingNotices.count == 1)

    await store.send(.callEvent(.connected))
    #expect(store.state.replyWatch.connectingNotices.isEmpty)
    #expect(announced.value.count == 1)
    #expect(announced.value[0].contains("Landed during connect."))
    await store.finish()
  }

  @Test func delegatorRequestContextReflectsLiveSessionRunStateAndSeparatesInFlightDelegatorWork() async throws {
    let blog = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/Users/kit/blog-game", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    voice.replyWatch.activeSessionIDs = [session.id]
    _ = voice.replyWatch.step(.sent([.init(promptID: "msg_blog", sessionID: blog.id, title: blog.title)]))
    _ = voice.replyWatch.step(.waitSucceeded(promptID: "msg_blog", reply: "Finished the scoring loop."))
    voice.replyWatch.activeSessionIDs = [session.id]
    voice.delegatorWork = ["earlier_call"]
    _ = voice.tail.record(.user, "How is this session doing, and did Blog game finish?", id: "u1")

    let capturedRequests = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .user(text)? = input.first {
          capturedRequests.withValue { $0.append(text) }
        }
        return .init(id: "r1", calls: [], text: "Voice lab is working and Blog game finished.")
      }
      $0.voiceCall.completeFunction = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d2", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))

    let firstRequest = try #require(capturedRequests.value.first)
    #expect(firstRequest.contains("The call is attached to session \"Voice lab\" (id ses_voice, project project, working)."))
    #expect(firstRequest.contains("Tracked session work from this call:"))
    #expect(firstRequest.contains("- \"Blog game\" (id ses_blog, prompt msg_blog): finished — replied: Finished the scoring loop."))
    #expect(firstRequest.contains("Other voice delegator requests currently in flight: 1."))

    // Now the viewed session is idle even while another delegator request is in flight.
    await store.send(.replyWatch(.activeSessionsSnapshot([], source: .snapshot)))
    await store.send(.callEvent(.userTranscript(itemID: "u2", text: "Check again", final: true)))
    await store.send(.callEvent(.functionCall(callID: "d3", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))

    let secondRequest = try #require(capturedRequests.value.last)
    #expect(secondRequest.contains("The call is attached to session \"Voice lab\" (id ses_voice, project project, idle)."))
    await store.finish()
  }

  @Test func readSessionSurfacesStatusAndTranscriptErrorsInsteadOfReportingWorkingFalse() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-read-err-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let logID = UUID()
    recorder.begin(logID, title: "Voice lab", engine: "gptLive")

    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.callLogID = logID
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "Did it finish?", id: "u1")

    let toolOutputs = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .toolOutput(_, output)? = input.first {
          toolOutputs.withValue { $0.append(output) }
          return .init(id: "r2", calls: [], text: "I couldn’t reach the server to check.")
        }
        return .init(id: "r1", calls: [.init(callID: "t_read", name: "read_session", arguments: "{}")], text: "")
      }
      $0.openCodeClient.transcript = { _, _, _ in [.assistantMarkdown(id: "m1", blocks: OpenCodeMarkdownBlock.blocks(from: "Earlier reply"))] }
      $0.openCodeClient.isSessionActive = { _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Couldn’t reach the OpenCode server")
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.end = {}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d1", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))

    let output = try #require(toolOutputs.value.first)
    #expect(output == #"{"error":"Couldn’t reach the OpenCode server"}"#)
    #expect(!output.contains(#""working":false"#))

    await store.send(.endTapped)
    let saved = try #require(recorder.list().first)
    let toolSpan = try #require(saved.spans.first { $0.id == "t_read" })
    #expect(toolSpan.failed)
  }

  @Test func sendMessageWithAttachCallLogAndSendCallLogUploadRedactedTrimmedSnapshot() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "voice-attach-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = VoiceCallLogRecorder(directory: directory)
    let logID = UUID()
    let startTime = Date(timeIntervalSince1970: 1_000)
    recorder.begin(logID, title: "Voice lab (https://opencode:secretpw@host.example:4096)", engine: "gptLive", at: startTime)
    recorder.span(logID, track: .user, spanID: "old-span", label: "Too old", end: true, at: startTime.addingTimeInterval(10))
    recorder.note(logID, .marker, "Old marker", at: startTime.addingTimeInterval(10))
    recorder.span(
      logID,
      track: .delegator,
      spanID: "watch-msg_blog",
      label: "Waiting on “Blog game”",
      detail: "Bearer secret_bearer_token_123 and sk-live-secret1234567890",
      end: false,
      at: startTime.addingTimeInterval(800)
    )
    recorder.note(
      logID,
      .received,
      "Auth key sk-live-secret1234567890 and token 1791314434.abcdef1234567890abcdef",
      at: startTime.addingTimeInterval(810)
    )

    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.callLogID = logID
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.tail.record(.user, "That missed the update, tell this session to investigate and send the call logs", id: "u1")

    let uploadedPayload = LockIsolated<Data?>(nil)
    let sentFiles = LockIsolated<[[OpenCodeFileReference]]>([])
    let sentTexts = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = startTime.addingTimeInterval(900)
      $0.voiceCallLog = VoiceCallLogClient(recorder: recorder)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case .toolOutput? = input.first {
          return .init(id: "r2", calls: [], text: "Sent the bug report with the call log attached.")
        }
        return .init(id: "r1", calls: [
          .init(callID: "t1", name: "send_message", arguments: #"{"text":"Investigate missed completion notice.","attach_call_log":true}"#),
          .init(callID: "t2", name: "send_call_log", arguments: #"{"note":"Check why watch-msg_blog stayed open."}"#),
        ], text: "")
      }
      $0.openCodeClient.uploadFile = { _, _, fileURL, name in
        AsyncThrowingStream { continuation in
          if let data = try? Data(contentsOf: fileURL) {
            uploadedPayload.setValue(data)
          }
          continuation.yield(.finished(path: "/tmp/uploads/\(name)"))
          continuation.finish()
        }
      }
      $0.openCodeClient.sendPrompt = { _, _, text, _, files, _, _ in
        sentTexts.withValue { $0.append(text) }
        sentFiles.withValue { $0.append(files) }
      }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.voiceWork.awaitReply = { _, _, _ in "Root cause identified." }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.announce = { _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d_log", name: "delegate", arguments: .object([:]))))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    #expect(sentFiles.value.count == 2)
    #expect(sentFiles.value[0].first?.name == "voice-call-\(logID.uuidString.lowercased()).json")
    #expect(sentFiles.value[1].first?.path == "/tmp/uploads/voice-call-\(logID.uuidString.lowercased()).json")
    let parsedFirst = try #require(VoiceHandoff.parse(sentTexts.value[0]))
    #expect(parsedFirst.callLogAttached)
    #expect(parsedFirst.displayText == "Investigate missed completion notice.")

    let uploadedData = try #require(uploadedPayload.value)
    let uploadedString = String(decoding: uploadedData, as: UTF8.self)
    #expect(!uploadedString.contains("sk-live-secret1234567890"))
    #expect(!uploadedString.contains("secret_bearer_token_123"))
    #expect(!uploadedString.contains("secretpw"))
    #expect(!uploadedString.contains("1791314434.abcdef1234567890abcdef"))
    #expect(uploadedString.contains("sk-<redacted>"))
    #expect(uploadedString.contains("Bearer <redacted>"))

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decodedLog = try decoder.decode(VoiceCallLog.self, from: uploadedData)
    #expect(!decodedLog.spans.contains { $0.id == "old-span" }, "Spans older than 10 minutes are trimmed")
    let openWatch = try #require(decodedLog.spans.first { $0.id == "watch-msg_blog" })
    #expect(openWatch.end == nil, "Open spans stay open in the snapshot")
    #expect(store.state.callLogID == logID, "Snapshotting does not close the live call log")
    await store.finish()
  }

  @Test func unrelatedDelegationDoesNotCancelHeldNoticesAndReadSessionReconcilesToolOnlyTurn() async throws {
    let blog = OpenCodeSession(id: "ses_blog", title: "Blog game", projectID: "p", directory: "/Users/kit/blog-game", updatedAt: .distantPast)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    _ = voice.replyWatch.step(.sent([
      .init(promptID: "msg_done", sessionID: "ses_done", title: "Earlier session"),
      .init(promptID: "msg_blog_2", sessionID: blog.id, title: blog.title),
    ]))
    _ = voice.replyWatch.step(.waitSucceeded(promptID: "msg_done", reply: "Earlier session finished."))
    _ = voice.tail.record(.user, "Check how Blog game is doing", id: "u1")

    let cancelled = LockIsolated<[[String]]>([])
    let toolOutputs = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        if case let .toolOutput(_, output)? = input.first {
          toolOutputs.withValue { $0.append(output) }
          return .init(id: "r2", calls: [], text: "Blog game finished its tool steps.")
        }
        return .init(id: "r1", calls: [
          .init(callID: "t_read", name: "read_session", arguments: #"{"session_id":"ses_blog"}"#),
        ], text: "")
      }
      $0.openCodeClient.getSession = { _, id in id == blog.id ? blog : session }
      $0.openCodeClient.isSessionActive = { _, _ in false }
      $0.openCodeClient.transcript = { _, _, _ in
        [
          .userText(id: "msg_blog_1", text: "First prompt"),
          .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Reply from first turn")),
          .userText(id: "msg_blog_2", text: "Second tool-only prompt"),
          .tool(id: "msg_a2-tool-1", call: OpenCodeToolCall(callID: "t1", name: "bash", status: .completed, input: .null, output: [], error: nil, metadata: [:])),
        ]
      }
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { promptIDs in
        cancelled.withValue { $0.append(promptIDs) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.callEvent(.functionCall(callID: "d_check", name: "delegate", arguments: .object([:]))))
    await store.receive(\.replyWatch, timeout: .seconds(5))
    await store.receive(\.delegatorFinished, timeout: .seconds(5))

    // Only the session that `read_session` actually read (`ses_blog`) is reconciled and cancelled;
    // the unrelated `ses_done` completion is untouched.
    #expect(cancelled.value == [["msg_blog_2"]])
    // Because `msg_blog_2` had only tool calls after it, `read_session` resolves it as `.finishedWithoutText`
    // rather than stealing `"Reply from first turn"` from before `msg_blog_2`.
    #expect(store.state.replyWatch.watched.isEmpty)
    let resolvedBlog = try #require(store.state.replyWatch.completed.first { $0.promptID == "msg_blog_2" })
    #expect(resolvedBlog.outcome == .finishedWithoutText)
    await store.finish()
  }

  @Test func inlineCallLogFallbackProducesValidBoundedJSONWithNotesAndRedactsURLsAndParams() async throws {
    let raw = """
    wss://opencode:secret_ws_pw@host.example:4096/api/event?token=tok_123&api_key=key_456&password=pw_789
    https://host.example:4096/auth/connect/PAIRCODE987654?key=secret_q
    """
    let redacted = VoiceCallLog.redactText(raw)
    #expect(!redacted.contains("secret_ws_pw"))
    #expect(!redacted.contains("tok_123"))
    #expect(!redacted.contains("key_456"))
    #expect(!redacted.contains("pw_789"))
    #expect(!redacted.contains("PAIRCODE987654"))
    #expect(!redacted.contains("secret_q"))
    #expect(redacted.contains("wss://<redacted>@host.example:4096"))
    #expect(redacted.contains("/auth/connect/<redacted>?key=<redacted>"))

    var log = VoiceCallLog(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000), title: "Voice lab", engine: "gptLive")
    for index in 0..<40 {
      log.spans.append(.init(id: "s-\(index)", track: .tool, start: Double(index), end: Double(index) + 0.5, label: "tool", detail: String(repeating: "x", count: 600)))
      log.notes.append(.init(id: index, t: Double(index), kind: .marker, text: "Marker \(index): " + String(repeating: "y", count: 400)))
    }
    let bounded = log.boundedJSON(maxBytes: 16_000)
    #expect(bounded.count <= 16_000)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(VoiceCallLog.self, from: bounded)
    #expect(!decoded.spans.isEmpty)
    #expect(!decoded.notes.isEmpty)
  }

  @Test func switchingSessionsInHomeKeepsAnActiveCallAndRetargetsIt() async {
    let other = OpenCodeSession(id: "ses_other", title: "iOS UI", projectID: "p", directory: "/Users/kit/opencode-ios", updatedAt: .distantPast)
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, other], activeSessionIDs: [other.id])
    )
    home.transcriptCache[session.id] = [.userText(id: "m1", text: "first")]
    home.transcriptCache[other.id] = [.userText(id: "m2", text: "second")]
    home.sessionDetail = home.makeDetail(for: session, cachedItems: home.transcriptCache[session.id])
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let initialNavID = home.sessionDetail?.navigationID

    let instructions = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateInstructions = { full, _ in instructions.withValue { $0.append(full) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped(other.id))
    #expect(store.state.sessionDetail?.session?.id == other.id)
    #expect(store.state.sessionDetail?.navigationID == initialNavID)
    #expect(store.state.sessionDetail?.voice?.phase == .live)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == other.id)
    #expect(store.state.sessionDetail?.voice?.sessionTitle == "iOS UI")
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    // The voice model learns which session it now works on.
    try? await Task.sleep(for: .milliseconds(50))
    #expect(instructions.value.last?.contains("\"iOS UI\"") == true)
    await store.skipInFlightEffects()
  }

  @Test func newSessionKeepsTheCallAndMovesItToTheDraft() async {
    let project = OpenCodeProject(id: "p", name: "opencode-ios", directory: "/Users/kit/opencode-ios")
    var home = HomeFeature.State(
      server: server,
      snapshot: OpenCodeHomeSnapshot(projects: [project], sessions: [session], activeSessionIDs: [])
    )
    home.sessionDetail = home.makeDetail(for: session)
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    home.sessionDetail?.voice = voice
    let initialNavID = home.sessionDetail?.navigationID

    let instructions = LockIsolated<[String]>([])
    let store = TestStore(initialState: home) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateInstructions = { full, _ in instructions.withValue { $0.append(full) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.newSessionTapped)
    #expect(store.state.sessionDetail?.isDraft == true)
    // Same identity, so the call's effects survive the swap.
    #expect(store.state.sessionDetail?.navigationID == initialNavID)
    #expect(store.state.sessionDetail?.voice?.phase == .live)
    #expect(store.state.sessionDetail?.voice?.target.sessionID == nil)
    #expect(store.state.sessionDetail?.voice?.target.directory == project.directory)
    await store.receive(\.sessionDetail.presented.voice.presented.targetChanged)
    try? await Task.sleep(for: .milliseconds(50))
    #expect(instructions.value.last?.contains("has not started yet") == true)
    await store.skipInFlightEffects()
  }

}
