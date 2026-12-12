package ai.opencode.feature.transcript.rows

import ai.opencode.core.sharing.TranscriptVerbosity
import ai.opencode.feature.media.DiffPreviewLines
import ai.opencode.feature.transcript.TranscriptDisclosureState
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodeQuestion
import ai.opencode.server.model.OpenCodeToolCall
import ai.opencode.server.model.OpenCodeTranscriptItem
import ai.opencode.server.model.TranscriptNoticeKind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID

private fun call(
    name: String,
    input: Map<String, OpenCodeJSONValue> = emptyMap(),
    status: OpenCodeToolCall.Status = OpenCodeToolCall.Status.Completed,
    startedAt: Instant? = null,
    completedAt: Instant? = null,
) = OpenCodeToolCall(
    callID = UUID.randomUUID().toString(), name = name, status = status, input = OpenCodeJSONValue.Object(input), output = emptyList(),
    error = if (status == OpenCodeToolCall.Status.Error) "exit 101" else null, metadata = emptyMap(),
    startedAt = startedAt, completedAt = completedAt,
)

private fun tool(id: String, call: OpenCodeToolCall): OpenCodeTranscriptItem = OpenCodeTranscriptItem.Tool(id, call)

private fun read(id: String, path: String, status: OpenCodeToolCall.Status = OpenCodeToolCall.Status.Completed) =
    tool(id, call("read", mapOf("path" to OpenCodeJSONValue.Str(path)), status = status))

private fun str(value: String) = OpenCodeJSONValue.Str(value)

class InlineRowsTests {
    @Test fun consecutiveReadsMergeIntoOneRow() {
        val rows = InlineToolRow.rows(listOf(
            tool("t1", call("shell", mapOf("command" to str("rg -l approvedChannels")))),
            read("r1", "~/.config"),
            read("r2", "~/code/chat-tools/README.md"),
            read("r3", "~/code"),
            tool("t2", call("shell", mapOf("command" to str("cargo test --locked")))),
            read("r4", "src/main.rs"),
        ))
        assertEquals(listOf("t1", "r1", "t2", "r4"), rows.map { it.id })
        assertEquals("Read", rows[1].name)
        assertEquals(".config, README.md, code", rows[1].detail)
        assertEquals(listOf("r1", "r2", "r3"), rows[1].memberIDs)
        assertEquals("A lone read stays a plain row", "main.rs", rows[3].detail)
        assertTrue("Only commands are mono", rows[0].detailIsCommand && !rows[1].detailIsCommand)
    }

    @Test fun aThoughtIsARowNamedByItsFirstLine() {
        val thoughts = listOf(
            OpenCodeTranscriptItem.Reasoning("m-reasoning-0", "**Checking the build**\n\nThe cache looks stale."),
            OpenCodeTranscriptItem.Reasoning("m-reasoning-1", "Run it again."),
        )
        val rows = InlineToolRow.rows(listOf(thoughts[0], read("r1", "src/main.rs"), thoughts[1]))
        assertEquals(listOf("Thought", "Read", "Thought"), rows.map { it.name })
        assertEquals(listOf("Checking the build", "main.rs", "Run it again."), rows.map { it.detail })
        assertEquals("Tools are what a group counts", "Used 1 tool", ToolGroupLabel.of(listOf(thoughts[0], read("r1", "src/main.rs"))).first)
        assertEquals("2 thoughts", ToolGroupLabel.of(thoughts).first)
        val alone = InlineToolGroupHeader(thoughts.take(1))
        assertEquals("A lone thought reads as its row", "Thought" to "Checking the build", alone.title to alone.detail)
        assertEquals("The row already shows a summary's title", "The cache looks stale.", InlineToolRow.thoughtBody(thoughts[0].text))
        assertEquals("Run it again.", InlineToolRow.thoughtBody(thoughts[1].text))
        assertEquals("A title still arriving isn't the thought", listOf("", "", "Next"), listOf("**Checking the", "**Checking the build**", "**Checking the build**\n\nNext").map { InlineToolRow.thoughtBody(it, inProgress = true) })
        val streaming = InlineToolRow.rows(listOf(thoughts[1].copy(inProgress = true)))
        assertTrue("A thought still arriving reads as running", streaming[0].isRunning && !rows[2].isRunning)
        assertEquals("Thinking", streaming[0].name)
        assertNull("Only a finished thought is named by its first line", streaming[0].detail)
        val titled = InlineToolGroupHeader(listOf(thoughts[0].copy(inProgress = true)))
        assertEquals("Thinking, Checking the build", titled.spoken)
        assertTrue(titled.isRunning)
    }

