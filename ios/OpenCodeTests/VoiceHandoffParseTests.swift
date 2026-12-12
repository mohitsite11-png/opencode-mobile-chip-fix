import Testing
@testable import OpenCode

struct VoiceHandoffParseTests {
  @Test func readsBackWhatFormatWrote() {
    let prompt = VoiceHandoff.format(instruction: "Check why the upload test is flaky.", transcriptDelta: ["user: the upload test", "assistant: On it."])
    #expect(VoiceHandoff.parse(prompt) == .init(
      instruction: "Check why the upload test is flaky.",
      transcriptDelta: ["user: the upload test", "assistant: On it."]
    ))
  }

  @Test func roundTripsTheVoiceAgentsFraming() {
    let prompt = VoiceHandoff.format(
      instruction: "um can you check why the upload test fails on staging",
      transcriptDelta: ["user: um can you check why the upload test fails on staging", "assistant: Checking the upload test."],
      context: "Session \"Uploads\" in project \"app\".",
      framing: " Checking the upload test. "
    )
    let delegation = VoiceHandoff.parse(prompt)
    #expect(delegation == .init(
      instruction: "um can you check why the upload test fails on staging",
      transcriptDelta: ["user: um can you check why the upload test fails on staging", "assistant: Checking the upload test."],
      context: "Session \"Uploads\" in project \"app\".",
      framing: "Checking the upload test."
    ))
    #expect(delegation?.displayText == "Checking the upload test.")
  }

  @Test func withoutFramingTheSessionShowsTheUsersWords() {
    let prompt = VoiceHandoff.format(instruction: "Open a PR.", transcriptDelta: [], framing: "  ")
    #expect(!prompt.contains("\"voice\""))
    #expect(VoiceHandoff.parse(prompt)?.framing == nil)
    #expect(VoiceHandoff.parse(prompt)?.displayText == "Open a PR.")
  }

  @Test func theHeaderSaysTheRequestIsTheUsersOwnWords() {
    let header = VoiceHandoff.header
    #expect(header.contains("Instruction is the user's own spoken words since the previous delegation"))
    #expect(header.contains("recognition errors and disfluencies"))
    #expect(header.contains("Voice, when present, is how the voice agent framed the request."))
    #expect(header.contains("Transcript delta is the surrounding voice conversation, both sides, for context"))
    #expect(!header.contains("cleaned interpretation"))
  }

  @Test func aContinuedDelegationIsShortAndStillAVoiceMessage() {
    let prompt = VoiceHandoff.format(
      instruction: "and the retry test",
      transcriptDelta: ["user: and the retry test"],
      framing: "Checking the retry test.",
      header: .continued
    )
    #expect(prompt.hasPrefix(VoiceHandoff.continuedHeader + "\n{"))
    #expect(!prompt.contains("recognition errors"), "The explanation goes only with the first")
    #expect(VoiceHandoff.parse(prompt) == .init(
      instruction: "and the retry test",
      transcriptDelta: ["user: and the retry test"],
      framing: "Checking the retry test."
    ))
    let message = TranscriptUserMessage(id: "msg_2", text: prompt, images: [], files: [], pending: nil)
    #expect(message.voiceDelegation?.displayText == "Checking the retry test.")
    #expect(VoiceWorkClient.formatRecentMessages([.userText(id: "msg_2", text: prompt)]) == ["user: and the retry test"])
  }

  @Test func promptsFromBeforeTheFramingStillRender() {
    let prompt = "Voice delegation. Instruction is the cleaned interpretation of the user's request.\n{\n  \"instruction\" : \"Check why the upload test keeps failing on CI.\",\n  \"transcript_delta\" : [\n    \"user: hey can you figure out why the upload test keeps failing\"\n  ]\n}"
    let message = TranscriptUserMessage(id: "msg_old", text: prompt, images: [], files: [], pending: nil)
    #expect(message.voiceDelegation?.framing == nil)
    #expect(message.voiceDelegation?.displayText == "Check why the upload test keeps failing on CI.")
  }

  @Test func aDelegationProjectsToAVoiceMessageWhetherPendingOrDelivered() {
    let prompt = VoiceHandoff.format(instruction: "check the upload test", transcriptDelta: ["user: check the upload test"], framing: "Checking the upload test.")
    let delivered = TranscriptUserMessage(id: "msg_1", text: prompt, images: [], files: [], pending: nil)
    #expect(delivered.voiceDelegation?.displayText == "Checking the upload test.")
    #expect(delivered.voiceDelegation?.instruction == "check the upload test")
    let steering = TranscriptUserMessage(queued: OpenCodeQueuedInput(input: OpenCodePendingInput(id: "msg_2", text: prompt, delivery: .steer)))
    #expect(steering?.voiceDelegation?.displayText == "Checking the upload test.")
    #expect(steering?.pending == .steer)
    #expect(TranscriptUserMessage(id: "msg_3", text: "Check the upload test", images: [], files: [], pending: nil).voiceDelegation == nil)
  }

  @Test func aVoiceMessageWearsTheBadgeAndOnlyThePendingLabel() {
    let badge = VoiceMessageIndicator.cornerBadge
    #expect(badge.chrome(pending: nil) == .init(badge: true, labels: []), "Delivered: the badge alone")
    #expect(badge.chrome(pending: .steer) == .init(badge: true, labels: [.pending(.steer)]))
    #expect(badge.chrome(pending: .queue) == .init(badge: true, labels: [.pending(.queue)]))
    #expect(TranscriptVoiceMessageView.indicator == .cornerBadge)
    // An attached call log is a caption under the bubble, never a label above it.
    #expect(badge.chrome(pending: .steer, callLogAttached: true) == .init(badge: true, labels: [.pending(.steer)], callLogCaption: true))
    #expect(VoiceMessageIndicator.labelRow.chrome(pending: nil, callLogAttached: true) == .init(badge: false, labels: [.voice], callLogCaption: true))
  }

  @Test func theLabelRowFallbackLeadsWithThePendingPart() {
    let row = VoiceMessageIndicator.labelRow
    #expect(row.chrome(pending: nil) == .init(badge: false, labels: [.voice]))
    // Pending leads, so delivery removes it without moving Voice.
    #expect(row.chrome(pending: .steer) == .init(badge: false, labels: [.pending(.steer), .voice]))
    #expect(row.chrome(pending: .queue) == .init(badge: false, labels: [.pending(.queue), .voice]))
  }

  @Test func recentMessagesGiveTheVoiceAgentTheWordsNotThePrompt() {
    let prompt = VoiceHandoff.format(instruction: "check the upload test", transcriptDelta: [], framing: "Checking the upload test.")
    #expect(VoiceWorkClient.formatRecentMessages([.userText(id: "msg_1", text: prompt)]) == ["user: check the upload test"])
  }

  @Test func toleratesARewordedHeaderAndAMissingDelta() {
    let prompt = "Voice delegation. Some newer wording.\n{\"instruction\": \"  Open a PR.  \"}"
    #expect(VoiceHandoff.parse(prompt) == .init(instruction: "Open a PR.", transcriptDelta: []))
  }

  @Test func malformedPromptsStayAsTheyAre() {
    #expect(VoiceHandoff.parse("Voice delegation. Header only") == nil)
    #expect(VoiceHandoff.parse("Voice delegation. Header\n{\"instruction\": ") == nil)
    #expect(VoiceHandoff.parse("Voice delegation. Header\n{\"transcript_delta\": []}") == nil)
    #expect(VoiceHandoff.parse("Voice delegation. Header\n{\"instruction\": \"   \"}") == nil)
  }

  @Test func plainTextAboutVoiceDelegationIsNotOne() {
    #expect(VoiceHandoff.parse("How does voice delegation work?\n{\"instruction\": \"x\"}") == nil)
    #expect(VoiceHandoff.parse("Can you explain the Voice delegation. header format?") == nil)
    #expect(VoiceHandoff.parse("Voice delegation (continued) is what?\n{\"instruction\": \"x\"}") == nil)
  }

  @Test func recentMessagesExtractUserWordsFromStoredVoiceDelegationPrompts() {
    let delegated = VoiceHandoff.format(
      instruction: "Check why the upload test is flaky in OpenCodeTests.",
      transcriptDelta: ["user: Check why the upload test is flaky in OpenCodeTests."],
      context: "Session \"Voice lab\" in project \"opencode-ios\"."
    )
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: delegated),
      .assistantMarkdown(id: "m2", blocks: OpenCodeMarkdownBlock.blocks(from: "It races the progress callback.")),
      .userText(id: "m3", text: "Typed follow-up from the keyboard."),
    ]
    let recent = VoiceWorkClient.formatRecentMessages(items)
    #expect(recent == [
      "user: Check why the upload test is flaky in OpenCodeTests.",
      "assistant: It races the progress callback.",
      "user: Typed follow-up from the keyboard.",
    ])

    let context = VoiceInstructions.Context(
      sessionTitle: "Voice lab",
      directoryName: "opencode-ios",
      recentMessages: recent,
      previousTail: [],
      previousEndedAt: nil
    )
    for engine in VoiceEngine.allCases {
      let startPrompt = VoiceInstructions.build(context, engine: engine)
      #expect(startPrompt.contains("user: Check why the upload test is flaky in OpenCodeTests."))
      #expect(!startPrompt.contains(VoiceHandoff.header))
      let retargetPrompt = VoiceInstructions.buildRetarget(context, engine: engine)
      #expect(retargetPrompt.contains("user: Check why the upload test is flaky in OpenCodeTests."))
      #expect(!retargetPrompt.contains(VoiceHandoff.header))
    }
  }

  @Test func parseToleratesTrailingAttachedFileReferencesAndDetectsCallLogAttachment() {
    let file = OpenCodeFileReference(
      name: "voice-call-11111111-2222-3333-4444-555555555555.json",
      mime: "application/json",
      path: "/tmp/uploads/1/voice-call-11111111-2222-3333-4444-555555555555.json"
    )
    let formatted = VoiceHandoff.format(
      instruction: "Investigate why the voice completion notice was missed.",
      transcriptDelta: ["user: tell the iOS session to investigate"],
      callLogAttached: true
    )
    let modelText = OpenCodePromptPresentation.modelText(formatted, files: [file])
    let parsed = VoiceHandoff.parse(modelText)
    #expect(parsed?.instruction == "Investigate why the voice completion notice was missed.")
    #expect(parsed?.callLogAttached == true)
    #expect(parsed?.displayText == "Investigate why the voice completion notice was missed.")

    let transcriptFile = OpenCodeTranscriptFile(id: "f1", name: file.name, mime: file.mime, path: file.path)
    let message = TranscriptUserMessage(id: "msg_log", text: formatted, images: [], files: [transcriptFile], pending: nil)
    #expect(message.voiceDelegation?.callLogAttached == true)
    #expect(message.voiceDelegation?.displayText == "Investigate why the voice completion notice was missed.")
  }
}

