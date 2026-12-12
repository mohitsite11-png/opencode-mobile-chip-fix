import Foundation
import Testing
@testable import OpenCode

/// Kit's call (Oct 25): "Hi, baby" to his son got "Hey! Still going?", and
/// "Hi, you, boy" a laugh and "Hey.". GPT-Live takes its turns itself (no
/// `create_response` or turn-detection setting exists), so its instructions
/// are the only lever: speech that isn't for the voice agent gets nothing.
struct VoiceLayLowTests {
  private let context = VoiceInstructions.Context(
    sessionTitle: "HOME", directoryName: "home", recentMessages: [], previousTail: [], managesSessions: true
  )

  private var prompts: [String] {
    [
      VoiceInstructions.buildLive(context),
      VoiceInstructions.build(context, engine: .realtime),
      VoiceInstructions.build(context, engine: .grok),
      VoiceInstructions.build(context, route: .server(.geminiLive)),
    ]
  }

  @Test func speechThatIsntForTheAgentGetsNoReply() {
    let section = VoiceInstructions.whatYouHearSection
    for prompt in prompts { #expect(prompt.contains(section)) }
    #expect(section.contains("Speech aimed at someone else (a child, a pet, another person, a TV)"))
    #expect(section.contains("a greeting or pet name mid-call (\"Hi, baby\", \"Hey, buddy\", \"Hi, you, boy\")"))
    #expect(section.contains("a muttered aside, background talk, and speech that makes no sense get no reply at all: keep listening"))
    #expect(section.contains("No greeting back, no laugh, no \"Still going?\", no comment, no question, no offer, and never delegate it."))
    #expect(section.contains("When you can't tell whether speech is for you, say nothing"))
    #expect(section.contains("A greeting at the start of the call, or one that names you, is for you."))
    #expect(section.contains("Only when the user is clearly asking you for something and you missed part of it, say \"Sorry, I didn't catch that.\""))
    #expect(section.contains("Never invent a request for speech you didn't follow"))
  }

  /// The rules that let it answer: side talk got "a word at most",
  /// commentary and every greeting a reply, and any unclear speech a
  /// "didn't catch that".
  @Test func noRuleStillInvitesAReplyToSideTalk() {
    for prompt in prompts {
      #expect(!prompt.contains("a word at most"))
      #expect(!prompt.contains("Incomplete fragments and commentary get a conversational reply"))
      #expect(!prompt.contains("If what you have is a fragment or unclear"))
      #expect(!prompt.contains("such as greetings, small talk"))
      #expect(!prompt.contains("Answer greetings, small talk"))
      #expect(prompt.contains("If a request meant for you is a fragment or unclear"))
      #expect(prompt.contains("Speech that makes no sense, or may be meant for someone else, gets silence instead."))
    }
  }

  /// GPT-Live's documented "Selected requests only" control ("Otherwise,
  /// keep listening"), ranked with its turn policies ahead of delegation,
  /// and no backchannels over the user.
  @Test func gptLiveKeepsListeningUnlessTalkedTo() throws {
    let live = VoiceInstructions.buildLive(context)
    let attention = try #require(live.range(of: "Attention policy: Respond when the user talks to you or asks you for something. Otherwise, keep listening and say nothing"))
    let delegation = try #require(live.range(of: "Delegation policy:"))
    #expect(attention.lowerBound < delegation.lowerBound)
    #expect(live.contains("Backchannel policy: No backchannels. While the user is talking, stay silent"))
    // Kit's Oct 30 call: "Okay." and a chuckle over his words, and an update
    // spoken over his dictation.
    #expect(live.contains("Turn-taking policy: The user often dictates long requests and messages, pausing to think."))
    #expect(live.contains("if the user starts talking while you give one, stop at once"))
    #expect(live.contains("- The speech isn't meant for you or makes no sense: say nothing (What You Hear)."))
    #expect(live.contains("such as greetings meant for you, small talk"))
  }

  /// Realtime answers every turn its VAD ends, so a goodbye to a child
  /// mustn't end the call either.
  @Test func realtimeAnswersOnlyRequestsMadeToIt() {
    let realtime = VoiceInstructions.build(context, engine: .realtime)
    #expect(realtime.contains("Delegate only actual requests made to you. Commentary to you gets a conversational reply; speech not meant for you gets none (What You Hear)."))
    #expect(realtime.contains("Answer greetings meant for you, small talk"))
    #expect(realtime.contains("A goodbye to someone else (\"Bye, Keanu\") isn't one."))
  }
}