    @Test fun failedReadsKeepTheirOwnRows() {
        val rows = InlineToolRow.rows(listOf(
            read("r1", "a.md"),
            read("r2", "missing.md", status = OpenCodeToolCall.Status.Error),
            read("r3", "b.md"),
            read("r4", "c.md", status = OpenCodeToolCall.Status.Running),
        ))
        assertEquals(listOf("r1", "r2", "r3"), rows.map { it.id })
        assertTrue(rows[1].isFailed && !rows[1].isRunning)
        assertEquals("A running read joins the row it will end up in", listOf("r3", "r4"), rows[2].memberIDs)
        assertEquals("b.md, c.md", rows[2].detail)
        assertTrue(rows[2].isRunning && !rows[2].isFailed)
    }

    @Test fun noticesStayInPlaceBetweenTools() {
        val rows = InlineToolRow.rows(listOf(
            read("r1", "a.md"),
            OpenCodeTranscriptItem.Notice(
                id = "n1", text = "Explore finished · Found the config",
                kind = TranscriptNoticeKind(TranscriptNoticeKind.Source.Subagent, TranscriptNoticeKind.Outcome.Finished),
            ),
            read("r2", "b.md"),
        ))
        assertEquals("A notice breaks a run of reads", listOf("r1", "n1", "r2"), rows.map { it.id })
        assertEquals("Explore finished", rows[1].name)
        assertEquals("Found the config", rows[1].detail)
    }

    @Test fun executeNamesTheToolsItsScriptCalled() {
        val send = call("execute", mapOf("code" to str("return await tools.slack.send({ channel: '#people-ops', text })")))
        assertEquals("slack.send", InlineToolRow.detail(send))
        val both = call("execute", mapOf("code" to str("await tools[\"slack\"].search({}); return tools.slack.send({})")))
        assertEquals("slack.search, slack.send", InlineToolRow.detail(both))
    }

    @Test fun executeNamesItsCatalogSearchNeverItsCode() {
        val namespace = call("execute", mapOf("code" to str("return search({ namespace: 'slack', query: 'reply in thread' })")))
        assertEquals("search slack", InlineToolRow.detail(namespace))
        val query = call("execute", mapOf("code" to str("return search({query: \"slack approved channels\"})")))
        assertEquals("search “slack approved channels”", InlineToolRow.detail(query))
        val plain = call("execute", mapOf("code" to str("const x = 1 + 1\nreturn x")))
        assertNull(InlineToolRow.detail(plain))
    }