struct VoiceFramingTests {
  @Test func anAcknowledgementThatNamesTheTaskIsTheFraming() {
    for ack in [
      "Checking the upload test.", "Running unit tests.", "Checking the README.", "Renaming fetchUser.",
      "Checking the session drawer.", "Check why the upload test fails on staging",
    ] {
      #expect(VoiceHandoff.framing(ack) == ack, "\(ack)")
    }
  }

  /// What GPT-Live said before it was asked to name the task, from the live timing runs.
  @Test func aVagueAcknowledgementFallsBackToTheUsersWords() {
    for ack in [
      "On it.", "Sure, I'll take a look.", "Alright, I'll get on it.", "Okay, I'll look into it.",
      "Okay, I'll get right on it.", "I'll take a look.", "Sure, I'll see what's there.", "Checking that now.",
      "Looking that up now.", "Working on that.", "Sure", "  ", "",
      "Let me look into that.", "Checking.", "I'm checking on that.", "Let me dig into that.",
      "Checking your sessions.", "Checking with the team.", "Sending that to the session.",
      // Reactions from Kit's Oct 15 call.
      "Yeah, I heard you.", "Yeah, good call.", "Still digging into that.", "Yeah.", "Makes sense, noted.",
    ] {
      #expect(VoiceHandoff.framing(ack) == nil, "\(ack)")
    }
    #expect(VoiceHandoff.framing(nil) == nil)
    #expect(VoiceHandoff.framing("Sure, I’ll take a look.") == nil, "Curly apostrophes too")
  }
}

