package ai.opencode.feature.transcript.rows

import ai.opencode.core.sharing.TranscriptVerbosity
import ai.opencode.core.strings.localized
import ai.opencode.core.strings.localizedPlural
import ai.opencode.feature.transcript.R
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodeQuestion
import ai.opencode.server.model.OpenCodeToolCall
import ai.opencode.server.model.OpenCodeTranscriptItem
import ai.opencode.server.model.TranscriptNoticeKind
import ai.opencode.server.model.nonEmpty
import androidx.compose.runtime.Immutable

/**
 * What a Used N group shows: one row per tool in a band, with consecutive reads merged into one row
 * and notices kept where they arrived. Pure, so the merging and labels stay apart from the views.
 */
@Immutable
data class InlineToolRow(
    /** The first member's transcript item ID: it keys the row's disclosure. */
    val id: String,
    val memberIDs: List<String>,
    val kind: Kind,
) {
    sealed interface Kind {
        data class Tool(val call: OpenCodeToolCall) : Kind
        /** Consecutive settled reads: “Read .config, README.md, …”. */
        data class Reads(val calls: List<OpenCodeToolCall>) : Kind
        data class Notice(val text: String, val isError: Boolean) : Kind
        data class Thought(val text: String, val inProgress: Boolean = false) : Kind
    }

    val name: String
        get() = when (kind) {
            is Kind.Tool -> kind.call.displayName
            is Kind.Reads -> localized(R.string.transcript_tool_read)
            is Kind.Notice -> TranscriptNoticeKind.headingOfNotice(kind.text)
            is Kind.Thought -> localized(if (kind.inProgress) R.string.transcript_thinking else R.string.transcript_thought)
        }

    val detail: String?
        get() = when (kind) {
            is Kind.Tool -> detail(kind.call)
            is Kind.Reads -> kind.calls.mapNotNull(::detail).joinToString(", ").nonEmpty
            is Kind.Notice -> kind.text.split(" · ").drop(1).joinToString(" · ").nonEmpty
            is Kind.Thought -> if (kind.inProgress) summaryTitle(kind.text) else thoughtTitle(kind.text)
        }

    /** Only commands are mono. */
    val detailIsCommand: Boolean get() = (kind as? Kind.Tool)?.call?.isShell == true

    val isFailed: Boolean
        get() = when (kind) {
            is Kind.Tool -> kind.call.status == OpenCodeToolCall.Status.Error && kind.call.decline == null
            is Kind.Reads, is Kind.Thought -> false
            is Kind.Notice -> kind.isError
        }

    val isRunning: Boolean
        get() = when (kind) {
            is Kind.Tool -> kind.call.status == OpenCodeToolCall.Status.Running || kind.call.status == OpenCodeToolCall.Status.Streaming
            is Kind.Thought -> kind.inProgress
            is Kind.Reads -> kind.calls.any { it.status != OpenCodeToolCall.Status.Completed }
            is Kind.Notice -> false
        }

    val isDenied: Boolean get() = (kind as? Kind.Tool)?.call?.decline != null

    /** How many times in a row a Code Mode script made this call, when more than once. */
    val repeatCount: Int?
        get() = ((kind as? Kind.Tool)?.call?.metadata?.get(REPEAT_COUNT) as? OpenCodeJSONValue.Number)?.value?.toInt()

    /** Whether the row starts with its detail open at [verbosity]: shell output, file changes and thoughts at High. */
    fun startsOpen(verbosity: TranscriptVerbosity): Boolean {
        if (verbosity != TranscriptVerbosity.High) return false
        return when (kind) {
            is Kind.Tool -> {
                val call = kind.call
                if (call.isShell) call.output.isNotEmpty() || call.error != null
                else call.isEdit && (call.fileChanges.any { it.patch != null } || call.input.obj?.get("oldString") != null || call.name == "write" || call.error != null)
            }
            is Kind.Thought -> true
            is Kind.Reads, is Kind.Notice -> false
        }
    }

    companion object {
        private const val REPEAT_COUNT = "repeatCount"

        private const val FLATTEN_LIMIT = 10

        /**
         * A Code Mode script as the tools it called. An edit that changed a file becomes that file's
         * Edit where the call was, and changes no call accounts for follow the calls. A script still
         * being written, with no calls, or with more than [FLATTEN_LIMIT] different ones stays one
         * Execute item.
         */
        fun flattened(items: List<OpenCodeTranscriptItem>): List<OpenCodeTranscriptItem> {
            val result = mutableListOf<OpenCodeTranscriptItem>()
            for (item in items) {
                val script = (item as? OpenCodeTranscriptItem.Tool)?.call
                val calls = if (script == null) emptyList() else scriptCalls(script)
                if (script == null || calls.isEmpty() || calls.size > FLATTEN_LIMIT) {
                    result += item
                    continue
                }
                val failed = script.status == OpenCodeToolCall.Status.Error || script.metadata["error"] == OpenCodeJSONValue.Bool(true)
                val error = if (failed) script.error ?: script.output.joinToString("\n").trim().nonEmpty else null
                val lastFailed = calls.last().status == OpenCodeToolCall.Status.Error
                val files = script.fileChanges
                val placed = BooleanArray(files.size)
                for ((index, call) in calls.withIndex()) {
                    val id = "${item.id}:call:$index"
                    if (files.isNotEmpty() && call.isEdit && call.status == OpenCodeToolCall.Status.Completed) {
                        val match = files.indices.firstOrNull { !placed[it] && samePath(files[it].path, call.inputPath) } ?: continue
                        placed[match] = true
                        result += OpenCodeTranscriptItem.Tool(id, script.change(files[match]))
                        continue
                    }
                    val shown = if (index == calls.lastIndex && lastFailed) call.copy(error = error) else call
                    result += OpenCodeTranscriptItem.Tool(id, shown)
                }
                for ((index, file) in files.withIndex()) {
                    if (!placed[index]) result += OpenCodeTranscriptItem.Tool("${item.id}:file:$index", script.change(file))
                }
                if (error != null && !lastFailed) {
                    val thrown = script.inner("execute", OpenCodeToolCall.Status.Error, OpenCodeJSONValue.Object(emptyMap())).copy(error = error)
                    result += OpenCodeTranscriptItem.Tool("${item.id}:error", thrown)
                }
            }
            return result
        }

        private fun OpenCodeToolCall.change(file: OpenCodeToolCall.FileChange): OpenCodeToolCall =
            inner(
                "edit",
                OpenCodeToolCall.Status.Completed,
                OpenCodeJSONValue.Object(mapOf("path" to OpenCodeJSONValue.Str(file.path))),
                mapOf("files" to OpenCodeJSONValue.Array(listOf(OpenCodeJSONValue.Object(listOfNotNull(
                    "file" to OpenCodeJSONValue.Str(file.path),
                    file.patch?.let { "patch" to OpenCodeJSONValue.Str(it) },
                ).toMap())))),
            )

        private fun samePath(file: String, input: String?): Boolean =
            input != null && (file == input || file.endsWith("/$input") || input.endsWith("/$file"))

        private fun scriptCalls(script: OpenCodeToolCall): List<OpenCodeToolCall> {
            if (script.name != "execute" || script.status == OpenCodeToolCall.Status.Streaming) return emptyList()
            val values = (script.metadata["toolCalls"] as? OpenCodeJSONValue.Array)?.values ?: return emptyList()
            val calls = mutableListOf<OpenCodeToolCall>()
            var repeats = 1
            for (value in values) {
                val name = value.obj?.get("tool")?.string ?: continue
                val status = OpenCodeToolCall.Status.tool(value.obj?.get("status")?.string)
                val input = value.obj?.get("input") as? OpenCodeJSONValue.Object ?: OpenCodeJSONValue.Object(emptyMap())
                val last = calls.lastOrNull()
                if (last != null && last.name == name && last.input == input) {
                    repeats += 1
                    val merged = if (last.status == OpenCodeToolCall.Status.Running) last.status else status
                    calls[calls.lastIndex] = last.copy(status = merged, metadata = mapOf(REPEAT_COUNT to OpenCodeJSONValue.Number(repeats.toDouble())))
                    continue
                }
                repeats = 1
                calls += script.inner(name, status, input)
            }
            return calls
        }

        private fun OpenCodeToolCall.inner(
            name: String,
            status: OpenCodeToolCall.Status,
            input: OpenCodeJSONValue,
            metadata: Map<String, OpenCodeJSONValue> = emptyMap(),
        ) = copy(name = name, status = status, input = input, output = emptyList(), error = null, errorType = null, metadata = metadata, images = null, videos = null)

        /**
         * The group's rows in order. Back-to-back reads merge, so only a failed read keeps its
         * own row.
         */
        fun rows(items: List<OpenCodeTranscriptItem>): List<InlineToolRow> {
            val rows = mutableListOf<InlineToolRow>()
            for (item in items) {
                when (item) {
                    is OpenCodeTranscriptItem.Tool -> {
                        val call = item.call
                        val last = rows.lastOrNull()
                        if (isMergeableRead(call) && last != null) {
                            val kind = last.kind
                            if (kind is Kind.Reads) {
                                rows[rows.lastIndex] = last.copy(kind = Kind.Reads(kind.calls + call), memberIDs = last.memberIDs + item.id)
                                continue
                            }
                            if (kind is Kind.Tool && isMergeableRead(kind.call)) {
                                rows[rows.lastIndex] = last.copy(kind = Kind.Reads(listOf(kind.call, call)), memberIDs = last.memberIDs + item.id)
                                continue
                            }
                        }
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Tool(call))
                    }
                    is OpenCodeTranscriptItem.Notice ->
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Notice(item.text, item.isError))
                    is OpenCodeTranscriptItem.Reasoning ->
                        rows += InlineToolRow(item.id, listOf(item.id), Kind.Thought(item.text, item.inProgress))
                    else -> continue
                }
            }
            return rows
        }

        /** A reasoning summary's leading `**Title**` line, or the thought's first line. */
        fun thoughtTitle(text: String): String? = summaryTitle(text) ?: text.lineSequence().firstOrNull()?.trim()?.nonEmpty

        /** The thought without the summary title its row already shows, and nothing while that title is arriving. */
        fun thoughtBody(text: String, inProgress: Boolean = false): String {
            if (inProgress && text.startsWith("**") && '\n' !in text) return ""
            if (summaryTitle(text) == null) return text
            return text.substringAfter('\n', "").trim().ifEmpty { text }
        }

        private fun summaryTitle(text: String): String? {
            val line = text.lineSequence().firstOrNull()?.trim() ?: return null
            if (!line.startsWith("**") || !line.endsWith("**") || line.length <= 4) return null
            val title = line.substring(2, line.length - 2).trim()
            return if (title.isEmpty() || title.contains("**")) null else title
        }

        private fun isMergeableRead(call: OpenCodeToolCall): Boolean =
            call.name == "read" && call.status != OpenCodeToolCall.Status.Error

        /**
         * A row's one-line detail. Code Mode's `execute` names the tools its script called (or the
         * catalog search it ran), never its code; a skill names the skill.
         */
        fun detail(call: OpenCodeToolCall): String? {
            val input = call.input.obj
            fun string(key: String): String? = input?.get(key)?.string?.trim()?.nonEmpty
            return when (call.name) {
                "execute" -> {
                    val code = string("code") ?: return null
                    val tools = OpenCodeToolCall.calledTools(code)
                    if (tools.isNotEmpty()) return tools.joinToString(", ")
                    val lookup = catalogSearch(code) ?: return null
                    if (lookup.contains(" ")) localized(R.string.transcript_tool_search_quoted, lookup) else localized(R.string.transcript_tool_search, lookup)
                }
                "skill" -> string("id") ?: string("name") ?: call.metadata["name"]?.string?.nonEmpty
                else -> call.subtitle
            }
        }

        private val SEARCH_CALL = Regex("""\bsearch\s*\(\s*\{([^}]*)\}""")

        /** What a Code Mode `search({ namespace, query })` looked up: the namespace when it names one, else the query. */
        fun catalogSearch(code: String): String? {
            val arguments = SEARCH_CALL.find(code)?.groupValues?.get(1) ?: return null
            fun value(key: String): String? {
                val found = Regex("""\b$key\s*:\s*["'`]([^"'`]+)["'`]""").find(arguments) ?: return null
                return found.groupValues[1].trim().nonEmpty
            }
            return value("namespace") ?: value("query")
        }
    }
}