    @Test fun aScriptIsTheCallsItMadeThenTheFilesItChanged() {
        fun obj(vararg pairs: Pair<String, OpenCodeJSONValue>) = OpenCodeJSONValue.Object(mapOf(*pairs))
        fun inner(tool: String, status: String, vararg input: Pair<String, OpenCodeJSONValue>) =
            obj("tool" to str(tool), "status" to str(status), "input" to obj(*input))
        fun script(status: OpenCodeToolCall.Status = OpenCodeToolCall.Status.Completed, vararg metadata: Pair<String, OpenCodeJSONValue>) =
            tool("x", call("execute", mapOf("code" to str("…")), status).copy(output = listOf("boom"), metadata = mapOf(*metadata)))
        fun calls(vararg values: OpenCodeJSONValue) = "toolCalls" to OpenCodeJSONValue.Array(values.toList())
        fun shown(item: OpenCodeTranscriptItem) = InlineToolRow.flattened(listOf(item)).map { (it as OpenCodeTranscriptItem.Tool).call }

        val poll = inner("shell", "completed", "command" to str("gh pr checks"))
        val done = script(
            OpenCodeToolCall.Status.Completed,
            calls(poll, poll, inner("read", "completed", "path" to str("a.kt")), inner("edit", "completed", "path" to str("a.kt"))),
            "files" to OpenCodeJSONValue.Array(listOf(obj("file" to str("src/a.kt"), "patch" to str("@@ -1 +1 @@\n-a\n+b")))),
        )
        val rows = InlineToolRow.rows(InlineToolRow.flattened(listOf(done)))
        assertEquals(listOf("Shell", "Read", "Edit"), rows.map(InlineToolRow::name))
        assertEquals(listOf("gh pr checks", "a.kt", "a.kt"), rows.map(InlineToolRow::detail))
        assertEquals(listOf(2, null, null), rows.map(InlineToolRow::repeatCount))
        assertEquals(listOf(OpenCodeToolCall.FileChange("src/a.kt", "@@ -1 +1 @@\n-a\n+b")), shown(done).last().fileChanges)
        assertEquals(emptyList<String>(), shown(done).first().output)
        assertEquals("Used 3 tools", InlineToolGroupHeader(InlineToolRow.flattened(listOf(done))).title)

        val change = obj("file" to str("src/a.kt"), "patch" to str("@@ -1 +1 @@\n-a\n+b"))
        val running = script(
            OpenCodeToolCall.Status.Running,
            calls(inner("edit", "completed", "path" to str("a.kt")), poll, inner("edit", "running", "path" to str("b.kt"))),
            "files" to OpenCodeJSONValue.Array(listOf(change, obj("file" to str("notes.md")))),
        )
        val live = InlineToolRow.flattened(listOf(running)).map { it as OpenCodeTranscriptItem.Tool }
        assertEquals("A changed file stays where its edit was", listOf("x:call:0", "x:call:1", "x:call:2", "x:file:1"), live.map { it.id })
        assertEquals(listOf("edit", "shell", "edit", "edit"), live.map { it.call.name })
        assertEquals(listOf("src/a.kt", null, "b.kt", "notes.md"), live.map { it.call.inputPath })
        assertEquals(OpenCodeToolCall.Status.Running, live[2].call.status)

        val failedCall = shown(script(OpenCodeToolCall.Status.Error, calls(inner("shell", "error", "command" to str("npm test")))))
        assertEquals(listOf("exit 101"), failedCall.map(OpenCodeToolCall::error))
        val thrown = shown(script(OpenCodeToolCall.Status.Error, calls(inner("read", "completed", "path" to str("a.kt")))))
        assertEquals(listOf("read" to null, "execute" to "exit 101"), thrown.map { it.name to it.error })

        val writing = script(OpenCodeToolCall.Status.Streaming, calls(poll))
        assertEquals(listOf(writing), InlineToolRow.flattened(listOf(writing)))
        val busy = script(OpenCodeToolCall.Status.Completed, calls(*Array(11) { inner("read", "completed", "path" to str("$it.kt")) }))
        assertEquals(listOf(busy), InlineToolRow.flattened(listOf(busy)))
        val plain = script()
        assertEquals(listOf(plain), InlineToolRow.flattened(listOf(plain)))
    }

    @Test fun skillNamesTheSkill() {
        assertEquals("chat-ops", InlineToolRow.detail(call("skill", mapOf("id" to str("chat-ops")))))
        assertEquals("release-notes", InlineToolRow.detail(call("skill", mapOf("name" to str("release-notes")))))
        val rows = InlineToolRow.rows(listOf(tool("s1", call("skill", mapOf("id" to str("chat-ops"))))))
        assertTrue(rows[0].name == "Skill" && rows[0].detail == "chat-ops")
    }

    @Test fun questionDraftLosesTheStrayQuestionMark() {
        val draft = "Send this in her thread: \"Signed the contractor agreement and sent my new address to Payroll yesterday.\"?"
        assertEquals("Signed the contractor agreement and sent my new address to Payroll yesterday.", InlineQuestion.quote(draft))
        val curly = "Post this? “Thanks, everyone, for a great launch week!” ?"
        assertEquals("Thanks, everyone, for a great launch week!", InlineQuestion.quote(curly))
        assertEquals("Which notes should go with the ETA?", InlineQuestion.quote("Which notes should go with the ETA?"))
        assertEquals("A short quote is part of the question", "Keep \"Tabs\" or \"Spaces\"?", InlineQuestion.quote("Keep \"Tabs\" or \"Spaces\"?"))
    }