struct VoiceSteeringInstructionsTests {
  private let context = VoiceInstructions.Context(sessionTitle: "Upload test", directoryName: "app", recentMessages: [], previousTail: [], previousEndedAt: nil)

  @Test func runningWorkNeverBlocksAFollowUpDelegation() {
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("Never refuse because something is running"))
      #expect(text.contains("Asking how it's going, to hurry, to wrap up with what it has, or to change course is a new delegation"))
      #expect(!text.contains("interrupt its work"), "Steering is how the call changes running work")
      #expect(!text.contains("already in flight"), "A nudge or status check must not read as a repeat")
    }
  }

  @Test func personalMessagesActLikeASecretaryForBothEngines() {
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("# Personal messages"))
      #expect(text.contains("act like a secretary: preserve the user's meaning, tone, intent, profanity, and exact wording, verbatim when asked"))
      #expect(text.contains("Never invent content, moralize, or rewrite it into counseling or therapeutic language"))
      #expect(text.contains("Ordinary profanity or criticism isn't a reason to refuse"))
      #expect(text.contains("If the dictation is incomplete, ask for the missing words"))
      #expect(text.contains("Drafting is not sending: delegate the user's exact words to the session and say the draft and its destination come back to them before anything is sent"))
      #expect(text.contains("Only if a real safety limit applies, name the narrow issue and offer a clearly labeled adjustment for the user's approval, never a silent substitution"))
    }
  }

  /// A call once acknowledged with "Checking with the team." and promised
  /// "the team will fix it": there is no team, only OpenCode's sessions.
  @Test func acknowledgementsAreBriefAndNeverMentionATeamOrBackend() {
    var managed = context
    managed.managesSessions = true
    for context in [context, managed] {
      for engine in VoiceEngine.allCases {
        let text = VoiceInstructions.build(context, engine: engine)
        #expect(text.contains("No human team exists: never say \"the team\", \"the backend\", \"relay\", \"passing it along\", \"have them\", or \"someone will\", never call a session \"they\" or \"them\", and never imply contacting people a tool didn't message."))
        // "backend" appears only in that ban, never as something to echo.
        #expect(text.components(separatedBy: "backend").count == 2, "\(engine)")
        #expect(!text.contains("Backend"))
        #expect(!text.contains("OpenCode iOS"))
        // A natural reaction described, never quoted: GPT-Live copied the
        // quoted "Checking." five times in one call (Oct 15).
        #expect(text.contains("react the way a friend on the phone would: quickly and naturally, to what the user just said") || text.contains("react once the way a friend on the phone would: quickly and naturally, to what the user just said"), "\(engine)")
        // Victor (Oct 23): a rambled request needs its acknowledgement to say
        // what was understood, as a statement, not a permission question.
        #expect(text.contains("Name the specific thing you understood them to want, in your own words, so they hear how you read it; this matters most when they rambled or circled. Say it as asking, not as done: \"On it, asking for the check-in\", never \"I'm checking you in now\" or \"Done\". Only a result decides what happened. Never use the same stock word or phrase twice in a row"), "\(engine)")
        // Nov 1 call: "Done… added those rules" before any tool ran; an invented deadline.
        #expect(text.contains("A result's own words set the claim. \"Asked\", \"started\" or \"will\" stays that; never upgrade it to \"done\", and never add a date, deadline or urgency the result didn't say."), "\(engine)")
        #expect(!text.contains("It can mention the thing itself."), "\(engine)")
        #expect(!text.contains("\"Checking.\"") && !text.contains("\"Opening.\"") && !text.contains("\"Let me look into that.\"") && !text.contains("\"I'll take a look.\""), "\(engine)")
        #expect(!text.contains("two to four words") && !text.contains("never a bare"), "\(engine)")
      }
    }
    let live = VoiceInstructions.build(context, engine: .gptLive)
    #expect(live.contains("When the user is mid-thought or it's a quick follow-up, a simple yeah or nothing at all is fine."))
    // Kit's Nov 1 call: a long ask ending "Are you listening or no" got
    // "Listening. I've got that." and nothing about the ask.
    #expect(live.contains("After a long turn, even one that ends by asking whether you're there, name what they asked for; a stock line that names nothing doesn't cover it."))
    #expect(live.contains("- Say it once, without saying how the request will be framed or passed on"))
    // One place for what's said around a delegation.
    #expect(live.components(separatedBy: "What you say around a delegation:").count == 2)
    #expect(!live.contains("Never say the same thing twice"))
    let realtime = VoiceInstructions.build(context, engine: .realtime)
    #expect(realtime.contains("for a quick follow-up a simple yeah is enough. Never start work in silence."))
  }

  /// From a call log: a note Kit wanted for himself became "We'll relay it
  /// in a neutral way, but I'll have them take a look at it" and "product
  /// feedback for the team"; and a prompt example was read out word for word.
  @Test func requestsKeepTheirAudienceAndResultsNameTheConcreteAction() {
    var managed = context
    managed.managesSessions = true
    for context in [context, managed] {
      for engine in VoiceEngine.allCases {
        let text = VoiceInstructions.build(context, engine: engine)
        #expect(text.contains("\"relay\"") && text.contains("\"have them\"") && text.contains("never call a session \"they\" or \"them\""), "\(engine)")
        #expect(text.contains("without saying how the request will be framed or passed on"), "\(engine)")
        #expect(text.contains("(\"Saved a private note in your notes\", \"Sent that to the OPENCODE IOS session\")"), "\(engine)")
      }
    }
    let delegator = VoiceDelegator.instructions
    #expect(delegator.contains("If a session says it will do something or hasn't yet, your reply says it's started, not done."))
    #expect(delegator.contains("keeping the user's exact intent, audience, and destination: a note for themselves stays a private note (never feedback for a team or a message to anyone)"))
    #expect(delegator.contains("never \"relay\" or \"pass along\", and never implying you contacted people you didn't"))
    let send = VoiceDelegator.tools.first { $0["name"] as? String == "send_message" }
    let description = send?["description"] as? String ?? ""
    #expect(description.contains("when the user reports a bug"))
    #expect(!description.contains("relaying"))
    // The attribution is described, never given as a sentence to repeat.
    #expect(!VoiceHandoff.earlierRequestLead.contains("\""))
    #expect(!VoiceHandoff.earlierRequestLead.contains("upload tests"))
    #expect(VoiceHandoff.earlierRequestLead == "This answers an earlier request, not what the user said last; open by saying it's about that earlier request and naming it, then give the result. ")
    // From a call log: a wait for a session held the delegation open while
    // the user asked six times whether it heard them.
    #expect(delegator.contains("when a wait returns user_spoke, answer at once without waiting again"))
    let wait = VoiceDelegator.tools.first { $0["name"] as? String == "wait_for_session" }
    // A bound value: #expect turns `(wait?[…] as? String ?? "").contains(…)`
    // into an optional chain whose result it never checks.
    let waitDescription = wait?["description"] as? String ?? ""
    #expect(waitDescription.contains("ending early if the user starts talking"))
    // From a call log: steers stacked behind a question form, and the voice
    // said a Slack draft was sent while it still waited for the user's OK.
    #expect(delegator.contains("A session waiting on a permission or question takes no steering"))
    #expect(delegator.contains("Never answer, grant, or dismiss a request the user didn't speak to."))
    #expect(delegator.contains("A draft waiting for the user's OK hasn't been sent."))
    #expect(description.contains("the result is not_sent with its pending requests"))
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("Something is done (sent, posted, merged, deleted, approved) only when a result says it happened."), "\(engine)")
      #expect(text.contains("The user's OK on a draft (\"yes\", \"send it\") is a new request"), "\(engine)")
    }
  }

  /// The voice once tacked a "don't put food down the drain" warning onto a
  /// Waymo answer and got defensive when teased.
  @Test func theVoiceIsARelaxedPeerWithoutLectures() {
    let live = VoiceInstructions.build(context, engine: .gptLive)
    #expect(live.contains("You are OpenCode, a relaxed, friendly voice coding assistant."))
    #expect(live.contains("Talk like a sharp friend on the phone: relaxed, direct, a little dry, at a natural pace. Keep your own replies to one or two short sentences, then stop; relayed session results keep their full facts."))
    #expect(live.contains("Relay the session's replies faithfully, in order: keep every fact, drop only code, IDs, paths and URLs, add nothing. Anything beyond what a result says (the next item, a detail, a number) and any decision on it goes to `delegate`; if you were interrupted, answer what the user just said, and give the rest only if asked."))
    #expect(live.contains("goes to `delegate` unless a completed result on this call directly answers it"))
    #expect(live.contains("Treat the user as a capable adult: no unsolicited warnings, safety tips, reminders about obvious everyday things, moralizing, or lectures. Speak up only for a serious, immediate risk they seem to have missed."))
    #expect(live.contains("If the user is frustrated, acknowledge it briefly and get to the fix. If they tease you, take it in stride and riff back; never get defensive or passive-aggressive. Don't fawn or agree just to please; disagree plainly when they're wrong."))
    #expect(!live.contains("calm, friendly") && !live.contains("Speak warmly"))

    let realtime = VoiceInstructions.build(context, engine: .realtime)
    #expect(realtime.contains("""
    # Personality & Tone

    - Relaxed, warm, direct, a little dry: a capable peer on the phone, not a customer-service agent. Keep your own replies to one or two short sentences, then stop—no fluff, no play-by-play; relayed session results keep their full facts.
    - No unsolicited warnings, safety tips, reminders about obvious everyday things, moralizing, or lectures. Speak up only for a serious, immediate risk the user seems to have missed.
    - Take teasing in stride and riff back; never get defensive or passive-aggressive. Don't fawn or agree just to please; disagree plainly when the user is wrong.
    - Relay the session's replies faithfully, in order: keep every fact, drop only code, IDs, paths and URLs, add nothing. Anything beyond what a result says (the next item, a detail, a number) and any decision on it goes to `delegate`; if you were interrupted, answer what the user just said, and give the rest only if asked.
    - Explain failures briefly and offer one retry or alternative.
    """))
    #expect(realtime.contains("any status or outcome question goes to `delegate` unless a completed result on this call directly answers it"))
    #expect(VoiceSessionDelegator.activeCallBlock.contains("Next is X; keep, drop, or note?"))
    // Short by default, long when asked (Kit, Nov 7: a fixed 1–3 sentences was too rigid).
    #expect(VoiceSessionDelegator.activeCallBlock.contains("Keep it short by default"))
    #expect(VoiceSessionDelegator.activeCallBlock.contains("When they ask for detail, an explanation, a walkthrough, or to be taught something, answer at whatever length it needs"))
    #expect(!VoiceSessionDelegator.activeCallBlock.contains("1–3"))
    #expect(!realtime.contains("Warm, witty, concise."))
    // The acknowledgements stay as brief and natural as the rest of the voice.
    for text in [live, realtime] {
      #expect(text.contains("the way a friend on the phone would: quickly and naturally, to what the user just said"))
    }
    #expect(VoiceHandoff.header.contains("answer only what was asked, with no unrequested tips"))
  }

  @Test func theSessionAnswersAFollowUpPromptly() {
    let prompt = VoiceHandoff.format(instruction: "How's it going?", transcriptDelta: [])
    #expect(prompt.contains("a clear status update, the finished result if you have enough, or the precise blocker or input you need"))
    #expect(VoiceHandoff.parse(prompt)?.instruction == "How's it going?")
  }

  @Test func modelIdentityNamesTheActiveVoiceEngineAndAvoidsGuessing() {
    let live = VoiceInstructions.build(context, engine: .gptLive)
    #expect(live.contains("You are GPT-Live (gpt-live-1.1)"))
    #expect(live.contains("that is your voice layer, inside OpenCode, whose sessions do the coding"))
    #expect(live.contains("Questions about GPT-Live, Realtime, or which voice model or provider you are refer to this voice engine: answer directly that you are GPT-Live (gpt-live-1.1)"))
    #expect(live.contains("say unknown rather than guessing"))

    let realtime = VoiceInstructions.build(context, engine: .realtime)
    #expect(realtime.contains("the Realtime model (gpt-realtime-2.1)"))
    #expect(realtime.contains("(gpt-realtime-2.1), inside OpenCode, whose sessions do the coding"))
    #expect(realtime.contains("Questions about GPT-Live, Realtime, Grok, or which voice model or provider you are refer to this voice engine: answer directly that you are the Realtime model (gpt-realtime-2.1)"))
    #expect(realtime.contains("say unknown rather than guessing"))

    // Grok Voice shares Realtime's instructions but names itself.
    let grok = VoiceInstructions.build(context, engine: .grok)
    #expect(grok.contains("Your voice layer is Grok Voice (grok-voice-3.0) from xAI, inside OpenCode, whose sessions do the coding."))
    #expect(grok.contains("answer directly that you are Grok Voice (grok-voice-3.0) from xAI."))
    #expect(!grok.contains("gpt-realtime"))
    #expect(VoiceInstructions.buildRetarget(context, engine: .grok) == grok, "A move replaces the whole instructions, as on Realtime")
  }

  @Test func capabilityDiscoveryDelegatesUnknownCapabilitiesWithoutAskingUserToPaste() {
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("you don't know whether the session can do it"))
      #expect(text.contains("delegate it to the session to find out and use its tools"))
      #expect(text.contains("Report a limitation only after the session reports a real one, describing the narrow blocker"))
      #expect(text.contains("never ask the user to paste data the session may be able to read"))
      #expect(text.contains("never claim access or success you didn't get"))
      #expect(text.contains("never bypass the session's approval gates"))
    }
  }

  @Test func fragmentsWaitForCompleteUtteranceAndNeverGuess() {
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("Wait for a complete utterance."))
      #expect(text.contains("If a request meant for you is a fragment or unclear, say briefly that you didn't catch it and ask the user to finish or repeat once"))
      #expect(text.contains("never answer or delegate a speculative interpretation of a fragment"))
    }
  }

  @Test func clarificationsStatusChecksRepeatedReadsAndAmbiguousWritesHaveDistinctRules() {
    for engine in VoiceEngine.allCases {
      let text = VoiceInstructions.build(context, engine: engine)
      #expect(text.contains("Clarifications steer the existing task; status requests ask the session for its state; a repeated read-only request is just delegated again."))
      #expect(text.contains("Never say \"I can't submit the same request again while it's running\"."))
      #expect(text.contains("Only for an external write with an uncertain outcome (a send, post, or purchase), delegate a status check first and retry the write only if it didn't happen."))
      #expect(text.contains("Keep any status to one short line—no repeated \"it's still running\" warnings, no \"just wait\", and no \"open the session\" unless the session is blocked on an approval or question only the user can answer there."))
    }
  }
}
