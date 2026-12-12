package ai.opencode.core.sharing

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** Settings › Sessions › Verbosity: how much of a run of tool calls the transcript starts with open. */
@Serializable
enum class TranscriptVerbosity {
    /** One “Used N tools” line. */
    @SerialName("low") Low,

    /** A line for each tool call. */
    @SerialName("medium") Medium,

    /** A line for each tool call, with shell commands, edits and thoughts open. */
    @SerialName("high") High,
}