/**
 * The collapsed Used N header: “Used 12 tools”, or “Used 12 tools · 1 failed” in red when a call
 * failed.
 */
@Immutable
data class InlineToolGroupHeader(
    val title: String,
    val failed: Int,
    /** The existing quiet cue: failed notices, or Denied. */
    val cue: String?,
    /** A lone thought's title. */
    val detail: String? = null,
    val isRunning: Boolean = false,
) {
    val spoken: String
        get() {
            var spoken = title
            if (detail != null) spoken = localized(R.string.transcript_spoken_pair, spoken, detail)
            if (failed > 0) spoken = localized(R.string.transcript_spoken_pair, spoken, localized(R.string.transcript_tool_group_failed_count, failed))
            if (cue != null) spoken = localized(R.string.transcript_spoken_pair, spoken, cue)
            return spoken
        }

    companion object {
        operator fun invoke(items: List<OpenCodeTranscriptItem>): InlineToolGroupHeader {
            if (items.singleOrNull() is OpenCodeTranscriptItem.Reasoning) {
                val row = InlineToolRow.rows(items)[0]
                return InlineToolGroupHeader(row.name, 0, null, row.detail, row.isRunning)
            }
            val (label, cue) = ToolGroupLabel.of(items)
            val failed = items.count { item ->
                val call = (item as? OpenCodeTranscriptItem.Tool)?.call ?: return@count false
                call.status == OpenCodeToolCall.Status.Error && call.decline == null
            }
            return InlineToolGroupHeader(label, failed, cue)
        }
    }
}

