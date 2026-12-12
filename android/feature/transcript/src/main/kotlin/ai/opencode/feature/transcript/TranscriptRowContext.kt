package ai.opencode.feature.transcript

import ai.opencode.core.sharing.TranscriptVerbosity
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeRunError
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf

/** Per-row values the list hands each row beside its entry. Equal props skip recomposition. */
@Immutable
data class RowProps(
    val canSendNow: Boolean = false,
    val canEditMessage: Boolean = false,
    /** The running reply's last text row: streamed text there holds its lines. */
    val isGrowing: Boolean = false,
    val runErrorActions: List<OpenCodeRunError.Action> = emptyList(),
    val subagents: Map<String, TranscriptSubagent> = emptyMap(),
    /** The targets of the session IDs this row reported showing. */
    val sessionLinks: Map<String, SessionLinkTarget> = emptyMap(),
)

/**
 * View-local row state (tool, compaction, Show More, link-list disclosure) owned by the list, never
 * by a row: a row leaving the screen and coming back (LazyColumn disposes it) keeps what the reader
 * opened. Snapshot-backed maps, so only rows reading an ID recompose when it toggles.
 */
@Stable
class TranscriptDisclosureState(verbosity: TranscriptVerbosity = TranscriptVerbosity.Low) {
    var verbosity by mutableStateOf(verbosity)
        private set

    /** What the reader opened (true) or closed (false), by ID. A row they never touched isn't here. */
    private val choices = Kind.entries.map { mutableStateMapOf<String, Boolean>() }

    /**
     * Set by the list: runs a toggle in a row as one motion. Without it the change lands at once.
     * Arguments: row ID, opening, cross-fades, the toggle itself.
     */
    var animateToggle: ((entryID: String, opening: Boolean, crossFades: Boolean, toggle: () -> Unit) -> Unit)? = null

    enum class Kind { ToolGroups, Tools, Compactions, UserMessages, LinkLists }

    /** The reader's choice for [id], or how the row starts until they make one. */
    fun isOpen(kind: Kind, id: String, startsOpen: Boolean = false): Boolean = choices[kind.ordinal][id] ?: startsOpen

    fun setOpen(kind: Kind, id: String, open: Boolean) {
        choices[kind.ordinal][id] = open
    }

    /** Opens or closes [id] in the row for [entryID]. */
    fun toggle(kind: Kind, id: String, entryID: String, crossFades: Boolean = false, startsOpen: Boolean = false) {
        val opening = !isOpen(kind, id, startsOpen)
        val toggle = { setOpen(kind, id, opening) }
        animateToggle?.invoke(entryID, opening, crossFades, toggle) ?: toggle()
    }

    /** A new level shows every tool the way that level starts it. */
    fun changeVerbosity(level: TranscriptVerbosity) {
        if (level == verbosity) return
        verbosity = level
        choices[Kind.ToolGroups.ordinal].clear()
        choices[Kind.Tools.ordinal].clear()
    }

    companion object {
        /**
         * For the list's `rememberSaveable`: what the reader opened outlives the activity being
         * recreated (a dark mode switch, font size, process death). The list is keyed by session,
         * so each session keeps its own.
         */
        val Saver: Saver<TranscriptDisclosureState, Any> = listSaver<TranscriptDisclosureState, ArrayList<String>>(
            save = { state ->
                val saved = ArrayList<ArrayList<String>>()
                saved.add(arrayListOf(state.verbosity.name))
                for (kind in Kind.entries) {
                    val opened = ArrayList<String>()
                    val closed = ArrayList<String>()
                    for ((id, open) in state.choices[kind.ordinal]) {
                        if (open) opened.add(id) else closed.add(id)
                    }
                    saved.add(opened)
                    saved.add(closed)
                }
                saved
            },
            restore = { saved ->
                val level = TranscriptVerbosity.entries.firstOrNull { it.name == saved[0].firstOrNull() } ?: TranscriptVerbosity.Low
                val state = TranscriptDisclosureState(level)
                for (kind in Kind.entries) {
                    for (id in saved[1 + kind.ordinal * 2]) state.setOpen(kind, id, true)
                    for (id in saved[2 + kind.ordinal * 2]) state.setOpen(kind, id, false)
                }
                state
            },
        )
    }
}

/** What every transcript row reads from its surroundings. */
@Stable
class TranscriptRowContext(
    val server: OpenCodeServer?,
    val sessionID: String?,
    val directory: String?,
    val disclosure: TranscriptDisclosureState,
    val send: (TranscriptAction) -> Unit,
    /** Image previews inside the transcript; other Markdown surfaces show cards. */
    val imagePreviews: Boolean = true,
)

val LocalTranscriptRowContext = staticCompositionLocalOf {
    TranscriptRowContext(server = null, sessionID = null, directory = null, disclosure = TranscriptDisclosureState(), send = {})
}
