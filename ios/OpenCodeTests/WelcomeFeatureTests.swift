import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
@testable import OpenCode

@MainActor
struct WelcomeFeatureTests {
  private let server = OpenCodeServer(url: "https://paired.example", username: "opencode", password: "token")

  private func pairedState() -> AppFeature.State {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    return state
  }

  @Test
  func showWelcomeThenCloseLeavesThePairedServerAlone() async {
    let store = TestStore(initialState: pairedState()) { AppFeature() }
    await store.send(.home(.settings(.welcomeOpened))) {
      $0.home?.welcome = WelcomeFeature.State(isPreview: true)
    }
    await store.send(.home(.welcome(.presented(.getStartedTapped)))) {
      $0.home?.welcome?.step = .pair
    }
    await store.send(.home(.welcome(.presented(.closeTapped))))
    await store.receive(\.home.welcome.dismiss) {
      $0.home?.welcome = nil
    }
    #expect(store.state.home?.server == server)
    #expect(store.state.connection == .idle)
    await store.finish()
  }

  @Test
  func previewScanOpensTheScannerOverHome() async {
    var state = pairedState()
    state.home?.welcome = WelcomeFeature.State(step: .pair, isPreview: true)
    let store = TestStore(initialState: state) { AppFeature() }
    await store.send(.home(.welcome(.presented(.scanTapped))))
    await store.receive(\.home.welcome.presented.delegate) {
      $0.isScanningPairingCode = true
    }
    #expect(store.state.home?.server == server)
  }

  @Test
  func previewPasteOfAnEmptyClipboardSaysSoInTheSheet() async {
    var state = pairedState()
    state.home?.welcome = WelcomeFeature.State(step: .pair, isShowingOtherWays: true, isPreview: true)
    let haptics = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.pasteboard.string = { nil }
      $0.haptics = .recording(haptics)
    }
    await store.send(.home(.welcome(.presented(.pasteTapped))))
    await store.receive(\.home.welcome.presented.delegate) {
      $0.home?.welcome?.pasteError = emptyClipboardMessage
    }
    #expect(store.state.home?.welcome?.isShowingOtherWays == true)
    #expect(haptics.value == ["error"])
  }

  @Test
  func firstRunGetStartedThenScanRunsTheClassicPairing() async {
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() }
    await store.send(.welcome(.getStartedTapped)) {
      $0.welcome.step = .pair
    }
    await store.send(.welcome(.scanTapped))
    await store.receive(\.welcome.delegate) {
      $0.isScanningPairingCode = true
      $0.connection = .picking
    }
    await store.send(.welcome(.backTapped)) {
      $0.welcome.step = .intro
    }
  }

  @Test
  func enterAddressWaitsForOtherWaysToClose() async {
    var state = AppFeature.State()
    state.welcome = WelcomeFeature.State(step: .pair, isShowingOtherWays: true)
    let store = TestStore(initialState: state) { AppFeature() }
    await store.send(.welcome(.enterAddressTapped)) {
      $0.welcome.isShowingOtherWays = false
      $0.welcome.pendingRequest = .enterAddress
    }
    await store.send(.welcome(.otherWaysDismissed)) {
      $0.welcome.pendingRequest = nil
    }
    await store.receive(\.welcome.delegate) {
      $0.isEditingServer = true
      $0.password = ""
      $0.connection = .picking
    }
  }

  @Test
  func storyTimeWaitsThenLoops() {
    let story = WelcomeStory()
    #expect(WelcomeScene.storyTime(-1, loop: story.loop) == -1)
    #expect(abs(WelcomeScene.storyTime(story.loop + 0.5, loop: story.loop) - 0.5) < 1e-9)
    // The loop starts from what it faded to: an empty session, no lights.
    let start = story.frame(at: 0)
    #expect(start.prompt == 0 && start.deskPrompt == 0 && start.deskWorking == 0 && start.dictation == 0)
    #expect(start.outbound == nil && start.inbound == nil && start.outbound2 == nil)
    let faded = story.frame(at: story.loop - 0.001)
    #expect(faded.transcript < 0.01 && faded.deskNamed < 0.01 && !faded.named)
    #expect(abs(faded.laptopDim - start.laptopDim) < 0.01)
  }

  @Test
  func storyDictatesThenShowsTheScreenshotThenShipsIt() {
    let story = WelcomeStory()
    #expect((12...16).contains(story.loop))
    // The words arrive while the mic is open, and the bar leaves as it sends.
    let dictating = story.frame(at: story.listen + story.firstWord + 1)
    #expect(dictating.dictation > 0.9 && dictating.heard > 3 && dictating.heard < Double(WelcomeStory.promptWords.count))
    #expect(dictating.voice > 0 && dictating.utterance == 0)
    #expect(story.frame(at: story.send + 1).dictation < 0.05)
    // The browser opens, the button grows, and the screenshot's flash fires.
    #expect(story.frame(at: story.edit - 0.05).buttonGrow == 0)
    #expect(story.frame(at: story.shot - 0.05).buttonGrow > 0.95)
    #expect(story.frame(at: story.shot + 0.05).flash > 0.9)
    // The screenshot flies to the phone and shows on its tile when it lands.
    let flying = story.frame(at: story.back + story.travel / 2)
    #expect(flying.inbound != nil && flying.screenshot == 0)
    #expect(story.frame(at: story.land + 0.2).screenshot == 1)
    // Reduce Motion's still is the proof on both screens, with no lights.
    let still = story.frame(at: story.still, reduced: true)
    #expect(still.screenshot == 1 && still.reply > 0.99 && still.deskReply > 0.99)
    #expect(still.inbound == nil && still.flash == 0 && still.laptopDim == 0)
    // “Ship it” is the second utterance, and it reaches the laptop.
    #expect(story.frame(at: story.again + 0.5).utterance == 1)
    #expect(story.frame(at: story.end - 0.01).deskShip > 0.99)
  }

  @Test
  func metaSiteScreenshotIsDarkAndCarrierProgressIsMonotonic() {
    #expect(WelcomeStory.project == "opencode")
    #expect(WelcomeScreenshot.attachment.name == "opencode.png")
    #expect(WelcomeScreenshot.image.size.width > 0 && WelcomeScreenshot.image.size.height > 0)
    var previous = 0.0
    for step in 0...40 {
      let tau = 0.75 * Double(step) / 40
      let value = WelcomeCarriers.along(tau, travel: 0.75)
      #expect(value >= previous)
      previous = value
    }
    #expect(abs(previous - 1) < 1e-9)
    // Reload bar cools smoothly instead of cutting from 1 to 0.
    let story = WelcomeStory()
    let cooling = story.frame(at: story.grown + 0.14).reloading
    #expect(cooling > 0.1 && cooling < 0.9)
  }

  @Test
  func storyVoiceNeverTouchesTheLiveDictationMeter() {
    #expect(EnvironmentValues().dictationLevels === DictationLevels.shared)
    let live = DictationLevels.shared.level
    let voice = WelcomeVoice()
    #expect(voice.levels !== DictationLevels.shared)
    for t in stride(from: 0.0, through: WelcomeStory().loop, by: 0.25) {
      voice.play(WelcomeStory().frame(at: t).voice)
    }
    voice.play(0.8)
    #expect(voice.levels.level == 0.8)
    #expect(DictationLevels.shared.level == live)
  }
}