object ToolGroupLabel {
    /**
     * The collapsed row's label and quiet cue. With tools, “Used 12 tools”; a lone notice says
     * what it was (“Shell finished”), several of one kind are counted (“2 subagents finished”),
     * and any other notices are Updates.
     */
    fun of(tools: List<OpenCodeTranscriptItem>): Pair<String, String?> {
        val toolCount = tools.count { it is OpenCodeTranscriptItem.Tool }
        val thoughtCount = tools.count { it is OpenCodeTranscriptItem.Reasoning }
        if (toolCount == 0 && thoughtCount > 0) {
            return localizedPlural(R.plurals.transcript_thought_count, thoughtCount, thoughtCount) to failedNotices(tools)
        }
        if (toolCount == 0) {
            val notices = tools.filterIsInstance<OpenCodeTranscriptItem.Notice>()
                .map { TranscriptNoticeKind.headingOfNotice(it.text) to it.kind }
            // The label already says what failed.
            if (notices.size == 1) return notices[0].first to null
            val kind = notices.firstOrNull()?.second
            if (kind != null && notices.all { it.second == kind }) return kind.count(notices.size) to null
            return localized(R.string.transcript_tool_group_updates) to failedNotices(tools)
        }
        val denied = tools.any { (it as? OpenCodeTranscriptItem.Tool)?.call?.decline == OpenCodeToolCall.Decline.Denied }
        // A denied call is an answer: a quiet cue, like a failed notice's.
        return localizedPlural(R.plurals.transcript_tool_group_used, toolCount, toolCount) to (failedNotices(tools) ?: if (denied) localized(R.string.transcript_tool_denied) else null)
    }

