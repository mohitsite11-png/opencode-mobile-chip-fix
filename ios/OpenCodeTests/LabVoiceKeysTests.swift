import Sharing
import Testing

@testable import OpenCode

#if DEBUG
@MainActor
struct LabVoiceKeysTests {
  @Test func seedsKeysAtLaunchAndNoneClears() {
    @Shared(.openAIAPIKey) var openAI: String?
    @Shared(.xaiAPIKey) var xAI: String?
    $xAI.withLock { $0 = "old" }
    LabVoiceKeys.seed(["OPENCODE_LAB_OPENAI_KEY": "sk-lab", "OPENCODE_LAB_XAI_KEY": "NONE"])
    #expect(openAI == "sk-lab")
    #expect(xAI == nil)
    LabVoiceKeys.seed([:])
    #expect(openAI == "sk-lab")
  }
}
#endif
