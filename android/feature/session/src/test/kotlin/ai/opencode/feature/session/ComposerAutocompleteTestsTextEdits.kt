package ai.opencode.feature.session

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.feature.composer.AutocompleteFuzzy
import ai.opencode.feature.composer.AutocompleteTrigger
import ai.opencode.feature.composer.ComposerAutocompleteAction
import ai.opencode.feature.composer.isConnectText
import ai.opencode.feature.session.ComposerAutocompleteTestSupport.makeStore
import ai.opencode.feature.session.ComposerAutocompleteTestSupport.sampleCommands
import ai.opencode.feature.session.ComposerAutocompleteTestSupport.sampleSkills
import ai.opencode.feature.session.ComposerAutocompleteTestSupport.server
import ai.opencode.feature.session.ComposerAutocompleteTestSupport.session
import ai.opencode.feature.session.SessionFeature.Action
import ai.opencode.feature.session.SessionTestSupport.HapticsRecorder
import ai.opencode.feature.session.SessionTestSupport.Harness
import ai.opencode.feature.session.SessionTestSupport.LockIsolated
import ai.opencode.feature.session.SessionTestSupport.append
import ai.opencode.feature.session.SessionTestSupport.sessionTest
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.model.OpenCodeAutocompleteCommand
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A keystroke's single action and the draft's shape (perf audit finding 6). */
class ComposerAutocompleteTestsTextEdits {
    private fun Harness.seeded() = makeStore(
        exhaustive = false,
        configureState = {
            it.copy(autocomplete = it.autocomplete.copy(loadedCatalogDirectoryKey = session.directory, skills = sampleSkills))
        },
        configureDependencies = {
            this[Clock] = TestClock()
            this[OpenCodeClient] = this[OpenCodeClient].copy(findFiles = { _, _, _, _ -> emptyList() })
        },
    )

    /**
     * A keystroke is one action (`TextEdited`): the draft and the caret it left land in one pass,
     * exactly as the binding and `CaretChanged` did.
     */
    @Test fun aTypedEditAndItsCaretLandInOnePassAsTheBindingAndCaretDid() = sessionTest { h ->
        val apart = h.seeded()
        apart.send(Action.Binding(BindingAction.Draft("hello @kit world")))
        apart.send(Action.Autocomplete(ComposerAutocompleteAction.CaretChanged(10)))
        val together = h.seeded()
        together.send(
            Action.Autocomplete(
                ComposerAutocompleteAction.TextEdited("hello @kit world", ComposerAutocompleteAction.CaretUpdate.Moved(10)),
            ),
        )
        assertEquals("hello @kit world", together.state.draft)
        assertEquals(DraftShape("hello @kit world"), together.state.draftShape)
        assertEquals(apart.state.autocomplete, together.state.autocomplete)
        assertEquals("kit", together.state.autocomplete.activeTrigger?.query)

        // Typing on at the end moves the caret with the draft: no caret update.
        val plainApart = h.seeded()
        plainApart.send(Action.Binding(BindingAction.Draft("hi")))
        val plain = h.seeded()
        plain.send(Action.Autocomplete(ComposerAutocompleteAction.TextEdited("hi", ComposerAutocompleteAction.CaretUpdate.Unchanged)))
        assertEquals(plainApart.state.autocomplete, plain.state.autocomplete)
        assertTrue(plain.state.draftShape.hasText)
        h.skipInFlightEffects()
    }

    /** The draft's shape changes only when it fills or empties, or turns blank. */
    @Test fun draftShapeFollowsEmptinessAndBlankness() {
        assertEquals(DraftShape(), DraftShape(""))
        assertEquals(DraftShape(isEmpty = false), DraftShape(" \n\t"))
        assertTrue(DraftShape("a").hasText)
        assertTrue(DraftShape("\u00A0x\u2003").hasText)
        assertFalse("Like trimming whitespace and newlines", DraftShape("\u00A0\u2003").hasText)
    }

    @Test fun builtInConnectAppearsInSlashPickerAndOpensConnectionsWithoutSending() = sessionTest { h ->
        val haptics = HapticsRecorder()
        val sent = LockIsolated(listOf<String>())
        val store = h.makeStore(
            configureState = {
                it.copy(autocomplete = it.autocomplete.copy(loadedCommandsDirectoryKey = session.directory, commands = sampleCommands))
            },
            configureDependencies = {
                this[HapticsClient] = haptics.client
                this[OpenCodeClient] = this[OpenCodeClient].copy(
                    sendPrompt = { _, _, text, _, _, _, _ -> sent.append(text) },
                    sendCommand = { _, _, name, _, _, _ -> sent.append(name) },
                )
            },
        )

        val trigger = AutocompleteTrigger(mode = AutocompleteTrigger.Mode.Command, query = "con", key = "slash:0", utf16Start = 0, utf16End = 4)
        store.send(Action.Binding(BindingAction.Draft("/con"))) {
            it.withDraft("/con").copy(autocomplete = it.autocomplete.copy(activeTrigger = trigger).recomputeRows())
        }
        assertEquals(listOf("command:connect"), store.state.autocomplete.rows.map { it.id })

        store.send(Action.Autocomplete(ComposerAutocompleteAction.RowChosen("command:connect"))) {
            it.withDraft("").copy(autocomplete = it.autocomplete.closePopover(dismissed = false))
        }
        store.receive(Action.Delegate(SessionFeature.Delegate.OpenConnections))
        store.finish()
        assertEquals(listOf(Haptic.tap), haptics.log)
        assertTrue(sent.value.isEmpty())
        assertTrue(store.state.autocomplete.chips.isEmpty())
    }

    @Test fun sendingTypedConnectOpensConnectionsAndNeverSendsChatMessage() = sessionTest { h ->
        val haptics = HapticsRecorder()
        val sent = LockIsolated(listOf<String>())
        val store = h.makeStore(
            state = h.state { SessionFeature.State.draft(server = server, draftProject = null, projects = emptyList()).withDraft("/Connect\nmore") },
            configureDependencies = {
                this[HapticsClient] = haptics.client
                this[OpenCodeClient] = this[OpenCodeClient].copy(
                    sendPrompt = { _, _, text, _, _, _, _ -> sent.append(text) },
                    sendCommand = { _, _, name, _, _, _ -> sent.append(name) },
                )
            },
        )

        store.send(Action.SendTapped) { it.withDraft("") }
        store.receive(Action.Delegate(SessionFeature.Delegate.OpenConnections))
        store.finish()
        assertEquals(listOf(Haptic.tap), haptics.log)
        assertTrue(sent.value.isEmpty())
        assertTrue(isConnectText("/connect\nmore"))
        assertFalse(isConnectText("/connected"))
    }

    @Test fun bareSlashIncludesConnectEvenWithMoreThanEightServerCommands() {
        val many = (1..10).map { OpenCodeAutocompleteCommand(name = "cmd$it", description = "Server command $it") }
        val rows = AutocompleteFuzzy.displayRows(
            mode = AutocompleteTrigger.Mode.Command,
            query = "",
            skills = emptyList(),
            agents = emptyList(),
            files = emptyList(),
            commands = many,
        )
        assertEquals(8, rows.size)
        assertTrue(rows.any { it.id == "command:connect" })
    }
}