    @Test fun questionListsOptionsWithYoursChosen() {
        val question = OpenCodeQuestion(question = "Send this in her thread: \"Signed the contractor agreement yesterday.\"?", header = "Reply to Maya")
        val lines = InlineQuestion.lines(
            questions = listOf(question), options = listOf(listOf("Send it", "Edit first", "Don’t send")),
            answers = listOf(listOf("Send it")), dismissed = false, reason = null,
        )
        assertEquals(
            listOf(
                InlineQuestion.Line("Signed the contractor agreement yesterday.", InlineQuestion.Line.Kind.Prompt),
                InlineQuestion.Line("Send it", InlineQuestion.Line.Kind.Chosen),
                InlineQuestion.Line("Edit first", InlineQuestion.Line.Kind.Unchosen),
                InlineQuestion.Line("Don’t send", InlineQuestion.Line.Kind.Unchosen),
            ),
            lines,
        )
        val typed = InlineQuestion.lines(
            questions = listOf(OpenCodeQuestion(question = "How should I sign off?", header = "Sign-off")),
            options = listOf(listOf("Thanks!", "Cheers")), answers = listOf(listOf("Talk soon, Kit")), dismissed = false, reason = null,
        )
        assertEquals(
            "A typed answer follows the options, quoted",
            InlineQuestion.Line("“Talk soon, Kit”", InlineQuestion.Line.Kind.Chosen), typed.last(),
        )
        val dismissed = InlineQuestion.lines(
            questions = listOf(OpenCodeQuestion(question = "Add a reminder?", header = "Payroll")),
            options = listOf(listOf("Add reminder", "Not now")), answers = emptyList(), dismissed = true, reason = "Already on my list",
        )
        assertEquals(
            listOf(
                InlineQuestion.Line.Kind.Prompt, InlineQuestion.Line.Kind.Unchosen, InlineQuestion.Line.Kind.Unchosen,
                InlineQuestion.Line.Kind.Decision, InlineQuestion.Line.Kind.Note,
            ),
            dismissed.map { it.kind },
        )
    }

    @Test fun optionsAlignWithTheDecodedQuestions() {
        fun obj(vararg pairs: Pair<String, OpenCodeJSONValue>) = OpenCodeJSONValue.Object(mapOf(*pairs))
        fun arr(vararg values: OpenCodeJSONValue) = OpenCodeJSONValue.Array(values.toList())
        val form = call("question", mapOf("questions" to arr(
            obj("question" to str("Which channel?"), "header" to str("Channel"),
                "options" to arr(obj("label" to str("#people-ops")), obj("label" to str("#general")))),
            obj("question" to str("  "), "options" to arr(obj("label" to str("Skipped")))),
            obj("question" to str("Anything else?"), "header" to str("")),
        )))
        assertEquals(listOf(listOf("#people-ops", "#general"), emptyList()), InlineQuestion.options(form))
        assertEquals(2, form.questions?.size)
    }

    @Test fun headerCountsToolsAndFailures() {
        val start = Instant.ofEpochSecond(1_000)
        val shellFinished = OpenCodeTranscriptItem.Notice(
            id = "n1", text = "Shell finished",
            kind = TranscriptNoticeKind(TranscriptNoticeKind.Source.Shell, TranscriptNoticeKind.Outcome.Finished),
        )
        val items = listOf(
            tool("t1", call("shell", status = OpenCodeToolCall.Status.Completed, startedAt = start, completedAt = start.plusSeconds(20))),
            read("r1", "a.md"),
            shellFinished,
            tool("t2", call("shell", status = OpenCodeToolCall.Status.Completed, startedAt = start.plusSeconds(30), completedAt = start.plusSeconds(108))),
        )
        val header = InlineToolGroupHeader(items)
        assertEquals("Notices don't count", "Used 3 tools", header.title)
        assertEquals(0, header.failed)
        assertEquals("No elapsed duration in the header", "Used 3 tools", header.spoken)

        val failed = InlineToolGroupHeader(items + tool("t3", call("shell", status = OpenCodeToolCall.Status.Error)))
        assertEquals("Used 4 tools", failed.title)
        assertEquals(1, failed.failed)
        assertEquals("Used 4 tools, 1 failed", failed.spoken)

        assertEquals("Used 1 tool", InlineToolGroupHeader(listOf(tool("t1", call("shell", status = OpenCodeToolCall.Status.Running, startedAt = start)))).spoken)
        assertEquals("Used 1 tool", InlineToolGroupHeader(listOf(read("r1", "a.md"))).title)
        assertEquals("Shell finished", InlineToolGroupHeader(listOf(shellFinished)).title)
    }

    @Test fun shellEditsAndThoughtsStartOpenAtHighVerbosity() {
        val rows = InlineToolRow.rows(listOf(
            OpenCodeTranscriptItem.Reasoning("m-reasoning-0", "Checking the tests"),
            tool("t1", call("shell").copy(output = listOf("ok"))),
            tool("t2", call("edit").copy(metadata = mapOf("files" to OpenCodeJSONValue.Array(listOf(OpenCodeJSONValue.Object(mapOf("file" to str("a.kt"), "patch" to str("@@ -1 +1 @@\n-a\n+b")))))))),
            tool("t3", call("grep")),
            read("r1", "a.md"),
            tool("t4", call("shell")),
            tool("t5", call("edit")),
            tool("t6", call("edit", mapOf("oldString" to str("a"), "newString" to str("b")))),
        ))
        assertEquals(listOf(true, true, true, false, false, false, false, true), rows.map { it.startsOpen(TranscriptVerbosity.High) })
        assertEquals(List(8) { false }, rows.map { it.startsOpen(TranscriptVerbosity.Medium) })
        assertEquals(List(8) { false }, rows.map { it.startsOpen(TranscriptVerbosity.Low) })
    }

