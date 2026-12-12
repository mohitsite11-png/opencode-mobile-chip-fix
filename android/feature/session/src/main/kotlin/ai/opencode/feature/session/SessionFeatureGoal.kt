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
import ai.opencode.feature.session.sheet.clientError
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.model.OpenCodeAutocompleteMentions
import ai.opencode.server.model.OpenCodeDelivery
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlin.time.Duration.Companion.seconds

// The session's goal, as the desktop's goal pill reads it: read with the jobs, then kept by
// `rpc.opencode.goal.changed` events. The server owns the goal and its loop; the pill's buttons
// send the `/goal` command.

/** What the goal pill's buttons send as `/goal`'s text. */
enum class GoalCommand(val rawValue: String) { Pause("pause"), Resume("resume"), Clear("clear") }

/** Tries for the goal, the first, then retries after 1 s and 2 s. */
internal const val goalAttempts = 3

internal fun SessionFeature.readGoal(state: State): Effect<Action> {
    val session = state.session ?: return Effect.none()
    val server = state.server
    val client = openCodeClient
    val known = state.goal
    val clock = clock
    return Effect.run<Action> { send ->
        // A server that just started answers before its plugins load.
        var attempt = 0
        while (true) {
            try {
                val goal = client.goal(server, session.directory, session.id)
                if (goal != known) send(Action.GoalChanged(session.id, goal))
                return@run
            } catch (error: OpenCodeClientError) {
                attempt += 1
                if (attempt >= goalAttempts || !currentCoroutineContext().isActive) {
                    AppLog.network.notice { "Couldn’t read the goal: ${error.logSummary}" }
                    return@run
                }
                clock.sleep((1 shl (attempt - 1)).seconds)
            }
        }
    }.cancellable(CancelID.Goal, cancelInFlight = true)
}

internal fun SessionFeature.reduceGoal(state: State, action: Action): Reduced<State, Action>? = when (action) {
    is Action.GoalChanged ->
        if (state.session?.id != action.sessionID) Reduced(state) else Reduced(state.copy(goal = action.goal), Effect.cancel(CancelID.Goal))

    is Action.GoalCommandTapped -> {
        val sessionID = state.session?.id
        if (sessionID == null || state.isSendingGoalCommand) {
            Reduced(state)
        } else {
            haptics.play(Haptic.tap)
            val server = state.server
            val client = openCodeClient
            val text = action.command.rawValue
            Reduced(
                state.copy(isSendingGoalCommand = true),
                Effect.run<Action> { send ->
                    val error = clientError { client.sendCommand(server, sessionID, "goal", text, OpenCodeAutocompleteMentions(), OpenCodeDelivery.Steer) }
                    if (error != null) AppLog.network.notice { "Couldn’t send the goal command: ${error.logSummary}" }
                    send(Action.GoalCommandFinished(sessionID, failed = error != null))
                },
            )
        }
    }

    is Action.GoalCommandFinished -> {
        val next = state.copy(isSendingGoalCommand = false)
        if (state.session?.id != action.sessionID) {
            Reduced(state)
        } else if (!action.failed) {
            Reduced(next)
        } else {
            haptics.play(Haptic.error)
            Reduced(appendInfo(next, localized(R.string.session_goal_command_failed)))
        }
    }

    else -> null
}
