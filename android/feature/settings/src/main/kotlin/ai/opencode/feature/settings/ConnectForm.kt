package ai.opencode.feature.settings

import ai.opencode.server.model.OpenCodeFormAnswer
import ai.opencode.server.model.OpenCodeFormField
import ai.opencode.server.model.OpenCodeFormValue

/**
 * A connect method's questions, asked one at a time so each field's conditions see the earlier
 * answers. Hidden fields are never asked: they take their default.
 */
data class ConnectForm(
    val fields: List<OpenCodeFormField>,
    val answer: OpenCodeFormAnswer = emptyMap(),
    /** The field being asked; null once the form is answered. */
    val current: OpenCodeFormField? = null,
    /** The fields asked before [current], oldest first. */
    val asked: List<OpenCodeFormField> = emptyList(),
) {
    val isComplete: Boolean get() = current == null

    /** Records the answer to [current] (null skips it) and moves to the next field that applies. */
    fun answering(value: OpenCodeFormValue?): ConnectForm {
        val field = current ?: return this
        val next = if (value == null) answer - field.key else answer + (field.key to value)
        return advance(next, fields.indexOf(field) + 1, asked + field)
    }

    /** The question before [current] again, or null on the first one. The answers given so far stay, to show them again. */
    fun goingBack(): ConnectForm? {
        val previous = asked.lastOrNull() ?: return null
        return copy(current = previous, asked = asked.dropLast(1))
    }

    private fun advance(answer: OpenCodeFormAnswer, from: Int, asked: List<OpenCodeFormField>): ConnectForm {
        var resolved = answer
        for (field in fields.drop(from)) {
            if (!field.isVisible(resolved)) {
                resolved = resolved - field.key
                continue
            }
            if (field.hidden != true) return copy(answer = resolved, current = field, asked = asked)
            val default = field.defaultValue ?: continue
            resolved = resolved + (field.key to default)
        }
        return copy(answer = resolved, current = null, asked = asked)
    }

    companion object {
        fun start(fields: List<OpenCodeFormField>): ConnectForm = ConnectForm(fields).advance(emptyMap(), 0, emptyList())

        /** The form as it stood once [answer] was complete, to step back into its last question. */
        fun answered(fields: List<OpenCodeFormField>, answer: OpenCodeFormAnswer): ConnectForm =
            ConnectForm(fields, answer, asked = fields.filter { it.hidden != true && it.isVisible(answer) })
    }
}