// The App Store build's gates (docs/releasing.md#app-store-build). Runs only in a
// build made with APP_STORE=1; the binary's strings are scripts/app-store-check.sh's.
#if APP_STORE
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct AppStoreBuildTests {
  @Test func reviewInstallsNeverCountAsTestFlight() {
    #expect(!InternalBuild.isTestFlight)
    #expect(InternalBuild.isEnabled == InternalBuild.isDebug)
  }

  @Test func developerModeAndTuningStayOff() {
    #expect(!DeveloperMode.isEnabled)
    #expect(!TuningAccess.isAvailable)
    #expect(VoiceDelegator.developerTools.isEmpty)
    #expect(!VoiceDelegator.callMemoryEnabled && VoiceDelegator.callMemoryTools.isEmpty)
    #expect(!VoiceDelegator.instructions.contains("screenshot"))
  }

  @Test func everyExperimentIsOff() {
    for feature in ExperimentalFeature.allCases {
      #expect(!feature.isActive(true), "\(feature.rawValue)")
      #expect(!ExperimentalFeatures.liveValue(feature), "\(feature.rawValue)")
    }
  }

  @Test func linksOpenOutsideTheApp() throws {
    let url = try #require(URL(string: "https://example.com/page"))
    #expect(BrowserLinkPolicy.route(url, inAppBrowser: true) == .system)
  }

  @Test func whatsNewIsEmpty() {
    #expect(WhatsNewEntry.all.isEmpty)
    #expect(!WhatsNewFeature.State().showsButton)
  }

  @Test func theScreenIsNeverOfferedToAgents() {
    #expect(!ClientTool.allCases.map(\.rawValue).contains("voice_request_screen"))
  }

  /// No phone keys: whatever keys or picks earlier builds left, calls go
  /// through a server or don't start, and Grok runs as GPT-Live.
  @Test func callsGoOnlyThroughAServer() {
    for engine in VoiceEngine.allCases {
      for support in [ServerVoiceSupport.unknown, .checking, .supported, .unsupported] {
        for provider in ServerVoiceProvider.allCases {
          for serverVoiceEnabled in [false, true] {
            let route = VoiceRoute.resolve(
              selectedEngine: engine, serverVoiceEnabled: serverVoiceEnabled, serverVoiceProvider: provider,
              serverVoiceSupport: support, hasOpenAIKey: true, hasXAIKey: true
            )
            if case .phoneKey = route { Issue.record("phone key route for \(engine) \(support) \(provider)") }
            #expect(route.engine != .grok)
            if !serverVoiceEnabled { #expect(!route.isAvailable) }
          }
        }
      }
    }
    #expect(!VoiceProvider.callable.contains(.xAI))
  }

  @Test func aThisIPhonePickChoosesAServer() {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
    let pick = VoicePick.resolve(
      choice: .phone, provider: .openAI, connected: server, saved: [server],
      readiness: VoiceReadiness(hasPhoneKey: true)
    )
    #expect(pick.server == server)
  }

  @Test func aCallWithoutAServerSaysWhatToSetUp() {
    let diagnosis = VoiceCallDiagnosis.diagnose(
      message: VoiceRoute.Reason.missingPhoneKey(.gptLive).message,
      route: .unavailable(.missingPhoneKey(.gptLive)), place: nil
    )
    #expect(diagnosis.fix == .chooseProvider)
    #expect(diagnosis.sentence.hasPrefix("Couldn’t"))
  }

  /// The first call waits on the sheet; Continue records it and the call
  /// goes through the server, with no key from the phone.
  @Test func theFirstCallAsksThenGoesThroughTheServer() async {
    @Shared(.voiceAIConsent(.openAI)) var consent
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport] = [:]
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    func reset() {
      $consent.withLock { $0 = false }
      $supportByServer.withLock { $0 = [:] }
      $transcripts.withLock { $0 = [:] }
    }
    reset()
    defer { reset() }
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
    let session = OpenCodeSession(id: "ses_voice", title: "Voice", projectID: "proj_1", directory: "/tmp/app", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        configs.withValue { $0.append(config) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }
    store.exhaustivity = .off
    await store.send(.start) { $0.pendingAIConsent = .openAI }
    #expect(configs.value.isEmpty)
    await store.send(.aiConsentAnswered(true)) { $0.pendingAIConsent = nil }
    await store.receive(\.start)
    await store.receive(\.callEvent) { $0.phase = .live }
    #expect(consent)
    #expect(configs.value.map(\.serverVoice) == [server])
    stream.continuation.finish()
    await store.receive(\.delegate.ended)
  }

  @Test func aTestFlightInstallsServersCarryOver() {
    let testFlight = KeychainStorage.inMemory(), appStore = KeychainStorage.inMemory()
    testFlight.set(Data("servers".utf8), for: "saved-servers")
    testFlight.set(Data("callbacks".utf8), for: "session-notification-callbacks")
    testFlight.set(Data("key".utf8), for: "openai-api-key")
    appStore.adopt(KeychainStorage.carriedFromTestFlight, from: testFlight)
    #expect(appStore.data(for: "saved-servers") == Data("servers".utf8))
    #expect(appStore.data(for: "session-notification-callbacks") == Data("callbacks".utf8))
    #expect(appStore.data(for: "saved-server") == nil)
    // Phone keys stay behind: the App Store build calls through a server.
    #expect(appStore.data(for: "openai-api-key") == nil)

    // A server paired in the App Store build is never replaced by the older one.
    appStore.set(Data("paired here".utf8), for: "saved-servers")
    appStore.adopt(KeychainStorage.carriedFromTestFlight, from: testFlight)
    #expect(appStore.data(for: "saved-servers") == Data("paired here".utf8))
    #expect(testFlight.data(for: "saved-servers") == Data("servers".utf8))
  }

  @Test func notNowEndsTheCallWithoutConsent() async {
    let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
    let session = OpenCodeSession(id: "ses_voice", title: "Voice", projectID: "proj_1", directory: "/tmp/app", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    var state = VoiceFeature.State(server: server, session: session)
    state.pendingAIConsent = .openAI
    let played = LockIsolated<[Haptic]>([])
    let store = TestStore(initialState: state) {
      VoiceFeature()
    } withDependencies: {
      $0.haptics.play = { haptic in played.withValue { $0.append(haptic) } }
    }
    await store.send(.aiConsentAnswered(false)) { $0.pendingAIConsent = nil }
    await store.receive(\.delegate.ended)
    #expect(played.value == [.cancel])
    #expect(!VoiceAIConsent.isGiven(.openAI))
  }
}
#endif