    /**
     * The collapsed row's quiet cue: what failed among the group's background shell and subagent
     * notices (“Shell failed”), which the TUI and desktop keep in view.
     */
    fun failedNotices(tools: List<OpenCodeTranscriptItem>): String? {
        val headings = mutableListOf<String>()
        for (item in tools) {
            if (item !is OpenCodeTranscriptItem.Notice || !item.isError) continue
            val heading = TranscriptNoticeKind.headingOfNotice(item.text)
            if (heading !in headings) headings += heading
        }
        return if (headings.isEmpty()) null else headings.joinToString(", ")
    }
}

/**
 * An answered question in the band: the draft or question as a muted quote, then every option in
 * the order offered (yours primary with a ✓, the rest tertiary) and anything typed. A quoted draft
 * at the end of a question becomes the quote, and a stray “?” after its closing quote is dropped.
 */
object InlineQuestion {
    @Immutable
    data class Line(val text: String, val kind: Kind) {
        enum class Kind {
            /** A form's question title, when there are several. */
            Header,
            /** The draft or question, muted. */
            Prompt,
            /** What you chose or typed: primary, with a ✓. */
            Chosen,
            /** An option you didn't pick: tertiary. */
            Unchosen,
            /** What you decided without choosing (Dismissed): primary. */
            Decision,
            /** What the agent reports, or your reason: secondary. */
            Note,
        }
    }

