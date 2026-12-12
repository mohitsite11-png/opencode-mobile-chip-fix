import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Ryan's call (Nov 17): every delegator request said "The user is viewing
/// session …" with the phone locked, and again after he said he wasn't
/// looking, so its answers pointed at a screen nobody saw. Ryan (Nov 19): the
/// user may be walking, driving or juggling several things, so a call assumes
/// they aren't looking until they say they are.
@MainActor
extension VoiceFeatureTests {
  @Test func theStatusHeaderAssumesTheUserIsntLookingUntilTheySayTheyAre() {
    let watch = ReplyWatch()
    let assumed = watch.statusSummary(viewing: session, draftDirectory: session.directory)
    #expect(assumed == "The call is attached to session \"Voice lab\" (id ses_voice, project project, idle).\nAssume the user isn't looking at the screen (they haven't said they are): refer to sessions by name and describe results in words (what changed, the key lines, counts), never \"as you can see\" or anything on screen.")

    let visible = watch.statusSummary(viewing: session, draftDirectory: session.directory, screen: .visible)
    #expect(visible == "The user is viewing session \"Voice lab\" (id ses_voice, project project, idle).")

    let hidden = watch.statusSummary(viewing: session, needsInput: true, draftDirectory: session.directory, screen: .appHidden)
    #expect(hidden.hasPrefix("The call is attached to session \"Voice lab\" (id ses_voice, project project, idle). It is waiting on a pending request"))
    #expect(hidden.contains("\nThe user can't see the screen right now (the phone is locked or the app is in the background): refer to sessions by name and describe results in words (what changed, the key lines, counts), never \"as you can see\""))
    #expect(!hidden.contains("is viewing"))

    let draft = watch.statusSummary(viewing: nil, draftDirectory: "/Users/kit/game")
    #expect(draft.hasPrefix("The call is on a new, empty session draft in the project folder /Users/kit/game.\nAssume the user isn't looking at the screen"))
    #expect(watch.statusSummary(viewing: nil, draftDirectory: "/Users/kit/game", screen: .visible) == "The user is on a new, empty session draft in the project folder /Users/kit/game.")
  }