    @Test fun anEditWithNoPatchIsADiffOfItsTwoStrings() {
        val lines = DiffPreviewLines.replacement("fun a() {\n    x += 1\n}", "fun a() {\n    if (ok) x += 1\n}")
        assertEquals(listOf(" fun a() {", "-    x += 1", "+    if (ok) x += 1", " }"), lines.map { it.text })
        assertEquals(listOf("+a"), DiffPreviewLines.replacement("", "a").map { it.text })
        assertEquals(listOf(" a", "-b"), DiffPreviewLines.replacement("a\nb", "a").map { it.text })
    }

    @Test fun aTapFlipsARowFromHowItStarts() {
        val kind = TranscriptDisclosureState.Kind.Tools
        val state = TranscriptDisclosureState(TranscriptVerbosity.High)
        assertTrue(state.isOpen(kind, "t1", startsOpen = true))
        assertFalse(state.isOpen(kind, "t2", startsOpen = false))

        state.toggle(kind, "t1", entryID = "e", startsOpen = true)
        state.toggle(kind, "t2", entryID = "e", startsOpen = false)
        assertFalse(state.isOpen(kind, "t1", startsOpen = true))
        assertTrue(state.isOpen(kind, "t2", startsOpen = false))

        state.setOpen(kind, "t1", open = true)
        assertTrue(state.isOpen(kind, "t1", startsOpen = true))
    }

    @Test fun aTappedRowKeepsTheReadersChoiceWhenItsOutputArrives() {
        val kind = TranscriptDisclosureState.Kind.Tools
        val state = TranscriptDisclosureState(TranscriptVerbosity.High)
        state.toggle(kind, "running", entryID = "e", startsOpen = false)
        assertTrue("Opened while it ran, it stays open once its output starts it open", state.isOpen(kind, "running", startsOpen = true))

        state.toggle(kind, "shown", entryID = "e", startsOpen = true)
        assertFalse(state.isOpen(kind, "shown", startsOpen = true))
        assertFalse("Closed, it stays closed", state.isOpen(kind, "shown", startsOpen = false))
        assertTrue("An untouched row opens with its output", state.isOpen(kind, "other", startsOpen = true))
    }

    @Test fun aNewVerbosityResetsToolsAndKeepsTheRest() {
        val state = TranscriptDisclosureState(TranscriptVerbosity.Low)
        state.setOpen(TranscriptDisclosureState.Kind.ToolGroups, "g1", open = true)
        state.setOpen(TranscriptDisclosureState.Kind.Tools, "t1", open = true)
        state.setOpen(TranscriptDisclosureState.Kind.UserMessages, "u1", open = true)

        state.changeVerbosity(TranscriptVerbosity.Low)
        assertTrue(state.isOpen(TranscriptDisclosureState.Kind.ToolGroups, "g1"))

        state.changeVerbosity(TranscriptVerbosity.High)
        assertEquals(TranscriptVerbosity.High, state.verbosity)
        assertFalse(state.isOpen(TranscriptDisclosureState.Kind.ToolGroups, "g1"))
        assertFalse(state.isOpen(TranscriptDisclosureState.Kind.Tools, "t1"))
        assertTrue(state.isOpen(TranscriptDisclosureState.Kind.UserMessages, "u1"))
    }

    @Test fun declinedCallsAreNotFailures() {
        val denied = call("shell", status = OpenCodeToolCall.Status.Error).copy(errorType = "permission.rejected")
        val header = InlineToolGroupHeader(listOf(tool("t1", denied)))
        assertEquals(0, header.failed)
        assertEquals("Denied", header.cue)
        assertEquals("Used 1 tool, Denied", header.spoken)
    }

    // aLostEdgeCountsFromTheRequest: dropped. It probes the CALayer edge band a reused or
    // scrolled-away cell can lose mid-motion (`attachEdge`, `motion(_:)`); Android's disclosure is the
    // row's own height spring and clip (no cell reuse, no edge layer), see docs/parity/transcript.md.
}