    private val QUOTED_DRAFT = Regex("""(?s)(.*?)[:\s]*["“]([^"”]{20,})["”]\s*\??""")

    fun quote(text: String): String {
        val trimmed = text.trim()
        // Long enough to be a draft, so “Keep "A" or "B"?” stays a question.
        QUOTED_DRAFT.matchEntire(trimmed)?.let { return it.groupValues[2].trim() }
        return trimmed
    }

    /** Each question's option labels, aligned with `OpenCodeToolCall.questions`. */
    fun options(call: OpenCodeToolCall): List<List<String>> {
        val values = (call.input.obj?.get("questions") as? OpenCodeJSONValue.Array)?.values ?: return emptyList()
        return values.mapNotNull { value ->
            val obj = value.obj ?: return@mapNotNull null
            obj["question"]?.string?.trim()?.nonEmpty ?: return@mapNotNull null
            val options = (obj["options"] as? OpenCodeJSONValue.Array)?.values ?: return@mapNotNull emptyList()
            options.mapNotNull { (it.obj?.get("label")?.string ?: it.string)?.nonEmpty }
        }
    }

    fun lines(
        questions: List<OpenCodeQuestion>,
        options: List<List<String>>,
        answers: List<List<String>>,
        dismissed: Boolean,
        reason: String?,
    ): List<Line> {
        val lines = mutableListOf<Line>()
        for ((index, question) in questions.withIndex()) {
            if (questions.size > 1 && question.header.isNotEmpty()) lines += Line(question.header, Line.Kind.Header)
            lines += Line(quote(question.question), Line.Kind.Prompt)
            val offered = options.getOrNull(index) ?: emptyList()
            val picked = if (dismissed || index >= answers.size) emptyList() else answers[index]
            for (option in offered) lines += Line(option, if (option in picked) Line.Kind.Chosen else Line.Kind.Unchosen)
            for (typed in picked) {
                if (typed in offered) continue
                lines += Line(if (offered.isEmpty()) typed else localized(R.string.transcript_quoted, typed), Line.Kind.Chosen)
            }
            if (!dismissed && picked.isEmpty()) lines += Line(localized(R.string.transcript_question_no_answer), Line.Kind.Note)
        }
        if (dismissed) {
            lines += Line(localized(R.string.transcript_question_dismissed), Line.Kind.Decision)
            if (reason != null) lines += Line(localized(R.string.transcript_quoted, reason), Line.Kind.Note)
        }
        return lines
    }
}

/** The settled question row's words: the header, then the answer. */
@Immutable
data class QuestionRowSummary(
    val questions: List<OpenCodeQuestion>,
    val answers: List<List<String>>,
    val decline: OpenCodeToolCall.Decline?,
    val reason: String?,
) {
    constructor(questions: List<OpenCodeQuestion>, call: OpenCodeToolCall) :
        this(questions, call.questionAnswers, call.decline, call.declineReason)

    /** The leading, quieter part and the answer that follows it. */
    val parts: Pair<String, String?>
        get() {
            val header = questions.firstOrNull()?.header?.nonEmpty ?: localized(R.string.transcript_question)
            if (questions.size > 1) {
                val count = questions.size
                if (decline == null) return localizedPlural(R.plurals.transcript_question_answered_count, count, count) to null
                return localizedPlural(R.plurals.transcript_question_count, count, count) to localized(R.string.transcript_question_dismissed)
            }
            if (decline != null) return header to localized(R.string.transcript_question_dismissed)
            return header to answer(0)
        }

    val spoken: String
        get() {
            val (lead, value) = parts
            return value?.let { localized(R.string.transcript_spoken_pair, lead, it) } ?: lead
        }

    fun answer(index: Int): String {
        if (decline != null) return reason ?: localized(R.string.transcript_question_dismissed)
        val values = answers.getOrNull(index) ?: emptyList()
        return if (values.isEmpty()) localized(R.string.transcript_question_no_answer) else values.joinToString(", ")
    }
}
