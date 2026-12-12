package ai.opencode.feature.session

import ai.opencode.core.haptics.Haptic
import ai.opencode.core.log.AppLog
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.core.strings.localized
import ai.opencode.feature.session.SessionFeature.Action
import ai.opencode.feature.session.SessionFeature.CancelID
import ai.opencode.feature.session.SessionFeature.State
import ai.opencode.feature.session.agentactivity.SideQuestionMark
import ai.opencode.feature.session.sheet.clientError
import kotlin.time.Duration

// `/btw`: a question the model answers once from what the session holds, without adding to it. The
// app keeps the newest few with their answers until they are forgotten or it restarts.

/** A `/btw` question and where its answer stands. */
data class SideQuestion(
    val id: String,
    val question: String,
    val askedAt: Duration,
    val answer: String? = null,
    /** How long the answer took. */
    val seconds: Long = 0,
    val isFailed: Boolean = false,
    /** What went wrong, when something said. */
    val failure: String? = null,
    /** Its answer or failure hasn't been shown yet. */
    val isUnread: Boolean = false,
) {
    val isAnswering: Boolean get() = answer == null && !isFailed

    val look: SideQuestionMark.Look
        get() = when {
            isAnswering -> SideQuestionMark.Look(SideQuestionMark.Shape.answering)
            isFailed -> SideQuestionMark.Look(SideQuestionMark.Shape.failed)
            else -> SideQuestionMark.Look(SideQuestionMark.Shape.answered, isUnread)
        }
}

/**
 * A session's side questions together, as their capsule shows them.
 *
 * @param newest the last question asked.
 * @param unread how many answers and failures haven't been shown.
 */
data class SideQuestionSummary(val look: SideQuestionMark.Look, val newest: String, val unread: Int)

val List<SideQuestion>.summary: SideQuestionSummary?
    get() {
        val newest = lastOrNull() ?: return null
        val hasUnreadAnswer = any { it.isUnread && it.answer != null }
        val shape = when {
            any { it.isAnswering } -> SideQuestionMark.Shape.answering
            hasUnreadAnswer -> SideQuestionMark.Shape.answered
            all { it.isFailed } || any { it.isFailed && it.isUnread } -> SideQuestionMark.Shape.failed
            else -> SideQuestionMark.Shape.answered
        }
        return SideQuestionSummary(SideQuestionMark.Look(shape, hasUnreadAnswer), newest.id, count { it.isUnread })
    }

/** How many questions a session keeps. A panel with more has no room left for an answer. */
internal const val sideQuestionLimit = 3

/** Goes ahead of the question. */
private const val sideQuestionInstructions =
    "The user is asking a quick side question about the conversation so far. Answer directly and concisely in markdown " +
        "from what you already know. Do not call any tools and do not take any actions."

/** Sends `/btw`'s [question] to [sessionID]. Only the text leaves the composer: what is attached waits for a message. */
internal fun SessionFeature.askSideQuestion(state: State, sessionID: String, question: String, alongside: Effect<Action>): Reduced<State, Action> {
    val added = SideQuestion(id = uuid.next().toString(), question = question, askedAt = clock.now())
    var questions = state.sideQuestions + added
    var forget: Effect<Action> = Effect.none()
    if (questions.size > sideQuestionLimit) {
        // One already read goes before one still waiting to be read.
        val dropped = questions.firstOrNull { !it.isAnswering && !it.isUnread } ?: questions.first()
        questions = questions - dropped
        forget = Effect.cancel(CancelID.SideQuestion(dropped.id))
    }
    val next = state.copy(autocomplete = state.autocomplete.clearForSend(), sideQuestions = questions).withDraft("")
    return Reduced(next, Effect.merge(alongside, forget, answerSideQuestion(next, sessionID, added)))
}

private fun SessionFeature.answerSideQuestion(state: State, sessionID: String, question: SideQuestion): Effect<Action> {
    val server = state.server
    val client = openCodeClient
    val prompt = sideQuestionInstructions + "\n\n" + question.question
    return Effect.run<Action> { send ->
        var answer: String? = null
        val error = clientError { answer = client.generate(server, sessionID, prompt) }
        if (error != null) AppLog.network.notice { "Couldn’t answer a side question: ${error.logSummary}" }
        send(Action.SideQuestionFinished(question.id, answer, error?.message))
    }.cancellable(CancelID.SideQuestion(question.id), cancelInFlight = true)
}

private fun State.updatingSideQuestion(id: String, update: (SideQuestion) -> SideQuestion): State {
    val questions = sideQuestions.map { if (it.id == id) update(it) else it }
    return if (questions == sideQuestions) this else copy(sideQuestions = questions)
}

internal fun SessionFeature.reduceSideQuestions(state: State, action: Action): Reduced<State, Action>? = when (action) {
    is Action.SideQuestionFinished -> {
        val question = state.sideQuestions.firstOrNull { it.id == action.id }
        if (question == null) {
            Reduced(state)
        } else {
            val answer = action.answer?.trim().orEmpty()
            val settled = if (action.failure == null && answer.isNotEmpty()) {
                question.copy(answer = answer, failure = null, seconds = (clock.now() - question.askedAt).inWholeSeconds, isUnread = true)
            } else {
                haptics.play(Haptic.error)
                question.copy(isFailed = true, failure = action.failure ?: localized(R.string.session_btw_empty), isUnread = true)
            }
            Reduced(state.updatingSideQuestion(question.id) { settled })
        }
    }

    is Action.SideQuestionRead -> Reduced(state.updatingSideQuestion(action.id) { it.copy(isUnread = false) })

    is Action.SideQuestionRetryTapped -> {
        val question = state.sideQuestions.firstOrNull { it.id == action.id && it.isFailed }
        val sessionID = state.session?.id
        if (question == null || sessionID == null) {
            Reduced(state)
        } else {
            haptics.play(Haptic.tap)
            val again = question.copy(askedAt = clock.now(), isFailed = false, isUnread = false)
            Reduced(state.updatingSideQuestion(question.id) { again }, answerSideQuestion(state, sessionID, again))
        }
    }

    is Action.SideQuestionCopyTapped -> {
        val answer = state.sideQuestions.firstOrNull { it.id == action.id }?.answer
        if (answer == null) {
            Reduced(state)
        } else {
            haptics.play(Haptic.tap)
            val pasteboard = pasteboard
            Reduced(state, Effect.run { pasteboard.setString(answer) })
        }
    }

    is Action.SideQuestionForgetTapped -> {
        haptics.play(Haptic.tap)
        Reduced(
            state.copy(sideQuestions = state.sideQuestions.filterNot { it.id == action.id }),
            Effect.cancel(CancelID.SideQuestion(action.id)),
        )
    }

    else -> null
}