  @Test func theSessionDelegatorsContextLineAssumesTheUserIsntLooking() {
    let assumed = VoiceSessionDelegator.formatContextLine(viewing: session, needsInput: true, draftDirectory: session.directory)
    #expect(assumed.hasPrefix("[iPhone context] Call on session \"Voice lab\" (ses_voice) · needs input · Assume the user isn't looking at the screen"))
    #expect(VoiceSessionDelegator.formatContextLine(viewing: session, needsInput: true, draftDirectory: session.directory, screen: .visible)
      == "[iPhone context] Viewing session \"Voice lab\" (ses_voice) · needs input")
    let hidden = VoiceSessionDelegator.formatContextLine(viewing: session, needsInput: false, draftDirectory: session.directory, screen: .appHidden)
    #expect(hidden.hasPrefix("[iPhone context] Call on session \"Voice lab\" (ses_voice) · The user can't see the screen right now (the phone is locked"))
    let draft = VoiceSessionDelegator.formatContextLine(viewing: nil, needsInput: false, draftDirectory: "/Users/kit/game")
    #expect(draft.hasPrefix("[iPhone context] Call on new session draft in game · Assume the user isn't looking"))
    #expect(VoiceSessionDelegator.activeCallBlock.contains("Assume the user isn't looking at the screen"))
    #expect(VoiceSessionDelegator.activeCallBlock.contains("unless the [iPhone context] line says \"Viewing\""))
  }

  @Test func theDelegatorHasAToolForTheUserSayingTheyreLooking() throws {
    let tool = try #require(VoiceDelegator.tools.first { $0["name"] as? String == "set_user_looking" })
    let parameters = try #require(tool["parameters"] as? [String: Any])
    #expect(parameters["required"] as? [String] == ["looking"])
    #expect(VoiceDelegator.instructions.contains("Assume the user isn't looking at the screen"))
    #expect(VoiceDelegator.instructions.contains("call set_user_looking with looking true"))
    #expect(VoiceDelegator.instructions.contains("keep track of which session each request and result belongs to"))
    #expect(!VoiceDelegator.instructions.contains("the session the user is viewing"))
  }

  /// The voice model's own prompt: away by default, looking only when told.
  @Test func thePromptAssumesTheUserIsntLookingAtTheScreen() {
    var context = VoiceInstructions.Context(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true)
    for prompt in [VoiceInstructions.buildLive(context), VoiceInstructions.build(context, engine: .realtime), VoiceInstructions.build(context, engine: .grok)] {
      #expect(prompt.contains("Screen policy: Assume the user is NOT looking at the screen: they may be walking, driving, cooking, or juggling several things at once."))
      #expect(prompt.contains("Only once you're told the user is looking at the screen (an instruction update says so, or they say so) may you refer to what it shows."))
      #expect(prompt.contains("The user may run several things at once across sessions: keep track of which session each request and result belongs to, and name that session when you relay a result."))
      #expect(!prompt.contains("The user's screen follows"))
      #expect(!prompt.contains("they'll see the draft"))
      #expect(!prompt.contains("Screen policy: The user said they're looking"))
    }
    #expect(VoiceInstructions.buildLive(context).contains("- The user says they're looking at the screen now, or have stopped: delegate it"))

    context.userSeesScreen = true
    for prompt in [VoiceInstructions.buildLive(context), VoiceInstructions.build(context, engine: .realtime)] {
      #expect(prompt.contains("Screen policy: The user said they're looking at the screen, and it shows the session you're attached to: you may refer to what's on it, but still say results in words."))
      #expect(!prompt.contains("Assume the user is NOT looking"))
    }

    context.managesSessions = false
    #expect(!VoiceInstructions.buildLive(context).contains("delegate it, so the work knows"), "Only a delegator can record it")
  }

  /// Simon (Nov 25): GPT-Live named the session aloud every time he switched
  /// it himself. A switch the user made stays quiet whether or not they said
  /// they're looking; only a move they didn't make is mentioned.
  @Test func aMoveTheUserMadeStaysQuietWhetherOrNotTheyreLooking() {
    let quiet = "The user switched screens themselves and knows where they are: don't announce or mention the move."
    var context = VoiceInstructions.Context(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true)
    for sees in [false, true] {
      context.userSeesScreen = sees
      let delta = VoiceInstructions.buildRetarget(context, engine: .gptLive)
      #expect(delta.contains(quiet))
      #expect(!delta.contains("name the session you're on now"))
      #expect(!delta.contains("mention in a few words where you are now"))
    }

    context.userSeesScreen = false
    context.unpromptedMoveReason = "the session was deleted"
    let moved = VoiceInstructions.buildRetarget(context, engine: .gptLive)
    #expect(moved.contains("The call moved because the session was deleted; unless you already said so, mention in a few words where you are now."))
    #expect(!moved.contains("don't announce or mention the move"))
  }

  /// The screen policies name the session a result comes from, never the
  /// one the user just switched to.
  @Test func screenPoliciesDontNarrateASwitchTheUserMade() {
    var context = VoiceInstructions.Context(sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true)
    for sees in [false, true] {
      context.userSeesScreen = sees
      for prompt in [VoiceInstructions.buildLive(context), VoiceInstructions.build(context, engine: .realtime), VoiceInstructions.build(context, engine: .grok)] {
        #expect(prompt.contains("A switch the user makes themselves needs no mention: they picked the session and know where they are."))
      }
    }
    context.userSeesScreen = false
    #expect(VoiceInstructions.buildLive(context).contains("Speak so they never need to look: name the session a result comes from, say results in words"))
    #expect(!VoiceInstructions.buildLive(context).contains("name the session, say results"))
  }

  /// Server Voice's delegator reads what the app shows from its
  /// instructions, and GPT-Live hears a short delta: each follows a change,
  /// and only a change; the voice model only whether the user sees the screen.
  @Test func serverVoiceInstructionsFollowWhetherTheUserCanSeeTheScreen() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.activeRoute = .server(.openAI(.gptLive))
    voice.usesDelegator = true
    let sent = LockIsolated<[String]>([])
    let voiceModel = LockIsolated<[(full: String, delta: String?)]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateDelegatorInstructions = { text in sent.withValue { $0.append(text) } }
      $0.voiceCall.updateInstructions = { full, delta in voiceModel.withValue { $0.append((full, delta)) } }
    }
    #expect(store.state.screenVisibility == .notLooking, "A call starts assuming the user isn't looking")

    await store.send(.appVisibilityChanged(true))
    await store.send(.delegatorNotedLooking(false))
    #expect(sent.value.isEmpty && voiceModel.value.isEmpty, "Nothing changed")

    // "Okay, I'm looking now."
    await store.send(.delegatorNotedLooking(true)) { $0.userLooking = true }
    // The phone locks.
    await store.send(.appVisibilityChanged(false)) { $0.isAppVisible = false }
    // "I'm not looking any more": still out of sight, nothing new to say.
    await store.send(.delegatorNotedLooking(false)) { $0.userLooking = false }
    // Unlocked and in front, but they haven't said they're looking.
    await store.send(.appVisibilityChanged(true)) { $0.isAppVisible = true }
    await store.finish()

    #expect(sent.value.count == 3)
    #expect(sent.value[0].contains("The user is viewing session \"Voice lab\""))
    #expect(!sent.value[0].contains("can't see the screen"))
    #expect(sent.value[1].contains("The call is attached to session \"Voice lab\""))
    #expect(sent.value[1].contains("(the phone is locked or the app is in the background)"))
    #expect(sent.value[2].contains("The call is attached to session \"Voice lab\""))
    #expect(sent.value[2].contains("Assume the user isn't looking at the screen (they haven't said they are)"))

    // GPT-Live hears only the two changes in whether they see it.
    #expect(voiceModel.value.map(\.delta) == [
      "Screen update: the user is looking at the screen now, with the app in front. You may refer to what it shows; still say results in words.",
      "Screen update: the phone is locked or the app is in the background, so the user can't see the screen. Don't refer to it: name sessions and say results in words.",
    ])
    #expect(voiceModel.value[0].full.contains("Screen policy: The user said they're looking"))
    #expect(voiceModel.value[1].full.contains("Screen policy: Assume the user is NOT looking"))
  }

  /// A phone-key call's delegator reads it with each request; the voice
  /// model hears nothing while the user never said they're looking.
  @Test func aPhoneKeyCallSendsNothingWhenTheAppComesAndGoes() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateDelegatorInstructions = { _ in Issue.record("A phone-key call's delegator reads it per request") }
      $0.voiceCall.updateInstructions = { _, _ in Issue.record("Not looking either way") }
    }
    await store.send(.appVisibilityChanged(false)) { $0.isAppVisible = false }
    await store.send(.appVisibilityChanged(true)) { $0.isAppVisible = true }
  }

  /// A phone-key GPT-Live call tells the voice model when the user says
  /// they're looking, and again when the app leaves the front.
  @Test func aPhoneKeyCallTellsGPTLiveWhenTheUserStartsLooking() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.activeRoute = .phoneKey(.gptLive)
    voice.usesDelegator = true
    let deltas = LockIsolated<[String?]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceCall.updateInstructions = { _, delta in deltas.withValue { $0.append(delta) } }
    }
    await store.send(.delegatorNotedLooking(true)) { $0.userLooking = true }
    await store.send(.appVisibilityChanged(false)) { $0.isAppVisible = false }
    await store.send(.appVisibilityChanged(true)) { $0.isAppVisible = true }
    await store.send(.delegatorNotedLooking(false)) { $0.userLooking = false }
    await store.finish()
    #expect(deltas.value == [
      VoiceInstructions.screenUpdate(.visible),
      VoiceInstructions.screenUpdate(.appHidden),
      VoiceInstructions.screenUpdate(.visible),
      VoiceInstructions.screenUpdate(.notLooking),
    ])
  }

  /// In front and unlocked isn't looking: only once the user says they are
  /// does a request say they're viewing the session, until they say they've stopped.
  @Test func theUserSayingTheyreLookingHoldsUntilTheySayTheyveStopped() async {
    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    voice.usesDelegator = true
    voice.$apiKey.withLock { $0 = "sk-test" }
    defer { voice.$apiKey.withLock { $0 = nil } }
    let requests = LockIsolated<[String]>([])
    let store = TestStore(initialState: voice) { VoiceFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 0)
      $0.voiceDelegator = VoiceDelegatorClient(isEnabled: true) { _, input, _ in
        guard case let .user(text)? = input.first else {
          return .init(id: "r\(requests.value.count)b", calls: [], text: "Okay.")
        }
        let count = requests.withValue { $0.append(text); return $0.count }
        switch count {
        case 1: return .init(id: "r1", calls: [.init(callID: "t1", name: "set_user_looking", arguments: #"{"looking":true}"#)], text: "")
        case 3: return .init(id: "r3", calls: [.init(callID: "t3", name: "set_user_looking", arguments: #"{"looking":false}"#)], text: "")
        default: return .init(id: "r\(count)", calls: [], text: "Okay.")
        }
      }
      $0.voiceCall.completeFunction = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let turns = ["Okay I'm looking at the screen now", "Show me the diff", "I'm driving, not looking any more", "What did the tests say"]
    for (index, words) in turns.enumerated() {
      await store.send(.callEvent(.userTranscript(itemID: "live-u-\(index)", text: words, final: true)))
      await store.send(.callEvent(.functionCall(callID: "d\(index)", name: "delegate", arguments: .object([:]))))
      await store.receive(\.delegatorFinished, timeout: .seconds(5))
      #expect(store.state.isAppVisible)
      #expect(store.state.userLooking == (index < 2), "\(words)")
    }

    #expect(requests.value.count == 4)
    #expect(requests.value[0].hasPrefix("The call is attached to session \"Voice lab\""))
    #expect(requests.value[0].contains("Assume the user isn't looking at the screen"))
    for request in requests.value[1...2] {
      #expect(request.hasPrefix("The user is viewing session \"Voice lab\""))
      #expect(!request.contains("isn't looking"))
    }
    #expect(requests.value[3].hasPrefix("The call is attached to session \"Voice lab\""))
    #expect(requests.value[3].contains("Assume the user isn't looking at the screen"))
    await store.skipInFlightEffects(strict: false)
  }

  /// What the user said about looking held for that call only.
  @Test func aNewCallForgetsThatTheUserWasLooking() async {
    let (store, continuation) = await startLiveCall()
    await store.send(.delegatorNotedLooking(true)) { $0.userLooking = true }
    await store.send(.endTapped)
    #expect(store.state.phase.isTerminal)
    // An ended call takes no word for it.
    await store.send(.delegatorNotedLooking(false))
    #expect(store.state.userLooking)

    await store.send(.start)
    #expect(!store.state.userLooking)
    #expect(store.state.screenVisibility == .notLooking)
    continuation.finish()
    await store.skipInFlightEffects(strict: false)
  }

  /// The app tells the call when it leaves the front and comes back.
  @Test func theAppTellsTheCallWhenItGoesToTheBackgroundAndBack() async {
    var state = AppFeature.State()
    state.home = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [session], activeSessionIDs: []))
    state.home?.sessionDetail = SessionFeature.State(server: server, session: session, cachedItems: [])
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
    }
    // No call, nothing to tell.
    await store.send(.foregroundChanged(false)) { $0.isInForeground = false }
    await store.send(.foregroundChanged(true)) { $0.isInForeground = true }

    var voice = VoiceFeature.State(server: server, session: session)
    voice.phase = .live
    var onCall = state
    onCall.home?.sessionDetail?.voice = voice
    let call = TestStore(initialState: onCall) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 0)
    }
    await call.send(.foregroundChanged(false)) { $0.isInForeground = false }
    await call.receive(\.home.sessionDetail.presented.voice.presented.appVisibilityChanged) {
      $0.home?.sessionDetail?.voice?.isAppVisible = false
    }
    await call.send(.foregroundChanged(true)) { $0.isInForeground = true }
    await call.receive(\.home.sessionDetail.presented.voice.presented.appVisibilityChanged) {
      $0.home?.sessionDetail?.voice?.isAppVisible = true
    }
  }
}
